#if os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import Foundation
import NuxEngine
@_implementationOnly import NuxMachineC

/// One session of the Nux machine, over the C interface in `nux_machine.h`:
/// a plan and its views as the server compiled them, the record of one
/// Journey through it, what the device keeps for the server, and the
/// effects of the last call as rows. Every session is driven: its scene
/// writes are never rows, and each presented instance's are held for that
/// instance's driver (`nux_machine.h`, THE DRIVER PATH).
///
/// This module exists only while a Nux machine library is staged at
/// `.artifacts/NuxMachine.xcframework`, and nothing in the `Nuxie` product
/// depends on it. It is written against `nux_machine.h` alone, so it builds
/// on the product library; the tests-only library adds the compiler, which
/// only `NuxMachineTestSupport` calls.
///
/// Confined, not an actor: the header lets one thread at a time use a
/// session. A Nux Experience's device keeps its session for the life of the
/// process and lends it to the edge of each record that runs on it, so it is
/// `@unchecked Sendable`, and the one rule that keeps it to one thread at a
/// time is the device's: while an edge holds it, only that edge calls it, in
/// its turns; otherwise only the device does, on the main actor
/// (`PrimerDevice`). Every call reads what it gives back before it returns,
/// because the strings the interface lends stay valid only until the next
/// call.
/// Lightweight event start entry metadata read directly from an immutable
/// [`NuxMachinePlanHandle`] without opening a session.
package struct NuxMachinePlanStart: Equatable, Sendable {
    package let event: String
    package let place: NuxMachinePlace
    package let requiresServerAnswers: Bool

    package init(event: String, place: NuxMachinePlace, requiresServerAnswers: Bool) {
        self.event = event
        self.place = place
        self.requiresServerAnswers = requiresServerAnswers
    }
}

/// One referenced `Input<Component>` artboard materialized from a session's
/// plan in topological dependency order (`nux_machine_scene_component_artboard`).
package struct NuxMachineComponentArtboard: Equatable, Sendable {
    package let name: String
    package let width: Float
    package let height: Float
    package let nxcb: Data

    package init(name: String, width: Float, height: Float, nxcb: Data) {
        self.name = name
        self.width = width
        self.height = height
        self.nxcb = nxcb
    }
}

/// An immutable, validated compiled `plan.bin` decoded once behind
/// `NuxMachinePlan*` (`nux_machine_plan_open`) and safely shared across
/// multiple [`NuxMachineSession`] instances without reparsing the binary plan.
///
/// `NuxMachinePlan` is immutable and thread-safe for concurrent reads; the
/// C library tracks active readers and Swift ARC calls `nux_machine_plan_free`
/// only after the final strong reference is released.
package final class NuxMachinePlanHandle: @unchecked Sendable {
    private let handle: OpaquePointer
    /// The plan's numeric name, as the compiler gave it.
    package let planName: UInt64

    /// Decode and validate compiled `plan.bin` bytes once into an immutable
    /// handle (`nux_machine_plan_open`).
    package init(plan: Data) throws {
        var opened: OpaquePointer?
        var name: UInt64 = 0
        var refusals = [UInt8](repeating: 0, count: 64 * 1024)
        let capacity = refusals.count
        var refusalsLength = 0
        let status = plan.withUnsafeBytes { bytes in
            refusals.withUnsafeMutableBufferPointer { buffer in
                nux_machine_plan_open(
                    bytes.bindMemory(to: UInt8.self).baseAddress,
                    bytes.count,
                    &opened,
                    &name,
                    buffer.baseAddress,
                    capacity,
                    &refusalsLength
                )
            }
        }
        if status == NuxMachineStatus.refused {
            let length = min(refusalsLength, capacity)
            throw NuxMachineError.refused(String(decoding: refusals[0..<length], as: UTF8.self))
        }
        try NuxMachineError.check(status)
        guard let opened else { throw NuxMachineError.nullArgument }
        self.handle = opened
        self.planName = name
    }

    deinit {
        _ = nux_machine_plan_free(handle)
    }

    /// How many event start entries this plan declares (`nux_machine_plan_start_count`).
    package func startCount() throws -> Int {
        var count = 0
        try NuxMachineError.check(nux_machine_plan_start_count(handle, &count))
        return count
    }

    /// Whether the `startIndex`-th event start entry may depend on server
    /// answers (`nux_machine_plan_start_entry_requires_server_answers`).
    package func startEntryRequiresServerAnswers(at startIndex: Int) throws -> Bool {
        guard startIndex >= 0 else {
            throw NuxMachineError.outOfRange
        }
        var requires = true
        try NuxMachineError.check(
            nux_machine_plan_start_entry_requires_server_answers(handle, startIndex, &requires)
        )
        return requires
    }

    /// Event start entries declared by this plan without opening a session
    /// (`nux_machine_plan_start_count`, `nux_machine_plan_start_event`,
    /// `nux_machine_plan_start_entry_requires_server_answers`).
    package func startEvents() throws -> [NuxMachinePlanStart] {
        let count = try startCount()
        return try (0..<count).map { index in
            var event = NuxMachineC.NuxMachineStr(ptr: nil, len: 0)
            var place: UInt32 = 0
            try NuxMachineError.check(nux_machine_plan_start_event(handle, index, &event, &place))
            let eventName = NuxMachineStrings.copy(event) ?? ""
            let resolvedPlace = NuxMachinePlace(rawValue: place) ?? .unknown
            let requiresServer = try startEntryRequiresServerAnswers(at: index)
            return NuxMachinePlanStart(
                event: eventName,
                place: resolvedPlace,
                requiresServerAnswers: requiresServer
            )
        }
    }

    /// Open a cloud-synced session reusing this decoded plan without reparsing
    /// (`nux_machine_session_open_plan`).
    package func openSession() throws -> NuxMachineSession {
        try NuxMachineSession(planHandle: self)
    }

    /// Open a standalone session reusing this decoded plan without reparsing
    /// (`nux_machine_session_open_plan_standalone`).
    package func openStandaloneSession() throws -> NuxMachineSession {
        try NuxMachineSession(standalonePlanHandle: self)
    }

    fileprivate func openRawSession(standalone: Bool) throws -> (OpaquePointer, UInt64) {
        var session: OpaquePointer?
        var name: UInt64 = 0
        var refusals = [UInt8](repeating: 0, count: 64 * 1024)
        let capacity = refusals.count
        var refusalsLength = 0
        let status = refusals.withUnsafeMutableBufferPointer { buffer in
            if standalone {
                return nux_machine_session_open_plan_standalone(
                    handle, &session, &name, buffer.baseAddress, capacity, &refusalsLength
                )
            } else {
                return nux_machine_session_open_plan(
                    handle, &session, &name, buffer.baseAddress, capacity, &refusalsLength
                )
            }
        }
        if status == NuxMachineStatus.refused {
            let length = min(refusalsLength, capacity)
            throw NuxMachineError.refused(String(decoding: refusals[0..<length], as: UTF8.self))
        }
        try NuxMachineError.check(status)
        guard let session else { throw NuxMachineError.nullArgument }
        return (session, name)
    }
}

package final class NuxMachineSession: @unchecked Sendable {
    private let handle: OpaquePointer
    /// The plan's name, as the compiler gave it.
    package let planName: UInt64
    /// The person's clock, held while the session may ask it
    /// (`nux_machine_clock`): the header keeps its context until another is
    /// handed in or the session is freed.
    private var heldClock: NuxMachineClockBox?
    /// What the last start did not deliver of the event's values, a line for
    /// each, for the log; empty when it delivered them all.
    package private(set) var dropped = ""
    /// What the session was last told of the world, by whoever held it:
    /// read from any thread, by the tests of the device's walks.
    private let toldLock = NSLock()
    private var toldNow = NuxMachineTold()

    /// What the session was last told, and took, of where the person is,
    /// the connection and whether the screen is clear: none of each until
    /// told. For tests of the hosts that tell it.
    package var told: NuxMachineTold { toldLock.withLock { toldNow } }

    /// A session the caller opened through the C interface, which this one
    /// owns from now on and frees once.
    package init(adopting session: OpaquePointer, planName: UInt64) {
        handle = session
        self.planName = planName
    }

    /// Open `plan`, as the server compiled it, with no record yet
    /// (`nux_machine_session_open`). Bytes that are not a valid plan are
    /// refused, and this throws the refusal's text.
    package convenience init(plan: Data) throws {
        let (session, name) = try Self.openSession(plan: plan, using: nux_machine_session_open)
        self.init(adopting: session, planName: name)
    }

    /// Open `plan` as a standalone session with no Nuxie cloud service
    /// (`nux_machine_session_open_standalone`): zero server outbox recording,
    /// immediate local retirement of client sends, local `persist` checkpointing,
    /// and atomic `NuxMachineError.serverUnavailable` on any `server` extern or
    /// cloud-sync call.
    package convenience init(standalonePlan plan: Data) throws {
        let (session, name) = try Self.openSession(plan: plan, using: nux_machine_session_open_standalone)
        self.init(adopting: session, planName: name)
    }

    /// Open a cloud-synced session reusing an already-decoded [`NuxMachinePlanHandle`]
    /// without reparsing `plan.bin` (`nux_machine_session_open_plan`).
    package convenience init(planHandle: NuxMachinePlanHandle) throws {
        let (session, name) = try planHandle.openRawSession(standalone: false)
        self.init(adopting: session, planName: name)
    }

    /// Open a standalone session reusing an already-decoded [`NuxMachinePlanHandle`]
    /// without reparsing `plan.bin` (`nux_machine_session_open_plan_standalone`).
    package convenience init(standalonePlanHandle: NuxMachinePlanHandle) throws {
        let (session, name) = try standalonePlanHandle.openRawSession(standalone: true)
        self.init(adopting: session, planName: name)
    }

    private static func openSession(
        plan: Data,
        using openFn: (
            UnsafePointer<UInt8>?, Int,
            UnsafeMutablePointer<OpaquePointer?>?,
            UnsafeMutablePointer<UInt64>?,
            UnsafeMutablePointer<UInt8>?, Int,
            UnsafeMutablePointer<Int>?
        ) -> UInt32
    ) throws -> (OpaquePointer, UInt64) {
        var session: OpaquePointer?
        var name: UInt64 = 0
        var refusals = [UInt8](repeating: 0, count: 64 * 1024)
        let capacity = refusals.count
        var refusalsLength = 0
        let status = plan.withUnsafeBytes { plan in
            refusals.withUnsafeMutableBufferPointer { buffer in
                openFn(
                    plan.bindMemory(to: UInt8.self).baseAddress, plan.count,
                    &session, &name, buffer.baseAddress, capacity, &refusalsLength)
            }
        }
        if status == NuxMachineStatus.refused {
            let length = min(refusalsLength, capacity)
            throw NuxMachineError.refused(String(decoding: refusals[0..<length], as: UTF8.self))
        }
        try NuxMachineError.check(status)
        guard let session else { throw NuxMachineError.nullArgument }
        return (session, name)
    }

    /// Reads and clears the last non-fatal refusal recorded during a driver
    /// round on this session (`nux_machine_take_round_refusal`), returning `nil`
    /// when no refusal occurred since the last check.
    package func takeRoundRefusal() throws -> NuxMachineError? {
        var refusedStatus: UInt32 = NuxMachineStatus.ok
        try NuxMachineError.check(nux_machine_take_round_refusal(handle, &refusedStatus))
        guard refusedStatus != NuxMachineStatus.ok else { return nil }
        return NuxMachineError.error(forStatus: refusedStatus)
    }

    /// Resumes an open standalone checkpoint previously installed via
    /// `restore(_:)` (`nux_machine_resume`) without requiring the original start
    /// event or its arguments.
    package func resume(now: Int64) throws -> (resumed: Bool, rows: [NuxMachineRow]) {
        var resumed = false
        let rows = try delivered(nux_machine_resume(handle, now, &resumed))
        return (resumed, rows)
    }

    deinit {
        _ = nux_machine_session_free(handle)
    }

    // MARK: The plan

    /// The entries of the plan that start on an event a host sees, in the
    /// plan's order: the event's name, the side that starts it, and its entry
    /// surface (`nux_machine_start_count`, `nux_machine_start_event`,
    /// `nux_machine_start_entry_surface`).
    package func starts() throws -> [NuxMachineStart] {
        var count = 0
        try NuxMachineError.check(nux_machine_start_count(handle, &count))
        return try (0..<count).map { index in
            var event = NuxMachineC.NuxMachineStr(ptr: nil, len: 0)
            var place: UInt32 = 0
            try NuxMachineError.check(nux_machine_start_event(handle, index, &event, &place))
            // Copy the borrowed event name immediately before any subsequent C call on `handle`.
            let eventName = NuxMachineStrings.copy(event) ?? ""
            let resolvedPlace = NuxMachinePlace(rawValue: place) ?? .unknown
            var rawSurface: UInt32 = 0
            try NuxMachineError.check(nux_machine_start_entry_surface(handle, index, &rawSurface))
            let surface = NuxMachineEntrySurface(cSurface: rawSurface)
            return NuxMachineStart(
                event: eventName,
                place: resolvedPlace,
                surface: surface
            )
        }
    }

    /// Entry surface (`NUX_MACHINE_ENTRY_SURFACE_*`) for start entry `startIndex`
    /// (`nux_machine_start_entry_surface`).
    package func startEntrySurface(at startIndex: Int) throws -> NuxMachineEntrySurface {
        guard startIndex >= 0 else {
            throw NuxMachineError.outOfRange
        }
        var rawSurface: UInt32 = 0
        try NuxMachineError.check(nux_machine_start_entry_surface(handle, startIndex, &rawSurface))
        return NuxMachineEntrySurface(cSurface: rawSurface)
    }

    /// Compiler-derived server-answer dependency check for start entry `startIndex`
    /// (in the same index space as [`starts()`]): returns `true` whenever entry
    /// conditions, entry actions, `else_` actions, transitive derives, route/stack
    /// props, or startup-eligible tasks may depend on server answers (`nux_machine_start_entry_requires_server_answers`).
    package func startEntryRequiresServerAnswers(at startIndex: Int) throws -> Bool {
        guard startIndex >= 0 else {
            throw NuxMachineError.outOfRange
        }
        var requires = true
        try NuxMachineError.check(
            nux_machine_start_entry_requires_server_answers(handle, startIndex, &requires)
        )
        return requires
    }

    /// Whether starting on native client event `event` may depend on server
    /// answers. Fails closed (`true`) when no native client entry matches `event`
    /// or when any matching entry requires server answers.
    package func startEventRequiresServerAnswers(for event: String) throws -> Bool {
        let entries = try starts()
        var matchedAny = false
        for (index, entry) in entries.enumerated()
            where entry.place == .client && entry.surface != .web && entry.event == event {
            matchedAny = true
            if try startEntryRequiresServerAnswers(at: index) {
                return true
            }
        }
        return !matchedAny
    }

    /// Client-side `ReadId`s that start entry `startIndex` (in the same index
    /// space as [`starts()`]) waits on before evaluating its `if` guard and
    /// entry action (`nux_machine_start_entry_client_reads`, `UNIV-6488`).
    package func startEntryClientReads(at startIndex: Int) throws -> [UInt32] {
        guard startIndex >= 0 else {
            throw NuxMachineError.outOfRange
        }
        var total = 0
        try NuxMachineError.check(
            nux_machine_start_entry_client_reads(handle, startIndex, nil, 0, &total)
        )
        guard total > 0 else { return [] }
        var readIds = [UInt32](repeating: 0, count: total)
        var written = 0
        try NuxMachineError.check(
            readIds.withUnsafeMutableBufferPointer { buffer in
                nux_machine_start_entry_client_reads(
                    handle, startIndex, buffer.baseAddress, buffer.count, &written
                )
            }
        )
        return Array(readIds.prefix(min(written, readIds.count)))
    }

    /// Ordered, deduplicated client-side `ReadId`s waited on by native client-started
    /// entries matching `event`.
    package func startEntryClientReads(for event: String) throws -> [UInt32] {
        let entries = try starts()
        var seen = Set<UInt32>()
        var result: [UInt32] = []
        for (index, entry) in entries.enumerated()
            where entry.place == .client && entry.surface != .web && entry.event == event {
            for readId in try startEntryClientReads(at: index) where seen.insert(readId).inserted {
                result.append(readId)
            }
        }
        return result
    }

    // MARK: The device

    /// What the device keeps where a kill does not reach it, as bytes
    /// (`nux_machine_disk`). The copy of the record is not among it.
    package func disk() throws -> Data {
        var bytes: UnsafePointer<UInt8>?
        var length = 0
        try NuxMachineError.check(nux_machine_disk(handle, &bytes, &length))
        guard let bytes else { return Data() }
        return Data(bytes: bytes, count: length)
    }

    /// Take back what the device kept (`nux_machine_restore`), right after
    /// opening: `notNew` once the session has done anything but this
    /// launch's own words, and `diskRefused` for bytes that are not what a
    /// device of this plan keeps. Neither changes anything.
    package func restore(_ kept: Data) throws {
        let status = kept.withUnsafeBytes { kept in
            nux_machine_restore(handle, kept.bindMemory(to: UInt8.self).baseAddress, kept.count)
        }
        try NuxMachineError.check(status)
    }

    /// The tracks the device made that are hers to queue as events, oldest
    /// first (`nux_machine_track_count`, `nux_machine_track`): each `track`
    /// a client's handler or action told, still in what the device keeps,
    /// until the server takes the report that carries it. A `goal`, an
    /// `exposed`, a track a task's firing made and a name that begins with
    /// `$` are never among them. Read from what the device keeps, so a
    /// session that took back a disk lists that disk's tracks with the same
    /// parts. Reading them changes nothing.
    package func tracks() throws -> [NuxMachineTrack] {
        var count = 0
        try NuxMachineError.check(nux_machine_track_count(handle, &count))
        return try (0..<count).map { index in
            var record: UInt64 = 0
            var generation: UInt32 = 0
            var counter: UInt64 = 0
            var at: Int64 = 0
            var name = NuxMachineC.NuxMachineStr(ptr: nil, len: 0)
            var properties = NuxMachineC.NuxMachineStr(ptr: nil, len: 0)
            try NuxMachineError.check(nux_machine_track(handle, index, &record, &generation, &counter, &at,
                                                          &name, &properties))
            return NuxMachineTrack(record: record, generation: generation, counter: counter, at: at,
                                     name: NuxMachineStrings.copy(name) ?? "",
                                     properties: NuxMachineStrings.copy(properties) ?? "{}")
        }
    }

    // MARK: The server

    /// The device has reached the server (`nux_machine_reached`): it owes
    /// first whether its app is open, ahead of everything it has still to
    /// say. Call it before [`say`] each time. The rows are not touched.
    package func reached() throws {
        try NuxMachineError.check(nux_machine_reached(handle))
    }

    /// The device says everything it has still to say, in order
    /// (`nux_machine_say`): each item takes the next number and is kept as a
    /// report until the server's answer passes it ([`taken`]). The rows are
    /// not touched.
    package func say() throws {
        try NuxMachineError.check(nux_machine_say(handle))
    }

    /// Every report the device has said that the server's answer has not yet
    /// passed, oldest first, each with its number and the bytes to post
    /// (`nux_machine_report_count`, `nux_machine_report`). A post that
    /// failed, or a kill, posts the same reports again: the server takes
    /// each number once.
    package func reports() throws -> [NuxMachineReport] {
        var count = 0
        try NuxMachineError.check(nux_machine_report_count(handle, &count))
        return try (0..<count).map { index in
            var number: UInt64 = 0
            var bytes: UnsafePointer<UInt8>?
            var length = 0
            try NuxMachineError.check(nux_machine_report(handle, index, &number, &bytes, &length))
            // Copied before the next call lends anything else.
            return NuxMachineReport(number: number, bytes: Self.copied(bytes, length))
        }
    }

    /// Every report the device has said that the server's answer has not yet
    /// passed, oldest first, each with its number and standalone `Said` bytes
    /// (`nux_machine_report_count`, `nux_machine_report_said`) for
    /// `apps/nuxie-device` `POST /v1/sync`.
    package func reportSaids() throws -> [NuxMachineSaidReport] {
        var count = 0
        try NuxMachineError.check(nux_machine_report_count(handle, &count))
        return try (0..<count).map { index in
            var number: UInt64 = 0
            var rawKind: UInt32 = 0
            var bytes: UnsafePointer<UInt8>?
            var length = 0
            try NuxMachineError.check(
                nux_machine_report_said(handle, index, &number, &rawKind, &bytes, &length))
            guard let kind = NuxMachineSaidKind(cKind: rawKind) else {
                throw NuxMachineError.unknownAnswer(rawKind)
            }
            return NuxMachineSaidReport(number: number, kind: kind, bytes: Self.copied(bytes, length))
        }
    }

    /// The live copy this session currently holds (`nux_machine_held_copy`),
    /// for `POST /v1/sync`'s `have` list, or `nil` when no live copy is held.
    package func heldCopy() throws -> NuxMachineHeldCopy? {
        var hasCopy = false
        var record: UInt64 = 0
        var generation: UInt32 = 0
        var hasEntry = false
        var entry: UInt32 = 0
        try NuxMachineError.check(
            nux_machine_held_copy(handle, &hasCopy, &record, &generation, &hasEntry, &entry))
        guard hasCopy else { return nil }
        return NuxMachineHeldCopy(record: record, generation: generation, entry: hasEntry ? entry : nil)
    }

    /// The server's answer to the reports posted (`nux_machine_taken`): the
    /// last number it has taken from this device. Every report at or below
    /// it is forgotten, and a copy whose ending was among them is let go.
    /// `bytesRefused` for bytes that are not that answer.
    package func taken(_ answer: Data) throws -> [NuxMachineRow] {
        try delivered(Self.lend(answer) { nux_machine_taken(handle, $0, $1) })
    }

    /// Numeric equivalent of [`taken(_:)`] (`nux_machine_taken_number`) for
    /// `apps/nuxie-device` `POST /v1/sync`: forgets every report at or below
    /// `number` and lets go of any `Said::Ending` copy among them.
    package func taken(through number: UInt64) throws -> [NuxMachineRow] {
        try delivered(nux_machine_taken_number(handle, number))
    }

    /// What the device asks the server before it runs anything: whether the
    /// copy it holds, or none, is current (`nux_machine_ask_if_current`).
    /// None while a start it made is still unsaid: the server decides once
    /// it hears the start. Otherwise post the bytes and hand the answer to
    /// [`answer`].
    package func askIfCurrent() throws -> Data? {
        var asks = false
        var bytes: UnsafePointer<UInt8>?
        var length = 0
        try NuxMachineError.check(nux_machine_ask_if_current(handle, &asks, &bytes, &length))
        return asks ? Self.copied(bytes, length) : nil
    }

    /// The server's answer to [`askIfCurrent`] (`nux_machine_answer`): the
    /// latest record she has, and the held answers each start from here
    /// begins with, for as long as the process lives; then a copy that is
    /// not current is let go. Hand it in before saying she is here
    /// ([`presence`]). `bytesRefused` for bytes that are not that answer.
    package func answer(_ answer: Data) throws -> [NuxMachineRow] {
        try delivered(Self.lend(answer) { nux_machine_answer(handle, $0, $1) })
    }

    /// Each send into a mutation the copy made at the server and still has
    /// out, oldest first, with the bytes that ask about it
    /// (`nux_machine_call_ask_count`, `nux_machine_call_ask`).
    package func callAsks() throws -> [NuxMachineCallAsk] {
        var count = 0
        try NuxMachineError.check(nux_machine_call_ask_count(handle, &count))
        return try (0..<count).map { index in
            var id = NuxMachineC.NuxMachineCallId(record: 0, generation: 0, counter: 0)
            var bytes: UnsafePointer<UInt8>?
            var length = 0
            try NuxMachineError.check(nux_machine_call_ask(handle, index, &id, &bytes, &length))
            return NuxMachineCallAsk(
                call: NuxMachineCallID(record: id.record, generation: id.generation, counter: id.counter),
                bytes: Self.copied(bytes, length))
        }
    }

    /// The arrival bytes for a server-placed send into a mutation that this
    /// device's copy made and still has out (`nux_machine_call_arrival`): the
    /// call's id, the Experience plan's extern and its arguments. Reading
    /// changes nothing in the session and leaves its effect rows intact.
    /// Throws `noRecord` with no copy, `unknownCall` when the copy has no such
    /// unanswered server send out, and `bytesRefused` if the arrival does not
    /// encode.
    package func callArrival(for call: NuxMachineCallID) throws -> Data {
        let id = NuxMachineC.NuxMachineCallId(record: call.record, generation: call.generation, counter: call.counter)
        var bytes: UnsafePointer<UInt8>?
        var length = 0
        try NuxMachineError.check(nux_machine_call_arrival(handle, id, &bytes, &length))
        return Self.copied(bytes, length)
    }

    /// The extern name and JSON arguments object (`nux_machine_call_arrival_json`)
    /// for a pending server-placed send into a mutation by `call`, matching
    /// `apps/nuxie-device` `POST /v1/call`. Reading changes nothing in the
    /// session and leaves its effect rows intact.
    package func callArrivalJSON(for call: NuxMachineCallID) throws -> NuxMachineCallArrivalJSON {
        let id = NuxMachineC.NuxMachineCallId(record: call.record, generation: call.generation, counter: call.counter)
        var send = NuxMachineC.NuxMachineStr(ptr: nil, len: 0)
        var arguments = NuxMachineC.NuxMachineStr(ptr: nil, len: 0)
        try NuxMachineError.check(nux_machine_call_arrival_json(handle, id, &send, &arguments))
        return NuxMachineCallArrivalJSON(
            send: NuxMachineStrings.copy(send) ?? "",
            argumentsJSON: NuxMachineStrings.copy(arguments) ?? "{}"
        )
    }

    /// The server's answer about the send `call`, at `now`
    /// (`nux_machine_asked`): what the session made of it, and the rows. A
    /// send that settled delivered its kept reply; one still out, or one that
    /// never arrived, delivered nothing, and the host replies to the last as
    /// to a call made with no connection. `noRecord` with no copy,
    /// `unknownCall` when the copy has no such send out, and `bytesRefused`
    /// for bytes that are not that answer.
    package func asked(_ call: NuxMachineCallID, answer: Data, now: Int64) throws
        -> (answered: NuxMachineAsked?, rows: [NuxMachineRow])
    {
        let id = NuxMachineC.NuxMachineCallId(record: call.record, generation: call.generation, counter: call.counter)
        let unwritten = UInt32.max
        var answered = unwritten
        let rows = try delivered(Self.lend(answer) { nux_machine_asked(handle, id, $0, $1, now, &answered) })
        guard answered != unwritten else { return (nil, rows) }
        guard let made = NuxMachineAsked(rawValue: answered) else { throw NuxMachineError.unknownAnswer(answered) }
        return (made, rows)
    }

    /// The copy the server gives a device that takes one, or none, at `now`
    /// (`nux_machine_copy`). It is taken only when the device holds no copy,
    /// did not end that one, and it is not too late to open it; then a new
    /// Journey begins on it and the rows are its step's. Otherwise there are
    /// no rows. `bytesRefused` for bytes that are not a copy of this plan's
    /// record.
    package func copy(_ copy: Data, now: Int64) throws -> [NuxMachineRow] {
        try delivered(Self.lend(copy) { nux_machine_copy(handle, $0, $1, now) })
    }

    /// `bytes`' pointer and length for the length of one call.
    private static func lend(_ bytes: Data, _ body: (UnsafePointer<UInt8>?, Int) -> UInt32) -> UInt32 {
        bytes.withUnsafeBytes { body($0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
    }

    /// Bytes the session lent, copied.
    private static func copied(_ bytes: UnsafePointer<UInt8>?, _ length: Int) -> Data {
        guard let bytes, length > 0 else { return Data() }
        return Data(bytes: bytes, count: length)
    }

    // MARK: Calls that deliver something

    /// The host saw the event `event` at `now` (milliseconds since the Unix
    /// epoch): the first entry that starts on it makes the record. When none
    /// starts, the machine's reason says which of two things happened. A
    /// reason below `NUX_MACHINE_DECLINED_WRONG` means the start did not
    /// happen and nothing is wrong (`notStarted`); one at or above it, or a
    /// reason that cannot be read, means something is wrong (`declined`).
    /// Either carries the reason's text.
    ///
    /// `values` are the event's values by name (`nux_machine_start_with`). A
    /// value the event does not declare, one named twice, or one that does
    /// not fit its declared type is not delivered, and [`dropped`] says so;
    /// a declared optional value not delivered is none, and a required one
    /// declines the start (`fields`).
    package func start(event: String, values: [NuxMachineNamedValue] = [], now: Int64) throws
        -> [NuxMachineRow] {
        var declined = NuxMachineC.NuxMachineStr(ptr: nil, len: 0)
        var droppedLines = NuxMachineC.NuxMachineStr(ptr: nil, len: 0)
        let lent = [event] + values.flatMap { [$0.name, $0.value.lentText] }
        let status = NuxMachineStrings.lend(lent) { views in
            let carried = values.enumerated().map { at, value in
                NuxMachineC.NuxMachineNamedValue(name: views[1 + 2 * at], value: value.value.carried(views[2 + 2 * at]))
            }
            return carried.withUnsafeBufferPointer { carried in
                nux_machine_start_with(handle, views[0], carried.baseAddress, carried.count, now,
                                       &declined, &droppedLines)
            }
        }
        dropped = NuxMachineStrings.copy(droppedLines) ?? ""
        if status == NuxMachineStatus.declined {
            // The reason is a static string: it does not expire.
            let text = NuxMachineStrings.copy(declined)
            var reason: UInt32 = 0
            let read = nux_machine_declined_reason(handle, &reason)
            // 0 is no reason: the header writes it only when there is none to
            // read. A reason that cannot be read stays on the safe side.
            if read == NuxMachineStatus.ok, reason != 0, reason < UInt32(NUX_MACHINE_DECLINED_WRONG) {
                throw NuxMachineError.notStarted(text)
            }
            throw NuxMachineError.declined(text)
        }
        return try delivered(status)
    }

    /// The person closed the presented instance `instance` with a system
    /// gesture.
    package func closed(instance: UInt64, now: Int64) throws -> [NuxMachineRow] {
        try delivered(nux_machine_closed(handle, instance, now))
    }

    /// The host cannot go on with the open record, for the reason `fault`.
    /// The rows end the session: a dismiss with no reason, then an end in
    /// that fault. With no record open this throws `noRecord`.
    package func hostFault(_ fault: NuxMachineHostFault) throws -> [NuxMachineRow] {
        try delivered(nux_machine_host_fault(handle, fault.code))
    }

    /// Deliver `gesture` on the presentation at `index` of what is shown,
    /// bottom first, at `now`: what it did, and the rows it left. The
    /// machine works the answer out again here, so it may differ from what
    /// [`swipeWould`] last said; a host acts on what it did. A press or a
    /// close replaces the rows; a swipe that stays delivers nothing, and
    /// gives none (the session's rows are still the last call's).
    package func swipe(at index: Int, _ gesture: NuxMachineSwipeGesture, now: Int64) throws
        -> (did: NuxMachineSwipeWould, rows: [NuxMachineRow])
    {
        var did: UInt32 = 0
        let rows = try delivered(nux_machine_swipe(handle, index, gesture.carried, now, &did))
        let answer = try NuxMachineSwipeWould(did)
        return (answer, answer == .stays ? [] : rows)
    }

    /// Deliver the address of a link the person opened at `now`: whether
    /// it was taken, and the rows it left. It is taken while a record is
    /// open and [`navigateWould`] says so: the root's `on navigate` hears
    /// the location as one step, which replaces the rows. One not taken
    /// delivers nothing, and gives no rows (the session's rows are still the
    /// last call's). An ended record takes nothing.
    package func navigate(to address: String, now: Int64) throws -> (taken: Bool, rows: [NuxMachineRow]) {
        var taken = false
        let status = Array(address.utf8).withUnsafeBufferPointer { bytes in
            nux_machine_navigate(handle, bytes.baseAddress, bytes.count, now, &taken)
        }
        let rows = try delivered(status)
        return (taken, taken ? rows : [])
    }

    /// The reply to the send `call` into a mutation: the fields of its
    /// declaration's answer type, or the failure that kept it from one.
    package func reply(_ call: NuxMachineCallID, _ reply: NuxMachineReply, now: Int64) throws
        -> [NuxMachineRow]
    {
        let id = NuxMachineC.NuxMachineCallId(record: call.record, generation: call.generation, counter: call.counter)
        let status: UInt32
        switch reply {
        case .answer(let fields):
            status = NuxMachineStrings.lend(fields.map(\.lentText)) { views in
                let values = zip(fields, views).map { field, text in field.carried(text) }
                return values.withUnsafeBufferPointer { values in
                    nux_machine_reply(handle, id, values.baseAddress, values.count, nil, now)
                }
            }
        case .failure(let failure):
            status = NuxMachineStrings.lend([failure.reason, failure.message]) { views in
                var carried = NuxMachineC.NuxMachineFailure(code: failure.code.carried, reason: views[0], message: views[1])
                return nux_machine_reply(handle, id, nil, 0, &carried, now)
            }
        }
        return try delivered(status)
    }

    /// The moment the record asked for (its last `wake at`) has come.
    package func wake(now: Int64) throws -> [NuxMachineRow] {
        try delivered(nux_machine_wake(handle, now))
    }

    /// The person is in the app (`here` true) or has left it, at `now`. A
    /// session starts with her here, and the same value again does nothing.
    /// Leaving tells an open record she is away. Coming back first delivers
    /// each wake the record asked for at or before `now`, at its own moment
    /// and with her still away, then tells the record she is here; the rows
    /// are every step's, in order. With no record open the session keeps the
    /// value for the next start.
    package func presence(here: Bool, now: Int64) throws -> [NuxMachineRow] {
        let rows = try delivered(nux_machine_presence(handle, here, now))
        toldLock.withLock { toldNow.here = here }
        return rows
    }

    /// Whether nothing else is in the way on the device, at `now`
    /// (`nux_machine_clear`): false while another Experience's page is
    /// showing. With no record open the session keeps it for the next start.
    package func clear(_ clear: Bool, now: Int64) throws -> [NuxMachineRow] {
        let rows = try delivered(nux_machine_clear(handle, clear, now))
        toldLock.withLock { toldNow.clear = clear }
        return rows
    }

    /// Whether the device has a connection, at `now` (`nux_machine_online`).
    /// Say it before the first start and whenever it changes.
    package func online(_ online: Bool, now: Int64) throws -> [NuxMachineRow] {
        let rows = try delivered(nux_machine_online(handle, online, now))
        toldLock.withLock { toldNow.online = online }
        return rows
    }

    /// Metadata for every `resource` declared by the plan
    /// (`nux_machine_resource_count`, `nux_machine_resource_info`).
    package func resources() throws -> [NuxMachineResourceInfo] {
        var count = 0
        try NuxMachineError.check(nux_machine_resource_count(handle, &count))
        return try (0..<count).map { index in
            var name = NuxMachineC.NuxMachineStr(ptr: nil, len: 0)
            var rawKind: UInt32 = 0
            var optional = false
            var rawPlace: UInt32 = 0
            var hostSettable = false
            try NuxMachineError.check(
                nux_machine_resource_info(
                    handle, index, &name, &rawKind, &optional, &rawPlace, &hostSettable
                )
            )
            guard let kind = NuxMachineValueKind(cKind: rawKind) else {
                throw NuxMachineError.unknownAnswer(rawKind)
            }
            return NuxMachineResourceInfo(
                name: NuxMachineStrings.copy(name) ?? "",
                valueKind: kind,
                isOptional: optional,
                place: NuxMachinePlace(rawValue: rawPlace) ?? .unknown,
                isHostSettable: hostSettable
            )
        }
    }

    /// Sets a host-supplied `resource client` named `name` to a scalar
    /// `NuxMachineValue` at `now` (`nux_machine_set_resource`), pre-start or
    /// reactively while a record is open.
    package func setResource(name: String, value: NuxMachineValue, now: Int64) throws -> [NuxMachineRow] {
        let status = NuxMachineStrings.lend([name, value.lentText]) { views in
            nux_machine_set_resource(handle, views[0], value.carried(views[1]), now)
        }
        return try delivered(status)
    }

    /// Sets a host-supplied `resource client` named `name` from UTF-8 JSON
    /// `json` at `now` (`nux_machine_set_resource_json`), pre-start or
    /// reactively while a record is open.
    package func setResourceJSON(name: String, json: String, now: Int64) throws -> [NuxMachineRow] {
        let status = NuxMachineStrings.lend([name, json]) { views in
            nux_machine_set_resource_json(handle, views[0], views[1], now)
        }
        return try delivered(status)
    }

    /// The person's clock is now `clock`, at `now` (`nux_machine_clock`):
    /// each `next HH:MM` is read on it. Hand one in before the first start,
    /// and again when her time zone changes. The session holds `clock` until
    /// another is handed in.
    package func clock(_ clock: PrimerClock, now: Int64) throws -> [NuxMachineRow] {
        let box = NuxMachineClockBox(clock)
        var carried = NuxMachineC.NuxMachineClock(
            struct_size: UInt32(MemoryLayout<NuxMachineC.NuxMachineClock>.size),
            context: Unmanaged.passUnretained(box).toOpaque(),
            next_time_of_day: { context, after, hour, minute, at in
                guard let context, let at else { return false }
                let box = Unmanaged<NuxMachineClockBox>.fromOpaque(context).takeUnretainedValue()
                guard let moment = box.clock.next(after: after, hour: hour, minute: minute) else { return false }
                at.pointee = moment
                return true
            })
        let status = nux_machine_clock(handle, &carried, now)
        // The session holds this clock from here whatever the call returned
        // after taking it; one it refused is never asked, so holding it
        // too is harmless.
        if status != UInt32(NUX_MACHINE_CLOCK_DOES_NOT_FIT) { heldClock = box }
        return try delivered(status)
    }

    /// The client's environment is now `environment`. Told once before the
    /// first start, so the first frame is drawn in it, and again whenever it
    /// changes. With a record open it is delivered to the record, as a wake
    /// is, and what follows it is written in each presentation's next
    /// round; the same environment again writes nothing. With none open the
    /// session keeps it and leaves no rows.
    package func environment(_ environment: NuxMachineEnvironment, now: Int64) throws -> [NuxMachineRow] {
        let status = environment.withCarried { carried in
            nux_machine_environment(handle, &carried, now)
        }
        return try delivered(status)
    }

    /// The presented instance `instance` is now shown in `place`: told for
    /// each presentation before its first frame, and again whenever its
    /// insets or its size change. It is delivered to the record, as a close
    /// is, and what follows it is written in that presentation's next
    /// round; the same place again writes nothing, and a place writes
    /// nothing on another presentation. A presentation told none has no
    /// insets and no size. The place leaves with its presentation: one told
    /// for an instance the record no longer presents is `unknownInstance`.
    package func place(_ place: NuxMachineScreenPlace, for instance: UInt64, now: Int64) throws -> [NuxMachineRow] {
        var carried = place.carried
        return try delivered(nux_machine_place(handle, instance, &carried, now))
    }

    // MARK: Reads

    /// The rows the last call that delivered something left.
    package func rows() throws -> [NuxMachineRow] {
        var count = 0
        try NuxMachineError.check(nux_machine_effect_count(handle, &count))
        return try (0..<count).map(row)
    }

    /// Whether a record is open: one has started, it has not ended, and no
    /// fault has ended the session.
    package func recordOpen() throws -> Bool {
        var open = false
        try NuxMachineError.check(nux_machine_record_open(handle, &open))
        return open
    }

    /// Whether the open native record is currently waiting for a hosted
    /// `surface="web"` session to complete or cancel (`nux_machine_is_waiting_web_surface`).
    package func isWaitingWebSurface() throws -> Bool {
        var waiting = false
        try NuxMachineError.check(nux_machine_is_waiting_web_surface(handle, &waiting))
        return waiting
    }

    /// Resumes an open native session from a completed hosted `surface="web"`
    /// session onto native route `route` (`nux_machine_web_surface_resume`).
    package func webSurfaceResume(
        route: String,
        params: [String] = [],
        stateJSON: String = "",
        mode: NuxMachineWebReturnMode = .replace,
        now: Int64
    ) throws -> [NuxMachineRow] {
        let status: UInt32 = NuxMachineStrings.lend([route, stateJSON] + params) { views in
            let routeView = views[0]
            let stateView = stateJSON.isEmpty
                ? NuxMachineC.NuxMachineStr(ptr: nil, len: 0)
                : views[1]
            let paramViews = Array(views.dropFirst(2))
            if paramViews.isEmpty {
                return nux_machine_web_surface_resume(
                    handle, routeView, nil, 0, stateView, mode.carried, now
                )
            }
            return paramViews.withUnsafeBufferPointer { buffer in
                nux_machine_web_surface_resume(
                    handle, routeView, buffer.baseAddress, buffer.count, stateView, mode.carried, now
                )
            }
        }
        return try delivered(status)
    }

    /// Cancels a pending hosted `surface="web"` handoff, rolling back slots
    /// changed by the transition step and leaving the held native route mounted
    /// (`nux_machine_web_surface_cancel`).
    package func webSurfaceCancel(now: Int64) throws -> [NuxMachineRow] {
        try delivered(nux_machine_web_surface_cancel(handle, now))
    }

    /// What is shown: the record's presented stack, bottom first, each
    /// with its identity, its route, how it is presented and the native
    /// page it is drawn in, and what each swipe a host lets a person make
    /// on it would do now: down on a sheet, and back from the edge on a
    /// page shown as a push (every push but the first entry, which arrives
    /// as a cover). A row drawn inside the page beneath it has no detents
    /// and no swipe of its own. Empty before the first start, once the
    /// record has ended, and once a fault has ended the session.
    package func presented() throws -> [NuxMachinePresented] {
        var count = 0
        try NuxMachineError.check(nux_machine_presented_count(handle, &count))
        return try (0..<count).map { index in
            var journey: UInt64 = 0
            var instance: UInt64 = 0
            var route = NuxMachineC.NuxMachineStr(ptr: nil, len: 0)
            var presentation: UInt32 = 0
            try NuxMachineError.check(
                nux_machine_presented(handle, index, &journey, &instance, &route, &presentation))
            // The route is copied before the next call lends anything else.
            let name = NuxMachineStrings.copy(route) ?? ""
            let how = NuxMachinePresentation(rawValue: presentation) ?? .unknown
            let shown = NuxMachineShown(journey: journey, instance: instance)
            let page = try nativePage(for: shown)
            let bottom = page == shown
            return NuxMachinePresented(
                shown: shown,
                route: name,
                presentation: how,
                detents: bottom ? try detents(at: index) : [],
                swipeDown: bottom && how == .sheet ? try swipeWould(at: index, .down) : nil,
                swipeBack: bottom && how == .push && index > 0 ? try swipeWould(at: index, .back) : nil,
                page: page,
                systemBars: sceneSystemBars(for: shown),
                canvas: bottom ? sceneCanvas(for: shown) : 0)
        }
    }

    /// Lightweight allocation-free membership check for whether the session's
    /// presented stack currently contains `shown`, without copying route strings
    /// or querying detents, swipe rules, system bars, or canvas color.
    package func containsPresented(_ shown: NuxMachineShown) throws -> Bool {
        var count = 0
        try NuxMachineError.check(nux_machine_presented_count(handle, &count))
        for index in 0..<count {
            var journey: UInt64 = 0
            var instance: UInt64 = 0
            var route = NuxMachineC.NuxMachineStr(ptr: nil, len: 0)
            var presentation: UInt32 = 0
            try NuxMachineError.check(
                nux_machine_presented(handle, index, &journey, &instance, &route, &presentation))
            if journey == shown.journey && instance == shown.instance {
                return true
            }
        }
        return false
    }

    /// The heights the presentation at `index` of what is shown may rest
    /// at, in the order its row of the router's table writes them: none
    /// when the row writes none, and for every presentation of a plan with
    /// `routes`.
    package func detents(at index: Int) throws -> [NuxMachineDetent] {
        var count = 0
        try NuxMachineError.check(nux_machine_presented_detent_count(handle, index, &count))
        return try (0..<count).map { nth in
            var kind: UInt32 = 0
            var value: Double = 0
            try NuxMachineError.check(nux_machine_presented_detent(handle, index, nth, &kind, &value))
            return try NuxMachineDetent(kind: kind, value: value)
        }
    }

    /// What `gesture` on the presentation at `index` of what is shown,
    /// bottom first, would do now. For a swipe down, `index` is the sheet
    /// dragged, and the machine reads the page on top of it. Reads only:
    /// it delivers nothing and leaves the rows as they are.
    package func swipeWould(at index: Int, _ gesture: NuxMachineSwipeGesture) throws -> NuxMachineSwipeWould {
        var does: UInt32 = 0
        try NuxMachineError.check(nux_machine_swipe_would(handle, index, gesture.carried, &does))
        return try NuxMachineSwipeWould(does)
    }

    /// Whether the address of a link the person opened would be taken: the
    /// root hears `navigate`, and the address matches a route's path or the
    /// routes have a `notfound` row. `address` is the path, then an
    /// optional `?query`, not percent-decoded, with no scheme or domain.
    /// The answer depends on the plan alone, never on the record. Reads
    /// only: it delivers nothing and leaves the rows as they are.
    package func navigateWould(_ address: String) throws -> Bool {
        var takes = false
        let status = Array(address.utf8).withUnsafeBufferPointer { bytes in
            nux_machine_navigate_would(handle, bytes.baseAddress, bytes.count, &takes)
        }
        try NuxMachineError.check(status)
        return takes
    }

    /// The route presented on top and its instance, or none.
    package func topRoute() throws -> (route: String, instance: UInt64)? {
        var has = false
        var route = NuxMachineC.NuxMachineStr(ptr: nil, len: 0)
        var instance: UInt64 = 0
        try NuxMachineError.check(nux_machine_top_route(handle, &has, &route, &instance))
        return has ? (NuxMachineStrings.copy(route) ?? "", instance) : nil
    }

    /// The value of the root slot named `name` in the record.
    package func slot(_ name: String) throws -> NuxMachineValue {
        var value = NuxMachineC.NuxMachineValue(kind: 0, boolean: false, number: 0, text: NuxMachineC.NuxMachineStr(ptr: nil, len: 0))
        let status = NuxMachineStrings.lend([name]) { views in
            nux_machine_slot(handle, views[0], &value)
        }
        try NuxMachineError.check(status)
        return try NuxMachineValue(value)
    }

    // MARK: The driver path

    /// The engine's records of the plan's views, copied.
    package func sceneRecords() throws -> Data {
        var bytes: UnsafePointer<UInt8>?
        var length = 0
        try NuxMachineError.check(nux_machine_scene_records(handle, &bytes, &length))
        guard let bytes else { return Data() }
        return Data(bytes: bytes, count: length)
    }

    /// Whether the plan carries non-empty compiled scene records, without
    /// copying the scene buffer.
    package func hasSceneRecords() throws -> Bool {
        var bytes: UnsafePointer<UInt8>?
        var length = 0
        try NuxMachineError.check(nux_machine_scene_records(handle, &bytes, &length))
        return bytes != nil && length > 0
    }

    /// The artboard the presentation `shown` is drawn in, by its position
    /// among the records' artboards: the records' page, the same for every
    /// presentation. The presentation's component is the page's row keyed
    /// by its instance, which its driver's first round mounts.
    package func sceneArtboard(for shown: NuxMachineShown) throws -> Int {
        var artboard = 0
        try NuxMachineError.check(nux_machine_scene_artboard(handle, shown.journey, shown.instance, &artboard))
        return artboard
    }

    /// The color the presented surface is cleared to before each draw: its
    /// component's canvas. 0, a clear surface, when the plan gives none.
    package func sceneCanvas(for presented: NuxMachinePresented) -> UInt32 {
        sceneCanvas(for: presented.shown)
    }

    package func sceneCanvas(for shown: NuxMachineShown) -> UInt32 {
        var argb: UInt32 = 0
        let status = nux_machine_scene_canvas(handle, shown.journey, shown.instance, &argb)
        return status == NuxMachineStatus.ok ? argb : 0
    }

    /// Resolves effective status bar and home indicator appearance for `shown`
    /// via `nux_machine_scene_system_bars` when the linked `NuxMachineC` ABI
    /// provides it (PRMP v36+ / `nux-apple-v0.16.1+`). Uses a direct link-time
    /// C symbol reference under `NUX_MACHINE_SCENE_SYSTEM_BARS` so release
    /// `-dead_strip` always retains it from the static `Nux.xcframework`
    /// archive, while falling back cleanly to `nil` on pre-v36 binaries.
    package func sceneSystemBars(for shown: NuxMachineShown) -> NuxMachineSystemBars? {
        #if NUX_MACHINE_SCENE_SYSTEM_BARS
        var raw = NuxMachineC.NuxMachineSystemBars(
            status_light_ink: false,
            status_visible: true,
            home_light_ink: false,
            home_auto_hide: false
        )
        let status = nux_machine_scene_system_bars(handle, shown.journey, shown.instance, &raw)
        guard status == NuxMachineStatus.ok else { return nil }
        return NuxMachineSystemBars(
            statusLightInk: raw.status_light_ink,
            statusVisible: raw.status_visible,
            homeLightInk: raw.home_light_ink,
            homeAutoHide: raw.home_auto_hide
        )
        #else
        return nil
        #endif
    }

    /// The records' assets, in the order the records hold them (an asset's
    /// index here is its position, the ordinal the engine's import takes),
    /// and what the host fills each with: the platform's upright font,
    /// first when some upright text has no face of its own, and its italic
    /// font next when some italic text has none; then each face a text
    /// draws in, once, by its file's path in the folder; then each picture
    /// once, by its path; then each video once, by its path. Empty when no
    /// view shows text, a picture or a video. A kind this module does not
    /// know is an answer it does not know, naming the kind: the header grew.
    package func sceneAssets() throws -> [NuxMachineSceneAsset] {
        var count = 0
        try NuxMachineError.check(nux_machine_scene_asset_count(handle, &count))
        return try (0..<count).map { position -> NuxMachineSceneAsset in
            var kind: UInt32 = 0
            var path = NuxMachineC.NuxMachineStr(ptr: nil, len: 0)
            try NuxMachineError.check(nux_machine_scene_asset(handle, position, &kind, &path))
            switch kind {
            case NuxMachineStatus.assetPlatformFont:
                return .platformFont(.normal)
            case NuxMachineStatus.assetPlatformFontItalic:
                return .platformFont(.italic)
            case NuxMachineStatus.assetFont:
                guard let path = NuxMachineStrings.copy(path) else { throw NuxMachineError.assetDoesNotFit }
                return .font(path: path)
            case NuxMachineStatus.assetPicture:
                guard let path = NuxMachineStrings.copy(path) else { throw NuxMachineError.assetDoesNotFit }
                return .picture(path: path)
            case NuxMachineStatus.assetVideo:
                guard let path = NuxMachineStrings.copy(path) else { throw NuxMachineError.assetDoesNotFit }
                return .video(path: path)
            case NuxMachineStatus.assetScript:
                guard let path = NuxMachineStrings.copy(path) else { throw NuxMachineError.assetDoesNotFit }
                return .script(path: path)
            case NuxMachineStatus.assetShader:
                guard let path = NuxMachineStrings.copy(path) else { throw NuxMachineError.assetDoesNotFit }
                return .shader(path: path)
            case NuxMachineStatus.assetModel3d:
                guard let path = NuxMachineStrings.copy(path) else { throw NuxMachineError.assetDoesNotFit }
                return .model3d(path: path)
            case NuxMachineStatus.assetAudio:
                guard let path = NuxMachineStrings.copy(path) else { throw NuxMachineError.assetDoesNotFit }
                return .audio(path: path)
            default:
                throw NuxMachineError.unknownAnswer(kind)
            }
        }
    }

    /// Whether the linked `NuxMachineC` ABI provides
    /// `nux_machine_scene_component_artboard_count` and
    /// `nux_machine_scene_component_artboard`.
    package static var supportsSceneComponentArtboards: Bool {
        #if NUX_MACHINE_SCENE_COMPONENT_ARTBOARDS
        true
        #else
        false
        #endif
    }

    /// How many distinct `Input<Component>` artboards this session's plan
    /// references (`nux_machine_scene_component_artboard_count`), or `0` on
    /// runtimes predating `NUX_MACHINE_SCENE_COMPONENT_ARTBOARDS`.
    package func sceneComponentArtboardCount() throws -> Int {
        #if NUX_MACHINE_SCENE_COMPONENT_ARTBOARDS
        var count = 0
        try NuxMachineError.check(nux_machine_scene_component_artboard_count(handle, &count))
        return count
        #else
        return 0
        #endif
    }

    /// Referenced `Input<Component>` artboards (`"nux:component:<id>"`) in
    /// deterministic topological dependency order, materialized in the session's
    /// current environment with `fallbackWidth` / `fallbackHeight` when a
    /// component omits an authored root point size.
    ///
    /// Copies both borrowed C views (`out_name`, `out_nxcb`) before each
    /// subsequent call on the session (`nux_machine.h`, Rule 3). Returns `[]`
    /// on runtimes predating `NUX_MACHINE_SCENE_COMPONENT_ARTBOARDS`.
    package func sceneComponentArtboards(
        fallbackWidth: Float = 390,
        fallbackHeight: Float = 844
    ) throws -> [NuxMachineComponentArtboard] {
        #if NUX_MACHINE_SCENE_COMPONENT_ARTBOARDS
        var count = 0
        try NuxMachineError.check(nux_machine_scene_component_artboard_count(handle, &count))
        guard count > 0 else { return [] }
        var artboards: [NuxMachineComponentArtboard] = []
        artboards.reserveCapacity(count)
        for index in 0..<count {
            var rawName = NuxMachineC.NuxMachineStr(ptr: nil, len: 0)
            var width: Float = 0
            var height: Float = 0
            var rawNxcb: UnsafePointer<UInt8>?
            var nxcbLen = 0
            try NuxMachineError.check(
                nux_machine_scene_component_artboard(
                    handle,
                    index,
                    fallbackWidth,
                    fallbackHeight,
                    &rawName,
                    &width,
                    &height,
                    &rawNxcb,
                    &nxcbLen
                )
            )
            guard let name = NuxMachineStrings.copy(rawName), !name.isEmpty else {
                throw NuxMachineError.noArtboard
            }
            let nxcb: Data
            if nxcbLen > 0 {
                guard let rawNxcb else {
                    throw NuxMachineError.nullArgument
                }
                nxcb = Data(bytes: rawNxcb, count: nxcbLen)
            } else {
                nxcb = Data()
            }
            artboards.append(
                NuxMachineComponentArtboard(
                    name: name,
                    width: width,
                    height: height,
                    nxcb: nxcb
                )
            )
        }
        return artboards
        #else
        _ = (fallbackWidth, fallbackHeight)
        return []
        #endif
    }

    /// Declared intrinsic pixel dimensions of the asset at `position` (`0, 0` when unset or non-media).
    package func sceneAssetDimensions(at position: Int) throws -> (width: UInt32, height: UInt32) {
        var width: UInt32 = 0
        var height: UInt32 = 0
        try NuxMachineError.check(nux_machine_scene_asset_dimensions(handle, position, &width, &height))
        return (width, height)
    }

    /// Sorted, deduplicated original global asset ordinals (`0..<sceneAssets().count`)
    /// required by `route` (including routes reachable via `Presentation::in_scene()`
    /// transitions: `fade`, `none`, and `custom`), via `nux_machine_scene_screen_assets`.
    /// Throws `NuxMachineError.outOfRange` when `route` is not declared by the plan.
    package func sceneScreenAssets(for route: String) throws -> [Int] {
        try NuxMachineStrings.lend([route]) { views in
            var total = 0
            try NuxMachineError.check(
                nux_machine_scene_screen_assets(handle, views[0], nil, 0, &total)
            )
            guard total > 0 else { return [] }
            var ordinals = [Int](repeating: 0, count: total)
            var written = 0
            try NuxMachineError.check(
                ordinals.withUnsafeMutableBufferPointer { buffer in
                    nux_machine_scene_screen_assets(
                        handle, views[0], buffer.baseAddress, buffer.count, &written
                    )
                }
            )
            return Array(ordinals.prefix(min(written, ordinals.count)))
        }
    }

    /// Whether the session holds scene writes for the presentation `shown`
    /// that no round of its driver has applied yet, written by any delivery,
    /// a round of another presentation's driver included. Such a
    /// presentation's player owes a step (`nux_machine.h`, THE DRIVER PATH,
    /// step 8). Throws `ended` once the session has ended and
    /// `unknownInstance` for a presentation it does not show.
    package func holdsWrites(for shown: NuxMachineShown) throws -> Bool {
        var holds = false
        try NuxMachineError.check(nux_machine_scene_holds_writes(handle, shown.journey, shown.instance, &holds))
        return holds
    }

    /// The moment a driver's later rounds step the machine at, until a call
    /// hands in another. Delivers nothing; the rows stay as they are.
    package func setNow(_ now: Int64) throws {
        try NuxMachineError.check(nux_machine_set_now(handle, now))
    }

    /// A driver for the native page whose bottom entry is `shown`, whose
    /// rounds write through the engine's twelve functions `writers`. One per
    /// player, and a new one for each native page; the page's rows are
    /// driven by it too. Throws `inAPage` for a row.
    package func sceneDriver(for shown: NuxMachineShown, writers: NuxieNativeSceneWriterFunctions) throws
        -> NuxieNativePlayerDriver
    {
        var calls = Self.writerCalls(writers)
        var driver = NuxMachineC.NuxMachinePlayerDriver()
        try NuxMachineError.check(nux_machine_scene_driver(handle, shown.journey, shown.instance, &calls, &driver))
        guard let drive = unsafeBitCast(driver.drive, to: UnsafeRawPointer?.self) else {
            throw NuxMachineError.nullArgument
        }
        return NuxieNativePlayerDriver(context: driver.context, drive: drive,
                                       release: unsafeBitCast(driver.release, to: UnsafeRawPointer?.self))
    }

    /// The scene writer table handed to `nux_machine_scene_driver`: each
    /// field takes the engine function in `writers` with the layout the
    /// header gives it. The machine refuses a table with any field NULL.
    static func writerCalls(_ writers: NuxieNativeSceneWriterFunctions) -> NuxMachineC.NuxMachineSceneWriterCalls {
        var calls = NuxMachineC.NuxMachineSceneWriterCalls()
        calls.set_number = unsafeBitCast(writers.setNumber, to: type(of: calls.set_number))
        calls.set_unsigned = unsafeBitCast(writers.setUnsigned, to: type(of: calls.set_unsigned))
        calls.set_bool = unsafeBitCast(writers.setBool, to: type(of: calls.set_bool))
        calls.set_color = unsafeBitCast(writers.setColor, to: type(of: calls.set_color))
        calls.set_text = unsafeBitCast(writers.setText, to: type(of: calls.set_text))
        calls.reset = unsafeBitCast(writers.reset, to: type(of: calls.reset))
        calls.mount_row = unsafeBitCast(writers.mountRow, to: type(of: calls.mount_row))
        calls.remove_row = unsafeBitCast(writers.removeRow, to: type(of: calls.remove_row))
        calls.move_row = unsafeBitCast(writers.moveRow, to: type(of: calls.move_row))
        calls.mount_row_from = unsafeBitCast(
            writers.mountRowFrom, to: type(of: calls.mount_row_from))
        calls.set_row_input_number = unsafeBitCast(
            writers.setRowInputNumber, to: type(of: calls.set_row_input_number))
        calls.apply_commands = unsafeBitCast(
            writers.applyCommands, to: type(of: calls.apply_commands))
        return calls
    }

    // MARK: Rows inside a page

    /// The native page the presentation `shown` is drawn in, by its bottom
    /// entry: `shown` itself for a page's own bottom entry, and for a row
    /// that has left, the page it left. Throws `unknownInstance` for a
    /// presentation neither shown nor leaving a page still shown.
    package func nativePage(for shown: NuxMachineShown) throws -> NuxMachineShown {
        var bottom: UInt64 = 0
        try NuxMachineError.check(nux_machine_scene_native_page(handle, shown.journey, shown.instance, &bottom))
        return NuxMachineShown(journey: shown.journey, instance: bottom)
    }

    /// The key the row of the presentation `shown` is mounted by in the
    /// page's keyed list, as the engine's row step and keyed collapse take
    /// it. The bytes are the session's; a host compares them only for
    /// equality.
    package func rowKey(for shown: NuxMachineShown) throws -> Data {
        var buffer = [UInt8](repeating: 0, count: 32)
        var length = 0
        let first = buffer.withUnsafeMutableBufferPointer { out in
            nux_machine_scene_row_key(handle, shown.journey, shown.instance, out.baseAddress, out.count, &length)
        }
        if first == NuxMachineStatus.ok { return Data(buffer[0..<min(length, buffer.count)]) }
        guard first == NuxMachineStatus.outOfRange else {
            try NuxMachineError.check(first)
            return Data()
        }
        // The key is longer than the first guess: ask again at its length.
        buffer = [UInt8](repeating: 0, count: length)
        try NuxMachineError.check(buffer.withUnsafeMutableBufferPointer { out in
            nux_machine_scene_row_key(handle, shown.journey, shown.instance, out.baseAddress, out.count, &length)
        })
        return Data(buffer[0..<min(length, buffer.count)])
    }

    /// The name of the page's keyed list, the list the engine's keyed
    /// collapse takes. Throws `noArtboard` when no view is drawn.
    package func pageList() throws -> String {
        var name = NuxMachineC.NuxMachineStr(ptr: nil, len: 0)
        try NuxMachineError.check(nux_machine_scene_page_list(handle, &name))
        return NuxMachineStrings.copy(name) ?? ""
    }

    /// Hold `phase` for the row of the presentation `shown`, applied in its
    /// page's next round, and clear the half it last said had ended.
    /// Allowed for a row that has left. An entering or an exiting write
    /// chooses the step the row plays ([`rowStep(for:)`]), and an idle
    /// write ends it. Whether anything was held: false for a row that cuts
    /// and for a page's own bottom entry, which is the one answer a host
    /// waits on.
    package func rowPhase(_ phase: NuxMachineRowPhase, for shown: NuxMachineShown) throws -> Bool {
        var held = false
        try NuxMachineError.check(
            nux_machine_scene_row_phase(handle, shown.journey, shown.instance, phase.carried, &held))
        return held
    }

    /// The half of its step the row of the presentation `shown` said had
    /// ended since its phase was last written, or none.
    package func rowHalf(for shown: NuxMachineShown) throws -> NuxMachineRowHalf? {
        var done = false
        var half: UInt32 = 0
        try NuxMachineError.check(nux_machine_scene_row_half(handle, shown.journey, shown.instance, &done, &half))
        guard done else { return nil }
        switch half {
        case NuxMachineStatus.halfEntered: return .entered
        case NuxMachineStatus.halfExited: return .exited
        default: throw NuxMachineError.unknownAnswer(half)
        }
    }

    /// The step the row of the presentation `shown` plays inside its page,
    /// shown or left: the one its last entering or exiting phase write
    /// chose. Read after that write; before it, the step that write would
    /// choose now. A page's own bottom entry cuts. The session chooses, the
    /// environment's Reduce Motion among what it reads; the host only plays
    /// what it is told. A `move` step's other row carries the same `journey`
    /// as `shown`, and its name is copied at once, since the session lends it
    /// only until the next call. A fade that fills `other` and `name`
    /// carries (`fadeCarrying`); one that leaves `other` 0 and `name` empty
    /// is the plain fade.
    package func rowStep(for shown: NuxMachineShown) throws -> NuxMachineRowStep {
        var out = NuxMachineC.NuxMachineRowStep()
        out.struct_size = UInt32(MemoryLayout<NuxMachineC.NuxMachineRowStep>.size)
        try NuxMachineError.check(nux_machine_scene_row_step(handle, shown.journey, shown.instance, &out))
        switch out.style {
        case NuxMachineStatus.rowStepCut:
            return .cut
        case NuxMachineStatus.rowStepFade where out.other != 0 || out.name.ptr != nil:
            return .fadeCarrying(other: NuxMachineShown(journey: shown.journey, instance: out.other),
                                 name: NuxMachineStrings.copy(out.name) ?? "",
                                 enteringMilliseconds: Int64(out.entering_ms), exitingMilliseconds: Int64(out.exiting_ms))
        case NuxMachineStatus.rowStepFade:
            return .fade(enteringMilliseconds: Int64(out.entering_ms), exitingMilliseconds: Int64(out.exiting_ms))
        case NuxMachineStatus.rowStepMove:
            return .move(other: NuxMachineShown(journey: shown.journey, instance: out.other),
                         name: NuxMachineStrings.copy(out.name) ?? "", lengthMilliseconds: Int64(out.length_ms))
        default:
            throw NuxMachineError.unknownAnswer(out.style)
        }
    }

    /// Say the step of the row of the presentation `shown` has begun, at
    /// `now`: called right after the engine accepted the begin of a step
    /// between two rows, naming the arriving row going forward and the
    /// leaving row on Back, and never after a refused begin. Each living
    /// instance the step carries takes its state and its fields' text to the
    /// use it went into. It delivers: the rows it gives replace the
    /// session's, none when the step carries nothing, so the rows of the
    /// call before it are read first. A carry that ends the session throws
    /// `faulted` with its rows (`nux_machine.h`, `nux_machine_scene_row_begun`).
    package func rowBegun(_ shown: NuxMachineShown, now: Int64) throws -> [NuxMachineRow] {
        try delivered(nux_machine_scene_row_begun(handle, shown.journey, shown.instance, now))
    }

    /// Say the row of the presentation `shown`, popped from a page still
    /// shown, has left it: the page's next round removes its row, and the
    /// session forgets it. Throws `unknownInstance` for a presentation
    /// still shown, or one that left no page still shown.
    package func rowLeft(_ shown: NuxMachineShown) throws {
        try NuxMachineError.check(nux_machine_scene_row_left(handle, shown.journey, shown.instance))
    }

    // MARK: Islands

    /// How many islands the presentation `shown` has, as the session holds
    /// them (`nux_machine.h`, ISLANDS): one per `input` it shows while it
    /// is the top of its native page, and none for a row not yet mounted,
    /// a presentation beneath the top, or a row leaving.
    package func islandCount(for shown: NuxMachineShown) throws -> Int {
        var count = 0
        try NuxMachineError.check(nux_machine_scene_island_count(handle, shown.journey, shown.instance, &count))
        return count
    }

    /// The island at `index` of the presentation `shown`. Its addresses are
    /// copied out at once, since the session lends them only until its next
    /// call that steps or reports.
    ///
    /// Passes an extended `NuxMachineIsland` buffer large enough to receive
    /// trailing `field_created_id`, `placeholder_created_id`, and `control_kind`
    /// fields while staying ABI-compatible with earlier struct sizes.
    package func island(at index: Int, for shown: NuxMachineShown) throws -> NuxMachineIsland {
        let layout = NuxMachineSceneObjects.islandLayout
        return try withUnsafeTemporaryAllocation(byteCount: layout.bufferSize, alignment: layout.alignment) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            raw.storeBytes(of: UInt32(layout.bufferSize), as: UInt32.self)
            let status = nux_machine_scene_island(
                handle,
                shown.journey,
                shown.instance,
                index,
                raw.baseAddress!.assumingMemoryBound(to: NuxMachineC.NuxMachineIsland.self)
            )
            try NuxMachineError.check(status)
            return try NuxMachineSceneObjects.decodeIsland(from: UnsafeRawBufferPointer(raw))
        }
    }

    /// Live evaluated state of the platform island at `index` of `shown`,
    /// including all live `option` rows when `controlKind == .select` and
    /// declarative `focusDesired` when provided by the linked `NuxMachineC` ABI.
    package func islandState(at index: Int, for shown: NuxMachineShown) throws -> NuxMachineIslandState {
        let layout = NuxMachineSceneObjects.islandStateLayout
        let (rawState, focusDesired) = try withUnsafeTemporaryAllocation(
            byteCount: layout.bufferSize,
            alignment: layout.alignment
        ) { raw -> (NuxMachineC.NuxMachineIslandState, Bool?) in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            raw.storeBytes(of: UInt32(layout.bufferSize), as: UInt32.self)
            try NuxMachineError.check(
                nux_machine_scene_island_state(
                    handle,
                    shown.journey,
                    shown.instance,
                    index,
                    raw.baseAddress!.assumingMemoryBound(to: NuxMachineC.NuxMachineIslandState.self)
                )
            )
            let header = raw.load(as: NuxMachineC.NuxMachineIslandState.self)
            let writtenSize = Int(header.struct_size)
            let decodedFocus: Bool?
            if writtenSize >= layout.focusDesiredMinSize {
                switch raw.load(fromByteOffset: layout.focusDesiredOffset, as: UInt8.self) {
                case 1: decodedFocus = false
                case 2: decodedFocus = true
                default: decodedFocus = nil
                }
            } else {
                decodedFocus = nil
            }
            return (header, decodedFocus)
        }
        guard let controlKind = NuxMachineIslandControlKind(rawValue: rawState.control_kind) else {
            throw NuxMachineError.unknownAnswer(UInt32(rawState.control_kind))
        }
        let label = NuxMachineStrings.copy(ptr: rawState.label, len: rawState.label_len) ?? ""
        let placeholder = NuxMachineStrings.copy(ptr: rawState.placeholder, len: rawState.placeholder_len)
        let selectValue = NuxMachineStrings.copy(ptr: rawState.select_value, len: rawState.select_value_len)
        let sliderStep = rawState.has_slider_step ? rawState.slider_step : nil
        var options: [NuxMachineIslandOption] = []
        options.reserveCapacity(rawState.option_count)
        for optionIndex in 0..<rawState.option_count {
            var rawOption = NuxMachineC.NuxMachineIslandOption()
            rawOption.struct_size = UInt32(MemoryLayout<NuxMachineC.NuxMachineIslandOption>.size)
            try NuxMachineError.check(
                nux_machine_scene_island_option(
                    handle, shown.journey, shown.instance, index, optionIndex, &rawOption
                )
            )
            let optionValue = NuxMachineStrings.copy(ptr: rawOption.value, len: rawOption.value_len) ?? ""
            let optionLabel = NuxMachineStrings.copy(ptr: rawOption.label, len: rawOption.label_len) ?? ""
            options.append(NuxMachineIslandOption(
                value: optionValue,
                label: optionLabel,
                disabled: rawOption.disabled
            ))
        }
        return NuxMachineIslandState(
            controlKind: controlKind,
            disabled: rawState.disabled,
            checked: rawState.checked,
            sliderValue: rawState.slider_value,
            sliderMin: rawState.slider_min,
            sliderMax: rawState.slider_max,
            sliderStep: sliderStep,
            label: label,
            placeholder: placeholder,
            selectValue: selectValue,
            options: options,
            focusDesired: focusDesired
        )
    }

    /// How many engine-drawn `input` fields (`appearance="custom"`) the
    /// presentation `shown` has (top presentation only, matching islands).
    package func drawnFieldCount(for shown: NuxMachineShown) throws -> Int {
        var count = 0
        try NuxMachineError.check(
            nux_machine_scene_drawn_field_count(handle, shown.journey, shown.instance, &count)
        )
        return count
    }

    /// The engine-drawn `input` field at `index` of `shown`.
    package func drawnField(at index: Int, for shown: NuxMachineShown) throws -> NuxMachineDrawnFieldDescriptor {
        var raw = NuxMachineC.NuxMachineDrawnField()
        raw.struct_size = UInt32(MemoryLayout<NuxMachineC.NuxMachineDrawnField>.size)
        try NuxMachineError.check(
            nux_machine_scene_drawn_field(handle, shown.journey, shown.instance, index, &raw)
        )
        return try NuxMachineSceneObjects.decodeDrawnField(raw)
    }

    /// Hands a person's act in a platform control over an island to the machine.
    /// What it writes lands in the presentation's next round.
    package func control(_ edit: NuxMachineControl, field: NuxieNativeSceneObject, for shown: NuxMachineShown,
                         now: Int64) throws -> [NuxMachineRow] {
        #if !NUX_MACHINE_CONTROL_BLUR
        if case .blur = edit { return [] }
        #endif
        if case .slide(let value) = edit, !value.isFinite {
            throw NuxMachineError.controlDoesNotFit
        }
        let status: UInt32 = NuxMachineSceneObjects.lend(field) { object in
            switch edit {
            case .change(let text):
                let bytes = Array(text.utf8)
                return bytes.withUnsafeBufferPointer { bytes in
                    nux_machine_control(handle, shown.journey, shown.instance, object,
                                        UInt32(NUX_MACHINE_CONTROL_CHANGE), bytes.baseAddress, bytes.count, now)
                }
            case .submit:
                return nux_machine_control(handle, shown.journey, shown.instance, object,
                                           UInt32(NUX_MACHINE_CONTROL_SUBMIT), nil, 0, now)
            case .press:
                return nux_machine_control(handle, shown.journey, shown.instance, object,
                                           UInt32(NUX_MACHINE_CONTROL_PRESS), nil, 0, now)
            case .toggle(let isOn):
                let bytes = Array((isOn ? "true" : "false").utf8)
                return bytes.withUnsafeBufferPointer { bytes in
                    nux_machine_control(handle, shown.journey, shown.instance, object,
                                        UInt32(NUX_MACHINE_CONTROL_TOGGLE), bytes.baseAddress, bytes.count, now)
                }
            case .slide(let value):
                let bytes = Array(Self.formatFiniteNumber(value).utf8)
                return bytes.withUnsafeBufferPointer { bytes in
                    nux_machine_control(handle, shown.journey, shown.instance, object,
                                        UInt32(NUX_MACHINE_CONTROL_SLIDE), bytes.baseAddress, bytes.count, now)
                }
            case .select(let value):
                let bytes = Array(value.utf8)
                return bytes.withUnsafeBufferPointer { bytes in
                    nux_machine_control(handle, shown.journey, shown.instance, object,
                                        UInt32(NUX_MACHINE_CONTROL_SELECT), bytes.baseAddress, bytes.count, now)
                }
            case .blur:
                #if NUX_MACHINE_CONTROL_BLUR
                return nux_machine_control(handle, shown.journey, shown.instance, object,
                                           UInt32(NUX_MACHINE_CONTROL_BLUR), nil, 0, now)
                #else
                return NuxMachineStatus.ok
                #endif
            }
        }
        return try delivered(status)
    }

    private static func formatFiniteNumber(_ value: Double) -> String {
        if value == 0 { return "0" }
        return String(value)
    }

    /// Forward a committed CSS `DragSource` swipe from the engine's step result
    /// (`nux_player_step_result_swipe`) on the native page whose bottom entry
    /// is `shown`, at `now` (`nux_machine_scene_swipe`). It is a call that
    /// delivers: it clears and replaces the session's effect rows, passes over
    /// an unarmed direction, a leaving row, or a row removed in the same step
    /// with `NUX_MACHINE_OK`, and holds any scene writes the swipe's action
    /// produces for the page's next round.
    package func sceneSwipe(
        _ object: NuxieNativeSceneObject,
        direction: NuxieNativeSwipeDirection,
        on shown: NuxMachineShown,
        now: Int64
    ) throws -> [NuxMachineRow] {
        let carriedDirection: UInt32
        switch direction {
        case .right: carriedDirection = UInt32(NUX_MACHINE_SCENE_SWIPE_RIGHT)
        case .left: carriedDirection = UInt32(NUX_MACHINE_SCENE_SWIPE_LEFT)
        case .down: carriedDirection = UInt32(NUX_MACHINE_SCENE_SWIPE_DOWN)
        case .up: carriedDirection = UInt32(NUX_MACHINE_SCENE_SWIPE_UP)
        }
        let status: UInt32 = NuxMachineSceneObjects.lend(object) { carried in
            nux_machine_scene_swipe(handle, shown.journey, shown.instance, carried, carriedDirection, now)
        }
        return try delivered(status)
    }

    /// Deliver a tap on a pressable element from the engine's step result
    /// (`nux_machine_scene_press`), on the native page whose bottom entry is
    /// `shown`, at `now` (milliseconds since the Unix epoch).
    ///
    /// This call delivers: it clears and replaces the session's effect rows,
    /// so read and handle its returned rows before forwarding the next press.
    /// Any scene writes the press's action produces are held for the page's
    /// next round. Throws `unknownInstance` when the page is no longer shown
    /// and `faulted` with its rows when the press ends the session.
    package func scenePress(_ press: NuxieNativePress, on shown: NuxMachineShown, now: Int64) throws
        -> [NuxMachineRow]
    {
        let object = try NuxMachineSceneObjects.sceneObject(for: press)
        return try scenePress(object, on: shown, now: now)
    }

    /// Deliver a tap on `object` on the native page whose bottom entry is
    /// `shown`, at `now` (`nux_machine_scene_press`).
    package func scenePress(_ object: NuxieNativeSceneObject, on shown: NuxMachineShown, now: Int64) throws
        -> [NuxMachineRow]
    {
        let status = NuxMachineSceneObjects.lend(object) { lent in
            nux_machine_scene_press(handle, shown.journey, shown.instance, lent, now)
        }
        return try delivered(status)
    }

    /// Deliver a slider track tap/drag from the engine's step result
    /// (`nux_machine_scene_slide`), with normalized position in `[0, 1]`.
    package func sceneSlide(_ press: NuxieNativePress, on shown: NuxMachineShown, now: Int64) throws
        -> [NuxMachineRow]
    {
        let object = try NuxMachineSceneObjects.sceneObject(for: press)
        return try sceneSlide(object, normalized: Double(press.value), on: shown, now: now)
    }

    /// Deliver a slider track tap/drag on `object` with normalized position
    /// in `[0, 1]` on the native page whose bottom entry is `shown`, at `now`.
    package func sceneSlide(
        _ object: NuxieNativeSceneObject,
        normalized: Double,
        on shown: NuxMachineShown,
        now: Int64
    ) throws -> [NuxMachineRow] {
        let status = NuxMachineSceneObjects.lend(object) { lent in
            nux_machine_scene_slide(handle, shown.journey, shown.instance, lent, normalized, now)
        }
        return try delivered(status)
    }

    /// Begin (or re-catch mid-settle) a Wake-Beneath Lazy-Commit interactive back
    /// or dismiss gesture on an in-scene `"custom"` or `"fade"` route
    /// (`nux_machine_presentation_begin_interactive`).
    package func presentationBeginInteractive(
        journey: UInt64,
        instance: UInt64,
        gesture: NuxMachineSwipeGesture
    ) throws -> Bool {
        var started = false
        try NuxMachineError.check(
            nux_machine_presentation_begin_interactive(handle, journey, instance, gesture.carried, &started)
        )
        return started
    }

    package func presentationBeginInteractive(
        for shown: NuxMachineShown,
        gesture: NuxMachineSwipeGesture
    ) throws -> Bool {
        try presentationBeginInteractive(journey: shown.journey, instance: shown.instance, gesture: gesture)
    }

    /// Drive an active interactive presentation at finger `progress`
    /// (`nux_machine_presentation_scrub`). Non-finite values throw
    /// `NuxMachineError.replyDoesNotFit`.
    package func presentationScrub(journey: UInt64, instance: UInt64, progress: Float) throws {
        try NuxMachineError.check(nux_machine_presentation_scrub(handle, journey, instance, progress))
    }

    package func presentationScrub(for shown: NuxMachineShown, progress: Float) throws {
        try presentationScrub(journey: shown.journey, instance: shown.instance, progress: progress)
    }

    /// Release an interactively scrubbed presentation to settle via analytical
    /// 3-regime damped spring (`nux_machine_presentation_release`).
    package func presentationRelease(
        journey: UInt64,
        instance: UInt64,
        commit: Bool,
        velocity: Float
    ) throws {
        try NuxMachineError.check(nux_machine_presentation_release(handle, journey, instance, commit, velocity))
    }

    package func presentationRelease(
        for shown: NuxMachineShown,
        commit: Bool,
        velocity: Float
    ) throws {
        try presentationRelease(journey: shown.journey, instance: shown.instance, commit: commit, velocity: velocity)
    }

    /// Force-settle any active interactive presentation (`nux_machine_presentation_force_settle_interactive`).
    package func presentationForceSettleInteractive() throws {
        try NuxMachineError.check(nux_machine_presentation_force_settle_interactive(handle))
    }

    /// Begin a native platform interactive transition fence (UIKit pop/sheet drag)
    /// (`nux_machine_presentation_begin_native_interactive`).
    package func presentationBeginNativeInteractive(journey: UInt64, instance: UInt64) throws {
        try NuxMachineError.check(nux_machine_presentation_begin_native_interactive(handle, journey, instance))
    }

    package func presentationBeginNativeInteractive(for shown: NuxMachineShown) throws {
        try presentationBeginNativeInteractive(journey: shown.journey, instance: shown.instance)
    }

    /// End a native platform interactive transition fence and flush queued external
    /// events in FIFO order (`nux_machine_presentation_end_native_interactive`).
    package func presentationEndNativeInteractive(journey: UInt64, instance: UInt64) throws {
        try NuxMachineError.check(nux_machine_presentation_end_native_interactive(handle, journey, instance))
    }

    package func presentationEndNativeInteractive(for shown: NuxMachineShown) throws {
        try presentationEndNativeInteractive(journey: shown.journey, instance: shown.instance)
    }

    /// Whether the linked `NuxMachineC` binary exports `nux_machine_presentation_settled`.
    package static var supportsPresentationSettled: Bool {
        #if NUX_MACHINE_PRESENTATION_SETTLED
        true
        #else
        false
        #endif
    }

    /// Report that the native presentation for `(journey, instance)` has settled
    /// on screen (`nux_machine_presentation_settled`). Flips `e.presented` to
    /// `true` and dispatches the route's `presentationend=` action at most once
    /// per mounted instance; stale, non-native, or duplicate calls are no-ops.
    ///
    /// Returns any host rows produced by `presentationend=` (and any drained
    /// descendants). No-op returning `[]` on runtimes predating
    /// `NUX_MACHINE_PRESENTATION_SETTLED`.
    @discardableResult
    package func presentationSettled(
        journey: UInt64,
        instance: UInt64,
        now: Int64
    ) throws -> [NuxMachineRow] {
        #if NUX_MACHINE_PRESENTATION_SETTLED
        return try delivered(nux_machine_presentation_settled(handle, journey, instance, now))
        #else
        _ = (journey, instance, now)
        return []
        #endif
    }

    @discardableResult
    package func presentationSettled(
        for shown: NuxMachineShown,
        now: Int64
    ) throws -> [NuxMachineRow] {
        try presentationSettled(journey: shown.journey, instance: shown.instance, now: now)
    }

    // MARK: Rows

    /// The rows of a call that delivered something. A call that ended the
    /// session still leaves its rows (the effects up to what it could not
    /// carry, then a dismiss and an end); they travel in the error.
    private func delivered(_ status: UInt32) throws -> [NuxMachineRow] {
        if status == NuxMachineStatus.faulted {
            throw NuxMachineError.faulted(rows: try rows())
        }
        try NuxMachineError.check(status)
        return try rows()
    }

    /// The arguments of the call row `index`, or the values of the save row
    /// `index`: `count` nodes in pre-order, each read by `node`, made into
    /// the named values they are, a shape's and a list's holding theirs.
    private func fields(count: (inout Int) -> UInt32,
                        node: (Int, inout NuxMachineC.NuxMachineArgument) -> UInt32) throws -> [NuxMachineField] {
        var total = 0
        try NuxMachineError.check(count(&total))
        var nodes: [(name: String, value: NuxMachineArgumentNode)] = []
        for at in 0..<total {
            var read = NuxMachineC.NuxMachineArgument(name: NuxMachineC.NuxMachineStr(ptr: nil, len: 0), kind: 0, boolean: false, number: 0,
                                          milliseconds: 0, text: NuxMachineC.NuxMachineStr(ptr: nil, len: 0), children: 0)
            try NuxMachineError.check(node(at, &read))
            nodes.append((NuxMachineStrings.copy(read.name) ?? "", try NuxMachineArgumentNode(read)))
        }
        var next = 0
        var fields: [NuxMachineField] = []
        while next < nodes.count { fields.append(try Self.field(nodes, at: &next)) }
        return fields
    }

    /// The field whose node is at `next`, with every node it holds; `next`
    /// moves past them.
    private static func field(_ nodes: [(name: String, value: NuxMachineArgumentNode)], at next: inout Int) throws
        -> NuxMachineField {
        guard next < nodes.count else { throw NuxMachineError.outOfRange }
        let (name, node) = nodes[next]
        next += 1
        switch node {
        case .leaf(let value):
            return NuxMachineField(name: name, value: value)
        case .shape(let children):
            var held: [NuxMachineField] = []
            for _ in 0..<children { held.append(try field(nodes, at: &next)) }
            return NuxMachineField(name: name, value: .shape(held))
        case .list(let children):
            var held: [NuxMachineArgumentValue] = []
            for _ in 0..<children { held.append(try field(nodes, at: &next).value) }
            return NuxMachineField(name: name, value: .list(held))
        }
    }

    private func row(_ index: Int) throws -> NuxMachineRow {
        var kind: UInt32 = 0
        try NuxMachineError.check(nux_machine_effect_kind(handle, index, &kind))
        switch kind {
        case NuxMachineStatus.rowPresent:
            var route = NuxMachineC.NuxMachineStr(ptr: nil, len: 0)
            var instance: UInt64 = 0
            var presentation: UInt32 = 0
            try NuxMachineError.check(nux_machine_effect_present(handle, index, &route, &instance, &presentation))
            return .present(route: NuxMachineStrings.copy(route) ?? "", instance: instance,
                            presentation: NuxMachinePresentation(rawValue: presentation) ?? .unknown)
        case NuxMachineStatus.rowPop:
            var instance: UInt64 = 0
            try NuxMachineError.check(nux_machine_effect_pop(handle, index, &instance))
            return .pop(instance: instance)
        case NuxMachineStatus.rowDismiss:
            var has = false
            var reason = NuxMachineC.NuxMachineStr(ptr: nil, len: 0)
            try NuxMachineError.check(nux_machine_effect_dismiss(handle, index, &has, &reason))
            return .dismiss(reason: has ? NuxMachineStrings.copy(reason) ?? "" : nil)
        case NuxMachineStatus.rowCall:
            var id = NuxMachineC.NuxMachineCallId(record: 0, generation: 0, counter: 0)
            var name = NuxMachineC.NuxMachineStr(ptr: nil, len: 0)
            var awaited = false
            var place: UInt32 = 0
            try NuxMachineError.check(nux_machine_effect_call(handle, index, &id, &name, &awaited, &place))
            let externName = NuxMachineStrings.copy(name) ?? ""
            var rawLibrary = NuxMachineC.NuxMachineStr(ptr: nil, len: 0)
            try NuxMachineError.check(nux_machine_row_call_library(handle, index, &rawLibrary))
            let library = rawLibrary.len > 0 ? NuxMachineStrings.copy(rawLibrary) : nil
            let arguments = try fields(
                count: { nux_machine_effect_call_argument_count(handle, index, &$0) },
                node: { nux_machine_effect_call_argument(handle, index, $0, &$1) })
            return .call(NuxMachineCall(
                id: NuxMachineCallID(record: id.record, generation: id.generation, counter: id.counter),
                externName: externName, library: library, awaited: awaited,
                place: NuxMachinePlace(rawValue: place) ?? .unknown, arguments: arguments))
        case NuxMachineStatus.rowSave:
            return .save(try fields(
                count: { nux_machine_effect_save_value_count(handle, index, &$0) },
                node: { nux_machine_effect_save_value(handle, index, $0, &$1) }))
        case NuxMachineStatus.rowWakeAt:
            var has = false
            var moment: Int64 = 0
            try NuxMachineError.check(nux_machine_effect_wake_at(handle, index, &has, &moment))
            return .wakeAt(has ? moment : nil)
        case NuxMachineStatus.rowEnd:
            var reason: UInt32 = 0
            var has = false
            var fault = NuxMachineC.NuxMachineStr(ptr: nil, len: 0)
            try NuxMachineError.check(nux_machine_effect_end(handle, index, &reason, &has, &fault))
            return .end(reason: NuxMachineEnding(rawValue: reason) ?? .unknown,
                        fault: has ? NuxMachineStrings.copy(fault) ?? "" : nil)
        case NuxMachineStatus.rowNote:
            var note: UInt32 = 0
            try NuxMachineError.check(nux_machine_effect_note(handle, index, &note))
            return .note(NuxMachineNote(rawValue: note) ?? .unknown)
        case NuxMachineStatus.rowHandOver:
            return .handOver
        case NuxMachineStatus.rowOpenWebSurface:
            return try readOpenWebSurfaceRow(index)
        case NuxMachineStatus.rowHaptic:
            var rawPreset = NuxMachineC.NuxMachineStr(ptr: nil, len: 0)
            try NuxMachineError.check(nux_machine_effect_haptic_preset(handle, index, &rawPreset))
            let preset = NuxMachineStrings.copy(rawPreset) ?? ""
            var intensity: Float = 0
            try NuxMachineError.check(nux_machine_effect_haptic_intensity(handle, index, &intensity))
            return .haptic(preset: preset, intensity: intensity)
        default:
            return .unknown(kind: kind)
        }
    }

    private func readOpenWebSurfaceRow(_ index: Int) throws -> NuxMachineRow {
        var rawRoute = NuxMachineC.NuxMachineStr(ptr: nil, len: 0)
        try NuxMachineError.check(nux_machine_effect_open_web_surface_route(handle, index, &rawRoute))
        let route = NuxMachineStrings.copy(rawRoute) ?? ""

        var rawQuery = NuxMachineC.NuxMachineStr(ptr: nil, len: 0)
        try NuxMachineError.check(nux_machine_effect_open_web_surface_query(handle, index, &rawQuery))
        let copiedQuery = NuxMachineStrings.copy(rawQuery) ?? ""
        let query = copiedQuery.isEmpty ? nil : copiedQuery

        var paramCount = 0
        try NuxMachineError.check(nux_machine_effect_open_web_surface_param_count(handle, index, &paramCount))
        var params: [String: String] = [:]
        params.reserveCapacity(paramCount)
        for paramIndex in 0..<paramCount {
            var rawName = NuxMachineC.NuxMachineStr(ptr: nil, len: 0)
            var rawValue = NuxMachineC.NuxMachineStr(ptr: nil, len: 0)
            try NuxMachineError.check(
                nux_machine_effect_open_web_surface_param(handle, index, paramIndex, &rawName, &rawValue)
            )
            let name = NuxMachineStrings.copy(rawName) ?? ""
            let value = NuxMachineStrings.copy(rawValue) ?? ""
            if !name.isEmpty {
                params[name] = value
            }
        }

        let persistedState = try fields(
            count: { nux_machine_effect_open_web_surface_state_count(handle, index, &$0) },
            node: { nux_machine_effect_open_web_surface_state_value(handle, index, $0, &$1) }
        )
        return .openWebSurface(
            NuxMachineOpenWebSurface(
                route: route,
                params: params,
                query: query,
                persistedState: persistedState
            )
        )
    }
}

/// One row of a call's effects, copied out of the session.
package enum NuxMachineRow: Equatable, Sendable {
    /// The machine presented this route as this instance. What is shown
    /// is read from the record ([`presented`]), not from this row.
    case present(route: String, instance: UInt64, presentation: NuxMachinePresentation)
    /// The machine popped this instance.
    case pop(instance: UInt64)
    /// The machine dismissed what was presented, with a reason or none.
    case dismiss(reason: String?)
    /// Perform an extern.
    case call(NuxMachineCall)
    /// Deliver a wake at this moment (milliseconds since the Unix epoch), or
    /// at none.
    case wakeAt(Int64?)
    /// The record has ended, for this reason, with the fault's code when the
    /// reason is a fault.
    case end(reason: NuxMachineEnding, fault: String?)
    /// A line for the person's log.
    case note(NuxMachineNote)
    /// This host cannot carry the record further.
    case handOver
    /// The step changed slots the record saves as she goes: their values
    /// now, each by its slot's name.
    case save([NuxMachineField])
    /// Navigation crossed onto a hosted `surface="web"` route: the machine holds
    /// the native stack in waiting mode and asks the host to open the web surface.
    case openWebSurface(NuxMachineOpenWebSurface)
    /// Ephemeral client haptic actuation (`NUX_MACHINE_ROW_HAPTIC`).
    case haptic(preset: String, intensity: Float)
    /// A row kind this module does not know: the header grew.
    case unknown(kind: UInt32)
}

/// Entry surface for a plan start entry (`NUX_MACHINE_ENTRY_SURFACE_*`).
package enum NuxMachineEntrySurface: UInt32, Equatable, Sendable {
    case client = 0
    case server = 1
    case web = 2
    case unknown = 0xFFFF_FFFF

    fileprivate init(cSurface: UInt32) {
        switch cSurface {
        case NuxMachineStatus.entrySurfaceClient: self = .client
        case NuxMachineStatus.entrySurfaceServer: self = .server
        case NuxMachineStatus.entrySurfaceWeb: self = .web
        default: self = .unknown
        }
    }
}

/// Navigation mode applied when resuming a native session from a hosted web surface
/// (`NUX_MACHINE_WEB_RETURN_*`).
package enum NuxMachineWebReturnMode: UInt32, Equatable, Sendable {
    case push = 0
    case replace = 1
    case go = 2

    fileprivate var carried: UInt32 {
        switch self {
        case .push: NuxMachineStatus.webReturnPush
        case .replace: NuxMachineStatus.webReturnReplace
        case .go: NuxMachineStatus.webReturnGo
        }
    }
}

/// Payload carried by `NUX_MACHINE_ROW_OPEN_WEB_SURFACE`.
package struct NuxMachineOpenWebSurface: Equatable, Sendable {
    package let route: String
    package let params: [String: String]
    package let query: String?
    package let persistedState: [NuxMachineField]

    package init(
        route: String,
        params: [String: String] = [:],
        query: String? = nil,
        persistedState: [NuxMachineField] = []
    ) {
        self.route = route
        self.params = params
        self.query = query
        self.persistedState = persistedState
    }
}

/// An entry of the plan that starts on an event a host sees: the event's
/// name, the side that starts it, and its entry surface.
package struct NuxMachineStart: Equatable, Sendable {
    package let event: String
    package let place: NuxMachinePlace
    package let surface: NuxMachineEntrySurface

    package init(
        event: String,
        place: NuxMachinePlace,
        surface: NuxMachineEntrySurface? = nil
    ) {
        self.event = event
        self.place = place
        if let surface {
            self.surface = surface
        } else {
            switch place {
            case .client: self.surface = .client
            case .server: self.surface = .server
            case .unknown: self.surface = .unknown
            }
        }
    }
}

/// One `track` the device made that the server has not taken, as the
/// session lists it ([`NuxMachineSession.tracks()`]): the send's id
/// (`record`, `generation`, `counter`), the moment it was made in
/// milliseconds since the Unix epoch on the device's clock, the event's
/// name, and her properties as the text of a JSON object, `{}` for none.
package struct NuxMachineTrack: Equatable, Sendable {
    package let record: UInt64
    package let generation: UInt32
    package let counter: UInt64
    package let at: Int64
    package let name: String
    package let properties: String

    package init(record: UInt64, generation: UInt32, counter: UInt64, at: Int64, name: String, properties: String) {
        self.record = record
        self.generation = generation
        self.counter = counter
        self.at = at
        self.name = name
        self.properties = properties
    }
}

/// One value of an event, by the name its `event` line gives it, as
/// [`NuxMachineSession.start`] hands it in.
package struct NuxMachineNamedValue: Equatable, Sendable {
    package let name: String
    package let value: NuxMachineValue

    package init(name: String, value: NuxMachineValue) {
        self.name = name
        self.value = value
    }
}

/// A named value a row carries: a call's argument, by its parameter's name,
/// or a slot a save row saves, by the slot's name. A shape's fields and a
/// map's keys are named the same way; a list's items are not named.
package struct NuxMachineField: Equatable, Sendable {
    package let name: String
    package let value: NuxMachineArgumentValue

    package init(name: String, value: NuxMachineArgumentValue) {
        self.name = name
        self.value = value
    }
}

/// A value a row carries (`NuxMachineArgument`).
package indirect enum NuxMachineArgumentValue: Equatable, Sendable {
    case bool(Bool)
    case number(Double)
    case text(String)
    /// An enum value, by its name.
    case enumeration(String)
    /// An optional that holds nothing.
    case nothing
    /// A duration, in whole milliseconds.
    case duration(Int64)
    /// A moment, in whole milliseconds since the Unix epoch.
    case moment(Int64)
    /// A shape's fields, or a map's keys, in order.
    case shape([NuxMachineField])
    case list([NuxMachineArgumentValue])
}

/// One node of a row's values as read, before the nodes it holds are
/// gathered into it.
private enum NuxMachineArgumentNode {
    case leaf(NuxMachineArgumentValue)
    case shape(children: Int)
    case list(children: Int)

    init(_ node: NuxMachineC.NuxMachineArgument) throws {
        switch node.kind {
        case NuxMachineStatus.valueBoolean: self = .leaf(.bool(node.boolean))
        case NuxMachineStatus.valueNumber: self = .leaf(.number(node.number))
        case NuxMachineStatus.valueText: self = .leaf(.text(NuxMachineStrings.copy(node.text) ?? ""))
        case NuxMachineStatus.valueEnum: self = .leaf(.enumeration(NuxMachineStrings.copy(node.text) ?? ""))
        case NuxMachineStatus.valueNone: self = .leaf(.nothing)
        case NuxMachineStatus.valueDuration: self = .leaf(.duration(node.milliseconds))
        case NuxMachineStatus.valueMoment: self = .leaf(.moment(node.milliseconds))
        case NuxMachineStatus.valueShape: self = .shape(children: node.children)
        case NuxMachineStatus.valueList: self = .list(children: node.children)
        default: throw NuxMachineError.valueNotCarried
        }
    }
}

/// The person's clock as the session holds it, for the C callback to reach.
private final class NuxMachineClockBox {
    let clock: PrimerClock
    init(_ clock: PrimerClock) { self.clock = clock }
}

/// An extern call's id: the record's number, its generation, and a number
/// from its counter. A reply names its call by it.
package struct NuxMachineCallID: Hashable, Sendable {
    package let record: UInt64
    package let generation: UInt32
    package let counter: UInt64

    package init(record: UInt64, generation: UInt32, counter: UInt64) {
        self.record = record
        self.generation = generation
        self.counter = counter
    }
}

/// One item the device has said and the server has not yet taken: its number
/// and the bytes to post (`nux_machine_report`).
package struct NuxMachineReport: Equatable, Sendable {
    package let number: UInt64
    package let bytes: Data

    package init(number: UInt64, bytes: Data) {
        self.number = number
        self.bytes = bytes
    }
}

/// Standalone `Said` item kinds returned by `nux_machine_report_said`
/// (`NUX_MACHINE_SAID_*`).
package enum NuxMachineSaidKind: UInt32, Equatable, Sendable {
    case word = 1
    case told = 2
    case start = 3
    case opened = 4
    case saved = 5
    case note = 6
    case send = 7
    case ending = 8

    fileprivate init?(cKind: UInt32) {
        switch cKind {
        case NuxMachineStatus.saidWord: self = .word
        case NuxMachineStatus.saidTold: self = .told
        case NuxMachineStatus.saidStart: self = .start
        case NuxMachineStatus.saidOpened: self = .opened
        case NuxMachineStatus.saidSaved: self = .saved
        case NuxMachineStatus.saidNote: self = .note
        case NuxMachineStatus.saidSend: self = .send
        case NuxMachineStatus.saidEnding: self = .ending
        default: return nil
        }
    }
}

/// One standalone `Said` report (`nux_machine_report_said`) for `POST /v1/sync`.
package struct NuxMachineSaidReport: Equatable, Sendable {
    package let number: UInt64
    package let kind: NuxMachineSaidKind
    package let bytes: Data

    package init(number: UInt64, kind: NuxMachineSaidKind, bytes: Data) {
        self.number = number
        self.kind = kind
        self.bytes = bytes
    }
}

/// Identity of the live copy currently held by a session (`nux_machine_held_copy`).
package struct NuxMachineHeldCopy: Equatable, Sendable {
    package let record: UInt64
    package let generation: UInt32
    package let entry: UInt32?

    package init(record: UInt64, generation: UInt32, entry: UInt32? = nil) {
        self.record = record
        self.generation = generation
        self.entry = entry
    }
}

/// Extern name and JSON arguments object for a pending server call
/// (`nux_machine_call_arrival_json`).
package struct NuxMachineCallArrivalJSON: Equatable, Sendable {
    package let send: String
    package let argumentsJSON: String

    package init(send: String, argumentsJSON: String) {
        self.send = send
        self.argumentsJSON = argumentsJSON
    }
}

/// A send into a mutation the copy still has out, and the bytes that ask the
/// server about it (`nux_machine_call_ask`).
package struct NuxMachineCallAsk: Equatable, Sendable {
    package let call: NuxMachineCallID
    package let bytes: Data

    package init(call: NuxMachineCallID, bytes: Data) {
        self.call = call
        self.bytes = bytes
    }
}

/// What the session made of the server's answer about a send
/// (`NUX_MACHINE_ASKED_*`).
package enum NuxMachineAsked: UInt32, Equatable, Sendable {
    /// It settled: its kept reply was delivered, and the rows are its step's.
    case replied = 0
    /// It is still out: nothing was delivered.
    case waits = 1
    /// It never arrived: nothing was delivered, and the host replies to it as
    /// to a call made with no connection.
    case offline = 2
}

/// A `call` row: perform the extern named `externName` (optionally declared in
/// `library`, or `nil` for a local Experience declaration) under `id`, where it
/// runs, with its arguments, each by its parameter's name in the
/// declaration's order; an awaited call waits for its reply.
package struct NuxMachineCall: Equatable, Sendable {
    package let id: NuxMachineCallID
    package let externName: String
    package let library: String?
    package let awaited: Bool
    package let place: NuxMachinePlace
    package let arguments: [NuxMachineField]

    package init(id: NuxMachineCallID, externName: String, library: String? = nil, awaited: Bool,
                 place: NuxMachinePlace, arguments: [NuxMachineField] = []) {
        self.id = id
        self.externName = externName
        self.library = library
        self.awaited = awaited
        self.place = place
        self.arguments = arguments
    }
}

/// Top-level Primer value kind (`NUX_MACHINE_VALUE_*`), as reported by
/// `nux_machine_resource_info`.
package enum NuxMachineValueKind: UInt32, Equatable, Sendable {
    case boolean = 1
    case number = 2
    case text = 3
    case enumeration = 4
    case nothing = 5
    case duration = 6
    case moment = 7
    case shape = 8
    case list = 9

    fileprivate init?(cKind: UInt32) {
        switch cKind {
        case NuxMachineStatus.valueBoolean: self = .boolean
        case NuxMachineStatus.valueNumber: self = .number
        case NuxMachineStatus.valueText: self = .text
        case NuxMachineStatus.valueEnum: self = .enumeration
        case NuxMachineStatus.valueNone: self = .nothing
        case NuxMachineStatus.valueDuration: self = .duration
        case NuxMachineStatus.valueMoment: self = .moment
        case NuxMachineStatus.valueShape: self = .shape
        case NuxMachineStatus.valueList: self = .list
        default: return nil
        }
    }
}

/// Metadata for a `resource` declared by a compiled plan
/// (`nux_machine_resource_info`).
package struct NuxMachineResourceInfo: Equatable, Sendable {
    package let name: String
    package let valueKind: NuxMachineValueKind
    package let isOptional: Bool
    package let place: NuxMachinePlace
    package let isHostSettable: Bool

    package init(
        name: String,
        valueKind: NuxMachineValueKind,
        isOptional: Bool,
        place: NuxMachinePlace,
        isHostSettable: Bool
    ) {
        self.name = name
        self.valueKind = valueKind
        self.isOptional = isOptional
        self.place = place
        self.isHostSettable = isHostSettable
    }
}

/// Pinned Ed25519 public key handed to `NuxMachineSignatureVerifier`.
package struct NuxMachinePinnedKey: Equatable, Sendable {
    /// Optional `keyId` filter (`nil` matches any `keyId`).
    package let keyId: String?
    /// Raw 32-byte Ed25519 public key.
    package let publicKey: Data

    package init(keyId: String? = nil, publicKey: Data) {
        self.keyId = keyId
        self.publicKey = publicKey
    }
}

/// Strict RFC 8032 Ed25519 signature and detached `nux.signature.v1` manifest
/// verifier backed directly by the Rust `nux-bundle-verify` C ABI
/// (`nux_machine_verify_ed25519_strict`, `nux_machine_verify_manifest_signature`).
package enum NuxMachineSignatureVerifier {
    /// Strictly verifies a 64-byte Ed25519 `signature` over `message` against
    /// raw 32-byte `publicKey`. Throws `NuxMachineError.keyInvalid` for malformed
    /// or weak/small-order public keys and `NuxMachineError.signatureInvalid` for
    /// non-canonical or invalid signatures.
    package static func verifyEd25519Strict(
        message: Data,
        signature: Data,
        publicKey: Data
    ) throws {
        guard publicKey.count == 32 else { throw NuxMachineError.keyInvalid }
        guard signature.count == 64 else { throw NuxMachineError.signatureInvalid }
        let msgBytes = Array(message)
        let sigBytes = Array(signature)
        let keyBytes = Array(publicKey)
        let status = msgBytes.withUnsafeBufferPointer { msg in
            sigBytes.withUnsafeBufferPointer { sig in
                keyBytes.withUnsafeBufferPointer { key in
                    nux_machine_verify_ed25519_strict(
                        msg.baseAddress, msg.count,
                        sig.baseAddress, sig.count,
                        key.baseAddress, key.count
                    )
                }
            }
        }
        try NuxMachineError.check(status)
    }

    /// Strictly verifies a detached `nux.signature.v1` JSON envelope
    /// (`signatureJSON`) against verbatim `manifestBytes` using
    /// `"nux-bundle-sig-v1\0" || manifestBytes` before parsing `manifest.json`.
    /// Returns the matching index into `pinnedKeys`.
    package static func verifyManifestSignature(
        manifestBytes: Data,
        signatureJSON: Data,
        pinnedKeys: [NuxMachinePinnedKey]
    ) throws -> Int {
        guard !pinnedKeys.isEmpty else { throw NuxMachineError.keyInvalid }
        for pin in pinnedKeys {
            guard pin.publicKey.count == 32 else { throw NuxMachineError.keyInvalid }
            if let keyId = pin.keyId, keyId.isEmpty {
                throw NuxMachineError.keyInvalid
            }
        }
        let manifestArray = Array(manifestBytes)
        let sigJSONArray = Array(signatureJSON)
        let keyIDs = pinnedKeys.map { $0.keyId ?? "" }
        var matchedIndex = 0
        let status: UInt32 = NuxMachineStrings.lend(keyIDs) { views in
            var rawPins: [NuxMachineC.NuxMachinePinnedKey] = []
            rawPins.reserveCapacity(pinnedKeys.count)
            for (index, pin) in pinnedKeys.enumerated() {
                var entry = NuxMachineC.NuxMachinePinnedKey()
                entry.key_id = pin.keyId != nil
                    ? views[index]
                    : NuxMachineC.NuxMachineStr(ptr: nil, len: 0)
                withUnsafeMutableBytes(of: &entry.public_key) { dest in
                    _ = pin.publicKey.copyBytes(to: dest)
                }
                rawPins.append(entry)
            }
            return manifestArray.withUnsafeBufferPointer { manifest in
                sigJSONArray.withUnsafeBufferPointer { sigJSON in
                    rawPins.withUnsafeBufferPointer { pins in
                        nux_machine_verify_manifest_signature(
                            manifest.baseAddress, manifest.count,
                            sigJSON.baseAddress, sigJSON.count,
                            pins.baseAddress, pins.count,
                            &matchedIndex
                        )
                    }
                }
            }
        }
        try NuxMachineError.check(status)
        return matchedIndex
    }
}

/// A value read out of the session.
package enum NuxMachineValue: Equatable, Sendable {
    case bool(Bool)
    case number(Double)
    case text(String)
    /// An enum value, by its name.
    case enumeration(String)
    /// An optional that holds nothing.
    case nothing

    fileprivate init(_ value: NuxMachineC.NuxMachineValue) throws {
        switch value.kind {
        case NuxMachineStatus.valueBoolean: self = .bool(value.boolean)
        case NuxMachineStatus.valueNumber: self = .number(value.number)
        case NuxMachineStatus.valueText: self = .text(NuxMachineStrings.copy(value.text) ?? "")
        case NuxMachineStatus.valueEnum: self = .enumeration(NuxMachineStrings.copy(value.text) ?? "")
        case NuxMachineStatus.valueNone: self = .nothing
        default: throw NuxMachineError.valueNotCarried
        }
    }

    /// The text a reply lends the interface for this value: its own for a
    /// text or an enum value, none otherwise.
    fileprivate var lentText: String {
        switch self {
        case .text(let text), .enumeration(let text): text
        case .bool, .number, .nothing: ""
        }
    }

    /// This value as a reply's field, with `text` the string lent for it.
    fileprivate func carried(_ text: NuxMachineC.NuxMachineStr) -> NuxMachineC.NuxMachineValue {
        let none = NuxMachineC.NuxMachineStr(ptr: nil, len: 0)
        return switch self {
        case .bool(let value):
            NuxMachineC.NuxMachineValue(kind: NuxMachineStatus.valueBoolean, boolean: value, number: 0, text: none)
        case .number(let value):
            NuxMachineC.NuxMachineValue(kind: NuxMachineStatus.valueNumber, boolean: false, number: value, text: none)
        case .text:
            NuxMachineC.NuxMachineValue(kind: NuxMachineStatus.valueText, boolean: false, number: 0, text: text)
        case .enumeration:
            NuxMachineC.NuxMachineValue(kind: NuxMachineStatus.valueEnum, boolean: false, number: 0, text: text)
        case .nothing:
            NuxMachineC.NuxMachineValue(kind: NuxMachineStatus.valueNone, boolean: false, number: 0, text: none)
        }
    }
}

/// The reply to a send into a mutation, as a store gives it.
package enum NuxMachineReply: Equatable, Sendable {
    /// The answer: the fields of the declaration's answer type, in its
    /// order, each as a slot is read out (an enum's by its value's name).
    case answer([NuxMachineValue])
    /// No answer, and why: what the store met before it could answer.
    case failure(NuxMachineFailure)
}

/// Why a send into a mutation got no answer: a code, a short reason for the
/// program and a message for the person.
package struct NuxMachineFailure: Equatable, Sendable {
    package let code: NuxMachineFailureCode
    package let reason: String
    package let message: String

    package init(code: NuxMachineFailureCode, reason: String, message: String) {
        self.code = code
        self.reason = reason
        self.message = message
    }
}

/// The failure codes of `nux_machine.h`, by the names a program reads.
package enum NuxMachineFailureCode: String, Sendable {
    /// The store could not be reached.
    case offline
    /// The store did not answer in time.
    case timeout
    /// The store turned the call away.
    case refused
    /// The store's answer did not have the declared shape.
    case shape
    /// Any other error.
    case error

    fileprivate var carried: UInt32 {
        switch self {
        case .offline: UInt32(NUX_MACHINE_FAILURE_OFFLINE)
        case .timeout: UInt32(NUX_MACHINE_FAILURE_TIMEOUT)
        case .refused: UInt32(NUX_MACHINE_FAILURE_REFUSED)
        case .shape: UInt32(NUX_MACHINE_FAILURE_SHAPE)
        case .error: UInt32(NUX_MACHINE_FAILURE_ERROR)
        }
    }
}

package enum NuxMachinePresentation: UInt32, Sendable {
    case push = 0, sheet = 1, cover = 2, fade = 3, none = 4, custom = 5
    case unknown = 0xFFFF_FFFF
}

/// A row's phase in a step inside its page, which the row's own state
/// machine plays: arriving, at rest, or leaving.
package enum NuxMachineRowPhase: Sendable {
    case idle, entering, exiting

    fileprivate var carried: UInt32 {
        switch self {
        case .idle: NuxMachineStatus.phaseIdle
        case .entering: NuxMachineStatus.phaseEntering
        case .exiting: NuxMachineStatus.phaseExiting
        }
    }
}

/// The half of a row's step its state machine said had ended.
package enum NuxMachineRowHalf: Equatable, Sendable {
    case entered, exited
}

/// The step a row plays inside its page, as the session chose it, with
/// the lengths a host's watchdog waits on.
package enum NuxMachineRowStep: Equatable, Sendable {
    /// Nothing plays: the row's calls are one batch with no wait. A `none`
    /// row, a page's own bottom entry and a row arriving beneath another
    /// cut.
    case cut
    /// The plain fade, on a row step, each half as long as given.
    case fade(enteringMilliseconds: Int64, exitingMilliseconds: Int64)
    /// The plain fade of a step that carries, chosen with Reduce Motion on:
    /// first the step `name` between the row and `other`, begun, said to
    /// have begun ([`NuxMachineSession.rowBegun(_:now:)`]) and ended at
    /// once, so what it carries lands with no motion; then the fade, each
    /// half as long as given. `other` is the row a `move` step would name.
    case fadeCarrying(other: NuxMachineShown, name: String, enteringMilliseconds: Int64,
                      exitingMilliseconds: Int64)
    /// A named step between the row and `other`, another row of its page:
    /// the row beneath as it arrives, the row it returns to as it leaves.
    /// What the two components name with the same `id` flies from one to
    /// the other while the rest of the row fades.
    case move(other: NuxMachineShown, name: String, lengthMilliseconds: Int64)
}

/// A height a sheet may rest at, as its row of the router's table writes
/// it: the system's medium and large, a height in points, a percent of the
/// height available, or the height of its content.
package enum NuxMachineDetent: Equatable, Sendable {
    case medium
    case large
    /// A height in points, finite and above zero.
    case points(Double)
    /// A percent of the height available, above zero and at most 100.
    case percent(Double)
    case fitContent

    fileprivate init(kind: UInt32, value: Double) throws {
        switch kind {
        case UInt32(NUX_MACHINE_DETENT_MEDIUM): self = .medium
        case UInt32(NUX_MACHINE_DETENT_LARGE): self = .large
        case UInt32(NUX_MACHINE_DETENT_POINTS): self = .points(value)
        case UInt32(NUX_MACHINE_DETENT_PERCENT): self = .percent(value)
        case UInt32(NUX_MACHINE_DETENT_FIT_CONTENT): self = .fitContent
        default: throw NuxMachineError.unknownAnswer(kind)
        }
    }
}

/// A swipe a host lets a person make on a presentation: down on a sheet,
/// or back from the edge on a pushed page.
package enum NuxMachineSwipeGesture: Equatable, Sendable {
    case down
    case back

    fileprivate var carried: UInt32 {
        switch self {
        case .down: UInt32(NUX_MACHINE_GESTURE_DOWN.rawValue)
        case .back: UInt32(NUX_MACHINE_GESTURE_BACK.rawValue)
        }
    }
}

/// What a swipe does, as the machine works it out: the presentation stays
/// and nothing is delivered, the control its row's `swipe=` names is
/// pressed (non-interactively when pressing it does not cleanly pop or
/// dismiss this presentation, or interactively when a read-only probe
/// verified it cleanly pops/dismisses), or the presentation closes. The
/// rule is the machine's; a host only asks it and acts on the answer.
package enum NuxMachineSwipeWould: Equatable, Sendable {
    case stays
    case presses
    case pressesInteractive
    case closes

    /// Whether UIKit may run its native 1:1 interactive edge-pop or sheet
    /// drag-down transition and deliver the swipe only on completion.
    package var runsNatively: Bool {
        switch self {
        case .closes, .pressesInteractive: true
        case .stays, .presses: false
        }
    }

    #if NUX_MACHINE_SWIPE_PRESSES_INTERACTIVE_HEADER
    private static let pressesInteractiveRawValue = UInt32(NUX_MACHINE_SWIPE_PRESSES_INTERACTIVE.rawValue)
    #else
    /// Matches `NUX_MACHINE_SWIPE_PRESSES_INTERACTIVE = 3` in `nux_machine.h`.
    private static let pressesInteractiveRawValue: UInt32 = 3
    #endif

    package init(_ answer: UInt32) throws {
        switch answer {
        case UInt32(NUX_MACHINE_SWIPE_STAYS.rawValue): self = .stays
        case UInt32(NUX_MACHINE_SWIPE_PRESSES.rawValue): self = .presses
        case UInt32(NUX_MACHINE_SWIPE_CLOSES.rawValue): self = .closes
        case Self.pressesInteractiveRawValue: self = .pressesInteractive
        default: throw NuxMachineError.unknownAnswer(answer)
        }
    }
}

package enum NuxMachinePlace: UInt32, Sendable {
    case client = 0, server = 1
    case unknown = 0xFFFF_FFFF
}

package enum NuxMachineEnding: UInt32, Sendable {
    case finished = 0, exited = 1, fault = 2
    case unknown = 0xFFFF_FFFF
}

package enum NuxMachineNote: UInt32, Sendable {
    case started = 0, shown = 1, ended = 2
    case unknown = 0xFFFF_FFFF
}

/// The phone's eleven text styles, in the order the header numbers them
/// (`NUX_MACHINE_TEXT_STYLE_*`). A page's `font=title1` draws its text at
/// the size and weight the environment gives Title 1.
package enum NuxMachineTextStyle: Int, CaseIterable, Sendable {
    case largeTitle, title1, title2, title3, headline, body, callout, subheadline, footnote, caption1, caption2

    /// The style's place in the environment's two lists, as the header
    /// names it.
    fileprivate var slot: Int {
        switch self {
        case .largeTitle: Int(NUX_MACHINE_TEXT_STYLE_LARGE_TITLE)
        case .title1: Int(NUX_MACHINE_TEXT_STYLE_TITLE1)
        case .title2: Int(NUX_MACHINE_TEXT_STYLE_TITLE2)
        case .title3: Int(NUX_MACHINE_TEXT_STYLE_TITLE3)
        case .headline: Int(NUX_MACHINE_TEXT_STYLE_HEADLINE)
        case .body: Int(NUX_MACHINE_TEXT_STYLE_BODY)
        case .callout: Int(NUX_MACHINE_TEXT_STYLE_CALLOUT)
        case .subheadline: Int(NUX_MACHINE_TEXT_STYLE_SUBHEADLINE)
        case .footnote: Int(NUX_MACHINE_TEXT_STYLE_FOOTNOTE)
        case .caption1: Int(NUX_MACHINE_TEXT_STYLE_CAPTION1)
        case .caption2: Int(NUX_MACHINE_TEXT_STYLE_CAPTION2)
        }
    }
}

/// The client's environment, as a session is told it: what is the same for
/// every presentation of the session, the scheme, whether the app places
/// its own text fields, the person's text size and the size and weight of
/// each of the phone's text styles at that setting. Where each
/// presentation is shown is its own ([`NuxMachineScreenPlace`]).
package struct NuxMachineEnvironment: Equatable, Sendable {
    /// Whether the client shows in the dark scheme.
    package var dark: Bool
    /// Whether this app places its own text fields on input islands. While
    /// it is false, the Experience draws its fields itself.
    package var platformControls: Bool = false
    /// The person's body text size, in points: one `rem` of the session's
    /// pages. 17 at an iPhone's default size, and larger or smaller as the
    /// person sets it.
    package var textSize: Double
    /// Each text style's size, in points, one for each of
    /// [`NuxMachineTextStyle`] in its order.
    package var styleSizes: [Double]
    /// Each text style's weight, as CSS numbers it (400 regular, 600
    /// semibold), one for each of [`NuxMachineTextStyle`] in its order.
    package var styleWeights: [Double]
    /// Whether the person asked the phone to reduce motion. The session
    /// reads it to choose a `move` row's step, which then plays the plain
    /// fade with nothing flying; a host tells it and never chooses by it.
    package var reduceMotion: Bool = false
    /// Whether the person asked the phone to reduce transparency
    /// (`UIAccessibility.isReduceTransparencyEnabled`). Forwarded directly to
    /// each `NuxPlayer` via `nux_player_set_reduce_transparency` so
    /// `backdrop-filter` falls back cleanly without breaking machine C-ABI layout.
    package var reduceTransparency: Bool = false
    /// The person's BCP-47 locale tag (e.g. `"en-US"`), normalized with `-`.
    package var locale: String
    /// The host platform identifier (`"ios"`).
    package var platform: String
    /// Whether this device hardware supports haptic playback (`device.supportsHaptics`).
    package var supportsHaptics: Bool = false

    /// An iPhone's sizes at the default text size setting, the machine's own
    /// when it is told none.
    package static let defaultStyleSizes: [Double] = [34, 28, 22, 20, 17, 17, 16, 15, 13, 12, 11]
    /// An iPhone's weights at the default setting: regular, and `headline`
    /// semibold. The machine's own when it is told none.
    package static let defaultStyleWeights: [Double] = [400, 400, 400, 400, 600, 400, 400, 400, 400, 400, 400]
    /// The default platform string sent by the iOS SDK.
    package static let defaultPlatform = "ios"

    /// Normalizes a Foundation locale identifier (e.g. `"en_US"` or
    /// `"en_US@calendar=japanese"`) into a valid BCP-47 tag.
    package static func normalizeLocaleTag(_ identifier: String) -> String {
        if #available(iOS 16, macOS 13, *) {
            let bcp47 = Locale.identifier(.bcp47, from: identifier)
            if !bcp47.isEmpty {
                return bcp47
            }
        }
        let base = identifier.split(separator: "@", maxSplits: 1).first.map(String.init) ?? identifier
        return base.replacingOccurrences(of: "_", with: "-")
    }

    /// The device's current BCP-47 locale tag.
    package static var defaultLocale: String {
        normalizeLocaleTag(Locale.current.identifier)
    }

    /// An environment with the scheme and the text size given, and each
    /// style as given, or as an iPhone draws it at the default setting.
    package init(
        dark: Bool,
        textSize: Double,
        styleSizes: [Double] = defaultStyleSizes,
        styleWeights: [Double] = defaultStyleWeights,
        locale: String = defaultLocale,
        platform: String = defaultPlatform,
        supportsHaptics: Bool = false
    ) {
        let count = NuxMachineTextStyle.allCases.count
        precondition(styleSizes.count == count && styleWeights.count == count,
                     "an environment has one size and one weight for each of the \(count) text styles")
        self.dark = dark
        self.textSize = textSize
        self.styleSizes = styleSizes
        self.styleWeights = styleWeights
        self.locale = Self.normalizeLocaleTag(locale)
        self.platform = platform
        self.supportsHaptics = supportsHaptics
    }

    /// Lends `locale` and `platform` as live UTF-8 slices for the duration of
    /// `body` so C calls never see dangling string pointers. Internal, not
    /// file-private, so the machine suite can inspect the carried C struct.
    func withCarried<Result>(_ body: (inout NuxMachineC.NuxMachineEnvironment) throws -> Result) rethrows -> Result {
        try NuxMachineStrings.lend([locale, platform]) { views in
            var carried = NuxMachineC.NuxMachineEnvironment()
            carried.struct_size = UInt32(MemoryLayout<NuxMachineC.NuxMachineEnvironment>.size)
            carried.dark = dark
            carried.platform_controls = platformControls
            carried.text_size = textSize
            Self.fill(&carried.style_sizes, with: styleSizes)
            Self.fill(&carried.style_weights, with: styleWeights)
            carried.reduce_motion = reduceMotion
            carried.locale = views[0]
            carried.platform = views[1]
            carried.supports_haptics = supportsHaptics
            return try body(&carried)
        }
    }

    /// Write each style's number into the header's fixed list of
    /// `NUX_MACHINE_TEXT_STYLE_COUNT` doubles, at the style's place.
    private static func fill<List>(_ list: inout List, with numbers: [Double]) {
        withUnsafeMutableBytes(of: &list) { bytes in
            let stride = MemoryLayout<Double>.stride
            precondition(bytes.count == Int(NUX_MACHINE_TEXT_STYLE_COUNT) * stride
                             && numbers.count == NuxMachineTextStyle.allCases.count,
                         "the header's text styles are not the eleven this file names")
            for style in NuxMachineTextStyle.allCases {
                bytes.storeBytes(of: numbers[style.rawValue], toByteOffset: style.slot * stride, as: Double.self)
            }
        }
    }
}

/// Where one presentation is shown, as a session is told it: its safe
/// area's four insets, and the size available to it, all in points. A
/// presentation's page reads its own (`env(safe-area-inset-top)` and the
/// rest), so a cover and a sheet over it can read different ones.
package struct NuxMachineScreenPlace: Equatable, Sendable {
    package var top: Double
    package var right: Double
    package var bottom: Double
    package var left: Double
    package var width: Double
    package var height: Double
    package var keyboardInsetHeight: Double

    package init(
        top: Double,
        right: Double,
        bottom: Double,
        left: Double,
        width: Double,
        height: Double,
        keyboardInsetHeight: Double = 0
    ) {
        self.top = top
        self.right = right
        self.bottom = bottom
        self.left = left
        self.width = width
        self.height = height
        self.keyboardInsetHeight = keyboardInsetHeight
    }

    /// The place as the header lays it out: the one place the struct is
    /// made.
    fileprivate var carried: NuxMachineC.NuxMachinePlace {
        NuxMachineC.NuxMachinePlace(
            struct_size: UInt32(MemoryLayout<NuxMachineC.NuxMachinePlace>.size),
            inset_top: top,
            inset_right: right,
            inset_bottom: bottom,
            inset_left: left,
            width: width,
            height: height,
            keyboard_inset_height: keyboardInsetHeight)
    }
}

/// What a session was last told, and took, of where the person is, the
/// connection and whether the screen is clear ([`NuxMachineSession.told`]).
package struct NuxMachineTold: Equatable, Sendable {
    package var here: Bool?
    package var online: Bool?
    package var clear: Bool?

    package init(here: Bool? = nil, online: Bool? = nil, clear: Bool? = nil) {
        self.here = here
        self.online = online
        self.clear = clear
    }
}

/// A fault the host reports itself ([`NuxMachineSession.hostFault`]).
package enum NuxMachineHostFault: Equatable, Sendable {
    /// The first frame of what the record presents did not come: its files
    /// never arrived, and the person closed the loading screen.
    case firstFrameDeadline
    /// The host's engine deadline expired while stepping or rendering a frame.
    case engineDeadline

    fileprivate var code: UInt32 {
        switch self {
        case .firstFrameDeadline: UInt32(NUX_MACHINE_HOST_FAULT_FIRST_FRAME_DEADLINE)
        case .engineDeadline: UInt32(NUX_MACHINE_HOST_FAULT_ENGINE_DEADLINE)
        }
    }
}

/// What the host fills one asset of the compiled records with, as the
/// session lists them ([`NuxMachineSession.sceneAssets`]).
package enum NuxMachineSceneAsset: Equatable, Sendable {
    /// The face a text with no font of its own is drawn in: the
    /// platform's own, in the style the text asks for.
    case platformFont(NuxMachineFontStyle)
    /// A face a text draws in: the bytes of the folder's TTF or OTF file at
    /// `path`.
    case font(path: String)
    /// A picture: the bytes of the folder's file at `path`.
    case picture(path: String)
    /// A video: the bytes of the folder's MP4, MOV or WebM file at `path`.
    case video(path: String)
    /// A compiled Luau script payload for a canvas element at `path`.
    case script(path: String)
    /// A compiled shader payload loaded by a canvas script or declarative shader at `path`.
    case shader(path: String)
    /// A glTF 2.0 `.glb` 3D model payload for a `model3d` element at `path`.
    case model3d(path: String)
    /// An audio clip payload played by a `scene3d` controller via `scene:audio(...)` at `path`.
    case audio(path: String)
}

/// The two words `font-style` takes, as the system font cache takes them.
package enum NuxMachineFontStyle: String, Equatable, Sendable {
    case normal
    case italic
}

/// Which platform control a `NuxMachineIsland` describes (`NUX_MACHINE_ISLAND_CONTROL_*`).
package enum NuxMachineIslandControlKind: UInt8, Equatable, Sendable {
    case input = 0
    case button = 1
    case toggle = 2
    case slider = 3
    case select = 4
}

/// One live `option` of a platform `select` island (`NuxMachineIslandOption`).
package struct NuxMachineIslandOption: Equatable, Sendable {
    package let value: String
    package let label: String
    package let disabled: Bool

    package init(value: String, label: String, disabled: Bool = false) {
        self.value = value
        self.label = label
        self.disabled = disabled
    }
}

/// Live evaluated state of a platform control island (`NuxMachineIslandState`).
package struct NuxMachineIslandState: Equatable, Sendable {
    package let controlKind: NuxMachineIslandControlKind
    package let disabled: Bool
    package let checked: Bool
    package let sliderValue: Double
    package let sliderMin: Double
    package let sliderMax: Double
    package let sliderStep: Double?
    package let label: String
    package let placeholder: String?
    package let selectValue: String?
    package let options: [NuxMachineIslandOption]
    /// Declarative desired focus state (`focus=<boolean>`): `nil` when unbound.
    package let focusDesired: Bool?

    package init(
        controlKind: NuxMachineIslandControlKind,
        disabled: Bool = false,
        checked: Bool = false,
        sliderValue: Double = 0,
        sliderMin: Double = 0,
        sliderMax: Double = 1,
        sliderStep: Double? = nil,
        label: String = "",
        placeholder: String? = nil,
        selectValue: String? = nil,
        options: [NuxMachineIslandOption] = [],
        focusDesired: Bool? = nil
    ) {
        self.controlKind = controlKind
        self.disabled = disabled
        self.checked = checked
        self.sliderValue = sliderValue
        self.sliderMin = sliderMin
        self.sliderMax = sliderMax
        self.sliderStep = sliderStep
        self.label = label
        self.placeholder = placeholder
        self.selectValue = selectValue
        self.options = options
        self.focusDesired = focusDesired
    }
}

/// One engine-drawn `input` (`appearance="custom"`), excluded from platform `islands`.
package struct NuxMachineDrawnFieldDescriptor: Equatable, Sendable {
    package let box: NuxieNativeSceneObject
    package let field: NuxieNativeSceneObject
    package let placeholder: NuxieNativeSceneObject?
    package let kind: NuxMachineFieldKind

    package init(
        box: NuxieNativeSceneObject,
        field: NuxieNativeSceneObject,
        placeholder: NuxieNativeSceneObject? = nil,
        kind: NuxMachineFieldKind = .text
    ) {
        self.box = box
        self.field = field
        self.placeholder = placeholder
        self.kind = kind
    }
}

/// One control a phone host may draw as the platform's own view
/// (`NuxMachineIsland`), its addresses copied out of the session: `box` is
/// the object to place the control over, `field` the target sent to
/// `nux_machine_control` (the engine's text input for `.input`, equal to
/// `box` for `.button`/`.toggle`/`.slider`/`.select`), and `placeholder` the
/// text that shows an input's placeholder when it has one.
package struct NuxMachineIsland: Equatable, Sendable {
    package let box: NuxieNativeSceneObject
    package let field: NuxieNativeSceneObject
    package let placeholder: NuxieNativeSceneObject?
    package let kind: NuxMachineFieldKind
    package let controlKind: NuxMachineIslandControlKind

    package init(
        box: NuxieNativeSceneObject,
        field: NuxieNativeSceneObject,
        placeholder: NuxieNativeSceneObject?,
        kind: NuxMachineFieldKind,
        controlKind: NuxMachineIslandControlKind = .input
    ) {
        self.box = box
        self.field = field
        self.placeholder = placeholder
        self.kind = kind
        self.controlKind = controlKind
    }
}

/// An `input`'s `type`, as the header numbers it.
package enum NuxMachineFieldKind: UInt32, Sendable {
    case text = 0
    case email = 1
    case password = 2
    case search = 3
    case tel = 4
    case url = 5
    case number = 6
}

/// A person's act in a platform control over an island.
package enum NuxMachineControl: Equatable, Sendable {
    case change(String)
    case submit
    case press
    case toggle(Bool)
    case slide(Double)
    case select(String)
    case blur
}

/// Scene objects across the interface: copied out of what the session
/// lends, and lent in for the length of one call. Internal, not private, so
/// the machine suite can check the bridge directly.
enum NuxMachineSceneObjects {
    /// C ABI layout of `NuxMachineIslandState` through trailing `focus_desired`
    /// (`uint8_t`), compatible with earlier struct sizes.
    struct IslandStateLayout {
        let minSize: Int
        let focusDesiredOffset: Int
        let focusDesiredMinSize: Int
        let bufferSize: Int
        let alignment: Int
    }

    static let islandStateLayout: IslandStateLayout = {
        let optionCountOffset = MemoryLayout<NuxMachineC.NuxMachineIslandState>.offset(of: \.option_count)!
        let minSize = optionCountOffset + MemoryLayout<Int>.size
        let focusDesiredOffset = minSize
        let focusDesiredMinSize = focusDesiredOffset + MemoryLayout<UInt8>.size
        let alignment = MemoryLayout<NuxMachineC.NuxMachineIslandState>.alignment
        let paddedSize = (focusDesiredMinSize + alignment - 1) & ~(alignment - 1)
        let bufferSize = max(MemoryLayout<NuxMachineC.NuxMachineIslandState>.size, paddedSize)
        return IslandStateLayout(
            minSize: minSize,
            focusDesiredOffset: focusDesiredOffset,
            focusDesiredMinSize: focusDesiredMinSize,
            bufferSize: bufferSize,
            alignment: alignment
        )
    }()
    /// C ABI layout of `NuxMachineIsland` through trailing
    /// `field_created_id`, `placeholder_created_id`, and `control_kind` fields,
    /// compatible with earlier struct sizes.
    struct IslandLayout {
        let minSize: Int
        let fieldCreatedIDOffset: Int
        let placeholderCreatedIDOffset: Int
        let extendedSize: Int
        let controlKindOffset: Int
        let controlKindMinSize: Int
        let bufferSize: Int
        let alignment: Int
    }

    static let islandLayout: IslandLayout = {
        let kindOffset = MemoryLayout<NuxMachineC.NuxMachineIsland>.offset(of: \.kind)!
        let minSize = kindOffset + MemoryLayout<UInt32>.size
        let u64Align = MemoryLayout<UInt64>.alignment
        let fieldCreatedIDOffset = (minSize + u64Align - 1) & ~(u64Align - 1)
        let placeholderCreatedIDOffset = fieldCreatedIDOffset + MemoryLayout<UInt64>.size
        let extendedSize = placeholderCreatedIDOffset + MemoryLayout<UInt64>.size
        let controlKindOffset = extendedSize
        let controlKindMinSize = controlKindOffset + MemoryLayout<UInt8>.size
        let alignment = max(MemoryLayout<NuxMachineC.NuxMachineIsland>.alignment, u64Align)
        let paddedControlKindSize = (controlKindMinSize + alignment - 1) & ~(alignment - 1)
        let bufferSize = max(MemoryLayout<NuxMachineC.NuxMachineIsland>.size, paddedControlKindSize)
        return IslandLayout(
            minSize: minSize,
            fieldCreatedIDOffset: fieldCreatedIDOffset,
            placeholderCreatedIDOffset: placeholderCreatedIDOffset,
            extendedSize: extendedSize,
            controlKindOffset: controlKindOffset,
            controlKindMinSize: controlKindMinSize,
            bufferSize: bufferSize,
            alignment: alignment
        )
    }()

    /// Decode a `NuxMachineIsland` written by `nux_machine_scene_island` into
    /// Swift `NuxMachineIsland`, resolving command-created `field_created_id`,
    /// `placeholder_created_id`, and `control_kind`.
    static func decodeIsland(from raw: UnsafeRawBufferPointer) throws -> NuxMachineIsland {
        let layout = islandLayout
        guard raw.count >= layout.bufferSize else {
            throw NuxMachineError.islandDoesNotFit
        }
        let header = raw.load(as: NuxMachineC.NuxMachineIsland.self)
        let writtenSize = Int(header.struct_size)
        guard writtenSize >= layout.minSize else {
            throw NuxMachineError.islandDoesNotFit
        }
        guard let kind = NuxMachineFieldKind(rawValue: header.kind) else {
            throw NuxMachineError.unknownAnswer(header.kind)
        }
        let hasPlaceholder: Bool
        switch header.has_placeholder {
        case 0: hasPlaceholder = false
        case 1: hasPlaceholder = true
        default: throw NuxMachineError.unknownAnswer(header.has_placeholder)
        }
        let box = try copy(header.box)
        let hasCreatedIDs = writtenSize >= layout.extendedSize
        let fieldCreatedID = hasCreatedIDs
            ? raw.load(fromByteOffset: layout.fieldCreatedIDOffset, as: UInt64.self)
            : 0
        let placeholderCreatedID = hasCreatedIDs
            ? raw.load(fromByteOffset: layout.placeholderCreatedIDOffset, as: UInt64.self)
            : 0
        let controlKind: NuxMachineIslandControlKind
        if writtenSize >= layout.controlKindMinSize {
            let rawKind = raw.load(fromByteOffset: layout.controlKindOffset, as: UInt8.self)
            guard let parsed = NuxMachineIslandControlKind(rawValue: rawKind) else {
                throw NuxMachineError.unknownAnswer(UInt32(rawKind))
            }
            controlKind = parsed
        } else {
            controlKind = .input
        }
        return try makeIsland(
            box: box,
            fieldLocalID: header.field,
            hasPlaceholder: hasPlaceholder,
            placeholderLocalID: header.placeholder,
            kind: kind,
            hasCreatedIDs: hasCreatedIDs,
            fieldCreatedID: fieldCreatedID,
            placeholderCreatedID: placeholderCreatedID,
            controlKind: controlKind
        )
    }

    static func decodeDrawnField(_ raw: NuxMachineC.NuxMachineDrawnField) throws -> NuxMachineDrawnFieldDescriptor {
        guard let kind = NuxMachineFieldKind(rawValue: raw.kind) else {
            throw NuxMachineError.unknownAnswer(raw.kind)
        }
        let hasPlaceholder: Bool
        switch raw.has_placeholder {
        case 0: hasPlaceholder = false
        case 1: hasPlaceholder = true
        default: throw NuxMachineError.unknownAnswer(raw.has_placeholder)
        }
        let box = try copy(raw.box)
        let island = try makeIsland(
            box: box,
            fieldLocalID: raw.field,
            hasPlaceholder: hasPlaceholder,
            placeholderLocalID: raw.placeholder,
            kind: kind,
            hasCreatedIDs: true,
            fieldCreatedID: raw.field_created_id,
            placeholderCreatedID: raw.placeholder_created_id,
            controlKind: .input
        )
        return NuxMachineDrawnFieldDescriptor(
            box: island.box,
            field: island.field,
            placeholder: island.placeholder,
            kind: island.kind
        )
    }

    static func makeIsland(
        box: NuxieNativeSceneObject,
        fieldLocalID: UInt32,
        hasPlaceholder: Bool,
        placeholderLocalID: UInt32,
        kind: NuxMachineFieldKind,
        hasCreatedIDs: Bool,
        fieldCreatedID: UInt64,
        placeholderCreatedID: UInt64,
        controlKind: NuxMachineIslandControlKind = .input
    ) throws -> NuxMachineIsland {
        if box.objectKind == NuxieNativeCommandObject.createdID {
            let resolvedFieldCreatedID = (controlKind != .input && fieldCreatedID == 0)
                ? box.createdID
                : fieldCreatedID
            guard hasCreatedIDs, resolvedFieldCreatedID != 0 else {
                throw NuxMachineError.islandDoesNotFit
            }
            if hasPlaceholder, placeholderCreatedID == 0 {
                throw NuxMachineError.islandDoesNotFit
            }
            let field = NuxieNativeSceneObject(
                localID: 0,
                path: box.path,
                rowKeys: box.rowKeys,
                createdID: resolvedFieldCreatedID,
                objectKind: NuxieNativeCommandObject.createdID
            )
            let placeholder = hasPlaceholder
                ? NuxieNativeSceneObject(
                    localID: 0,
                    path: box.path,
                    rowKeys: box.rowKeys,
                    createdID: placeholderCreatedID,
                    objectKind: NuxieNativeCommandObject.createdID
                )
                : nil
            return NuxMachineIsland(
                box: box, field: field, placeholder: placeholder, kind: kind, controlKind: controlKind
            )
        }
        let field = NuxieNativeSceneObject(
            localID: Int(fieldLocalID),
            path: box.path,
            rowKeys: box.rowKeys,
            createdID: 0,
            objectKind: box.objectKind
        )
        let placeholder = hasPlaceholder
            ? NuxieNativeSceneObject(
                localID: Int(placeholderLocalID),
                path: box.path,
                rowKeys: box.rowKeys,
                createdID: 0,
                objectKind: box.objectKind
            )
            : nil
        return NuxMachineIsland(
            box: box, field: field, placeholder: placeholder, kind: kind, controlKind: controlKind
        )
    }

    /// Test helper: populates a `NuxMachineIsland` raw C buffer (at
    /// `structSize` bytes) and runs `decodeIsland(from:)` over it.
    static func decodeIslandForTesting(
        structSize: Int,
        box: NuxieNativeSceneObject,
        fieldLocalID: UInt32,
        hasPlaceholder: UInt32,
        placeholderLocalID: UInt32,
        kind: UInt32,
        fieldCreatedID: UInt64,
        placeholderCreatedID: UInt64,
        controlKind: UInt8 = 0
    ) throws -> NuxMachineIsland {
        let layout = islandLayout
        return try lend(box) { lentBox in
            try withUnsafeTemporaryAllocation(byteCount: layout.bufferSize, alignment: layout.alignment) { raw in
                raw.initializeMemory(as: UInt8.self, repeating: 0)
                var header = NuxMachineC.NuxMachineIsland()
                header.struct_size = UInt32(structSize)
                header.box = lentBox.pointee
                header.field = fieldLocalID
                header.has_placeholder = hasPlaceholder
                header.placeholder = placeholderLocalID
                header.kind = kind
                raw.storeBytes(of: header, as: NuxMachineC.NuxMachineIsland.self)
                if structSize >= layout.extendedSize {
                    raw.storeBytes(of: fieldCreatedID, toByteOffset: layout.fieldCreatedIDOffset, as: UInt64.self)
                    raw.storeBytes(of: placeholderCreatedID, toByteOffset: layout.placeholderCreatedIDOffset, as: UInt64.self)
                }
                if structSize >= layout.controlKindMinSize {
                    raw.storeBytes(of: controlKind, toByteOffset: layout.controlKindOffset, as: UInt8.self)
                }
                return try decodeIsland(from: UnsafeRawBufferPointer(raw))
            }
        }
    }

    /// Test helper: lends `object` as `NuxMachineSceneObject` and copies it back.
    static func roundTripLendForTesting(_ object: NuxieNativeSceneObject) throws -> NuxieNativeSceneObject {
        try lend(object) { try copy($0.pointee) }
    }

    /// Build a scene object from an engine press report as `nux_machine.h`
    /// (`nux_machine_scene_press`) requires: `localID` for a loaded object
    /// (`object_kind` 0 or 1), `createdID` for a command-created object
    /// (`object_kind` 2), and `path` and `rowKeys` copied verbatim.
    static func sceneObject(for press: NuxieNativePress) throws -> NuxieNativeSceneObject {
        switch press.object.kind {
        case NuxieNativeCommandObject.none, NuxieNativeCommandObject.loaded:
            guard let localID = Int(exactly: press.object.value) else {
                throw NuxMachineError.wrongKind
            }
            return NuxieNativeSceneObject(
                localID: localID,
                path: press.path,
                rowKeys: press.rowKeys,
                createdID: 0,
                objectKind: press.object.kind
            )
        case NuxieNativeCommandObject.createdID:
            return NuxieNativeSceneObject(
                localID: 0,
                path: press.path,
                rowKeys: press.rowKeys,
                createdID: press.object.value,
                objectKind: press.object.kind
            )
        default:
            return NuxieNativeSceneObject(
                localID: 0,
                path: press.path,
                rowKeys: press.rowKeys,
                createdID: 0,
                objectKind: press.object.kind
            )
        }
    }

    /// A borrowed object, copied.
    static func copy(_ object: NuxMachineC.NuxMachineSceneObject) throws -> NuxieNativeSceneObject {
        guard object.path_len == 0 || object.path != nil, object.row_key_count == 0 || object.row_keys != nil else {
            throw NuxMachineError.nullArgument
        }
        let path = (0..<object.path_len).map { index -> NuxieNativeSceneObject.PathSegment in
            let segment = object.path![index]
            return .init(artboardGlobalID: segment.artboard_global_id, localID: segment.local_id)
        }
        let rowKeys = try (0..<object.row_key_count).map { index -> NuxieNativeSceneObject.RowKey in
            let row = object.row_keys![index]
            guard row.key.len == 0 || row.key.data != nil else { throw NuxMachineError.nullArgument }
            let key = row.key.data.map { Data(bytes: $0, count: row.key.len) } ?? Data()
            return .init(artboardGlobalID: row.artboard_global_id, hostLocalID: row.host_local_id, key: key)
        }
        return NuxieNativeSceneObject(
            localID: object.local_id,
            path: path,
            rowKeys: rowKeys,
            createdID: object.created_id,
            objectKind: object.object_kind
        )
    }

    /// `object` as a `NuxMachineSceneObject`, alive while `body` runs.
    static func lend<Result>(_ object: NuxieNativeSceneObject,
                             _ body: (UnsafePointer<NuxMachineC.NuxMachineSceneObject>) throws -> Result) rethrows -> Result {
        let path = object.path.map {
            NuxMachineC.NuxMachineScenePathSegment(artboard_global_id: $0.artboardGlobalID, local_id: $0.localID)
        }
        let keys = object.rowKeys.map { Array($0.key) }
        let keyBuffers = keys.map { key -> UnsafeMutableBufferPointer<UInt8> in
            let buffer = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: max(key.count, 1))
            _ = buffer.initialize(from: key)
            return buffer
        }
        defer { keyBuffers.forEach { $0.deallocate() } }
        let rowKeys = zip(object.rowKeys, keyBuffers).map { row, buffer in
            NuxMachineC.NuxMachineSceneRowKey(artboard_global_id: row.artboardGlobalID, host_local_id: row.hostLocalID,
                                  key: NuxMachineC.NuxMachineBytes(data: UnsafePointer(buffer.baseAddress), len: row.key.count))
        }
        return try path.withUnsafeBufferPointer { path in
            try rowKeys.withUnsafeBufferPointer { rowKeys in
                var lent = NuxMachineC.NuxMachineSceneObject(
                    struct_size: UInt32(MemoryLayout<NuxMachineC.NuxMachineSceneObject>.size),
                    local_id: object.localID,
                    path: path.baseAddress,
                    path_len: path.count,
                    row_keys: rowKeys.baseAddress,
                    row_key_count: rowKeys.count,
                    created_id: object.createdID,
                    object_kind: object.objectKind
                )
                return try withUnsafePointer(to: &lent) { try body($0) }
            }
        }
    }
}

/// Every status but `NUX_MACHINE_OK`, with the header's meaning.
package enum NuxMachineError: Error, Equatable, Sendable {
    /// A pointer the interface needed was NULL.
    case nullArgument
    /// The handle is not a live session.
    case notASession
    /// Another call on the same session is running.
    case busy
    /// A panic inside the machine; every later call on the session says so.
    case panicked
    /// A string handed in was not UTF-8.
    case notUTF8
    /// The source did not compile, or the compiled plan was not admitted:
    /// the refusals, one per line.
    case refused(String)
    /// `begin` started nothing for the event, with the last entry's reason.
    case declined(String?)
    /// The start did not happen and nothing is wrong: the machine declined
    /// it for a reason below `NUX_MACHINE_DECLINED_WRONG` (`once`, `if`,
    /// `unstarted` and the rest), whose text this carries. Only
    /// [`NuxMachineSession.start`] throws it.
    case notStarted(String?)
    /// A fault ended the session earlier.
    case ended
    /// This call met something the session cannot carry and ended the
    /// session: its rows, ending in a dismiss and an `engine.failed` end.
    case faulted(rows: [NuxMachineRow])
    /// No record has started yet.
    case noRecord
    /// No entry starts on an event of this name.
    case unknownEvent
    /// No presentation the record shows has this identity.
    case unknownInstance
    /// No send into a mutation that is still out has this id.
    case unknownCall
    /// The plan has no root slot of this name.
    case unknownSlot
    /// The slot holds a value of a kind the interface does not carry.
    case valueNotCarried
    /// No row has this index.
    case outOfRange
    /// The row at this index is of another kind.
    case wrongKind
    /// The instance's component has no view, so no artboard.
    case noArtboard
    /// The reply's fields are not the fields of the declaration's answer
    /// type, or its failure's code is not one the header knows.
    case replyDoesNotFit
    /// The environment could not be read: its size is smaller than the
    /// header's, or a number in it is not finite.
    case environmentDoesNotFit
    /// The place could not be read: its size is smaller than the header's,
    /// or a number in it is not finite.
    case placeDoesNotFit
    /// An asset's kind is not one a file of the folder can be, or the
    /// records named a face or a picture with no path.
    case assetDoesNotFit
    /// The host's fault is not one of the codes a host may report.
    case hostFaultDoesNotFit
    /// The edit could not be read: another event, text with a submit, or a
    /// field that does not fit.
    case controlDoesNotFit
    /// The field is no island's of that presentation.
    case notAnIsland
    /// The island's size is smaller than the header's.
    case islandDoesNotFit
    /// A status this module does not know: the header grew.
    case unknownStatus(UInt32)
    /// An answer this module does not know (a detent's kind, what a swipe
    /// does, the kind of an asset of the records, or a row's half): the
    /// header grew.
    case unknownAnswer(UInt32)
    /// The presentation is a row drawn inside the page beneath it: ask for
    /// its page's bottom entry.
    case inAPage
    /// The row step's size is smaller than the header's.
    case rowStepDoesNotFit
    /// The clock's size is smaller than the header's, or it has no function.
    case clockDoesNotFit
    /// A restore on a session that has done more than this launch's own
    /// words: restore right after opening.
    case notNew
    /// The bytes handed in to restore are not what a device of this plan
    /// keeps, or the device holds something it cannot write.
    case diskRefused
    /// The bytes handed in are not what the server answers in the form the
    /// device and the server share, not that answer's kind, or not of this
    /// plan; or a report could not be written. Nothing changed.
    case bytesRefused
    /// Strict Ed25519 verification failed, `signature.json` was malformed, or
    /// `manifestSha256` did not match the raw `manifest.json` bytes.
    case signatureInvalid
    /// A supplied Ed25519 public key was malformed, weak/small-order, empty, or
    /// exceeded the pinned-key limit (16).
    case keyInvalid
    /// A standalone session has no Nuxie cloud service and refused a `server`
    /// extern invocation or cloud-sync call atomically.
    case serverUnavailable
    /// The plan declares no `resource` of this name.
    case unknownResource
    /// The resource is runtime-owned (`"device"`, `next HH:MM`), not a
    /// host-settable client resource, or the supplied value/JSON does not fit.
    case resourceDoesNotFit
    /// The handle is not a live `NuxMachinePlan` opened by `nux_machine_plan_open`.
    case notAPlan

    /// The header's name for the status, as a fault code reads it.
    package var code: String {
        switch self {
        case .nullArgument: "null_argument"
        case .notASession: "not_a_session"
        case .busy: "busy"
        case .panicked: "panicked"
        case .notUTF8: "not_utf8"
        case .refused: "refused"
        case .declined: "declined"
        case .notStarted: "not_started"
        case .ended: "ended"
        case .faulted: "faulted"
        case .noRecord: "no_record"
        case .unknownEvent: "unknown_event"
        case .unknownInstance: "unknown_instance"
        case .unknownCall: "unknown_call"
        case .unknownSlot: "unknown_slot"
        case .valueNotCarried: "value_not_carried"
        case .outOfRange: "out_of_range"
        case .wrongKind: "wrong_kind"
        case .noArtboard: "no_artboard"
        case .replyDoesNotFit: "reply_does_not_fit"
        case .environmentDoesNotFit: "environment_does_not_fit"
        case .placeDoesNotFit: "place_does_not_fit"
        case .assetDoesNotFit: "asset_does_not_fit"
        case .hostFaultDoesNotFit: "host_fault_does_not_fit"
        case .controlDoesNotFit: "control_does_not_fit"
        case .notAnIsland: "not_an_island"
        case .islandDoesNotFit: "island_does_not_fit"
        case .unknownStatus(let status): "status_\(status)"
        case .unknownAnswer(let answer): "answer_\(answer)"
        case .inAPage: "in_a_page"
        case .rowStepDoesNotFit: "row_step_does_not_fit"
        case .clockDoesNotFit: "clock_does_not_fit"
        case .notNew: "not_new"
        case .diskRefused: "disk_refused"
        case .bytesRefused: "bytes_refused"
        case .signatureInvalid: "signature_invalid"
        case .keyInvalid: "key_invalid"
        case .serverUnavailable: "server_unavailable"
        case .unknownResource: "unknown_resource"
        case .resourceDoesNotFit: "resource_does_not_fit"
        case .notAPlan: "not_a_plan"
        }
    }

    /// Maps a non-OK C status code to its `NuxMachineError`.
    package static func error(forStatus status: UInt32) -> NuxMachineError {
        byStatus[status] ?? .unknownStatus(status)
    }

    /// Throws the error for `status`, unless it is `NUX_MACHINE_OK`. For
    /// test support, whose calls return the statuses this header names.
    package static func check(_ status: UInt32) throws {
        guard status != NuxMachineStatus.ok else { return }
        throw error(forStatus: status)
    }

    /// Each status by the header's number. `refused`, `declined` and
    /// `faulted` carry more where their calls read it.
    private static let byStatus: [UInt32: NuxMachineError] = [
        UInt32(NUX_MACHINE_NULL_ARGUMENT): .nullArgument,
        UInt32(NUX_MACHINE_NOT_A_SESSION): .notASession,
        UInt32(NUX_MACHINE_BUSY): .busy,
        UInt32(NUX_MACHINE_PANICKED): .panicked,
        UInt32(NUX_MACHINE_NOT_UTF8): .notUTF8,
        UInt32(NUX_MACHINE_REFUSED): .refused(""),
        UInt32(NUX_MACHINE_DECLINED): .declined(nil),
        UInt32(NUX_MACHINE_ENDED): .ended,
        UInt32(NUX_MACHINE_FAULTED): .faulted(rows: []),
        UInt32(NUX_MACHINE_NO_RECORD): .noRecord,
        UInt32(NUX_MACHINE_UNKNOWN_EVENT): .unknownEvent,
        UInt32(NUX_MACHINE_UNKNOWN_INSTANCE): .unknownInstance,
        UInt32(NUX_MACHINE_UNKNOWN_CALL): .unknownCall,
        UInt32(NUX_MACHINE_UNKNOWN_SLOT): .unknownSlot,
        UInt32(NUX_MACHINE_VALUE_NOT_CARRIED): .valueNotCarried,
        UInt32(NUX_MACHINE_OUT_OF_RANGE): .outOfRange,
        UInt32(NUX_MACHINE_WRONG_KIND): .wrongKind,
        UInt32(NUX_MACHINE_NO_ARTBOARD): .noArtboard,
        UInt32(NUX_MACHINE_REPLY_DOES_NOT_FIT): .replyDoesNotFit,
        UInt32(NUX_MACHINE_ENVIRONMENT_DOES_NOT_FIT): .environmentDoesNotFit,
        UInt32(NUX_MACHINE_PLACE_DOES_NOT_FIT): .placeDoesNotFit,
        UInt32(NUX_MACHINE_HOST_FAULT_DOES_NOT_FIT): .hostFaultDoesNotFit,
        UInt32(NUX_MACHINE_CONTROL_DOES_NOT_FIT): .controlDoesNotFit,
        UInt32(NUX_MACHINE_NOT_AN_ISLAND): .notAnIsland,
        UInt32(NUX_MACHINE_ISLAND_DOES_NOT_FIT): .islandDoesNotFit,
        UInt32(NUX_MACHINE_IN_A_PAGE): .inAPage,
        UInt32(NUX_MACHINE_ROW_STEP_DOES_NOT_FIT): .rowStepDoesNotFit,
        UInt32(NUX_MACHINE_CLOCK_DOES_NOT_FIT): .clockDoesNotFit,
        UInt32(NUX_MACHINE_NOT_NEW): .notNew,
        UInt32(NUX_MACHINE_DISK_REFUSED): .diskRefused,
        UInt32(NUX_MACHINE_BYTES_REFUSED): .bytesRefused,
        UInt32(NUX_MACHINE_SIGNATURE_INVALID): .signatureInvalid,
        UInt32(NUX_MACHINE_KEY_INVALID): .keyInvalid,
        UInt32(NUX_MACHINE_SERVER_UNAVAILABLE): .serverUnavailable,
        UInt32(NUX_MACHINE_UNKNOWN_RESOURCE): .unknownResource,
        UInt32(NUX_MACHINE_RESOURCE_DOES_NOT_FIT): .resourceDoesNotFit,
        UInt32(NUX_MACHINE_NOT_A_PLAN): .notAPlan,
    ]
}

/// The header's constants, read once from the C module so a renumbering
/// there shows here as a compile error rather than a silent mismatch.
private enum NuxMachineStatus {
    static let ok = UInt32(NUX_MACHINE_OK)
    static let refused = UInt32(NUX_MACHINE_REFUSED)
    static let declined = UInt32(NUX_MACHINE_DECLINED)
    static let faulted = UInt32(NUX_MACHINE_FAULTED)
    static let rowPresent = UInt32(NUX_MACHINE_ROW_PRESENT)
    static let rowPop = UInt32(NUX_MACHINE_ROW_POP)
    static let rowDismiss = UInt32(NUX_MACHINE_ROW_DISMISS)
    static let rowCall = UInt32(NUX_MACHINE_ROW_CALL)
    static let rowWakeAt = UInt32(NUX_MACHINE_ROW_WAKE_AT)
    static let rowEnd = UInt32(NUX_MACHINE_ROW_END)
    static let rowNote = UInt32(NUX_MACHINE_ROW_NOTE)
    static let rowHandOver = UInt32(NUX_MACHINE_ROW_HAND_OVER)
    static let rowSave = UInt32(NUX_MACHINE_ROW_SAVE)
    static let rowOpenWebSurface = UInt32(NUX_MACHINE_ROW_OPEN_WEB_SURFACE)
    static let rowHaptic = UInt32(NUX_MACHINE_ROW_HAPTIC)
    static let entrySurfaceClient = UInt32(NUX_MACHINE_ENTRY_SURFACE_CLIENT)
    static let entrySurfaceServer = UInt32(NUX_MACHINE_ENTRY_SURFACE_SERVER)
    static let entrySurfaceWeb = UInt32(NUX_MACHINE_ENTRY_SURFACE_WEB)
    static let webReturnPush = UInt32(NUX_MACHINE_WEB_RETURN_PUSH)
    static let webReturnReplace = UInt32(NUX_MACHINE_WEB_RETURN_REPLACE)
    static let webReturnGo = UInt32(NUX_MACHINE_WEB_RETURN_GO)
    static let valueBoolean = UInt32(NUX_MACHINE_VALUE_BOOLEAN)
    static let valueNumber = UInt32(NUX_MACHINE_VALUE_NUMBER)
    static let valueText = UInt32(NUX_MACHINE_VALUE_TEXT)
    static let valueEnum = UInt32(NUX_MACHINE_VALUE_ENUM)
    static let valueNone = UInt32(NUX_MACHINE_VALUE_NONE)
    static let valueDuration = UInt32(NUX_MACHINE_VALUE_DURATION)
    static let valueMoment = UInt32(NUX_MACHINE_VALUE_MOMENT)
    static let valueShape = UInt32(NUX_MACHINE_VALUE_SHAPE)
    static let valueList = UInt32(NUX_MACHINE_VALUE_LIST)
    static let assetPicture = UInt32(NUX_MACHINE_ASSET_PICTURE)
    static let assetFont = UInt32(NUX_MACHINE_ASSET_FONT)
    static let assetPlatformFont = UInt32(NUX_MACHINE_ASSET_PLATFORM_FONT)
    static let assetPlatformFontItalic = UInt32(NUX_MACHINE_ASSET_PLATFORM_FONT_ITALIC)
    static let assetVideo = UInt32(NUX_MACHINE_ASSET_VIDEO)
    static let assetScript = UInt32(NUX_MACHINE_ASSET_SCRIPT)
    static let assetShader = UInt32(NUX_MACHINE_ASSET_SHADER)
    static let assetModel3d = UInt32(NUX_MACHINE_ASSET_MODEL3D)
    static let assetAudio = UInt32(NUX_MACHINE_ASSET_AUDIO)
    static let outOfRange = UInt32(NUX_MACHINE_OUT_OF_RANGE)
    static let phaseIdle = UInt32(NUX_MACHINE_PHASE_IDLE)
    static let phaseEntering = UInt32(NUX_MACHINE_PHASE_ENTERING)
    static let phaseExiting = UInt32(NUX_MACHINE_PHASE_EXITING)
    static let halfEntered = UInt32(NUX_MACHINE_HALF_ENTERED)
    static let halfExited = UInt32(NUX_MACHINE_HALF_EXITED)
    static let rowStepCut = UInt32(NUX_MACHINE_ROW_STEP_CUT)
    static let rowStepFade = UInt32(NUX_MACHINE_ROW_STEP_FADE)
    static let rowStepMove = UInt32(NUX_MACHINE_ROW_STEP_MOVE)
    static let saidWord = UInt32(NUX_MACHINE_SAID_WORD)
    static let saidTold = UInt32(NUX_MACHINE_SAID_TOLD)
    static let saidStart = UInt32(NUX_MACHINE_SAID_START)
    static let saidOpened = UInt32(NUX_MACHINE_SAID_OPENED)
    static let saidSaved = UInt32(NUX_MACHINE_SAID_SAVED)
    static let saidNote = UInt32(NUX_MACHINE_SAID_NOTE)
    static let saidSend = UInt32(NUX_MACHINE_SAID_SEND)
    static let saidEnding = UInt32(NUX_MACHINE_SAID_ENDING)
}

/// Strings across the interface: lent in for the length of one call, copied
/// out before the next.
private enum NuxMachineStrings {
    /// Each string's UTF-8 bytes as a `NuxMachineStr`, alive while `body`
    /// runs.
    static func lend<Result>(_ strings: [String], _ body: ([NuxMachineC.NuxMachineStr]) throws -> Result) rethrows -> Result {
        let buffers = strings.map { string -> UnsafeMutableBufferPointer<UInt8> in
            let bytes = Array(string.utf8)
            let buffer = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: max(bytes.count, 1))
            _ = buffer.initialize(from: bytes)
            return buffer
        }
        defer { buffers.forEach { $0.deallocate() } }
        let views = zip(strings, buffers).map { string, buffer in
            NuxMachineC.NuxMachineStr(ptr: UnsafePointer(buffer.baseAddress), len: string.utf8.count)
        }
        return try body(views)
    }

    /// A borrowed string, copied; `nil` when the interface gave none.
    static func copy(_ string: NuxMachineC.NuxMachineStr) -> String? {
        copy(ptr: string.ptr, len: string.len)
    }

    /// A borrowed UTF-8 slice, copied; `nil` when `ptr` is null.
    static func copy(ptr: UnsafePointer<UInt8>?, len: Int) -> String? {
        guard let pointer = ptr else { return nil }
        return String(decoding: UnsafeBufferPointer(start: pointer, count: len), as: UTF8.self)
    }
}
#endif
