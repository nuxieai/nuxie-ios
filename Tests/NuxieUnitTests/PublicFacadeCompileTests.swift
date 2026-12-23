import Nuxie
import SwiftUI
import XCTest

/// Uses a normal import (not `@testable`) so these examples fail to compile if
/// the supported public application facade is broken or narrowed.
final class PublicFacadeCompileTests: XCTestCase {
    func testSupportedFacadeTypesRemainVisible() {
        let configuration = NuxieConfiguration(apiKey: "public-api-compile-check")
        configuration.environment = .production
        configuration.logLevel = .warning
        configuration.experiencesEnabled = true
        configuration.experiencesEnabled = false
        configuration.hapticsEnabled = true
        configuration.hapticsEnabled = false
        configuration.hapticAdapter = nil
        configuration.showPreviewOverlay = true
        _ = configuration.channelMode
        _ = NuxHapticPreset.selection
        _ = NuxHapticPulse(delayMs: 0, durationMs: 20, intensity: 0.7)

        let sdk = NuxieSDK.shared
        _ = sdk.version
        _ = sdk.isSetup
        _ = sdk.runtimeMode
        _ = sdk.preview
        _ = ExperienceRef.self
        _ = AppAction.self
        _ = FeatureAccess.self
        _ = SpendResult.self
        _ = FeatureInfo.self
        _ = PreviewInfo.self
        _ = PreviewSessionInfo.self
        _ = PreviewSessionState.self
        _ = PreviewSessionEndedReason.self
        _ = SimulatedPurchaseResult.self
        _ = NuxieFeatureState.self
    }

    private func applicationUsageExample(_ sdk: NuxieSDK) async throws {
        sdk.identify("user_123", userProperties: ["plan": "pro"])
        sdk.trigger("checkout_started", properties: ["source": "paywall"])
        let _: FeatureAccess = try await sdk.hasFeature("premium")
        let _: FeatureAccess = try await sdk.hasFeature("credits", requiredBalance: 5, refresh: true)
        let _: SpendResult = try await sdk.spendFeature("credits", amount: 5)
        let _: [String: FeatureAccess] = try await sdk.refreshFeatures()
        let _: RestoreResult = await sdk.restorePurchases()
        await sdk.reset()
        await sdk.dismiss()
    }

    @MainActor
    private func applicationLinkExample(_ sdk: NuxieSDK, url: URL) -> Bool {
        if sdk.navigate(to: url) { return true }
        sdk.navigate(to: url)
        return false
    }

    #if canImport(SwiftUI)
    private struct SampleSwiftUIGate: View {
        @NuxieFeature("pro") var pro

        var body: some View {
            NuxieFeatureGate("credits", requiredBalance: 2) {
                Text(pro.isAllowed ? "Pro" : "Ready")
            } locked: {
                Text("Locked")
            } loading: {
                ProgressView()
            }
            .nuxiePreviewFeatures([
                "pro": FeatureAccess(featureId: "pro", allowed: true),
                "credits": FeatureAccess(featureId: "credits", allowed: true, isMetered: true, balance: 10),
            ])
        }
    }
    #endif
}
