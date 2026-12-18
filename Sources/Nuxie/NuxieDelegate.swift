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
}

public extension NuxieDelegate {
    func featureAccessDidChange(_ featureId: String, from oldValue: FeatureAccess?, to newValue: FeatureAccess) {}
    func nuxie(_ sdk: NuxieSDK, didRequestAppAction action: AppAction) {}
    func nuxie(_ sdk: NuxieSDK, didRedeemWebClaim result: WebClaimRedemptionResult) {}
    func nuxie(_ sdk: NuxieSDK, didFailWebClaim error: WebFunnelError) {}
}
