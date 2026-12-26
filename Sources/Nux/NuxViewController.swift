#if os(iOS) && !targetEnvironment(macCatalyst)
import Foundation
import os
import UIKit
#if NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import NuxEngine
import NuxMachine
#endif

private let nuxViewLogger = Logger(subsystem: "io.nuxie.nux", category: "NuxViewController")

/// Standalone UIKit view controller that loads, verifies, and embeds a Nux
/// experience inline inside its own bounds (honoring safe areas, Dynamic Type,
/// light/dark appearance, `prefersReducedMotion`, and container resizes) with
/// zero Nuxie Cloud dependency.
@MainActor
public final class NuxViewController: UIViewController {
    private enum Source {
        case bundle(NuxBundle)
        case loaded(NuxLoadedBundle)
    }

    private let source: Source
    private let configuration: NuxConfiguration
    private let router: NuxExternRouter
    private var outcomeHandler: (@MainActor @Sendable (NuxOutcome) -> Void)?
    private var currentColorScheme: NuxColorSchemeMode
    private var appliedResources: [String: NuxValue]
    private var pendingResources: [String: NuxValue]
    private var inFlightResourceKeys: Set<String> = []
    private var loadTask: Task<Void, Never>?
    private var didStart = false
    private var isTornDown = false
    private var emittedOutcome = false
    private var dismissedExplicitly = false
    private var lastDismissReason: String?
    private var receivedDismissRow = false
    private var checkpointWriter: NuxCheckpointWriter?
    private var worldMonitor: NuxStandaloneWorldMonitor?

    #if NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
    private var presenter: NuxMachineSheetPresenter?
    private var presenterStarted = false
    private var lastFault: NuxMachineEdgeFault?

    package var renderedFramesCountForTesting: Int {
        presenter?.screenLoop?.screens.first?.framesDrawn ?? 0
    }

    package var presenterStatusDescriptionForTesting: String {
        guard let presenter else { return "nil" }
        return String(describing: presenter.status)
    }

    package func hasLiveScreenPlayerForTesting() async -> Bool {
        guard let edge = presenter?.edge,
              let screen = presenter?.screenLoop?.screens.first else {
            return false
        }
        return await edge.screen(for: screen.shown) != nil
    }

    package func screenUsesSharedRendererForTesting() async throws -> Bool {
        guard let edge = presenter?.edge,
              let screen = presenter?.screenLoop?.screens.first,
              let runtime = await edge.screen(for: screen.shown) else {
            return false
        }
        let runtimeThread = try await runtime.executorThreadIdentity()
        let sharedThread = try await NuxieNativeSharedRenderer.shared.executorThreadIdentity()
        return runtimeThread == sharedThread
    }

    package func tickFrameForTesting() {
        presenter?.screenLoop?.tick(at: CACurrentMediaTime())
    }
    #endif

    public override var childForStatusBarStyle: UIViewController? {
        children.last
    }

    public override var childForStatusBarHidden: UIViewController? {
        children.last
    }

    public override var childForHomeIndicatorAutoHidden: UIViewController? {
        children.last
    }

    public init(bundle: NuxBundle, configuration: NuxConfiguration = NuxConfiguration()) {
        self.source = .bundle(bundle)
        self.configuration = configuration
        self.router = NuxExternRouter(
            sendHandlers: configuration.sendHandlers,
            sourceHandlers: configuration.sourceHandlers,
            app: configuration.app,
            store: configuration.store,
            health: configuration.health,
            auth: configuration.auth,
            system: configuration.system
        )
        self.outcomeHandler = configuration.onOutcome
        self.currentColorScheme = configuration.colorScheme
        self.appliedResources = [:]
        self.pendingResources = configuration.resources
        super.init(nibName: nil, bundle: nil)
        #if os(iOS) && !targetEnvironment(macCatalyst)
        let sceneProvider: @MainActor @Sendable () -> UIWindowScene? = { [weak self] in
            self?.viewIfLoaded?.window?.windowScene
        }
        var boundApp = configuration.app
        var boundStore = configuration.store
        var boundAuth = configuration.auth
        var boundSystem = configuration.system
        var didBind = false
        if let defaultApp = configuration.app as? NuxDefaultAppAdapter,
           !defaultApp.hasCustomWindowSceneProvider {
            boundApp = defaultApp.binding(windowSceneProvider: sceneProvider)
            didBind = true
        }
        if let defaultStore = configuration.store as? NuxStoreKitAdapter,
           !defaultStore.hasCustomWindowSceneProvider {
            boundStore = NuxStoreKitAdapter(windowSceneProvider: sceneProvider)
            didBind = true
        }
        if let defaultAuth = configuration.auth as? NuxDefaultAuthAdapter,
           !defaultAuth.hasCustomWindowSceneProvider {
            boundAuth = defaultAuth.binding(windowSceneProvider: sceneProvider)
            didBind = true
        }
        if let defaultSystem = configuration.system as? NuxDefaultSystemAdapter,
           !defaultSystem.hasCustomWindowSceneProvider {
            boundSystem = defaultSystem.binding(windowSceneProvider: sceneProvider)
            didBind = true
        }
        if didBind {
            self.router.update(
                sendHandlers: configuration.sendHandlers,
                sourceHandlers: configuration.sourceHandlers,
                app: boundApp,
                store: boundStore,
                health: configuration.health,
                auth: boundAuth,
                system: boundSystem
            )
        }
        #endif
    }

    public init(loadedBundle: NuxLoadedBundle, configuration: NuxConfiguration = NuxConfiguration()) {
        self.source = .loaded(loadedBundle)
        self.configuration = configuration
        self.router = NuxExternRouter(
            sendHandlers: configuration.sendHandlers,
            sourceHandlers: configuration.sourceHandlers,
            app: configuration.app,
            store: configuration.store,
            health: configuration.health,
            auth: configuration.auth,
            system: configuration.system
        )
        self.outcomeHandler = configuration.onOutcome
        self.currentColorScheme = configuration.colorScheme
        self.appliedResources = [:]
        self.pendingResources = configuration.resources
        super.init(nibName: nil, bundle: nil)
        #if os(iOS) && !targetEnvironment(macCatalyst)
        let sceneProvider: @MainActor @Sendable () -> UIWindowScene? = { [weak self] in
            self?.viewIfLoaded?.window?.windowScene
        }
        var boundApp = configuration.app
        var boundStore = configuration.store
        var boundAuth = configuration.auth
        var boundSystem = configuration.system
        var didBind = false
        if let defaultApp = configuration.app as? NuxDefaultAppAdapter,
           !defaultApp.hasCustomWindowSceneProvider {
            boundApp = defaultApp.binding(windowSceneProvider: sceneProvider)
            didBind = true
        }
        if let defaultStore = configuration.store as? NuxStoreKitAdapter,
           !defaultStore.hasCustomWindowSceneProvider {
            boundStore = NuxStoreKitAdapter(windowSceneProvider: sceneProvider)
            didBind = true
        }
        if let defaultAuth = configuration.auth as? NuxDefaultAuthAdapter,
           !defaultAuth.hasCustomWindowSceneProvider {
            boundAuth = defaultAuth.binding(windowSceneProvider: sceneProvider)
            didBind = true
        }
        if let defaultSystem = configuration.system as? NuxDefaultSystemAdapter,
           !defaultSystem.hasCustomWindowSceneProvider {
            boundSystem = defaultSystem.binding(windowSceneProvider: sceneProvider)
            didBind = true
        }
        if didBind {
            self.router.update(
                sendHandlers: configuration.sendHandlers,
                sourceHandlers: configuration.sourceHandlers,
                app: boundApp,
                store: boundStore,
                health: configuration.health,
                auth: boundAuth,
                system: boundSystem
            )
        }
        #endif
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("NuxViewController does not support Storyboard/NSCoder initialization")
    }

    deinit {
        loadTask?.cancel()
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        startIfNeeded()
    }

    public override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        if parent == nil && didStart {
            teardown()
        }
    }

    public override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || isMovingFromParent {
            teardown()
        }
    }

    public override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        #if NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
        presenter?.environmentChanged()
        #endif
    }

    /// Reactively updates host-supplied `resource client` values on the running experience.
    /// Only changed entries are encoded and sent; values are committed to the applied
    /// snapshot only once the runtime accepts the update.
    public func updateResources(_ resources: [String: NuxValue]) {
        pendingResources = resources
        #if NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
        flushPendingResources()
        #endif
    }

    /// Replaces custom extern handlers in-place without restarting the live surface.
    public func updateHandlers(
        sendHandlers: [NuxExternKey: NuxExternHandler],
        sourceHandlers: [NuxExternKey: NuxExternHandler]
    ) {
        router.updateHandlers(sendHandlers: sendHandlers, sourceHandlers: sourceHandlers)
    }

    /// Replaces custom extern handlers and `nux/app` / `nux/store` adapters in-place
    /// without restarting the live surface, preserving existing `health`, `auth`, and
    /// `system` adapters.
    public func updateAdapters(
        sendHandlers: [NuxExternKey: NuxExternHandler],
        sourceHandlers: [NuxExternKey: NuxExternHandler],
        app: (any NuxAppAdapter)?,
        store: (any NuxStoreDelegate)?
    ) {
        var resolvedApp = app
        var resolvedStore = store
        #if os(iOS) && !targetEnvironment(macCatalyst)
        let sceneProvider: @MainActor @Sendable () -> UIWindowScene? = { [weak self] in
            self?.viewIfLoaded?.window?.windowScene
        }
        if let defaultApp = app as? NuxDefaultAppAdapter,
           !defaultApp.hasCustomWindowSceneProvider {
            resolvedApp = defaultApp.binding(windowSceneProvider: sceneProvider)
        }
        if let defaultStore = store as? NuxStoreKitAdapter,
           !defaultStore.hasCustomWindowSceneProvider {
            resolvedStore = NuxStoreKitAdapter(windowSceneProvider: sceneProvider)
        }
        #endif
        router.update(
            sendHandlers: sendHandlers,
            sourceHandlers: sourceHandlers,
            app: resolvedApp,
            store: resolvedStore
        )
    }

    /// Replaces custom extern handlers and all standalone adapters in-place
    /// without restarting the live surface.
    public func updateAdapters(
        sendHandlers: [NuxExternKey: NuxExternHandler],
        sourceHandlers: [NuxExternKey: NuxExternHandler],
        app: (any NuxAppAdapter)?,
        store: (any NuxStoreDelegate)?,
        health: (any NuxHealthAdapter)?,
        auth: (any NuxAuthAdapter)?,
        system: (any NuxSystemAdapter)?
    ) {
        var resolvedApp = app
        var resolvedStore = store
        var resolvedAuth = auth
        var resolvedSystem = system
        #if os(iOS) && !targetEnvironment(macCatalyst)
        let sceneProvider: @MainActor @Sendable () -> UIWindowScene? = { [weak self] in
            self?.viewIfLoaded?.window?.windowScene
        }
        if let defaultApp = app as? NuxDefaultAppAdapter,
           !defaultApp.hasCustomWindowSceneProvider {
            resolvedApp = defaultApp.binding(windowSceneProvider: sceneProvider)
        }
        if let defaultStore = store as? NuxStoreKitAdapter,
           !defaultStore.hasCustomWindowSceneProvider {
            resolvedStore = NuxStoreKitAdapter(windowSceneProvider: sceneProvider)
        }
        if let defaultAuth = auth as? NuxDefaultAuthAdapter,
           !defaultAuth.hasCustomWindowSceneProvider {
            resolvedAuth = defaultAuth.binding(windowSceneProvider: sceneProvider)
        }
        if let defaultSystem = system as? NuxDefaultSystemAdapter,
           !defaultSystem.hasCustomWindowSceneProvider {
            resolvedSystem = defaultSystem.binding(windowSceneProvider: sceneProvider)
        }
        #endif
        router.update(
            sendHandlers: sendHandlers,
            sourceHandlers: sourceHandlers,
            app: resolvedApp,
            store: resolvedStore,
            health: health,
            auth: resolvedAuth,
            system: resolvedSystem
        )
    }

    /// Updates the color scheme policy on the active surface (retained even if called
    /// before asynchronous bundle loading completes).
    public func updateColorScheme(_ colorScheme: NuxColorSchemeMode) {
        currentColorScheme = colorScheme
        #if NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
        presenter?.colorSchemeMode = colorScheme.engineMode
        #endif
    }

    /// Updates the terminal outcome callback.
    public func updateOutcomeHandler(_ handler: (@MainActor @Sendable (NuxOutcome) -> Void)?) {
        outcomeHandler = handler
    }

    /// Programmatically dismisses the active experience, retires and clears any
    /// persisted checkpoint (even if called before mounting), and emits `.dismissed`.
    public func dismissExperience() async {
        dismissedExplicitly = true
        receivedDismissRow = true
        if let checkpointWriter {
            checkpointWriter.retireAndRemove()
        } else {
            NuxCheckpointWriter.removeFile(at: configuration.persistenceURL)
        }
        #if NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
        await presenter?.dismissPresented()
        #endif
        teardown()
        if let checkpointWriter {
            checkpointWriter.retireAndRemove()
        } else {
            NuxCheckpointWriter.removeFile(at: configuration.persistenceURL)
        }
        emitOutcomeOnce(.dismissed(reason: lastDismissReason))
    }

    /// Stops rendering and releases the underlying presenter cleanly while
    /// leaving any persisted checkpoint intact for app-restart resume.
    public func teardown() {
        guard !isTornDown else { return }
        isTornDown = true
        checkpointWriter?.retireWithoutRemoving()
        loadTask?.cancel()
        loadTask = nil
        worldMonitor?.stop()
        worldMonitor = nil
        #if NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
        presenter?.end()
        presenter = nil
        presenterStarted = false
        inFlightResourceKeys.removeAll()
        #endif
    }

    private func startIfNeeded() {
        guard !didStart, !isTornDown else { return }
        didStart = true

        #if NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let loaded: NuxLoadedBundle
                switch self.source {
                case .loaded(let existing):
                    loaded = existing
                case .bundle(let descriptor):
                    loaded = try await self.configuration.loader.load(descriptor)
                }
                guard !Task.isCancelled, !self.isTornDown else { return }
                try await self.mount(loadedBundle: loaded)
            } catch is CancellationError {
                return
            } catch {
                self.emitOutcomeOnce(.failed(Self.mapError(error)))
            }
        }
        #else
        emitOutcomeOnce(.failed(.unsupportedPlatform(
            "Standalone Nux rendering requires iOS with NuxMachine support"
        )))
        #endif
    }

    #if NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
    private func flushPendingResources() {
        guard presenterStarted, let presenter, !isTornDown else { return }
        let sortedKeys = pendingResources.keys.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        for key in sortedKeys {
            guard !inFlightResourceKeys.contains(key),
                  let value = pendingResources[key],
                  appliedResources[key] != value else {
                continue
            }
            let json: String
            do {
                json = try value.toResourceJSON()
            } catch {
                nuxViewLogger.error("Rejected non-encodable resource '\(key, privacy: .public)': \(error.localizedDescription, privacy: .public)")
                continue
            }
            inFlightResourceKeys.insert(key)
            presenter.setResourceJSON(name: key, json: json) { [weak self] result in
                guard let self else { return }
                self.inFlightResourceKeys.remove(key)
                switch result {
                case .success:
                    self.appliedResources[key] = value
                case .failure(let error):
                    nuxViewLogger.error("Reactive resource update '\(key, privacy: .public)' rejected: \(error.localizedDescription, privacy: .public)")
                }
                // Re-flush if a newer value arrived for this key while in flight
                // (regardless of whether the previous value succeeded or failed).
                if self.pendingResources[key] != value {
                    self.flushPendingResources()
                }
            }
        }
    }

    private func mount(loadedBundle: NuxLoadedBundle) async throws {
        let nowMs = NuxSession.currentEpochMilliseconds()
        let session: NuxMachineSession
        let addressSession: NuxMachineSession
        do {
            let planHandle = try NuxMachinePlanHandle(plan: loadedBundle.planBytes)
            session = try planHandle.openStandaloneSession()
            addressSession = try planHandle.openStandaloneSession()
        } catch let machineError as NuxMachineError {
            throw NuxError.machineFault(code: "machine.\(machineError.code)", detail: "\(machineError)")
        }

        let presenter = NuxMachineSheetPresenter(
            inlineContainer: self,
            presentationMode: configuration.presentationMode.machineMode,
            onStatus: { [weak self] status in
                self?.handleStatus(status)
            }
        )
        presenter.colorSchemeMode = currentColorScheme.engineMode
        presenter.onEdgeReport = { [weak self] report in
            self?.handleEdgeReport(report)
        }
        presenter.onOpenWebSurface = { [weak presenter] _ in
            Task { @MainActor in
                _ = await presenter?.webSurfaceCancel()
            }
        }

        let monitor = NuxStandaloneWorldMonitor(
            onClockChange: { [weak presenter] tz in
                presenter?.world(.clock(PrimerClock(timeZone: tz)))
            },
            onOnlineChange: { [weak presenter] online in
                presenter?.world(.online(online))
            },
            onPresenceChange: { [weak presenter] here in
                Task { @MainActor in
                    await presenter?.presence(here: here)
                }
            }
        )
        worldMonitor = monitor
        let initialOnline = await monitor.startAndReadInitialOnline()
        guard !Task.isCancelled, !isTornDown else {
            monitor.stop()
            return
        }

        // 1. Restore persisted checkpoint if configured and valid for this plan.
        let persistenceURL = configuration.persistenceURL
        var restoredDiskBytes: Data?
        if let persistenceURL, FileManager.default.fileExists(atPath: persistenceURL.path),
           let kept = try? Data(contentsOf: persistenceURL), !kept.isEmpty {
            do {
                try session.restore(kept)
                restoredDiskBytes = kept
            } catch {
                nuxViewLogger.warning("Discarding incompatible standalone checkpoint at \(persistenceURL.lastPathComponent, privacy: .public)")
            }
        }

        // 2. Supply required world clock, actual online state, and initial resources before start/resume.
        _ = try? session.clock(PrimerClock(timeZone: .current), now: nowMs)
        _ = try? session.online(initialOnline, now: nowMs)
        _ = try? session.clear(true, now: nowMs)

        let initialResources = pendingResources
        try NuxSession.applyInitialResources(initialResources, to: session, now: nowMs)
        appliedResources = initialResources

        // 3. Prepare beginning — defer fresh-start validation failure when a checkpoint may resume.
        let starts = try session.starts()
        let clientEvents = NuxSession.uniqueClientStartEvents(from: starts.filter { $0.place == .client && $0.surface != .web }.map(\.event))
        let beginning: NuxMachineBeginning
        if persistenceURL != nil {
            let freshStart = try? (
                NuxSession.resolveStartEvent(explicit: configuration.startEvent, declaredClientEvents: clientEvents),
                NuxSession.encodeNamedValues(configuration.startArguments)
            )
            beginning = .resumeOrEvent(freshStart?.0, values: freshStart?.1 ?? [])
        } else {
            let resolvedEvent = try NuxSession.resolveStartEvent(
                explicit: configuration.startEvent,
                declaredClientEvents: clientEvents
            )
            let namedValues = try NuxSession.encodeNamedValues(configuration.startArguments)
            beginning = .event(resolvedEvent, values: namedValues)
        }

        let writer = persistenceURL.map { NuxCheckpointWriter(url: $0, initialBytes: restoredDiskBytes) }
        checkpointWriter = writer
        let keepDisk: (@Sendable (Data) -> Bool)? = writer.map { checkpointWriter in
            { @Sendable bytes in checkpointWriter.write(bytes) }
        }
        router.setPermissionIncludesCanPrompt(
            NuxBundleManifest.planIncludesPermissionCanPrompt(
                planBytes: loadedBundle.planBytes,
                manifest: loadedBundle.manifest
            )
        )
        let callHandler = router.makeMachineCallHandler(allowsHostExterns: loadedBundle.allowsHostExterns)
        let byteSource = loadedBundle.makeMachineByteSource()
        let trustsNativeShaders = loadedBundle.trustsNativeShaders
        let allowsAudioPlayback = loadedBundle.trustsScripts || loadedBundle.allowsHostExterns
        let hapticsEnabled = configuration.hapticsEnabled
        let hapticAdapter = configuration.hapticAdapter

        self.presenter = presenter

        await presenter.start(beginning) { onReport in
            let edge = NuxMachineEdge(
                session: session,
                store: NuxStandaloneFallbackStore(),
                bytes: byteSource,
                keepDisk: keepDisk,
                callHandler: callHandler,
                engineStepDeadline: NuxMachineEdge.defaultEngineStepDeadline,
                hapticActuator: NuxHapticActuatorFactory.make(
                    hapticsEnabled: hapticsEnabled,
                    adapter: hapticAdapter
                ),
                trustsNativeShaders: trustsNativeShaders,
                allowsAudioPlayback: allowsAudioPlayback,
                onReport: onReport
            )
            return (edge: edge, addresses: addressSession)
        }
        guard !isTornDown else { return }
        presenterStarted = true

        // Flush any resource updates that arrived while the bundle was loading or starting.
        flushPendingResources()
    }

    private func handleEdgeReport(_ report: NuxMachineEdgeReport) {
        switch report {
        case .delivered(let shown, let rows):
            let deliveryEnding: NuxMachineEnding? = rows.compactMap { row in
                if case .end(let ending) = row { return ending }
                return nil
            }.first
            var sawDismiss = false
            var sawEnd = false
            for row in rows {
                switch row {
                case .dismiss(let reason):
                    let isSynthesizedExitDismiss = (reason == nil && deliveryEnding == .exited)
                    if !isSynthesizedExitDismiss {
                        sawDismiss = true
                        receivedDismissRow = true
                        lastDismissReason = reason
                    }
                case .end:
                    sawEnd = true
                case .wakeAt, .assets, .openWebSurface:
                    break
                }
            }
            if !shown.isEmpty && !sawDismiss && !sawEnd {
                receivedDismissRow = false
                lastDismissReason = nil
            }
        case .fault(let fault):
            lastFault = fault
        case .notStarted:
            break
        }
    }

    private func handleStatus(_ status: NuxMachineSheetStatus) {
        switch status.record {
        case .notStarted, .open:
            break
        case .ended:
            worldMonitor?.stop()
            worldMonitor = nil
            if dismissedExplicitly || receivedDismissRow {
                emitOutcomeOnce(.dismissed(reason: lastDismissReason))
            } else {
                emitOutcomeOnce(.exited)
            }
        case .fault(let code):
            worldMonitor?.stop()
            worldMonitor = nil
            emitOutcomeOnce(.failed(.machineFault(
                code: lastFault?.code ?? code,
                detail: lastFault?.detail ?? code
            )))
        case .didNotStart:
            worldMonitor?.stop()
            worldMonitor = nil
            emitOutcomeOnce(.failed(.startFailed("Experience did not start for the configured event")))
        }
    }
    #endif

    private func emitOutcomeOnce(_ outcome: NuxOutcome) {
        guard !emittedOutcome else { return }
        emittedOutcome = true
        outcomeHandler?(outcome)
    }

    private static func mapError(_ error: Error) -> NuxError {
        if let nuxError = error as? NuxError {
            return nuxError
        }
        #if NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
        if let machineError = error as? NuxMachineError {
            return .machineFault(code: "machine.\(machineError.code)", detail: "\(machineError)")
        }
        #endif
        return .machineFault(code: "host.error", detail: error.localizedDescription)
    }
}

/// Handle controlling a modally presented standalone Nux experience opened via `NuxPresenter`.
@MainActor
public final class NuxPresentationHandle {
    private let dismissAction: @MainActor () async -> Void
    private let teardownAction: @MainActor () -> Void
    private let updateResourcesAction: @MainActor ([String: NuxValue]) -> Void

    package init(
        dismiss: @escaping @MainActor () async -> Void,
        teardown: @escaping @MainActor () -> Void = {},
        updateResources: @escaping @MainActor ([String: NuxValue]) -> Void
    ) {
        self.dismissAction = dismiss
        self.teardownAction = teardown
        self.updateResourcesAction = updateResources
    }

    public func dismiss() async {
        await dismissAction()
    }

    /// Stops the active modal presentation and releases native UI resources without
    /// deleting any persisted checkpoint, matching `NuxViewController.teardown()`.
    public func teardown() {
        teardownAction()
    }

    public func updateResources(_ resources: [String: NuxValue]) {
        updateResourcesAction(resources)
    }
}

/// Modal UIKit presentation helper for standalone Nux experiences (native sheets/covers
/// presented directly over a host `UIViewController` without requiring Nuxie Cloud).
@MainActor
public enum NuxPresenter {
    @discardableResult
    public static func present(
        _ bundle: NuxBundle,
        from host: UIViewController,
        configuration: NuxConfiguration = NuxConfiguration()
    ) -> NuxPresentationHandle {
        presentInternal(source: .bundle(bundle), from: host, configuration: configuration)
    }

    @discardableResult
    public static func present(
        _ loadedBundle: NuxLoadedBundle,
        from host: UIViewController,
        configuration: NuxConfiguration = NuxConfiguration()
    ) -> NuxPresentationHandle {
        presentInternal(source: .loaded(loadedBundle), from: host, configuration: configuration)
    }

    private enum ModalSource {
        case bundle(NuxBundle)
        case loaded(NuxLoadedBundle)
    }

    private static func presentInternal(
        source: ModalSource,
        from host: UIViewController,
        configuration: NuxConfiguration
    ) -> NuxPresentationHandle {
        let controller = NuxModalPresentationCoordinator(
            source: source,
            host: host,
            configuration: configuration
        )
        controller.start()
        return NuxPresentationHandle(
            dismiss: { await controller.dismiss() },
            teardown: { controller.teardown() },
            updateResources: { controller.updateResources($0) }
        )
    }

    @MainActor
    private final class NuxModalPresentationCoordinator {
        private let source: ModalSource
        private weak var host: UIViewController?
        private let configuration: NuxConfiguration
        private let router: NuxExternRouter
        private var appliedResources: [String: NuxValue] = [:]
        private var pendingResources: [String: NuxValue]
        private var inFlightResourceKeys: Set<String> = []
        private var loadTask: Task<Void, Never>?
        private var isTornDown = false
        private var emittedOutcome = false
        private var dismissedExplicitly = false
        private var receivedDismissRow = false
        private var lastDismissReason: String?
        private var checkpointWriter: NuxCheckpointWriter?
        private var worldMonitor: NuxStandaloneWorldMonitor?
        private var dismissContinuations: [CheckedContinuation<Void, Never>] = []
        private var selfRetention: NuxModalPresentationCoordinator?

        #if NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
        private var presenter: NuxMachineSheetPresenter?
        private var presenterStarted = false
        private var lastFault: NuxMachineEdgeFault?
        #endif

        init(source: ModalSource, host: UIViewController, configuration: NuxConfiguration) {
            self.source = source
            self.host = host
            self.configuration = configuration
            self.pendingResources = configuration.resources
            var resolvedApp = configuration.app
            var resolvedStore = configuration.store
            var resolvedAuth = configuration.auth
            var resolvedSystem = configuration.system
            #if os(iOS) && !targetEnvironment(macCatalyst)
            let sceneProvider: @MainActor @Sendable () -> UIWindowScene? = { [weak host] in
                host?.viewIfLoaded?.window?.windowScene
            }
            if let defaultApp = configuration.app as? NuxDefaultAppAdapter,
               !defaultApp.hasCustomWindowSceneProvider {
                resolvedApp = defaultApp.binding(windowSceneProvider: sceneProvider)
            }
            if let defaultStore = configuration.store as? NuxStoreKitAdapter,
               !defaultStore.hasCustomWindowSceneProvider {
                resolvedStore = NuxStoreKitAdapter(windowSceneProvider: sceneProvider)
            }
            if let defaultAuth = configuration.auth as? NuxDefaultAuthAdapter,
               !defaultAuth.hasCustomWindowSceneProvider {
                resolvedAuth = defaultAuth.binding(windowSceneProvider: sceneProvider)
            }
            if let defaultSystem = configuration.system as? NuxDefaultSystemAdapter,
               !defaultSystem.hasCustomWindowSceneProvider {
                resolvedSystem = defaultSystem.binding(windowSceneProvider: sceneProvider)
            }
            #endif
            self.router = NuxExternRouter(
                sendHandlers: configuration.sendHandlers,
                sourceHandlers: configuration.sourceHandlers,
                app: resolvedApp,
                store: resolvedStore,
                health: configuration.health,
                auth: resolvedAuth,
                system: resolvedSystem
            )
        }

        func start() {
            selfRetention = self
            #if NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
            loadTask = Task { @MainActor [weak self] in
                guard let self else { return }
                guard !Task.isCancelled, !self.isTornDown, !self.dismissedExplicitly else {
                    self.releaseIfFinished()
                    return
                }
                do {
                    let loaded: NuxLoadedBundle
                    switch self.source {
                    case .loaded(let existing): loaded = existing
                    case .bundle(let descriptor): loaded = try await self.configuration.loader.load(descriptor)
                    }
                    guard !Task.isCancelled, !self.isTornDown, !self.dismissedExplicitly, let host = self.host else {
                        if !self.isTornDown {
                            self.finish(outcome: .dismissed(reason: self.lastDismissReason))
                        } else {
                            self.releaseIfFinished()
                        }
                        return
                    }
                    try await self.runModal(loadedBundle: loaded, host: host)
                } catch is CancellationError {
                    self.releaseIfFinished()
                } catch {
                    let mapped = (error as? NuxError) ?? .machineFault(code: "host.error", detail: error.localizedDescription)
                    self.finish(outcome: .failed(mapped))
                }
            }
            #else
            finish(outcome: .failed(.unsupportedPlatform(
                "Standalone Nux presentation requires iOS with NuxMachine support"
            )))
            #endif
        }

        func updateResources(_ resources: [String: NuxValue]) {
            guard !isTornDown else { return }
            pendingResources = resources
            #if NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
            flushPendingResources()
            #endif
        }

        func teardown() {
            guard !isTornDown else { return }
            isTornDown = true
            checkpointWriter?.retireWithoutRemoving()
            loadTask?.cancel()
            loadTask = nil
            worldMonitor?.stop()
            worldMonitor = nil
            #if NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
            presenterStarted = false
            inFlightResourceKeys.removeAll()
            presenter?.end()
            #endif
            releaseIfFinished()
        }

        func dismiss() async {
            guard !isTornDown else { return }
            dismissedExplicitly = true
            receivedDismissRow = true
            if let checkpointWriter {
                checkpointWriter.retireAndRemove()
            } else {
                NuxCheckpointWriter.removeFile(at: configuration.persistenceURL)
            }
            loadTask?.cancel()
            worldMonitor?.stop()
            worldMonitor = nil
            #if NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
            if let presenter {
                await presenter.dismissPresented()
                presenterStarted = false
                inFlightResourceKeys.removeAll()
                // If dismissPresented() already started dismissing UIKit (!wants),
                // wait for that dismissal to finish before calling end() so we
                // never race an in-flight UIKit dismiss(animated: true) transition.
                if presenter.screenClaim.wants {
                    presenter.end()
                }
                if presenter.screenClaim.showing {
                    await withCheckedContinuation { continuation in
                        if !presenter.screenClaim.showing {
                            continuation.resume()
                        } else {
                            dismissContinuations.append(continuation)
                        }
                    }
                }
                presenter.end()
            }
            #endif
            if let checkpointWriter {
                checkpointWriter.retireAndRemove()
            } else {
                NuxCheckpointWriter.removeFile(at: configuration.persistenceURL)
            }
            finish(outcome: .dismissed(reason: lastDismissReason))
        }

        #if NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
        private func flushPendingResources() {
            guard presenterStarted, let presenter, !emittedOutcome, !isTornDown else { return }
            let sortedKeys = pendingResources.keys.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
            for key in sortedKeys {
                guard !inFlightResourceKeys.contains(key),
                      let value = pendingResources[key],
                      appliedResources[key] != value else {
                    continue
                }
                let json: String
                do {
                    json = try value.toResourceJSON()
                } catch {
                    nuxViewLogger.error("Rejected non-encodable modal resource '\(key, privacy: .public)': \(error.localizedDescription, privacy: .public)")
                    continue
                }
                inFlightResourceKeys.insert(key)
                presenter.setResourceJSON(name: key, json: json) { [weak self] result in
                    guard let self else { return }
                    self.inFlightResourceKeys.remove(key)
                    switch result {
                    case .success:
                        self.appliedResources[key] = value
                    case .failure(let error):
                        nuxViewLogger.error("Reactive modal resource update '\(key, privacy: .public)' rejected: \(error.localizedDescription, privacy: .public)")
                    }
                    if self.pendingResources[key] != value {
                        self.flushPendingResources()
                    }
                }
            }
        }

        private func runModal(loadedBundle: NuxLoadedBundle, host: UIViewController) async throws {
            let nowMs = NuxSession.currentEpochMilliseconds()
            let planHandle = try NuxMachinePlanHandle(plan: loadedBundle.planBytes)
            let session = try planHandle.openStandaloneSession()
            let addressSession = try planHandle.openStandaloneSession()

            let presenter = NuxMachineSheetPresenter(host: host) { [weak self] status in
                self?.handleStatus(status)
            }
            presenter.colorSchemeMode = configuration.colorScheme.engineMode
            presenter.onOpenWebSurface = { [weak presenter] _ in
                Task { @MainActor in
                    _ = await presenter?.webSurfaceCancel()
                }
            }
            presenter.onScreenClaim = { [weak self] claim in
                guard let self else { return }
                if !claim.showing {
                    self.resumeDismissWaiters()
                }
                self.releaseIfFinished()
            }
            presenter.onEdgeReport = { [weak self] report in
                guard let self else { return }
                switch report {
                case .delivered(let shown, let rows):
                    let deliveryEnding: NuxMachineEnding? = rows.compactMap { row in
                        if case .end(let ending) = row { return ending }
                        return nil
                    }.first
                    var sawDismiss = false
                    var sawEnd = false
                    for row in rows {
                        switch row {
                        case .dismiss(let reason):
                            let isSynthesizedExitDismiss = (reason == nil && deliveryEnding == .exited)
                            if !isSynthesizedExitDismiss {
                                sawDismiss = true
                                self.receivedDismissRow = true
                                self.lastDismissReason = reason
                            }
                        case .end:
                            sawEnd = true
                        case .wakeAt, .assets, .openWebSurface:
                            break
                        }
                    }
                    if !shown.isEmpty && !sawDismiss && !sawEnd {
                        self.receivedDismissRow = false
                        self.lastDismissReason = nil
                    }
                case .fault(let fault):
                    self.lastFault = fault
                case .notStarted:
                    break
                }
            }

            let monitor = NuxStandaloneWorldMonitor(
                onClockChange: { [weak presenter] tz in
                    presenter?.world(.clock(PrimerClock(timeZone: tz)))
                },
                onOnlineChange: { [weak presenter] online in
                    presenter?.world(.online(online))
                },
                onPresenceChange: { [weak presenter] here in
                    Task { @MainActor in
                        await presenter?.presence(here: here)
                    }
                }
            )
            worldMonitor = monitor
            let initialOnline = await monitor.startAndReadInitialOnline()
            guard !Task.isCancelled, !isTornDown, !dismissedExplicitly else {
                monitor.stop()
                releaseIfFinished()
                return
            }

            let persistenceURL = configuration.persistenceURL
            var restoredDiskBytes: Data?
            if let persistenceURL, FileManager.default.fileExists(atPath: persistenceURL.path),
               let kept = try? Data(contentsOf: persistenceURL), !kept.isEmpty {
                do {
                    try session.restore(kept)
                    restoredDiskBytes = kept
                } catch {
                    nuxViewLogger.warning("Discarding incompatible standalone checkpoint at \(persistenceURL.lastPathComponent, privacy: .public)")
                }
            }

            _ = try? session.clock(PrimerClock(timeZone: .current), now: nowMs)
            _ = try? session.online(initialOnline, now: nowMs)
            _ = try? session.clear(true, now: nowMs)

            let initialResources = pendingResources
            try NuxSession.applyInitialResources(initialResources, to: session, now: nowMs)
            appliedResources = initialResources

            let starts = try session.starts()
            let clientEvents = NuxSession.uniqueClientStartEvents(from: starts.filter { $0.place == .client && $0.surface != .web }.map(\.event))
            let beginning: NuxMachineBeginning
            if persistenceURL != nil {
                let freshStart = try? (
                    NuxSession.resolveStartEvent(explicit: configuration.startEvent, declaredClientEvents: clientEvents),
                    NuxSession.encodeNamedValues(configuration.startArguments)
                )
                beginning = .resumeOrEvent(freshStart?.0, values: freshStart?.1 ?? [])
            } else {
                let resolvedEvent = try NuxSession.resolveStartEvent(
                    explicit: configuration.startEvent,
                    declaredClientEvents: clientEvents
                )
                let namedValues = try NuxSession.encodeNamedValues(configuration.startArguments)
                beginning = .event(resolvedEvent, values: namedValues)
            }

            let writer = persistenceURL.map { NuxCheckpointWriter(url: $0, initialBytes: restoredDiskBytes) }
            checkpointWriter = writer
            let keepDisk: (@Sendable (Data) -> Bool)? = writer.map { checkpointWriter in
                { @Sendable bytes in checkpointWriter.write(bytes) }
            }
            router.setPermissionIncludesCanPrompt(
            NuxBundleManifest.planIncludesPermissionCanPrompt(
                planBytes: loadedBundle.planBytes,
                manifest: loadedBundle.manifest
            )
        )
        let callHandler = router.makeMachineCallHandler(allowsHostExterns: loadedBundle.allowsHostExterns)
            let byteSource = loadedBundle.makeMachineByteSource()
            let trustsNativeShaders = loadedBundle.trustsNativeShaders
            let allowsAudioPlayback = loadedBundle.trustsScripts || loadedBundle.allowsHostExterns
            let hapticsEnabled = configuration.hapticsEnabled
            let hapticAdapter = configuration.hapticAdapter

            self.presenter = presenter

            await presenter.start(beginning) { onReport in
                let edge = NuxMachineEdge(
                    session: session,
                    store: NuxStandaloneFallbackStore(),
                    bytes: byteSource,
                    keepDisk: keepDisk,
                    callHandler: callHandler,
                    engineStepDeadline: NuxMachineEdge.defaultEngineStepDeadline,
                    hapticActuator: NuxHapticActuatorFactory.make(
                        hapticsEnabled: hapticsEnabled,
                        adapter: hapticAdapter
                    ),
                    trustsNativeShaders: trustsNativeShaders,
                    allowsAudioPlayback: allowsAudioPlayback,
                    onReport: onReport
                )
                return (edge: edge, addresses: addressSession)
            }
            guard !isTornDown, !dismissedExplicitly else {
                releaseIfFinished()
                return
            }
            presenterStarted = true
            flushPendingResources()
            releaseIfFinished()
        }

        private func handleStatus(_ status: NuxMachineSheetStatus) {
            switch status.record {
            case .notStarted, .open:
                break
            case .ended:
                finish(outcome: (dismissedExplicitly || receivedDismissRow) ? .dismissed(reason: lastDismissReason) : .exited)
            case .fault(let code):
                finish(outcome: .failed(.machineFault(
                    code: lastFault?.code ?? code,
                    detail: lastFault?.detail ?? code
                )))
            case .didNotStart:
                finish(outcome: .failed(.startFailed("Experience did not start for the configured event")))
            }
        }
        #endif

        private func resumeDismissWaiters() {
            guard !dismissContinuations.isEmpty else { return }
            let waiters = dismissContinuations
            dismissContinuations.removeAll()
            for waiter in waiters {
                waiter.resume()
            }
        }

        private func finish(outcome: NuxOutcome) {
            guard !emittedOutcome, !isTornDown else {
                releaseIfFinished()
                return
            }
            emittedOutcome = true
            worldMonitor?.stop()
            worldMonitor = nil
            configuration.onOutcome?(outcome)
            releaseIfFinished()
        }

        private func releaseIfFinished() {
            guard emittedOutcome || isTornDown else { return }
            #if NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
            if presenter?.screenClaim.showing == true {
                return
            }
            resumeDismissWaiters()
            presenter = nil
            #else
            resumeDismissWaiters()
            #endif
            selfRetention = nil
        }
    }
}

#if NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
extension NuxPresentationMode {
    package var machineMode: NuxMachinePresentationMode {
        switch self {
        case .automatic: return .automatic
        case .inlineOnly: return .inlineOnly
        case .nativeModals: return .nativeModals
        }
    }
}
#endif
#endif
