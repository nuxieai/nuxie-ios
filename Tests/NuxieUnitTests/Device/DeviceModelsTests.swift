import Foundation
import XCTest
@_spi(Testing) @testable import Nuxie

final class DeviceModelsTests: XCTestCase {

    // MARK: - Timestamps & Hex

    func testTimestampRoundTripAndVariants() throws {
        let parsedUtc = try XCTUnwrap(DeviceTimestamp.parse("2026-12-01T18:30:00.123456Z"))
        XCTAssertEqual(DeviceTimestamp.format(parsedUtc), "2026-12-01T18:30:00.123456Z")

        let parsedOffset = try XCTUnwrap(DeviceTimestamp.parse("2026-12-01T18:30:00+09:00"))
        XCTAssertEqual(DeviceTimestamp.format(parsedOffset), "2026-12-01T09:30:00.000000Z")

        let parsedNegOffset = try XCTUnwrap(DeviceTimestamp.parse("2026-12-01T00:15:30.5-05:30"))
        XCTAssertEqual(DeviceTimestamp.format(parsedNegOffset), "2026-12-01T05:45:30.500000Z")

        let parsedLeap = DeviceTimestamp.parse("2024-02-29T23:59:59Z")
        XCTAssertNotNil(parsedLeap)

        XCTAssertNil(DeviceTimestamp.parse("2025-02-29T00:00:00Z"))
        XCTAssertNil(DeviceTimestamp.parse("2026-02-30T00:00:00Z"))
        XCTAssertNil(DeviceTimestamp.parse("not-a-timestamp"))
    }

    func testHexEncodeAndDecode() {
        let raw = Data([0x00, 0x0a, 0xde, 0xad, 0xbe, 0xef, 0xff])
        let encoded = DeviceHex.encode(raw)
        XCTAssertEqual(encoded, "000adeadbeefff")
        XCTAssertEqual(DeviceHex.decode(encoded), raw)
        XCTAssertEqual(DeviceHex.decode("000ADEADBEEFFF"), raw)
        XCTAssertNil(DeviceHex.decode("abc"))
        XCTAssertNil(DeviceHex.decode("zz"))
    }

    // MARK: - Sync Request Wire Contract

    func testSyncRequestEncodingMatchesDeviceServiceWireFormat() throws {
        let install = UUID(uuidString: "0190A1B2-0000-7000-8000-000000000001")!
        let at = try XCTUnwrap(DeviceTimestamp.parse("2026-12-01T18:30:00.250000Z"))
        let saidBytes = Data([0x4e, 0x55, 0x58, 0x43, 0x01, 0x01, 0x00, 0x03])

        let request = DeviceSyncRequest(
            key: "pk_test_123",
            install: install,
            personId: "anon_abc",
            items: [
                DeviceSyncItem(
                    n: 1,
                    payload: .event(
                        name: "onboarding_completed",
                        at: at,
                        properties: ["plan": AnyCodable("annual")],
                        edgeSent: true
                    )
                ),
                DeviceSyncItem(
                    n: 2,
                    payload: .set(
                        set: ["tier": AnyCodable("pro")],
                        setOnce: ["first_seen": AnyCodable("2026-12-01")]
                    )
                ),
                DeviceSyncItem(n: 3, payload: .identify(id: "user_8812")),
                DeviceSyncItem(n: 4, payload: .reset(id: "anon_next")),
                DeviceSyncItem(
                    n: 5,
                    payload: .nux(kind: .start, experience: "exp_1", plan: "plan_sha", said: saidBytes)
                ),
                DeviceSyncItem(
                    n: 6,
                    payload: .nux(kind: .word, experience: nil, plan: nil, said: Data([0xaa, 0xbb]))
                ),
            ],
            open: true,
            have: [
                DeviceHeldCopy(experience: "exp_1", id: 1, generation: 0, entry: 2),
                DeviceHeldCopy(experience: "exp_2", id: 5, generation: 1),
            ],
            published: "deadbeef",
            facts: 7,
            revision: 42
        )

        let encoder = DeviceJSONCodec.makeEncoder()
        let data = try encoder.encode(request)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertEqual(json["key"] as? String, "pk_test_123")
        XCTAssertEqual(json["install"] as? String, "0190a1b2-0000-7000-8000-000000000001")
        XCTAssertEqual((json["person"] as? [String: Any])?["id"] as? String, "anon_abc")
        XCTAssertEqual(json["open"] as? Bool, true)
        XCTAssertEqual(json["published"] as? String, "deadbeef")
        XCTAssertEqual(json["facts"] as? Int, 7)
        XCTAssertEqual(json["revision"] as? Int, 42)

        let have = try XCTUnwrap(json["have"] as? [[String: Any]])
        XCTAssertEqual(have.count, 2)
        XCTAssertEqual(have[0]["experience"] as? String, "exp_1")
        XCTAssertEqual(have[0]["id"] as? Int, 1)
        XCTAssertEqual(have[0]["generation"] as? Int, 0)
        XCTAssertEqual(have[0]["entry"] as? Int, 2)
        XCTAssertNil(have[1]["entry"])

        let items = try XCTUnwrap(json["items"] as? [[String: Any]])
        XCTAssertEqual(items.count, 6)

        XCTAssertEqual(items[0]["n"] as? Int, 1)
        XCTAssertEqual(items[0]["kind"] as? String, "event")
        XCTAssertEqual(items[0]["name"] as? String, "onboarding_completed")
        XCTAssertEqual(items[0]["at"] as? String, "2026-12-01T18:30:00.250000Z")
        XCTAssertEqual(items[0]["edge_sent"] as? Bool, true)

        XCTAssertEqual(items[1]["n"] as? Int, 2)
        XCTAssertEqual(items[1]["kind"] as? String, "set")
        XCTAssertEqual((items[1]["set"] as? [String: Any])?["tier"] as? String, "pro")
        XCTAssertEqual((items[1]["set_once"] as? [String: Any])?["first_seen"] as? String, "2026-12-01")

        XCTAssertEqual(items[2]["kind"] as? String, "identify")
        XCTAssertEqual(items[2]["id"] as? String, "user_8812")

        XCTAssertEqual(items[3]["kind"] as? String, "reset")
        XCTAssertEqual(items[3]["id"] as? String, "anon_next")

        XCTAssertEqual(items[4]["kind"] as? String, "start")
        XCTAssertEqual(items[4]["experience"] as? String, "exp_1")
        XCTAssertEqual(items[4]["plan"] as? String, "plan_sha")
        XCTAssertEqual(items[4]["said"] as? String, "4e55584301010003")

        XCTAssertEqual(items[5]["kind"] as? String, "word")
        XCTAssertNil(items[5]["experience"])
        XCTAssertNil(items[5]["plan"])
        XCTAssertEqual(items[5]["said"] as? String, "aabb")
    }

    // MARK: - Sync Response Decoding (Full & Still-Open Shortcut)

    func testFullSyncResponseDecodingWithWrappedPublishedExperiencesAndFacts() throws {
        let planHash = String(repeating: "a", count: 64)
        let viewsHash = String(repeating: "b", count: 64)
        let assetHash = String(repeating: "c", count: 64)

        let rawJSON = """
        {
          "taken": 6,
          "now": "2026-12-01T18:30:01.000000Z",
          "id": "user_8812",
          "heard": "2026-12-01T18:29:59.500000Z",
          "revision": 42,
          "records": [
            {
              "experience": "exp_1",
              "id": 1,
              "generation": 2,
              "alive": true,
              "copy": "deadbeef"
            }
          ],
          "answers": {
            "exp_1": {
              "plan": "\(planHash)",
              "answer": "cafebabe"
            }
          },
          "published": {
            "tag": "tag_123",
            "experiences": [
              {
                "experience": "exp_1",
                "version": "ver_1",
                "manifest": {
                  "schema": "nuxie.nux-publication.v1",
                  "plan": {
                    "key": "nux/plan/sha256/\(planHash).bin",
                    "sha256": "\(planHash)",
                    "sizeBytes": 1200
                  },
                  "views": {
                    "key": "nux/views/sha256/\(viewsHash).bin",
                    "sha256": "\(viewsHash)",
                    "sizeBytes": 3400
                  },
                  "assets": [
                    {
                      "path": "images/hero.png",
                      "kind": "image",
                      "key": "nux/asset/sha256/\(assetHash).png",
                      "sha256": "\(assetHash)",
                      "sizeBytes": 5600,
                      "contentType": "image/png"
                    }
                  ]
                }
              },
              {
                "experience": "exp_future",
                "version": "ver_future",
                "manifest": {
                  "schema": "nuxie.nux-publication.v99",
                  "plan": { "key": "x", "sha256": "\(planHash)", "sizeBytes": 1 },
                  "views": { "key": "y", "sha256": "\(viewsHash)", "sizeBytes": 1 },
                  "assets": []
                }
              }
            ],
            "counted_events": ["app_opened", "paywall_viewed"]
          },
          "facts": {
            "revision": 19,
            "properties": {
              "plan": { "value": "annual", "changed": "2026-12-01T18:00:00Z" }
            },
            "access": {
              "pro": {
                "ends": "2027-01-01T00:00:00Z",
                "changed": "2026-12-01T18:00:00Z"
              },
              "credits": {
                "ends": null,
                "changed": "2026-12-01T18:00:00Z",
                "balance": 40,
                "unlimited": false,
                "stale": "2026-12-02T00:00:00Z"
              }
            },
            "assignments": {
              "exp_ab_1": {
                "variant": "calm",
                "is_holdout": true,
                "changed": "2026-12-01T17:00:00Z"
              }
            }
          },
          "home": "https://eu.sdk.nuxie.ai",
          "asset_base_url": "https://cdn.nuxie.ai"
        }
        """

        let decoder = DeviceJSONCodec.makeDecoder()
        let response = try decoder.decode(DeviceSyncResponse.self, from: Data(rawJSON.utf8))

        XCTAssertEqual(response.taken, 6)
        XCTAssertEqual(response.id, "user_8812")
        XCTAssertEqual(response.revision, 42)
        XCTAssertNotNil(response.heard)
        XCTAssertEqual(response.homeURL, URL(string: "https://eu.sdk.nuxie.ai"))
        XCTAssertEqual(response.assetBaseURL, URL(string: "https://cdn.nuxie.ai"))

        let records = try XCTUnwrap(response.records)
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records[0].experience, "exp_1")
        XCTAssertEqual(records[0].id, 1)
        XCTAssertEqual(records[0].generation, 2)
        XCTAssertTrue(records[0].alive)
        XCTAssertEqual(records[0].copyData, Data([0xde, 0xad, 0xbe, 0xef]))

        XCTAssertEqual(response.answerData(for: "exp_1", planSha256: planHash), Data([0xca, 0xfe, 0xba, 0xbe]))
        XCTAssertNil(response.answerData(for: "exp_1", planSha256: viewsHash))

        let published = try XCTUnwrap(response.published)
        XCTAssertEqual(published.tag, "tag_123")
        XCTAssertNil(published.assetBaseUrl)
        XCTAssertEqual(published.countedEvents, ["app_opened", "paywall_viewed"])
        // Unsupported v99 entry dropped while valid v1 entry preserved
        XCTAssertEqual(published.experiences.count, 1)
        XCTAssertEqual(published.experiences[0].experience, "exp_1")
        XCTAssertEqual(published.experiences[0].version, "ver_1")
        XCTAssertEqual(published.experiences[0].manifest.plan.sha256, planHash)
        XCTAssertEqual(published.experiences[0].manifest.assets.count, 1)

        let facts = try XCTUnwrap(response.facts)
        XCTAssertEqual(facts.revision, 19)
        XCTAssertEqual(facts.properties["plan"]?.value.value as? String, "annual")
        let pro = try XCTUnwrap(facts.access["pro"])
        XCTAssertFalse(pro.isMetered)
        XCTAssertNotNil(pro.ends)
        let credits = try XCTUnwrap(facts.access["credits"])
        XCTAssertTrue(credits.isMetered)
        XCTAssertNil(credits.ends)
        XCTAssertEqual(credits.balance, 40)
        XCTAssertEqual(credits.unlimited, false)
        XCTAssertNotNil(credits.stale)

        let assignment = try XCTUnwrap(facts.assignments["exp_ab_1"])
        XCTAssertEqual(assignment.variant, "calm")
        XCTAssertTrue(assignment.isHoldout)
    }

    func testStillOpenShortcutResponseLeavesOmittedFieldsNil() throws {
        let rawJSON = """
        {
          "taken": 6,
          "now": "2026-12-01T18:30:31.000000Z",
          "id": "user_8812",
          "heard": null,
          "revision": 42,
          "asset_base_url": "https://cdn2.nuxie.ai"
        }
        """

        let response = try DeviceJSONCodec.makeDecoder().decode(DeviceSyncResponse.self, from: Data(rawJSON.utf8))
        XCTAssertEqual(response.taken, 6)
        XCTAssertEqual(response.id, "user_8812")
        XCTAssertEqual(response.revision, 42)
        XCTAssertNil(response.heard)
        XCTAssertNil(response.records)
        XCTAssertNil(response.answers)
        XCTAssertNil(response.published)
        XCTAssertNil(response.facts)
        XCTAssertNil(response.home)
        XCTAssertEqual(response.assetBaseURL, URL(string: "https://cdn2.nuxie.ai"))
    }

    // MARK: - Purchase, Spend, Call, Wait, Events Wire Contracts

    func testPurchaseSpendCallAndEventsModelsEncodeDecode() throws {
        let install = UUID(uuidString: "0190A1B2-0000-7000-8000-000000000002")!
        let encoder = DeviceJSONCodec.makeEncoder()
        let decoder = DeviceJSONCodec.makeDecoder()

        let purchaseReq = DevicePurchaseRequest(
            key: "pk_live",
            install: install,
            transactionJwt: "eyJ.abc.def",
            reason: .purchase,
            facts: 7
        )
        let purchaseJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try encoder.encode(purchaseReq)) as? [String: Any]
        )
        XCTAssertEqual(purchaseJSON["type"] as? String, "appstore")
        XCTAssertEqual(purchaseJSON["transaction_jwt"] as? String, "eyJ.abc.def")
        XCTAssertEqual(purchaseJSON["reason"] as? String, "purchase")
        XCTAssertEqual(purchaseJSON["facts"] as? Int, 7)

        let spendRespJSON = """
        {
          "now": "2026-12-01T18:30:00Z",
          "operation": "op_1",
          "feature": "credits",
          "amount": 5,
          "spent": false,
          "reason": "not_enough",
          "balance": 2,
          "unlimited": false
        }
        """
        let spendResp = try decoder.decode(DeviceSpendResponse.self, from: Data(spendRespJSON.utf8))
        XCTAssertFalse(spendResp.spent)
        XCTAssertEqual(spendResp.reason, "not_enough")
        XCTAssertEqual(spendResp.balance, 2)
        XCTAssertFalse(spendResp.unlimited)

        let callReq = DeviceCallRequest(
            key: "pk_live",
            install: install,
            experience: "exp_1",
            call: DeviceCallId(record: 1, generation: 0, counter: 3),
            send: "create_contact",
            arguments: ["email": AnyCodable("ana@example.com")]
        )
        let callJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try encoder.encode(callReq)) as? [String: Any]
        )
        XCTAssertEqual(callJSON["send"] as? String, "create_contact")
        let callObj = try XCTUnwrap(callJSON["call"] as? [String: Any])
        XCTAssertEqual(callObj["record"] as? Int, 1)
        XCTAssertEqual(callObj["generation"] as? Int, 0)
        XCTAssertEqual(callObj["counter"] as? Int, 3)

        let eventsReq = DeviceEventsBatchRequest(
            key: "pk_live",
            install: install,
            events: [
                DeviceEdgeEvent(
                    id: "evt_1",
                    event: "screen_viewed",
                    distinctId: "user_1",
                    at: try XCTUnwrap(DeviceTimestamp.parse("2026-12-01T18:30:00Z")),
                    properties: ["screen": AnyCodable("home")],
                    value: 1.5,
                    entityId: "ent_9"
                )
            ]
        )
        let eventsJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try encoder.encode(eventsReq)) as? [String: Any]
        )
        let encodedEvents = try XCTUnwrap(eventsJSON["events"] as? [[String: Any]])
        XCTAssertEqual(encodedEvents[0]["distinct_id"] as? String, "user_1")
        XCTAssertEqual(encodedEvents[0]["entity_id"] as? String, "ent_9")
        XCTAssertEqual(encodedEvents[0]["value"] as? Double, 1.5)
    }
}
