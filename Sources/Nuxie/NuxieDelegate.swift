import Foundation

/// Delegate protocol for receiving Nuxie SDK callbacks on the MainActor.
///
/// All methods have default empty implementations — implement only what you need.
@MainActor
public protocol NuxieDelegate: AnyObject {
    /// Called when a feature's access changes (after sync, purchase, spend, live `/v1/wait` wake,
    /// expiry timer firing, or identity change).
    func featureAccessDidChange(_ featureId: String, from oldValue: FeatureAccess?, to newValue: FeatureAccess)

    /// Called when a Nux Experience's Run App Action step asks the host app to act.
    func nuxie(_ sdk: NuxieSDK, didRequestAppAction action: AppAction)

    /// Called when a Web2App or Web Surface Session return claim token finishes redeeming.
    func nuxie(_ sdk: NuxieSDK, didRedeemWebClaim result: WebClaimRedemptionResult)

    /// Called when a Web2App or Web Surface Session return claim token fails to redeem.
    func nuxie(_ sdk: NuxieSDK, didFailWebClaim error: WebFunnelError)

    /// Called when the SDK's `PreviewSession` state transitions (`.inactive`, `.active`, or fail-closed `.ended`).
    func nuxie(_ sdk: NuxieSDK, previewSessionStateDidChange state: PreviewSessionState)

    /// Called when a remote W25 `show_experience` command pushes an Experience to the device.
    func nuxie(_ sdk: NuxieSDK, didReceivePreviewShowExperience experienceId: String, pushSeq: Int)

    /// Called when an active `PreviewSession` ends with `HTTP 410 preview_session_ended`.
    func nuxie(_ sdk: NuxieSDK, previewSessionDidEnd reason: PreviewSessionEndedReason)
}

public extension NuxieDelegate {
    func featureAccessDidChange(_ featureId: String, from oldValue: FeatureAccess?, to newValue: FeatureAccess) {}
    func nuxie(_ sdk: NuxieSDK, didRequestAppAction action: AppAction) {}
    func nuxie(_ sdk: NuxieSDK, didRedeemWebClaim result: WebClaimRedemptionResult) {}
    func nuxie(_ sdk: NuxieSDK, didFailWebClaim error: WebFunnelError) {}
    func nuxie(_ sdk: NuxieSDK, previewSessionStateDidChange state: PreviewSessionState) {}
    func nuxie(_ sdk: NuxieSDK, didReceivePreviewShowExperience experienceId: String, pushSeq: Int) {}
    func nuxie(_ sdk: NuxieSDK, previewSessionDidEnd reason: PreviewSessionEndedReason) {}
}
