import Foundation
import UserNotifications
#if os(iOS) && !targetEnvironment(macCatalyst)
import UIKit
#if canImport(AppTrackingTransparency)
import AppTrackingTransparency
#endif
#endif

/// Authorization state reported for `nux/app` `PermissionStatus.state`.
public enum NuxPermissionState: String, Equatable, Hashable, Sendable {
    case unknown
    case prompt
    case granted
    case denied
}

/// Result matching `nux/app` `PermissionStatus` (`state`, `can_prompt`).
public struct NuxPermissionStatus: Equatable, Hashable, Sendable {
    public let state: NuxPermissionState
    public let canPrompt: Bool

    public init(state: NuxPermissionState, canPrompt: Bool = false) {
        self.state = state
        self.canPrompt = canPrompt
    }

    public static let unknown = NuxPermissionStatus(state: .unknown, canPrompt: false)
    public static let prompt = NuxPermissionStatus(state: .prompt, canPrompt: true)
    public static let granted = NuxPermissionStatus(state: .granted, canPrompt: false)
    public static let denied = NuxPermissionStatus(state: .denied, canPrompt: false)

    public static func denied(canPrompt: Bool) -> NuxPermissionStatus {
        NuxPermissionStatus(state: .denied, canPrompt: canPrompt)
    }

    package var orderedPrimerFields: [NuxValue] {
        [.string(state.rawValue), .bool(canPrompt)]
    }
}

/// Authorization state reported for `nux/app` `LimitedPermissionStatus.state`
/// (`photos`, `contacts`).
public enum NuxLimitedPermissionState: String, Equatable, Hashable, Sendable {
    case unknown
    case prompt
    case granted
    case limited
    case denied
}

/// Result matching `nux/app` `LimitedPermissionStatus` (`state`, `can_prompt`).
public struct NuxLimitedPermissionStatus: Equatable, Hashable, Sendable {
    public let state: NuxLimitedPermissionState
    public let canPrompt: Bool

    public init(state: NuxLimitedPermissionState, canPrompt: Bool = false) {
        self.state = state
        self.canPrompt = canPrompt
    }

    public static let unknown = NuxLimitedPermissionStatus(state: .unknown, canPrompt: false)
    public static let prompt = NuxLimitedPermissionStatus(state: .prompt, canPrompt: true)
    public static let granted = NuxLimitedPermissionStatus(state: .granted, canPrompt: false)
    public static let limited = NuxLimitedPermissionStatus(state: .limited, canPrompt: false)
    public static let denied = NuxLimitedPermissionStatus(state: .denied, canPrompt: false)

    public static func limited(canPrompt: Bool) -> NuxLimitedPermissionStatus {
        NuxLimitedPermissionStatus(state: .limited, canPrompt: canPrompt)
    }

    package var orderedPrimerFields: [NuxValue] {
        [.string(state.rawValue), .bool(canPrompt)]
    }
}

/// Authorization state reported for `nux/app` `LocationPermissionStatus.state`.
public enum NuxLocationPermissionState: String, Equatable, Hashable, Sendable {
    case unknown
    case prompt
    case whenInUse = "when_in_use"
    case always
    case once
    case denied
}

/// Location precision reported for `nux/app` `LocationPermissionStatus.accuracy`.
public enum NuxLocationAccuracy: String, Equatable, Hashable, Sendable {
    case unknown
    case precise
    case approximate
}

/// Result matching `nux/app` `LocationPermissionStatus` (`state`, `accuracy`, `can_prompt`).
public struct NuxLocationPermissionStatus: Equatable, Hashable, Sendable {
    public let state: NuxLocationPermissionState
    public let accuracy: NuxLocationAccuracy
    public let canPrompt: Bool

    public init(
        state: NuxLocationPermissionState,
        accuracy: NuxLocationAccuracy = .unknown,
        canPrompt: Bool = false
    ) {
        self.state = state
        self.accuracy = accuracy
        self.canPrompt = canPrompt
    }

    public static let unknown = NuxLocationPermissionStatus(state: .unknown, accuracy: .unknown, canPrompt: false)
    public static let prompt = NuxLocationPermissionStatus(state: .prompt, accuracy: .unknown, canPrompt: true)
    public static let denied = NuxLocationPermissionStatus(state: .denied, accuracy: .unknown, canPrompt: false)

    package var orderedPrimerFields: [NuxValue] {
        [.string(state.rawValue), .string(accuracy.rawValue), .bool(canPrompt)]
    }
}

/// Requested Calendar access scope for `calendarStatus` / `requestCalendarPermission`.
public enum NuxCalendarAccess: String, Equatable, Hashable, Sendable {
    case full
    case writeOnly = "write_only"
}

/// Optional target page for `openAppSettings(section:)`.
public enum NuxAppSettingsSection: String, Equatable, Hashable, Sendable {
    case app
    case notifications
    case location
    case alarms
    case battery
    case usage
    case overlay
}

/// Optional pluggable provider for Info.plist-gated iOS permission frameworks
/// (`AVFoundation`, `Photos`, `CoreLocation`, `Contacts`, `EventKit`, `CoreBluetooth`,
/// `CoreMotion`, `Speech`). Shipped in the separate `NuxPermissions` SPM product so
/// core `Nux` never links usage-description-gated frameworks unless the app opts in.
public protocol NuxPermissionsProvider: Sendable {
    func cameraStatus() async -> NuxPermissionStatus
    func requestCameraPermission() async -> NuxPermissionStatus
    func microphoneStatus() async -> NuxPermissionStatus
    func requestMicrophonePermission() async -> NuxPermissionStatus
    func photosStatus() async -> NuxLimitedPermissionStatus
    func requestPhotosPermission() async -> NuxLimitedPermissionStatus
    func photosAddOnlyStatus() async -> NuxPermissionStatus
    func requestPhotosAddOnlyPermission() async -> NuxPermissionStatus
    func locationStatus() async -> NuxLocationPermissionStatus
    func requestLocationPermission(accuracy: NuxLocationAccuracy?) async -> NuxLocationPermissionStatus
    func requestBackgroundLocationPermission() async -> NuxLocationPermissionStatus
    func contactsStatus() async -> NuxLimitedPermissionStatus
    func requestContactsPermission() async -> NuxLimitedPermissionStatus
    func calendarStatus(access: NuxCalendarAccess?) async -> NuxPermissionStatus
    func requestCalendarPermission(access: NuxCalendarAccess?) async -> NuxPermissionStatus
    func remindersStatus() async -> NuxPermissionStatus
    func requestRemindersPermission() async -> NuxPermissionStatus
    func bluetoothStatus() async -> NuxPermissionStatus
    func requestBluetoothPermission() async -> NuxPermissionStatus
    func motionStatus() async -> NuxPermissionStatus
    func requestMotionPermission() async -> NuxPermissionStatus
    func localNetworkStatus() async -> NuxPermissionStatus
    func requestLocalNetworkPermission() async -> NuxPermissionStatus
    func speechRecognitionStatus() async -> NuxPermissionStatus
    func requestSpeechRecognitionPermission() async -> NuxPermissionStatus
    func screenTimeStatus() async -> NuxPermissionStatus
    func requestScreenTimePermission() async -> NuxPermissionStatus
}

public extension NuxPermissionsProvider {
    func cameraStatus() async -> NuxPermissionStatus { .unknown }
    func requestCameraPermission() async -> NuxPermissionStatus { .unknown }
    func microphoneStatus() async -> NuxPermissionStatus { .unknown }
    func requestMicrophonePermission() async -> NuxPermissionStatus { .unknown }
    func photosStatus() async -> NuxLimitedPermissionStatus { .unknown }
    func requestPhotosPermission() async -> NuxLimitedPermissionStatus { .unknown }
    func photosAddOnlyStatus() async -> NuxPermissionStatus { .unknown }
    func requestPhotosAddOnlyPermission() async -> NuxPermissionStatus { .unknown }
    func locationStatus() async -> NuxLocationPermissionStatus { .unknown }
    func requestLocationPermission(accuracy: NuxLocationAccuracy?) async -> NuxLocationPermissionStatus { .unknown }
    func requestBackgroundLocationPermission() async -> NuxLocationPermissionStatus { .unknown }
    func contactsStatus() async -> NuxLimitedPermissionStatus { .unknown }
    func requestContactsPermission() async -> NuxLimitedPermissionStatus { .unknown }
    func calendarStatus(access: NuxCalendarAccess?) async -> NuxPermissionStatus { .unknown }
    func requestCalendarPermission(access: NuxCalendarAccess?) async -> NuxPermissionStatus { .unknown }
    func remindersStatus() async -> NuxPermissionStatus { .unknown }
    func requestRemindersPermission() async -> NuxPermissionStatus { .unknown }
    func bluetoothStatus() async -> NuxPermissionStatus { .unknown }
    func requestBluetoothPermission() async -> NuxPermissionStatus { .unknown }
    func motionStatus() async -> NuxPermissionStatus { .unknown }
    func requestMotionPermission() async -> NuxPermissionStatus { .unknown }
    func localNetworkStatus() async -> NuxPermissionStatus { .unknown }
    func requestLocalNetworkPermission() async -> NuxPermissionStatus { .unknown }
    func speechRecognitionStatus() async -> NuxPermissionStatus { .unknown }
    func requestSpeechRecognitionPermission() async -> NuxPermissionStatus { .unknown }
    func screenTimeStatus() async -> NuxPermissionStatus { .unknown }
    func requestScreenTimePermission() async -> NuxPermissionStatus { .unknown }
}

/// Host adapter answering `nux/app` client externs (`open_link`, `openAppSettings`,
/// and OS permission status / prompts) with zero Nuxie Cloud dependency.
public protocol NuxAppAdapter: Sendable {
    func openLink(_ url: URL) async -> Bool
    func openAppSettings(section: NuxAppSettingsSection?) async -> Bool
    func notificationStatus() async -> NuxPermissionStatus
    func requestNotificationPermission(provisional: Bool) async -> NuxPermissionStatus
    func trackingStatus() async -> NuxPermissionStatus
    func requestTrackingPermission() async -> NuxPermissionStatus
    func cameraStatus() async -> NuxPermissionStatus
    func requestCameraPermission() async -> NuxPermissionStatus
    func microphoneStatus() async -> NuxPermissionStatus
    func requestMicrophonePermission() async -> NuxPermissionStatus
    func photosStatus() async -> NuxLimitedPermissionStatus
    func requestPhotosPermission() async -> NuxLimitedPermissionStatus
    func photosAddOnlyStatus() async -> NuxPermissionStatus
    func requestPhotosAddOnlyPermission() async -> NuxPermissionStatus
    func locationStatus() async -> NuxLocationPermissionStatus
    func requestLocationPermission(accuracy: NuxLocationAccuracy?) async -> NuxLocationPermissionStatus
    func requestBackgroundLocationPermission() async -> NuxLocationPermissionStatus
    func contactsStatus() async -> NuxLimitedPermissionStatus
    func requestContactsPermission() async -> NuxLimitedPermissionStatus
    func calendarStatus(access: NuxCalendarAccess?) async -> NuxPermissionStatus
    func requestCalendarPermission(access: NuxCalendarAccess?) async -> NuxPermissionStatus
    func remindersStatus() async -> NuxPermissionStatus
    func requestRemindersPermission() async -> NuxPermissionStatus
    func bluetoothStatus() async -> NuxPermissionStatus
    func requestBluetoothPermission() async -> NuxPermissionStatus
    func motionStatus() async -> NuxPermissionStatus
    func requestMotionPermission() async -> NuxPermissionStatus
    func localNetworkStatus() async -> NuxPermissionStatus
    func requestLocalNetworkPermission() async -> NuxPermissionStatus
    func speechRecognitionStatus() async -> NuxPermissionStatus
    func requestSpeechRecognitionPermission() async -> NuxPermissionStatus
    func screenTimeStatus() async -> NuxPermissionStatus
    func requestScreenTimePermission() async -> NuxPermissionStatus
    func exactAlarmStatus() async -> NuxPermissionStatus
    func requestExactAlarmPermission() async -> NuxPermissionStatus
    func batteryOptimizationStatus() async -> NuxPermissionStatus
    func requestIgnoreBatteryOptimizations() async -> NuxPermissionStatus
    func usageAccessStatus() async -> NuxPermissionStatus
    func requestUsageAccessPermission() async -> NuxPermissionStatus
    func overlayStatus() async -> NuxPermissionStatus
    func requestOverlayPermission() async -> NuxPermissionStatus
}

public extension NuxAppAdapter {
    func openAppSettings(section: NuxAppSettingsSection?) async -> Bool { false }
    func cameraStatus() async -> NuxPermissionStatus { .unknown }
    func requestCameraPermission() async -> NuxPermissionStatus { .unknown }
    func microphoneStatus() async -> NuxPermissionStatus { .unknown }
    func requestMicrophonePermission() async -> NuxPermissionStatus { .unknown }
    func photosStatus() async -> NuxLimitedPermissionStatus { .unknown }
    func requestPhotosPermission() async -> NuxLimitedPermissionStatus { .unknown }
    func photosAddOnlyStatus() async -> NuxPermissionStatus { .unknown }
    func requestPhotosAddOnlyPermission() async -> NuxPermissionStatus { .unknown }
    func locationStatus() async -> NuxLocationPermissionStatus { .unknown }
    func requestLocationPermission(accuracy: NuxLocationAccuracy?) async -> NuxLocationPermissionStatus { .unknown }
    func requestBackgroundLocationPermission() async -> NuxLocationPermissionStatus { .unknown }
    func contactsStatus() async -> NuxLimitedPermissionStatus { .unknown }
    func requestContactsPermission() async -> NuxLimitedPermissionStatus { .unknown }
    func calendarStatus(access: NuxCalendarAccess?) async -> NuxPermissionStatus { .unknown }
    func requestCalendarPermission(access: NuxCalendarAccess?) async -> NuxPermissionStatus { .unknown }
    func remindersStatus() async -> NuxPermissionStatus { .unknown }
    func requestRemindersPermission() async -> NuxPermissionStatus { .unknown }
    func bluetoothStatus() async -> NuxPermissionStatus { .unknown }
    func requestBluetoothPermission() async -> NuxPermissionStatus { .unknown }
    func motionStatus() async -> NuxPermissionStatus { .unknown }
    func requestMotionPermission() async -> NuxPermissionStatus { .unknown }
    func localNetworkStatus() async -> NuxPermissionStatus { .unknown }
    func requestLocalNetworkPermission() async -> NuxPermissionStatus { .unknown }
    func speechRecognitionStatus() async -> NuxPermissionStatus { .unknown }
    func requestSpeechRecognitionPermission() async -> NuxPermissionStatus { .unknown }
    func screenTimeStatus() async -> NuxPermissionStatus { .unknown }
    func requestScreenTimePermission() async -> NuxPermissionStatus { .unknown }
    func exactAlarmStatus() async -> NuxPermissionStatus { .granted }
    func requestExactAlarmPermission() async -> NuxPermissionStatus { .granted }
    func batteryOptimizationStatus() async -> NuxPermissionStatus { .unknown }
    func requestIgnoreBatteryOptimizations() async -> NuxPermissionStatus { .unknown }
    func usageAccessStatus() async -> NuxPermissionStatus { .unknown }
    func requestUsageAccessPermission() async -> NuxPermissionStatus { .unknown }
    func overlayStatus() async -> NuxPermissionStatus { .unknown }
    func requestOverlayPermission() async -> NuxPermissionStatus { .unknown }
}

/// Default standalone `nux/app` adapter backed by `UIApplication.shared.open`,
/// `UNUserNotificationCenter`, and (on iOS when configured in `Info.plist`)
/// `ATTrackingManager`. Additional Info.plist-gated permissions (Camera, Mic,
/// Photos, Location, Contacts, Calendar, Reminders, Bluetooth, Motion, Speech)
/// can be enabled by passing `NuxSystemPermissionsProvider()` from the optional
/// `NuxPermissions` product.
public struct NuxDefaultAppAdapter: NuxAppAdapter, Sendable {
    private let openLinkOverride: (@Sendable (URL) async -> Bool)?
    private let openAppSettingsOverride: (@Sendable (NuxAppSettingsSection?) async -> Bool)?
    private let notificationStatusOverride: (@Sendable () async -> NuxPermissionStatus)?
    private let requestNotificationPermissionOverride: (@Sendable (Bool) async -> NuxPermissionStatus)?
    private let trackingStatusOverride: (@Sendable () async -> NuxPermissionStatus)?
    private let requestTrackingPermissionOverride: (@Sendable () async -> NuxPermissionStatus)?
    private let permissionsProvider: (any NuxPermissionsProvider)?
    private let infoPlistLookup: @Sendable (String) -> Any?
    #if os(iOS) && !targetEnvironment(macCatalyst)
    private let windowSceneProvider: (@MainActor @Sendable () -> UIWindowScene?)?
    #endif

    public init(
        openLink: (@Sendable (URL) async -> Bool)? = nil,
        openAppSettings: (@Sendable (NuxAppSettingsSection?) async -> Bool)? = nil,
        notificationStatus: (@Sendable () async -> NuxPermissionStatus)? = nil,
        requestNotificationPermission: (@Sendable (Bool) async -> NuxPermissionStatus)? = nil,
        trackingStatus: (@Sendable () async -> NuxPermissionStatus)? = nil,
        requestTrackingPermission: (@Sendable () async -> NuxPermissionStatus)? = nil,
        permissions: (any NuxPermissionsProvider)? = nil
    ) {
        self.init(
            openLink: openLink,
            openAppSettings: openAppSettings,
            notificationStatus: notificationStatus,
            requestNotificationPermission: requestNotificationPermission,
            trackingStatus: trackingStatus,
            requestTrackingPermission: requestTrackingPermission,
            permissions: permissions,
            infoPlistLookup: { Bundle.main.object(forInfoDictionaryKey: $0) }
        )
    }

    package init(
        openLink: (@Sendable (URL) async -> Bool)? = nil,
        openAppSettings: (@Sendable (NuxAppSettingsSection?) async -> Bool)? = nil,
        notificationStatus: (@Sendable () async -> NuxPermissionStatus)? = nil,
        requestNotificationPermission: (@Sendable (Bool) async -> NuxPermissionStatus)? = nil,
        trackingStatus: (@Sendable () async -> NuxPermissionStatus)? = nil,
        requestTrackingPermission: (@Sendable () async -> NuxPermissionStatus)? = nil,
        permissions: (any NuxPermissionsProvider)? = nil,
        infoPlistLookup: @escaping @Sendable (String) -> Any?
    ) {
        self.openLinkOverride = openLink
        self.openAppSettingsOverride = openAppSettings
        self.notificationStatusOverride = notificationStatus
        self.requestNotificationPermissionOverride = requestNotificationPermission
        self.trackingStatusOverride = trackingStatus
        self.requestTrackingPermissionOverride = requestTrackingPermission
        self.permissionsProvider = permissions
        self.infoPlistLookup = infoPlistLookup
        #if os(iOS) && !targetEnvironment(macCatalyst)
        self.windowSceneProvider = nil
        #endif
    }

    #if os(iOS) && !targetEnvironment(macCatalyst)
    package var hasCustomWindowSceneProvider: Bool {
        windowSceneProvider != nil
    }

    package func binding(windowSceneProvider: @escaping @MainActor @Sendable () -> UIWindowScene?) -> NuxDefaultAppAdapter {
        NuxDefaultAppAdapter(
            openLink: openLinkOverride,
            openAppSettings: openAppSettingsOverride,
            notificationStatus: notificationStatusOverride,
            requestNotificationPermission: requestNotificationPermissionOverride,
            trackingStatus: trackingStatusOverride,
            requestTrackingPermission: requestTrackingPermissionOverride,
            permissions: permissionsProvider,
            infoPlistLookup: infoPlistLookup,
            windowSceneProvider: windowSceneProvider
        )
    }

    private init(
        openLink: (@Sendable (URL) async -> Bool)?,
        openAppSettings: (@Sendable (NuxAppSettingsSection?) async -> Bool)?,
        notificationStatus: (@Sendable () async -> NuxPermissionStatus)?,
        requestNotificationPermission: (@Sendable (Bool) async -> NuxPermissionStatus)?,
        trackingStatus: (@Sendable () async -> NuxPermissionStatus)?,
        requestTrackingPermission: (@Sendable () async -> NuxPermissionStatus)?,
        permissions: (any NuxPermissionsProvider)?,
        infoPlistLookup: @escaping @Sendable (String) -> Any?,
        windowSceneProvider: (@MainActor @Sendable () -> UIWindowScene?)?
    ) {
        self.openLinkOverride = openLink
        self.openAppSettingsOverride = openAppSettings
        self.notificationStatusOverride = notificationStatus
        self.requestNotificationPermissionOverride = requestNotificationPermission
        self.trackingStatusOverride = trackingStatus
        self.requestTrackingPermissionOverride = requestTrackingPermission
        self.permissionsProvider = permissions
        self.infoPlistLookup = infoPlistLookup
        self.windowSceneProvider = windowSceneProvider
    }
    #endif

    /// Validates a link URL string for `nux/app`'s `open_link(url:)` extern.
    /// Allows `http`/`https` URLs with a non-empty host and safe custom deep-link
    /// schemes while rejecting empty, malformed, control-character, whitespace,
    /// or dangerous schemes (`javascript:`, `data:`, `file:`, `vbscript:`, `blob:`, `about:`).
    public static func validatedLinkURL(from raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }),
              !trimmed.contains(where: { $0.isNewline || $0.isWhitespace }),
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              !scheme.isEmpty else {
            return nil
        }
        let blockedSchemes: Set<String> = ["javascript", "data", "file", "vbscript", "blob", "about"]
        guard !blockedSchemes.contains(scheme) else { return nil }
        let scalars = Array(scheme.unicodeScalars)
        guard let first = scalars.first,
              first >= "a" && first <= "z",
              scalars.allSatisfy({
                  ($0 >= "a" && $0 <= "z") || ($0 >= "0" && $0 <= "9") || $0 == "+" || $0 == "-" || $0 == "."
              }) else {
            return nil
        }
        if scheme == "http" || scheme == "https" {
            guard let host = url.host, !host.isEmpty else { return nil }
            return url
        }
        let suffix = trimmed.dropFirst(scheme.count + 1)
        guard !suffix.isEmpty, suffix != "//" else { return nil }
        return url
    }

    public func openLink(_ url: URL) async -> Bool {
        if let openLinkOverride {
            return await openLinkOverride(url)
        }
        #if os(iOS) && !targetEnvironment(macCatalyst)
        return await Self.openURLOnMainActor(url)
        #else
        return false
        #endif
    }

    public func openAppSettings(section: NuxAppSettingsSection?) async -> Bool {
        if let openAppSettingsOverride {
            return await openAppSettingsOverride(section)
        }
        #if os(iOS) && !targetEnvironment(macCatalyst)
        let targetString: String
        if section == .notifications, #available(iOS 16.0, *) {
            targetString = UIApplication.openNotificationSettingsURLString
        } else {
            targetString = UIApplication.openSettingsURLString
        }
        guard let url = URL(string: targetString) else { return false }
        return await openSettingsAndAwaitReturn(url)
        #else
        return false
        #endif
    }

    private static var supportsUserNotificationCenter: Bool {
        guard let bundleIdentifier = Bundle.main.bundleIdentifier, !bundleIdentifier.isEmpty else {
            return false
        }
        let pathExtension = Bundle.main.bundleURL.pathExtension.lowercased()
        return pathExtension == "app" || pathExtension == "appex"
    }

    public func notificationStatus() async -> NuxPermissionStatus {
        if let notificationStatusOverride {
            return await notificationStatusOverride()
        }
        guard Self.supportsUserNotificationCenter else {
            return .unknown
        }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        return Self.mapNotificationStatus(settings.authorizationStatus)
    }

    public func requestNotificationPermission(provisional: Bool = false) async -> NuxPermissionStatus {
        if let requestNotificationPermissionOverride {
            return await requestNotificationPermissionOverride(provisional)
        }
        guard Self.supportsUserNotificationCenter else {
            return .unknown
        }
        var options: UNAuthorizationOptions = [.alert, .badge, .sound]
        if provisional {
            options.insert(.provisional)
        }
        do {
            _ = try await UNUserNotificationCenter.current().requestAuthorization(options: options)
        } catch {
            // Re-read current status so callers still receive an accurate state.
        }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        return Self.mapNotificationStatus(settings.authorizationStatus)
    }

    public func trackingStatus() async -> NuxPermissionStatus {
        if let trackingStatusOverride {
            return await trackingStatusOverride()
        }
        #if os(iOS) && !targetEnvironment(macCatalyst) && canImport(AppTrackingTransparency)
        guard hasInfoPlistString("NSUserTrackingUsageDescription") else {
            return .unknown
        }
        return Self.mapTrackingStatus(ATTrackingManager.trackingAuthorizationStatus)
        #else
        return .unknown
        #endif
    }

    public func requestTrackingPermission() async -> NuxPermissionStatus {
        if let requestTrackingPermissionOverride {
            return await requestTrackingPermissionOverride()
        }
        #if os(iOS) && !targetEnvironment(macCatalyst) && canImport(AppTrackingTransparency)
        // Guard against TCC abort when the host app does not declare NSUserTrackingUsageDescription.
        guard hasInfoPlistString("NSUserTrackingUsageDescription") else {
            return .unknown
        }
        let status = await ATTrackingManager.requestTrackingAuthorization()
        return Self.mapTrackingStatus(status)
        #else
        return .unknown
        #endif
    }

    public func cameraStatus() async -> NuxPermissionStatus {
        await permissionsProvider?.cameraStatus() ?? .unknown
    }

    public func requestCameraPermission() async -> NuxPermissionStatus {
        await permissionsProvider?.requestCameraPermission() ?? .unknown
    }

    public func microphoneStatus() async -> NuxPermissionStatus {
        await permissionsProvider?.microphoneStatus() ?? .unknown
    }

    public func requestMicrophonePermission() async -> NuxPermissionStatus {
        await permissionsProvider?.requestMicrophonePermission() ?? .unknown
    }

    public func photosStatus() async -> NuxLimitedPermissionStatus {
        await permissionsProvider?.photosStatus() ?? .unknown
    }

    public func requestPhotosPermission() async -> NuxLimitedPermissionStatus {
        await permissionsProvider?.requestPhotosPermission() ?? .unknown
    }

    public func photosAddOnlyStatus() async -> NuxPermissionStatus {
        await permissionsProvider?.photosAddOnlyStatus() ?? .unknown
    }

    public func requestPhotosAddOnlyPermission() async -> NuxPermissionStatus {
        await permissionsProvider?.requestPhotosAddOnlyPermission() ?? .unknown
    }

    public func locationStatus() async -> NuxLocationPermissionStatus {
        await permissionsProvider?.locationStatus() ?? .unknown
    }

    public func requestLocationPermission(accuracy: NuxLocationAccuracy?) async -> NuxLocationPermissionStatus {
        await permissionsProvider?.requestLocationPermission(accuracy: accuracy) ?? .unknown
    }

    public func requestBackgroundLocationPermission() async -> NuxLocationPermissionStatus {
        await permissionsProvider?.requestBackgroundLocationPermission() ?? .unknown
    }

    public func contactsStatus() async -> NuxLimitedPermissionStatus {
        await permissionsProvider?.contactsStatus() ?? .unknown
    }

    public func requestContactsPermission() async -> NuxLimitedPermissionStatus {
        await permissionsProvider?.requestContactsPermission() ?? .unknown
    }

    public func calendarStatus(access: NuxCalendarAccess?) async -> NuxPermissionStatus {
        await permissionsProvider?.calendarStatus(access: access) ?? .unknown
    }

    public func requestCalendarPermission(access: NuxCalendarAccess?) async -> NuxPermissionStatus {
        await permissionsProvider?.requestCalendarPermission(access: access) ?? .unknown
    }

    public func remindersStatus() async -> NuxPermissionStatus {
        await permissionsProvider?.remindersStatus() ?? .unknown
    }

    public func requestRemindersPermission() async -> NuxPermissionStatus {
        await permissionsProvider?.requestRemindersPermission() ?? .unknown
    }

    public func bluetoothStatus() async -> NuxPermissionStatus {
        await permissionsProvider?.bluetoothStatus() ?? .unknown
    }

    public func requestBluetoothPermission() async -> NuxPermissionStatus {
        await permissionsProvider?.requestBluetoothPermission() ?? .unknown
    }

    public func motionStatus() async -> NuxPermissionStatus {
        await permissionsProvider?.motionStatus() ?? .unknown
    }

    public func requestMotionPermission() async -> NuxPermissionStatus {
        await permissionsProvider?.requestMotionPermission() ?? .unknown
    }

    public func localNetworkStatus() async -> NuxPermissionStatus {
        await permissionsProvider?.localNetworkStatus() ?? .unknown
    }

    public func requestLocalNetworkPermission() async -> NuxPermissionStatus {
        await permissionsProvider?.requestLocalNetworkPermission() ?? .unknown
    }

    public func speechRecognitionStatus() async -> NuxPermissionStatus {
        await permissionsProvider?.speechRecognitionStatus() ?? .unknown
    }

    public func requestSpeechRecognitionPermission() async -> NuxPermissionStatus {
        await permissionsProvider?.requestSpeechRecognitionPermission() ?? .unknown
    }

    public func screenTimeStatus() async -> NuxPermissionStatus {
        await permissionsProvider?.screenTimeStatus() ?? .unknown
    }

    public func requestScreenTimePermission() async -> NuxPermissionStatus {
        await permissionsProvider?.requestScreenTimePermission() ?? .unknown
    }

    public func exactAlarmStatus() async -> NuxPermissionStatus { .granted }
    public func requestExactAlarmPermission() async -> NuxPermissionStatus { .granted }
    public func batteryOptimizationStatus() async -> NuxPermissionStatus { .unknown }
    public func requestIgnoreBatteryOptimizations() async -> NuxPermissionStatus { .unknown }
    public func usageAccessStatus() async -> NuxPermissionStatus { .unknown }
    public func requestUsageAccessPermission() async -> NuxPermissionStatus { .unknown }
    public func overlayStatus() async -> NuxPermissionStatus { .unknown }
    public func requestOverlayPermission() async -> NuxPermissionStatus { .unknown }

    private static func mapNotificationStatus(_ status: UNAuthorizationStatus) -> NuxPermissionStatus {
        switch status {
        case .notDetermined:
            return .prompt
        case .authorized, .provisional:
            return .granted
        case .denied:
            return .denied
        #if os(iOS)
        case .ephemeral:
            return .granted
        #endif
        @unknown default:
            return .unknown
        }
    }

    #if os(iOS) && !targetEnvironment(macCatalyst)
    private func hasInfoPlistString(_ key: String) -> Bool {
        guard let value = infoPlistLookup(key) as? String else {
            return false
        }
        return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @MainActor
    private static func openURLOnMainActor(_ url: URL) async -> Bool {
        await UIApplication.shared.open(url)
    }

    @MainActor
    private func openSettingsAndAwaitReturn(_ url: URL) async -> Bool {
        let originatingScene = windowSceneProvider?()
        let observerBox = SettingsReturnObserver()
        // Arm lifecycle observers synchronously BEFORE opening Settings so a fast
        // scene deactivation is never missed.
        observerBox.arm(scene: originatingScene)
        let opened = await UIApplication.shared.open(url)
        guard opened else {
            observerBox.cancel()
            return false
        }
        await withTaskCancellationHandler {
            await observerBox.waitUntilReactivated()
        } onCancel: {
            Task { @MainActor in
                observerBox.cancel()
            }
        }
        return true
    }

    #if canImport(AppTrackingTransparency)
    private static func mapTrackingStatus(_ status: ATTrackingManager.AuthorizationStatus) -> NuxPermissionStatus {
        switch status {
        case .notDetermined:
            return .prompt
        case .authorized:
            return .granted
        case .denied, .restricted:
            return .denied
        @unknown default:
            return .unknown
        }
    }
    #endif
    #endif
}

#if os(iOS) && !targetEnvironment(macCatalyst)
@MainActor
private final class SettingsReturnObserver {
    private var resignToken: (any NSObjectProtocol)?
    private var activeToken: (any NSObjectProtocol)?
    private var deactivationWatchdog: Task<Void, Never>?
    private var sawDeactivation = false
    private var continuation: CheckedContinuation<Void, Never>?
    private var finished = false

    func arm(scene: UIWindowScene?) {
        guard !finished, resignToken == nil, activeToken == nil else { return }
        let center = NotificationCenter.default
        let deactivateName: Notification.Name = scene != nil
            ? UIScene.willDeactivateNotification
            : UIApplication.willResignActiveNotification
        let activateName: Notification.Name = scene != nil
            ? UIScene.didActivateNotification
            : UIApplication.didBecomeActiveNotification

        resignToken = center.addObserver(
            forName: deactivateName,
            object: scene,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.sawDeactivation = true
                self?.deactivationWatchdog?.cancel()
                self?.deactivationWatchdog = nil
            }
        }
        activeToken = center.addObserver(
            forName: activateName,
            object: scene,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.sawDeactivation else { return }
                self.complete()
            }
        }
    }

    func waitUntilReactivated() async {
        guard !finished else { return }
        // If Settings opened without deactivating the observed scene (for example,
        // side-by-side Split View or a no-op open), settle after a short grace window
        // so the awaited Primer mutation never hangs indefinitely.
        if !sawDeactivation && deactivationWatchdog == nil {
            deactivationWatchdog = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard let self, !self.finished, !self.sawDeactivation else { return }
                self.complete()
            }
        }
        await withCheckedContinuation { continuation in
            if finished {
                continuation.resume()
                return
            }
            self.continuation = continuation
        }
    }

    func cancel() {
        complete()
    }

    private func complete() {
        guard !finished else { return }
        finished = true
        deactivationWatchdog?.cancel()
        deactivationWatchdog = nil
        let center = NotificationCenter.default
        if let resignToken {
            center.removeObserver(resignToken)
            self.resignToken = nil
        }
        if let activeToken {
            center.removeObserver(activeToken)
            self.activeToken = nil
        }
        if let continuation {
            self.continuation = nil
            continuation.resume()
        }
    }
}
#endif
