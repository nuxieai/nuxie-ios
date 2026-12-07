import Foundation
import XCTest
@testable import Nuxie
#if SWIFT_PACKAGE
@testable import NuxieTestSupport
#endif

/// `POST /nux` as the SDK sends it and reads its reply. The oracle for the
/// body is ingest's own documentation of it, at the top of
/// `apps/nuxie-ingest/src/routes/nux.rs` in the parent:
///
/// ```json
/// { "apiKey": "...", "distinct_id": "...", "installId": "...",
///   "experienceId": "...", "planSha256": "<hex>",
///   "kind": "ask_if_current" | "report" | "take_copy" | "ask_about_call" | "call_arrival",
///   "open": true, "body": "<base64>" }
/// ```
///
/// and for the replies, the refusal tables of that file and of the person
/// object's `src/phone.rs`.
final class NuxTransportTests: XCTestCase {
    private let base = URL(string: "https://api.nuxie.test")!

    override func tearDown() {
        StubURLProtocol.reset()
        super.tearDown()
    }

    private func api() -> NuxieApi {
        NuxieApi(apiKey: "test-api-key", baseURL: base, useGzipCompression: false,
                 urlSession: TestURLSessionProvider.createNuxieTestSession())
    }

    private static func reply(_ request: URLRequest, _ status: Int, _ json: String) -> (HTTPURLResponse, Data) {
        (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                         headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
    }

    /// The body has exactly ingest's eight fields, each of its type, and the
    /// request's bytes go as base64.
    func testTheBodyIsTheOneIngestDocuments() async throws {
        let sent = expectation(description: "POST /nux")
        let bytes = Data([0x4e, 0x55, 0x58, 0x43, 0x06, 0x05, 0x00, 0x00])
        StubURLProtocol.register(matcher: RequestMatchers.post("/nux"), handler: { request in
            let body = try XCTUnwrap(request.httpBody)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertEqual(Set(json.keys), ["apiKey", "distinct_id", "installId", "experienceId", "planSha256",
                                            "kind", "open", "body"])
            XCTAssertEqual(json["apiKey"] as? String, "test-api-key")
            XCTAssertEqual(json["distinct_id"] as? String, "test-user")
            XCTAssertEqual(json["installId"] as? String, "6F0D1D3C-7A55-4C55-9A11-3E2F6C1B9A21")
            XCTAssertEqual(json["experienceId"] as? String, "exp_stillwater")
            XCTAssertEqual(json["planSha256"] as? String, String(repeating: "ab", count: 32))
            XCTAssertEqual(json["kind"] as? String, "ask_if_current")
            // A JSON true, not the number 1.
            XCTAssertTrue((json["open"] as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } == true)
            XCTAssertEqual(json["open"] as? Bool, true)
            XCTAssertEqual((json["body"] as? String).flatMap { Data(base64Encoded: $0) }, bytes)
            sent.fulfill()
            return Self.reply(request, 200, #"{"body":"TlVYQwQFAAEAAAEHAAAAAAAAAAAAAAA="}"#)
        })
        let identity = MockIdentityService()
        let person = try XCTUnwrap(identity.distinctIdAndPerson().person)
        let transport = NuxieNuxTransport(api: api(), identity: identity,
                                          installId: UUID(uuidString: "6F0D1D3C-7A55-4C55-9A11-3E2F6C1B9A21")!)
        let reply = await transport.post(NuxRequest(kind: .askIfCurrent, experienceId: "exp_stillwater",
                                                    planSha256: String(repeating: "ab", count: 32),
                                                    open: true, body: bytes), for: person)
        await fulfillment(of: [sent], timeout: 2)
        XCTAssertEqual(reply, .answer(Data(base64Encoded: "TlVYQwQFAAEAAAEHAAAAAAAAAAAAAAA=")!))
    }

    /// Each kind is spelled as ingest's `kind` reads it.
    func testEachKindIsSpelledAsIngestReadsIt() {
        XCTAssertEqual(NuxRequest.Kind.askIfCurrent.rawValue, "ask_if_current")
        XCTAssertEqual(NuxRequest.Kind.report.rawValue, "report")
        XCTAssertEqual(NuxRequest.Kind.takeCopy.rawValue, "take_copy")
        XCTAssertEqual(NuxRequest.Kind.askAboutCall.rawValue, "ask_about_call")
        XCTAssertEqual(NuxRequest.Kind.callArrival.rawValue, "call_arrival")
    }

    /// A request for someone who is no longer on the device is never sent.
    func testARequestForAPersonNoLongerHereIsNotSent() async throws {
        StubURLProtocol.register(matcher: RequestMatchers.post("/nux"), handler: { request in
            XCTFail("nothing is sent for a person who is gone")
            return Self.reply(request, 200, #"{"body":""}"#)
        })
        let identity = MockIdentityService()
        let person = try XCTUnwrap(identity.distinctIdAndPerson().person)
        let transport = NuxieNuxTransport(api: api(), identity: identity, installId: UUID())
        let reply = await transport.post(NuxRequest(kind: .takeCopy, experienceId: "exp", planSha256: "00",
                                                    open: true, body: Data()), for: person &+ 1)
        XCTAssertEqual(reply, .refused("nux.person_gone"))
    }

    /// The reply's status and body reach the mapping as they arrived: a
    /// refusal is not thrown.
    func testARefusalArrivesAsItCame() async throws {
        StubURLProtocol.register(matcher: RequestMatchers.post("/nux"), handler: { request in
            Self.reply(request, 409, #"{"status":"error","code":"nux.other_version","message":"another plan"}"#)
        })
        let reply = try await api().nux(NuxRequestBody(
            distinctId: "d", installId: "i",
            request: NuxRequest(kind: .report, experienceId: "e", planSha256: "00", open: false, body: Data([1]))))
        XCTAssertEqual(reply.status, 409)
        XCTAssertEqual(NuxReply(.success(reply)), .notCurrent)
    }

    /// The table of `NuxReply.init(_:)`, row by row, against ingest's and the
    /// person object's refusal tables.
    func testEveryReplyMapsToItsStep() {
        func refusal(_ code: String) -> String { #"{"status":"error","code":"\#(code)","message":"m"}"# }
        let rows: [(status: Int, json: String, step: NuxReply, why: String)] = [
            (200, #"{"body":"AQID"}"#, .answer(Data([1, 2, 3])), "the object's answer"),
            (200, #"{"body":""}"#, .answer(Data()), "an empty answer is still an answer"),
            (200, #"{"status":"ok"}"#, .later("nux.malformed"), "a 200 with no body is not heard"),
            (200, #"{"body":"not base64!"}"#, .later("nux.malformed"), "a body that is not base64"),
            (400, refusal("nux.bad_request"), .faulted("nux.bad_request"), "phone.rs: bytes that do not decode"),
            (413, refusal("nux.bad_request"), .faulted("nux.bad_request"), "nux.rs: the body is too large"),
            (401, refusal("authentication_failed"), .refused("authentication_failed"), "nux.rs: the key"),
            (404, refusal("nux.plan_unknown"), .later("nux.plan_unknown"), "Q6: keep and retry at the next walk"),
            (409, refusal("nux.other_version"), .notCurrent, "phone.rs: her record is on another plan"),
            (409, refusal("nux.too_many_installs"), .refused("nux.too_many_installs"), "phone.rs: past the most installs"),
            (409, refusal("merge_in_progress"), .later("merge_in_progress"), "nux.rs: as /responses/save, retried"),
            (410, refusal("customer_deleted"), .refused("customer_deleted"), "nux.rs: as /responses/save, terminal"),
            (503, refusal("nux.unavailable"), .later("nux.unavailable"), "nux.rs and phone.rs: keep everything"),
            (503, refusal("customer_redirect_loop"), .later("customer_redirect_loop"), "nux.rs"),
            (502, "<html>", .later("status_502"), "a gateway's own page"),
            (429, "", .later("status_429"), "too many requests: try later"),
            (418, refusal("teapot"), .faulted("teapot"), "any other refusal of the request itself"),
        ]
        for row in rows {
            XCTAssertEqual(NuxReply(.success(NuxHTTPReply(status: row.status, data: Data(row.json.utf8)))), row.step,
                           "\(row.status) \(row.json): \(row.why)")
        }
    }

    /// No reply at all keeps everything for later.
    func testNoReplyIsLater() {
        XCTAssertEqual(NuxReply(.failure(NuxieNetworkError.timeout)), .later("timeout"))
        XCTAssertEqual(NuxReply(.failure(URLError(.notConnectedToInternet))),
                       .later("url_\(URLError.Code.notConnectedToInternet.rawValue)"))
        XCTAssertEqual(NuxReply(.failure(CancellationError())), .later("unreachable"))
    }
}

/// This install's id ([`NuxInstall`]): one file in the runner's folder,
/// `nuxie/nux` under the storage path, made on the first read, read back
/// after, and left alone by identity's `reset`.
final class NuxInstallTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("nux-install-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// The runner's folder under the storage path, as the SDK makes it.
    private var directory: URL { root.appendingPathComponent("nuxie/nux", isDirectory: true) }
    private var file: URL { directory.appendingPathComponent("install") }

    func testTheFirstReadMakesTheFileAndLaterReadsReadIt() throws {
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let first = NuxInstall.id(in: directory)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), first.uuidString.lowercased())
        XCTAssertEqual(NuxInstall.id(in: directory), first)
    }

    func testResetLeavesItAlone() {
        let identity = IdentityService(customStoragePath: root)
        let before = NuxInstall.id(in: directory)
        let anonymous = identity.getAnonymousId()
        identity.reset(keepAnonymousId: false)
        XCTAssertNotEqual(identity.getAnonymousId(), anonymous, "reset made a new anonymous ID")
        XCTAssertEqual(NuxInstall.id(in: directory), before)
    }

    func testAFileThatHoldsNoIdIsMadeAgain() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("not an id".utf8).write(to: file)
        let made = NuxInstall.id(in: directory)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), made.uuidString.lowercased())
        XCTAssertEqual(NuxInstall.id(in: directory), made)
    }
}
