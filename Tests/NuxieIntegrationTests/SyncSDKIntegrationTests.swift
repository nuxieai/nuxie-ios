import Foundation
import XCTest
@_spi(Testing) @testable import Nuxie
@testable import NuxieTestSupport

final class SyncSDKIntegrationTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SyncSDKIntegration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        await NuxieSDK.shared.shutdown()
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
        try await super.tearDown()
    }

    private func makeServer(now: String) throws -> LocalHTTPServer {
        try LocalHTTPServer { req in
            switch (req.method, req.path) {
            case ("GET", "/v1/published"):
                let body = """
                {"tag":"pub_http_1","experiences":[],"counted_events":["upgrade_tapped"]}
                """
                return .json(Data(body.utf8), statusCode: 200)
            case ("POST", "/v1/events"):
                let body = """
                {"accepted":1,"now":"\(now)"}
                """
                return .json(Data(body.utf8), statusCode: 200)
            case ("POST", "/v1/sync"):
                let json = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any]
                let person = json?["person"] as? [String: Any]
                let personId = (person?["id"] as? String) ?? "anon_http"
                let items = json?["items"] as? [[String: Any]] ?? []
                let lastN = (items.last?["n"] as? Int) ?? 0
                let body = """
                {"taken":\(lastN),"now":"\(now)","id":"\(personId)","revision":1,"published":{"tag":"pub_http_1","experiences":[],"counted_events":["upgrade_tapped"]},"facts":{"revision":1,"properties":{},"access":{"pro":{"ends":null,"changed":"\(now)"},"credits":{"ends":null,"changed":"\(now)","balance":20,"unlimited":false}},"assignments":{}}}
                """
                return .json(Data(body.utf8), statusCode: 200)
            case ("POST", "/v1/spend"):
                let body = """
                {"now":"\(now)","operation":"op_http_1","feature":"credits","amount":4,"spent":true,"balance":16,"unlimited":false,"facts":{"revision":2,"properties":{},"access":{"pro":{"ends":null,"changed":"\(now)"},"credits":{"ends":null,"changed":"\(now)","balance":16,"unlimited":false}},"assignments":{}}}
                """
                return .json(Data(body.utf8), statusCode: 200)
            default:
                return .text("not found", statusCode: 404)
            }
        }
    }

    func testRealLocalHTTPRoundTripSyncSpendAndColdStartHydration() async throws {
        let now = SyncTimestamp.format(Date())
        let server = try makeServer(now: now)
        defer { server.stop() }

        let config = NuxieConfiguration(apiKey: "pk_test_http")
        config.testingOverrides.apiEndpoint = server.baseURL
        config.testingOverrides.customStoragePath = tempDir
        config.testingOverrides.suppressBackgroundWork = true

        try NuxieSDK.shared.setup(with: config)

        let pro = try await NuxieSDK.shared.hasFeature("pro")
        XCTAssertTrue(pro.allowed)

        let spend = try await NuxieSDK.shared.spendFeature("credits", amount: 4, operation: "op_http_1")
        XCTAssertTrue(spend.spent)
        XCTAssertEqual(spend.balance, 16)

        let remaining = await MainActor.run { NuxieSDK.shared.features.balance("credits") }
        XCTAssertEqual(remaining, 16)

        // Relaunch (shutdown + setup) with the same endpoint now offline -> frame-0 synchronous hydration from sync.db!
        await NuxieSDK.shared.shutdown()
        server.stop()
        let offlineConfig = NuxieConfiguration(apiKey: "pk_test_http")
        offlineConfig.testingOverrides.apiEndpoint = server.baseURL
        offlineConfig.testingOverrides.customStoragePath = tempDir
        offlineConfig.testingOverrides.suppressBackgroundWork = true
        try NuxieSDK.shared.setup(with: offlineConfig)

        let (hydratedPro, hydratedCredits, hydratedState) = await MainActor.run {
            (
                NuxieSDK.shared.features.isAllowed("pro"),
                NuxieSDK.shared.features.balance("credits"),
                NuxieSDK.shared.features.state
            )
        }
        XCTAssertTrue(hydratedPro, "Cached pro access must hydrate synchronously on launch 2")
        XCTAssertEqual(hydratedCredits, 16, "Cached spend balance must survive relaunch offline")
        XCTAssertEqual(hydratedState, .ready)
    }
}
