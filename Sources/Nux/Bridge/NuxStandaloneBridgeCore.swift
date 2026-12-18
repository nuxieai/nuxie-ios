import Foundation
#if os(iOS) && !targetEnvironment(macCatalyst) && canImport(UIKit)
import UIKit
#endif

#if os(iOS) && !targetEnvironment(macCatalyst) && canImport(UIKit)
/// Modal presentation host returned by a custom `modalHostProvider` (for example,
/// Flutter's registrar view controller or Godot's pass-through overlay window).
@MainActor
public struct NuxBridgeModalPresentationHost {
    public let viewController: UIViewController
    public let onTeardown: @MainActor @Sendable (_ immediate: Bool) -> Void

    public init(
        viewController: UIViewController,
        onTeardown: @escaping @MainActor @Sendable (_ immediate: Bool) -> Void = { _ in }
    ) {
        self.viewController = viewController
        self.onTeardown = onTeardown
    }
}
#endif

/// Configuration options customizing `NuxStandaloneBridgeCore` behavior across wrapper hosts.
public struct NuxStandaloneBridgeOptions: Sendable {
    /// Human-readable bridge label used in diagnostic messages (e.g. `"React Native"`, `"Flutter"`, `"Unity"`, `"Godot"`, `"Unreal"`).
    public var bridgeLabel: String
    /// Optional resolver for `"flutter_asset"` bundle sources `(assetKey, package) -> bundleRelativePath`.
    public var flutterAssetResolver: (@Sendable (String, String?) -> String)?
    /// Whether outgoing extern and store events stamp `handlerGeneration` (used by Godot).
    public var trackHandlerGenerations: Bool
    /// Whether inline views also emit `.intrinsicSize` events through the bridge event sink on layout changes.
    public var emitIntrinsicSizeEvents: Bool
    /// Timeout for host extern calls (`send` and `source`) in nanoseconds (default 30s).
    public var externTimeoutNanoseconds: UInt64
    /// Timeout for custom store `product` / `has` lookups in nanoseconds (default 30s).
    public var storeLookupTimeoutNanoseconds: UInt64
    /// Timeout for custom store `purchase` / `restore` calls in nanoseconds (default 120s).
    public var storePurchaseTimeoutNanoseconds: UInt64
    /// Failure reason returned when the active event sink rejects an event (`false`).
    public var sinkRejectedReason: String
    /// Failure message returned when the active event sink rejects an event (`false`).
    public var sinkRejectedMessage: String
    /// Loader used for `preload` and session configuration (defaults to `NuxLoader.shared`).
    public var loader: NuxLoader

    #if os(iOS) && !targetEnvironment(macCatalyst) && canImport(UIKit)
    /// Optional provider supplying the host `UIViewController` (and teardown hook) for modal presentations.
    /// When `nil`, presentations attach to the active key window's top-most `UIViewController`.
    public var modalHostProvider: (@MainActor @Sendable () throws -> NuxBridgeModalPresentationHost)?

    public init(
        bridgeLabel: String = "Standalone",
        flutterAssetResolver: (@Sendable (String, String?) -> String)? = nil,
        trackHandlerGenerations: Bool = false,
        emitIntrinsicSizeEvents: Bool = false,
        externTimeoutNanoseconds: UInt64 = 30_000_000_000,
        storeLookupTimeoutNanoseconds: UInt64 = 30_000_000_000,
        storePurchaseTimeoutNanoseconds: UInt64 = 120_000_000_000,
        sinkRejectedReason: String = "bridge_detached",
        sinkRejectedMessage: String = "Standalone Nux bridge has no active event listener.",
        loader: NuxLoader = .shared,
        modalHostProvider: (@MainActor @Sendable () throws -> NuxBridgeModalPresentationHost)? = nil
    ) {
        self.bridgeLabel = bridgeLabel
        self.flutterAssetResolver = flutterAssetResolver
        self.trackHandlerGenerations = trackHandlerGenerations
        self.emitIntrinsicSizeEvents = emitIntrinsicSizeEvents
        self.externTimeoutNanoseconds = externTimeoutNanoseconds
        self.storeLookupTimeoutNanoseconds = storeLookupTimeoutNanoseconds
        self.storePurchaseTimeoutNanoseconds = storePurchaseTimeoutNanoseconds
        self.sinkRejectedReason = sinkRejectedReason
        self.sinkRejectedMessage = sinkRejectedMessage
        self.loader = loader
        self.modalHostProvider = modalHostProvider
    }
    #else
    public init(
        bridgeLabel: String = "Standalone",
        flutterAssetResolver: (@Sendable (String, String?) -> String)? = nil,
        trackHandlerGenerations: Bool = false,
        emitIntrinsicSizeEvents: Bool = false,
        externTimeoutNanoseconds: UInt64 = 30_000_000_000,
        storeLookupTimeoutNanoseconds: UInt64 = 30_000_000_000,
        storePurchaseTimeoutNanoseconds: UInt64 = 120_000_000_000,
        sinkRejectedReason: String = "bridge_detached",
        sinkRejectedMessage: String = "Standalone Nux bridge has no active event listener.",
        loader: NuxLoader = .shared
    ) {
        self.bridgeLabel = bridgeLabel
        self.flutterAssetResolver = flutterAssetResolver
        self.trackHandlerGenerations = trackHandlerGenerations
        self.emitIntrinsicSizeEvents = emitIntrinsicSizeEvents
        self.externTimeoutNanoseconds = externTimeoutNanoseconds
        self.storeLookupTimeoutNanoseconds = storeLookupTimeoutNanoseconds
        self.storePurchaseTimeoutNanoseconds = storePurchaseTimeoutNanoseconds
        self.sinkRejectedReason = sinkRejectedReason
        self.sinkRejectedMessage = sinkRejectedMessage
        self.loader = loader
    }
    #endif
}

/// Shared zero-cloud standalone Nux bridge runtime used by Apple wrapper SDKs
/// (React Native, Flutter, Unity, Godot, Unreal Engine).
///
/// Owns bundle preloading, modal and inline session lifecycles, reactive resource and
/// adapter updates, async `(library, name)` extern and `NuxStoreDelegate` request/reply
/// correlation, multi-emitter routing, and deterministic detach cleanup.
public final class NuxStandaloneBridgeCore: @unchecked Sendable {
    /// Callback receiving outbound `NuxBridgeEvent` messages.
    /// Return `false` if no listener is attached or the transport outbox is full so pending
    /// extern and store continuations fail fast instead of waiting for timeouts.
    public typealias EventSink = @Sendable (_ event: NuxBridgeEvent) -> Bool

    private struct ModalMetadata {
        let colorScheme: NuxColorSchemeMode
        let registeredExternKeys: Set<NuxExternKey>
        let useDefaultAppAdapter: Bool
        let storeMode: NuxBridgeStoreMode
    }

    private struct PendingExtern {
        let sessionId: String
        let continuation: CheckedContinuation<NuxExternResult, Never>
    }

    private struct PendingStoreProduct {
        let sessionId: String
        let continuation: CheckedContinuation<Result<NuxStoreProduct?, Error>, Never>
    }

    private struct PendingStoreHas {
        let sessionId: String
        let continuation: CheckedContinuation<Result<Bool, Error>, Never>
    }

    private struct PendingStoreStatus {
        let sessionId: String
        let continuation: CheckedContinuation<NuxStorePurchaseStatus, Never>
    }

    @MainActor
    private final class OutcomeFlag {
        var finished = false
    }

    #if os(iOS) && !targetEnvironment(macCatalyst) && canImport(UIKit)
    @MainActor
    private final class ModalHostTeardownBox {
        private var action: (@MainActor @Sendable (Bool) -> Void)?
        private var tornDown = false

        func setAction(_ action: @escaping @MainActor @Sendable (Bool) -> Void) {
            self.action = action
        }

        func tearDown(immediate: Bool = false) {
            guard !tornDown else { return }
            tornDown = true
            let callback = action
            action = nil
            callback?(immediate)
        }
    }

    private struct ModalSession {
        let handle: NuxPresentationHandle
        let hostTeardown: ModalHostTeardownBox
        var resources: [String: NuxValue]
        var requestedDismissReason: String?
    }

    private struct InlineSession {
        let viewController: NuxViewController
        var resources: [String: NuxValue]
        var useDefaultAppAdapter: Bool
        var storeMode: NuxBridgeStoreMode
        var storeDelegate: (any NuxStoreDelegate)?
        var requestedDismissReason: String?
    }

    private enum ActiveSession {
        case modal(ModalSession)
        case inline(InlineSession)
    }

    private enum PendingInlineOp: Sendable {
        case updateResources([String: NuxValue])
        case setColorScheme(NuxColorSchemeMode)
        case updateHandlers(NuxBridgeHandlerUpdate)
        case dismiss(String?)
    }
    #endif

    private static let maxInvalidatedSessionIds = 256
    private static let maxRetainedGenerations = 64
    private static let maxCanceledBeforePresent = 64

    private let options: NuxStandaloneBridgeOptions
    private let lock = NSLock()
    private var defaultEventSink: EventSink?
    private var emitters: [UUID: EventSink] = [:]
    private var sessionEmitters: [String: UUID] = [:]
    private var sessionGenerations: [String: UInt64] = [:]
    private var runtimeGeneration: UInt64 = 0
    private var invalidatedSessionIds: Set<String> = []
    private var invalidatedSessionOrder: [String] = []
    private var handlerGenerations: [String: Int] = [:]
    private var handlerGenerationOrder: [String] = []
    private var canceledBeforePresent: Set<String> = []
    private var canceledBeforePresentOrder: [String] = []
    private var modalMetadata: [String: ModalMetadata] = [:]
    private var pendingExterns: [String: PendingExtern] = [:]
    private var pendingStoreProducts: [String: PendingStoreProduct] = [:]
    private var pendingStoreHas: [String: PendingStoreHas] = [:]
    private var pendingStoreStatuses: [String: PendingStoreStatus] = [:]

    #if os(iOS) && !targetEnvironment(macCatalyst) && canImport(UIKit)
    @MainActor
    private var sessions: [String: ActiveSession] = [:]

    @MainActor
    private var inlineViews: [String: NuxViewController] = [:]

    @MainActor
    private var inlineContainers: [String: NuxBridgeInlineContainerView] = [:]

    @MainActor
    private var pendingInlineOps: [String: [PendingInlineOp]] = [:]
    #endif

    public init(
        eventSink: EventSink? = nil,
        options: NuxStandaloneBridgeOptions = NuxStandaloneBridgeOptions()
    ) {
        self.defaultEventSink = eventSink
        self.options = options
    }

    // MARK: - Event Sink & Multi-Emitter Management

    /// Replaces the default single event sink (used when no per-session emitter token owns the session).
    public func setEventSink(_ sink: EventSink?) {
        lock.withLock {
            defaultEventSink = sink
        }
    }

    /// Registers an emitter closure and returns a token for session-scoped routing and cleanup.
    public func registerEmitter(_ sink: @escaping EventSink) -> UUID {
        let token = UUID()
        lock.withLock {
            emitters[token] = sink
        }
        return token
    }

    /// Unregisters a previously registered emitter, cancelling sessions owned by it (or all sessions
    /// if no emitters and no default event sink remain).
    public func unregisterEmitter(_ token: UUID) {
        let (ownedSessions, noListenersRemain): ([String], Bool) = lock.withLock {
            emitters.removeValue(forKey: token)
            var matched: [String] = []
            for (sessionId, owner) in sessionEmitters where owner == token {
                matched.append(sessionId)
                sessionEmitters.removeValue(forKey: sessionId)
                sessionGenerations.removeValue(forKey: sessionId)
                modalMetadata.removeValue(forKey: sessionId)
                markSessionInvalidatedLocked(sessionId)
            }
            return (matched, emitters.isEmpty && defaultEventSink == nil)
        }
        if noListenersRemain {
            cancelAll(reason: "bridge_invalidated")
        } else if !ownedSessions.isEmpty {
            cancelSessions(ownedSessions, reason: "bridge_invalidated")
        }
    }

    // MARK: - Bundle Preload

    /// Parses a wire `NuxSource` JSON string and preloads/verifies the bundle via `options.loader`.
    public func preload(sourceJson: String) async throws {
        let sourceObject = try NuxBridgeWire.parseJSONObject(sourceJson, label: "source")
        let bundle = try NuxBridgeWire.parseBundle(
            sourceObject,
            flutterAssetResolver: options.flutterAssetResolver
        )
        _ = try await options.loader.load(bundle)
    }

    // MARK: - iOS UIKit Presentation & Inline View Lifecycle

    #if os(iOS) && !targetEnvironment(macCatalyst) && canImport(UIKit)
    /// Presents a standalone Nux experience modally from the configured host view controller.
    @MainActor
    public func present(startPayloadJson: String, emitterToken: UUID? = nil) throws {
        let parsed = try NuxBridgeWire.parseSessionStart(
            startPayloadJson,
            flutterAssetResolver: options.flutterAssetResolver
        )
        if parsed.presentationMode == .inlineOnly {
            throw NuxBridgeFailure(
                code: "unsupportedOperation",
                message: "Modal Nux presentations do not support presentationMode 'inline_only'; use an inline view or 'automatic'/'native_modals'."
            )
        }
        if consumeCanceledBeforePresent(parsed.sessionId) {
            throw NuxBridgeFailure(
                code: "operationTimeout",
                message: "Presentation request was cancelled before native present executed."
            )
        }
        let host = try resolveModalHost()
        try startModalPresentation(parsed: parsed, host: host, emitterToken: emitterToken)
    }

    /// Presents a standalone Nux experience modally, optionally waiting up to 0.5s for any
    /// in-flight UIKit modal transition on the default host view controller to finish first.
    @MainActor
    public func presentAsync(
        startPayloadJson: String,
        emitterToken: UUID? = nil,
        waitForPendingTransitions: Bool = true
    ) async throws {
        let parsed = try NuxBridgeWire.parseSessionStart(
            startPayloadJson,
            flutterAssetResolver: options.flutterAssetResolver
        )
        if parsed.presentationMode == .inlineOnly {
            throw NuxBridgeFailure(
                code: "unsupportedOperation",
                message: "Modal Nux presentations do not support presentationMode 'inline_only'; use an inline view or 'automatic'/'native_modals'."
            )
        }
        let startGeneration = lock.withLock { runtimeGeneration }
        if consumeCanceledBeforePresent(parsed.sessionId) {
            throw NuxBridgeFailure(
                code: "operationTimeout",
                message: "Presentation request timed out before native present executed."
            )
        }
        if waitForPendingTransitions && options.modalHostProvider == nil {
            let stabilized = await waitForPendingModalTransitions(
                sessionId: parsed.sessionId,
                startGeneration: startGeneration
            )
            let currentGeneration = lock.withLock { runtimeGeneration }
            guard currentGeneration == startGeneration else {
                throw NuxBridgeFailure(
                    code: "runtimeDetached",
                    message: "\(options.bridgeLabel) bridge detached before presentation started."
                )
            }
            if consumeCanceledBeforePresent(parsed.sessionId) {
                throw NuxBridgeFailure(
                    code: "operationTimeout",
                    message: "Presentation request timed out before native present executed."
                )
            }
            guard stabilized else {
                throw NuxBridgeFailure(
                    code: "hostTransitionInProgress",
                    message: "Host view controller is still completing a modal transition."
                )
            }
        }
        let host = try resolveModalHost()
        try startModalPresentation(parsed: parsed, host: host, emitterToken: emitterToken)
    }

    /// Pre-registers an inline session before its native container view mounts so early
    /// `updateResources`, `setColorScheme`, `updateHandlers`, or `dismiss` calls are queued
    /// and replayed in order once `mountInlineView` runs.
    @MainActor
    public func registerInlineSession(sessionId: String, emitterToken: UUID? = nil) {
        lock.withLock {
            if let emitterToken {
                sessionEmitters[sessionId] = emitterToken
            }
            sessionGenerations[sessionId] = runtimeGeneration
        }
        if sessions[sessionId] == nil && pendingInlineOps[sessionId] == nil {
            pendingInlineOps[sessionId] = []
        }
    }

    /// Parses `payloadJson`, creates a `NuxViewController`, embeds it inside `container`,
    /// replays any queued inline operations, and returns the session ID.
    @MainActor
    @discardableResult
    public func mountInlineView(
        payloadJson: String,
        in container: UIView,
        emitterToken: UUID? = nil,
        onSizeChange: (@Sendable (CGSize) -> Void)? = nil
    ) throws -> String {
        let parsed = try NuxBridgeWire.parseSessionStart(
            payloadJson,
            flutterAssetResolver: options.flutterAssetResolver
        )
        let sessionId = parsed.sessionId
        let registrationValid: Bool = lock.withLock {
            if invalidatedSessionIds.contains(sessionId) {
                return false
            }
            if let existingGeneration = sessionGenerations[sessionId],
               existingGeneration != runtimeGeneration {
                return false
            }
            if let emitterToken {
                guard emitters[emitterToken] != nil else { return false }
                sessionEmitters[sessionId] = emitterToken
            } else if let owner = sessionEmitters[sessionId], emitters[owner] == nil {
                return false
            } else if sessionGenerations[sessionId] != nil && emitters.isEmpty && defaultEventSink == nil {
                return false
            }
            sessionGenerations[sessionId] = runtimeGeneration
            return true
        }
        guard registrationValid else {
            pendingInlineOps.removeValue(forKey: sessionId)
            throw NuxBridgeFailure(
                code: "runtimeDetached",
                message: "Inline standalone Nux session was invalidated before mounting."
            )
        }
        if options.trackHandlerGenerations || parsed.handlerGeneration != nil {
            recordHandlerGeneration(sessionId: sessionId, generation: parsed.handlerGeneration ?? 0)
        }

        let built = buildConfiguration(from: parsed, hostTeardown: nil)
        let viewController = NuxViewController(
            bundle: parsed.bundle,
            configuration: built.configuration
        )
        inlineViews[sessionId] = viewController
        if !built.outcomeFlag.finished {
            sessions[sessionId] = .inline(InlineSession(
                viewController: viewController,
                resources: parsed.resources,
                useDefaultAppAdapter: parsed.useDefaultAppAdapter,
                storeMode: parsed.storeMode,
                storeDelegate: built.storeDelegate,
                requestedDismissReason: nil
            ))
        } else {
            clearSessionTracking(sessionId: sessionId)
        }

        let shouldEmitSizeEvents = options.emitIntrinsicSizeEvents
        let sizeHandler: (@MainActor (CGSize) -> Void)?
        if onSizeChange != nil || shouldEmitSizeEvents {
            sizeHandler = { [weak self] size in
                onSizeChange?(size)
                if shouldEmitSizeEvents {
                    _ = self?.emitEvent(.intrinsicSize(
                        sessionId: sessionId,
                        width: Double(size.width),
                        height: Double(size.height)
                    ))
                }
            }
        } else {
            sizeHandler = nil
        }

        let hostView = NuxBridgeInlineContainerView(
            frame: container.bounds,
            childViewController: viewController,
            onSizeChange: sizeHandler
        )
        hostView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(hostView)
        inlineContainers[sessionId] = hostView

        if let queued = pendingInlineOps.removeValue(forKey: sessionId),
           !queued.isEmpty,
           !built.outcomeFlag.finished {
            replayPendingInlineOps(sessionId: sessionId, ops: queued)
        }
        return sessionId
    }

    /// Unmounts and disposes an active inline view session.
    @MainActor
    public func unmountInlineView(sessionId: String) {
        disposeView(sessionId: sessionId)
    }

    /// Detaches and tears down an inline view controller and cancels its pending continuations.
    @MainActor
    public func disposeView(sessionId: String) {
        pendingInlineOps.removeValue(forKey: sessionId)
        let removedSession = sessions.removeValue(forKey: sessionId)
        if let container = inlineContainers.removeValue(forKey: sessionId) {
            container.markDisposed()
            container.removeFromSuperview()
        }
        let viewController = inlineViews.removeValue(forKey: sessionId) ?? {
            if case .inline(let inline) = removedSession {
                return inline.viewController
            }
            return nil
        }()
        if let viewController {
            Self.detachAndTeardown(viewController)
        }
        clearSessionTracking(sessionId: sessionId)
        cancelPending(sessionId: sessionId, reason: "view_disposed")
    }
    #endif

    // MARK: - Live Session Updates & Lifecycle

    /// Merges tagged resource updates into an active (or queued inline) session.
    public func updateResources(sessionId: String, resourcesJson: String) throws {
        let rawMap = try NuxBridgeWire.parseJSONObject(resourcesJson, label: "resources")
        let patch = try NuxBridgeWire.parseValueMap(rawMap)
        #if os(iOS) && !targetEnvironment(macCatalyst) && canImport(UIKit)
        runOnMainActor { core in
            core.applyResourceUpdateOnMainActor(sessionId: sessionId, patch: patch)
        }
        #else
        _ = (sessionId, patch)
        #endif
    }

    /// Updates the color scheme of an inline session, or rejects runtime mutations on modal sessions.
    public func setColorScheme(sessionId: String, colorScheme: String) throws {
        let mode = try NuxBridgeWire.parseColorScheme(colorScheme)
        if let metadata = lock.withLock({ modalMetadata[sessionId] }) {
            if metadata.colorScheme != mode {
                throw NuxBridgeFailure(
                    code: "unsupportedOperation",
                    message: "iOS modal Nux presentations do not support changing colorScheme after start; pass colorScheme in NuxConfiguration."
                )
            }
            return
        }
        #if os(iOS) && !targetEnvironment(macCatalyst) && canImport(UIKit)
        runOnMainActor { core in
            core.applyColorSchemeOnMainActor(sessionId: sessionId, mode: mode)
        }
        #endif
    }

    /// Parses a handler-update JSON payload and applies it to the target session.
    public func updateHandlers(sessionId: String, handlersJson: String) throws {
        let update = try NuxBridgeWire.parseHandlerUpdate(handlersJson)
        try updateHandlers(sessionId: sessionId, update: update)
    }

    /// Applies typed extern key and adapter updates to the target session.
    public func updateHandlers(
        sessionId: String,
        sendKeys: [NuxExternKey],
        sourceKeys: [NuxExternKey],
        useDefaultAppAdapter: Bool? = nil,
        storeMode: NuxBridgeStoreMode? = nil,
        handlerGeneration: Int? = nil
    ) throws {
        try updateHandlers(
            sessionId: sessionId,
            update: NuxBridgeHandlerUpdate(
                sendKeys: sendKeys,
                sourceKeys: sourceKeys,
                useDefaultAppAdapter: useDefaultAppAdapter,
                storeMode: storeMode,
                handlerGeneration: handlerGeneration
            )
        )
    }

    /// Applies a parsed `NuxBridgeHandlerUpdate` to the target session.
    public func updateHandlers(sessionId: String, update: NuxBridgeHandlerUpdate) throws {
        let orderedKeys = update.orderedExternKeys
        let allKeys = Set(orderedKeys)

        if let metadata = lock.withLock({ modalMetadata[sessionId] }) {
            let effectiveApp = update.useDefaultAppAdapter ?? metadata.useDefaultAppAdapter
            let effectiveStore = update.storeMode ?? metadata.storeMode
            if metadata.registeredExternKeys != allKeys
                || metadata.useDefaultAppAdapter != effectiveApp
                || metadata.storeMode != effectiveStore {
                throw NuxBridgeFailure(
                    code: "unsupportedOperation",
                    message: "iOS modal Nux presentations do not support changing registered extern keys or host adapters after start; swap handler callbacks with the same keys."
                )
            }
            if let generation = update.handlerGeneration {
                recordHandlerGeneration(sessionId: sessionId, generation: generation)
            }
            return
        }

        if let generation = update.handlerGeneration {
            recordHandlerGeneration(sessionId: sessionId, generation: generation)
        }

        #if os(iOS) && !targetEnvironment(macCatalyst) && canImport(UIKit)
        runOnMainActor { core in
            core.applyHandlerUpdateOnMainActor(sessionId: sessionId, update: update)
        }
        #endif
    }

    /// Dismisses an active session (or queues dismissal for a pending inline/pre-present session).
    public func dismiss(sessionId: String, reason: String? = nil) async {
        #if os(iOS) && !targetEnvironment(macCatalyst) && canImport(UIKit)
        await dismissOnMainActor(sessionId: sessionId, reason: reason)
        #else
        if reason == "present_timeout" && !sessionId.isEmpty {
            recordCanceledBeforePresent(sessionId)
        }
        clearSessionTracking(sessionId: sessionId)
        let normalizedReason = reason?.isEmpty == false ? reason : nil
        cancelPending(sessionId: sessionId, reason: normalizedReason ?? "dismissed")
        #endif
    }

    /// Cancels all pending continuations immediately, invalidates in-flight session generations,
    /// and tears down active native sessions without deleting persisted checkpoints.
    public func cancelAll(reason: String = "cancelled") {
        let (cutoffGeneration, externs, products, hasCalls, statuses) = lock.withLock {
            let cutoff = runtimeGeneration
            runtimeGeneration &+= 1
            for sid in sessionEmitters.keys {
                markSessionInvalidatedLocked(sid)
            }
            for (sid, generation) in sessionGenerations where generation <= cutoff {
                markSessionInvalidatedLocked(sid)
            }
            let snapshot = (
                cutoff,
                Array(pendingExterns.values),
                Array(pendingStoreProducts.values),
                Array(pendingStoreHas.values),
                Array(pendingStoreStatuses.values)
            )
            pendingExterns.removeAll()
            pendingStoreProducts.removeAll()
            pendingStoreHas.removeAll()
            pendingStoreStatuses.removeAll()
            sessionEmitters.removeAll()
            modalMetadata.removeAll()
            handlerGenerations.removeAll()
            handlerGenerationOrder.removeAll()
            canceledBeforePresent.removeAll()
            canceledBeforePresentOrder.removeAll()
            return snapshot
        }

        let detachedMessage = "\(options.bridgeLabel) bridge detached."
        for pending in externs {
            pending.continuation.resume(returning: .failure(
                code: .refused,
                reason: reason,
                message: detachedMessage
            ))
        }
        for pending in products {
            pending.continuation.resume(returning: .failure(NuxStoreError.other(reason)))
        }
        for pending in hasCalls {
            pending.continuation.resume(returning: .failure(NuxStoreError.other(reason)))
        }
        for pending in statuses {
            pending.continuation.resume(returning: .failed)
        }

        #if os(iOS) && !targetEnvironment(macCatalyst) && canImport(UIKit)
        // Execute synchronously when already on MainThread so host teardown (e.g. Godot/Unreal)
        // cannot race with a subsequent session start; otherwise hop to MainActor retaining `self`
        // so detach cleanup triggered from a wrapper's `deinit` still completes.
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                self.teardownStaleSessionsOnMainActor(cutoffGeneration: cutoffGeneration)
            }
        } else {
            Task { @MainActor in
                self.teardownStaleSessionsOnMainActor(cutoffGeneration: cutoffGeneration)
            }
        }
        #else
        lock.withLock {
            for (sid, generation) in sessionGenerations where generation <= cutoffGeneration {
                sessionGenerations.removeValue(forKey: sid)
            }
        }
        #endif
    }

    // MARK: - Extern & Store Continuation Completion

    /// Completes a pending host extern request from a JSON wire reply string.
    public func completeExternCall(requestId: String, resultJson: String) {
        let parsed: NuxExternResult
        do {
            parsed = try NuxBridgeWire.parseExternResult(json: resultJson)
        } catch {
            parsed = .failure(
                code: .shape,
                reason: "invalid_extern_result",
                message: error.localizedDescription
            )
        }
        completeExternCall(requestId: requestId, result: parsed)
    }

    /// Completes a pending host extern request with a typed `NuxExternResult`.
    public func completeExternCall(requestId: String, result: NuxExternResult) {
        let pending = lock.withLock { pendingExterns.removeValue(forKey: requestId) }
        pending?.continuation.resume(returning: result)
    }

    /// Completes a pending custom store `product` request from a JSON wire reply string.
    public func completeStoreProduct(requestId: String, responseJson: String) {
        let parsed: Result<NuxStoreProduct?, Error>
        do {
            parsed = try NuxBridgeWire.parseStoreProductResponse(json: responseJson)
        } catch {
            parsed = .failure(NuxStoreError.other("Malformed store product response."))
        }
        completeStoreProduct(requestId: requestId, result: parsed)
    }

    /// Completes a pending custom store `product` request with a typed result.
    public func completeStoreProduct(requestId: String, result: Result<NuxStoreProduct?, Error>) {
        let pending = lock.withLock { pendingStoreProducts.removeValue(forKey: requestId) }
        pending?.continuation.resume(returning: result)
    }

    /// Completes a pending custom store `has` entitlement request from a JSON wire reply string.
    public func completeStoreHas(requestId: String, responseJson: String) {
        let parsed: Result<Bool, Error>
        do {
            parsed = try NuxBridgeWire.parseStoreHasResponse(json: responseJson)
        } catch {
            parsed = .failure(NuxStoreError.other("Malformed store entitlement response."))
        }
        completeStoreHas(requestId: requestId, result: parsed)
    }

    /// Completes a pending custom store `has` entitlement request with a typed result.
    public func completeStoreHas(requestId: String, result: Result<Bool, Error>) {
        let pending = lock.withLock { pendingStoreHas.removeValue(forKey: requestId) }
        pending?.continuation.resume(returning: result)
    }

    /// Completes a pending custom store `purchase` or `restore` request from a wire status string.
    public func completeStoreStatus(requestId: String, status: String) {
        completeStoreStatus(requestId: requestId, status: NuxBridgeWire.parseStorePurchaseStatus(status))
    }

    /// Completes a pending custom store `purchase` or `restore` request with a typed status.
    public func completeStoreStatus(requestId: String, status: NuxStorePurchaseStatus) {
        let pending = lock.withLock { pendingStoreStatuses.removeValue(forKey: requestId) }
        pending?.continuation.resume(returning: status)
    }

    // MARK: - Internal Extern & Store Request Dispatch

    internal func makeStoreDelegate(sessionId: String, storeMode: NuxBridgeStoreMode) -> (any NuxStoreDelegate)? {
        switch storeMode {
        case .default:
            return NuxStoreKitAdapter()
        case .disabled:
            return nil
        case .custom:
            return NuxBridgeStoreDelegate(sessionId: sessionId, bridgeLabel: options.bridgeLabel, core: self)
        }
    }

    internal func makeExternHandlers(
        sessionId: String,
        kind: String,
        keys: [NuxExternKey]
    ) -> [NuxExternKey: NuxExternHandler] {
        var handlers: [NuxExternKey: NuxExternHandler] = [:]
        handlers.reserveCapacity(keys.count)
        let label = options.bridgeLabel
        for key in keys {
            handlers[key] = { [weak self] arguments in
                guard let self else {
                    return .failure(
                        code: .refused,
                        reason: "bridge_detached",
                        message: "\(label) bridge detached."
                    )
                }
                return await self.invokeExtern(
                    sessionId: sessionId,
                    kind: kind,
                    key: key,
                    arguments: arguments
                )
            }
        }
        return handlers
    }

    internal func invokeExtern(
        sessionId: String,
        kind: String,
        key: NuxExternKey,
        arguments: [String: NuxValue]
    ) async -> NuxExternResult {
        let requestId = UUID().uuidString
        let awaited = kind == "source"
        let timeoutNs = options.externTimeoutNanoseconds
        let expiresAtMs: Int64? = awaited ? Self.deadlineMilliseconds(afterNanoseconds: timeoutNs) : nil

        return await withCheckedContinuation { continuation in
            let (admitted, generation): (Bool, Int?) = lock.withLock {
                guard isSessionLiveLocked(sessionId) else {
                    return (false, nil)
                }
                pendingExterns[requestId] = PendingExtern(sessionId: sessionId, continuation: continuation)
                return (true, currentHandlerGenerationLocked(for: sessionId))
            }
            guard admitted else {
                continuation.resume(returning: .failure(
                    code: .refused,
                    reason: "bridge_invalidated",
                    message: "\(options.bridgeLabel) bridge detached."
                ))
                return
            }

            let event = NuxBridgeEvent.externCall(
                sessionId: sessionId,
                requestId: requestId,
                kind: kind,
                library: key.library,
                name: key.name,
                awaited: awaited,
                arguments: arguments,
                expiresAtMs: expiresAtMs,
                handlerGeneration: generation
            )
            if !emitEvent(event) {
                let removed = lock.withLock { pendingExterns.removeValue(forKey: requestId) }
                removed?.continuation.resume(returning: .failure(
                    code: .refused,
                    reason: options.sinkRejectedReason,
                    message: options.sinkRejectedMessage
                ))
                return
            }

            let label = options.bridgeLabel
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: timeoutNs)
                guard let self else { return }
                let expired = self.lock.withLock { self.pendingExterns.removeValue(forKey: requestId) }
                expired?.continuation.resume(returning: .failure(
                    code: .timeout,
                    reason: "extern_timeout",
                    message: "\(label) handler for \(key.displayName) timed out."
                ))
            }
        }
    }

    internal func requestStoreProduct(sessionId: String, productId: String) async throws -> NuxStoreProduct? {
        let requestId = UUID().uuidString
        let timeoutNs = options.storeLookupTimeoutNanoseconds
        let expiresAtMs = Self.deadlineMilliseconds(afterNanoseconds: timeoutNs)

        let result: Result<NuxStoreProduct?, Error> = await withCheckedContinuation { continuation in
            let (admitted, generation): (Bool, Int?) = lock.withLock {
                guard isSessionLiveLocked(sessionId) else {
                    return (false, nil)
                }
                pendingStoreProducts[requestId] = PendingStoreProduct(sessionId: sessionId, continuation: continuation)
                return (true, currentHandlerGenerationLocked(for: sessionId))
            }
            guard admitted else {
                continuation.resume(returning: .failure(NuxStoreError.other("bridge_invalidated")))
                return
            }

            let event = NuxBridgeEvent.storeProduct(
                sessionId: sessionId,
                requestId: requestId,
                productId: productId,
                expiresAtMs: expiresAtMs,
                handlerGeneration: generation
            )
            if !emitEvent(event) {
                let removed = lock.withLock { pendingStoreProducts.removeValue(forKey: requestId) }
                removed?.continuation.resume(returning: .failure(NuxStoreError.other(options.sinkRejectedReason)))
                return
            }

            Task { [weak self] in
                try? await Task.sleep(nanoseconds: timeoutNs)
                guard let self else { return }
                let expired = self.lock.withLock { self.pendingStoreProducts.removeValue(forKey: requestId) }
                expired?.continuation.resume(returning: .failure(NuxStoreError.timeout))
            }
        }
        return try result.get()
    }

    internal func requestStoreHas(sessionId: String, productId: String) async throws -> Bool {
        let requestId = UUID().uuidString
        let timeoutNs = options.storeLookupTimeoutNanoseconds
        let expiresAtMs = Self.deadlineMilliseconds(afterNanoseconds: timeoutNs)

        let result: Result<Bool, Error> = await withCheckedContinuation { continuation in
            let (admitted, generation): (Bool, Int?) = lock.withLock {
                guard isSessionLiveLocked(sessionId) else {
                    return (false, nil)
                }
                pendingStoreHas[requestId] = PendingStoreHas(sessionId: sessionId, continuation: continuation)
                return (true, currentHandlerGenerationLocked(for: sessionId))
            }
            guard admitted else {
                continuation.resume(returning: .failure(NuxStoreError.other("bridge_invalidated")))
                return
            }

            let event = NuxBridgeEvent.storeHas(
                sessionId: sessionId,
                requestId: requestId,
                productId: productId,
                expiresAtMs: expiresAtMs,
                handlerGeneration: generation
            )
            if !emitEvent(event) {
                let removed = lock.withLock { pendingStoreHas.removeValue(forKey: requestId) }
                removed?.continuation.resume(returning: .failure(NuxStoreError.other(options.sinkRejectedReason)))
                return
            }

            Task { [weak self] in
                try? await Task.sleep(nanoseconds: timeoutNs)
                guard let self else { return }
                let expired = self.lock.withLock { self.pendingStoreHas.removeValue(forKey: requestId) }
                expired?.continuation.resume(returning: .failure(NuxStoreError.timeout))
            }
        }
        return try result.get()
    }

    internal func requestStoreStatus(
        sessionId: String,
        operation: String,
        productId: String?
    ) async -> NuxStorePurchaseStatus {
        let requestId = UUID().uuidString
        let timeoutNs = options.storePurchaseTimeoutNanoseconds
        let expiresAtMs = Self.deadlineMilliseconds(afterNanoseconds: timeoutNs)

        return await withCheckedContinuation { continuation in
            let (admitted, generation): (Bool, Int?) = lock.withLock {
                guard isSessionLiveLocked(sessionId) else {
                    return (false, nil)
                }
                pendingStoreStatuses[requestId] = PendingStoreStatus(sessionId: sessionId, continuation: continuation)
                return (true, currentHandlerGenerationLocked(for: sessionId))
            }
            guard admitted else {
                continuation.resume(returning: .failed)
                return
            }

            let event: NuxBridgeEvent
            if operation == "purchase", let productId {
                event = .storePurchase(
                    sessionId: sessionId,
                    requestId: requestId,
                    productId: productId,
                    expiresAtMs: expiresAtMs,
                    handlerGeneration: generation
                )
            } else {
                event = .storeRestore(
                    sessionId: sessionId,
                    requestId: requestId,
                    expiresAtMs: expiresAtMs,
                    handlerGeneration: generation
                )
            }

            if !emitEvent(event) {
                let removed = lock.withLock { pendingStoreStatuses.removeValue(forKey: requestId) }
                removed?.continuation.resume(returning: .failed)
                return
            }

            Task { [weak self] in
                try? await Task.sleep(nanoseconds: timeoutNs)
                guard let self else { return }
                let expired = self.lock.withLock { self.pendingStoreStatuses.removeValue(forKey: requestId) }
                expired?.continuation.resume(returning: .failed)
            }
        }
    }

    // MARK: - Private Event Dispatch & Session Tracking

    @discardableResult
    private func emitEvent(_ event: NuxBridgeEvent) -> Bool {
        let sessionId = event.sessionId
        let targets: [EventSink] = lock.withLock {
            if let owner = sessionEmitters[sessionId] {
                if let direct = emitters[owner] {
                    return [direct]
                }
                return []
            }
            if !emitters.isEmpty {
                return Array(emitters.values)
            }
            if let defaultEventSink {
                return [defaultEventSink]
            }
            return []
        }
        guard !targets.isEmpty else { return false }
        var delivered = false
        for target in targets {
            if target(event) {
                delivered = true
            }
        }
        return delivered
    }

    private func isSessionLiveLocked(_ sessionId: String) -> Bool {
        if invalidatedSessionIds.contains(sessionId) {
            return false
        }
        if let generation = sessionGenerations[sessionId], generation < runtimeGeneration {
            return false
        }
        if let owner = sessionEmitters[sessionId] {
            return emitters[owner] != nil
        }
        return !emitters.isEmpty || defaultEventSink != nil
    }

    private func currentHandlerGenerationLocked(for sessionId: String) -> Int? {
        if let recorded = handlerGenerations[sessionId] {
            return recorded
        }
        return options.trackHandlerGenerations ? 0 : nil
    }

    private func recordHandlerGeneration(sessionId: String, generation: Int) {
        lock.withLock {
            if handlerGenerations[sessionId] == nil {
                handlerGenerationOrder.append(sessionId)
            }
            handlerGenerations[sessionId] = generation
            while handlerGenerationOrder.count > Self.maxRetainedGenerations {
                let evicted = handlerGenerationOrder.removeFirst()
                handlerGenerations.removeValue(forKey: evicted)
            }
        }
    }

    private func markSessionInvalidatedLocked(_ sessionId: String) {
        if invalidatedSessionIds.insert(sessionId).inserted {
            invalidatedSessionOrder.append(sessionId)
            while invalidatedSessionOrder.count > Self.maxInvalidatedSessionIds {
                let evicted = invalidatedSessionOrder.removeFirst()
                invalidatedSessionIds.remove(evicted)
            }
        }
    }

    private func recordCanceledBeforePresent(_ sessionId: String) {
        lock.withLock {
            if canceledBeforePresent.insert(sessionId).inserted {
                canceledBeforePresentOrder.append(sessionId)
                while canceledBeforePresentOrder.count > Self.maxCanceledBeforePresent {
                    let evicted = canceledBeforePresentOrder.removeFirst()
                    canceledBeforePresent.remove(evicted)
                }
            }
        }
    }

    private func consumeCanceledBeforePresent(_ sessionId: String) -> Bool {
        lock.withLock {
            guard canceledBeforePresent.remove(sessionId) != nil else {
                return false
            }
            canceledBeforePresentOrder.removeAll { $0 == sessionId }
            return true
        }
    }

    private func clearSessionTracking(sessionId: String) {
        lock.withLock {
            modalMetadata.removeValue(forKey: sessionId)
            sessionEmitters.removeValue(forKey: sessionId)
            sessionGenerations.removeValue(forKey: sessionId)
            handlerGenerations.removeValue(forKey: sessionId)
            handlerGenerationOrder.removeAll { $0 == sessionId }
        }
    }

    private func cancelSessions(_ sessionIds: [String], reason: String) {
        for sid in sessionIds {
            cancelPending(sessionId: sid, reason: reason)
        }
        #if os(iOS) && !targetEnvironment(macCatalyst) && canImport(UIKit)
        runOnMainActor { core in
            for sid in sessionIds {
                core.clearSessionTracking(sessionId: sid)
                core.pendingInlineOps.removeValue(forKey: sid)
                let removed = core.sessions.removeValue(forKey: sid)
                switch removed {
                case .modal(let modal):
                    modal.handle.teardown()
                    modal.hostTeardown.tearDown(immediate: true)
                case .inline:
                    core.disposeView(sessionId: sid)
                case nil:
                    if core.inlineViews[sid] != nil || core.inlineContainers[sid] != nil {
                        core.disposeView(sessionId: sid)
                    }
                }
            }
        }
        #endif
    }

    private func cancelPending(sessionId: String, reason: String) {
        let (externs, products, hasCalls, statuses) = lock.withLock {
            var matchedExterns: [PendingExtern] = []
            for (key, value) in pendingExterns where value.sessionId == sessionId {
                matchedExterns.append(value)
                pendingExterns.removeValue(forKey: key)
            }
            var matchedProducts: [PendingStoreProduct] = []
            for (key, value) in pendingStoreProducts where value.sessionId == sessionId {
                matchedProducts.append(value)
                pendingStoreProducts.removeValue(forKey: key)
            }
            var matchedHas: [PendingStoreHas] = []
            for (key, value) in pendingStoreHas where value.sessionId == sessionId {
                matchedHas.append(value)
                pendingStoreHas.removeValue(forKey: key)
            }
            var matchedStatuses: [PendingStoreStatus] = []
            for (key, value) in pendingStoreStatuses where value.sessionId == sessionId {
                matchedStatuses.append(value)
                pendingStoreStatuses.removeValue(forKey: key)
            }
            return (matchedExterns, matchedProducts, matchedHas, matchedStatuses)
        }

        for pending in externs {
            pending.continuation.resume(returning: .failure(
                code: .refused,
                reason: reason,
                message: "Standalone Nux session ended."
            ))
        }
        for pending in products {
            pending.continuation.resume(returning: .failure(NuxStoreError.other(reason)))
        }
        for pending in hasCalls {
            pending.continuation.resume(returning: .failure(NuxStoreError.other(reason)))
        }
        for pending in statuses {
            pending.continuation.resume(returning: .failed)
        }
    }

    private static func deadlineMilliseconds(afterNanoseconds nanoseconds: UInt64) -> Int64 {
        let nowMs = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
        let deltaMs = Int64(min(nanoseconds / 1_000_000, UInt64(Int64.max - max(nowMs, 0))))
        return nowMs + deltaMs
    }

    // MARK: - Private iOS UIKit Helpers

    #if os(iOS) && !targetEnvironment(macCatalyst) && canImport(UIKit)
    private func runOnMainActor(_ work: @escaping @MainActor @Sendable (NuxStandaloneBridgeCore) -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                work(self)
            }
        } else {
            Task { @MainActor [weak self] in
                guard let self else { return }
                work(self)
            }
        }
    }

    @MainActor
    private func resolveModalHost() throws -> NuxBridgeModalPresentationHost {
        if let provider = options.modalHostProvider {
            return try provider()
        }
        guard let host = Self.topMostViewController() else {
            throw NuxBridgeFailure(
                code: "noHostViewController",
                message: "No active iOS view controller is available to present Nux."
            )
        }
        return NuxBridgeModalPresentationHost(viewController: host)
    }

    @MainActor
    private func startModalPresentation(
        parsed: NuxBridgeSessionStart,
        host: NuxBridgeModalPresentationHost,
        emitterToken: UUID?
    ) throws {
        let sessionId = parsed.sessionId
        let hostTeardown = ModalHostTeardownBox()
        hostTeardown.setAction(host.onTeardown)

        lock.withLock {
            if let emitterToken {
                sessionEmitters[sessionId] = emitterToken
            }
            sessionGenerations[sessionId] = runtimeGeneration
        }
        if options.trackHandlerGenerations || parsed.handlerGeneration != nil {
            recordHandlerGeneration(sessionId: sessionId, generation: parsed.handlerGeneration ?? 0)
        }

        let built = buildConfiguration(from: parsed, hostTeardown: hostTeardown)
        let handle = NuxPresenter.present(
            parsed.bundle,
            from: host.viewController,
            configuration: built.configuration
        )
        if built.outcomeFlag.finished {
            hostTeardown.tearDown(immediate: false)
            clearSessionTracking(sessionId: sessionId)
        } else {
            sessions[sessionId] = .modal(ModalSession(
                handle: handle,
                hostTeardown: hostTeardown,
                resources: parsed.resources,
                requestedDismissReason: nil
            ))
            lock.withLock {
                modalMetadata[sessionId] = ModalMetadata(
                    colorScheme: parsed.colorScheme,
                    registeredExternKeys: Set(parsed.orderedExternKeys),
                    useDefaultAppAdapter: parsed.useDefaultAppAdapter,
                    storeMode: parsed.storeMode
                )
            }
        }
    }

    @MainActor
    private func buildConfiguration(
        from parsed: NuxBridgeSessionStart,
        hostTeardown: ModalHostTeardownBox?
    ) -> (configuration: NuxConfiguration, storeDelegate: (any NuxStoreDelegate)?, outcomeFlag: OutcomeFlag) {
        let sessionId = parsed.sessionId
        let orderedKeys = parsed.orderedExternKeys
        // Register the union of keys in both maps so native router fallback never flips call-site `awaited` polarity.
        let sendHandlers = makeExternHandlers(sessionId: sessionId, kind: "send", keys: orderedKeys)
        let sourceHandlers = makeExternHandlers(sessionId: sessionId, kind: "source", keys: orderedKeys)
        let appAdapter: (any NuxAppAdapter)? = parsed.useDefaultAppAdapter ? NuxDefaultAppAdapter() : nil
        let storeDelegate = makeStoreDelegate(sessionId: sessionId, storeMode: parsed.storeMode)
        let outcomeFlag = OutcomeFlag()

        let configuration = NuxConfiguration(
            resources: parsed.resources,
            startEvent: parsed.startEvent,
            startArguments: parsed.startArguments,
            presentationMode: parsed.presentationMode,
            colorScheme: parsed.colorScheme,
            persistenceURL: parsed.persistenceURL,
            loader: options.loader,
            app: appAdapter,
            store: storeDelegate,
            sendHandlers: sendHandlers,
            sourceHandlers: sourceHandlers,
            onOutcome: { [weak self] outcome in
                outcomeFlag.finished = true
                hostTeardown?.tearDown(immediate: false)
                guard let self else { return }
                let removed = self.sessions.removeValue(forKey: sessionId)
                let requestedReason: String? = switch removed {
                case .modal(let modal): modal.requestedDismissReason
                case .inline(let inline): inline.requestedDismissReason
                case nil: nil
                }
                let resolvedOutcome: NuxOutcome = switch outcome {
                case .dismissed(let reason) where reason == nil && requestedReason != nil:
                    .dismissed(reason: requestedReason)
                default:
                    outcome
                }
                self.lock.withLock {
                    _ = self.modalMetadata.removeValue(forKey: sessionId)
                }
                self.cancelPending(sessionId: sessionId, reason: "session_ended")
                _ = self.emitEvent(.outcome(sessionId: sessionId, outcome: resolvedOutcome))
                self.clearSessionTracking(sessionId: sessionId)
            }
        )
        return (configuration, storeDelegate, outcomeFlag)
    }

    @MainActor
    private func applyResourceUpdateOnMainActor(sessionId: String, patch: [String: NuxValue]) {
        guard let session = sessions[sessionId] else {
            if pendingInlineOps[sessionId] != nil {
                pendingInlineOps[sessionId]?.append(.updateResources(patch))
            }
            return
        }
        switch session {
        case .modal(var modal):
            for (key, value) in patch {
                modal.resources[key] = value
            }
            sessions[sessionId] = .modal(modal)
            modal.handle.updateResources(modal.resources)
        case .inline(var inline):
            for (key, value) in patch {
                inline.resources[key] = value
            }
            sessions[sessionId] = .inline(inline)
            inline.viewController.updateResources(inline.resources)
        }
    }

    @MainActor
    private func applyColorSchemeOnMainActor(sessionId: String, mode: NuxColorSchemeMode) {
        guard let session = sessions[sessionId] else {
            if pendingInlineOps[sessionId] != nil {
                pendingInlineOps[sessionId]?.append(.setColorScheme(mode))
            }
            return
        }
        if case .inline(let inline) = session {
            inline.viewController.updateColorScheme(mode)
        }
    }

    @MainActor
    private func applyHandlerUpdateOnMainActor(sessionId: String, update: NuxBridgeHandlerUpdate) {
        guard let session = sessions[sessionId] else {
            if pendingInlineOps[sessionId] != nil {
                pendingInlineOps[sessionId]?.append(.updateHandlers(update))
            }
            return
        }
        if case .inline(var inline) = session {
            let effectiveApp = update.useDefaultAppAdapter ?? inline.useDefaultAppAdapter
            let effectiveStoreMode = update.storeMode ?? inline.storeMode
            let storeDelegate: (any NuxStoreDelegate)?
            if effectiveStoreMode == inline.storeMode {
                storeDelegate = inline.storeDelegate
            } else {
                storeDelegate = makeStoreDelegate(sessionId: sessionId, storeMode: effectiveStoreMode)
            }
            inline.useDefaultAppAdapter = effectiveApp
            inline.storeMode = effectiveStoreMode
            inline.storeDelegate = storeDelegate
            sessions[sessionId] = .inline(inline)

            let orderedKeys = update.orderedExternKeys
            let sendHandlers = makeExternHandlers(sessionId: sessionId, kind: "send", keys: orderedKeys)
            let sourceHandlers = makeExternHandlers(sessionId: sessionId, kind: "source", keys: orderedKeys)
            let appAdapter: (any NuxAppAdapter)? = effectiveApp ? NuxDefaultAppAdapter() : nil
            inline.viewController.updateAdapters(
                sendHandlers: sendHandlers,
                sourceHandlers: sourceHandlers,
                app: appAdapter,
                store: storeDelegate
            )
        }
    }

    @MainActor
    private func replayPendingInlineOps(sessionId: String, ops: [PendingInlineOp]) {
        for op in ops {
            guard sessions[sessionId] != nil else { return }
            switch op {
            case .updateResources(let patch):
                applyResourceUpdateOnMainActor(sessionId: sessionId, patch: patch)
            case .setColorScheme(let mode):
                applyColorSchemeOnMainActor(sessionId: sessionId, mode: mode)
            case .updateHandlers(let update):
                applyHandlerUpdateOnMainActor(sessionId: sessionId, update: update)
            case .dismiss(let reason):
                Task { @MainActor [weak self] in
                    await self?.dismissOnMainActor(sessionId: sessionId, reason: reason)
                }
                return
            }
        }
    }

    @MainActor
    private func dismissOnMainActor(sessionId: String, reason: String?) async {
        guard let session = sessions[sessionId] else {
            if pendingInlineOps[sessionId] != nil {
                pendingInlineOps[sessionId]?.append(.dismiss(reason))
            } else if reason == "present_timeout" && !sessionId.isEmpty {
                recordCanceledBeforePresent(sessionId)
            }
            return
        }
        let normalizedReason = reason?.isEmpty == false ? reason : nil
        switch session {
        case .modal(var modal):
            modal.requestedDismissReason = normalizedReason
            sessions[sessionId] = .modal(modal)
            await modal.handle.dismiss()
            modal.hostTeardown.tearDown(immediate: false)
        case .inline(var inline):
            inline.requestedDismissReason = normalizedReason
            sessions[sessionId] = .inline(inline)
            await inline.viewController.dismissExperience()
        }
        sessions.removeValue(forKey: sessionId)
        clearSessionTracking(sessionId: sessionId)
        cancelPending(sessionId: sessionId, reason: normalizedReason ?? "dismissed")
    }

    @MainActor
    private func teardownStaleSessionsOnMainActor(cutoffGeneration: UInt64) {
        var candidateIds = Set<String>()
        candidateIds.formUnion(sessions.keys)
        candidateIds.formUnion(pendingInlineOps.keys)
        candidateIds.formUnion(inlineViews.keys)
        candidateIds.formUnion(inlineContainers.keys)

        let departingIds: [String] = lock.withLock {
            candidateIds.formUnion(sessionGenerations.keys)
            let stale = candidateIds.filter { sid in
                (sessionGenerations[sid] ?? 0) <= cutoffGeneration
            }
            for sid in stale {
                sessionGenerations.removeValue(forKey: sid)
            }
            return Array(stale)
        }

        var activeSessions: [ActiveSession] = []
        var views: [NuxViewController] = []
        var containers: [NuxBridgeInlineContainerView] = []
        for sid in departingIds {
            if let session = sessions.removeValue(forKey: sid) {
                activeSessions.append(session)
            }
            pendingInlineOps.removeValue(forKey: sid)
            if let viewController = inlineViews.removeValue(forKey: sid) {
                views.append(viewController)
            }
            if let hostView = inlineContainers.removeValue(forKey: sid) {
                containers.append(hostView)
            }
        }

        for session in activeSessions {
            if case .modal(let modal) = session {
                modal.handle.teardown()
                modal.hostTeardown.tearDown(immediate: true)
            }
        }
        for hostView in containers {
            hostView.markDisposed()
            hostView.removeFromSuperview()
        }
        for viewController in views {
            Self.detachAndTeardown(viewController)
        }
    }

    @MainActor
    private static func detachAndTeardown(_ viewController: NuxViewController) {
        if viewController.parent != nil {
            viewController.willMove(toParent: nil)
            viewController.viewIfLoaded?.removeFromSuperview()
            viewController.removeFromParent()
        } else {
            viewController.viewIfLoaded?.removeFromSuperview()
        }
        viewController.teardown()
    }

    @MainActor
    private func waitForPendingModalTransitions(
        sessionId: String,
        startGeneration: UInt64
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(0.5)
        while lock.withLock({ runtimeGeneration == startGeneration && !canceledBeforePresent.contains(sessionId) }) {
            guard let top = Self.topMostViewController() else {
                return true
            }
            if top.transitionCoordinator == nil && !top.isBeingDismissed && !top.isBeingPresented {
                return true
            }
            if Date() >= deadline {
                return false
            }
            try? await Task.sleep(nanoseconds: 16_000_000)
        }
        return false
    }

    /// Resolves the top-most presented `UIViewController` on the active foreground `UIWindowScene`.
    @MainActor
    public static func topMostViewController(base: UIViewController? = nil) -> UIViewController? {
        let root: UIViewController?
        if let base {
            root = base
        } else {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let activeScene = scenes.first { $0.activationState == .foregroundActive }
                ?? scenes.first { $0.activationState == .foregroundInactive }
                ?? scenes.first
            root = activeScene?.windows.first(where: { $0.isKeyWindow })?.rootViewController
                ?? activeScene?.windows.first?.rootViewController
        }
        var current = root
        while let presented = current?.presentedViewController {
            current = presented
        }
        return current
    }
    #endif
}

private final class NuxBridgeStoreDelegate: NuxStoreDelegate, @unchecked Sendable {
    private let sessionId: String
    private let bridgeLabel: String
    private weak var core: NuxStandaloneBridgeCore?

    init(sessionId: String, bridgeLabel: String, core: NuxStandaloneBridgeCore) {
        self.sessionId = sessionId
        self.bridgeLabel = bridgeLabel
        self.core = core
    }

    func product(id: String) async throws -> NuxStoreProduct? {
        guard let core else {
            throw NuxStoreError.other("\(bridgeLabel) bridge detached.")
        }
        return try await core.requestStoreProduct(sessionId: sessionId, productId: id)
    }

    func has(id: String) async throws -> Bool {
        guard let core else {
            throw NuxStoreError.other("\(bridgeLabel) bridge detached.")
        }
        return try await core.requestStoreHas(sessionId: sessionId, productId: id)
    }

    func purchase(productId: String) async -> NuxStorePurchaseStatus {
        guard let core else { return .failed }
        return await core.requestStoreStatus(sessionId: sessionId, operation: "purchase", productId: productId)
    }

    func restore() async -> NuxStorePurchaseStatus {
        guard let core else { return .failed }
        return await core.requestStoreStatus(sessionId: sessionId, operation: "restore", productId: nil)
    }
}

#if os(iOS) && !targetEnvironment(macCatalyst) && canImport(UIKit)
@MainActor
private final class NuxBridgeInlineContainerView: UIView {
    private weak var childViewController: NuxViewController?
    private var isDisposed = false
    private let onSizeChange: (@MainActor (CGSize) -> Void)?
    private var lastReportedSize: CGSize?

    init(
        frame: CGRect,
        childViewController: NuxViewController,
        onSizeChange: (@MainActor (CGSize) -> Void)?
    ) {
        self.childViewController = childViewController
        self.onSizeChange = onSizeChange
        super.init(frame: frame)
        backgroundColor = .clear
        let childView = childViewController.view!
        childView.frame = bounds
        childView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(childView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func markDisposed() {
        isDisposed = true
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard !isDisposed, window != nil, let child = childViewController, child.parent == nil,
              let host = nearestViewController() else {
            return
        }
        host.addChild(child)
        child.didMove(toParent: host)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard !isDisposed else { return }
        let size = bounds.size
        guard size.width.isFinite, size.height.isFinite, size != lastReportedSize else {
            return
        }
        lastReportedSize = size
        onSizeChange?(size)
    }

    private func nearestViewController() -> UIViewController? {
        var responder: UIResponder? = next
        while let current = responder {
            if let vc = current as? UIViewController {
                return vc
            }
            responder = current.next
        }
        return window?.rootViewController
    }
}
#endif
