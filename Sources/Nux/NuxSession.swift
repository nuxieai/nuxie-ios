import Foundation
import os
#if os(iOS) && !targetEnvironment(macCatalyst) && NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import NuxMachine
import UIKit
#endif

private let nuxSessionLogger = Logger(subsystem: "io.nuxie.nux", category: "NuxSession")

/// Standalone runtime session for executing a verified `NuxLoadedBundle` with
/// zero Nuxie Cloud dependency, reactive `resources`, `(library, name)` client
/// extern routing, automatic reply/wake delivery, and optional local checkpoint
/// persistence across launches.
@MainActor
public final class NuxSession {
    public let bundle: NuxLoadedBundle
    public private(set) var outcome: NuxOutcome?
    public private(set) var isOpen: Bool = false
    /// Next scheduled wake timestamp (Unix epoch milliseconds) requested by the
    /// running experience, or `nil` when no wake is scheduled.
    public private(set) var nextWakeAt: Int64?

    private let configuration: NuxConfiguration
    private let router: NuxExternRouter
    private var outcomeHandler: (@MainActor @Sendable (NuxOutcome) -> Void)?
    private var appliedResources: [String: NuxValue] = [:]
    private var preStartResources: [String: NuxValue] = [:]
    private var dismissedExplicitly = false
    private var explicitDismissReason: String?
    private var receivedDismissRow = false
    private var machineDismissReason: String?
    private var checkpointWriter: NuxCheckpointWriter?

    #if os(iOS) && !targetEnvironment(macCatalyst) && NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
    private enum LifecycleState {
        case idle
        case starting
        case running(NuxMachineEdge)
        case closing(NuxMachineEdge, Task<Void, Never>)
        case closed
    }

    private let machineSession: NuxMachineSession
    private var lifecycle: LifecycleState = .idle
    private var cachedDeclaredResources: [String] = []
    private var cachedDeclaredStarts: [String] = []
    private nonisolated(unsafe) var worldMonitor: NuxStandaloneWorldMonitor?
    private nonisolated(unsafe) var drainTask: Task<Void, Never>?
    private var drainRequested = false
    private var lastDrainTimestamp: TimeInterval?
    private nonisolated(unsafe) var wakeTask: Task<Void, Never>?
    private var lastDeliveredNow: Int64 = 0
    private var manualClockActive = false
    /// Test seam overriding hardware haptic capability before `start`/`resume`.
    package var supportsHapticsOverride: Bool?
    /// Test seam injecting a custom `NuxMachineHapticActuator` into the session's edge.
    package var hapticActuatorOverride: (any NuxMachineHapticActuator)?
    /// Test seam injecting a custom `Scene3dAudioPlayer` into the session's edge.
    package var scene3dAudioOverride: Scene3dAudioPlayer?

    private var activeEdge: NuxMachineEdge? {
        if case .running(let edge) = lifecycle {
            return edge
        }
        return nil
    }

    package func edgeUsesSharedRendererForTesting() async -> Bool {
        guard let edge = activeEdge else { return false }
        return await edge.usesSharedRendererForTesting
    }

    deinit {
        wakeTask?.cancel()
        drainTask?.cancel()
    }

    package func startForTesting(
        event: String? = nil,
        arguments: [String: NuxValue]? = nil,
        now: Int64
    ) async throws {
        try await startInternal(event: event, arguments: arguments, explicitNow: now)
    }

    package func driveWakeForTesting(now: Int64) async {
        wakeTask?.cancel()
        wakeTask = nil
        guard let edge = activeEdge else { return }
        lastDeliveredNow = max(lastDeliveredNow, now)
        await edge.wake(now: now)
        await drainPendingFramesNow(now: lastDeliveredNow)
    }
    #endif

    public init(
        bundle: NuxLoadedBundle,
        configuration: NuxConfiguration = NuxConfiguration()
    ) throws {
        self.bundle = bundle
        self.configuration = configuration
        self.outcomeHandler = configuration.onOutcome
        self.router = NuxExternRouter(
            sendHandlers: configuration.sendHandlers,
            sourceHandlers: configuration.sourceHandlers,
            app: configuration.app,
            store: configuration.store,
            health: configuration.health,
            auth: configuration.auth,
            system: configuration.system,
            permissionIncludesCanPrompt: NuxBundleManifest.planIncludesPermissionCanPrompt(
                planBytes: bundle.planBytes,
                manifest: bundle.manifest
            )
        )
        #if os(iOS) && !targetEnvironment(macCatalyst) && NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
        do {
            self.machineSession = try NuxMachineSession(standalonePlan: bundle.planBytes)
            let starts = (try? machineSession.starts()) ?? []
            self.cachedDeclaredStarts = Self.uniqueClientStartEvents(
                from: starts.filter { $0.place == .client && $0.surface != .web }.map(\.event)
            )
            self.cachedDeclaredResources = (try? machineSession.resources())?
                .filter(\.isHostSettable)
                .map(\.name) ?? []
        } catch let machineError as NuxMachineError {
            throw NuxError.machineFault(code: "machine.\(machineError.code)", detail: "\(machineError)")
        } catch {
            throw NuxError.machineFault(code: "session.open", detail: error.localizedDescription)
        }
        #endif
    }

    /// Loads `bundle` using `configuration.loader` and opens a standalone `NuxSession`.
    public static func open(
        bundle: NuxBundle,
        configuration: NuxConfiguration = NuxConfiguration()
    ) async throws -> NuxSession {
        let loaded = try await configuration.loader.load(bundle)
        return try NuxSession(bundle: loaded, configuration: configuration)
    }

    /// Host-settable `resource client` names declared by this bundle's compiled plan.
    public var declaredResourceNames: [String] {
        #if os(iOS) && !targetEnvironment(macCatalyst) && NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
        return cachedDeclaredResources
        #else
        return []
        #endif
    }

    /// Client-side start event names declared by this bundle's compiled plan.
    public var declaredClientStartEvents: [String] {
        #if os(iOS) && !targetEnvironment(macCatalyst) && NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
        return cachedDeclaredStarts
        #else
        return []
        #endif
    }

    /// Starts (or resumes from `persistenceURL`) this standalone experience session.
    /// When `persistenceURL` holds a resumable checkpoint, resumption is attempted
    /// before validating fresh-start `event` / `arguments`.
    public func start(
        event: String? = nil,
        arguments: [String: NuxValue]? = nil
    ) async throws {
        try await startInternal(event: event, arguments: arguments, explicitNow: nil)
    }

    private func startInternal(
        event: String?,
        arguments: [String: NuxValue]?,
        explicitNow: Int64?
    ) async throws {
        #if os(iOS) && !targetEnvironment(macCatalyst) && NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
        guard case .idle = lifecycle else { return }
        try Task.checkCancellation()
        lifecycle = .starting

        let nowMs = explicitNow ?? Self.currentEpochMilliseconds()
        manualClockActive = (explicitNow != nil)
        lastDeliveredNow = nowMs

        do {
            // 1. Start world monitor and obtain actual initial connectivity before starting.
            let monitor = NuxStandaloneWorldMonitor(
                onClockChange: { [weak self] tz in
                    Task { @MainActor [weak self] in
                        await self?.deliverWorld(.clock(PrimerClock(timeZone: tz)))
                    }
                },
                onOnlineChange: { [weak self] online in
                    Task { @MainActor [weak self] in
                        await self?.deliverWorld(.online(online))
                    }
                },
                onPresenceChange: { [weak self] here in
                    Task { @MainActor [weak self] in
                        await self?.deliverPresence(here: here)
                    }
                }
            )
            worldMonitor = monitor
            let initialOnline = await monitor.startAndReadInitialOnline()
            try Task.checkCancellation()
            guard case .starting = lifecycle else { return }

            // 2. Restore persisted checkpoint if configured and valid for this plan.
            let persistenceURL = configuration.persistenceURL
            var restoredDiskBytes: Data?
            if let persistenceURL, FileManager.default.fileExists(atPath: persistenceURL.path),
               let kept = try? Data(contentsOf: persistenceURL), !kept.isEmpty {
                do {
                    try machineSession.restore(kept)
                    restoredDiskBytes = kept
                } catch {
                    nuxSessionLogger.warning("Discarding incompatible standalone checkpoint at \(persistenceURL.lastPathComponent, privacy: .public)")
                }
            }

            // 3. Supply required runtime world state (clock, actual online, clear)
            // and initial client environment (including `device.supportsHaptics`)
            // explicitly before `resume` and `start` so starting actions observe
            // accurate device capabilities on frame 0.
            _ = try? machineSession.clock(PrimerClock(timeZone: .current), now: nowMs)
            _ = try? machineSession.online(initialOnline, now: nowMs)
            _ = try? machineSession.clear(true, now: nowMs)
            let initialEnv = Self.buildInitialEnvironment(
                colorScheme: configuration.colorScheme,
                supportsHaptics: supportsHapticsOverride ?? NuxDefaultHapticEngine.hardwareSupportsHaptics
            )
            _ = try? machineSession.environment(initialEnv, now: nowMs)

            // 4. Merge configuration.resources with any pre-start setResource() updates (pre-start wins).
            var mergedInitial = configuration.resources
            for (key, value) in preStartResources {
                mergedInitial[key] = value
            }
            var toApply: [String: NuxValue] = [:]
            for (key, value) in mergedInitial where appliedResources[key] != value {
                toApply[key] = value
            }
            try Self.applyInitialResources(toApply, to: machineSession, now: nowMs)
            appliedResources = mergedInitial

            let writer = persistenceURL.map { NuxCheckpointWriter(url: $0, initialBytes: restoredDiskBytes) }
            checkpointWriter = writer
            let keepDisk: (@Sendable (Data) -> Bool)? = writer.map { checkpointWriter in
                { @Sendable bytes in checkpointWriter.write(bytes) }
            }

            let hapticActuator = hapticActuatorOverride ?? NuxHapticActuatorFactory.make(
                hapticsEnabled: configuration.hapticsEnabled,
                adapter: configuration.hapticAdapter
            )
            let createdEdge = NuxMachineEdge(
                session: machineSession,
                store: NuxStandaloneFallbackStore(),
                bytes: bundle.makeMachineByteSource(),
                keepDisk: keepDisk,
                callHandler: router.makeMachineCallHandler(allowsHostExterns: bundle.allowsHostExterns),
                engineStepDeadline: NuxMachineEdge.defaultEngineStepDeadline,
                scene3dAudio: scene3dAudioOverride,
                hapticActuator: hapticActuator,
                trustsNativeShaders: bundle.trustsNativeShaders,
                allowsAudioPlayback: bundle.trustsScripts || bundle.allowsHostExterns,
                onReport: { [weak self] report in
                    Task { @MainActor [weak self] in
                        self?.handleEdgeReport(report)
                    }
                }
            )
            lifecycle = .running(createdEdge)
            isOpen = true

            // Listen for awaited extern replies & frame requests so headless
            // standalone sessions automatically drain the edge's reply mailbox.
            createdEdge.frameAsks.listen { [weak self] in
                Task { @MainActor [weak self] in
                    self?.scheduleMailboxDrain()
                }
            }

            // 5. Attempt checkpoint resume BEFORE validating fresh-start event/arguments.
            if persistenceURL != nil {
                let resumed = await createdEdge.resume(now: nowMs)
                try Task.checkCancellation()
                if resumed {
                    scheduleMailboxDrain()
                    return
                }
            }

            // 6. No open checkpoint resumed — validate fresh-start event/arguments now.
            let resolvedEvent = try Self.resolveStartEvent(
                explicit: event ?? configuration.startEvent,
                declaredClientEvents: cachedDeclaredStarts
            )
            let startArgs = arguments ?? configuration.startArguments
            let namedValues = try Self.encodeNamedValues(startArgs)
            try Task.checkCancellation()
            guard case .running(let active) = lifecycle, active === createdEdge else { return }
            await active.start(event: resolvedEvent, values: namedValues, now: nowMs)
            try Task.checkCancellation()
            scheduleMailboxDrain()
        } catch is CancellationError {
            await closeInternal(reason: .cancelled)
            throw CancellationError()
        } catch {
            let mapped = (error as? NuxError) ?? .machineFault(code: "session.start", detail: error.localizedDescription)
            emitOutcomeOnce(.failed(mapped))
            await closeInternal(reason: .fault)
            throw error
        }
        #else
        throw NuxError.unsupportedPlatform("NuxSession execution requires iOS with NuxMachine support")
        #endif
    }

    /// Updates a single host-supplied `resource client` value reactively.
    public func setResource(_ name: String, value: NuxValue) async throws {
        try await setResourceInternal(name: name, value: value, explicitNow: nil)
    }

    package func setResource(_ name: String, value: NuxValue, now: Int64) async throws {
        try await setResourceInternal(name: name, value: value, explicitNow: now)
    }

    private func setResourceInternal(name: String, value: NuxValue, explicitNow: Int64?) async throws {
        #if os(iOS) && !targetEnvironment(macCatalyst) && NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
        let json = try value.toResourceJSON()
        let nowMs = effectiveNow(explicit: explicitNow)
        switch lifecycle {
        case .idle:
            _ = try mapMachineError("set_resource") {
                try machineSession.setResourceJSON(name: name, json: json, now: nowMs)
            }
            appliedResources[name] = value
            preStartResources[name] = value
        case .running(let edge):
            await catchUpDueWakes(upTo: nowMs)
            guard case .running(let active) = lifecycle, active === edge else {
                throw NuxError.machineFault(code: "session.closed", detail: "Session closed before resource update applied")
            }
            do {
                try await active.setResourceJSON(name: name, json: json, now: nowMs)
            } catch let machineError as NuxMachineError {
                throw NuxError.machineFault(code: "machine.\(machineError.code)", detail: "\(machineError)")
            }
            appliedResources[name] = value
            scheduleMailboxDrain()
        case .starting, .closing, .closed:
            throw NuxError.machineFault(code: "session.closed", detail: "Session is not accepting resource updates")
        }
        #else
        throw NuxError.unsupportedPlatform("NuxSession resource updates require iOS with NuxMachine support")
        #endif
    }

    /// Diffs and applies a dictionary of host-supplied `resource client` values.
    public func setResources(_ resources: [String: NuxValue]) async throws {
        let sortedKeys = resources.keys.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        for key in sortedKeys {
            guard let value = resources[key], appliedResources[key] != value else { continue }
            try await setResource(key, value: value)
        }
    }

    /// Reads and clears the last non-fatal refusal recorded during a driver round, if any.
    public func takeRoundRefusal() async throws -> String? {
        #if os(iOS) && !targetEnvironment(macCatalyst) && NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
        switch lifecycle {
        case .idle:
            return try machineSession.takeRoundRefusal()?.code
        case .running(let edge):
            let refusal = try await edge.takeRoundRefusal()
            return refusal?.code
        case .starting, .closing, .closed:
            return nil
        }
        #else
        return nil
        #endif
    }

    /// Updates custom extern handlers without restarting the live session.
    public func updateHandlers(
        sendHandlers: [NuxExternKey: NuxExternHandler],
        sourceHandlers: [NuxExternKey: NuxExternHandler]
    ) {
        router.updateHandlers(sendHandlers: sendHandlers, sourceHandlers: sourceHandlers)
    }

    /// Updates the terminal outcome callback.
    public func onOutcome(_ handler: (@MainActor @Sendable (NuxOutcome) -> Void)?) {
        self.outcomeHandler = handler
    }

    /// Explicitly dismisses the active experience (retiring and removing any
    /// persisted checkpoint so subsequent launches do not resurrect the dismissed
    /// experience), closes the session, and emits `.dismissed(reason:)`.
    public func dismiss(reason: String? = nil) async {
        dismissedExplicitly = true
        explicitDismissReason = reason
        if let checkpointWriter {
            checkpointWriter.retireAndRemove()
        } else {
            NuxCheckpointWriter.removeFile(at: configuration.persistenceURL)
        }
        #if os(iOS) && !targetEnvironment(macCatalyst) && NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
        if let edge = activeEdge {
            let nowMs = effectiveNow(explicit: nil)
            if let shown = await edge.shown {
                await edge.closed(shown, now: nowMs)
            }
        }
        await closeInternal(reason: .dismissed)
        #else
        await close()
        #endif
        // Ensure no late pre-dismissal checkpoint survived even if close raced.
        if let checkpointWriter {
            checkpointWriter.retireAndRemove()
        } else {
            NuxCheckpointWriter.removeFile(at: configuration.persistenceURL)
        }
        emitOutcomeOnce(.dismissed(reason: reason))
    }

    /// Closes the standalone session and releases its runtime resources while
    /// preserving any persisted checkpoint on disk for subsequent relaunches.
    public func close() async {
        #if os(iOS) && !targetEnvironment(macCatalyst) && NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
        await closeInternal(reason: .cancelled)
        #else
        isOpen = false
        nextWakeAt = nil
        #endif
    }

    #if os(iOS) && !targetEnvironment(macCatalyst) && NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
    private func closeInternal(reason: NuxMachineCloseReason) async {
        isOpen = false
        nextWakeAt = nil
        worldMonitor?.stop()
        worldMonitor = nil
        wakeTask?.cancel()
        wakeTask = nil
        drainTask?.cancel()
        drainTask = nil
        drainRequested = false
        lastDrainTimestamp = nil

        switch lifecycle {
        case .running(let edge):
            let closeTask = Task { @MainActor [weak self] in
                try? await edge.close(reason: reason)
                if let self, case .closing(let closing, _) = self.lifecycle, closing === edge {
                    self.lifecycle = .closed
                }
            }
            lifecycle = .closing(edge, closeTask)
            await closeTask.value
        case .closing(_, let closeTask):
            await closeTask.value
        case .idle, .starting:
            lifecycle = .closed
        case .closed:
            break
        }
    }

    private static func buildInitialEnvironment(
        colorScheme: NuxColorSchemeMode,
        supportsHaptics: Bool
    ) -> NuxMachineEnvironment {
        let traits = UITraitCollection.current
        let isDark: Bool
        switch colorScheme {
        case .dark:
            isDark = true
        case .light:
            isDark = false
        case .system:
            isDark = traits.userInterfaceStyle == .dark
        }
        var env = NuxMachineSheetPresenter.environment(
            dark: isDark,
            in: traits,
            reduceMotion: UIAccessibility.isReduceMotionEnabled,
            reduceTransparency: UIAccessibility.isReduceTransparencyEnabled,
            supportsHaptics: supportsHaptics
        )
        env.platformControls = false
        return env
    }
    #endif

    // MARK: - Shared Helpers (Used by NuxSession, NuxViewController, & Tests)

    nonisolated package static func uniqueClientStartEvents(from events: [String]) -> [String] {
        var seen: Set<String> = []
        var unique: [String] = []
        for event in events where seen.insert(event).inserted {
            unique.append(event)
        }
        return unique
    }

    /// Resolves the start event name from an explicit override or declared client starts.
    nonisolated package static func resolveStartEvent(
        explicit: String?,
        declaredClientEvents: [String]
    ) throws -> String {
        if let explicit, !explicit.isEmpty {
            return explicit
        }
        if declaredClientEvents.count == 1, let only = declaredClientEvents.first {
            return only
        }
        if declaredClientEvents.contains("$app_opened") {
            return "$app_opened"
        }
        if declaredClientEvents.contains("app_opened") {
            return "app_opened"
        }
        if declaredClientEvents.isEmpty {
            throw NuxError.startFailed("Experience declares no client start events")
        }
        let joined = declaredClientEvents.joined(separator: ", ")
        throw NuxError.startFailed(
            "Experience declares multiple client start events (\(joined)); pass startEvent explicitly"
        )
    }

    nonisolated package static func currentEpochMilliseconds() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1_000.0).rounded(.down))
    }

    #if os(iOS) && !targetEnvironment(macCatalyst) && NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
    nonisolated package static func encodeNamedValues(_ arguments: [String: NuxValue]) throws -> [NuxMachineNamedValue] {
        let sortedKeys = arguments.keys.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        return try sortedKeys.map { key in
            let value = arguments[key] ?? .null
            let scalar: NuxMachineValue
            switch value {
            case .bool(let flag):
                scalar = .bool(flag)
            case .number(let number):
                guard number.isFinite else {
                    throw NuxError.invalidValue("Start argument '\(key)' must be a finite number")
                }
                scalar = .number(number)
            case .string(let text):
                scalar = .text(text)
            case .null:
                scalar = .nothing
            case .durationMilliseconds, .momentMilliseconds, .list, .record:
                throw NuxError.invalidValue("Start argument '\(key)' must be a scalar value")
            }
            return NuxMachineNamedValue(name: key, value: scalar)
        }
    }

    nonisolated package static func applyInitialResources(
        _ resources: [String: NuxValue],
        to session: NuxMachineSession,
        now: Int64
    ) throws {
        let sortedKeys = resources.keys.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        for key in sortedKeys {
            guard let value = resources[key] else { continue }
            let json = try value.toResourceJSON()
            do {
                _ = try session.setResourceJSON(name: key, json: json, now: now)
            } catch let machineError as NuxMachineError {
                throw NuxError.machineFault(code: "machine.\(machineError.code)", detail: "\(machineError)")
            }
        }
    }

    private func effectiveNow(explicit: Int64?) -> Int64 {
        if let explicit {
            lastDeliveredNow = max(lastDeliveredNow, explicit)
            return lastDeliveredNow
        }
        if manualClockActive {
            return lastDeliveredNow
        }
        let wall = Self.currentEpochMilliseconds()
        lastDeliveredNow = max(lastDeliveredNow, wall)
        return lastDeliveredNow
    }

    private func scheduleMailboxDrain() {
        guard activeEdge != nil else { return }
        drainRequested = true
        guard drainTask == nil else { return }
        drainTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while self.drainRequested {
                self.drainRequested = false
                guard let edge = self.activeEdge, !Task.isCancelled else { break }
                let nowMs = self.effectiveNow(explicit: nil)
                await self.catchUpDueWakes(upTo: nowMs)
                guard self.activeEdge === edge, !Task.isCancelled else { break }

                let nowWall = ProcessInfo.processInfo.systemUptime
                let elapsed: Float
                if let last = self.lastDrainTimestamp {
                    elapsed = Float(max(0, min(0.1, nowWall - last)))
                } else {
                    elapsed = 0
                }
                self.lastDrainTimestamp = nowWall
                let frame = await edge.frame(elapsedSeconds: elapsed, now: nowMs)
                if frame.keepGoing {
                    // Pace continuous animations/transitions instead of busy-looping at 0s elapsed.
                    if self.manualClockActive {
                        break
                    }
                    try? await Task.sleep(nanoseconds: 16_000_000)
                    self.drainRequested = true
                }
            }
            self.lastDrainTimestamp = nil
            self.drainTask = nil
        }
    }

    private func drainPendingFramesNow(now: Int64) async {
        guard let edge = activeEdge else { return }
        _ = await edge.frame(elapsedSeconds: 0, now: now)
    }

    private func scheduleWakeTimer(for moment: Int64?) {
        wakeTask?.cancel()
        wakeTask = nil
        guard let moment, activeEdge != nil, !manualClockActive else { return }
        let delayMs = moment - Self.currentEpochMilliseconds()
        // Do NOT bind `self` strongly across the sleep so releasing the session
        // allows immediate deallocation and timer cancellation.
        wakeTask = Task { [weak self] in
            if delayMs > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
            }
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.nextWakeAt == moment else { return }
                Task { @MainActor [weak self] in
                    await self?.deliverScheduledWake(moment)
                }
            }
        }
    }

    private func deliverScheduledWake(_ moment: Int64) async {
        guard let edge = activeEdge, nextWakeAt == moment else { return }
        nextWakeAt = nil
        wakeTask = nil
        lastDeliveredNow = max(lastDeliveredNow, moment)
        await edge.wake(now: moment)
        scheduleMailboxDrain()
    }

    private func catchUpDueWakes(upTo nowMs: Int64) async {
        guard !manualClockActive, let edge = activeEdge else { return }
        var steps = 0
        while let due = nextWakeAt, due <= nowMs, steps < 1_000 {
            guard activeEdge === edge else { break }
            nextWakeAt = nil
            wakeTask?.cancel()
            wakeTask = nil
            lastDeliveredNow = max(lastDeliveredNow, due)
            await edge.wake(now: due)
            steps += 1
        }
    }

    private func deliverWorld(_ word: NuxMachineWorldWord) async {
        guard let edge = activeEdge else { return }
        let nowMs = effectiveNow(explicit: nil)
        await catchUpDueWakes(upTo: nowMs)
        guard activeEdge === edge else { return }
        await edge.world(word, now: nowMs)
        scheduleMailboxDrain()
    }

    private func deliverPresence(here: Bool) async {
        guard let edge = activeEdge else { return }
        let nowMs = effectiveNow(explicit: nil)
        if !here {
            // Deliver wakes that became due while the person was still present
            // before recording departure; on return, let the machine handle missed wakes.
            await catchUpDueWakes(upTo: nowMs)
            guard activeEdge === edge else { return }
        }
        await edge.presence(here: here, now: nowMs)
        scheduleMailboxDrain()
    }

    private func handleEdgeReport(_ report: NuxMachineEdgeReport) {
        switch report {
        case .delivered(let shown, let rows):
            let deliveryEnding: NuxMachineEnding? = rows.compactMap { row in
                if case .end(let ending) = row { return ending }
                return nil
            }.first
            var sawDismissInDelivery = false
            var sawEndInDelivery = false
            for row in rows {
                switch row {
                case .dismiss(let reason):
                    let isSynthesizedExitDismiss = (reason == nil && deliveryEnding == .exited)
                    if !isSynthesizedExitDismiss {
                        sawDismissInDelivery = true
                        receivedDismissRow = true
                        machineDismissReason = reason
                    }
                case .end:
                    sawEndInDelivery = true
                    let terminal: NuxOutcome
                    if dismissedExplicitly {
                        terminal = .dismissed(reason: explicitDismissReason)
                    } else if receivedDismissRow {
                        terminal = .dismissed(reason: machineDismissReason)
                    } else {
                        terminal = .exited
                    }
                    finishTerminal(terminal)
                case .wakeAt(let moment):
                    nextWakeAt = moment
                    scheduleWakeTimer(for: moment)
                case .assets:
                    break
                case .openWebSurface:
                    // Standalone sessions have no Nuxie cloud host to open a hosted web surface;
                    // cancel the handoff explicitly so the machine rolls back instead of hanging.
                    if let edge = activeEdge {
                        let nowMs = effectiveNow(explicit: nil)
                        Task {
                            _ = await edge.webSurfaceCancel(now: nowMs)
                        }
                    }
                }
            }
            // Scope dismissal state to the terminal presentation: if a later delivery
            // presents a fresh screen without dismissing/ending, clear prior dismissal.
            if !shown.isEmpty && !sawDismissInDelivery && !sawEndInDelivery {
                receivedDismissRow = false
                machineDismissReason = nil
            }
        case .notStarted(let reason):
            finishTerminal(.failed(.startFailed(reason ?? "experience did not start")))
        case .fault(let fault):
            finishTerminal(.failed(.machineFault(code: fault.code, detail: fault.detail)))
        }
    }

    private func finishTerminal(_ terminal: NuxOutcome) {
        isOpen = false
        nextWakeAt = nil
        wakeTask?.cancel()
        wakeTask = nil
        drainTask?.cancel()
        drainTask = nil
        drainRequested = false
        worldMonitor?.stop()
        worldMonitor = nil
        if case .running(let edge) = lifecycle {
            let closeReason: NuxMachineCloseReason
            switch terminal {
            case .exited:
                closeReason = .finished
            case .dismissed:
                closeReason = .dismissed
            case .failed:
                closeReason = .fault
            }
            let closeTask = Task { @MainActor [weak self] in
                try? await edge.close(reason: closeReason)
                if let self, case .closing(let closing, _) = self.lifecycle, closing === edge {
                    self.lifecycle = .closed
                }
            }
            lifecycle = .closing(edge, closeTask)
        }
        emitOutcomeOnce(terminal)
    }

    private func mapMachineError<T>(_ operation: String, _ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let machineError as NuxMachineError {
            throw NuxError.machineFault(code: "machine.\(machineError.code)", detail: "\(operation): \(machineError)")
        }
    }
    #endif

    private func emitOutcomeOnce(_ terminal: NuxOutcome) {
        guard outcome == nil else { return }
        outcome = terminal
        outcomeHandler?(terminal)
    }
}
