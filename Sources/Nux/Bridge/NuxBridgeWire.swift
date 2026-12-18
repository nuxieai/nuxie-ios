import Foundation

/// Structured failure surfaced across standalone Nux wrapper bridge boundaries.
public struct NuxBridgeFailure: LocalizedError, Sendable, Equatable, Hashable {
    public let code: String
    public let message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }

    public var errorDescription: String? { message }
}

/// Store adapter selection serialized by standalone wrapper SDKs.
public enum NuxBridgeStoreMode: String, Sendable, Equatable, Hashable {
    /// Built-in StoreKit 2 standalone adapter (`NuxStoreKitAdapter`).
    case `default` = "default"
    /// Disable `nux/store` handling completely.
    case disabled = "disabled"
    /// Route `nux/store` lookups and purchases through host bridge events.
    case custom = "custom"
}

/// Typed outbound event emitted by `NuxStandaloneBridgeCore` to host wrapper runtimes.
///
/// JSON-transport wrappers (React Native, Unity, Godot, Unreal) can call
/// `envelopeJSONString(stringifyInt64:)` or `payloadJSONString(stringifyInt64:)`
/// for exact wire serialization, while typed-transport wrappers (Flutter Pigeon)
/// can switch directly on the enum cases without reparsing JSON.
public enum NuxBridgeEvent: Sendable, Equatable {
    case externCall(
        sessionId: String,
        requestId: String,
        kind: String,
        library: String?,
        name: String,
        awaited: Bool,
        arguments: [String: NuxValue],
        expiresAtMs: Int64?,
        handlerGeneration: Int?
    )
    case storeProduct(
        sessionId: String,
        requestId: String,
        productId: String,
        expiresAtMs: Int64?,
        handlerGeneration: Int?
    )
    case storeHas(
        sessionId: String,
        requestId: String,
        productId: String,
        expiresAtMs: Int64?,
        handlerGeneration: Int?
    )
    case storePurchase(
        sessionId: String,
        requestId: String,
        productId: String,
        expiresAtMs: Int64?,
        handlerGeneration: Int?
    )
    case storeRestore(
        sessionId: String,
        requestId: String,
        expiresAtMs: Int64?,
        handlerGeneration: Int?
    )
    case outcome(sessionId: String, outcome: NuxOutcome)
    case intrinsicSize(sessionId: String, width: Double, height: Double)

    /// Session identifier associated with this event.
    public var sessionId: String {
        switch self {
        case .externCall(let sessionId, _, _, _, _, _, _, _, _),
             .storeProduct(let sessionId, _, _, _, _),
             .storeHas(let sessionId, _, _, _, _),
             .storePurchase(let sessionId, _, _, _, _),
             .storeRestore(let sessionId, _, _, _),
             .outcome(let sessionId, _),
             .intrinsicSize(let sessionId, _, _):
            return sessionId
        }
    }

    /// Canonical wire event name used across standalone wrapper transports.
    public var eventName: String {
        switch self {
        case .externCall:
            return "nuxExternCall"
        case .storeProduct, .storeHas, .storePurchase, .storeRestore:
            return "nuxStoreRequest"
        case .outcome:
            return "nuxOutcome"
        case .intrinsicSize:
            return "nuxIntrinsicSize"
        }
    }

    /// Encodes the event's `payload` dictionary for JSON-based transports.
    public func payloadDictionary(stringifyInt64: Bool = false) -> [String: Any] {
        switch self {
        case .externCall(
            let sessionId,
            let requestId,
            let kind,
            let library,
            let name,
            let awaited,
            let arguments,
            let expiresAtMs,
            let handlerGeneration
        ):
            var payload: [String: Any] = [
                "requestId": requestId,
                "sessionId": sessionId,
                "kind": kind,
                "name": name,
                "awaited": awaited,
                "arguments": NuxBridgeWire.encodeValueMap(arguments, stringifyInt64: stringifyInt64),
            ]
            if let library {
                payload["library"] = library
            }
            if let expiresAtMs {
                payload["expiresAtMs"] = expiresAtMs
            }
            if let handlerGeneration {
                payload["handlerGeneration"] = handlerGeneration
            }
            return payload

        case .storeProduct(let sessionId, let requestId, let productId, let expiresAtMs, let handlerGeneration):
            var payload: [String: Any] = [
                "requestId": requestId,
                "sessionId": sessionId,
                "operation": "product",
                "productId": productId,
            ]
            if let expiresAtMs {
                payload["expiresAtMs"] = expiresAtMs
            }
            if let handlerGeneration {
                payload["handlerGeneration"] = handlerGeneration
            }
            return payload

        case .storeHas(let sessionId, let requestId, let productId, let expiresAtMs, let handlerGeneration):
            var payload: [String: Any] = [
                "requestId": requestId,
                "sessionId": sessionId,
                "operation": "has",
                "productId": productId,
            ]
            if let expiresAtMs {
                payload["expiresAtMs"] = expiresAtMs
            }
            if let handlerGeneration {
                payload["handlerGeneration"] = handlerGeneration
            }
            return payload

        case .storePurchase(let sessionId, let requestId, let productId, let expiresAtMs, let handlerGeneration):
            var payload: [String: Any] = [
                "requestId": requestId,
                "sessionId": sessionId,
                "operation": "purchase",
                "productId": productId,
            ]
            if let expiresAtMs {
                payload["expiresAtMs"] = expiresAtMs
            }
            if let handlerGeneration {
                payload["handlerGeneration"] = handlerGeneration
            }
            return payload

        case .storeRestore(let sessionId, let requestId, let expiresAtMs, let handlerGeneration):
            var payload: [String: Any] = [
                "requestId": requestId,
                "sessionId": sessionId,
                "operation": "restore",
            ]
            if let expiresAtMs {
                payload["expiresAtMs"] = expiresAtMs
            }
            if let handlerGeneration {
                payload["handlerGeneration"] = handlerGeneration
            }
            return payload

        case .outcome(let sessionId, let outcome):
            return NuxBridgeWire.encodeOutcomePayload(sessionId: sessionId, outcome: outcome)

        case .intrinsicSize(let sessionId, let width, let height):
            return [
                "sessionId": sessionId,
                "width": width.isFinite ? width : 0.0,
                "height": height.isFinite ? height : 0.0,
            ]
        }
    }

    /// Serializes `payloadDictionary(stringifyInt64:)` as a UTF-8 JSON object string.
    public func payloadJSONString(stringifyInt64: Bool = false) throws -> String {
        try NuxBridgeWire.encodeJSONString(payloadDictionary(stringifyInt64: stringifyInt64))
    }

    /// Wraps `payloadDictionary(stringifyInt64:)` in the canonical standalone envelope:
    /// `{"standalone": true, "name": eventName, "payload": ...}`.
    public func envelopeDictionary(stringifyInt64: Bool = false) -> [String: Any] {
        [
            "standalone": true,
            "name": eventName,
            "payload": payloadDictionary(stringifyInt64: stringifyInt64),
        ]
    }

    /// Serializes `envelopeDictionary(stringifyInt64:)` as a UTF-8 JSON object string.
    public func envelopeJSONString(stringifyInt64: Bool = false) throws -> String {
        try NuxBridgeWire.encodeJSONString(envelopeDictionary(stringifyInt64: stringifyInt64))
    }
}

/// Parsed standalone session-start payload decoded from a wrapper host.
public struct NuxBridgeSessionStart: Sendable, Equatable {
    public let sessionId: String
    public let bundle: NuxBundle
    public let resources: [String: NuxValue]
    public let startEvent: String?
    public let startArguments: [String: NuxValue]
    public let presentationMode: NuxPresentationMode
    public let colorScheme: NuxColorSchemeMode
    public let persistenceURL: URL?
    public let useDefaultAppAdapter: Bool
    public let storeMode: NuxBridgeStoreMode
    public let sendKeys: [NuxExternKey]
    public let sourceKeys: [NuxExternKey]
    public let handlerGeneration: Int?

    public init(
        sessionId: String,
        bundle: NuxBundle,
        resources: [String: NuxValue] = [:],
        startEvent: String? = nil,
        startArguments: [String: NuxValue] = [:],
        presentationMode: NuxPresentationMode = .automatic,
        colorScheme: NuxColorSchemeMode = .system,
        persistenceURL: URL? = nil,
        useDefaultAppAdapter: Bool = true,
        storeMode: NuxBridgeStoreMode = .default,
        sendKeys: [NuxExternKey] = [],
        sourceKeys: [NuxExternKey] = [],
        handlerGeneration: Int? = nil
    ) {
        self.sessionId = sessionId
        self.bundle = bundle
        self.resources = resources
        self.startEvent = startEvent
        self.startArguments = startArguments
        self.presentationMode = presentationMode
        self.colorScheme = colorScheme
        self.persistenceURL = persistenceURL
        self.useDefaultAppAdapter = useDefaultAppAdapter
        self.storeMode = storeMode
        self.sendKeys = sendKeys
        self.sourceKeys = sourceKeys
        self.handlerGeneration = handlerGeneration
    }

    /// Union of `sendKeys` and `sourceKeys` preserving first-seen order.
    public var orderedExternKeys: [NuxExternKey] {
        NuxBridgeWire.uniqueOrderedKeys(sendKeys, sourceKeys)
    }
}

/// Parsed standalone handler/adapter update payload decoded from a wrapper host.
public struct NuxBridgeHandlerUpdate: Sendable, Equatable {
    public let sendKeys: [NuxExternKey]
    public let sourceKeys: [NuxExternKey]
    public let useDefaultAppAdapter: Bool?
    public let storeMode: NuxBridgeStoreMode?
    public let handlerGeneration: Int?

    public init(
        sendKeys: [NuxExternKey] = [],
        sourceKeys: [NuxExternKey] = [],
        useDefaultAppAdapter: Bool? = nil,
        storeMode: NuxBridgeStoreMode? = nil,
        handlerGeneration: Int? = nil
    ) {
        self.sendKeys = sendKeys
        self.sourceKeys = sourceKeys
        self.useDefaultAppAdapter = useDefaultAppAdapter
        self.storeMode = storeMode
        self.handlerGeneration = handlerGeneration
    }

    /// Union of `sendKeys` and `sourceKeys` preserving first-seen order.
    public var orderedExternKeys: [NuxExternKey] {
        NuxBridgeWire.uniqueOrderedKeys(sendKeys, sourceKeys)
    }
}

/// Canonical JSON wire codecs shared by all Apple standalone Nux wrapper SDKs
/// (React Native, Flutter, Unity, Godot, Unreal Engine).
public enum NuxBridgeWire {
    /// Maximum allowed nesting depth for tagged `NuxValue` payloads (matches `NuxValue.toResourceJSON`).
    public static let maxValueNestingDepth: Int = 64

    // MARK: - JSON Framing

    /// Decodes a UTF-8 JSON object string into a dictionary, throwing `NuxBridgeFailure("invalidValue", ...)` on failure.
    public static func parseJSONObject(_ raw: String, label: String) throws -> [String: Any] {
        guard let data = raw.data(using: .utf8) else {
            throw NuxBridgeFailure(code: "invalidValue", message: "Expected UTF-8 JSON object for \(label).")
        }
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw NuxBridgeFailure(code: "invalidValue", message: "Expected JSON object for \(label).")
        }
        guard let object = parsed as? [String: Any] else {
            throw NuxBridgeFailure(code: "invalidValue", message: "Expected JSON object for \(label).")
        }
        return object
    }

    /// Encodes a valid JSON object or array into a UTF-8 JSON string without raising Objective-C exceptions.
    public static func encodeJSONString(_ object: Any) throws -> String {
        guard JSONSerialization.isValidJSONObject(object) else {
            throw NuxBridgeFailure(code: "invalidValue", message: "Value is not a valid JSON object.")
        }
        let data: Data
        do {
            data = try JSONSerialization.data(withJSONObject: object, options: [])
        } catch {
            throw NuxBridgeFailure(code: "invalidValue", message: "Failed encoding JSON payload: \(error.localizedDescription)")
        }
        guard let string = String(data: data, encoding: .utf8) else {
            throw NuxBridgeFailure(code: "invalidValue", message: "Failed encoding JSON payload as UTF-8.")
        }
        return string
    }

    // MARK: - Session & Handler Payloads

    /// Parses a standalone session-start JSON string into a `NuxBridgeSessionStart`.
    public static func parseSessionStart(
        _ payloadJson: String,
        in bundle: Bundle = .main,
        flutterAssetResolver: ((String, String?) -> String)? = nil
    ) throws -> NuxBridgeSessionStart {
        let payload = try parseJSONObject(payloadJson, label: "startPayload")
        return try parseSessionStart(payload, in: bundle, flutterAssetResolver: flutterAssetResolver)
    }

    /// Parses a standalone session-start dictionary into a `NuxBridgeSessionStart`.
    public static func parseSessionStart(
        _ payload: [String: Any],
        in bundle: Bundle = .main,
        flutterAssetResolver: ((String, String?) -> String)? = nil
    ) throws -> NuxBridgeSessionStart {
        guard let sessionId = payload["sessionId"] as? String, !sessionId.isEmpty else {
            throw NuxBridgeFailure(code: "invalidArgument", message: "Missing standalone sessionId.")
        }
        guard let sourceObject = payload["source"] as? [String: Any] else {
            throw NuxBridgeFailure(code: "invalidArgument", message: "Missing standalone source.")
        }
        let resolvedBundle = try parseBundle(
            sourceObject,
            in: bundle,
            flutterAssetResolver: flutterAssetResolver
        )
        let resources: [String: NuxValue]
        if let rawResources = payload["resources"], !(rawResources is NSNull) {
            guard let dict = rawResources as? [String: Any] else {
                throw NuxBridgeFailure(code: "invalidValue", message: "Expected object for resources.")
            }
            resources = try parseValueMap(dict)
        } else {
            resources = [:]
        }

        let startEvent: String?
        if let rawStartEvent = payload["startEvent"], !(rawStartEvent is NSNull) {
            guard let event = rawStartEvent as? String else {
                throw NuxBridgeFailure(code: "invalidArgument", message: "Expected string for startEvent.")
            }
            startEvent = event.isEmpty ? nil : event
        } else {
            startEvent = nil
        }

        let startArguments: [String: NuxValue]
        if let rawStartArgs = payload["startArguments"], !(rawStartArgs is NSNull) {
            guard let dict = rawStartArgs as? [String: Any] else {
                throw NuxBridgeFailure(code: "invalidValue", message: "Expected object for startArguments.")
            }
            startArguments = try parseValueMap(dict)
        } else {
            startArguments = [:]
        }

        let presentationMode = try parsePresentationMode(
            try parseOptionalString(payload["presentationMode"], field: "presentationMode")
        )
        let colorScheme = try parseColorScheme(
            try parseOptionalString(payload["colorScheme"], field: "colorScheme")
        )
        let persistencePath = try parseOptionalString(payload["persistencePath"], field: "persistencePath")
        let persistenceURL = persistencePath.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
        let useDefaultAppAdapter = try parseStrictBool(
            payload["useDefaultAppAdapter"],
            field: "useDefaultAppAdapter",
            defaultValue: true
        )
        let storeMode = try parseStoreMode(
            try parseOptionalString(payload["storeMode"], field: "storeMode")
        )
        let sendKeys = try parseExternKeys(payload["sendKeys"])
        let sourceKeys = try parseExternKeys(payload["sourceKeys"])
        let handlerGeneration = try parseOptionalStrictInt(payload["handlerGeneration"], field: "handlerGeneration")

        return NuxBridgeSessionStart(
            sessionId: sessionId,
            bundle: resolvedBundle,
            resources: resources,
            startEvent: startEvent,
            startArguments: startArguments,
            presentationMode: presentationMode,
            colorScheme: colorScheme,
            persistenceURL: persistenceURL,
            useDefaultAppAdapter: useDefaultAppAdapter,
            storeMode: storeMode,
            sendKeys: sendKeys,
            sourceKeys: sourceKeys,
            handlerGeneration: handlerGeneration
        )
    }

    /// Parses a standalone handler update JSON string into a `NuxBridgeHandlerUpdate`.
    public static func parseHandlerUpdate(_ handlersJson: String) throws -> NuxBridgeHandlerUpdate {
        let object = try parseJSONObject(handlersJson, label: "handlers")
        return try parseHandlerUpdate(object)
    }

    /// Parses a standalone handler update dictionary into a `NuxBridgeHandlerUpdate`.
    public static func parseHandlerUpdate(_ object: [String: Any]) throws -> NuxBridgeHandlerUpdate {
        let sendKeys = try parseExternKeys(object["sendKeys"])
        let sourceKeys = try parseExternKeys(object["sourceKeys"])
        let useDefaultAppAdapter = try parseOptionalStrictBool(
            object["useDefaultAppAdapter"],
            field: "useDefaultAppAdapter"
        )
        let storeMode: NuxBridgeStoreMode?
        if let rawStoreMode = try parseOptionalString(object["storeMode"], field: "storeMode") {
            storeMode = try parseStoreMode(rawStoreMode)
        } else {
            storeMode = nil
        }
        let handlerGeneration = try parseOptionalStrictInt(object["handlerGeneration"], field: "handlerGeneration")
        return NuxBridgeHandlerUpdate(
            sendKeys: sendKeys,
            sourceKeys: sourceKeys,
            useDefaultAppAdapter: useDefaultAppAdapter,
            storeMode: storeMode,
            handlerGeneration: handlerGeneration
        )
    }

    // MARK: - Source / Bundle & Policies

    /// Parses a wrapper `NuxSource` wire dictionary into a `NuxBundle`.
    public static func parseBundle(
        _ dict: [String: Any],
        in bundle: Bundle = .main,
        flutterAssetResolver: ((String, String?) -> String)? = nil
    ) throws -> NuxBundle {
        guard let kind = dict["kind"] as? String else {
            throw NuxBridgeFailure(code: "invalidArgument", message: "Missing NuxSource kind.")
        }
        switch kind {
        case "app_bundle":
            guard let name = dict["name"] as? String, !name.isEmpty else {
                throw NuxBridgeFailure(code: "invalidArgument", message: "Missing app_bundle name.")
            }
            return .appBundle(named: name, in: bundle)

        case "flutter_asset":
            guard let assetKey = dict["assetKey"] as? String, !assetKey.isEmpty else {
                throw NuxBridgeFailure(code: "invalidArgument", message: "Missing flutter_asset assetKey.")
            }
            guard let flutterAssetResolver else {
                throw NuxBridgeFailure(code: "invalidArgument", message: "Unsupported NuxSource kind 'flutter_asset'.")
            }
            let package = try parseOptionalString(dict["package"], field: "package")
            let resolved = flutterAssetResolver(assetKey, package)
            return .appBundle(named: resolved, bundleURL: bundle.bundleURL)

        case "directory":
            guard let path = dict["path"] as? String, !path.isEmpty else {
                throw NuxBridgeFailure(code: "invalidArgument", message: "Missing directory path.")
            }
            let trust = try parseTrustPolicy(dict["trust"] as? [String: Any])
            return .localDirectory(url: URL(fileURLWithPath: path), trust: trust)

        case "archive":
            guard let path = dict["path"] as? String, !path.isEmpty else {
                throw NuxBridgeFailure(code: "invalidArgument", message: "Missing archive path.")
            }
            let trust = try parseTrustPolicy(dict["trust"] as? [String: Any])
            return .archive(url: URL(fileURLWithPath: path), trust: trust)

        case "remote":
            guard let urlString = dict["url"] as? String,
                  !urlString.isEmpty,
                  let url = URL(string: urlString),
                  let scheme = url.scheme,
                  !scheme.isEmpty else {
                throw NuxBridgeFailure(code: "invalidURL", message: "Invalid remote NuxSource URL.")
            }
            let trustDict = dict["trust"] as? [String: Any]
            if (trustDict?["kind"] as? String) == "development" {
                let allowLoopback = try parseOptionalStrictBool(
                    trustDict?["allowLoopbackHttp"],
                    field: "allowLoopbackHttp"
                )
                if allowLoopback == false, scheme.lowercased() == "http" {
                    throw NuxBridgeFailure(
                        code: "invalidURL",
                        message: "Loopback HTTP is disabled by NuxTrustPolicy.development(allowLoopbackHttp: false)."
                    )
                }
            }
            let trust = try parseTrustPolicy(trustDict)
            let cacheRaw = try parseOptionalString(dict["cachePolicy"], field: "cachePolicy")
            let cache = try parseCachePolicy(cacheRaw)
            return .remote(url: url, trust: trust, cache: cache)

        default:
            throw NuxBridgeFailure(code: "invalidArgument", message: "Unsupported NuxSource kind '\(kind)'.")
        }
    }

    /// Alias for `parseBundle(_:in:flutterAssetResolver:)` matching wrapper `NuxSource` naming.
    public static func parseSource(
        _ dict: [String: Any],
        in bundle: Bundle = .main,
        flutterAssetResolver: ((String, String?) -> String)? = nil
    ) throws -> NuxBundle {
        try parseBundle(dict, in: bundle, flutterAssetResolver: flutterAssetResolver)
    }

    /// Parses a wire `NuxTrustPolicy` dictionary.
    public static func parseTrustPolicy(_ dict: [String: Any]?) throws -> NuxTrustPolicy {
        guard let dict, let kind = dict["kind"] as? String else {
            throw NuxBridgeFailure(code: "invalidTrustPolicy", message: "Missing NuxTrustPolicy kind.")
        }
        switch kind {
        case "app_bundle":
            return .appBundle
        case "development":
            return .development
        case "unsigned_remote_unsafe":
            // Wire payloads must never widen host extern access on unsigned remote bundles.
            return .unsignedRemoteUnsafe(allowHostExterns: false)
        case "signed":
            guard let entries = dict["publicKeys"] as? [[String: Any]], !entries.isEmpty else {
                throw NuxBridgeFailure(code: "invalidTrustPolicy", message: "Signed policy requires publicKeys.")
            }
            let publicKeys = try entries.map { entry -> NuxPublicKey in
                guard let keyText = entry["key"] as? String else {
                    throw NuxBridgeFailure(code: "invalidPublicKey", message: "Missing public key text.")
                }
                let id = try parseOptionalString(entry["id"], field: "publicKeys[].id", errorCode: "invalidPublicKey")
                return try NuxPublicKey(id: id, nuxpub: keyText)
            }
            guard let bundleId = dict["bundleId"] as? String,
                  !bundleId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw NuxBridgeFailure(code: "invalidTrustPolicy", message: "Signed policy requires a non-empty bundleId.")
            }
            let minimumVersion = try parseOptionalPositiveUInt64(
                dict["minimumVersion"],
                field: "minimumVersion",
                errorCode: "invalidTrustPolicy"
            )
            let enforceExpiration = try parseStrictBool(
                dict["enforceExpiration"],
                field: "enforceExpiration",
                defaultValue: true,
                errorCode: "invalidTrustPolicy"
            )
            let clockSkewMs = try parseNonNegativeFiniteDouble(
                dict["clockSkewToleranceMs"],
                field: "clockSkewToleranceMs",
                defaultValue: 300_000.0,
                errorCode: "invalidTrustPolicy"
            )
            let enforceMonotonic = try parseStrictBool(
                dict["enforceMonotonicVersion"],
                field: "enforceMonotonicVersion",
                defaultValue: false,
                errorCode: "invalidTrustPolicy"
            )
            let antiRollback: NuxAntiRollbackConfiguration?
            if enforceMonotonic {
                let trustDomain = try parseOptionalString(
                    dict["antiRollbackTrustDomain"],
                    field: "antiRollbackTrustDomain",
                    errorCode: "invalidTrustPolicy"
                )
                let storagePath = try parseOptionalString(
                    dict["watermarkStoragePath"],
                    field: "watermarkStoragePath",
                    errorCode: "invalidTrustPolicy"
                )
                let storageURL = storagePath.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
                antiRollback = NuxAntiRollbackConfiguration(
                    trustDomain: trustDomain,
                    storageURL: storageURL
                )
            } else {
                antiRollback = nil
            }
            return .signed(
                publicKeys: publicKeys,
                bundleId: bundleId,
                minimumVersion: minimumVersion,
                enforceExpiration: enforceExpiration,
                clockSkewTolerance: clockSkewMs / 1000.0,
                antiRollback: antiRollback
            )
        default:
            throw NuxBridgeFailure(code: "invalidTrustPolicy", message: "Unknown NuxTrustPolicy kind '\(kind)'.")
        }
    }

    /// Parses a wire `NuxCachePolicy` string (defaults to `.cacheFirstThenRefresh` when `nil`).
    public static func parseCachePolicy(_ raw: String?) throws -> NuxCachePolicy {
        guard let raw else { return .cacheFirstThenRefresh }
        switch raw {
        case "cache_first_then_refresh": return .cacheFirstThenRefresh
        case "network_first_with_fallback": return .networkFirstWithFallback
        case "cache_only": return .cacheOnly
        default:
            throw NuxBridgeFailure(code: "invalidArgument", message: "Unknown NuxCachePolicy '\(raw)'.")
        }
    }

    /// Parses a wire `NuxPresentationMode` string (defaults to `.automatic` when `nil`).
    public static func parsePresentationMode(_ raw: String?) throws -> NuxPresentationMode {
        guard let raw else { return .automatic }
        switch raw {
        case "automatic": return .automatic
        case "inline_only": return .inlineOnly
        case "native_modals": return .nativeModals
        default:
            throw NuxBridgeFailure(code: "invalidArgument", message: "Unknown NuxPresentationMode '\(raw)'.")
        }
    }

    /// Parses a wire `NuxColorSchemeMode` string (defaults to `.system` when `nil`).
    public static func parseColorScheme(_ raw: String?) throws -> NuxColorSchemeMode {
        guard let raw else { return .system }
        switch raw {
        case "system": return .system
        case "light": return .light
        case "dark": return .dark
        default:
            throw NuxBridgeFailure(code: "invalidArgument", message: "Unknown NuxColorSchemeMode '\(raw)'.")
        }
    }

    /// Parses a wire `storeMode` string (defaults to `.default` when `nil`).
    public static func parseStoreMode(_ raw: String?) throws -> NuxBridgeStoreMode {
        guard let raw else { return .default }
        guard let mode = NuxBridgeStoreMode(rawValue: raw) else {
            throw NuxBridgeFailure(code: "invalidArgument", message: "Unknown storeMode '\(raw)'.")
        }
        return mode
    }

    // MARK: - Extern Keys

    /// Parses an array of wire extern key objects (`[{"library": ..., "name": ...}]`).
    public static func parseExternKeys(_ raw: Any?) throws -> [NuxExternKey] {
        guard let raw, !(raw is NSNull) else { return [] }
        guard let entries = raw as? [[String: Any]] else {
            throw NuxBridgeFailure(code: "invalidArgument", message: "Expected array of extern key objects.")
        }
        return try entries.map { entry in
            guard let name = entry["name"] as? String, !name.isEmpty else {
                throw NuxBridgeFailure(code: "invalidArgument", message: "Extern key requires a non-empty name.")
            }
            let library = try parseOptionalString(entry["library"], field: "externKey.library")
            return NuxExternKey(library: library, name: name)
        }
    }

    /// Combines two extern key arrays into a deduplicated array preserving first-seen order.
    public static func uniqueOrderedKeys(
        _ first: [NuxExternKey],
        _ second: [NuxExternKey]
    ) -> [NuxExternKey] {
        var seen: Set<NuxExternKey> = []
        var ordered: [NuxExternKey] = []
        ordered.reserveCapacity(first.count + second.count)
        for key in first where seen.insert(key).inserted {
            ordered.append(key)
        }
        for key in second where seen.insert(key).inserted {
            ordered.append(key)
        }
        return ordered
    }

    // MARK: - Tagged NuxValue Wire Codec

    /// Decodes a dictionary of tagged wire values into `[String: NuxValue]`.
    public static func parseValueMap(
        _ dict: [String: Any],
        maxDepth: Int = maxValueNestingDepth
    ) throws -> [String: NuxValue] {
        var result: [String: NuxValue] = [:]
        result.reserveCapacity(dict.count)
        for (key, value) in dict {
            result[key] = try parseValue(value, depth: 0, maxDepth: maxDepth)
        }
        return result
    }

    /// Decodes a single tagged wire value (`{"t": ..., "v": ...}`) into `NuxValue`.
    ///
    /// Enforces strict `CFBoolean` vs numeric separation on Apple platforms, finite floats,
    /// exact `Int64` milliseconds for `duration_ms`/`moment_ms` (accepting either integer JSON
    /// numbers or decimal strings), and bounded nesting depth.
    public static func parseValue(
        _ raw: Any,
        depth: Int = 0,
        maxDepth: Int = maxValueNestingDepth
    ) throws -> NuxValue {
        guard depth <= maxDepth else {
            throw NuxBridgeFailure(code: "invalidValue", message: "NuxValue exceeds maximum nesting depth.")
        }
        guard let object = raw as? [String: Any], let tag = object["t"] as? String else {
            throw NuxBridgeFailure(code: "invalidValue", message: "Malformed tagged NuxValue.")
        }
        switch tag {
        case "null":
            return .null
        case "bool":
            guard let num = object["v"] as? NSNumber, isCFBoolean(num) else {
                throw NuxBridgeFailure(code: "invalidValue", message: "Expected bool in tagged NuxValue.")
            }
            return .bool(num.boolValue)
        case "number":
            guard let num = object["v"] as? NSNumber, !isCFBoolean(num) else {
                throw NuxBridgeFailure(code: "invalidValue", message: "Expected finite number in tagged NuxValue.")
            }
            let doubleValue = num.doubleValue
            guard doubleValue.isFinite else {
                throw NuxBridgeFailure(code: "invalidValue", message: "Expected finite number in tagged NuxValue.")
            }
            return .number(doubleValue)
        case "string":
            guard let text = object["v"] as? String else {
                throw NuxBridgeFailure(code: "invalidValue", message: "Expected string in tagged NuxValue.")
            }
            return .string(text)
        case "duration_ms":
            return .durationMilliseconds(try parseStrictInt64(object["v"], field: "duration_ms"))
        case "moment_ms":
            return .momentMilliseconds(try parseStrictInt64(object["v"], field: "moment_ms"))
        case "list":
            guard let items = object["v"] as? [Any] else {
                throw NuxBridgeFailure(code: "invalidValue", message: "Expected array in NuxValue.list.")
            }
            return .list(try items.map { try parseValue($0, depth: depth + 1, maxDepth: maxDepth) })
        case "record":
            guard let fields = object["v"] as? [String: Any] else {
                throw NuxBridgeFailure(code: "invalidValue", message: "Expected object in NuxValue.record.")
            }
            var mapped: [String: NuxValue] = [:]
            mapped.reserveCapacity(fields.count)
            for (key, value) in fields {
                mapped[key] = try parseValue(value, depth: depth + 1, maxDepth: maxDepth)
            }
            return .record(mapped)
        default:
            throw NuxBridgeFailure(code: "invalidValue", message: "Unknown tagged NuxValue tag '\(tag)'.")
        }
    }

    /// Encodes a `NuxValue` into the tagged wire dictionary format (`{"t": ..., "v": ...}`).
    ///
    /// Pass `stringifyInt64: true` when targeting JSON parsers that decode all JSON numbers
    /// as IEEE-754 doubles (such as GDScript) so 64-bit millisecond values preserve full precision.
    public static func encodeValue(
        _ value: NuxValue,
        stringifyInt64: Bool = false
    ) -> [String: Any] {
        switch value {
        case .null:
            return ["t": "null"]
        case .bool(let flag):
            return ["t": "bool", "v": flag]
        case .number(let num):
            return ["t": "number", "v": num.isFinite ? num : 0.0]
        case .string(let text):
            return ["t": "string", "v": text]
        case .durationMilliseconds(let ms):
            return ["t": "duration_ms", "v": stringifyInt64 ? String(ms) : ms]
        case .momentMilliseconds(let ms):
            return ["t": "moment_ms", "v": stringifyInt64 ? String(ms) : ms]
        case .list(let items):
            return ["t": "list", "v": items.map { encodeValue($0, stringifyInt64: stringifyInt64) }]
        case .record(let fields):
            return ["t": "record", "v": fields.mapValues { encodeValue($0, stringifyInt64: stringifyInt64) }]
        }
    }

    /// Encodes a map of `NuxValue` entries into tagged wire dictionaries.
    public static func encodeValueMap(
        _ values: [String: NuxValue],
        stringifyInt64: Bool = false
    ) -> [String: Any] {
        values.mapValues { encodeValue($0, stringifyInt64: stringifyInt64) }
    }

    /// Encodes a map of `NuxValue` entries into a JSON object string (falling back to `"{}"` on unexpected failure).
    public static func encodeValueMapJSON(
        _ values: [String: NuxValue],
        stringifyInt64: Bool = false
    ) -> String {
        let payload = encodeValueMap(values, stringifyInt64: stringifyInt64)
        return (try? encodeJSONString(payload)) ?? "{}"
    }

    // MARK: - Extern & Store Reply Codecs

    /// Decodes a host extern reply JSON string into `NuxExternResult`.
    public static func parseExternResult(json: String) throws -> NuxExternResult {
        let obj = try parseJSONObject(json, label: "externResult")
        guard let kind = obj["kind"] as? String else {
            throw NuxBridgeFailure(code: "invalidValue", message: "Missing extern result kind.")
        }
        switch kind {
        case "ok":
            guard let valueObj = obj["value"], !(valueObj is NSNull) else {
                return .ok(nil)
            }
            return .ok(try parseValue(valueObj, depth: 0))
        case "fields":
            guard let items = obj["fields"] as? [Any] else {
                throw NuxBridgeFailure(code: "invalidValue", message: "Missing extern fields.")
            }
            return .fields(try items.map { try parseValue($0, depth: 0) })
        case "failure", "error":
            let code = (obj["code"] as? String).flatMap(NuxFailureCode.init(rawValue:)) ?? .error
            return .failure(
                code: code,
                reason: (obj["reason"] as? String) ?? "extern_failed",
                message: (obj["message"] as? String) ?? "Host extern handler failed."
            )
        default:
            throw NuxBridgeFailure(code: "invalidValue", message: "Unknown extern result kind '\(kind)'.")
        }
    }

    /// Decodes a structured host extern reply (for typed transports such as Flutter Pigeon).
    public static func parseExternResult(
        kind: String,
        valueJson: String?,
        fieldsJson: String?,
        failureCode: String?,
        reason: String?,
        message: String?
    ) throws -> NuxExternResult {
        switch kind {
        case "ok":
            guard let valueJson, !valueJson.isEmpty else {
                return .ok(nil)
            }
            let obj = try parseJSONObject(valueJson, label: "externResult.value")
            return .ok(try parseValue(obj, depth: 0))
        case "fields":
            guard let fieldsJson,
                  let data = fieldsJson.data(using: .utf8),
                  let items = try? JSONSerialization.jsonObject(with: data, options: []) as? [Any] else {
                throw NuxBridgeFailure(code: "invalidValue", message: "Malformed extern fields JSON.")
            }
            return .fields(try items.map { try parseValue($0, depth: 0) })
        case "failure", "error":
            let code = failureCode.flatMap(NuxFailureCode.init(rawValue:)) ?? .error
            return .failure(
                code: code,
                reason: reason ?? "extern_failed",
                message: message ?? "Host extern handler failed."
            )
        default:
            throw NuxBridgeFailure(code: "invalidValue", message: "Unknown extern result kind '\(kind)'.")
        }
    }

    /// Parses a store product dictionary into `NuxStoreProduct`.
    public static func parseStoreProduct(_ dict: [String: Any]) throws -> NuxStoreProduct {
        guard let id = dict["id"] as? String,
              let title = dict["title"] as? String,
              let price = dict["price"] as? String else {
            throw NuxBridgeFailure(code: "invalidValue", message: "Store product requires string id, title, and price.")
        }
        let period = (dict["period"] as? String) ?? ""
        let perMonth = try parseOptionalString(dict["perMonth"], field: "product.perMonth")
        let owned = try parseStrictBool(dict["owned"], field: "product.owned", defaultValue: false)
        let offer: NuxStoreOffer?
        if let rawOffer = dict["offer"] as? [String: Any],
           let kind = (rawOffer["kind"] as? String).flatMap(NuxStoreOfferKind.init(rawValue:)) {
            let units = try parseOptionalFiniteDouble(rawOffer["units"], field: "product.offer.units")
            let periods = try parseOptionalFiniteDouble(rawOffer["periods"], field: "product.offer.periods")
            let eligible = try parseStrictBool(rawOffer["eligible"], field: "product.offer.eligible", defaultValue: true)
            offer = NuxStoreOffer(
                kind: kind,
                price: try parseOptionalString(rawOffer["price"], field: "product.offer.price"),
                period: try parseOptionalString(rawOffer["period"], field: "product.offer.period"),
                units: units,
                periods: periods,
                eligible: eligible
            )
        } else {
            offer = nil
        }
        return NuxStoreProduct(
            id: id,
            title: title,
            price: price,
            period: period,
            perMonth: perMonth,
            owned: owned,
            offer: offer
        )
    }

    /// Decodes a store `product` lookup reply JSON string.
    public static func parseStoreProductResponse(json: String) throws -> Result<NuxStoreProduct?, Error> {
        let obj = try parseJSONObject(json, label: "storeProduct")
        if let errorCode = obj["errorCode"] as? String {
            return .failure(parseStoreError(code: errorCode, message: obj["errorMessage"] as? String))
        }
        let found = try parseStrictBool(obj["found"], field: "found", defaultValue: false)
        guard found, let rawProduct = obj["product"] as? [String: Any] else {
            return .success(nil)
        }
        return .success(try parseStoreProduct(rawProduct))
    }

    /// Decodes a store `has` entitlement lookup reply JSON string.
    public static func parseStoreHasResponse(json: String) throws -> Result<Bool, Error> {
        let obj = try parseJSONObject(json, label: "storeHas")
        if let errorCode = obj["errorCode"] as? String {
            return .failure(parseStoreError(code: errorCode, message: obj["errorMessage"] as? String))
        }
        return .success(try parseStrictBool(obj["owned"], field: "owned", defaultValue: false))
    }

    /// Maps wire store error codes to `NuxStoreError`.
    public static func parseStoreError(code: String, message: String?) -> NuxStoreError {
        switch code {
        case "offline": return .offline
        case "timeout": return .timeout
        default: return .other(message ?? "Store lookup failed.")
        }
    }

    /// Maps wire store purchase/restore status strings to `NuxStorePurchaseStatus` (defaulting to `.failed`).
    public static func parseStorePurchaseStatus(_ raw: String) -> NuxStorePurchaseStatus {
        NuxStorePurchaseStatus(rawValue: raw) ?? .failed
    }

    // MARK: - Outcome & Error Mapping

    /// Encodes a terminal `NuxOutcome` into the canonical `nuxOutcome` wire payload dictionary.
    public static func encodeOutcomePayload(
        sessionId: String,
        outcome: NuxOutcome,
        fallbackDismissReason: String? = nil
    ) -> [String: Any] {
        switch outcome {
        case .exited:
            return ["sessionId": sessionId, "kind": "exited"]
        case .dismissed(let reason):
            var payload: [String: Any] = ["sessionId": sessionId, "kind": "dismissed"]
            if let effectiveReason = reason ?? fallbackDismissReason {
                payload["reason"] = effectiveReason
            }
            return payload
        case .failed(let error):
            let (code, message) = errorCodeAndMessage(error)
            return [
                "sessionId": sessionId,
                "kind": "failed",
                "errorCode": code,
                "errorMessage": message,
            ]
        }
    }

    /// Maps `NuxBridgeFailure`, `NuxError`, coded `NSError`, or generic `Error` to `(code, message)`.
    public static func errorCodeAndMessage(_ error: Error) -> (code: String, message: String) {
        if let failure = error as? NuxBridgeFailure {
            return (failure.code, failure.message)
        }
        if let nuxError = error as? NuxError {
            let code: String = switch nuxError {
            case .invalidPublicKey: "invalidPublicKey"
            case .invalidTrustPolicy: "invalidTrustPolicy"
            case .bundleNotFound: "bundleNotFound"
            case .outsideAppBundle: "outsideAppBundle"
            case .symlinkRejected: "symlinkRejected"
            case .invalidURL: "invalidURL"
            case .redirectBlocked: "redirectBlocked"
            case .offline: "offline"
            case .networkError: "networkError"
            case .httpStatus: "httpStatus"
            case .missingSignature: "missingSignature"
            case .invalidSignature: "invalidSignature"
            case .invalidManifest: "invalidManifest"
            case .unsupportedPlanFormat: "unsupportedPlanFormat"
            case .unsupportedEngineApi: "unsupportedEngineApi"
            case .bundleIdMismatch: "bundleIdMismatch"
            case .versionTooLow: "versionTooLow"
            case .rollbackRejected: "rollbackRejected"
            case .expired: "expired"
            case .invalidArchive: "invalidArchive"
            case .limitExceeded: "limitExceeded"
            case .integrityMismatch: "integrityMismatch"
            case .invalidShaderAsset: "invalidShaderAsset"
            case .untrustedFeature: "untrustedFeature"
            case .cacheCorrupt: "cacheCorrupt"
            case .cacheMiss: "cacheMiss"
            case .invalidValue: "invalidValue"
            case .ioError: "ioError"
            case .startFailed: "startFailed"
            case .machineFault(let faultCode, _): faultCode
            case .unsupportedPlatform: "unsupportedPlatform"
            }
            return (code, nuxError.errorDescription ?? String(describing: nuxError))
        }
        let nsError = error as NSError
        if let code = nsError.userInfo["code"] as? String {
            return (code, nsError.localizedDescription)
        }
        return ("nuxError", error.localizedDescription)
    }

    // MARK: - Strict Scalar Helpers

    private static func isCFBoolean(_ number: NSNumber) -> Bool {
        CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    private static func parseOptionalString(
        _ raw: Any?,
        field: String,
        errorCode: String = "invalidArgument"
    ) throws -> String? {
        guard let raw, !(raw is NSNull) else { return nil }
        guard let text = raw as? String else {
            throw NuxBridgeFailure(code: errorCode, message: "Expected string for \(field).")
        }
        return text
    }

    private static func parseStrictBool(
        _ raw: Any?,
        field: String,
        defaultValue: Bool,
        errorCode: String = "invalidValue"
    ) throws -> Bool {
        guard let raw, !(raw is NSNull) else { return defaultValue }
        guard let num = raw as? NSNumber, isCFBoolean(num) else {
            throw NuxBridgeFailure(code: errorCode, message: "Expected boolean for \(field).")
        }
        return num.boolValue
    }

    private static func parseOptionalStrictBool(
        _ raw: Any?,
        field: String,
        errorCode: String = "invalidValue"
    ) throws -> Bool? {
        guard let raw, !(raw is NSNull) else { return nil }
        guard let num = raw as? NSNumber, isCFBoolean(num) else {
            throw NuxBridgeFailure(code: errorCode, message: "Expected boolean for \(field).")
        }
        return num.boolValue
    }

    private static func parseOptionalFiniteDouble(
        _ raw: Any?,
        field: String,
        errorCode: String = "invalidValue"
    ) throws -> Double? {
        guard let raw, !(raw is NSNull) else { return nil }
        guard let num = raw as? NSNumber, !isCFBoolean(num), num.doubleValue.isFinite else {
            throw NuxBridgeFailure(code: errorCode, message: "Expected finite number for \(field).")
        }
        return num.doubleValue
    }

    private static func parseNonNegativeFiniteDouble(
        _ raw: Any?,
        field: String,
        defaultValue: Double,
        errorCode: String = "invalidValue"
    ) throws -> Double {
        guard let value = try parseOptionalFiniteDouble(raw, field: field, errorCode: errorCode) else {
            return defaultValue
        }
        guard value >= 0.0 else {
            throw NuxBridgeFailure(code: errorCode, message: "\(field) must be finite and >= 0.")
        }
        return value
    }

    private static func parseOptionalPositiveUInt64(
        _ raw: Any?,
        field: String,
        errorCode: String = "invalidValue"
    ) throws -> UInt64? {
        guard let raw, !(raw is NSNull) else { return nil }
        guard let num = raw as? NSNumber, !isCFBoolean(num) else {
            throw NuxBridgeFailure(code: errorCode, message: "\(field) must be an integer >= 1.")
        }
        if CFNumberIsFloatType(num) {
            let d = num.doubleValue
            guard d.isFinite, d >= 1.0, d < Double(Int64.max), d.rounded(.towardZero) == d else {
                throw NuxBridgeFailure(code: errorCode, message: "\(field) must be an integer >= 1.")
            }
            return UInt64(d)
        }
        if String(cString: num.objCType) == "Q" {
            let unsigned = num.uint64Value
            guard unsigned >= 1 else {
                throw NuxBridgeFailure(code: errorCode, message: "\(field) must be >= 1.")
            }
            return unsigned
        }
        let signed = num.int64Value
        guard signed >= 1 else {
            throw NuxBridgeFailure(code: errorCode, message: "\(field) must be >= 1.")
        }
        return UInt64(signed)
    }

    private static func parseOptionalStrictInt(
        _ raw: Any?,
        field: String,
        errorCode: String = "invalidArgument"
    ) throws -> Int? {
        guard let raw, !(raw is NSNull) else { return nil }
        let int64 = try parseStrictInt64(raw, field: field, allowString: false, errorCode: errorCode)
        guard let value = Int(exactly: int64) else {
            throw NuxBridgeFailure(code: errorCode, message: "\(field) is out of Int range.")
        }
        return value
    }

    private static func parseStrictInt64(
        _ raw: Any?,
        field: String,
        allowString: Bool = true,
        errorCode: String = "invalidValue"
    ) throws -> Int64 {
        if allowString, let text = raw as? String {
            if let parsed = Int64(text) {
                return parsed
            }
            throw NuxBridgeFailure(code: errorCode, message: "Expected integer milliseconds for \(field).")
        }
        guard let num = raw as? NSNumber, !isCFBoolean(num) else {
            throw NuxBridgeFailure(code: errorCode, message: "Expected integer milliseconds for \(field).")
        }
        if CFNumberIsFloatType(num) {
            let d = num.doubleValue
            guard d.isFinite,
                  d.rounded(.towardZero) == d,
                  d >= Double(Int64.min),
                  d < Double(Int64.max) else {
                throw NuxBridgeFailure(code: errorCode, message: "Expected integer milliseconds for \(field).")
            }
            return Int64(d)
        }
        if String(cString: num.objCType) == "Q" {
            let unsigned = num.uint64Value
            guard unsigned <= UInt64(Int64.max) else {
                throw NuxBridgeFailure(code: errorCode, message: "Integer value out of Int64 range for \(field).")
            }
            return Int64(unsigned)
        }
        return num.int64Value
    }
}
