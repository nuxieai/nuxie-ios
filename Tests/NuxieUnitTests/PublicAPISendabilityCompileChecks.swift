import Foundation
import Nuxie
import XCTest

final class PublicAPISendabilityCompileChecks: XCTestCase {
    private func assertSendable<T: Sendable>(_: T.Type) {}

    func testPublicTypesConformToSendable() {
        assertSendable(NuxieSDK.self)
        assertSendable(Environment.self)
        assertSendable(LogLevel.self)
        assertSendable(NuxieConfiguration.PurchaseHandlingMode.self)
        assertSendable(NuxieError.self)
        assertSendable(PurchaseResult.self)
        assertSendable(RestoreResult.self)
        assertSendable(StoreProduct.self)
        assertSendable(StoreProductType.self)
        assertSendable(ProductPeriod.self)
        assertSendable(SubscriptionPeriod.self)
        assertSendable(FeatureAccess.self)
        assertSendable(SpendResult.self)
        assertSendable(FeatureInfo.State.self)
        assertSendable(FeatureInfo.Snapshot.self)
        assertSendable(NuxieFeatureState.self)
        assertSendable(AppAction.self)
        assertSendable(AppActionValue.self)
        assertSendable(ExperienceRef.self)
        assertSendable(WebReturnMode.self)
        assertSendable(WebSessionLifecycleStatus.self)
        assertSendable(WebJSONValue.self)
        assertSendable(WebClaimFeatureAccess.self)
        assertSendable(WebClaimContext.self)
        assertSendable(WebClaimRedemptionResult.self)
        assertSendable(WebSessionRequest.self)
        assertSendable(WebSession.self)
        assertSendable(WebSessionStatus.self)
        assertSendable(WebFunnelError.self)
        assertSendable(NuxHapticPreset.self)
        assertSendable(NuxHapticPulse.self)
        assertSendable(NuxieRuntimeMode.self)
        assertSendable(NuxiePreviewMode.self)
        assertSendable(NuxieDeepLinkResult.self)
        assertSendable(PreviewPinMode.self)
        assertSendable(PreviewTargetKind.self)
        assertSendable(PreviewSessionEndedReason.self)
        assertSendable(PreviewCommand.self)
        assertSendable(PreviewSessionInfo.self)
        assertSendable(PreviewSessionState.self)
        assertSendable(SimulatedPurchaseResult.self)
        assertSendable(PreviewSessionError.self)
    }
}
