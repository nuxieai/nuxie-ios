import Foundation
#if canImport(SwiftUI)
import SwiftUI
#endif
#if canImport(UIKit) && os(iOS)
import UIKit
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
    private var pillWindow: PreviewPassthroughWindow?
    private var endedController: UIViewController?

    nonisolated init() {}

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
            showPill(previewInfo: previewInfo, onReset: onReset, onExit: onExit)
        case .ended(let session, let reason):
            dismissPill()
            showEndedSheet(session: session, reason: reason, onReconnect: onReconnect, onExit: onExit)
        }
    }

    func teardown() {
        dismissPill()
        dismissEndedSheet()
    }

    private func showPill(
        previewInfo: PreviewInfo,
        onReset: @escaping @MainActor () -> Void,
        onExit: @escaping @Sendable () async -> Void
    ) {
        guard #available(iOS 15.0, *),
              let scene = UIApplication.shared.activeWindowScene else {
            return
        }
        if let existing = pillWindow, existing.windowScene === scene {
            existing.isHidden = false
            return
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
    }

    private func dismissPill() {
        pillWindow?.isHidden = true
        pillWindow?.rootViewController = nil
        pillWindow = nil
    }

    private func showEndedSheet(
        session: PreviewSessionInfo?,
        reason: PreviewSessionEndedReason,
        onReconnect: @escaping @Sendable (String) async throws -> Void,
        onExit: @escaping @Sendable () async -> Void
    ) {
        guard #available(iOS 15.0, *),
              let root = UIApplication.shared.activeWindow?.rootViewController else {
            return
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
}
#endif
