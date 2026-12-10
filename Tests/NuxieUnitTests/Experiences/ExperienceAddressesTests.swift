import Foundation
import XCTest
@_spi(Testing) @testable import Nuxie
@testable import NuxieTestSupport

/// The address of a link the app opened, as the Experience on screen hears
/// it, and the public call that hands it over.
final class ExperienceAddressesTests: XCTestCase {
    // MARK: The address rule

    /// Oracle: the address rule in UNIV-7216 as the SDK thread settled it.
    /// For `http` and `https` the address is the path, then `?` and the
    /// query when there is one, with no scheme, host, port, user or
    /// fragment, and an empty path is `/`. For any other scheme the host is
    /// the first segment. Percent escapes are kept as written.
    func testEachURLGivesItsAddress() throws {
        let cases: [(url: String, address: String, why: String)] = [
            ("https://example.com/plans/annual?x=1", "/plans/annual?x=1", "https: path and query"),
            ("http://example.com/plans", "/plans", "http: the path alone"),
            ("HTTPS://example.com/plans", "/plans", "a scheme in capitals is still https"),
            ("https://example.com", "/", "an empty path is /"),
            ("https://example.com/", "/", "a root path is /"),
            ("https://example.com?code=FRIEND", "/?code=FRIEND", "an empty path with a query"),
            ("https://calm.example/plans?code=FRIEND", "/plans?code=FRIEND", "the query is kept"),
            ("https://example.com/plans#annual", "/plans", "the fragment is dropped"),
            ("https://example.com/plans?x=1#annual", "/plans?x=1", "the fragment is dropped after a query"),
            ("https://example.com/caf%C3%A9/a%2Fb?q=a%20b", "/caf%C3%A9/a%2Fb?q=a%20b",
             "percent escapes are kept as written"),
            ("https://example.com:8443/plans", "/plans", "the port is dropped"),
            ("https://ann:secret@example.com/plans", "/plans", "the user is dropped"),
            ("myapp://plans/annual?x=1", "/plans/annual?x=1", "a custom scheme's host is the first segment"),
            ("myapp://plans", "/plans", "a custom scheme's host alone"),
            ("myapp://", "/", "a custom scheme with nothing after it"),
            ("myapp://plans/caf%C3%A9", "/plans/caf%C3%A9", "a custom scheme keeps its escapes"),
            ("myapp://plans/annual#top", "/plans/annual", "a custom scheme drops its fragment"),
            ("myapp://ann@plans:9/annual", "/plans/annual", "a custom scheme drops its user and port"),
            ("myapp:///plans", "/plans", "a custom scheme with an empty host"),
            ("myapp:plans/annual", "/plans/annual", "a custom scheme with no host at all"),
        ]
        for (text, expected, why) in cases {
            let url = try XCTUnwrap(URL(string: text), text)
            XCTAssertEqual(ExperienceAddresses.address(of: url), expected, "\(why): \(text)")
        }
    }

    // MARK: The public call

    /// Not set up, the call answers false and never reaches the Experience
    /// in the slot.
    @MainActor
    func testNavigateAnswersFalseWhenTheSDKIsNotSetUp() async {
        await NuxieSDK.shared.shutdown()
        let taker = AddressTaker(answer: true)
        ExperienceAddresses.onScreen = taker
        defer { ExperienceAddresses.onScreen = nil }

        let url = URL(string: "https://example.com/plans")!
        XCTAssertFalse(NuxieSDK.shared.navigate(to: url))
        XCTAssertEqual(taker.addresses, [], "an SDK that is not set up handed the address on")
    }

    /// Set up, with no Experience on screen that takes addresses, the call
    /// answers false; with one, it hands over the URL's address and answers
    /// what the Experience answers.
    @MainActor
    func testNavigateAnswersFalseWithAnEmptySlotAndOtherwiseWhatTheExperienceSays() async throws {
        let sdk = NuxieSDK.shared
        await sdk.shutdown()
        let storageDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nuxie-addr-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storageDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: storageDir) }

        let configuration = NuxieConfiguration(apiKey: "pk_test_navigate_to_url")
        configuration.testingOverrides.apiEndpoint = URL(string: "http://127.0.0.1:1")!
        configuration.testingOverrides.customStoragePath = storageDir
        configuration.testingOverrides.suppressBackgroundWork = true
        try sdk.setup(with: configuration)
        defer { ExperienceAddresses.onScreen = nil }

        ExperienceAddresses.onScreen = nil
        XCTAssertFalse(sdk.navigate(to: URL(string: "https://example.com/plans")!), "an empty slot took the link")

        for answer in [true, false] {
            let taker = AddressTaker(answer: answer)
            ExperienceAddresses.onScreen = taker
            XCTAssertEqual(sdk.navigate(to: URL(string: "myapp://plans/annual?code=FRIEND")!), answer)
            XCTAssertEqual(taker.addresses, ["/plans/annual?code=FRIEND"])
        }

        // The slot is weak: a freed Experience leaves it empty.
        do {
            let taker = AddressTaker(answer: true)
            ExperienceAddresses.onScreen = taker
        }
        XCTAssertNil(ExperienceAddresses.onScreen, "the slot kept a freed Experience")
        XCTAssertFalse(sdk.navigate(to: URL(string: "https://example.com/plans")!))
        await sdk.shutdown()
    }
}

/// An Experience that takes addresses, answering `answer` and keeping each
/// address it was handed.
@MainActor
private final class AddressTaker: ExperienceAddressTaker {
    let answer: Bool
    private(set) var addresses: [String] = []

    init(answer: Bool) {
        self.answer = answer
    }

    func navigate(to address: String) -> Bool {
        addresses.append(address)
        return answer
    }
}
