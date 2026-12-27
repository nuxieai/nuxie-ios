import CryptoKit
import Foundation
import SQLite3
import XCTest
@_spi(Testing) @testable import Nuxie

final class CustomDataAndIdentityProofTests: XCTestCase {
    private var tempDir: URL!
    private var session: URLSession!

    private let sampleProofAlice = "v1.1800000060." + String(repeating: "a", count: 64)
    private let sampleProofBob = "v1.1800000120." + String(repeating: "b", count: 64)
    private let sampleProofOverride = "v1.1800000180." + String(repeating: "c", count: 64)

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CustomDataTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CustomDataMockURLProtocol.self]
        session = URLSession(configuration: config)
        CustomDataMockURLProtocol.setHandler(nil)
    }

    override func tearDown() async throws {
        await NuxieSDK.shared.shutdown()
        CustomDataMockURLProtocol.setHandler(nil)
        session?.invalidateAndCancel()
        session = nil
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try await super.tearDown()
    }

    // MARK: - 1. Codable Decoding, Snake-Case Preservation & Defense-in-Depth Filtering

    func testPublishedAndSyncDecodeAbsentAndPresentSdkCustomDataWithDefenseInDepth() throws {
        let decoder = SyncJSONCodec.makeDecoder()

        // 1a. Zero-SDK payload with absent `sdk_custom_data` decodes cleanly.
        let zeroSdkPublishedJSON = """
        {
            "tag": "pub_zero",
            "experiences": [],
            "counted_events": ["app_opened"]
        }
        """
        let zeroPublished = try decoder.decode(SyncPublished.self, from: Data(zeroSdkPublishedJSON.utf8))
        XCTAssertEqual(zeroPublished.tag, "pub_zero")
        XCTAssertNil(zeroPublished.sdkCustomData)

        let zeroSdkSyncJSON = """
        {
            "taken": 0,
            "now": "2026-12-27T00:00:00Z",
            "id": "anon_1",
            "heard": null,
            "revision": 1,
            "published": {
                "tag": "pub_null",
                "experiences": [],
                "counted_events": [],
                "sdk_custom_data": null
            }
        }
        """
        let zeroSync = try decoder.decode(SyncResponse.self, from: Data(zeroSdkSyncJSON.utf8))
        XCTAssertNil(zeroSync.published?.sdkCustomData)

        // 1b. Present `sdk_custom_data` preserves snake_case values and filters private/app_read/leaked records.
        let fullPublishedJSON = """
        {
            "tag": "pub_with_custom",
            "experiences": [],
            "counted_events": [],
            "sdk_custom_data": {
                "definitions": [
                    {
                        "id": "def_public_banner",
                        "kind": "metaobject",
                        "targetEntityKind": null,
                        "namespace": "marketing",
                        "handle": "home_banner",
                        "schemaVersion": 2,
                        "fieldsSchema": [
                            {
                                "key": "hero_title",
                                "label": "Hero Title",
                                "required": true,
                                "indexed": false,
                                "type": { "kind": "scalar", "scalar": "string" },
                                "helpText": "Main banner headline"
                            },
                            {
                                "key": "badge_style",
                                "label": "Badge Style",
                                "type": { "kind": "enum", "values": ["solid", "outline"] }
                            },
                            {
                                "key": "tags_list",
                                "label": "Tags",
                                "required": false,
                                "indexed": true,
                                "type": { "kind": "list", "element": { "kind": "scalar", "scalar": "string" } }
                            }
                        ],
                        "accessPolicy": "sdk_public_read"
                    },
                    {
                        "id": "def_customer_prefs",
                        "kind": "metafield",
                        "targetEntityKind": "customer",
                        "namespace": "prefs",
                        "handle": "saved_theme",
                        "schemaVersion": 1,
                        "fieldsSchema": [
                            {
                                "key": "dark_mode_enabled",
                                "label": "Dark Mode",
                                "required": true,
                                "indexed": false,
                                "type": { "kind": "scalar", "scalar": "boolean" }
                            }
                        ],
                        "accessPolicy": "sdk_customer_read"
                    },
                    {
                        "id": "def_private_internal",
                        "kind": "metaobject",
                        "targetEntityKind": null,
                        "namespace": "internal",
                        "handle": "secret_flags",
                        "schemaVersion": 1,
                        "fieldsSchema": [
                            {
                                "key": "secret_key",
                                "label": "Secret",
                                "required": true,
                                "indexed": false,
                                "type": { "kind": "scalar", "scalar": "string" }
                            }
                        ],
                        "accessPolicy": "private"
                    },
                    {
                        "id": "def_app_read_only",
                        "kind": "metafield",
                        "targetEntityKind": "app",
                        "namespace": "ops",
                        "handle": "tool_only",
                        "schemaVersion": 1,
                        "fieldsSchema": [
                            {
                                "key": "internal_note",
                                "label": "Internal Note",
                                "required": false,
                                "indexed": false,
                                "type": { "kind": "scalar", "scalar": "string" }
                            }
                        ],
                        "accessPolicy": "app_read"
                    },
                    {
                        "id": "def_invalid_public_customer_metafield",
                        "kind": "metafield",
                        "targetEntityKind": "customer",
                        "namespace": "bad",
                        "handle": "public_customer",
                        "schemaVersion": 1,
                        "fieldsSchema": [
                            {
                                "key": "email_copy",
                                "label": "Email",
                                "required": false,
                                "indexed": false,
                                "type": { "kind": "scalar", "scalar": "string" }
                            }
                        ],
                        "accessPolicy": "sdk_public_read"
                    }
                ],
                "publicRecords": [
                    {
                        "id": "rec_public_1",
                        "definitionId": "def_public_banner",
                        "definitionSchemaVersion": 2,
                        "namespace": "marketing",
                        "handle": "home_banner",
                        "recordKind": "metaobject",
                        "targetEntityKind": null,
                        "targetEntityId": null,
                        "recordHandle": "winter_sale",
                        "values": {
                            "hero_title": "Winter Sale",
                            "max_discount_pct": 40,
                            "zero_count": 0,
                            "one_count": 1,
                            "negative_offset": -42,
                            "conversion_rate": 0.25,
                            "is_featured": true,
                            "is_archived": false,
                            "optional_subtitle": null,
                            "tags_list": ["seasonal", "vip_offer"],
                            "nested_config": {
                                "cta_button_label": "Shop Now",
                                "retry_delay_ms": 250
                            }
                        },
                        "revision": 3
                    },
                    {
                        "id": "rec_customer_leak",
                        "definitionId": "def_customer_prefs",
                        "definitionSchemaVersion": 1,
                        "namespace": "prefs",
                        "handle": "saved_theme",
                        "recordKind": "metafield",
                        "targetEntityKind": "customer",
                        "targetEntityId": "cust_victim",
                        "recordHandle": null,
                        "values": { "dark_mode_enabled": true },
                        "revision": 1
                    },
                    {
                        "id": "rec_private_leak",
                        "definitionId": "def_private_internal",
                        "definitionSchemaVersion": 1,
                        "namespace": "internal",
                        "handle": "secret_flags",
                        "recordKind": "metaobject",
                        "targetEntityKind": null,
                        "targetEntityId": null,
                        "recordHandle": "prod",
                        "values": { "secret_key": "shhh" },
                        "revision": 1
                    },
                    {
                        "id": "rec_orphan",
                        "definitionId": "def_nonexistent",
                        "definitionSchemaVersion": 1,
                        "namespace": "marketing",
                        "handle": "home_banner",
                        "recordKind": "metaobject",
                        "targetEntityKind": null,
                        "targetEntityId": null,
                        "recordHandle": null,
                        "values": { "hero_title": "Orphan" },
                        "revision": 1
                    }
                ]
            }
        }
        """

        let published = try decoder.decode(SyncPublished.self, from: Data(fullPublishedJSON.utf8))
        let customData = try XCTUnwrap(published.sdkCustomData)

        // Only valid `sdk_public_read` and `sdk_customer_read` definitions survive.
        XCTAssertEqual(customData.definitions.map(\.id), ["def_public_banner", "def_customer_prefs"])
        XCTAssertEqual(customData.definitions[0].fieldsSchema[0].helpText, "Main banner headline")
        XCTAssertEqual(customData.definitions[0].fieldsSchema[1].required, false)
        XCTAssertEqual(customData.definitions[0].fieldsSchema[1].type, .enumeration(["solid", "outline"]))
        XCTAssertEqual(customData.definitions[0].fieldsSchema[2].type, .list(element: .scalar(.string)))

        // Only records backed by a `sdk_public_read` definition survive in `publicRecords`.
        XCTAssertEqual(customData.publicRecords.map(\.id), ["rec_public_1"])
        let record = try XCTUnwrap(customData.publicRecords.first)
        XCTAssertEqual(record.recordHandle, "winter_sale")
        XCTAssertEqual(record.values["hero_title"], .string("Winter Sale"))
        XCTAssertEqual(record.values["max_discount_pct"], .int(40))
        XCTAssertEqual(record.values["zero_count"], .int(0))
        XCTAssertEqual(record.values["one_count"], .int(1))
        XCTAssertEqual(record.values["negative_offset"], .int(-42))
        XCTAssertEqual(record.values["conversion_rate"], .double(0.25))
        XCTAssertEqual(record.values["is_featured"], .bool(true))
        XCTAssertEqual(record.values["is_archived"], .bool(false))
        XCTAssertEqual(record.values["optional_subtitle"], .null)
        XCTAssertEqual(record.values["tags_list"]?.arrayValue, [.string("seasonal"), .string("vip_offer")])
        XCTAssertEqual(
            record.values["nested_config"]?.objectValue?["cta_button_label"]?.stringValue,
            "Shop Now"
        )
        XCTAssertEqual(
            record.values["nested_config"]?.objectValue?["retry_delay_ms"]?.intValue,
            250
        )

        // Round-trip encode/decode preserves snake_case keys and all fields verbatim.
        let encoded = try SyncJSONCodec.makeEncoder().encode(published)
        let roundTripped = try decoder.decode(SyncPublished.self, from: encoded)
        XCTAssertEqual(roundTripped, published)
    }

    func testCustomerCustomDataDecodingEnforcesPolicyAndOwnershipDefenseInDepth() throws {
        let json = """
        {
            "customerId": "cust_alice",
            "definitions": [
                {
                    "id": "def_cust_meta",
                    "kind": "metafield",
                    "targetEntityKind": "customer",
                    "namespace": "prefs",
                    "handle": "saved_theme",
                    "schemaVersion": 1,
                    "fieldsSchema": [
                        {
                            "key": "theme_name",
                            "label": "Theme",
                            "required": true,
                            "indexed": false,
                            "type": { "kind": "scalar", "scalar": "string" }
                        }
                    ],
                    "accessPolicy": "sdk_customer_read"
                },
                {
                    "id": "def_cust_obj",
                    "kind": "metaobject",
                    "targetEntityKind": null,
                    "namespace": "library",
                    "handle": "bookmark",
                    "schemaVersion": 1,
                    "fieldsSchema": [
                        {
                            "key": "owner_customer",
                            "label": "Owner",
                            "required": true,
                            "indexed": true,
                            "type": { "kind": "ref", "target": "customer" }
                        },
                        {
                            "key": "article_slug",
                            "label": "Article",
                            "required": true,
                            "indexed": false,
                            "type": { "kind": "scalar", "scalar": "string" }
                        }
                    ],
                    "accessPolicy": "sdk_customer_read"
                },
                {
                    "id": "def_unowned_cust_obj",
                    "kind": "metaobject",
                    "targetEntityKind": null,
                    "namespace": "library",
                    "handle": "unowned_item",
                    "schemaVersion": 1,
                    "fieldsSchema": [
                        {
                            "key": "title",
                            "label": "Title",
                            "required": true,
                            "indexed": false,
                            "type": { "kind": "scalar", "scalar": "string" }
                        }
                    ],
                    "accessPolicy": "sdk_customer_read"
                },
                {
                    "id": "def_public_wrong_surface",
                    "kind": "metaobject",
                    "targetEntityKind": null,
                    "namespace": "marketing",
                    "handle": "banner",
                    "schemaVersion": 1,
                    "fieldsSchema": [
                        {
                            "key": "title",
                            "label": "Title",
                            "type": { "kind": "scalar", "scalar": "string" }
                        }
                    ],
                    "accessPolicy": "sdk_public_read"
                },
                {
                    "id": "def_private_wrong",
                    "kind": "metaobject",
                    "targetEntityKind": null,
                    "namespace": "internal",
                    "handle": "secret",
                    "schemaVersion": 1,
                    "fieldsSchema": [
                        {
                            "key": "token",
                            "label": "Token",
                            "type": { "kind": "scalar", "scalar": "string" }
                        }
                    ],
                    "accessPolicy": "private"
                }
            ],
            "records": [
                {
                    "id": "rec_meta_alice",
                    "definitionId": "def_cust_meta",
                    "definitionSchemaVersion": 1,
                    "namespace": "prefs",
                    "handle": "saved_theme",
                    "recordKind": "metafield",
                    "targetEntityKind": "customer",
                    "targetEntityId": "cust_alice",
                    "recordHandle": null,
                    "values": { "theme_name": "midnight_dark" },
                    "revision": 2
                },
                {
                    "id": "rec_meta_bob_leak",
                    "definitionId": "def_cust_meta",
                    "definitionSchemaVersion": 1,
                    "namespace": "prefs",
                    "handle": "saved_theme",
                    "recordKind": "metafield",
                    "targetEntityKind": "customer",
                    "targetEntityId": "cust_bob",
                    "recordHandle": null,
                    "values": { "theme_name": "light" },
                    "revision": 1
                },
                {
                    "id": "rec_obj_alice",
                    "definitionId": "def_cust_obj",
                    "definitionSchemaVersion": 1,
                    "namespace": "library",
                    "handle": "bookmark",
                    "recordKind": "metaobject",
                    "targetEntityKind": null,
                    "targetEntityId": null,
                    "recordHandle": "bm_1",
                    "values": {
                        "owner_customer": "cust_alice",
                        "article_slug": "swift_concurrency_guide"
                    },
                    "revision": 1
                },
                {
                    "id": "rec_obj_bob_leak",
                    "definitionId": "def_cust_obj",
                    "definitionSchemaVersion": 1,
                    "namespace": "library",
                    "handle": "bookmark",
                    "recordKind": "metaobject",
                    "targetEntityKind": null,
                    "targetEntityId": null,
                    "recordHandle": "bm_2",
                    "values": {
                        "owner_customer": "cust_bob",
                        "article_slug": "other_users_note"
                    },
                    "revision": 1
                },
                {
                    "id": "rec_unowned_leak",
                    "definitionId": "def_unowned_cust_obj",
                    "definitionSchemaVersion": 1,
                    "namespace": "library",
                    "handle": "unowned_item",
                    "recordKind": "metaobject",
                    "targetEntityKind": null,
                    "targetEntityId": null,
                    "recordHandle": "u1",
                    "values": { "title": "Must Fail Closed" },
                    "revision": 1
                },
                {
                    "id": "rec_public_wrong",
                    "definitionId": "def_public_wrong_surface",
                    "definitionSchemaVersion": 1,
                    "namespace": "marketing",
                    "handle": "banner",
                    "recordKind": "metaobject",
                    "targetEntityKind": null,
                    "targetEntityId": null,
                    "recordHandle": null,
                    "values": { "title": "Leak" },
                    "revision": 1
                }
            ]
        }
        """

        let decoded = try SyncJSONCodec.makeDecoder().decode(SdkCustomerCustomData.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.customerId, "cust_alice")
        XCTAssertEqual(decoded.definitions.map(\.id), ["def_cust_meta", "def_cust_obj"])
        XCTAssertEqual(decoded.records.map(\.id), ["rec_meta_alice", "rec_obj_alice"])
        XCTAssertEqual(decoded.records[0].values["theme_name"]?.stringValue, "midnight_dark")
        XCTAssertEqual(decoded.records[1].values["article_slug"]?.stringValue, "swift_concurrency_guide")
    }

    // MARK: - 2. Identity Proof Wire Serialization, Headers, User Switching, Reset & Zero Disk Persistence

    func testIdentityProofWireHeadersAcrossAllAuthenticatedDeviceRoutes() async throws {
        let proofBox = LockedBox<String?>(sampleProofAlice)
        let previewTransport = PreviewTransportController()
        previewTransport.activate(sessionToken: "ps_live_preview_tok", lastHandledPushSeq: 2)

        let api = NuxieSyncApi(
            apiKey: "pk_live_test",
            baseURL: SyncEndpoints.staging,
            urlSession: session,
            previewTransport: previewTransport,
            identityProofProvider: { proofBox.get() }
        )

        let installId = UUID()
        let capturedRequests = LockedBox<[URLRequest]>([])

        CustomDataMockURLProtocol.setHandler { request in
            capturedRequests.mutate { $0.append(request) }
            let path = request.url?.path ?? ""
            switch path {
            case "/v1/sync":
                let body = """
                {"taken":1,"now":"2026-12-27T00:00:00Z","id":"user_alice","heard":null,"revision":1,"records":[],"answers":{}}
                """
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
            case "/v1/custom-data":
                let body = """
                {"customerId":"cust_alice","definitions":[],"records":[]}
                """
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
            case "/v1/call":
                let body = """
                {"now":"2026-12-27T00:00:00Z","asked":"aabb"}
                """
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
            case "/v1/spend":
                let body = """
                {"now":"2026-12-27T00:00:00Z","operation":"op1","feature":"credits","amount":1,"spent":true,"balance":9,"unlimited":false}
                """
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
            case "/v1/wait":
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(#"{"changed":false}"#.utf8))
            case "/v1/published":
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(#"{"tag":"t1","experiences":[],"counted_events":[]}"#.utf8))
            case "/v1/events":
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(#"{"accepted":1,"now":"2026-12-27T00:00:00Z"}"#.utf8))
            default:
                XCTFail("Unexpected path: \(path)")
                return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
        }

        // 1. POST /v1/sync with identify.proof serialized
        let syncReq = SyncRequest(
            key: "pk_live_test",
            install: installId,
            personId: "$anon_1",
            items: [SyncItem(n: 1, payload: .identify(id: "user_alice", proof: sampleProofAlice))],
            open: true
        )
        _ = try await api.sync(syncReq)

        // 2. GET /v1/custom-data with filters, preview session header, no-cache policy, and active proof
        let filter = SdkCustomDataFilter(definitionId: "def_1", namespace: "prefs", handle: "theme")
        _ = try await api.fetchCustomData(install: installId, filter: filter)

        // 3. GET /v1/custom-data with per-request proof override
        _ = try await api.fetchCustomData(install: installId, filter: nil, proof: sampleProofOverride)

        // 4. POST /v1/call
        _ = try await api.call(SyncCallRequest(
            key: "pk_live_test",
            install: installId,
            experience: "exp_1",
            call: SyncCallId(record: 1, generation: 1, counter: 1),
            send: "go"
        ))

        // 5. POST /v1/spend
        _ = try await api.spend(SyncSpendRequest(
            key: "pk_live_test",
            install: installId,
            feature: "credits",
            amount: 1,
            operation: "op1"
        ))

        // 6. GET /v1/wait
        _ = try await api.wait(install: installId, revision: 1)

        // 7. GET /v1/published (public/anonymous: must NOT carry X-Nuxie-Identity-Proof)
        _ = try await api.fetchPublished(ifNoneMatch: nil)

        // 8. POST /v1/events (edge events: must NOT carry X-Nuxie-Identity-Proof)
        _ = try await api.sendEvents(SyncEventsBatchRequest(
            key: "pk_live_test",
            install: installId,
            events: [SyncEdgeEvent(id: "e1", event: "tap", distinctId: "user_alice", at: Date())]
        ))

        let requests = capturedRequests.get()
        XCTAssertEqual(requests.count, 8)

        // Verify /v1/sync header + identify.proof JSON
        XCTAssertEqual(requests[0].url?.path, "/v1/sync")
        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "X-Nuxie-Identity-Proof"), sampleProofAlice)
        let syncBody = try XCTUnwrap(JSONSerialization.jsonObject(with: Self.readBody(requests[0])) as? [String: Any])
        let syncItems = try XCTUnwrap(syncBody["items"] as? [[String: Any]])
        XCTAssertEqual(syncItems.first?["kind"] as? String, "identify")
        XCTAssertEqual(syncItems.first?["id"] as? String, "user_alice")
        XCTAssertEqual(syncItems.first?["proof"] as? String, sampleProofAlice)

        // Verify /v1/custom-data query params, auth, preview header, active proof, and cachePolicy
        let customReq1 = requests[1]
        XCTAssertEqual(customReq1.httpMethod, "GET")
        XCTAssertEqual(customReq1.cachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertEqual(customReq1.value(forHTTPHeaderField: "Authorization"), "Bearer pk_live_test")
        XCTAssertEqual(customReq1.value(forHTTPHeaderField: PreviewWireHeaders.previewSession), "ps_live_preview_tok")
        XCTAssertEqual(customReq1.value(forHTTPHeaderField: "X-Nuxie-Identity-Proof"), sampleProofAlice)
        let comps = try XCTUnwrap(URLComponents(url: try XCTUnwrap(customReq1.url), resolvingAgainstBaseURL: false))
        XCTAssertEqual(comps.path, "/v1/custom-data")
        let queryMap = Dictionary(uniqueKeysWithValues: (comps.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(queryMap["install"], installId.uuidString.lowercased())
        XCTAssertEqual(queryMap["definition_id"], "def_1")
        XCTAssertEqual(queryMap["namespace"], "prefs")
        XCTAssertEqual(queryMap["handle"], "theme")
        XCTAssertNil(queryMap["customer_id"])
        XCTAssertNil(queryMap["person_id"])

        // Verify /v1/custom-data per-request proof override
        XCTAssertEqual(requests[2].value(forHTTPHeaderField: "X-Nuxie-Identity-Proof"), sampleProofOverride)

        // Verify /v1/call, /v1/spend, /v1/wait all carry X-Nuxie-Identity-Proof
        XCTAssertEqual(requests[3].url?.path, "/v1/call")
        XCTAssertEqual(requests[3].value(forHTTPHeaderField: "X-Nuxie-Identity-Proof"), sampleProofAlice)
        XCTAssertEqual(requests[4].url?.path, "/v1/spend")
        XCTAssertEqual(requests[4].value(forHTTPHeaderField: "X-Nuxie-Identity-Proof"), sampleProofAlice)
        XCTAssertEqual(requests[5].url?.path, "/v1/wait")
        XCTAssertEqual(requests[5].value(forHTTPHeaderField: "X-Nuxie-Identity-Proof"), sampleProofAlice)

        // Verify /v1/published and /v1/events do NOT carry X-Nuxie-Identity-Proof
        XCTAssertEqual(requests[6].url?.path, "/v1/published")
        XCTAssertNil(requests[6].value(forHTTPHeaderField: "X-Nuxie-Identity-Proof"))
        XCTAssertEqual(requests[7].url?.path, "/v1/events")
        XCTAssertNil(requests[7].value(forHTTPHeaderField: "X-Nuxie-Identity-Proof"))
    }

    func testIdentifyProofLifecycleClearingAndNeverPersistingToDisk() async throws {
        let recordedSyncs = LockedBox<[(headerProof: String?, items: [[String: Any]])]>([])
        CustomDataMockURLProtocol.setHandler { request in
            let path = request.url?.path ?? ""
            if path == "/v1/sync" {
                let rawBody = Self.readBody(request)
                let bodyObj = (try? JSONSerialization.jsonObject(with: rawBody) as? [String: Any]) ?? [:]
                let items = (bodyObj["items"] as? [[String: Any]]) ?? []
                let headerProof = request.value(forHTTPHeaderField: "X-Nuxie-Identity-Proof")
                recordedSyncs.mutate { $0.append((headerProof, items)) }

                let taken = (items.last?["n"] as? NSNumber)?.int64Value ?? 0
                let identifyItem = items.first { ($0["kind"] as? String) == "identify" }
                let personId = (identifyItem?["id"] as? String)
                    ?? ((bodyObj["person"] as? [String: Any])?["id"] as? String)
                    ?? "$anon_fallback"
                let respJSON = """
                {
                    "taken": \(taken),
                    "now": "2026-12-27T00:00:00Z",
                    "id": "\(personId)",
                    "heard": null,
                    "revision": \(recordedSyncs.get().count),
                    "records": [],
                    "answers": {}
                }
                """
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(respJSON.utf8))
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let config = makeSDKConfig()
        try NuxieSDK.shared.setup(with: config)
        XCTAssertNil(NuxieSDK.shared.identityProof)

        // Identify Alice WITH proof
        NuxieSDK.shared.identify("user_alice", userProperties: ["tier": "pro"], proof: sampleProofAlice)
        XCTAssertEqual(NuxieSDK.shared.identityProof, sampleProofAlice)

        // Same-user identify WITHOUT proof preserves Alice's proof
        NuxieSDK.shared.identify("user_alice", userProperties: ["tier": "vip"])
        XCTAssertEqual(NuxieSDK.shared.identityProof, sampleProofAlice)

        // Sync sends BOTH identify.proof and X-Nuxie-Identity-Proof header
        try await NuxieSDK.shared.syncForTesting()
        let firstSync = try XCTUnwrap(recordedSyncs.get().first)
        XCTAssertEqual(firstSync.headerProof, sampleProofAlice)
        let firstIdentify = try XCTUnwrap(firstSync.items.first { ($0["kind"] as? String) == "identify" })
        XCTAssertEqual(firstIdentify["id"] as? String, "user_alice")
        XCTAssertEqual(firstIdentify["proof"] as? String, sampleProofAlice)

        // Verify proof was NEVER persisted anywhere in tempDir (sync.db, WAL, SHM) or UserDefaults
        try assertProofNotPersistedAnywhere(proof: sampleProofAlice)

        // Switching to a different user WITHOUT proof clears Alice's stale proof immediately!
        NuxieSDK.shared.identify("user_bob")
        XCTAssertNil(NuxieSDK.shared.identityProof)
        try await NuxieSDK.shared.syncForTesting()
        let bobSync = try XCTUnwrap(recordedSyncs.get().last)
        XCTAssertNil(bobSync.headerProof)
        let bobIdentify = try XCTUnwrap(bobSync.items.first { ($0["kind"] as? String) == "identify" })
        XCTAssertEqual(bobIdentify["id"] as? String, "user_bob")
        XCTAssertNil(bobIdentify["proof"])

        // setIdentityProof sets Bob's proof; reset() always clears it
        NuxieSDK.shared.setIdentityProof(sampleProofBob)
        XCTAssertEqual(NuxieSDK.shared.identityProof, sampleProofBob)
        try assertProofNotPersistedAnywhere(proof: sampleProofBob)

        await NuxieSDK.shared.reset()
        XCTAssertNil(NuxieSDK.shared.identityProof)

        // Re-identify with proof, then shutdown & relaunch -> proof is NOT restored from disk!
        NuxieSDK.shared.identify("user_alice", proof: sampleProofAlice)
        XCTAssertEqual(NuxieSDK.shared.identityProof, sampleProofAlice)
        try await NuxieSDK.shared.syncForTesting()
        try assertProofNotPersistedAnywhere(proof: sampleProofAlice)

        await NuxieSDK.shared.shutdown()
        try NuxieSDK.shared.setup(with: config)
        XCTAssertEqual(NuxieSDK.shared.getDistinctId(), "user_alice")
        XCTAssertNil(NuxieSDK.shared.identityProof, "Signing proof must be in-memory only and never survive relaunch")
    }

    func testPreLoginAnonymousSyncBatchDoesNotAttachNextUsersProof() async throws {
        // Seed a counted event while anonymous, then identify("user_alice", proof: sampleProofAlice).
        // SyncStore slices at the identity boundary: Batch 1 is the anonymous event (must NOT carry Alice's proof!),
        // Batch 2 is identify("user_alice") (MUST carry Alice's proof in both item and header!).
        let syncBatches = LockedBox<[(headerProof: String?, kinds: [String], identifyProof: String?)]>([])
        let round = LockedBox<Int>(0)
        CustomDataMockURLProtocol.setHandler { request in
            let path = request.url?.path ?? ""
            if path == "/v1/events" {
                // Force single-lane /v1/sync via 404 so anonymous event goes on /v1/sync
                return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data(#"{"error":"not found"}"#.utf8))
            }
            if path == "/v1/sync" {
                let currentRound = round.mutate { value -> Int in
                    value += 1
                    return value
                }
                let rawBody = Self.readBody(request)
                let bodyObj = (try? JSONSerialization.jsonObject(with: rawBody) as? [String: Any]) ?? [:]
                let items = (bodyObj["items"] as? [[String: Any]]) ?? []
                let kinds = items.compactMap { $0["kind"] as? String }
                let identifyProof = items.first { ($0["kind"] as? String) == "identify" }?["proof"] as? String
                let headerProof = request.value(forHTTPHeaderField: "X-Nuxie-Identity-Proof")
                syncBatches.mutate { $0.append((headerProof, kinds, identifyProof)) }

                let taken = (items.last?["n"] as? NSNumber)?.int64Value ?? 0
                let nextId = (items.first { ($0["kind"] as? String) == "identify" }?["id"] as? String)
                    ?? ((bodyObj["person"] as? [String: Any])?["id"] as? String)
                    ?? "$anon_1"
                let respJSON = """
                {
                    "taken": \(taken),
                    "now": "2026-12-27T00:00:00Z",
                    "id": "\(nextId)",
                    "heard": null,
                    "revision": \(currentRound),
                    "published": { "tag": "t1", "experiences": [], "counted_events": ["onboarding_step"] },
                    "records": [],
                    "answers": {}
                }
                """
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(respJSON.utf8))
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let config = makeSDKConfig()
        try NuxieSDK.shared.setup(with: config)

        // Initial sync learns counted_events = ["onboarding_step"]
        try await NuxieSDK.shared.syncForTesting()
        // Trigger counted event while anonymous
        NuxieSDK.shared.trigger("onboarding_step")
        // Identify Alice with proof before syncing
        NuxieSDK.shared.identify("user_alice", proof: sampleProofAlice)
        try await NuxieSDK.shared.syncForTesting()

        let batches = syncBatches.get()
        // Find the batch containing the pre-login event and the batch containing identify
        let eventBatch = try XCTUnwrap(batches.first { $0.kinds.contains("event") })
        let identifyBatch = try XCTUnwrap(batches.first { $0.kinds.contains("identify") })

        XCTAssertNil(eventBatch.headerProof, "Pre-login anonymous batch must not attach Alice's proof header")
        XCTAssertEqual(identifyBatch.headerProof, sampleProofAlice)
        XCTAssertEqual(identifyBatch.identifyProof, sampleProofAlice)
    }

    // MARK: - 3. Public `sdk_public_read` Accessors & Frame-0 Hydration

    func testPublishedCustomDataAccessorsFilteringAndFrameZeroPersistence() async throws {
        let publishedJSON = """
        {
            "tag": "pub_custom_v1",
            "experiences": [],
            "counted_events": [],
            "sdk_custom_data": {
                "definitions": [
                    {
                        "id": "def_pub_banner",
                        "kind": "metaobject",
                        "targetEntityKind": null,
                        "namespace": "marketing",
                        "handle": "banner",
                        "schemaVersion": 1,
                        "fieldsSchema": [
                            { "key": "headline_text", "label": "Headline", "required": true, "indexed": false, "type": { "kind": "scalar", "scalar": "string" } }
                        ],
                        "accessPolicy": "sdk_public_read"
                    },
                    {
                        "id": "def_pub_faq",
                        "kind": "metaobject",
                        "targetEntityKind": null,
                        "namespace": "support",
                        "handle": "faq",
                        "schemaVersion": 1,
                        "fieldsSchema": [
                            { "key": "question_body", "label": "Question", "required": true, "indexed": false, "type": { "kind": "scalar", "scalar": "string" } }
                        ],
                        "accessPolicy": "sdk_public_read"
                    },
                    {
                        "id": "def_cust_prefs",
                        "kind": "metafield",
                        "targetEntityKind": "customer",
                        "namespace": "prefs",
                        "handle": "theme",
                        "schemaVersion": 1,
                        "fieldsSchema": [
                            { "key": "theme_name", "label": "Theme", "required": true, "indexed": false, "type": { "kind": "scalar", "scalar": "string" } }
                        ],
                        "accessPolicy": "sdk_customer_read"
                    }
                ],
                "publicRecords": [
                    {
                        "id": "rec_banner_1",
                        "definitionId": "def_pub_banner",
                        "definitionSchemaVersion": 1,
                        "namespace": "marketing",
                        "handle": "banner",
                        "recordKind": "metaobject",
                        "targetEntityKind": null,
                        "targetEntityId": null,
                        "recordHandle": "launch_promo",
                        "values": { "headline_text": "Welcome" },
                        "revision": 1
                    },
                    {
                        "id": "rec_faq_1",
                        "definitionId": "def_pub_faq",
                        "definitionSchemaVersion": 1,
                        "namespace": "support",
                        "handle": "faq",
                        "recordKind": "metaobject",
                        "targetEntityKind": null,
                        "targetEntityId": null,
                        "recordHandle": "billing_help",
                        "values": { "question_body": "How do I upgrade?" },
                        "revision": 1
                    }
                ]
            }
        }
        """

        CustomDataMockURLProtocol.setHandler { request in
            let body = """
            {
                "taken": 0,
                "now": "2026-12-27T00:00:00Z",
                "id": "$anon_1",
                "heard": null,
                "revision": 1,
                "published": \(publishedJSON),
                "records": [],
                "answers": {}
            }
            """
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
        }

        let config = makeSDKConfig()
        try NuxieSDK.shared.setup(with: config)
        XCTAssertNil(NuxieSDK.shared.getPublishedCustomData())
        XCTAssertEqual(NuxieSDK.shared.getPublicCustomRecords(), [])
        XCTAssertEqual(NuxieSDK.shared.getPublishedCustomTypeDefinitions(), [])

        try await NuxieSDK.shared.syncForTesting()

        let cached = try XCTUnwrap(NuxieSDK.shared.getPublishedCustomData())
        XCTAssertEqual(cached.definitions.count, 3)
        XCTAssertEqual(cached.publicRecords.count, 2)

        // Filter records by namespace, (namespace, handle), and definitionId
        XCTAssertEqual(
            NuxieSDK.shared.getPublicCustomRecords(filter: SdkCustomDataFilter(namespace: "marketing")).map(\.id),
            ["rec_banner_1"]
        )
        XCTAssertEqual(
            NuxieSDK.shared.getPublicCustomRecords(filter: SdkCustomDataFilter(namespace: "support", handle: "faq")).map(\.id),
            ["rec_faq_1"]
        )
        XCTAssertEqual(
            NuxieSDK.shared.getPublicCustomRecords(filter: SdkCustomDataFilter(definitionId: "def_pub_banner")).map(\.id),
            ["rec_banner_1"]
        )
        XCTAssertEqual(
            NuxieSDK.shared.getPublishedCustomTypeDefinitions(filter: SdkCustomDataFilter(namespace: "prefs", handle: "theme")).map(\.id),
            ["def_cust_prefs"]
        )

        // Relaunch against the same storage path -> Frame-0 hydration restores cached sdk_custom_data with 0 network calls!
        await NuxieSDK.shared.shutdown()
        CustomDataMockURLProtocol.setHandler { _ in
            XCTFail("Frame-0 hydration must not hit the network")
            throw URLError(.cannotConnectToHost)
        }
        try NuxieSDK.shared.setup(with: config)
        XCTAssertEqual(NuxieSDK.shared.getPublishedCustomData(), cached)
        XCTAssertEqual(NuxieSDK.shared.getPublicCustomRecords().map(\.id), ["rec_banner_1", "rec_faq_1"])
    }

    func testFetchPublishedDecodesSdkCustomDataAndUpdatesCoordinatorCache() async throws {
        let publishedJSON = """
        {
            "tag": "pub_edge_v1",
            "format_version": 2,
            "experiences": [],
            "counted_events": [],
            "sdk_custom_data": {
                "definitions": [
                    {
                        "id": "def_pub_cfg",
                        "kind": "metafield",
                        "targetEntityKind": "app",
                        "namespace": "config",
                        "handle": "feature_copy",
                        "schemaVersion": 1,
                        "fieldsSchema": [
                            { "key": "cta_text", "label": "CTA", "required": true, "indexed": false, "type": { "kind": "scalar", "scalar": "string" } }
                        ],
                        "accessPolicy": "sdk_public_read"
                    }
                ],
                "publicRecords": [
                    {
                        "id": "rec_cfg_1",
                        "definitionId": "def_pub_cfg",
                        "definitionSchemaVersion": 1,
                        "namespace": "config",
                        "handle": "feature_copy",
                        "recordKind": "metafield",
                        "targetEntityKind": "app",
                        "targetEntityId": "app_123",
                        "recordHandle": null,
                        "values": { "cta_text": "Start Free Trial" },
                        "revision": 4
                    }
                ]
            }
        }
        """

        CustomDataMockURLProtocol.setHandler { request in
            XCTAssertEqual(request.url?.path, "/v1/published")
            XCTAssertNil(request.value(forHTTPHeaderField: "X-Nuxie-Identity-Proof"))
            return (
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["ETag": "\"pub_edge_v1\""])!,
                Data(publishedJSON.utf8)
            )
        }

        let activeProof = sampleProofAlice
        let api = NuxieSyncApi(
            apiKey: "pk_test_pub",
            baseURL: SyncEndpoints.staging,
            urlSession: session,
            identityProofProvider: { activeProof }
        )
        let dbURL = tempDir.appendingPathComponent("pub-sync.db")
        let store = try SyncStore(databaseURL: dbURL)
        let latestCustomData = LockedBox<SdkPublicCustomData?>(nil)
        let coordinator = SyncCoordinator(
            api: api,
            store: store,
            onPublishedCustomDataChanged: { latestCustomData.set($0) }
        )

        let fetched = try await coordinator.fetchPublished()
        let customData = try XCTUnwrap(fetched?.sdkCustomData)
        XCTAssertEqual(customData.definitions.map(\.id), ["def_pub_cfg"])
        XCTAssertEqual(customData.publicRecords.map(\.id), ["rec_cfg_1"])
        XCTAssertEqual(customData.publicRecords.first?.values["cta_text"], .string("Start Free Trial"))
        XCTAssertEqual(latestCustomData.get(), customData)
        await store.close()
    }

    // MARK: - 4. `fetchCustomData`: Validation, Pre-Flight Sync, Error Mapping & Cross-User Race Protection

    func testFetchCustomDataRejectsInvalidClientFiltersWithoutNetworkCall() async throws {
        CustomDataMockURLProtocol.setHandler { _ in
            XCTFail("Invalid filter must fail closed client-side without issuing HTTP request")
            throw URLError(.badURL)
        }
        try NuxieSDK.shared.setup(with: makeSDKConfig())

        // handle without namespace
        do {
            _ = try await NuxieSDK.shared.fetchCustomData(filter: SdkCustomDataFilter(handle: "saved_theme"))
            XCTFail("Expected badRequest for handle without namespace")
        } catch let error as SdkCustomDataError {
            XCTAssertEqual(error, .badRequest(message: "handle requires namespace"))
        }

        // empty definitionId
        do {
            _ = try await NuxieSDK.shared.fetchCustomData(filter: SdkCustomDataFilter(definitionId: "   "))
            XCTFail("Expected badRequest for empty definitionId")
        } catch let error as SdkCustomDataError {
            XCTAssertEqual(error, .badRequest(message: "definition_id must not be empty"))
        }

        // NUL byte in namespace
        do {
            _ = try await NuxieSDK.shared.fetchCustomData(filter: SdkCustomDataFilter(namespace: "prefs\0bad"))
            XCTFail("Expected badRequest for NUL character")
        } catch let error as SdkCustomDataError {
            XCTAssertEqual(error, .badRequest(message: "namespace holds a NUL character"))
        }
    }

    func testFetchCustomDataMapsEveryServerHTTPErrorCode() async throws {
        let euHome = URL(string: "https://eu.sdk.nuxie.dev")!
        let nextCustomDataResponse = LockedBox<(status: Int, headers: [String: String]?, body: String)>(
            (200, nil, #"{"customerId":"cust_alice","definitions":[],"records":[]}"#)
        )
        let customDataHosts = LockedBox<[String]>([])

        CustomDataMockURLProtocol.setHandler { request in
            let path = request.url?.path ?? ""
            if path == "/v1/sync" {
                let rawBody = Self.readBody(request)
                let bodyObj = (try? JSONSerialization.jsonObject(with: rawBody) as? [String: Any]) ?? [:]
                let items = (bodyObj["items"] as? [[String: Any]]) ?? []
                let taken = (items.last?["n"] as? NSNumber)?.int64Value ?? 0
                let respJSON = """
                {"taken":\(taken),"now":"2026-12-27T00:00:00Z","id":"user_alice","heard":null,"revision":1,"records":[],"answers":{}}
                """
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(respJSON.utf8))
            }
            if path == "/v1/custom-data" {
                XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
                if let host = request.url?.host {
                    customDataHosts.mutate { $0.append(host) }
                }
                let next = nextCustomDataResponse.get()
                return (
                    HTTPURLResponse(url: request.url!, statusCode: next.status, httpVersion: nil, headerFields: next.headers)!,
                    Data(next.body.utf8)
                )
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        try NuxieSDK.shared.setup(with: makeSDKConfig())
        NuxieSDK.shared.identify("user_alice", proof: sampleProofAlice)
        try await NuxieSDK.shared.syncForTesting()

        // 400 Bad Request
        nextCustomDataResponse.set((400, nil, #"{"error":"handle requires namespace"}"#))
        do {
            _ = try await NuxieSDK.shared.fetchCustomData()
            XCTFail("Expected badRequest")
        } catch let err as SdkCustomDataError {
            XCTAssertEqual(err, .badRequest(message: "handle requires namespace"))
        }

        // 401 signed_in_customer_required
        nextCustomDataResponse.set((401, nil, #"{"error":"signed_in_customer_required"}"#))
        do {
            _ = try await NuxieSDK.shared.fetchCustomData()
            XCTFail("Expected signedInCustomerRequired")
        } catch let err as SdkCustomDataError {
            XCTAssertEqual(err, .signedInCustomerRequired)
        }

        // 401 identity_proof_required
        nextCustomDataResponse.set((401, nil, #"{"error":"identity_proof_required"}"#))
        do {
            _ = try await NuxieSDK.shared.fetchCustomData()
            XCTFail("Expected identityProofRequired")
        } catch let err as SdkCustomDataError {
            XCTAssertEqual(err, .identityProofRequired)
        }

        // 401 invalid_identity_proof
        nextCustomDataResponse.set((401, nil, #"{"error":"invalid_identity_proof"}"#))
        do {
            _ = try await NuxieSDK.shared.fetchCustomData()
            XCTFail("Expected invalidIdentityProof")
        } catch let err as SdkCustomDataError {
            XCTAssertEqual(err, .invalidIdentityProof)
        }

        // 403 sdk_custom_record_access_denied
        nextCustomDataResponse.set((403, nil, #"{"error":"sdk_custom_record_access_denied"}"#))
        do {
            _ = try await NuxieSDK.shared.fetchCustomData(filter: SdkCustomDataFilter(namespace: "marketing", handle: "banner"))
            XCTFail("Expected accessDenied")
        } catch let err as SdkCustomDataError {
            XCTAssertEqual(err, .accessDenied)
        }

        // 503 draft_snapshot_sdk_custom_data_unavailable + Retry-After: 2
        nextCustomDataResponse.set((503, ["Retry-After": "2"], #"{"error":"draft_snapshot_sdk_custom_data_unavailable"}"#))
        do {
            _ = try await NuxieSDK.shared.fetchCustomData()
            XCTFail("Expected draftSnapshotUnavailable")
        } catch let err as SdkCustomDataError {
            XCTAssertEqual(err, .draftSnapshotUnavailable(retryAfter: 2))
        }

        // 500 Internal Server Error -> httpError
        nextCustomDataResponse.set((500, nil, #"{"error":"draft_snapshot_sdk_custom_data_invalid"}"#))
        do {
            _ = try await NuxieSDK.shared.fetchCustomData()
            XCTFail("Expected httpError(500)")
        } catch let err as SdkCustomDataError {
            XCTAssertEqual(err, .httpError(statusCode: 500, message: "draft_snapshot_sdk_custom_data_invalid"))
        }

        // 421 Moved -> persists home and retries against new home; if still 421, surfaces regionMoved(region:home:)
        customDataHosts.set([])
        nextCustomDataResponse.set((421, nil, #"{"error":"moved","region":2,"home":"https://eu.sdk.nuxie.dev"}"#))
        do {
            _ = try await NuxieSDK.shared.fetchCustomData()
            XCTFail("Expected regionMoved")
        } catch let err as SdkCustomDataError {
            XCTAssertEqual(err, .regionMoved(region: 2, home: euHome))
        }
        XCTAssertEqual(customDataHosts.get(), ["sdk.nuxie.dev", "eu.sdk.nuxie.dev"])

        // Subsequent fetch automatically uses the persisted EU home host!
        customDataHosts.set([])
        nextCustomDataResponse.set((200, nil, #"{"customerId":"cust_alice","definitions":[],"records":[]}"#))
        let redirectedOk = try await NuxieSDK.shared.fetchCustomData()
        XCTAssertEqual(redirectedOk.customerId, "cust_alice")
        XCTAssertEqual(customDataHosts.get(), ["eu.sdk.nuxie.dev"])

        // 410 Gone -> installDeleted (and tombstones install)
        nextCustomDataResponse.set((410, nil, #"{"error":"deleted"}"#))
        do {
            _ = try await NuxieSDK.shared.fetchCustomData()
            XCTFail("Expected installDeleted")
        } catch let err as SdkCustomDataError {
            XCTAssertEqual(err, .installDeleted)
        }
    }

    func testFetchCustomDataRejectsInFlightResponseWhenResetOrIdentifyOccurs() async throws {
        let syncStarted = AsyncGate()
        let releaseFirstFetch = AsyncGate()
        let releaseSecondFetch = AsyncGate()
        let fetchCount = LockedBox<Int>(0)

        let mockApi = BlockingCustomDataSyncApi(
            onFetchCustomData: {
                let n = fetchCount.mutate { value -> Int in
                    value += 1
                    return value
                }
                if n == 1 {
                    await syncStarted.signal()
                    await releaseFirstFetch.wait()
                } else {
                    await syncStarted.signal()
                    await releaseSecondFetch.wait()
                }
                return SdkCustomerCustomData(
                    customerId: "cust_alice",
                    definitions: [],
                    records: []
                )
            }
        )

        var overrides = NuxieCoreOverrides()
        overrides.api = mockApi
        try NuxieSDK.shared.setup(with: makeSDKConfig(), overrides: overrides)
        NuxieSDK.shared.identify("user_alice", proof: sampleProofAlice)
        try await NuxieSDK.shared.syncForTesting()

        // Race 1: reset() occurs while fetchCustomData() is in flight
        let fetch1 = Task {
            try await NuxieSDK.shared.fetchCustomData()
        }
        await syncStarted.wait()
        await NuxieSDK.shared.reset()
        await releaseFirstFetch.signal()

        do {
            _ = try await fetch1.value
            XCTFail("Expected identityChangedInFlight when reset() happened while in flight")
        } catch let err as SdkCustomDataError {
            XCTAssertEqual(err, .identityChangedInFlight)
        }

        // Race 2: identify(otherUser) occurs while fetchCustomData() is in flight
        await syncStarted.reset()
        NuxieSDK.shared.identify("user_alice", proof: sampleProofAlice)
        try await NuxieSDK.shared.syncForTesting()

        let fetch2 = Task {
            try await NuxieSDK.shared.fetchCustomData()
        }
        await syncStarted.wait()
        NuxieSDK.shared.identify("user_bob", proof: sampleProofBob)
        await releaseSecondFetch.signal()

        do {
            _ = try await fetch2.value
            XCTFail("Expected identityChangedInFlight when identify(otherUser) happened while in flight")
        } catch let err as SdkCustomDataError {
            XCTAssertEqual(err, .identityChangedInFlight)
        }
    }

    func testFetchCustomDataFlushesPendingIdentifyWithOverrideProofBeforeGet() async throws {
        let requestOrder = LockedBox<[String]>([])
        let syncHeaderProof = LockedBox<String?>(nil)
        let syncIdentifyProof = LockedBox<String?>(nil)
        let customDataHeaderProof = LockedBox<String?>(nil)

        CustomDataMockURLProtocol.setHandler { request in
            let path = request.url?.path ?? ""
            requestOrder.mutate { $0.append(path) }
            if path == "/v1/sync" {
                syncHeaderProof.set(request.value(forHTTPHeaderField: "X-Nuxie-Identity-Proof"))
                let bodyObj = (try? JSONSerialization.jsonObject(with: Self.readBody(request)) as? [String: Any]) ?? [:]
                let items = (bodyObj["items"] as? [[String: Any]]) ?? []
                syncIdentifyProof.set(items.first { ($0["kind"] as? String) == "identify" }?["proof"] as? String)
                let taken = (items.last?["n"] as? NSNumber)?.int64Value ?? 0
                let respJSON = """
                {"taken":\(taken),"now":"2026-12-27T00:00:00Z","id":"user_alice","heard":null,"revision":1,"records":[],"answers":{}}
                """
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(respJSON.utf8))
            }
            if path == "/v1/custom-data" {
                customDataHeaderProof.set(request.value(forHTTPHeaderField: "X-Nuxie-Identity-Proof"))
                let respJSON = """
                {"customerId":"cust_alice","definitions":[],"records":[]}
                """
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(respJSON.utf8))
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        try NuxieSDK.shared.setup(with: makeSDKConfig())
        // Identify WITHOUT storing a proof, then pass per-request override proof directly to fetchCustomData()
        NuxieSDK.shared.identify("user_alice")
        let result = try await NuxieSDK.shared.fetchCustomData(proof: sampleProofOverride)

        XCTAssertEqual(result.customerId, "cust_alice")
        XCTAssertEqual(requestOrder.get(), ["/v1/sync", "/v1/custom-data"])
        XCTAssertEqual(syncHeaderProof.get(), sampleProofOverride)
        XCTAssertEqual(syncIdentifyProof.get(), sampleProofOverride)
        XCTAssertEqual(customDataHeaderProof.get(), sampleProofOverride)
        XCTAssertNil(NuxieSDK.shared.identityProof, "Per-request proof override must not overwrite stored identityProof")
    }

    // MARK: - 6. Retroactive Codex Review Regressions

    func testQueuedIdentifiesPreservePerAccountProofsAcrossAccountSwitchesAndPruneOnAck() async throws {
        struct CapturedSyncBatch: Sendable {
            let headerProof: String?
            let identifyId: String?
            let identifyProof: String?
        }

        let capturedBatches = LockedBox<[CapturedSyncBatch]>([])
        let expectedProofsByUser: [String: String] = [
            "user_alice": sampleProofAlice,
            "user_bob": sampleProofBob,
            "user_carol": sampleProofOverride,
            "user_dave": sampleProofBob,
        ]

        CustomDataMockURLProtocol.setHandler { request in
            guard request.url?.path == "/v1/sync" else {
                return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            let headerProof = request.value(forHTTPHeaderField: "X-Nuxie-Identity-Proof")
            let bodyObj = (try? JSONSerialization.jsonObject(with: Self.readBody(request)) as? [String: Any]) ?? [:]
            let items = (bodyObj["items"] as? [[String: Any]]) ?? []
            let identifyItem = items.first { ($0["kind"] as? String) == "identify" }
            let identifyId = identifyItem?["id"] as? String
            let identifyProof = identifyItem?["proof"] as? String
            capturedBatches.mutate {
                $0.append(CapturedSyncBatch(
                    headerProof: headerProof,
                    identifyId: identifyId,
                    identifyProof: identifyProof
                ))
            }

            // Enforce strict server-side identity_verification_mode = required:
            if let identifyId {
                guard let supplied = identifyProof ?? headerProof else {
                    return (
                        HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!,
                        Data(#"{"error":"identity_proof_required"}"#.utf8)
                    )
                }
                guard expectedProofsByUser[identifyId] == supplied else {
                    return (
                        HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!,
                        Data(#"{"error":"invalid_identity_proof"}"#.utf8)
                    )
                }
            }

            let taken = (items.last?["n"] as? NSNumber)?.int64Value ?? 0
            let respId = identifyId ?? (bodyObj["person"] as? [String: Any])?["id"] as? String ?? "anon"
            let respJSON = """
            {"taken":\(taken),"now":"2026-12-27T00:00:00Z","id":"\(respId)","heard":null,"revision":1,"records":[],"answers":{}}
            """
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(respJSON.utf8))
        }

        try NuxieSDK.shared.setup(with: makeSDKConfig())

        // 1. Offline back-to-back account switch: Alice -> Bob before either identify syncs.
        NuxieSDK.shared.identify("user_alice", proof: sampleProofAlice)
        NuxieSDK.shared.identify("user_bob", proof: sampleProofBob)
        XCTAssertEqual(NuxieSDK.shared.getDistinctId(), "user_bob")
        XCTAssertEqual(NuxieSDK.shared.identityProof, sampleProofBob)

        // Both queued identifies must drain cleanly in order without Bob's proof leaking onto Alice's batch.
        try await NuxieSDK.shared.syncForTesting()

        let batches1 = capturedBatches.get()
        XCTAssertEqual(batches1.count, 2)
        XCTAssertEqual(batches1[0].identifyId, "user_alice")
        XCTAssertEqual(batches1[0].identifyProof, sampleProofAlice)
        XCTAssertNil(batches1[0].headerProof, "Bob's active proof must not be attached as header on Alice's queued batch")
        XCTAssertEqual(batches1[1].identifyId, "user_bob")
        XCTAssertEqual(batches1[1].identifyProof, sampleProofBob)
        XCTAssertEqual(batches1[1].headerProof, sampleProofBob)

        // 2. Identify Carol without proof, attach proof via setIdentityProof, then switch to Dave before sync.
        capturedBatches.set([])
        NuxieSDK.shared.identify("user_carol")
        NuxieSDK.shared.setIdentityProof(sampleProofOverride)
        NuxieSDK.shared.identify("user_dave", proof: sampleProofBob)
        try await NuxieSDK.shared.syncForTesting()

        let batches2 = capturedBatches.get()
        XCTAssertEqual(batches2.count, 2)
        XCTAssertEqual(batches2[0].identifyId, "user_carol")
        XCTAssertEqual(batches2[0].identifyProof, sampleProofOverride)
        XCTAssertNil(batches2[0].headerProof)
        XCTAssertEqual(batches2[1].identifyId, "user_dave")
        XCTAssertEqual(batches2[1].identifyProof, sampleProofBob)
        XCTAssertEqual(batches2[1].headerProof, sampleProofBob)

        // Proofs must remain strictly in-memory across the entire sequence.
        try assertProofNotPersistedAnywhere(proof: sampleProofAlice)
        try assertProofNotPersistedAnywhere(proof: sampleProofBob)
        try assertProofNotPersistedAnywhere(proof: sampleProofOverride)
    }

    func testCanonicallyEquivalentUnicodeDistinctIdsAreTreatedAsDistinctCustomers() async throws {
        let nfcId = "caf\u{00E9}" // UTF-8: 63 61 66 c3 a9
        let nfdId = "cafe\u{0301}" // UTF-8: 63 61 66 65 cc 81
        XCTAssertEqual(nfcId, nfdId, "Precondition: Swift String equality aliases NFC and NFD")
        XCTAssertFalse(IdentityService.utf8Equal(nfcId, nfdId))

        // 1. IdentityService unit checks
        let identity = IdentityService(initialDistinctId: "$anon_unicode", currentDistinctId: "$anon_unicode")
        let first = identity.applyIdentify(nfcId, proof: sampleProofAlice)
        XCTAssertTrue(first.changed)
        XCTAssertEqual(identity.identityProof(for: nfcId), sampleProofAlice)
        XCTAssertNil(identity.identityProof(for: nfdId), "NFC proof must not match NFD distinctId")

        let second = identity.applyIdentify(nfdId, proof: nil)
        XCTAssertTrue(second.changed, "Switching NFC -> NFD must trigger an identity change")
        XCTAssertTrue(second.personChanged, "Switching NFC -> NFD must bump personGeneration")
        XCTAssertEqual(second.snapshot.personGeneration, first.snapshot.personGeneration + 1)
        XCTAssertNil(identity.getIdentityProof(), "Switching NFC -> NFD without a proof must clear prior proof")

        // 2. SdkCustomerCustomData defense-in-depth rejects NFC-owned records for an NFD customer
        let def = SdkExposedCustomTypeDefinition(
            id: "def_unicode",
            kind: .metafield,
            targetEntityKind: .customer,
            namespace: "prefs",
            handle: "bio",
            schemaVersion: 1,
            fieldsSchema: [
                SdkCustomFieldDefinition(key: "text", label: "Text", required: true, type: .scalar(.string)),
            ],
            accessPolicy: .sdkCustomerRead
        )
        let nfcOwnedRecord = SdkExposedCustomRecord(
            id: "rec_nfc",
            definitionId: "def_unicode",
            definitionSchemaVersion: 1,
            namespace: "prefs",
            handle: "bio",
            recordKind: .metafield,
            targetEntityKind: .customer,
            targetEntityId: nfcId,
            recordHandle: nil,
            values: ["text": .string("nfc secret")],
            revision: 1
        )
        let customerProjection = SdkCustomerCustomData(
            customerId: nfdId,
            definitions: [def],
            records: [nfcOwnedRecord]
        )
        XCTAssertTrue(customerProjection.records.isEmpty)

        // 3. End-to-end SDK flow: switching NFC -> NFD without a proof must enqueue identify(nfd) without
        //    NFC's proof and fail closed instead of fetching NFC's custom data.
        let seenSyncIdentifyIds = LockedBox<[(id: String, proof: String?, header: String?)]>([])
        let customDataCalls = LockedBox<Int>(0)
        CustomDataMockURLProtocol.setHandler { request in
            let path = request.url?.path ?? ""
            if path == "/v1/sync" {
                let header = request.value(forHTTPHeaderField: "X-Nuxie-Identity-Proof")
                let bodyObj = (try? JSONSerialization.jsonObject(with: Self.readBody(request)) as? [String: Any]) ?? [:]
                let items = (bodyObj["items"] as? [[String: Any]]) ?? []
                if let item = items.first(where: { ($0["kind"] as? String) == "identify" }),
                   let id = item["id"] as? String {
                    let proof = item["proof"] as? String
                    seenSyncIdentifyIds.mutate { $0.append((id, proof, header)) }
                    if !IdentityService.utf8Equal(id, nfcId) && (proof == nil && header == nil) {
                        return (
                            HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!,
                            Data(#"{"error":"identity_proof_required"}"#.utf8)
                        )
                    }
                    let taken = (items.last?["n"] as? NSNumber)?.int64Value ?? 0
                    let respJSON = """
                    {"taken":\(taken),"now":"2026-12-27T00:00:00Z","id":"\(id)","heard":null,"revision":1,"records":[],"answers":{}}
                    """
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(respJSON.utf8))
                }
                let respJSON = """
                {"taken":0,"now":"2026-12-27T00:00:00Z","id":"\(nfcId)","heard":null,"revision":1,"records":[],"answers":{}}
                """
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(respJSON.utf8))
            }
            if path == "/v1/custom-data" {
                customDataCalls.mutate { $0 += 1 }
                return (
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                    Data(#"{"customerId":"cust_nfc","definitions":[],"records":[]}"#.utf8)
                )
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        try NuxieSDK.shared.setup(with: makeSDKConfig())
        NuxieSDK.shared.identify(nfcId, proof: sampleProofAlice)
        try await NuxieSDK.shared.syncForTesting()

        NuxieSDK.shared.identify(nfdId)
        XCTAssertNil(NuxieSDK.shared.identityProof)

        do {
            _ = try await NuxieSDK.shared.fetchCustomData()
            XCTFail("Expected identityProofRequired after switching from NFC to NFD without a proof")
        } catch let err as SdkCustomDataError {
            XCTAssertEqual(err, .identityProofRequired)
        }
        XCTAssertEqual(customDataCalls.get(), 0, "GET /v1/custom-data must not execute when NFD identify was rejected")
        let identifies = seenSyncIdentifyIds.get()
        XCTAssertEqual(identifies.count, 2)
        XCTAssertTrue(IdentityService.utf8Equal(identifies[0].id, nfcId))
        XCTAssertEqual(identifies[0].proof, sampleProofAlice)
        XCTAssertTrue(IdentityService.utf8Equal(identifies[1].id, nfdId))
        XCTAssertNil(identifies[1].proof)
        XCTAssertNil(identifies[1].header)

        // 4. In-flight NFC -> NFD switch during GET /v1/custom-data aborts with identityChangedInFlight
        await NuxieSDK.shared.shutdown()
        let getStarted = AsyncGate()
        let allowGetFinish = AsyncGate()
        let blockingApi = BlockingCustomDataSyncApi {
            await getStarted.signal()
            await allowGetFinish.wait()
            return SdkCustomerCustomData(customerId: "cust_nfc", definitions: [], records: [])
        }
        var overrides = NuxieCoreOverrides()
        overrides.api = blockingApi
        try NuxieSDK.shared.setup(with: makeSDKConfig(), overrides: overrides)
        NuxieSDK.shared.identify(nfcId, proof: sampleProofAlice)
        try await NuxieSDK.shared.syncForTesting()

        let inFlightFetch = Task { try await NuxieSDK.shared.fetchCustomData() }
        await getStarted.wait()
        NuxieSDK.shared.identify(nfdId, proof: sampleProofBob)
        await allowGetFinish.signal()

        do {
            _ = try await inFlightFetch.value
            XCTFail("Expected identityChangedInFlight when NFC switched to NFD while GET was in flight")
        } catch let err as SdkCustomDataError {
            XCTAssertEqual(err, .identityChangedInFlight)
        }
    }

    func testCustomDataProofOverrideIsIsolatedFromConcurrentWaitAndCustomDataRequests() async throws {
        let store = try SyncStore(
            databaseURL: tempDir.appendingPathComponent("override-isolation-sync.db"),
            initialDistinctId: "$anon_iso"
        )
        let identity = IdentityService(initialDistinctId: "$anon_iso", currentDistinctId: "$anon_iso")

        let firstWaitEntered = AsyncGate()
        let allowFirstWaitFinish = AsyncGate()
        let secondWaitObservedGate = AsyncGate()
        let secondWaitObservedProof = LockedBox<IdentityProofHeader?>(nil)
        let waitCallCount = LockedBox<Int>(0)
        let round2Started = AsyncGate()
        let allowRound2Finish = AsyncGate()
        let customDataProofs = LockedBox<[IdentityProofHeader]>([])

        let api = ConcurrentOverrideIsolationSyncApi(
            onSync: { roundIndex, request, headerProof in
                let taken = request.items.last?.n ?? 0
                if roundIndex == 1 {
                    // Initial foreground bootstrap sync while anonymous.
                    return SyncResponse(
                        taken: taken,
                        now: Date(),
                        id: "$anon_iso",
                        heard: Date(),
                        revision: 1,
                        records: [],
                        answers: [:]
                    )
                }
                if roundIndex == 2 {
                    XCTAssertEqual(headerProof, .proof(self.sampleProofOverride))
                    if case .identify(let id, let proof) = request.items.first?.payload {
                        XCTAssertEqual(id, "user_alice")
                        XCTAssertEqual(proof, self.sampleProofOverride)
                    } else {
                        XCTFail("Expected identify(user_alice) batch")
                    }
                    return SyncResponse(
                        taken: taken,
                        now: Date(),
                        id: "user_alice",
                        heard: Date(),
                        revision: 10,
                        records: [],
                        answers: [:]
                    )
                }
                // Round 3 drains the trailing set item while Request A holds its local override.
                XCTAssertEqual(headerProof, .proof(self.sampleProofOverride))
                await round2Started.signal()
                await allowRound2Finish.wait()
                return SyncResponse(
                    taken: taken,
                    now: Date(),
                    id: "user_alice",
                    heard: Date(),
                    revision: 11,
                    records: [],
                    answers: [:]
                )
            },
            onWait: { headerProof in
                let call = waitCallCount.mutate { count -> Int in
                    count += 1
                    return count
                }
                if call == 1 {
                    await firstWaitEntered.signal()
                    await allowFirstWaitFinish.wait()
                    return SyncWaitResponse(changed: false)
                }
                secondWaitObservedProof.set(headerProof)
                await secondWaitObservedGate.signal()
                try await Task.sleep(nanoseconds: 5_000_000_000)
                return SyncWaitResponse(changed: false)
            },
            onFetchCustomData: { headerProof in
                customDataProofs.mutate { $0.append(headerProof) }
                return SdkCustomerCustomData(customerId: "cust_alice", definitions: [], records: [])
            }
        )

        let coordinator = SyncCoordinator(
            api: api,
            store: store,
            configuration: SyncCoordinatorConfiguration(
                heartbeatInterval: 60,
                initialRetryBackoff: 0.05,
                maxRetryBackoff: 0.1,
                maxSyncBatchSize: 1
            ),
            identityProofProvider: { distinctId in
                identity.identityProof(for: distinctId)
            }
        )

        // Establish foreground wait loop so subsequent wait polls run concurrently without requiring an open sync.
        await coordinator.startForeground()
        await firstWaitEntered.wait()

        identity.applyIdentify("user_alice", proof: sampleProofAlice)
        _ = try await coordinator.identify(distinctId: "user_alice")
        _ = try await coordinator.setProperties(set: ["plan": AnyCodable("pro")], expectedDistinctId: "user_alice")

        // Request A runs preflight sync with an explicit per-request override across 2 batches.
        let requestATask = Task {
            try await coordinator.fetchCustomData(proof: sampleProofOverride)
        }
        await round2Started.wait()

        // While Request A is suspended in Round 3 (after identify has been acknowledged),
        // BOTH a concurrent fetchCustomData(proof: nil) AND the next foreground /v1/wait poll
        // must see ONLY Alice's active stored proof (sampleProofAlice), NEVER Request A's override.
        let requestBResult = try await coordinator.fetchCustomData(proof: nil)
        XCTAssertEqual(requestBResult.customerId, "cust_alice")

        await allowFirstWaitFinish.signal()
        await secondWaitObservedGate.wait()
        XCTAssertEqual(
            secondWaitObservedProof.get(),
            .proof(sampleProofAlice),
            "/v1/wait must not observe another request's per-request proof override"
        )

        await allowRound2Finish.signal()
        let requestAResult = try await requestATask.value
        XCTAssertEqual(requestAResult.customerId, "cust_alice")
        await coordinator.shutdown()
        await store.close()

        let observedCustomDataProofs = customDataProofs.get()
        XCTAssertEqual(observedCustomDataProofs.count, 2)
        XCTAssertEqual(
            observedCustomDataProofs[0],
            .proof(sampleProofAlice),
            "Concurrent fetchCustomData(proof: nil) must use active stored proof, not Request A's override"
        )
        XCTAssertEqual(
            observedCustomDataProofs[1],
            .proof(sampleProofOverride),
            "Request A must still send its own per-request override proof"
        )
    }

    func testLegacyPersistedPublishedCacheWithoutSchemaVersionWithholdsValidatorsOnceAndRefreshesSdkCustomData() async throws {
        let dbURL = tempDir.appendingPathComponent("legacy-upgrade-sync.db")
        let initialStore = try SyncStore(databaseURL: dbURL, initialDistinctId: "$anon_legacy")
        let installId = await initialStore.installState().installId
        await initialStore.close()

        // Inject a legacy pre-#738 state_json directly into SQLite: has published.tag + publishedETag,
        // NO sdk_custom_data, and NO publishedSchemaVersion key.
        let legacyStateJSON = """
        {
            "installId": "\(installId.uuidString)",
            "distinctId": "$anon_legacy",
            "revision": 3,
            "published": {
                "tag": "pub-legacy-tag",
                "experiences": [],
                "counted_events": ["app_opened"],
                "is_from_origin": true
            },
            "records": [],
            "answers": {},
            "answersHave": {},
            "answersOmittedHave": false,
            "answersWereOpen": false,
            "isTombstoned": false,
            "pendingRegionFactsReset": false,
            "publishedETag": "\\"pub-legacy-tag\\"",
            "preserveCachedDisksUntilSync": false
        }
        """
        try Self.writeRawStateJSON(Data(legacyStateJSON.utf8), toDatabaseAt: dbURL)

        // 1. Re-open SyncStore: warm publication stays intact, but legacy validators are withheld.
        let upgradedStore = try SyncStore(databaseURL: dbURL, initialDistinctId: "$anon_legacy")
        XCTAssertEqual(upgradedStore.initialSynchronousState.published?.tag, "pub-legacy-tag")
        XCTAssertEqual(upgradedStore.initialSynchronousState.countedEvents, Set(["app_opened"]))
        XCTAssertNil(upgradedStore.initialSynchronousState.published?.sdkCustomData)
        XCTAssertNil(upgradedStore.initialSynchronousState.publishedTag, "Legacy cache must withhold publishedTag until refreshed")
        XCTAssertNil(upgradedStore.initialSynchronousState.publishedETag, "Legacy cache must clear publishedETag until refreshed")

        // 2. First sync sends `published: nil` and receives full publication with sdk_custom_data.
        let sentPublishedTags = LockedBox<[String?]>([])
        let recoveredCustomData = SdkPublicCustomData(
            definitions: [
                SdkExposedCustomTypeDefinition(
                    id: "def_banner",
                    kind: .metaobject,
                    targetEntityKind: nil,
                    namespace: "marketing",
                    handle: "banner",
                    schemaVersion: 1,
                    fieldsSchema: [
                        SdkCustomFieldDefinition(key: "title", label: "Title", required: true, type: .scalar(.string)),
                    ],
                    accessPolicy: .sdkPublicRead
                ),
            ],
            publicRecords: [
                SdkExposedCustomRecord(
                    id: "rec_banner_1",
                    definitionId: "def_banner",
                    definitionSchemaVersion: 1,
                    namespace: "marketing",
                    handle: "banner",
                    recordKind: .metaobject,
                    targetEntityKind: nil,
                    targetEntityId: nil,
                    recordHandle: "hero",
                    values: ["title": .string("Recovered after upgrade")],
                    revision: 1
                ),
            ]
        )

        let syncApi = LegacyUpgradeSyncApi { request in
            sentPublishedTags.mutate { $0.append(request.published) }
            let returnedPublished: SyncPublished? = (request.published == "pub-legacy-tag")
                ? nil
                : SyncPublished(
                    tag: "pub-legacy-tag",
                    experiences: [],
                    countedEvents: ["app_opened"],
                    sdkCustomData: recoveredCustomData,
                    isFromOrigin: true
                )
            return SyncResponse(
                taken: request.items.last?.n ?? 0,
                now: Date(),
                id: "$anon_legacy",
                heard: Date(),
                revision: 3,
                records: [],
                answers: [:],
                published: returnedPublished
            )
        }

        let coordinator = SyncCoordinator(api: syncApi, store: upgradedStore)
        let afterFirstSync = try await coordinator.sync(open: false)
        XCTAssertEqual(afterFirstSync.publishedTag, "pub-legacy-tag")
        XCTAssertEqual(afterFirstSync.published?.sdkCustomData, recoveredCustomData)

        // Second sync now sends the upgraded validator normally.
        _ = try await coordinator.sync(open: false)
        XCTAssertEqual(sentPublishedTags.get(), [nil, "pub-legacy-tag"])
        await coordinator.shutdown()
        await upgradedStore.close()

        // 3. Relaunch from disk preserves versioned validator AND recovered sdk_custom_data.
        let relaunchedStore = try SyncStore(databaseURL: dbURL, initialDistinctId: "$anon_legacy")
        XCTAssertEqual(relaunchedStore.initialSynchronousState.publishedTag, "pub-legacy-tag")
        XCTAssertEqual(relaunchedStore.initialSynchronousState.published?.sdkCustomData, recoveredCustomData)
        await relaunchedStore.close()

        // 4. Genuine empty sdk_custom_data on a new SDK persists schema version 1 and retains its tag across restarts.
        let emptyDbURL = tempDir.appendingPathComponent("empty-v1-sync.db")
        let emptyStore = try SyncStore(databaseURL: emptyDbURL, initialDistinctId: "$anon_empty")
        let emptyInstallId = await emptyStore.installState().installId
        _ = try await emptyStore.applyPublished(
            SyncPublished(tag: "pub-genuinely-empty", experiences: [], countedEvents: [], sdkCustomData: nil),
            etag: "\"pub-genuinely-empty\"",
            installId: emptyInstallId
        )
        await emptyStore.close()

        let emptyReopened = try SyncStore(databaseURL: emptyDbURL, initialDistinctId: "$anon_empty")
        XCTAssertEqual(emptyReopened.initialSynchronousState.publishedTag, "pub-genuinely-empty")
        XCTAssertNil(emptyReopened.initialSynchronousState.published?.sdkCustomData)
        await emptyReopened.close()
    }

    func testIncompleteCatalogEdgeFallbackDoesNotCarryOverRemovedSdkPublicCustomData() async throws {
        let signingKey = Curve25519.Signing.PrivateKey()
        let keyId = "test-edge-fallback-key"
        let trustRoot = try XCTUnwrap(
            PrimerPinnedPublicKey(
                keyId: keyId,
                publicKeyString: signingKey.publicKey.rawRepresentation.base64EncodedString()
            )
        )
        let validEntry = try Self.makeSignedExperience(
            experienceId: "exp_keep",
            versionId: "ver_1",
            keyId: keyId,
            signingKey: signingKey
        )
        let tamperedEntry = try Self.makeSignedExperience(
            experienceId: "exp_drop",
            versionId: "ver_1",
            keyId: keyId,
            signingKey: signingKey,
            tamperManifest: true
        )

        let oldPublicData = SdkPublicCustomData(
            definitions: [
                SdkExposedCustomTypeDefinition(
                    id: "def_old_promo",
                    kind: .metaobject,
                    targetEntityKind: nil,
                    namespace: "marketing",
                    handle: "old_promo",
                    schemaVersion: 1,
                    fieldsSchema: [
                        SdkCustomFieldDefinition(key: "headline", label: "Headline", required: true, type: .scalar(.string)),
                    ],
                    accessPolicy: .sdkPublicRead
                ),
            ],
            publicRecords: [
                SdkExposedCustomRecord(
                    id: "rec_old_promo",
                    definitionId: "def_old_promo",
                    definitionSchemaVersion: 1,
                    namespace: "marketing",
                    handle: "old_promo",
                    recordKind: .metaobject,
                    targetEntityKind: nil,
                    targetEntityId: nil,
                    recordHandle: "promo_1",
                    values: ["headline": .string("Retired Promo")],
                    revision: 1
                ),
            ]
        )

        // 1. Test applyPublishedIfEmpty replacing an incomplete catalog when the newer publication removed sdk_custom_data.
        let dbURL1 = tempDir.appendingPathComponent("edge-removal-if-empty.db")
        let store1 = try SyncStore(
            databaseURL: dbURL1,
            initialDistinctId: "$anon_rm1",
            publicationTrustRoots: [trustRoot]
        )
        let installId1 = await store1.installState().installId

        // Seed incomplete catalog (`hasDroppedEntries == true`) with old public custom data.
        let incompleteSeed = SyncPublished(
            tag: "tag-old",
            experiences: [tamperedEntry],
            countedEvents: ["evt_old"],
            sdkCustomData: oldPublicData
        )
        let seeded1 = try await store1.applyPublished(incompleteSeed, etag: nil, installId: installId1)
        XCTAssertEqual(seeded1.published?.hasDroppedEntries, true)
        XCTAssertEqual(seeded1.published?.sdkCustomData, oldPublicData)

        // Newer Edge publication has valid experience and OMITS sdk_custom_data (last public definition retired).
        let replacement = SyncPublished(
            tag: "tag-new",
            experiences: [validEntry],
            countedEvents: ["evt_new"],
            sdkCustomData: nil
        )
        let (afterIfEmpty, didApply) = try await store1.applyPublishedIfEmpty(
            replacement,
            etag: "\"tag-new\"",
            installId: installId1
        )
        XCTAssertTrue(didApply)
        XCTAssertEqual(afterIfEmpty.published?.tag, "tag-new")
        XCTAssertEqual(Set(afterIfEmpty.published?.countedEvents ?? []), Set(["evt_old", "evt_new"]))
        XCTAssertNil(
            afterIfEmpty.published?.sdkCustomData,
            "applyPublishedIfEmpty must not carry removed sdk_custom_data into a replacement publication"
        )
        await store1.close()

        let reopened1 = try SyncStore(
            databaseURL: dbURL1,
            initialDistinctId: "$anon_rm1",
            publicationTrustRoots: [trustRoot]
        )
        XCTAssertNil(reopened1.initialSynchronousState.published?.sdkCustomData)
        await reopened1.close()

        // 2. Test applyPublished(preserveIncompleteIfEmpty: true) with the same retirement scenario.
        let dbURL2 = tempDir.appendingPathComponent("edge-removal-apply.db")
        let store2 = try SyncStore(
            databaseURL: dbURL2,
            initialDistinctId: "$anon_rm2",
            publicationTrustRoots: [trustRoot]
        )
        let installId2 = await store2.installState().installId
        _ = try await store2.applyPublished(incompleteSeed, etag: nil, installId: installId2)

        let afterApply = try await store2.applyPublished(
            replacement,
            etag: "\"tag-new\"",
            installId: installId2,
            preserveIncompleteIfEmpty: true
        )
        XCTAssertEqual(afterApply.published?.tag, "tag-new")
        XCTAssertEqual(Set(afterApply.published?.countedEvents ?? []), Set(["evt_old", "evt_new"]))
        XCTAssertNil(
            afterApply.published?.sdkCustomData,
            "applyPublished(preserveIncompleteIfEmpty: true) must not carry removed sdk_custom_data into a replacement publication"
        )
        await store2.close()
    }

    func testFeatureServiceByteExactCustomerIsolationAcrossUnicodeCanonicalEquivalents() async throws {
        let nfcId = "caf\u{00E9}" // UTF-8: c3 a9
        let nfdId = "cafe\u{0301}" // UTF-8: 65 cc 81
        XCTAssertEqual(nfcId, nfdId)
        XCTAssertFalse(IdentityService.utf8Equal(nfcId, nfdId))

        let dbURL = tempDir.appendingPathComponent("feature-unicode-sync.db")
        let store = try SyncStore(databaseURL: dbURL, initialDistinctId: "$anon_feat")
        let syncCalls = LockedBox<Int>(0)
        let nfcFacts = SyncFacts(
            revision: 5,
            properties: [:],
            access: [
                "pro": SyncFactAccess(
                    ends: nil,
                    changed: Date(),
                    balance: nil,
                    unlimited: true,
                    stale: nil
                ),
            ]
        )
        let api = LegacyUpgradeSyncApi { request in
            let count = syncCalls.mutate { c -> Int in
                c += 1
                return c
            }
            let taken = request.items.last?.n ?? 0
            if count == 1 {
                return SyncResponse(
                    taken: taken,
                    now: Date(),
                    id: nfcId,
                    heard: Date(),
                    revision: 1,
                    records: [],
                    answers: [:],
                    facts: nfcFacts
                )
            }
            // Second sync simulates offline / denied NFD account with NO pro access.
            return SyncResponse(
                taken: taken,
                now: Date(),
                id: nfdId,
                heard: Date(),
                revision: 2,
                records: [],
                answers: [:],
                facts: SyncFacts(revision: 6, properties: [:], access: [:])
            )
        }
        let coordinator = SyncCoordinator(api: api, store: store)
        let featureInfo = await MainActor.run { FeatureInfo() }
        let featureService = FeatureService(
            syncCoordinator: coordinator,
            featureInfo: featureInfo,
            initialDistinctId: nfcId,
            initialIdentityGeneration: 1
        )

        _ = try await coordinator.identify(distinctId: nfcId)
        _ = try await coordinator.sync(open: false)
        await featureService.start()

        let nfcAccess = try await featureService.hasFeature("pro", refresh: false)
        XCTAssertTrue(nfcAccess.allowed)
        XCTAssertEqual(syncCalls.get(), 1, "NFC customer should hit cached facts without resyncing")
        let nfcProjectedAllowed = await MainActor.run { featureInfo.feature("pro")?.allowed }
        XCTAssertEqual(nfcProjectedAllowed, true)

        // Switch to canonically equivalent NFD customer offline: FeatureService must NOT
        // treat NFC's cached facts as matching NFD or republish NFC's pro entitlement.
        await featureService.handleIdentityChanged(distinctId: nfdId, identityGeneration: 2)
        let (nfdStateAfterSwitch, nfdFeatureAfterSwitch) = await MainActor.run {
            (featureInfo.state, featureInfo.feature("pro"))
        }
        XCTAssertEqual(nfdStateAfterSwitch, .unknown)
        XCTAssertNil(nfdFeatureAfterSwitch, "Switching NFC -> NFD must clear NFC's cached feature entitlements")

        // Cached hasFeature(refresh: false) for NFD must NOT reuse NFC's facts; it must sync.
        _ = try await coordinator.identify(distinctId: nfdId)
        let nfdAccess = try await featureService.hasFeature("pro", refresh: false)
        XCTAssertFalse(nfdAccess.allowed, "NFD customer must never inherit NFC customer's pro entitlement")
        XCTAssertEqual(syncCalls.get(), 2)

        await featureService.stop()
        await coordinator.shutdown()

        // Also verify startup hydration via FeatureService.start() when store holds NFC facts
        // while active identity is NFD does not publish NFC's facts.
        let store2 = try SyncStore(
            databaseURL: tempDir.appendingPathComponent("feature-unicode-start.db"),
            initialDistinctId: "$anon_feat2"
        )
        let api2 = LegacyUpgradeSyncApi { request in
            SyncResponse(
                taken: request.items.last?.n ?? 0,
                now: Date(),
                id: nfcId,
                heard: Date(),
                revision: 1,
                records: [],
                answers: [:],
                facts: nfcFacts
            )
        }
        let coordinator2 = SyncCoordinator(api: api2, store: store2)
        _ = try await coordinator2.sync(open: false)
        let info2 = await MainActor.run { FeatureInfo() }
        let service2 = FeatureService(
            syncCoordinator: coordinator2,
            featureInfo: info2,
            initialDistinctId: nfdId,
            initialIdentityGeneration: 1
        )
        await service2.start()
        let (startState, startPro) = await MainActor.run { (info2.state, info2.feature("pro")) }
        XCTAssertEqual(startState, .unknown)
        XCTAssertNil(startPro, "FeatureService.start() must not project NFC facts onto NFD customer")
        await service2.stop()
        await coordinator2.shutdown()
        await store2.close()
        await store.close()
    }

    func testReturningOfflineCustomerPrefersRefreshedProofAcrossAllQueuedRows() async throws {
        struct CapturedBatch: Sendable {
            let id: String?
            let itemProof: String?
            let headerProof: String?
        }

        let proofAliceExpired = sampleProofAlice
        let proofAliceFresh = sampleProofOverride
        let proofCarol = "v1.1800000240." + String(repeating: "d", count: 64)
        let captured = LockedBox<[CapturedBatch]>([])

        CustomDataMockURLProtocol.setHandler { request in
            guard request.url?.path == "/v1/sync" else {
                return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            let header = request.value(forHTTPHeaderField: "X-Nuxie-Identity-Proof")
            let bodyObj = (try? JSONSerialization.jsonObject(with: Self.readBody(request)) as? [String: Any]) ?? [:]
            let items = (bodyObj["items"] as? [[String: Any]]) ?? []
            let identify = items.first { ($0["kind"] as? String) == "identify" }
            let id = identify?["id"] as? String
            let itemProof = identify?["proof"] as? String
            captured.mutate { $0.append(CapturedBatch(id: id, itemProof: itemProof, headerProof: header)) }

            // Reject expired Alice proof to mirror server-side item-proof verification.
            if id == "user_alice", itemProof != proofAliceFresh {
                return (
                    HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!,
                    Data(#"{"error":"invalid_identity_proof"}"#.utf8)
                )
            }
            if id == "user_bob", itemProof != self.sampleProofBob {
                return (
                    HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!,
                    Data(#"{"error":"invalid_identity_proof"}"#.utf8)
                )
            }
            if id == "user_carol", itemProof != proofCarol {
                return (
                    HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!,
                    Data(#"{"error":"invalid_identity_proof"}"#.utf8)
                )
            }

            let taken = (items.last?["n"] as? NSNumber)?.int64Value ?? 0
            let respJSON = """
            {"taken":\(taken),"now":"2026-12-27T00:00:00Z","id":"\(id ?? "anon")","heard":null,"revision":1,"records":[],"answers":{}}
            """
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(respJSON.utf8))
        }

        try NuxieSDK.shared.setup(with: makeSDKConfig())

        // 1. Alice (expired A1) -> Bob (B1) -> Alice (fresh A2): all Alice rows must use A2.
        NuxieSDK.shared.identify("user_alice", proof: proofAliceExpired)
        NuxieSDK.shared.identify("user_bob", proof: sampleProofBob)
        NuxieSDK.shared.identify("user_alice", proof: proofAliceFresh)
        try await NuxieSDK.shared.syncForTesting()

        let firstRun = captured.get()
        XCTAssertEqual(firstRun.count, 3)
        guard firstRun.count == 3 else { return }
        XCTAssertEqual(firstRun[0].id, "user_alice")
        XCTAssertEqual(firstRun[0].itemProof, proofAliceFresh)
        XCTAssertEqual(firstRun[0].headerProof, proofAliceFresh)
        XCTAssertEqual(firstRun[1].id, "user_bob")
        XCTAssertEqual(firstRun[1].itemProof, sampleProofBob)
        XCTAssertNil(firstRun[1].headerProof)
        XCTAssertEqual(firstRun[2].id, "user_alice")
        XCTAssertEqual(firstRun[2].itemProof, proofAliceFresh)
        XCTAssertEqual(firstRun[2].headerProof, proofAliceFresh)

        // 2. Reset to a fresh anonymous install, then Alice (expired A1) -> Bob (B1) -> Alice (fresh A2) -> Carol (C1):
        //    even after switching away to Carol, Alice's earlier queued rows must keep A2.
        await NuxieSDK.shared.reset()
        captured.set([])
        NuxieSDK.shared.identify("user_alice", proof: proofAliceExpired)
        NuxieSDK.shared.identify("user_bob", proof: sampleProofBob)
        NuxieSDK.shared.identify("user_alice", proof: proofAliceFresh)
        NuxieSDK.shared.identify("user_carol", proof: proofCarol)
        try await NuxieSDK.shared.syncForTesting()

        let secondRun = captured.get()
        XCTAssertEqual(secondRun.count, 4)
        guard secondRun.count == 4 else { return }
        XCTAssertEqual(secondRun[0].id, "user_alice")
        XCTAssertEqual(secondRun[0].itemProof, proofAliceFresh)
        XCTAssertNil(secondRun[0].headerProof)
        XCTAssertEqual(secondRun[1].id, "user_bob")
        XCTAssertEqual(secondRun[1].itemProof, sampleProofBob)
        XCTAssertNil(secondRun[1].headerProof)
        XCTAssertEqual(secondRun[2].id, "user_alice")
        XCTAssertEqual(secondRun[2].itemProof, proofAliceFresh)
        XCTAssertNil(secondRun[2].headerProof)
        XCTAssertEqual(secondRun[3].id, "user_carol")
        XCTAssertEqual(secondRun[3].itemProof, proofCarol)
        XCTAssertEqual(secondRun[3].headerProof, proofCarol)
    }

    func testSetIdentityProofNilSynchronouslyPreventsBackgroundSyncFromSendingRevokedProof() async throws {
        let store = try SyncStore(
            databaseURL: tempDir.appendingPathComponent("sync-revoke-race.db"),
            initialDistinctId: "$anon_revoke"
        )
        let identity = IdentityService(initialDistinctId: "$anon_revoke", currentDistinctId: "$anon_revoke")

        let observedIdentifies = LockedBox<[(id: String, itemProof: String?, headerProof: IdentityProofHeader)]>([])
        let api = ConcurrentOverrideIsolationSyncApi(
            onSync: { _, request, headerProof in
                if case .identify(let id, let itemProof) = request.items.first?.payload {
                    observedIdentifies.mutate { $0.append((id, itemProof, headerProof)) }
                }
                let taken = request.items.last?.n ?? 0
                let targetId = request.items.first?.payload.identityTarget ?? request.person.id
                return SyncResponse(
                    taken: taken,
                    now: Date(),
                    id: targetId,
                    heard: Date(),
                    revision: 1,
                    records: [],
                    answers: [:]
                )
            },
            onWait: { _ in SyncWaitResponse(changed: false) },
            onFetchCustomData: { _ in SdkCustomerCustomData(customerId: "c", definitions: [], records: []) }
        )

        let coordinator = SyncCoordinator(
            api: api,
            store: store,
            identityProofProvider: { distinctId in
                identity.identityProof(for: distinctId)
            },
            sessionProofProvider: { sessionId, distinctId in
                identity.sessionProof(for: sessionId, distinctId: distinctId)
            },
            onReleaseSessionProof: { sessionId in
                identity.releaseSessionProof(sessionId)
            }
        )

        // 1. Identify Alice with proof, queue identify, then synchronously revoke via setIdentityProof(nil)
        //    WITHOUT calling coordinator.updatePendingIdentifyProof (simulating busy facade lane).
        let aliceResult = identity.applyIdentifyWithSession("user_alice", proof: sampleProofAlice)
        _ = try await coordinator.identify(
            distinctId: "user_alice",
            sessionId: aliceResult.sessionId,
            captureActiveProofIfNil: false
        )
        identity.setIdentityProof(nil)

        // Background sync immediately prepares the identify wire request.
        _ = try await coordinator.sync(open: false)

        let firstObserved = observedIdentifies.get()
        XCTAssertEqual(firstObserved.count, 1)
        XCTAssertEqual(firstObserved[0].id, "user_alice")
        XCTAssertNil(firstObserved[0].itemProof, "Synchronously cleared proof must not be sent on queued identify")
        XCTAssertEqual(firstObserved[0].headerProof, .none)

        // 2. Also verify Alice(proofA) -> setIdentityProof(nil) -> Bob(proofB) before sync:
        //    Alice's revoked proof stays nil while Bob's proof is sent.
        observedIdentifies.set([])
        let alice2 = identity.applyIdentifyWithSession("user_alice_2", proof: sampleProofAlice)
        identity.setIdentityProof(nil)
        let bob = identity.applyIdentifyWithSession("user_bob", proof: sampleProofBob)

        _ = try await coordinator.identify(
            distinctId: "user_alice_2",
            sessionId: alice2.sessionId,
            captureActiveProofIfNil: false
        )
        _ = try await coordinator.identify(
            distinctId: "user_bob",
            sessionId: bob.sessionId,
            captureActiveProofIfNil: false
        )
        _ = try await coordinator.sync(open: false)

        let secondObserved = observedIdentifies.get()
        XCTAssertEqual(secondObserved.count, 2)
        XCTAssertEqual(secondObserved[0].id, "user_alice_2")
        XCTAssertNil(secondObserved[0].itemProof)
        XCTAssertEqual(secondObserved[0].headerProof, .none)
        XCTAssertEqual(secondObserved[1].id, "user_bob")
        XCTAssertEqual(secondObserved[1].itemProof, sampleProofBob)
        XCTAssertEqual(secondObserved[1].headerProof, .proof(sampleProofBob))
        let remaining = await coordinator.pendingIdentifyProofCountForTesting
        XCTAssertEqual(remaining, 0)

        await coordinator.shutdown()
        await store.close()
    }

    func testProofAttachedMidFlightToProoflessIdentifyIsPrunedOnAcknowledgement() async throws {
        let store = try SyncStore(
            databaseURL: tempDir.appendingPathComponent("midflight-prune.db"),
            initialDistinctId: "$anon_midflight"
        )
        let syncStarted = AsyncGate()
        let allowSyncFinish = AsyncGate()

        let api = ConcurrentOverrideIsolationSyncApi(
            onSync: { _, request, headerProof in
                XCTAssertEqual(headerProof, .proof(self.sampleProofOverride))
                await syncStarted.signal()
                await allowSyncFinish.wait()
                let taken = request.items.last?.n ?? 0
                return SyncResponse(
                    taken: taken,
                    now: Date(),
                    id: "user_alice",
                    heard: Date(),
                    revision: 1,
                    records: [],
                    answers: [:]
                )
            },
            onWait: { _ in SyncWaitResponse(changed: false) },
            onFetchCustomData: { _ in
                SdkCustomerCustomData(customerId: "cust_alice", definitions: [], records: [])
            }
        )

        let coordinator = SyncCoordinator(api: api, store: store)
        // Queue an initially proofless identify (no entry in pendingIdentifyProofs yet).
        _ = try await coordinator.identify(distinctId: "user_alice", proof: nil, captureActiveProofIfNil: false)
        let countBefore = await coordinator.pendingIdentifyProofCountForTesting
        XCTAssertEqual(countBefore, 0)

        // Start fetchCustomData(proof: override), which sends the proofless identify in flight.
        let fetchTask = Task {
            try await coordinator.fetchCustomData(proof: sampleProofOverride)
        }
        await syncStarted.wait()

        // While the identify request is already in flight with wire_n assigned, attach a proof.
        await coordinator.updatePendingIdentifyProof(for: "user_alice", proof: sampleProofAlice)
        let countMidFlight = await coordinator.pendingIdentifyProofCountForTesting
        XCTAssertEqual(countMidFlight, 1)

        // Once the in-flight sync succeeds and acknowledges the row, the mid-flight proof entry MUST be pruned.
        await allowSyncFinish.signal()
        _ = try await fetchTask.value
        let countAfterAck = await coordinator.pendingIdentifyProofCountForTesting
        XCTAssertEqual(countAfterAck, 0, "Mid-flight attached pending identify proof must be pruned upon acknowledgement")

        await coordinator.shutdown()
        await store.close()
    }

    func testRestoredIdentifyRowHonorsSynchronousRevocationAndReturningCustomerRefresh() async throws {
        // Part 1: Relaunch with an unacknowledged Alice identify row on disk; attach A1 via
        // setIdentityProof, then synchronously revoke A1 and switch to Bob BEFORE any async
        // revocation op runs on SyncCoordinator -> Alice's restored row must NOT send revoked A1.
        let dbURL1 = tempDir.appendingPathComponent("restored-revoke-sync.db")
        let preCrashStore1 = try SyncStore(databaseURL: dbURL1, initialDistinctId: "$anon_restored_1")
        _ = try await preCrashStore1.enqueueSyncItem(.identify(id: "user_alice"))
        await preCrashStore1.close()

        let restoredStore1 = try SyncStore(databaseURL: dbURL1, initialDistinctId: "$anon_restored_1")
        let restoredInstall1 = await restoredStore1.installState()
        let restoredIdentity1 = IdentityService(
            initialDistinctId: restoredInstall1.initialDistinctId,
            currentDistinctId: restoredInstall1.currentDistinctId,
            personGeneration: restoredInstall1.personGeneration
        )
        let observed1 = LockedBox<[(id: String, itemProof: String?, headerProof: IdentityProofHeader)]>([])
        let api1 = ConcurrentOverrideIsolationSyncApi(
            onSync: { _, request, headerProof in
                if case .identify(let id, let itemProof) = request.items.first?.payload {
                    observed1.mutate { $0.append((id, itemProof, headerProof)) }
                }
                let taken = request.items.last?.n ?? 0
                let targetId = request.items.first?.payload.identityTarget ?? request.person.id
                return SyncResponse(taken: taken, now: Date(), id: targetId, heard: Date(), revision: 1, records: [], answers: [:])
            },
            onWait: { _ in SyncWaitResponse(changed: false) },
            onFetchCustomData: { _ in SdkCustomerCustomData(customerId: "c", definitions: [], records: []) }
        )
        let coord1 = SyncCoordinator(
            api: api1,
            store: restoredStore1,
            identityProofProvider: { restoredIdentity1.identityProof(for: $0) },
            sessionProofProvider: { restoredIdentity1.sessionProof(for: $0, distinctId: $1) },
            onReleaseSessionProof: { restoredIdentity1.releaseSessionProof($0) }
        )

        // Bind restored Alice row via setIdentityProof(A1).
        let boundAlice = restoredIdentity1.setIdentityProofWithSession(sampleProofAlice, registerInitialSession: true)
        await coord1.updatePendingIdentifyProof(
            for: boundAlice.distinctId,
            proof: sampleProofAlice,
            sessionId: boundAlice.sessionId
        )
        // Synchronously revoke Alice's proof and switch to Bob WITHOUT running updatePendingIdentifyProof(nil).
        _ = restoredIdentity1.setIdentityProofWithSession(nil, registerInitialSession: true)
        let bob1 = restoredIdentity1.applyIdentifyWithSession("user_bob", proof: sampleProofBob)
        _ = try await coord1.identify(distinctId: "user_bob", sessionId: bob1.sessionId, captureActiveProofIfNil: false)

        _ = try await coord1.sync(open: false)
        let batches1 = observed1.get()
        XCTAssertEqual(batches1.count, 2)
        guard batches1.count == 2 else { return }
        XCTAssertEqual(batches1[0].id, "user_alice")
        XCTAssertNil(batches1[0].itemProof, "Restored Alice row must observe synchronous setIdentityProof(nil) even after switching to Bob")
        XCTAssertEqual(batches1[0].headerProof, .none)
        XCTAssertEqual(batches1[1].id, "user_bob")
        XCTAssertEqual(batches1[1].itemProof, sampleProofBob)
        XCTAssertEqual(batches1[1].headerProof, .proof(sampleProofBob))
        let remaining1 = await coord1.pendingIdentifyProofCountForTesting
        XCTAssertEqual(remaining1, 0)
        await coord1.shutdown()
        await restoredStore1.close()

        // Part 2: Relaunch with an unacknowledged Alice identify row, attach expired A1 via
        // setIdentityProof, then offline Bob(B1) -> Alice(fresh A2) -> Carol(C1).
        // The restored Alice row MUST be refreshed to A2 even while Carol is active.
        let proofCarol = "v1.1800000240." + String(repeating: "d", count: 64)
        let captured2 = LockedBox<[(id: String?, itemProof: String?, headerProof: String?)]>([])

        // Persist an unacknowledged Alice identify before relaunching NuxieSDK.
        let preLaunchConfig = makeSDKConfig()
        try NuxieSDK.shared.setup(with: preLaunchConfig)
        NuxieSDK.shared.identify("user_alice")
        // Ensure the identify facade op persists to sync.db before shutdown (no network sync).
        await NuxieSDK.shared.shutdown()

        CustomDataMockURLProtocol.setHandler { request in
            guard request.url?.path == "/v1/sync" else {
                return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            let header = request.value(forHTTPHeaderField: "X-Nuxie-Identity-Proof")
            let bodyObj = (try? JSONSerialization.jsonObject(with: Self.readBody(request)) as? [String: Any]) ?? [:]
            let items = (bodyObj["items"] as? [[String: Any]]) ?? []
            let identify = items.first { ($0["kind"] as? String) == "identify" }
            let id = identify?["id"] as? String
            let itemProof = identify?["proof"] as? String
            captured2.mutate { $0.append((id, itemProof, header)) }

            if id == "user_alice", itemProof != self.sampleProofOverride {
                return (
                    HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!,
                    Data(#"{"error":"invalid_identity_proof"}"#.utf8)
                )
            }
            let taken = (items.last?["n"] as? NSNumber)?.int64Value ?? 0
            let respJSON = """
            {"taken":\(taken),"now":"2026-12-27T00:00:00Z","id":"\(id ?? "anon")","heard":null,"revision":1,"records":[],"answers":{}}
            """
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(respJSON.utf8))
        }

        // Relaunch SDK against the same tempDir containing the unacknowledged Alice row.
        try NuxieSDK.shared.setup(with: makeSDKConfig())
        NuxieSDK.shared.setIdentityProof(sampleProofAlice) // expired A1 on restored Alice row
        NuxieSDK.shared.identify("user_bob", proof: sampleProofBob)
        NuxieSDK.shared.identify("user_alice", proof: sampleProofOverride) // fresh A2
        NuxieSDK.shared.identify("user_carol", proof: proofCarol)

        try await NuxieSDK.shared.syncForTesting()
        let batches2 = captured2.get()
        XCTAssertEqual(batches2.count, 4)
        guard batches2.count == 4 else { return }
        XCTAssertEqual(batches2[0].id, "user_alice")
        XCTAssertEqual(batches2[0].itemProof, sampleProofOverride, "Restored Alice row must be refreshed to A2")
        XCTAssertNil(batches2[0].headerProof)
        XCTAssertEqual(batches2[1].id, "user_bob")
        XCTAssertEqual(batches2[1].itemProof, sampleProofBob)
        XCTAssertEqual(batches2[2].id, "user_alice")
        XCTAssertEqual(batches2[2].itemProof, sampleProofOverride)
        XCTAssertEqual(batches2[3].id, "user_carol")
        XCTAssertEqual(batches2[3].itemProof, proofCarol)
        XCTAssertEqual(batches2[3].headerProof, proofCarol)
    }

    // MARK: - Helpers

    private static func makeSignedExperience(
        experienceId: String,
        versionId: String,
        keyId: String,
        signingKey: Curve25519.Signing.PrivateKey,
        tamperManifest: Bool = false
    ) throws -> SyncPublishedExperience {
        let planHash = String(repeating: "d", count: 64)
        let manifestBytes = Data(
            "{\"assets\":[],\"experienceId\":\"\(experienceId)\",\"experienceVersionId\":\"\(versionId)\",\"plan\":{\"key\":\"nux/plan.bin\",\"sha256\":\"\(planHash)\",\"sizeBytes\":32},\"schema\":\"nuxie.nux-publication.v1\"}".utf8
        )
        let payload = PrimerBundleSignatureVerifier.buildSigningPayload(manifestBytes: manifestBytes)
        let sig = try signingKey.signature(for: payload)
        var wireManifest = manifestBytes
        if tamperManifest {
            wireManifest[0] ^= 0x01
        }
        return SyncPublishedExperience(
            experience: experienceId,
            version: versionId,
            manifestBytesBase64: wireManifest.base64EncodedString(),
            signature: PrimerSignatureEnvelope(
                manifestSha256: PrimerBundleSignatureVerifier.sha256Hex(manifestBytes),
                signatures: [
                    PrimerSignatureEntry(
                        keyId: keyId,
                        signedAt: "2026-12-27T00:00:00Z",
                        signature: sig.base64EncodedString()
                    ),
                ]
            )
        )
    }

    private static func writeRawStateJSON(_ data: Data, toDatabaseAt url: URL) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        XCTAssertEqual(
            sqlite3_prepare_v2(db, "UPDATE install_meta SET state_json = ? WHERE id = 1;", -1, &stmt, nil),
            SQLITE_OK
        )
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        data.withUnsafeBytes { raw in
            _ = sqlite3_bind_blob(stmt, 1, raw.baseAddress, Int32(raw.count), transient)
        }
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
    }

    private func makeSDKConfig(apiKey: String = "pk_test_custom_data") -> NuxieConfiguration {
        let config = NuxieConfiguration(apiKey: apiKey)
        config.environment = .development
        config.experiencesEnabled = false
        config.testingOverrides.apiEndpoint = SyncEndpoints.staging
        config.testingOverrides.urlSession = session
        config.testingOverrides.customStoragePath = tempDir
        config.testingOverrides.suppressBackgroundWork = true
        return config
    }

    private func assertProofNotPersistedAnywhere(proof: String) throws {
        let needle = Data(proof.utf8)
        let enumerator = FileManager.default.enumerator(at: tempDir, includingPropertiesForKeys: [.isRegularFileKey])
        while let fileURL = enumerator?.nextObject() as? URL {
            let values = try fileURL.resourceValues(forKeys: [.isRegularFileKey])
            guard values.isRegularFile == true else { continue }
            let contents = try Data(contentsOf: fileURL)
            XCTAssertNil(
                contents.range(of: needle),
                "Identity proof must NEVER be persisted to disk file \(fileURL.lastPathComponent)"
            )
        }
        let defaultsDump = String(describing: UserDefaults.standard.dictionaryRepresentation())
        XCTAssertFalse(
            defaultsDump.contains(proof),
            "Identity proof must NEVER be persisted to UserDefaults"
        )
    }

    private static func readBody(_ request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count > 0 { data.append(buffer, count: count) } else { break }
        }
        return data
    }
}

// MARK: - Test Support Helpers

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T

    init(_ value: T) {
        self.value = value
    }

    func get() -> T {
        lock.withLock { value }
    }

    func set(_ newValue: T) {
        lock.withLock { value = newValue }
    }

    @discardableResult
    func mutate<R>(_ body: (inout T) -> R) -> R {
        lock.withLock { body(&value) }
    }
}

private actor AsyncGate {
    private var signaled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        signaled = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }

    func wait() async {
        if signaled { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func reset() {
        signaled = false
    }
}

private actor BlockingCustomDataSyncApi: NuxieSyncApiProtocol {
    nonisolated let apiKey = "pk_test_blocking"
    nonisolated let baseURL = SyncEndpoints.staging

    private let onFetchCustomData: @Sendable () async throws -> SdkCustomerCustomData

    init(onFetchCustomData: @escaping @Sendable () async throws -> SdkCustomerCustomData) {
        self.onFetchCustomData = onFetchCustomData
    }

    func sync(_ request: SyncRequest, baseURL: URL?) async throws -> SyncResponse {
        let targetId = request.items.first?.payload.identityTarget ?? request.person.id
        return SyncResponse(
            taken: request.items.last?.n ?? 0,
            now: Date(),
            id: targetId,
            heard: Date(),
            revision: 1,
            records: [],
            answers: [:]
        )
    }

    func purchase(_ request: SyncPurchaseRequest, baseURL: URL?) async throws -> SyncPurchaseResponse {
        SyncPurchaseResponse(now: Date())
    }

    func spend(_ request: SyncSpendRequest, baseURL: URL?) async throws -> SyncSpendResponse {
        SyncSpendResponse(now: Date(), operation: request.operation, feature: request.feature, amount: request.amount, spent: true, balance: 0, unlimited: false)
    }

    func call(_ request: SyncCallRequest, baseURL: URL?) async throws -> SyncCallResponse {
        SyncCallResponse(now: Date(), asked: "aa", statusCode: 200)
    }

    func wait(install: UUID, revision: Int64, baseURL: URL?) async throws -> SyncWaitResponse {
        SyncWaitResponse(changed: false)
    }

    func fetchCustomData(
        install: UUID,
        filter: SdkCustomDataFilter?,
        identityProof: IdentityProofHeader,
        baseURL: URL?
    ) async throws -> SdkCustomerCustomData {
        try await onFetchCustomData()
    }

    func sendEvents(_ request: SyncEventsBatchRequest) async throws -> SyncEventsBatchResponse {
        SyncEventsBatchResponse(accepted: request.events.count, now: Date())
    }

    func fetchPublished(ifNoneMatch: String?) async throws -> SyncPublishedFetchResult {
        .modified(SyncPublished(tag: "t1", experiences: [], countedEvents: []), etag: "\"t1\"")
    }
}

private actor ConcurrentOverrideIsolationSyncApi: NuxieSyncApiProtocol {
    nonisolated let apiKey = "pk_test_override_isolation"
    nonisolated let baseURL = SyncEndpoints.staging

    private var syncRound = 0
    private let onSync: @Sendable (Int, SyncRequest, IdentityProofHeader) async throws -> SyncResponse
    private let onWait: @Sendable (IdentityProofHeader) async throws -> SyncWaitResponse
    private let onFetchCustomData: @Sendable (IdentityProofHeader) async throws -> SdkCustomerCustomData

    init(
        onSync: @escaping @Sendable (Int, SyncRequest, IdentityProofHeader) async throws -> SyncResponse,
        onWait: @escaping @Sendable (IdentityProofHeader) async throws -> SyncWaitResponse,
        onFetchCustomData: @escaping @Sendable (IdentityProofHeader) async throws -> SdkCustomerCustomData
    ) {
        self.onSync = onSync
        self.onWait = onWait
        self.onFetchCustomData = onFetchCustomData
    }

    func sync(_ request: SyncRequest, baseURL: URL?) async throws -> SyncResponse {
        try await sync(request, baseURL: baseURL, identityProof: .automatic)
    }

    func sync(_ request: SyncRequest, baseURL: URL?, identityProof: IdentityProofHeader) async throws -> SyncResponse {
        syncRound += 1
        return try await onSync(syncRound, request, identityProof)
    }

    func purchase(_ request: SyncPurchaseRequest, baseURL: URL?) async throws -> SyncPurchaseResponse {
        SyncPurchaseResponse(now: Date())
    }

    func spend(_ request: SyncSpendRequest, baseURL: URL?) async throws -> SyncSpendResponse {
        SyncSpendResponse(now: Date(), operation: request.operation, feature: request.feature, amount: request.amount, spent: true, balance: 0, unlimited: false)
    }

    func call(_ request: SyncCallRequest, baseURL: URL?) async throws -> SyncCallResponse {
        SyncCallResponse(now: Date(), asked: "aa", statusCode: 200)
    }

    func wait(install: UUID, revision: Int64, baseURL: URL?) async throws -> SyncWaitResponse {
        try await wait(install: install, revision: revision, baseURL: baseURL, identityProof: .automatic)
    }

    func wait(install: UUID, revision: Int64, baseURL: URL?, identityProof: IdentityProofHeader) async throws -> SyncWaitResponse {
        try await onWait(identityProof)
    }

    func fetchCustomData(
        install: UUID,
        filter: SdkCustomDataFilter?,
        identityProof: IdentityProofHeader,
        baseURL: URL?
    ) async throws -> SdkCustomerCustomData {
        try await onFetchCustomData(identityProof)
    }

    func sendEvents(_ request: SyncEventsBatchRequest) async throws -> SyncEventsBatchResponse {
        SyncEventsBatchResponse(accepted: request.events.count, now: Date())
    }

    func fetchPublished(ifNoneMatch: String?) async throws -> SyncPublishedFetchResult {
        .notModified(etag: nil)
    }
}

private actor LegacyUpgradeSyncApi: NuxieSyncApiProtocol {
    nonisolated let apiKey = "pk_test_legacy_upgrade"
    nonisolated let baseURL = SyncEndpoints.staging

    private let onSync: @Sendable (SyncRequest) async throws -> SyncResponse

    init(onSync: @escaping @Sendable (SyncRequest) async throws -> SyncResponse) {
        self.onSync = onSync
    }

    func sync(_ request: SyncRequest, baseURL: URL?) async throws -> SyncResponse {
        try await onSync(request)
    }

    func purchase(_ request: SyncPurchaseRequest, baseURL: URL?) async throws -> SyncPurchaseResponse {
        SyncPurchaseResponse(now: Date())
    }

    func spend(_ request: SyncSpendRequest, baseURL: URL?) async throws -> SyncSpendResponse {
        SyncSpendResponse(now: Date(), operation: request.operation, feature: request.feature, amount: request.amount, spent: true, balance: 0, unlimited: false)
    }

    func call(_ request: SyncCallRequest, baseURL: URL?) async throws -> SyncCallResponse {
        SyncCallResponse(now: Date(), asked: "aa", statusCode: 200)
    }

    func wait(install: UUID, revision: Int64, baseURL: URL?) async throws -> SyncWaitResponse {
        SyncWaitResponse(changed: false)
    }

    func sendEvents(_ request: SyncEventsBatchRequest) async throws -> SyncEventsBatchResponse {
        SyncEventsBatchResponse(accepted: request.events.count, now: Date())
    }

    func fetchPublished(ifNoneMatch: String?) async throws -> SyncPublishedFetchResult {
        .notModified(etag: nil)
    }
}

private final class CustomDataMockURLProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    private static let lock = NSLock()
    private nonisolated(unsafe) static var handler: Handler?

    static func setHandler(_ newHandler: Handler?) {
        lock.withLock { handler = newHandler }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let current = Self.lock.withLock { Self.handler }
        guard let current else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try current(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
