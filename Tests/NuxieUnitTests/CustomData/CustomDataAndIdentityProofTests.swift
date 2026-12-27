import Foundation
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

    // MARK: - Helpers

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
