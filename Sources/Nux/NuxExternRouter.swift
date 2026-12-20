import Foundation
#if os(iOS) && !targetEnvironment(macCatalyst) && NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import NuxMachine
#endif

/// Thread-safe `(library, name)` extern call router enforcing strict dispatch priority:
/// 0. Trust policy gate (`allowsHostExterns`) — refuses all client externs when `false`.
/// 1. Developer-registered custom handlers keyed by `(library, name)`.
/// 2. Built-in standalone adapters (`nux/app` via `NuxAppAdapter`, `nux/store` via `NuxStoreDelegate`).
/// 3. Structured `refused` / `unhandled_extern` failure (never faults the session).
package final class NuxExternRouter: @unchecked Sendable {
    private let lock = NSLock()
    private var sendHandlers: [NuxExternKey: NuxExternHandler]
    private var sourceHandlers: [NuxExternKey: NuxExternHandler]
    private var appAdapter: (any NuxAppAdapter)?
    private var storeDelegate: (any NuxStoreDelegate)?
    private var healthAdapter: (any NuxHealthAdapter)?
    private var authAdapter: (any NuxAuthAdapter)?
    private var systemAdapter: (any NuxSystemAdapter)?
    private var permissionIncludesCanPrompt: Bool

    package init(
        sendHandlers: [NuxExternKey: NuxExternHandler] = [:],
        sourceHandlers: [NuxExternKey: NuxExternHandler] = [:],
        app: (any NuxAppAdapter)? = nil,
        store: (any NuxStoreDelegate)? = nil,
        health: (any NuxHealthAdapter)? = nil,
        auth: (any NuxAuthAdapter)? = nil,
        system: (any NuxSystemAdapter)? = nil,
        permissionIncludesCanPrompt: Bool = true
    ) {
        self.sendHandlers = sendHandlers
        self.sourceHandlers = sourceHandlers
        self.appAdapter = app
        self.storeDelegate = store
        self.healthAdapter = health
        self.authAdapter = auth
        self.systemAdapter = system
        self.permissionIncludesCanPrompt = permissionIncludesCanPrompt
    }

    package func setPermissionIncludesCanPrompt(_ value: Bool) {
        lock.lock()
        self.permissionIncludesCanPrompt = value
        lock.unlock()
    }

    package func update(
        sendHandlers: [NuxExternKey: NuxExternHandler],
        sourceHandlers: [NuxExternKey: NuxExternHandler],
        app: (any NuxAppAdapter)?,
        store: (any NuxStoreDelegate)?
    ) {
        lock.lock()
        self.sendHandlers = sendHandlers
        self.sourceHandlers = sourceHandlers
        self.appAdapter = app
        self.storeDelegate = store
        lock.unlock()
    }

    package func update(
        sendHandlers: [NuxExternKey: NuxExternHandler],
        sourceHandlers: [NuxExternKey: NuxExternHandler],
        app: (any NuxAppAdapter)?,
        store: (any NuxStoreDelegate)?,
        health: (any NuxHealthAdapter)?,
        auth: (any NuxAuthAdapter)?,
        system: (any NuxSystemAdapter)?
    ) {
        lock.lock()
        self.sendHandlers = sendHandlers
        self.sourceHandlers = sourceHandlers
        self.appAdapter = app
        self.storeDelegate = store
        self.healthAdapter = health
        self.authAdapter = auth
        self.systemAdapter = system
        lock.unlock()
    }

    package func updateHandlers(
        sendHandlers: [NuxExternKey: NuxExternHandler],
        sourceHandlers: [NuxExternKey: NuxExternHandler]
    ) {
        lock.lock()
        self.sendHandlers = sendHandlers
        self.sourceHandlers = sourceHandlers
        lock.unlock()
    }

    private func snapshot() -> (
        send: [NuxExternKey: NuxExternHandler],
        source: [NuxExternKey: NuxExternHandler],
        app: (any NuxAppAdapter)?,
        store: (any NuxStoreDelegate)?,
        health: (any NuxHealthAdapter)?,
        auth: (any NuxAuthAdapter)?,
        system: (any NuxSystemAdapter)?,
        permissionIncludesCanPrompt: Bool
    ) {
        lock.lock()
        defer { lock.unlock() }
        return (
            sendHandlers,
            sourceHandlers,
            appAdapter,
            storeDelegate,
            healthAdapter,
            authAdapter,
            systemAdapter,
            permissionIncludesCanPrompt
        )
    }

    /// Routes a single client extern call and returns its structured `NuxExternResult`.
    package func route(_ call: NuxExternCall, allowsHostExterns: Bool) async -> NuxExternResult {
        guard allowsHostExterns else {
            return .failure(
                code: .refused,
                reason: "untrusted_feature",
                message: "Host extern calls are disabled by trust policy"
            )
        }

        let current = snapshot()
        let key = call.key

        // 1. Developer custom handler on (library, name).
        let customHandler: NuxExternHandler?
        if call.awaited {
            customHandler = current.source[key] ?? current.send[key]
        } else {
            customHandler = current.send[key] ?? current.source[key]
        }
        if let customHandler {
            do {
                return try await customHandler(call.arguments)
            } catch {
                return Self.mapErrorToFailure(error)
            }
        }

        // 2. Built-in standalone adapters: `nux/app` and `nux/store`.
        if call.library == "nux/app", let app = current.app {
            if let handled = await Self.routeAppCall(
                call,
                app: app,
                permissionIncludesCanPrompt: current.permissionIncludesCanPrompt
            ) {
                return handled
            }
        }

        if call.library == "nux/store", let store = current.store {
            if let handled = await Self.routeStoreCall(call, store: store) {
                return handled
            }
        }

        if call.library == "nux/health", let health = current.health {
            if let handled = await Self.routeHealthCall(call, health: health) {
                return handled
            }
        }

        if call.library == "nux/auth", let auth = current.auth {
            if let handled = await Self.routeAuthCall(call, auth: auth) {
                return handled
            }
        }

        if call.library == "nux/system", let system = current.system {
            if let handled = await Self.routeSystemCall(call, system: system) {
                return handled
            }
        }

        // 3. Unhandled extern: structured refusal rather than runtime fault.
        return .failure(
            code: .refused,
            reason: "unhandled_extern",
            message: "No host handler registered for extern '\(key.displayName)'"
        )
    }

    private static func routeAppCall(
        _ call: NuxExternCall,
        app: any NuxAppAdapter,
        permissionIncludesCanPrompt: Bool
    ) async -> NuxExternResult? {
        switch call.name {
        case "open_link":
            let rawURL: String?
            if case .string(let value)? = call.arguments["url"] {
                rawURL = value
            } else if call.arguments.count == 1, case .string(let value)? = call.arguments.values.first {
                rawURL = value
            } else {
                rawURL = nil
            }
            guard let rawURL, let url = NuxDefaultAppAdapter.validatedLinkURL(from: rawURL) else {
                return .failure(
                    code: .refused,
                    reason: "invalid-url",
                    message: "The link URL is invalid."
                )
            }
            let opened = await app.openLink(url)
            if opened {
                return .ok(.bool(true))
            }
            return .failure(
                code: .refused,
                reason: "open-link-failed",
                message: "The link could not be opened."
            )
        case "openAppSettings":
            let section: NuxAppSettingsSection?
            if case .string(let raw)? = call.arguments["section"] {
                section = NuxAppSettingsSection(rawValue: raw)
            } else {
                section = nil
            }
            let opened = await app.openAppSettings(section: section)
            return .fields([.bool(opened)])
        case "notificationStatus":
            let status = await app.notificationStatus()
            return permissionIncludesCanPrompt ? .fields(status.orderedPrimerFields) : .fields([.string(status.state.rawValue)])
        case "requestNotificationPermission":
            let provisional: Bool
            if case .bool(let flag)? = call.arguments["provisional"] {
                provisional = flag
            } else {
                provisional = false
            }
            let status = await app.requestNotificationPermission(provisional: provisional)
            return permissionIncludesCanPrompt ? .fields(status.orderedPrimerFields) : .fields([.string(status.state.rawValue)])
        case "trackingStatus":
            let status = await app.trackingStatus()
            return permissionIncludesCanPrompt ? .fields(status.orderedPrimerFields) : .fields([.string(status.state.rawValue)])
        case "requestTrackingPermission":
            let status = await app.requestTrackingPermission()
            return permissionIncludesCanPrompt ? .fields(status.orderedPrimerFields) : .fields([.string(status.state.rawValue)])
        case "cameraStatus":
            return .fields(await app.cameraStatus().orderedPrimerFields)
        case "requestCameraPermission":
            return .fields(await app.requestCameraPermission().orderedPrimerFields)
        case "microphoneStatus":
            return .fields(await app.microphoneStatus().orderedPrimerFields)
        case "requestMicrophonePermission":
            return .fields(await app.requestMicrophonePermission().orderedPrimerFields)
        case "photosStatus":
            return .fields(await app.photosStatus().orderedPrimerFields)
        case "requestPhotosPermission":
            return .fields(await app.requestPhotosPermission().orderedPrimerFields)
        case "photosAddOnlyStatus":
            return .fields(await app.photosAddOnlyStatus().orderedPrimerFields)
        case "requestPhotosAddOnlyPermission":
            return .fields(await app.requestPhotosAddOnlyPermission().orderedPrimerFields)
        case "locationStatus":
            return .fields(await app.locationStatus().orderedPrimerFields)
        case "requestLocationPermission":
            let accuracy: NuxLocationAccuracy?
            if case .string(let raw)? = call.arguments["accuracy"] {
                accuracy = NuxLocationAccuracy(rawValue: raw)
            } else {
                accuracy = nil
            }
            return .fields(await app.requestLocationPermission(accuracy: accuracy).orderedPrimerFields)
        case "requestBackgroundLocationPermission":
            return .fields(await app.requestBackgroundLocationPermission().orderedPrimerFields)
        case "contactsStatus":
            return .fields(await app.contactsStatus().orderedPrimerFields)
        case "requestContactsPermission":
            return .fields(await app.requestContactsPermission().orderedPrimerFields)
        case "calendarStatus":
            let access: NuxCalendarAccess?
            if case .string(let raw)? = call.arguments["access"] {
                access = NuxCalendarAccess(rawValue: raw)
            } else {
                access = nil
            }
            return .fields(await app.calendarStatus(access: access).orderedPrimerFields)
        case "requestCalendarPermission":
            let access: NuxCalendarAccess?
            if case .string(let raw)? = call.arguments["access"] {
                access = NuxCalendarAccess(rawValue: raw)
            } else {
                access = nil
            }
            return .fields(await app.requestCalendarPermission(access: access).orderedPrimerFields)
        case "remindersStatus":
            return .fields(await app.remindersStatus().orderedPrimerFields)
        case "requestRemindersPermission":
            return .fields(await app.requestRemindersPermission().orderedPrimerFields)
        case "bluetoothStatus":
            return .fields(await app.bluetoothStatus().orderedPrimerFields)
        case "requestBluetoothPermission":
            return .fields(await app.requestBluetoothPermission().orderedPrimerFields)
        case "motionStatus":
            return .fields(await app.motionStatus().orderedPrimerFields)
        case "requestMotionPermission":
            return .fields(await app.requestMotionPermission().orderedPrimerFields)
        case "localNetworkStatus":
            return .fields(await app.localNetworkStatus().orderedPrimerFields)
        case "requestLocalNetworkPermission":
            return .fields(await app.requestLocalNetworkPermission().orderedPrimerFields)
        case "speechRecognitionStatus":
            return .fields(await app.speechRecognitionStatus().orderedPrimerFields)
        case "requestSpeechRecognitionPermission":
            return .fields(await app.requestSpeechRecognitionPermission().orderedPrimerFields)
        case "screenTimeStatus":
            return .fields(await app.screenTimeStatus().orderedPrimerFields)
        case "requestScreenTimePermission":
            return .fields(await app.requestScreenTimePermission().orderedPrimerFields)
        case "exactAlarmStatus":
            return .fields(await app.exactAlarmStatus().orderedPrimerFields)
        case "requestExactAlarmPermission":
            return .fields(await app.requestExactAlarmPermission().orderedPrimerFields)
        case "batteryOptimizationStatus":
            return .fields(await app.batteryOptimizationStatus().orderedPrimerFields)
        case "requestIgnoreBatteryOptimizations":
            return .fields(await app.requestIgnoreBatteryOptimizations().orderedPrimerFields)
        case "usageAccessStatus":
            return .fields(await app.usageAccessStatus().orderedPrimerFields)
        case "requestUsageAccessPermission":
            return .fields(await app.requestUsageAccessPermission().orderedPrimerFields)
        case "overlayStatus":
            return .fields(await app.overlayStatus().orderedPrimerFields)
        case "requestOverlayPermission":
            return .fields(await app.requestOverlayPermission().orderedPrimerFields)
        default:
            return nil
        }
    }

    private static func routeStoreCall(_ call: NuxExternCall, store: any NuxStoreDelegate) async -> NuxExternResult? {
        switch call.name {
        case "product":
            guard case .string(let id)? = call.arguments["ios"], !id.isEmpty else {
                return .failure(
                    code: .refused,
                    reason: "no-product",
                    message: "no App Store product is named"
                )
            }
            do {
                guard let product = try await store.product(id: id) else {
                    return .failure(
                        code: .refused,
                        reason: "no-product",
                        message: "the App Store has no product \(id)"
                    )
                }
                return .fields(product.orderedPrimerFields)
            } catch {
                return mapStoreErrorToFailure(error)
            }
        case "has":
            guard let id = extractHasIdentifier(from: call.arguments) else {
                return .failure(
                    code: .refused,
                    reason: "no-product",
                    message: "no entitlement or product is named"
                )
            }
            do {
                let owned = try await store.has(id: id)
                return .ok(.bool(owned))
            } catch {
                return mapStoreErrorToFailure(error)
            }
        case "purchase":
            guard case .record(let productFields)? = call.arguments["product"],
                  case .string(let id)? = productFields["id"],
                  !id.isEmpty else {
                return .failure(
                    code: .refused,
                    reason: "no-product",
                    message: "the purchase names no product"
                )
            }
            let status = await store.purchase(productId: id)
            return .fields([.string(status.rawValue)])
        case "restore":
            let status = await store.restore()
            return .fields([.string(status.rawValue)])
        case "requestReview":
            let outcome = await store.requestReview()
            return .fields([.string(outcome.rawValue)])
        case "manageSubscriptions":
            let productId: String?
            if case .string(let id)? = call.arguments["product_id"], !id.isEmpty {
                productId = id
            } else {
                productId = nil
            }
            let outcome = await store.manageSubscriptions(productId: productId)
            return .fields([.string(outcome.rawValue)])
        case "redeemOfferCode":
            let outcome = await store.redeemOfferCode()
            return .fields([.string(outcome.rawValue)])
        default:
            return nil
        }
    }

    private static func routeHealthCall(
        _ call: NuxExternCall,
        health: any NuxHealthAdapter
    ) async -> NuxExternResult? {
        switch call.name {
        case "healthAvailability":
            return .fields(await health.healthAvailability().orderedPrimerFields)
        case "requestHealthAccess":
            let read = extractHealthTypes(from: call.arguments["read"])
            let write = extractHealthTypes(from: call.arguments["write"])
            let result = await health.requestHealthAccess(read: read, write: write)
            return .fields(result.orderedPrimerFields)
        default:
            return nil
        }
    }

    private static func extractHealthTypes(from value: NuxValue?) -> [NuxHealthDataType] {
        guard case .list(let items)? = value else { return [] }
        return items.compactMap { item in
            guard case .string(let raw) = item else { return nil }
            return NuxHealthDataType(rawValue: raw)
        }
    }

    private static func routeAuthCall(
        _ call: NuxExternCall,
        auth: any NuxAuthAdapter
    ) async -> NuxExternResult? {
        switch call.name {
        case "biometricCapability":
            return .fields(await auth.biometricCapability().orderedPrimerFields)
        case "signInWithApple":
            let scopes: [NuxAuthScope]
            if case .list(let items)? = call.arguments["scopes"] {
                scopes = items.compactMap { item in
                    guard case .string(let raw) = item else { return nil }
                    return NuxAuthScope(rawValue: raw)
                }
            } else {
                scopes = []
            }
            return .fields(await auth.signInWithApple(scopes: scopes).orderedPrimerFields)
        case "signInWithGoogle":
            let autoSelect: Bool
            if case .bool(let flag)? = call.arguments["auto_select"] {
                autoSelect = flag
            } else {
                autoSelect = false
            }
            return .fields(await auth.signInWithGoogle(autoSelect: autoSelect).orderedPrimerFields)
        case "authenticatePasskey":
            let challenge: String?
            if case .string(let value)? = call.arguments["challenge"], !value.isEmpty {
                challenge = value
            } else {
                challenge = nil
            }
            return .fields(await auth.authenticatePasskey(challenge: challenge).orderedPrimerFields)
        case "authenticateWeb":
            guard case .string(let rawURL)? = call.arguments["url"],
                  let url = NuxDefaultAuthAdapter.validatedAuthURL(from: rawURL),
                  case .string(let scheme)? = call.arguments["callback_scheme"],
                  !scheme.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .fields(NuxWebAuthResult(status: .failed, callbackURL: nil).orderedPrimerFields)
            }
            let ephemeral: Bool
            if case .bool(let flag)? = call.arguments["ephemeral"] {
                ephemeral = flag
            } else {
                ephemeral = false
            }
            return .fields(await auth.authenticateWeb(
                url: url,
                callbackScheme: scheme,
                ephemeral: ephemeral
            ).orderedPrimerFields)
        case "authenticateBiometric":
            let reason: String
            if case .string(let text)? = call.arguments["reason"] {
                reason = text
            } else {
                reason = ""
            }
            let allowPasscode: Bool
            if case .bool(let flag)? = call.arguments["allow_passcode"] {
                allowPasscode = flag
            } else {
                allowPasscode = true
            }
            let status = await auth.authenticateBiometric(reason: reason, allowPasscode: allowPasscode)
            return .fields([.string(status.rawValue)])
        default:
            return nil
        }
    }

    private static func routeSystemCall(
        _ call: NuxExternCall,
        system: any NuxSystemAdapter
    ) async -> NuxExternResult? {
        switch call.name {
        case "share":
            let text: String?
            if case .string(let value)? = call.arguments["text"] { text = value } else { text = nil }
            let url: URL?
            if case .string(let raw)? = call.arguments["url"] {
                url = NuxDefaultAppAdapter.validatedLinkURL(from: raw)
            } else {
                url = nil
            }
            let title: String?
            if case .string(let value)? = call.arguments["title"] { title = value } else { title = nil }
            return .fields(await system.share(text: text, url: url, title: title).orderedPrimerFields)
        case "pickMedia":
            let kind: NuxMediaPickKind
            if case .string(let raw)? = call.arguments["kind"], let parsed = NuxMediaPickKind(rawValue: raw) {
                kind = parsed
            } else {
                kind = .images
            }
            let limit: Int
            if case .number(let n)? = call.arguments["limit"], n.isFinite {
                let clamped = min(max(n.rounded(), 1.0), 100.0)
                limit = Int(clamped)
            } else {
                limit = 1
            }
            return .fields(await system.pickMedia(kind: kind, limit: limit).orderedPrimerFields)
        case "pickContact":
            return .fields(await system.pickContact().orderedPrimerFields)
        default:
            return nil
        }
    }

    private static func extractHasIdentifier(from arguments: [String: NuxValue]) -> String? {
        for key in ["ios", "entitlement", "product", "id", "name"] {
            if case .string(let value)? = arguments[key], !value.isEmpty {
                return value
            }
        }
        if arguments.count == 1, case .string(let value)? = arguments.values.first, !value.isEmpty {
            return value
        }
        return nil
    }

    private static func mapStoreErrorToFailure(_ error: Error) -> NuxExternResult {
        if let storeError = error as? NuxStoreError {
            switch storeError {
            case .offline:
                return .failure(code: .offline, reason: "offline", message: "You're offline.")
            case .timeout:
                return .failure(code: .timeout, reason: "timeout", message: "The store did not answer in time.")
            case .other(let detail):
                return .failure(code: .error, reason: "store", message: detail)
            }
        }
        return mapErrorToFailure(error)
    }

    private static func mapErrorToFailure(_ error: Error) -> NuxExternResult {
        if let nuxError = error as? NuxError {
            switch nuxError {
            case .offline(let detail):
                return .failure(code: .offline, reason: "offline", message: detail)
            case .untrustedFeature(let detail):
                return .failure(code: .refused, reason: "untrusted_feature", message: detail)
            default:
                return .failure(code: .error, reason: "handler_error", message: nuxError.localizedDescription)
            }
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            switch nsError.code {
            case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost, NSURLErrorDataNotAllowed:
                return .failure(code: .offline, reason: "offline", message: error.localizedDescription)
            case NSURLErrorTimedOut:
                return .failure(code: .timeout, reason: "timeout", message: error.localizedDescription)
            default:
                break
            }
        }
        return .failure(code: .error, reason: "handler_error", message: error.localizedDescription)
    }
}

#if os(iOS) && !targetEnvironment(macCatalyst) && NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
extension NuxFailureCode {
    package var machineCode: NuxMachineFailureCode {
        switch self {
        case .offline: return .offline
        case .timeout: return .timeout
        case .refused: return .refused
        case .shape: return .shape
        case .error: return .error
        }
    }
}

extension NuxExternRouter {
    /// Produces a `NuxMachineEdge` `callHandler` closure bridging machine calls
    /// through this standalone router.
    package func makeMachineCallHandler(
        allowsHostExterns: Bool
    ) -> @Sendable (NuxMachineCall) -> Task<NuxMachineReply, any Error>? {
        return { [weak self] machineCall in
            guard let self else {
                return Task {
                    .failure(NuxMachineFailure(
                        code: .refused,
                        reason: "session_closed",
                        message: "Standalone Nux session is closed"
                    ))
                }
            }
            var args: [String: NuxValue] = [:]
            args.reserveCapacity(machineCall.arguments.count)
            for field in machineCall.arguments {
                args[field.name] = NuxValue(machineArgument: field.value)
            }
            let call = NuxExternCall(
                library: machineCall.library,
                name: machineCall.externName,
                awaited: machineCall.awaited,
                arguments: args
            )
            return Task {
                let result = await self.route(call, allowsHostExterns: allowsHostExterns)
                return Self.toMachineReply(result)
            }
        }
    }

    package static func toMachineReply(_ result: NuxExternResult) -> NuxMachineReply {
        switch result {
        case .ok(nil):
            return .answer([])
        case .ok(let value?):
            switch value {
            case .record(let fields):
                if fields.isEmpty {
                    return .answer([])
                }
                guard fields.count == 1, let (key, fieldValue) = fields.first else {
                    return .failure(NuxMachineFailure(
                        code: .shape,
                        reason: "unordered_record_reply",
                        message: "Multi-field shape replies must use NuxExternResult.fields([...]) in declaration order"
                    ))
                }
                guard let scalar = toScalarMachineValue(fieldValue) else {
                    return .failure(NuxMachineFailure(
                        code: .shape,
                        reason: "unsupported_reply_value",
                        message: "Extern reply field '\(key)' is not a scalar Primer reply value"
                    ))
                }
                return .answer([scalar])
            default:
                guard let scalar = toScalarMachineValue(value) else {
                    return .failure(NuxMachineFailure(
                        code: .shape,
                        reason: "unsupported_reply_value",
                        message: "Extern reply value is not a scalar Primer reply value"
                    ))
                }
                return .answer([scalar])
            }
        case .fields(let values):
            var encoded: [NuxMachineValue] = []
            encoded.reserveCapacity(values.count)
            for (index, item) in values.enumerated() {
                guard let scalar = toScalarMachineValue(item) else {
                    return .failure(NuxMachineFailure(
                        code: .shape,
                        reason: "unsupported_reply_value",
                        message: "Extern reply field at index \(index) is not a scalar Primer reply value"
                    ))
                }
                encoded.append(scalar)
            }
            return .answer(encoded)
        case .failure(let code, let reason, let message):
            return .failure(NuxMachineFailure(code: code.machineCode, reason: reason, message: message))
        }
    }

    private static func toScalarMachineValue(_ value: NuxValue) -> NuxMachineValue? {
        switch value {
        case .bool(let flag):
            return .bool(flag)
        case .number(let number):
            return number.isFinite ? .number(number) : nil
        case .string(let text):
            return .text(text)
        case .null:
            return .nothing
        case .durationMilliseconds, .momentMilliseconds, .list, .record:
            return nil
        }
    }
}

/// Fallback `NuxMachineStore` handed to `NuxMachineEdge` when standalone
/// `NuxExternRouter` intercepts all client calls.
package struct NuxStandaloneFallbackStore: NuxMachineStore {
    package init() {}

    package func perform(_ call: NuxMachineCall) -> Task<NuxMachineReply, any Error> {
        let label = NuxExternKey(library: call.library, name: call.externName).displayName
        return Task {
            .failure(NuxMachineFailure(
                code: .refused,
                reason: "unhandled_extern",
                message: "No host handler registered for extern '\(label)'"
            ))
        }
    }
}
#endif
