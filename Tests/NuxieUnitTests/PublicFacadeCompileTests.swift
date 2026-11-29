import Nuxie
import XCTest

/// This file intentionally uses a normal import, not `@testable`, so these
/// examples fail to compile if the supported application facade is narrowed.
final class PublicFacadeCompileTests: XCTestCase {
    func testSupportedFacadeTypesRemainVisible() {
        let configuration = NuxieConfiguration(apiKey: "public-api-compile-check")
        configuration.environment = .production
        configuration.logLevel = .warning

        let sdk = NuxieSDK.shared
        _ = sdk.version
        _ = sdk.isSetup
        _ = ExperienceRef.self
        _ = FeatureAccess.self
        _ = FeatureUsageResult.self
    }

    private func applicationUsageExample(_ sdk: NuxieSDK) async throws {
        sdk.trigger("checkout_started")
        let _: FeatureAccess = try await sdk.hasFeature("premium")
        let _: FeatureUsageResult = try await sdk.useFeatureAndWait("credits")
        try await sdk.setLocaleIdentifier(nil)
        await sdk.dismiss()
    }

    @MainActor
    private func applicationLinkExample(_ sdk: NuxieSDK, url: URL) -> Bool {
        if sdk.navigate(to: url) { return true }
        sdk.navigate(to: url)
        return false
    }
}
