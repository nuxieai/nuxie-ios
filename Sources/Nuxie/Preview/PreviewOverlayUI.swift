import Foundation
#if canImport(SwiftUI)
import SwiftUI
#endif
#if canImport(UIKit) && os(iOS)
import UIKit
#elseif canImport(AppKit) && os(macOS)
import AppKit
#endif

// MARK: - SwiftUI Preview Pill & Blocking Ended Overlay

#if canImport(SwiftUI)
/// Subtle floating overlay pill shown while a `PreviewSession` is active (`Previewing · Reset · Exit`).
public struct NuxiePreviewPillView: View {
    public let session: PreviewSessionInfo
    public let isResetting: Bool
    public let onReset: () -> Void
    public let onExit: () -> Void

    public init(
        session: PreviewSessionInfo,
        isResetting: Bool = false,
        onReset: @escaping () -> Void,
        onExit: @escaping () -> Void
    ) {
        self.session = session
        self.isResetting = isResetting
        self.onReset = onReset
        self.onExit = onExit
    }

    public var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(session.targetKind == .draft ? Color.orange : Color.green)
                .frame(width: 7, height: 7)

            Text("Previewing")
                .font(.caption.weight(.semibold))
                .foregroundColor(.white)

            Text("·")
                .font(.caption)
                .foregroundColor(.white.opacity(0.45))

            Text(session.badgeTitle)
                .font(.caption.weight(.medium))
                .foregroundColor(.white.opacity(0.85))
                .lineLimit(1)

            Divider()
                .frame(height: 12)
                .background(Color.white.opacity(0.2))

            Button(action: onReset) {
                if isResetting {
                    ProgressView()
                        .scaleEffect(0.65)
                        .tint(.white)
                } else {
                    Text("Reset")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.white.opacity(0.9))
                }
            }
            .buttonStyle(.plain)
            .disabled(isResetting)

            Text("·")
                .font(.caption)
                .foregroundColor(.white.opacity(0.45))

            Button(action: onExit) {
                Text("Exit")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(Color(red: 1.0, green: 0.45, blue: 0.42))
            }
            .buttonStyle(.plain)
            .disabled(isResetting)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(
            Capsule()
                .fill(Color(red: 0.08, green: 0.09, blue: 0.11).opacity(0.92))
                .overlay(
                    Capsule()
                        .stroke(Color.white.opacity(0.14), lineWidth: 1)
                )
        )
        .shadow(color: Color.black.opacity(0.35), radius: 10, x: 0, y: 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Nuxie Preview Session: \(session.badgeTitle)")
    }
}

/// Blocking fail-closed sheet displayed when a `PreviewSession` receives `HTTP 410 preview_session_ended`.
///
/// Live API fallback remains blocked until the user explicitly taps **Exit Preview** or successfully
/// reconnects with a fresh preview token/link.
public struct PreviewSessionEndedOverlay: View {
    public let session: PreviewSessionInfo?
    public let reason: PreviewSessionEndedReason
    public let onReconnect: @Sendable (String) async throws -> Void
    public let onExitPreview: @Sendable () async -> Void

    @State private var tokenInput: String = ""
    @State private var isWorking: Bool = false
    @State private var errorMessage: String?

    public init(
        session: PreviewSessionInfo?,
        reason: PreviewSessionEndedReason,
        onReconnect: @escaping @Sendable (String) async throws -> Void,
        onExitPreview: @escaping @Sendable () async -> Void
    ) {
        self.session = session
        self.reason = reason
        self.onReconnect = onReconnect
        self.onExitPreview = onExitPreview
    }

    public var body: some View {
        ZStack {
            Color.black.opacity(0.72)
                .ignoresSafeArea()

            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 10) {
                    Circle()
                        .fill(Color(red: 0.96, green: 0.35, blue: 0.32))
                        .frame(width: 10, height: 10)
                    Text("Preview Session Ended")
                        .font(.headline)
                        .foregroundColor(.white)
                }

                Text(reason.displayMessage)
                    .font(.subheadline)
                    .foregroundColor(.white.opacity(0.9))

                if let session {
                    Text("Target: \(session.badgeTitle)")
                        .font(.caption)
                        .foregroundColor(.white.opacity(0.6))
                }

                Text("Live app traffic is paused until you exit preview or reconnect with a new preview link or code.")
                    .font(.caption)
                    .foregroundColor(.white.opacity(0.65))

                VStack(alignment: .leading, spacing: 8) {
                    TextField("Paste preview link or code", text: $tokenInput)
                        .textFieldStyle(.plain)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(
                            RoundedRectangle(cornerRadius: 10)
                                .fill(Color.white.opacity(0.08))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10)
                                        .stroke(Color.white.opacity(0.14), lineWidth: 1)
                                )
                        )
                        .foregroundColor(.white)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                        #endif

                    if let errorMessage {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundColor(Color(red: 1.0, green: 0.45, blue: 0.42))
                    }
                }

                HStack(spacing: 10) {
                    Button {
                        Task {
                            isWorking = true
                            errorMessage = nil
                            await onExitPreview()
                            isWorking = false
                        }
                    } label: {
                        Text("Exit Preview")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .background(
                                RoundedRectangle(cornerRadius: 10)
                                    .fill(Color.white.opacity(0.12))
                            )
                            .foregroundColor(.white)
                    }
                    .buttonStyle(.plain)
                    .disabled(isWorking)

                    Button {
                        let candidate = tokenInput.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !candidate.isEmpty else {
                            errorMessage = "Enter a preview link or bootstrap code to reconnect."
                            return
                        }
                        Task {
                            isWorking = true
                            errorMessage = nil
                            do {
                                try await onReconnect(candidate)
                            } catch {
                                errorMessage = error.localizedDescription
                            }
                            isWorking = false
                        }
                    } label: {
                        Group {
                            if isWorking {
                                ProgressView()
                                    .tint(.black)
                            } else {
                                Text("Reconnect")
                                    .font(.subheadline.weight(.semibold))
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(
                            RoundedRectangle(cornerRadius: 10)
                                .fill(Color.white)
                        )
                        .foregroundColor(.black)
                    }
                    .buttonStyle(.plain)
                    .disabled(isWorking)
                }
            }
            .padding(20)
            .frame(maxWidth: 380)
            .background(
                RoundedRectangle(cornerRadius: 16)
                    .fill(Color(red: 0.09, green: 0.10, blue: 0.13))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16)
                            .stroke(Color.white.opacity(0.14), lineWidth: 1)
                    )
            )
            .shadow(color: Color.black.opacity(0.5), radius: 24, x: 0, y: 12)
            .padding(20)
        }
        #if os(iOS)
        .interactiveDismissDisabled(true)
        #endif
    }
}

/// View modifier attaching the Nuxie preview pill and fail-closed ended sheet to a SwiftUI view hierarchy.
public struct NuxiePreviewOverlayModifier: ViewModifier {
    @ObservedObject private var previewInfo: PreviewInfo

    public init(previewInfo: PreviewInfo = NuxieSDK.shared.preview) {
        self._previewInfo = ObservedObject(wrappedValue: previewInfo)
    }

    public func body(content: Content) -> some View {
        ZStack(alignment: .top) {
            content
            switch previewInfo.state {
            case .inactive:
                EmptyView()
            case .active(let session):
                NuxiePreviewPillView(
                    session: session,
                    isResetting: previewInfo.isResetting,
                    onReset: {
                        Task {
                            _ = try? await NuxieSDK.shared.resetPreviewSession()
                        }
                    },
                    onExit: {
                        Task {
                            await NuxieSDK.shared.exitPreviewSession()
                        }
                    }
                )
                .padding(.top, 8)
                .zIndex(998)
            case .ended(let session, let reason):
                PreviewSessionEndedOverlay(
                    session: session,
                    reason: reason,
                    onReconnect: { tokenOrURL in
                        _ = try await NuxieSDK.shared.startPreviewSession(token: tokenOrURL)
                    },
                    onExitPreview: {
                        await NuxieSDK.shared.exitPreviewSession()
                    }
                )
                .zIndex(999)
            }
        }
    }
}

public extension View {
    /// Attaches the Nuxie `PreviewSession` status pill and fail-closed `410` reconnect-or-exit overlay.
    func nuxiePreviewOverlay(previewInfo: PreviewInfo = NuxieSDK.shared.preview) -> some View {
        modifier(NuxiePreviewOverlayModifier(previewInfo: previewInfo))
    }
}
#endif

// MARK: - Automatic UIKit Overlay Presenter (iOS)

#if canImport(UIKit) && os(iOS) && canImport(SwiftUI)
@MainActor
internal final class PreviewOverlayPresenter {
    private struct PendingSync {
        let state: PreviewSessionState
        let previewInfo: PreviewInfo
        let onReset: @MainActor () -> Void
        let onReconnect: @Sendable (String) async throws -> Void
        let onExit: @Sendable () async -> Void
    }

    @MainActor
    private final class PendingConfirmation {
        let id = UUID()
        var continuation: CheckedContinuation<Bool, Never>?
        weak var alert: UIAlertController?
        var retryTask: Task<Void, Never>?
        var isResolved = false

        func resolve(_ value: Bool) {
            guard !isResolved else { return }
            isResolved = true
            retryTask?.cancel()
            retryTask = nil
            let cont = continuation
            continuation = nil
            if let alert = self.alert, alert.presentingViewController != nil {
                alert.dismiss(animated: false)
            }
            self.alert = nil
            cont?.resume(returning: value)
        }
    }

    private var pillWindow: PreviewPassthroughWindow?
    private var endedController: UIViewController?
    private var pendingSync: PendingSync?
    private var pendingConfirmation: PendingConfirmation?
    private let observerStore = ActivationObserverStore()

    nonisolated init() {}

    deinit {
        observerStore.clear()
    }

    func sync(
        state: PreviewSessionState,
        previewInfo: PreviewInfo,
        enabled: Bool,
        onReset: @escaping @MainActor () -> Void,
        onReconnect: @escaping @Sendable (String) async throws -> Void,
        onExit: @escaping @Sendable () async -> Void
    ) {
        guard enabled else {
            teardown()
            return
        }
        switch state {
        case .inactive:
            teardown()
        case .active:
            dismissEndedSheet()
            if showPill(previewInfo: previewInfo, onReset: onReset, onExit: onExit) {
                clearPendingSyncRetry()
            } else {
                scheduleSyncRetry(
                    PendingSync(
                        state: state,
                        previewInfo: previewInfo,
                        onReset: onReset,
                        onReconnect: onReconnect,
                        onExit: onExit
                    )
                )
            }
        case .ended(let session, let reason):
            dismissPill()
            if showEndedSheet(session: session, reason: reason, onReconnect: onReconnect, onExit: onExit) {
                clearPendingSyncRetry()
            } else {
                scheduleSyncRetry(
                    PendingSync(
                        state: state,
                        previewInfo: previewInfo,
                        onReset: onReset,
                        onReconnect: onReconnect,
                        onExit: onExit
                    )
                )
            }
        }
    }

    func teardown() {
        cancelPendingConfirmation(id: nil)
        clearPendingSyncRetry()
        dismissPill()
        dismissEndedSheet()
    }

    private func scheduleSyncRetry(_ pending: PendingSync) {
        pendingSync = pending
        ensureActivationObservers()
    }

    private func clearPendingSyncRetry() {
        pendingSync = nil
        clearObserversIfIdle()
    }

    private func ensureActivationObservers() {
        guard observerStore.isEmpty else { return }
        let names: [Notification.Name] = [
            UIScene.didActivateNotification,
            UIApplication.didBecomeActiveNotification,
        ]
        let observers = names.map { name in
            NotificationCenter.default.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleSceneActivated()
                }
            }
        }
        observerStore.set(observers)
    }

    private func clearObserversIfIdle() {
        if pendingSync == nil && pendingConfirmation == nil {
            observerStore.clear()
        }
    }

    private func handleSceneActivated() {
        if pendingSync != nil {
            retryPendingSync()
        }
        if pendingConfirmation != nil {
            _ = tryPresentPendingConfirmation()
        }
    }

    private func retryPendingSync() {
        guard let pending = pendingSync else { return }
        sync(
            state: pending.state,
            previewInfo: pending.previewInfo,
            enabled: true,
            onReset: pending.onReset,
            onReconnect: pending.onReconnect,
            onExit: pending.onExit
        )
    }

    @discardableResult
    private func showPill(
        previewInfo: PreviewInfo,
        onReset: @escaping @MainActor () -> Void,
        onExit: @escaping @Sendable () async -> Void
    ) -> Bool {
        guard #available(iOS 15.0, *),
              let scene = UIApplication.shared.activeWindowScene else {
            return false
        }
        if let existing = pillWindow, existing.windowScene === scene {
            existing.isHidden = false
            return true
        }
        dismissPill()
        let rootView = PreviewPillHostView(
            previewInfo: previewInfo,
            onReset: onReset,
            onExit: onExit
        )
        let host = UIHostingController(rootView: rootView)
        host.view.backgroundColor = .clear
        let window = PreviewPassthroughWindow(windowScene: scene)
        window.windowLevel = .statusBar + 1
        window.backgroundColor = .clear
        window.rootViewController = host
        window.isHidden = false
        self.pillWindow = window
        return true
    }

    private func dismissPill() {
        pillWindow?.isHidden = true
        pillWindow?.rootViewController = nil
        pillWindow = nil
    }

    @discardableResult
    private func showEndedSheet(
        session: PreviewSessionInfo?,
        reason: PreviewSessionEndedReason,
        onReconnect: @escaping @Sendable (String) async throws -> Void,
        onExit: @escaping @Sendable () async -> Void
    ) -> Bool {
        guard #available(iOS 15.0, *),
              let root = UIApplication.shared.activeWindow?.rootViewController else {
            return false
        }
        dismissEndedSheet()
        let overlay = PreviewSessionEndedOverlay(
            session: session,
            reason: reason,
            onReconnect: onReconnect,
            onExitPreview: onExit
        )
        let host = UIHostingController(rootView: overlay)
        host.view.backgroundColor = .clear
        host.modalPresentationStyle = .overFullScreen
        host.modalTransitionStyle = .crossDissolve
        host.isModalInPresentation = true
        let presenter = topViewController(from: root)
        presenter.present(host, animated: true)
        self.endedController = host
        return true
    }

    /// Presents the Layer 2 interactive confirmation alert before entering preview mode on
    /// non-Debug builds (`Spec 7 §4 Layer 2`).
    ///
    /// During cold launch, defers presentation until UIKit installs an active window and root
    /// view controller (bounded by 15s) and resolves immediately with `false` if the calling task
    /// is cancelled or `teardown()` runs during `shutdown()`.
    func confirmEnterPreviewMode() async -> Bool {
        guard #available(iOS 15.0, *), !Task.isCancelled else {
            return false
        }

        cancelPendingConfirmation(id: nil)
        let pending = PendingConfirmation()
        let pendingId = pending.id
        pendingConfirmation = pending

        return await withTaskCancellationHandler {
            await self.awaitConfirmation(id: pendingId)
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelPendingConfirmation(id: pendingId)
            }
        }
    }

    private func awaitConfirmation(id pendingId: UUID) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            guard let pending = pendingConfirmation,
                  pending.id == pendingId,
                  !Task.isCancelled,
                  !pending.isResolved else {
                clearPendingConfirmationReference(id: pendingId)
                continuation.resume(returning: false)
                return
            }
            pending.continuation = continuation
            if !tryPresentPendingConfirmation() {
                ensureActivationObservers()
                pending.retryTask = Task { @MainActor [weak self] in
                    // Wait up to 15 seconds for cold-start window/rootViewController readiness.
                    for _ in 0..<100 {
                        try? await Task.sleep(nanoseconds: 150_000_000)
                        guard let self,
                              let current = self.pendingConfirmation,
                              current.id == pendingId,
                              !current.isResolved,
                              !Task.isCancelled else {
                            return
                        }
                        if self.tryPresentPendingConfirmation() {
                            return
                        }
                    }
                    self?.finishPendingConfirmation(id: pendingId, result: false)
                }
            }
        }
    }

    @discardableResult
    private func tryPresentPendingConfirmation() -> Bool {
        guard #available(iOS 15.0, *),
              let pending = pendingConfirmation,
              !pending.isResolved,
              pending.alert == nil,
              let root = UIApplication.shared.activeWindow?.rootViewController else {
            return false
        }
        let presenter = topViewController(from: root)
        guard presenter.viewIfLoaded?.window != nil,
              presenter.presentedViewController == nil,
              !presenter.isBeingDismissed else {
            return false
        }

        pending.retryTask?.cancel()
        pending.retryTask = nil
        let pendingId = pending.id

        let alert = UIAlertController(
            title: "Enter Nuxie Preview Mode?",
            message: "This will temporarily switch the app to an isolated preview sandbox. Real purchases and account data will not be affected.",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.finishPendingConfirmation(id: pendingId, result: false)
            }
        })
        alert.addAction(UIAlertAction(title: "Start Preview", style: .default) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.finishPendingConfirmation(id: pendingId, result: true)
            }
        })

        pending.alert = alert
        presenter.present(alert, animated: true) { [weak self, weak alert] in
            Task { @MainActor [weak self, weak alert] in
                guard let self, let current = self.pendingConfirmation, current.id == pendingId, !current.isResolved else {
                    return
                }
                guard let alert, alert.presentingViewController != nil else {
                    // Presentation failed silently (e.g. presenter left window hierarchy mid-transition).
                    current.alert = nil
                    self.finishPendingConfirmation(id: pendingId, result: false)
                    return
                }
                // Watch for external dismissal (e.g. host app replaces rootViewController or calls
                // `dismiss(animated:)` programmatically) without racing UIKit's normal button-tap
                // dismissal animation (UIKit sets `isBeingDismissed = true` before invoking the
                // `UIAlertAction` handler).
                current.retryTask = Task { @MainActor [weak self, weak alert] in
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 250_000_000)
                        guard let self,
                              let active = self.pendingConfirmation,
                              active.id == pendingId,
                              !active.isResolved else {
                            return
                        }
                        let isDetached = alert == nil ||
                            alert?.presentingViewController == nil ||
                            alert?.viewIfLoaded?.window == nil
                        if isDetached {
                            // Give any normal UIAlertAction dismissal completion callback a brief
                            // grace window to resolve first before treating as external dismissal.
                            try? await Task.sleep(nanoseconds: 150_000_000)
                            guard let activeAfterGrace = self.pendingConfirmation,
                                  activeAfterGrace.id == pendingId,
                                  !activeAfterGrace.isResolved else {
                                return
                            }
                            activeAfterGrace.alert = nil
                            self.finishPendingConfirmation(id: pendingId, result: false)
                            return
                        }
                    }
                }
            }
        }
        return true
    }

    private func finishPendingConfirmation(id: UUID, result: Bool) {
        guard let current = pendingConfirmation, current.id == id else { return }
        pendingConfirmation = nil
        clearObserversIfIdle()
        current.resolve(result)
    }

    private func cancelPendingConfirmation(id: UUID?) {
        guard let current = pendingConfirmation else { return }
        if let id, current.id != id { return }
        pendingConfirmation = nil
        clearObserversIfIdle()
        current.resolve(false)
    }

    private func clearPendingConfirmationReference(id: UUID) {
        if pendingConfirmation?.id == id {
            pendingConfirmation = nil
            clearObserversIfIdle()
        }
    }

    private func dismissEndedSheet() {
        if let controller = endedController {
            controller.dismiss(animated: true)
            endedController = nil
        }
    }

    private func topViewController(from root: UIViewController) -> UIViewController {
        if let presented = root.presentedViewController {
            return topViewController(from: presented)
        }
        if let navigation = root as? UINavigationController,
           let visible = navigation.visibleViewController {
            return topViewController(from: visible)
        }
        if let tab = root as? UITabBarController,
           let selected = tab.selectedViewController {
            return topViewController(from: selected)
        }
        return root
    }
}

private struct PreviewPillHostView: View {
    @ObservedObject var previewInfo: PreviewInfo
    let onReset: @MainActor () -> Void
    let onExit: @Sendable () async -> Void

    var body: some View {
        VStack {
            if case .active(let session) = previewInfo.state {
                NuxiePreviewPillView(
                    session: session,
                    isResetting: previewInfo.isResetting,
                    onReset: onReset,
                    onExit: {
                        Task { await onExit() }
                    }
                )
                .padding(.top, 6)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color.clear)
    }
}

/// Transparent overlay window that passes taps outside the preview pill through to the host app.
private final class PreviewPassthroughWindow: UIWindow {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard let hit = super.hitTest(point, with: event) else { return nil }
        if hit === self || hit === rootViewController?.view {
            return nil
        }
        return hit
    }
}

/// Lock-protected observer holder so `PreviewOverlayPresenter.deinit` can remove
/// `NotificationCenter` observers cleanly under Swift 6 strict concurrency.
private final class ActivationObserverStore: @unchecked Sendable {
    private let lock = NSLock()
    private var observers: [NSObjectProtocol] = []

    var isEmpty: Bool {
        lock.withLock { observers.isEmpty }
    }

    func set(_ next: [NSObjectProtocol]) {
        let previous: [NSObjectProtocol] = lock.withLock {
            let old = observers
            observers = next
            return old
        }
        for obs in previous {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    func clear() {
        set([])
    }
}
#elseif canImport(AppKit) && os(macOS)
@MainActor
internal final class PreviewOverlayPresenter {
    @MainActor
    private final class PendingConfirmation {
        let id = UUID()
        var continuation: CheckedContinuation<Bool, Never>?
        weak var sheetHostWindow: NSWindow?
        weak var sheetWindow: NSWindow?
        var retryTask: Task<Void, Never>?
        var isResolved = false

        func resolve(_ value: Bool) {
            guard !isResolved else { return }
            isResolved = true
            retryTask?.cancel()
            retryTask = nil
            let cont = continuation
            continuation = nil
            if let host = sheetHostWindow, let sheet = sheetWindow {
                host.endSheet(sheet, returnCode: .cancel)
            }
            sheetHostWindow = nil
            sheetWindow = nil
            cont?.resume(returning: value)
        }
    }

    private var pendingConfirmation: PendingConfirmation?
    private let observerStore = MacActivationObserverStore()

    nonisolated init() {}

    deinit {
        observerStore.clear()
    }

    func sync(
        state _: PreviewSessionState,
        previewInfo _: PreviewInfo,
        enabled _: Bool,
        onReset _: @escaping @MainActor () -> Void,
        onReconnect _: @escaping @Sendable (String) async throws -> Void,
        onExit _: @escaping @Sendable () async -> Void
    ) {}

    func teardown() {
        cancelPendingConfirmation(id: nil)
    }

    func confirmEnterPreviewMode() async -> Bool {
        guard !Task.isCancelled,
              let app = NSApp,
              app.activationPolicy() != .prohibited else {
            return false
        }

        cancelPendingConfirmation(id: nil)
        let pending = PendingConfirmation()
        let pendingId = pending.id
        pendingConfirmation = pending

        return await withTaskCancellationHandler {
            await self.awaitConfirmation(id: pendingId)
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelPendingConfirmation(id: pendingId)
            }
        }
    }

    private func awaitConfirmation(id pendingId: UUID) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            guard let pending = pendingConfirmation,
                  pending.id == pendingId,
                  !Task.isCancelled,
                  !pending.isResolved else {
                clearPendingConfirmationReference(id: pendingId)
                continuation.resume(returning: false)
                return
            }
            pending.continuation = continuation
            if !tryPresentPendingConfirmation() {
                ensureActivationObservers()
                pending.retryTask = Task { @MainActor [weak self] in
                    // Wait up to 15 seconds for a host AppKit window to become visible on cold launch.
                    for _ in 0..<100 {
                        try? await Task.sleep(nanoseconds: 150_000_000)
                        guard let self,
                              let current = self.pendingConfirmation,
                              current.id == pendingId,
                              !current.isResolved,
                              !Task.isCancelled else {
                            return
                        }
                        if self.tryPresentPendingConfirmation() {
                            return
                        }
                    }
                    self?.finishPendingConfirmation(id: pendingId, result: false)
                }
            }
        }
    }

    @discardableResult
    private func tryPresentPendingConfirmation() -> Bool {
        guard let pending = pendingConfirmation,
              !pending.isResolved,
              pending.sheetWindow == nil,
              let app = NSApp,
              let hostWindow = app.keyWindow ?? app.mainWindow ?? app.windows.first(where: { $0.isVisible }) else {
            return false
        }

        pending.retryTask?.cancel()
        pending.retryTask = nil
        let pendingId = pending.id

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Enter Nuxie Preview Mode?"
        alert.informativeText = "This will temporarily switch the app to an isolated preview sandbox. Real purchases and account data will not be affected."
        alert.addButton(withTitle: "Start Preview")
        alert.addButton(withTitle: "Cancel")

        pending.sheetHostWindow = hostWindow
        pending.sheetWindow = alert.window
        alert.beginSheetModal(for: hostWindow) { [weak self] response in
            Task { @MainActor [weak self] in
                self?.finishPendingConfirmation(
                    id: pendingId,
                    result: response == .alertFirstButtonReturn
                )
            }
        }
        return true
    }

    private func ensureActivationObservers() {
        guard observerStore.isEmpty else { return }
        let names: [Notification.Name] = [
            NSApplication.didBecomeActiveNotification,
            NSWindow.didBecomeKeyNotification,
        ]
        let observers = names.map { name in
            NotificationCenter.default.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    _ = self?.tryPresentPendingConfirmation()
                }
            }
        }
        observerStore.set(observers)
    }

    private func finishPendingConfirmation(id: UUID, result: Bool) {
        guard let current = pendingConfirmation, current.id == id else { return }
        pendingConfirmation = nil
        observerStore.clear()
        current.resolve(result)
    }

    private func cancelPendingConfirmation(id: UUID?) {
        guard let current = pendingConfirmation else { return }
        if let id, current.id != id { return }
        pendingConfirmation = nil
        observerStore.clear()
        current.resolve(false)
    }

    private func clearPendingConfirmationReference(id: UUID) {
        if pendingConfirmation?.id == id {
            pendingConfirmation = nil
            observerStore.clear()
        }
    }
}

private final class MacActivationObserverStore: @unchecked Sendable {
    private let lock = NSLock()
    private var observers: [NSObjectProtocol] = []

    var isEmpty: Bool {
        lock.withLock { observers.isEmpty }
    }

    func set(_ next: [NSObjectProtocol]) {
        let previous: [NSObjectProtocol] = lock.withLock {
            let old = observers
            observers = next
            return old
        }
        for obs in previous {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    func clear() {
        set([])
    }
}
#else
@MainActor
internal final class PreviewOverlayPresenter {
    nonisolated init() {}

    func sync(
        state _: PreviewSessionState,
        previewInfo _: PreviewInfo,
        enabled _: Bool,
        onReset _: @escaping @MainActor () -> Void,
        onReconnect _: @escaping @Sendable (String) async throws -> Void,
        onExit _: @escaping @Sendable () async -> Void
    ) {}

    func teardown() {}

    func confirmEnterPreviewMode() async -> Bool {
        false
    }
}
#endif
