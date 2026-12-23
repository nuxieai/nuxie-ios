import Combine
import Foundation

/// Reactive, MainActor-isolated `PreviewSession` state store exposed as `NuxieSDK.shared.preview`.
@MainActor
public final class PreviewInfo: ObservableObject {

    /// Current lifecycle state of the preview session (`.inactive`, `.active`, or fail-closed `.ended`).
    @Published public private(set) var state: PreviewSessionState = .inactive

    /// Most recent Experience ID presented via W25 `show_experience` or initial preview launch.
    @Published public private(set) var lastPresentedExperienceId: String?

    /// Highest monotonic W25 `push_seq` handled by this device in the current preview session.
    @Published public private(set) var lastHandledPushSeq: Int = 0

    /// `true` while a `POST /v1/preview/reset` request is in flight.
    @Published public private(set) var isResetting: Bool = false

    internal var onStateChange: ((PreviewSessionState) -> Void)?

    public nonisolated init() {}

    internal func update(
        state nextState: PreviewSessionState,
        lastPresentedExperienceId: String? = nil,
        lastHandledPushSeq: Int? = nil,
        notify: Bool = true
    ) {
        let stateChanged = self.state != nextState
        self.state = nextState
        if let lastPresentedExperienceId {
            self.lastPresentedExperienceId = lastPresentedExperienceId
        } else if case .inactive = nextState {
            self.lastPresentedExperienceId = nil
        }
        if let lastHandledPushSeq {
            self.lastHandledPushSeq = lastHandledPushSeq
        } else if case .inactive = nextState {
            self.lastHandledPushSeq = 0
        }
        if case .inactive = nextState {
            self.isResetting = false
        }
        if notify && stateChanged {
            onStateChange?(nextState)
        }
    }

    internal func recordPresentedExperience(_ experienceId: String, pushSeq: Int) {
        self.lastPresentedExperienceId = experienceId
        if pushSeq > self.lastHandledPushSeq {
            self.lastHandledPushSeq = pushSeq
        }
    }

    internal func setResetting(_ resetting: Bool) {
        self.isResetting = resetting
    }

    internal func reset(notify: Bool = false) {
        update(state: .inactive, lastPresentedExperienceId: nil, lastHandledPushSeq: 0, notify: notify)
    }
}
