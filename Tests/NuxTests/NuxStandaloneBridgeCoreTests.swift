import CryptoKit
import Foundation
import XCTest
#if os(iOS) && !targetEnvironment(macCatalyst) && canImport(UIKit)
import UIKit
#endif
@testable import Nux

final class NuxStandaloneBridgeCoreTests: XCTestCase {

    private final class EventCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [NuxBridgeEvent] = []

        func append(_ event: NuxBridgeEvent) {
            lock.withLock { events.append(event) }
        }

        func snapshot() -> [NuxBridgeEvent] {
            lock.withLock { events }
        }
    }

    private final class BarrierCounter: @unchecked Sendable {
        private let lock = NSLock()
        private let target: Int
        private var count = 0
        private var waiter: CheckedContinuation<Void, Never>?

        init(target: Int) {
            self.target = target
        }

        func increment() {
            let toResume: CheckedContinuation<Void, Never>? = lock.withLock {
                count += 1
                if count >= target {
                    let cont = waiter
                    waiter = nil
                    return cont
                }
                return nil
            }
            toResume?.resume()
        }

        func wait() async {
            await withCheckedContinuation { continuation in
                let alreadyDone: Bool = lock.withLock {
                    if count >= target { return true }
                    waiter = continuation
                    return false
                }
                if alreadyDone {
                    continuation.resume()
                }
            }
        }
    }

    #if os(iOS) && !targetEnvironment(macCatalyst) && canImport(UIKit)
    private final class SizeCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var sizes: [CGSize] = []

        func append(_ size: CGSize) {
            lock.withLock { sizes.append(size) }
        }

        func snapshot() -> [CGSize] {
            lock.withLock { sizes }
        }
    }
    #endif

    private func makeValidNuxpubKey() -> String {
        let privateKey = Curve25519.Signing.PrivateKey()
        return "nuxpub1:\(privateKey.publicKey.rawRepresentation.base64EncodedString())"
    }

    // MARK: - Bundle / Source Parsing

    func testParseBundleSupportsAllVariantsAndRejectsInvalidInputs() throws {
        let appBundle = try NuxBridgeWire.parseBundle([
            "kind": "app_bundle",
            "name": "Onboarding",
        ])
        XCTAssertEqual(appBundle, .appBundle(named: "Onboarding", in: .main))

        let flutterBundle = try NuxBridgeWire.parseSource(
            [
                "kind": "flutter_asset",
                "assetKey": "assets/paywall.nux",
                "package": "my_pkg",
            ],
            flutterAssetResolver: { key, pkg in
                "Frameworks/App.framework/flutter_assets/\(pkg ?? "root")/\(key)"
            }
        )
        XCTAssertEqual(
            flutterBundle,
            .appBundle(
                named: "Frameworks/App.framework/flutter_assets/my_pkg/assets/paywall.nux",
                bundleURL: Bundle.main.bundleURL
            )
        )

        XCTAssertThrowsError(try NuxBridgeWire.parseBundle([
            "kind": "flutter_asset",
            "assetKey": "assets/paywall.nux",
        ])) { error in
            XCTAssertEqual(NuxBridgeWire.errorCodeAndMessage(error).code, "invalidArgument")
        }

        let dirBundle = try NuxBridgeWire.parseBundle([
            "kind": "directory",
            "path": "/tmp/example.nux",
            "trust": ["kind": "development"],
        ])
        XCTAssertEqual(
            dirBundle,
            .localDirectory(url: URL(fileURLWithPath: "/tmp/example.nux"), trust: .development)
        )

        let archiveBundle = try NuxBridgeWire.parseBundle([
            "kind": "archive",
            "path": "/tmp/example.nux",
            "trust": ["kind": "app_bundle"],
        ])
        XCTAssertEqual(
            archiveBundle,
            .archive(url: URL(fileURLWithPath: "/tmp/example.nux"), trust: .appBundle)
        )

        let remoteDefaultCache = try NuxBridgeWire.parseBundle([
            "kind": "remote",
            "url": "https://cdn.example.com/onboarding.nux",
            "trust": ["kind": "development"],
        ])
        XCTAssertEqual(
            remoteDefaultCache,
            .remote(
                url: URL(string: "https://cdn.example.com/onboarding.nux")!,
                trust: .development,
                cache: .cacheFirstThenRefresh
            )
        )

        let remoteCacheOnly = try NuxBridgeWire.parseBundle([
            "kind": "remote",
            "url": "http://127.0.0.1:8080/dev.nux",
            "trust": ["kind": "development", "allowLoopbackHttp": true],
            "cachePolicy": "cache_only",
        ])
        XCTAssertEqual(
            remoteCacheOnly,
            .remote(
                url: URL(string: "http://127.0.0.1:8080/dev.nux")!,
                trust: .development,
                cache: .cacheOnly
            )
        )

        // Development loopback HTTP explicitly disabled must reject http:// URLs.
        XCTAssertThrowsError(try NuxBridgeWire.parseBundle([
            "kind": "remote",
            "url": "http://127.0.0.1:8080/dev.nux",
            "trust": ["kind": "development", "allowLoopbackHttp": false],
        ])) { error in
            XCTAssertEqual(NuxBridgeWire.errorCodeAndMessage(error).code, "invalidURL")
        }

        // Invalid sources
        for invalid: [String: Any] in [
            [:],
            ["kind": "unknown_kind"],
            ["kind": "app_bundle", "name": ""],
            ["kind": "directory", "path": ""],
            ["kind": "archive"],
            ["kind": "remote", "url": "not-a-valid-url"],
            ["kind": "remote", "url": ""],
        ] {
            XCTAssertThrowsError(try NuxBridgeWire.parseBundle(invalid))
        }
    }

    // MARK: - Trust, Cache, Presentation, Color Scheme & Store Mode

    func testParseTrustPolicyAllVariantsAndSecurityGuards() throws {
        XCTAssertEqual(try NuxBridgeWire.parseTrustPolicy(["kind": "app_bundle"]), .appBundle)
        XCTAssertEqual(try NuxBridgeWire.parseTrustPolicy(["kind": "development"]), .development)

        // Security guard: unsigned_remote_unsafe must NEVER enable host externs via wire JSON.
        XCTAssertEqual(
            try NuxBridgeWire.parseTrustPolicy([
                "kind": "unsigned_remote_unsafe",
                "allowHostExterns": true,
            ]),
            .unsignedRemoteUnsafe(allowHostExterns: false)
        )

        let keyText = makeValidNuxpubKey()
        let signed = try NuxBridgeWire.parseTrustPolicy([
            "kind": "signed",
            "publicKeys": [["id": "prod-1", "key": keyText]],
            "bundleId": "com.acme.paywall",
            "minimumVersion": 3,
            "enforceExpiration": false,
            "clockSkewToleranceMs": 60_000,
            "enforceMonotonicVersion": true,
            "antiRollbackTrustDomain": "prod-domain",
            "watermarkStoragePath": "/tmp/watermarks.json",
        ])
        let expectedKey = try NuxPublicKey(id: "prod-1", nuxpub: keyText)
        XCTAssertEqual(
            signed,
            .signed(
                publicKeys: [expectedKey],
                bundleId: "com.acme.paywall",
                minimumVersion: 3,
                enforceExpiration: false,
                clockSkewTolerance: 60.0,
                antiRollback: NuxAntiRollbackConfiguration(
                    trustDomain: "prod-domain",
                    storageURL: URL(fileURLWithPath: "/tmp/watermarks.json")
                )
            )
        )

        // Invalid trust policies
        XCTAssertThrowsError(try NuxBridgeWire.parseTrustPolicy(nil)) { error in
            XCTAssertEqual(NuxBridgeWire.errorCodeAndMessage(error).code, "invalidTrustPolicy")
        }
        XCTAssertThrowsError(try NuxBridgeWire.parseTrustPolicy(["kind": "signed", "publicKeys": []])) { error in
            XCTAssertEqual(NuxBridgeWire.errorCodeAndMessage(error).code, "invalidTrustPolicy")
        }
        XCTAssertThrowsError(try NuxBridgeWire.parseTrustPolicy([
            "kind": "signed",
            "publicKeys": [["key": "not-a-key"]],
            "bundleId": "com.acme.app",
        ])) { error in
            XCTAssertEqual(NuxBridgeWire.errorCodeAndMessage(error).code, "invalidPublicKey")
        }
        XCTAssertThrowsError(try NuxBridgeWire.parseTrustPolicy([
            "kind": "signed",
            "publicKeys": [["key": keyText]],
            "bundleId": "   ",
        ])) { error in
            XCTAssertEqual(NuxBridgeWire.errorCodeAndMessage(error).code, "invalidTrustPolicy")
        }
        // Strict minimumVersion validation (rejects 0, bool, float)
        for badMin: Any in [0, -1, true, 1.5] {
            XCTAssertThrowsError(try NuxBridgeWire.parseTrustPolicy([
                "kind": "signed",
                "publicKeys": [["key": keyText]],
                "bundleId": "com.acme.app",
                "minimumVersion": badMin,
            ])) { error in
                XCTAssertEqual(NuxBridgeWire.errorCodeAndMessage(error).code, "invalidTrustPolicy")
            }
        }
        // Negative clockSkewToleranceMs rejected
        XCTAssertThrowsError(try NuxBridgeWire.parseTrustPolicy([
            "kind": "signed",
            "publicKeys": [["key": keyText]],
            "bundleId": "com.acme.app",
            "clockSkewToleranceMs": -10,
        ])) { error in
            XCTAssertEqual(NuxBridgeWire.errorCodeAndMessage(error).code, "invalidTrustPolicy")
        }
    }

    func testParseEnumPoliciesAndDefaults() throws {
        XCTAssertEqual(try NuxBridgeWire.parseCachePolicy(nil), .cacheFirstThenRefresh)
        XCTAssertEqual(try NuxBridgeWire.parseCachePolicy("cache_first_then_refresh"), .cacheFirstThenRefresh)
        XCTAssertEqual(try NuxBridgeWire.parseCachePolicy("network_first_with_fallback"), .networkFirstWithFallback)
        XCTAssertEqual(try NuxBridgeWire.parseCachePolicy("cache_only"), .cacheOnly)
        XCTAssertThrowsError(try NuxBridgeWire.parseCachePolicy("stale"))

        XCTAssertEqual(try NuxBridgeWire.parsePresentationMode(nil), .automatic)
        XCTAssertEqual(try NuxBridgeWire.parsePresentationMode("automatic"), .automatic)
        XCTAssertEqual(try NuxBridgeWire.parsePresentationMode("inline_only"), .inlineOnly)
        XCTAssertEqual(try NuxBridgeWire.parsePresentationMode("native_modals"), .nativeModals)
        XCTAssertThrowsError(try NuxBridgeWire.parsePresentationMode("sheet"))

        XCTAssertEqual(try NuxBridgeWire.parseColorScheme(nil), .system)
        XCTAssertEqual(try NuxBridgeWire.parseColorScheme("system"), .system)
        XCTAssertEqual(try NuxBridgeWire.parseColorScheme("light"), .light)
        XCTAssertEqual(try NuxBridgeWire.parseColorScheme("dark"), .dark)
        XCTAssertThrowsError(try NuxBridgeWire.parseColorScheme("sepia"))

        XCTAssertEqual(try NuxBridgeWire.parseStoreMode(nil), .default)
        XCTAssertEqual(try NuxBridgeWire.parseStoreMode("default"), .default)
        XCTAssertEqual(try NuxBridgeWire.parseStoreMode("disabled"), .disabled)
        XCTAssertEqual(try NuxBridgeWire.parseStoreMode("custom"), .custom)
        XCTAssertThrowsError(try NuxBridgeWire.parseStoreMode("revenuecat"))
    }

    func testParseExternKeysAndUniqueOrderedKeys() throws {
        XCTAssertEqual(try NuxBridgeWire.parseExternKeys(nil), [])
        XCTAssertEqual(try NuxBridgeWire.parseExternKeys(NSNull()), [])

        let sendKeys = try NuxBridgeWire.parseExternKeys([
            ["name": "track_step"],
            ["library": "acme/account", "name": "save"],
        ])
        let sourceKeys = try NuxBridgeWire.parseExternKeys([
            ["library": "acme/account", "name": "save"],
            ["name": "fetch_profile"],
        ])
        let merged = NuxBridgeWire.uniqueOrderedKeys(sendKeys, sourceKeys)
        XCTAssertEqual(merged, [
            NuxExternKey(library: nil, name: "track_step"),
            NuxExternKey(library: "acme/account", name: "save"),
            NuxExternKey(library: nil, name: "fetch_profile"),
        ])

        XCTAssertThrowsError(try NuxBridgeWire.parseExternKeys([["name": ""]]))
        XCTAssertThrowsError(try NuxBridgeWire.parseExternKeys("not-an-array"))
    }

    // MARK: - NuxValue Round-Trip, Strict Typing & Depth Limit

    func testNuxValueRoundTripAllVariantsAndStringifyInt64() throws {
        let original: [String: NuxValue] = [
            "nothing": .null,
            "flagTrue": .bool(true),
            "flagFalse": .bool(false),
            "count": .number(42.5),
            "zero": .number(0),
            "greeting": .string("hello"),
            "duration": .durationMilliseconds(-12_345),
            "momentMax": .momentMilliseconds(Int64.max),
            "momentMin": .momentMilliseconds(Int64.min),
            "items": .list([.string("a"), .number(1), .bool(false), .null]),
            "nested": .record([
                "inner": .list([.record(["k": .durationMilliseconds(500)])]),
            ]),
        ]

        // Standard numeric Int64 encoding round-trip through JSONSerialization
        let encoded = NuxBridgeWire.encodeValueMap(original, stringifyInt64: false)
        let json = try NuxBridgeWire.encodeJSONString(encoded)
        let decodedObj = try NuxBridgeWire.parseJSONObject(json, label: "values")
        let roundTripped = try NuxBridgeWire.parseValueMap(decodedObj)
        XCTAssertEqual(roundTripped, original)

        // Stringified Int64 encoding (Godot JSON precision mode) round-trip
        let stringified = NuxBridgeWire.encodeValueMap(original, stringifyInt64: true)
        let momentDict = stringified["momentMax"] as? [String: Any]
        XCTAssertEqual(momentDict?["v"] as? String, String(Int64.max))
        let stringifiedJSON = try NuxBridgeWire.encodeJSONString(stringified)
        let decodedStringified = try NuxBridgeWire.parseJSONObject(stringifiedJSON, label: "values")
        XCTAssertEqual(try NuxBridgeWire.parseValueMap(decodedStringified), original)

        // Non-finite numbers encode safely as 0.0 instead of crashing JSONSerialization
        let nonFiniteEncoded = NuxBridgeWire.encodeValue(.number(.nan))
        XCTAssertEqual(nonFiniteEncoded["v"] as? Double, 0.0)
        _ = try NuxBridgeWire.encodeJSONString(nonFiniteEncoded)
    }

    func testNuxValueStrictNSNumberBoolSeparationAndValidation() throws {
        // Bool must reject integer NSNumber (1 / 0)
        XCTAssertThrowsError(try NuxBridgeWire.parseValue(["t": "bool", "v": NSNumber(value: 1)])) { error in
            XCTAssertEqual(NuxBridgeWire.errorCodeAndMessage(error).code, "invalidValue")
        }
        XCTAssertThrowsError(try NuxBridgeWire.parseValue(["t": "bool", "v": NSNumber(value: 0)]))

        // Number must reject CFBoolean (true / false) and non-finite floats
        XCTAssertThrowsError(try NuxBridgeWire.parseValue(["t": "number", "v": NSNumber(value: true)])) { error in
            XCTAssertEqual(NuxBridgeWire.errorCodeAndMessage(error).code, "invalidValue")
        }
        XCTAssertThrowsError(try NuxBridgeWire.parseValue(["t": "number", "v": NSNumber(value: false)]))
        XCTAssertThrowsError(try NuxBridgeWire.parseValue(["t": "number", "v": Double.nan]))
        XCTAssertThrowsError(try NuxBridgeWire.parseValue(["t": "number", "v": Double.infinity]))
        XCTAssertThrowsError(try NuxBridgeWire.parseValue(["t": "number", "v": -Double.infinity]))

        // duration_ms / moment_ms reject booleans, fractional floats, and non-integer strings
        XCTAssertThrowsError(try NuxBridgeWire.parseValue(["t": "duration_ms", "v": NSNumber(value: true)]))
        XCTAssertThrowsError(try NuxBridgeWire.parseValue(["t": "duration_ms", "v": 1.5]))
        XCTAssertThrowsError(try NuxBridgeWire.parseValue(["t": "moment_ms", "v": "12.34"]))
        XCTAssertThrowsError(try NuxBridgeWire.parseValue(["t": "moment_ms", "v": "999999999999999999999999"]))

        // Unknown tags and malformed payloads rejected
        XCTAssertThrowsError(try NuxBridgeWire.parseValue(["t": "unknown", "v": 1]))
        XCTAssertThrowsError(try NuxBridgeWire.parseValue("bare-string"))
    }

    func testNuxValueEnforcesNestingDepthLimit() throws {
        func buildNestedList(depth: Int) -> [String: Any] {
            var current: [String: Any] = ["t": "null"]
            for _ in 0..<depth {
                current = ["t": "list", "v": [current]]
            }
            return current
        }

        // Exact maxDepth passes; maxDepth + 1 throws invalidValue
        _ = try NuxBridgeWire.parseValue(buildNestedList(depth: 32), maxDepth: 32)
        XCTAssertThrowsError(try NuxBridgeWire.parseValue(buildNestedList(depth: 33), maxDepth: 32)) { error in
            XCTAssertEqual(NuxBridgeWire.errorCodeAndMessage(error).code, "invalidValue")
        }

        _ = try NuxBridgeWire.parseValue(buildNestedList(depth: NuxBridgeWire.maxValueNestingDepth))
        XCTAssertThrowsError(try NuxBridgeWire.parseValue(buildNestedList(depth: NuxBridgeWire.maxValueNestingDepth + 1))) { error in
            XCTAssertEqual(NuxBridgeWire.errorCodeAndMessage(error).code, "invalidValue")
        }
    }

    // MARK: - Extern Results, Store Replies & Outcomes

    func testParseExternResultJSONAndTypedOverloads() throws {
        XCTAssertEqual(try NuxBridgeWire.parseExternResult(json: #"{"kind":"ok"}"#), .ok(nil))
        XCTAssertEqual(try NuxBridgeWire.parseExternResult(json: #"{"kind":"ok","value":null}"#), .ok(nil))
        XCTAssertEqual(
            try NuxBridgeWire.parseExternResult(json: #"{"kind":"ok","value":{"t":"null"}}"#),
            .ok(.null)
        )
        XCTAssertEqual(
            try NuxBridgeWire.parseExternResult(json: #"{"kind":"ok","value":{"t":"string","v":"pro"}}"#),
            .ok(.string("pro"))
        )
        XCTAssertEqual(
            try NuxBridgeWire.parseExternResult(
                json: #"{"kind":"fields","fields":[{"t":"string","v":"a"},{"t":"bool","v":true}]}"#
            ),
            .fields([.string("a"), .bool(true)])
        )
        XCTAssertEqual(
            try NuxBridgeWire.parseExternResult(
                json: #"{"kind":"failure","code":"timeout","reason":"slow","message":"Timed out"}"#
            ),
            .failure(code: .timeout, reason: "slow", message: "Timed out")
        )
        XCTAssertEqual(
            try NuxBridgeWire.parseExternResult(json: #"{"kind":"error","reason":"boom","message":"Failed"}"#),
            .failure(code: .error, reason: "boom", message: "Failed")
        )

        // Typed overload (Flutter Pigeon path)
        XCTAssertEqual(
            try NuxBridgeWire.parseExternResult(
                kind: "ok",
                valueJson: #"{"t":"number","v":7}"#,
                fieldsJson: nil,
                failureCode: nil,
                reason: nil,
                message: nil
            ),
            .ok(.number(7))
        )
        XCTAssertEqual(
            try NuxBridgeWire.parseExternResult(
                kind: "fields",
                valueJson: nil,
                fieldsJson: #"[{"t":"bool","v":false}]"#,
                failureCode: nil,
                reason: nil,
                message: nil
            ),
            .fields([.bool(false)])
        )
        XCTAssertEqual(
            try NuxBridgeWire.parseExternResult(
                kind: "failure",
                valueJson: nil,
                fieldsJson: nil,
                failureCode: "offline",
                reason: "no_net",
                message: "Offline"
            ),
            .failure(code: .offline, reason: "no_net", message: "Offline")
        )

        XCTAssertThrowsError(try NuxBridgeWire.parseExternResult(json: #"{"kind":"bogus"}"#))
        XCTAssertThrowsError(try NuxBridgeWire.parseExternResult(json: "not-json"))
    }

    func testParseStoreResponsesAndPurchaseStatus() throws {
        let productJSON = """
        {
          "found": true,
          "product": {
            "id": "com.acme.pro.annual",
            "title": "Pro Annual",
            "price": "$59.99",
            "period": "year",
            "perMonth": "$5.00",
            "owned": true,
            "offer": {
              "kind": "free_trial",
              "price": "$0.00",
              "period": "day",
              "units": 7,
              "periods": 1,
              "eligible": true
            }
          }
        }
        """
        let parsedProduct = try NuxBridgeWire.parseStoreProductResponse(json: productJSON).get()
        XCTAssertEqual(
            parsedProduct,
            NuxStoreProduct(
                id: "com.acme.pro.annual",
                title: "Pro Annual",
                price: "$59.99",
                period: "year",
                perMonth: "$5.00",
                owned: true,
                offer: NuxStoreOffer(
                    kind: .freeTrial,
                    price: "$0.00",
                    period: "day",
                    units: 7,
                    periods: 1,
                    eligible: true
                )
            )
        )

        let missingProduct = try NuxBridgeWire.parseStoreProductResponse(json: #"{"found":false}"#).get()
        XCTAssertNil(missingProduct)

        let offlineResult = try NuxBridgeWire.parseStoreProductResponse(
            json: #"{"errorCode":"offline","errorMessage":"No internet"}"#
        )
        if case .failure(let error) = offlineResult {
            XCTAssertEqual(error as? NuxStoreError, .offline)
        } else {
            XCTFail("Expected .failure(.offline)")
        }

        XCTAssertEqual(try NuxBridgeWire.parseStoreHasResponse(json: #"{"owned":true}"#).get(), true)
        XCTAssertEqual(try NuxBridgeWire.parseStoreHasResponse(json: #"{"owned":false}"#).get(), false)
        let timeoutHas = try NuxBridgeWire.parseStoreHasResponse(json: #"{"errorCode":"timeout"}"#)
        if case .failure(let error) = timeoutHas {
            XCTAssertEqual(error as? NuxStoreError, .timeout)
        } else {
            XCTFail("Expected .failure(.timeout)")
        }

        XCTAssertEqual(NuxBridgeWire.parseStorePurchaseStatus("completed"), .completed)
        XCTAssertEqual(NuxBridgeWire.parseStorePurchaseStatus("canceled"), .canceled)
        XCTAssertEqual(NuxBridgeWire.parseStorePurchaseStatus("failed"), .failed)
        XCTAssertEqual(NuxBridgeWire.parseStorePurchaseStatus("pending"), .pending)
        XCTAssertEqual(NuxBridgeWire.parseStorePurchaseStatus("unknown"), .failed)
    }

    // MARK: - NuxBridgeEvent Envelope Parity

    func testBridgeEventEnvelopesMatchWrapperWireFormat() throws {
        let externEvent = NuxBridgeEvent.externCall(
            sessionId: "sess-1",
            requestId: "req-1",
            kind: "source",
            library: "acme/account",
            name: "tier",
            awaited: true,
            arguments: ["delay": .durationMilliseconds(250)],
            expiresAtMs: 1_700_000_030_000,
            handlerGeneration: 2
        )
        XCTAssertEqual(externEvent.eventName, "nuxExternCall")
        XCTAssertEqual(externEvent.sessionId, "sess-1")
        let externEnvelope = try NuxBridgeWire.parseJSONObject(
            try externEvent.envelopeJSONString(stringifyInt64: true),
            label: "envelope"
        )
        XCTAssertEqual(externEnvelope["standalone"] as? Bool, true)
        XCTAssertEqual(externEnvelope["name"] as? String, "nuxExternCall")
        let externPayload = try XCTUnwrap(externEnvelope["payload"] as? [String: Any])
        XCTAssertEqual(externPayload["sessionId"] as? String, "sess-1")
        XCTAssertEqual(externPayload["requestId"] as? String, "req-1")
        XCTAssertEqual(externPayload["kind"] as? String, "source")
        XCTAssertEqual(externPayload["library"] as? String, "acme/account")
        XCTAssertEqual(externPayload["name"] as? String, "tier")
        XCTAssertEqual(externPayload["awaited"] as? Bool, true)
        XCTAssertEqual(externPayload["handlerGeneration"] as? Int, 2)
        XCTAssertEqual((externPayload["expiresAtMs"] as? NSNumber)?.int64Value, 1_700_000_030_000)
        let encodedArgs = try XCTUnwrap(externPayload["arguments"] as? [String: Any])
        let delayTagged = try XCTUnwrap(encodedArgs["delay"] as? [String: Any])
        XCTAssertEqual(delayTagged["t"] as? String, "duration_ms")
        XCTAssertEqual(delayTagged["v"] as? String, "250")

        // Store restore omits productId; purchase includes productId
        let restoreEvent = NuxBridgeEvent.storeRestore(
            sessionId: "sess-1",
            requestId: "req-2",
            expiresAtMs: 123,
            handlerGeneration: nil
        )
        XCTAssertEqual(restoreEvent.eventName, "nuxStoreRequest")
        let restorePayload = restoreEvent.payloadDictionary()
        XCTAssertEqual(restorePayload["operation"] as? String, "restore")
        XCTAssertNil(restorePayload["productId"])
        XCTAssertNil(restorePayload["handlerGeneration"])

        let purchaseEvent = NuxBridgeEvent.storePurchase(
            sessionId: "sess-1",
            requestId: "req-3",
            productId: "pro_monthly",
            expiresAtMs: 456,
            handlerGeneration: nil
        )
        XCTAssertEqual(purchaseEvent.payloadDictionary()["operation"] as? String, "purchase")
        XCTAssertEqual(purchaseEvent.payloadDictionary()["productId"] as? String, "pro_monthly")

        // Outcomes
        let exitedPayload = NuxBridgeEvent.outcome(sessionId: "sess-1", outcome: .exited).payloadDictionary()
        XCTAssertEqual(exitedPayload["kind"] as? String, "exited")

        let dismissedPayload = NuxBridgeEvent.outcome(
            sessionId: "sess-1",
            outcome: .dismissed(reason: "user_closed")
        ).payloadDictionary()
        XCTAssertEqual(dismissedPayload["kind"] as? String, "dismissed")
        XCTAssertEqual(dismissedPayload["reason"] as? String, "user_closed")

        let failedPayload = NuxBridgeEvent.outcome(
            sessionId: "sess-1",
            outcome: .failed(.invalidSignature("bad sig"))
        ).payloadDictionary()
        XCTAssertEqual(failedPayload["kind"] as? String, "failed")
        XCTAssertEqual(failedPayload["errorCode"] as? String, "invalidSignature")
        XCTAssertEqual(failedPayload["errorMessage"] as? String, "Invalid Nux bundle signature: bad sig")

        // Intrinsic size
        let sizeEvent = NuxBridgeEvent.intrinsicSize(sessionId: "sess-1", width: 320, height: 180)
        XCTAssertEqual(sizeEvent.eventName, "nuxIntrinsicSize")
        let sizePayload = try NuxBridgeWire.parseJSONObject(try sizeEvent.payloadJSONString(), label: "size")
        XCTAssertEqual(sizePayload["sessionId"] as? String, "sess-1")
        XCTAssertEqual(sizePayload["width"] as? Double, 320)
        XCTAssertEqual(sizePayload["height"] as? Double, 180)
    }

    // MARK: - Session Start & Error Code Mapping

    func testParseSessionStartFullPayload() throws {
        let json = """
        {
          "sessionId": "s-42",
          "source": {
            "kind": "app_bundle",
            "name": "Welcome"
          },
          "resources": {
            "user_name": {"t": "string", "v": "Ada"}
          },
          "startEvent": "onboarding_open",
          "startArguments": {
            "step": {"t": "number", "v": 1}
          },
          "presentationMode": "native_modals",
          "colorScheme": "dark",
          "persistencePath": "/tmp/checkpoint.bin",
          "useDefaultAppAdapter": false,
          "storeMode": "custom",
          "sendKeys": [{"name": "log_event"}],
          "sourceKeys": [{"library": "acme/auth", "name": "token"}],
          "handlerGeneration": 3
        }
        """
        let parsed = try NuxBridgeWire.parseSessionStart(json)
        XCTAssertEqual(parsed.sessionId, "s-42")
        XCTAssertEqual(parsed.bundle, .appBundle(named: "Welcome", in: .main))
        XCTAssertEqual(parsed.resources, ["user_name": .string("Ada")])
        XCTAssertEqual(parsed.startEvent, "onboarding_open")
        XCTAssertEqual(parsed.startArguments, ["step": .number(1)])
        XCTAssertEqual(parsed.presentationMode, .nativeModals)
        XCTAssertEqual(parsed.colorScheme, .dark)
        XCTAssertEqual(parsed.persistenceURL, URL(fileURLWithPath: "/tmp/checkpoint.bin"))
        XCTAssertEqual(parsed.useDefaultAppAdapter, false)
        XCTAssertEqual(parsed.storeMode, .custom)
        XCTAssertEqual(parsed.orderedExternKeys, [
            NuxExternKey(library: nil, name: "log_event"),
            NuxExternKey(library: "acme/auth", name: "token"),
        ])
        XCTAssertEqual(parsed.handlerGeneration, 3)
    }

    func testErrorCodeAndMessageMapping() {
        let bridgeFailure = NuxBridgeFailure(code: "unsupportedOperation", message: "Not supported.")
        XCTAssertEqual(NuxBridgeWire.errorCodeAndMessage(bridgeFailure).code, "unsupportedOperation")
        XCTAssertEqual(NuxBridgeWire.errorCodeAndMessage(bridgeFailure).message, "Not supported.")

        let nuxErrors: [(NuxError, String)] = [
            (.invalidPublicKey("bad"), "invalidPublicKey"),
            (.invalidTrustPolicy("bad"), "invalidTrustPolicy"),
            (.bundleNotFound("missing"), "bundleNotFound"),
            (.outsideAppBundle("escaped"), "outsideAppBundle"),
            (.symlinkRejected("link"), "symlinkRejected"),
            (.invalidURL("bad"), "invalidURL"),
            (.redirectBlocked("redir"), "redirectBlocked"),
            (.offline("down"), "offline"),
            (.networkError("net"), "networkError"),
            (.httpStatus(500, "err"), "httpStatus"),
            (.missingSignature, "missingSignature"),
            (.invalidSignature("sig"), "invalidSignature"),
            (.invalidManifest("man"), "invalidManifest"),
            (.unsupportedPlanFormat(required: 2, supported: 1), "unsupportedPlanFormat"),
            (.unsupportedEngineApi(required: 2, supported: 1), "unsupportedEngineApi"),
            (.bundleIdMismatch(expected: "a", actual: "b"), "bundleIdMismatch"),
            (.versionTooLow(minimum: 2, actual: 1), "versionTooLow"),
            (.rollbackRejected(bundleId: "a", highestVersion: 2, candidateVersion: 1), "rollbackRejected"),
            (.expired(expiresAt: "2026-01-01"), "expired"),
            (.invalidArchive("zip"), "invalidArchive"),
            (.limitExceeded(what: "size", limit: 1, actual: 2), "limitExceeded"),
            (.integrityMismatch(path: "a", reason: "sha"), "integrityMismatch"),
            (.invalidShaderAsset(path: "s", reason: "bad"), "invalidShaderAsset"),
            (.untrustedFeature("shader"), "untrustedFeature"),
            (.cacheCorrupt("corrupt"), "cacheCorrupt"),
            (.cacheMiss("miss"), "cacheMiss"),
            (.invalidValue("val"), "invalidValue"),
            (.ioError("io"), "ioError"),
            (.startFailed("start"), "startFailed"),
            (.machineFault(code: "machine.trap", detail: "trap"), "machine.trap"),
            (.unsupportedPlatform("macOS"), "unsupportedPlatform"),
        ]
        for (error, expectedCode) in nuxErrors {
            let mapped = NuxBridgeWire.errorCodeAndMessage(error)
            XCTAssertEqual(mapped.code, expectedCode)
            XCTAssertFalse(mapped.message.isEmpty)
        }

        let codedNSError = NSError(
            domain: "ai.nuxie.test",
            code: 7,
            userInfo: ["code": "customCode", NSLocalizedDescriptionKey: "Custom error."]
        )
        XCTAssertEqual(NuxBridgeWire.errorCodeAndMessage(codedNSError).code, "customCode")
        XCTAssertEqual(NuxBridgeWire.errorCodeAndMessage(codedNSError).message, "Custom error.")

        struct GenericError: LocalizedError {
            var errorDescription: String? { "Generic failure" }
        }
        XCTAssertEqual(NuxBridgeWire.errorCodeAndMessage(GenericError()).code, "nuxError")
        XCTAssertEqual(NuxBridgeWire.errorCodeAndMessage(GenericError()).message, "Generic failure")
    }

    // MARK: - NuxStandaloneBridgeCore Continuation Lifecycle

    func testExternAndStoreContinuationsCompleteViaJSONAndTypedMethods() async throws {
        let collector = EventCollector()
        let core = NuxStandaloneBridgeCore(
            options: NuxStandaloneBridgeOptions(
                bridgeLabel: "Test",
                trackHandlerGenerations: true
            )
        )
        core.setEventSink { [weak core] event in
            collector.append(event)
            guard let core else { return false }
            switch event {
            case .externCall(_, let requestId, _, _, let name, _, _, _, _):
                if name == "json_ok" {
                    core.completeExternCall(
                        requestId: requestId,
                        resultJson: #"{"kind":"ok","value":{"t":"string","v":"hello"}}"#
                    )
                } else if name == "typed_fields" {
                    core.completeExternCall(requestId: requestId, result: .fields([.number(9)]))
                } else {
                    core.completeExternCall(requestId: requestId, resultJson: "{malformed")
                }
            case .storeProduct(_, let requestId, let productId, _, _):
                core.completeStoreProduct(
                    requestId: requestId,
                    responseJson: """
                    {"found":true,"product":{"id":"\(productId)","title":"Pro","price":"$9.99","period":"month","owned":false}}
                    """
                )
            case .storeHas(_, let requestId, _, _, _):
                core.completeStoreHas(requestId: requestId, responseJson: #"{"owned":true}"#)
            case .storePurchase(_, let requestId, _, _, _):
                core.completeStoreStatus(requestId: requestId, status: "completed")
            case .storeRestore(_, let requestId, _, _):
                core.completeStoreStatus(requestId: requestId, status: .canceled)
            case .outcome, .intrinsicSize:
                break
            }
            return true
        }

        // Update handler generation and confirm outgoing events carry it
        try core.updateHandlers(
            sessionId: "s1",
            handlersJson: #"{"sendKeys":[],"sourceKeys":[],"handlerGeneration":4}"#
        )

        let jsonReply = await core.invokeExtern(
            sessionId: "s1",
            kind: "source",
            key: NuxExternKey(library: "acme/x", name: "json_ok"),
            arguments: ["a": .number(1)]
        )
        XCTAssertEqual(jsonReply, .ok(.string("hello")))

        let typedReply = await core.invokeExtern(
            sessionId: "s1",
            kind: "send",
            key: NuxExternKey(library: nil, name: "typed_fields"),
            arguments: [:]
        )
        XCTAssertEqual(typedReply, .fields([.number(9)]))

        let malformedReply = await core.invokeExtern(
            sessionId: "s1",
            kind: "source",
            key: NuxExternKey(library: nil, name: "bad_json"),
            arguments: [:]
        )
        if case .failure(let code, let reason, _) = malformedReply {
            XCTAssertEqual(code, .shape)
            XCTAssertEqual(reason, "invalid_extern_result")
        } else {
            XCTFail("Expected .failure(.shape) for malformed reply, got \(malformedReply)")
        }

        let storeDelegate = try XCTUnwrap(core.makeStoreDelegate(sessionId: "s1", storeMode: .custom))
        let product = try await storeDelegate.product(id: "pro_month")
        XCTAssertEqual(product?.id, "pro_month")
        XCTAssertEqual(product?.price, "$9.99")

        let owned = try await storeDelegate.has(id: "pro_month")
        XCTAssertTrue(owned)

        let purchaseStatus = await storeDelegate.purchase(productId: "pro_month")
        XCTAssertEqual(purchaseStatus, .completed)

        let restoreStatus = await storeDelegate.restore()
        XCTAssertEqual(restoreStatus, .canceled)

        let emitted = collector.snapshot()
        XCTAssertEqual(emitted.count, 7)
        if case .externCall(_, _, _, _, _, _, _, _, let gen) = emitted[0] {
            XCTAssertEqual(gen, 4)
        } else {
            XCTFail("Expected first event to be .externCall with handlerGeneration == 4")
        }
    }

    func testDetachedOrRejectingSinkFailsFastWithoutHanging() async {
        // Case 1: No event sink attached at all
        let unattached = NuxStandaloneBridgeCore(
            options: NuxStandaloneBridgeOptions(
                bridgeLabel: "DetachedTest",
                externTimeoutNanoseconds: 30_000_000_000,
                storeLookupTimeoutNanoseconds: 30_000_000_000,
                storePurchaseTimeoutNanoseconds: 120_000_000_000
            )
        )
        let externRes = await unattached.invokeExtern(
            sessionId: "s-none",
            kind: "source",
            key: NuxExternKey(name: "ping"),
            arguments: [:]
        )
        if case .failure(let code, let reason, _) = externRes {
            XCTAssertEqual(code, .refused)
            XCTAssertEqual(reason, "bridge_invalidated")
        } else {
            XCTFail("Expected fail-fast refusal, got \(externRes)")
        }

        // Case 2: Event sink returns false (e.g. transport outbox full / listener detached)
        let rejecting = NuxStandaloneBridgeCore(
            eventSink: { _ in false },
            options: NuxStandaloneBridgeOptions(
                bridgeLabel: "Unreal",
                externTimeoutNanoseconds: 30_000_000_000,
                storeLookupTimeoutNanoseconds: 30_000_000_000,
                storePurchaseTimeoutNanoseconds: 120_000_000_000,
                sinkRejectedReason: "outbox_full",
                sinkRejectedMessage: "Outbox full."
            )
        )
        let rejectedExtern = await rejecting.invokeExtern(
            sessionId: "s-full",
            kind: "source",
            key: NuxExternKey(name: "ping"),
            arguments: [:]
        )
        XCTAssertEqual(
            rejectedExtern,
            .failure(code: .refused, reason: "outbox_full", message: "Outbox full.")
        )

        do {
            _ = try await rejecting.requestStoreProduct(sessionId: "s-full", productId: "sku1")
            XCTFail("Expected storeProduct to throw on sink rejection")
        } catch let error as NuxStoreError {
            XCTAssertEqual(error, .other("outbox_full"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        do {
            _ = try await rejecting.requestStoreHas(sessionId: "s-full", productId: "sku1")
            XCTFail("Expected storeHas to throw on sink rejection")
        } catch let error as NuxStoreError {
            XCTAssertEqual(error, .other("outbox_full"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let rejectedPurchase = await rejecting.requestStoreStatus(
            sessionId: "s-full",
            operation: "purchase",
            productId: "sku1"
        )
        XCTAssertEqual(rejectedPurchase, .failed)
    }

    func testCancelAllImmediatelyResumesAllPendingContinuations() async {
        let barrier = BarrierCounter(target: 4)
        let core = NuxStandaloneBridgeCore(
            eventSink: { _ in
                barrier.increment()
                return true
            },
            options: NuxStandaloneBridgeOptions(bridgeLabel: "CancelTest")
        )

        async let externTask = core.invokeExtern(
            sessionId: "s-cancel",
            kind: "source",
            key: NuxExternKey(name: "wait"),
            arguments: [:]
        )
        async let productTask: Result<NuxStoreProduct?, Error> = {
            do { return .success(try await core.requestStoreProduct(sessionId: "s-cancel", productId: "sku")) }
            catch { return .failure(error) }
        }()
        async let hasTask: Result<Bool, Error> = {
            do { return .success(try await core.requestStoreHas(sessionId: "s-cancel", productId: "sku")) }
            catch { return .failure(error) }
        }()
        async let statusTask = core.requestStoreStatus(
            sessionId: "s-cancel",
            operation: "purchase",
            productId: "sku"
        )

        await barrier.wait()

        core.cancelAll(reason: "host_shutdown")

        let (externResult, productResult, hasResult, statusResult) = await (
            externTask,
            productTask,
            hasTask,
            statusTask
        )

        XCTAssertEqual(
            externResult,
            .failure(code: .refused, reason: "host_shutdown", message: "CancelTest bridge detached.")
        )
        if case .failure(let error) = productResult {
            XCTAssertEqual(error as? NuxStoreError, .other("host_shutdown"))
        } else {
            XCTFail("Expected product failure")
        }
        if case .failure(let error) = hasResult {
            XCTAssertEqual(error as? NuxStoreError, .other("host_shutdown"))
        } else {
            XCTFail("Expected has failure")
        }
        XCTAssertEqual(statusResult, .failed)
    }

    func testPendingRequestsTimeoutCleanly() async {
        let core = NuxStandaloneBridgeCore(
            eventSink: { _ in true },
            options: NuxStandaloneBridgeOptions(
                bridgeLabel: "TimeoutTest",
                externTimeoutNanoseconds: 50_000_000,
                storeLookupTimeoutNanoseconds: 50_000_000,
                storePurchaseTimeoutNanoseconds: 50_000_000
            )
        )

        let externResult = await core.invokeExtern(
            sessionId: "s-timeout",
            kind: "source",
            key: NuxExternKey(library: "acme/x", name: "slow"),
            arguments: [:]
        )
        XCTAssertEqual(
            externResult,
            .failure(
                code: .timeout,
                reason: "extern_timeout",
                message: "TimeoutTest handler for acme/x::slow timed out."
            )
        )

        do {
            _ = try await core.requestStoreProduct(sessionId: "s-timeout", productId: "sku")
            XCTFail("Expected timeout")
        } catch let error as NuxStoreError {
            XCTAssertEqual(error, .timeout)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let status = await core.requestStoreStatus(sessionId: "s-timeout", operation: "restore", productId: nil)
        XCTAssertEqual(status, .failed)
    }

    func testMultiEmitterUnregisterCancelsOnlyDetachedEmitterWhenOtherRemains() async {
        let collectorA = EventCollector()
        let collectorB = EventCollector()
        let core = NuxStandaloneBridgeCore()
        let tokenA = core.registerEmitter { event in
            collectorA.append(event)
            return true
        }
        let tokenB = core.registerEmitter { [weak core] event in
            collectorB.append(event)
            if case .externCall(_, let reqId, _, _, _, _, _, _, _) = event {
                core?.completeExternCall(requestId: reqId, result: .ok(.string("from-b")))
            }
            return true
        }

        // Unregistering tokenA while tokenB remains active must NOT cancelAll tokenB!
        core.unregisterEmitter(tokenA)

        let reply = await core.invokeExtern(
            sessionId: "s-b",
            kind: "source",
            key: NuxExternKey(name: "echo"),
            arguments: [:]
        )
        XCTAssertEqual(reply, .ok(.string("from-b")))
        XCTAssertTrue(collectorA.snapshot().isEmpty)
        XCTAssertEqual(collectorB.snapshot().count, 1)

        core.unregisterEmitter(tokenB)
        let afterAllUnregistered = await core.invokeExtern(
            sessionId: "s-b",
            kind: "source",
            key: NuxExternKey(name: "echo"),
            arguments: [:]
        )
        if case .failure(let code, let reason, _) = afterAllUnregistered {
            XCTAssertEqual(code, .refused)
            XCTAssertEqual(reason, "bridge_invalidated")
        } else {
            XCTFail("Expected refusal after all emitters unregistered")
        }
    }

    // MARK: - iOS UIKit Lifecycle Tests

    #if os(iOS) && !targetEnvironment(macCatalyst) && canImport(UIKit)
    @MainActor
    func testModalPresentRejectsInlineOnlyAndCanceledBeforePresent() async {
        let core = NuxStandaloneBridgeCore(eventSink: { _ in true })
        let inlineOnlyPayload = """
        {
          "sessionId": "modal-inline-only",
          "source": {"kind": "app_bundle", "name": "Missing"},
          "presentationMode": "inline_only"
        }
        """
        XCTAssertThrowsError(try core.present(startPayloadJson: inlineOnlyPayload)) { error in
            XCTAssertEqual(NuxBridgeWire.errorCodeAndMessage(error).code, "unsupportedOperation")
        }

        // Dismiss with present_timeout before present starts must abort subsequent present
        await core.dismiss(sessionId: "modal-timeout-1", reason: "present_timeout")
        let validPayload = """
        {
          "sessionId": "modal-timeout-1",
          "source": {"kind": "app_bundle", "name": "Missing"}
        }
        """
        XCTAssertThrowsError(try core.present(startPayloadJson: validPayload)) { error in
            XCTAssertEqual(NuxBridgeWire.errorCodeAndMessage(error).code, "operationTimeout")
        }
    }

    @MainActor
    func testInlineSessionInvalidationAndMountDisposeLifecycle() throws {
        let collector = EventCollector()
        let core = NuxStandaloneBridgeCore(
            options: NuxStandaloneBridgeOptions(emitIntrinsicSizeEvents: true)
        )
        let token = core.registerEmitter { event in
            collector.append(event)
            return true
        }

        // Invalidate an inline session before mountInlineView -> rejected with runtimeDetached
        core.registerInlineSession(sessionId: "inline-stale", emitterToken: token)
        core.unregisterEmitter(token)
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 240))
        let stalePayload = """
        {
          "sessionId": "inline-stale",
          "source": {"kind": "app_bundle", "name": "Missing"}
        }
        """
        XCTAssertThrowsError(try core.mountInlineView(payloadJson: stalePayload, in: container)) { error in
            XCTAssertEqual(NuxBridgeWire.errorCodeAndMessage(error).code, "runtimeDetached")
        }

        // Fresh emitter + inline mount + layout size callback + unmount
        let liveToken = core.registerEmitter { event in
            collector.append(event)
            return true
        }
        core.registerInlineSession(sessionId: "inline-live", emitterToken: liveToken)

        let sizeCollector = SizeCollector()
        let livePayload = """
        {
          "sessionId": "inline-live",
          "source": {"kind": "app_bundle", "name": "Missing"}
        }
        """
        let mountedId = try core.mountInlineView(
            payloadJson: livePayload,
            in: container,
            emitterToken: liveToken,
            onSizeChange: { size in
                sizeCollector.append(size)
            }
        )
        XCTAssertEqual(mountedId, "inline-live")
        XCTAssertEqual(container.subviews.count, 1)

        container.subviews.first?.layoutIfNeeded()
        container.subviews.first?.setNeedsLayout()
        container.subviews.first?.layoutIfNeeded()

        XCTAssertEqual(sizeCollector.snapshot(), [CGSize(width: 320, height: 240)])
        XCTAssertTrue(collector.snapshot().contains(
            .intrinsicSize(sessionId: "inline-live", width: 320, height: 240)
        ))

        core.unmountInlineView(sessionId: "inline-live")
        XCTAssertTrue(container.subviews.isEmpty)
        core.unregisterEmitter(liveToken)
    }
    #endif
}
