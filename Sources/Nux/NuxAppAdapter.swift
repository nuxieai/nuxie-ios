import Foundation
import UserNotifications
#if os(iOS) && !targetEnvironment(macCatalyst)
import UIKit
#if canImport(AppTrackingTransparency)
import AppTrackingTransparency
#endif
#endif

/// Authorization status reported for `nux/app` `PermissionStatus.state`.
public enum NuxPermissionState: String, Equatable, Hashable, Sendable {
    case unknown
    case prompt
    case granted
    case denied
}

/// Host adapter answering `nux/app` client externs (`open_link` and OS permission
/// status / prompts) with zero Nuxie Cloud dependency.
public protocol NuxAppAdapter: Sendable {
    func openLink(_ url: URL) async -> Bool
    func notificationStatus() async -> NuxPermissionState
    func requestNotificationPermission() async -> NuxPermissionState
    func trackingStatus() async -> NuxPermissionState
    func requestTrackingPermission() async -> NuxPermissionState
}

public extension NuxAppAdapter {
    func notificationStatus() async -> NuxPermissionState { .unknown }
    func requestNotificationPermission() async -> NuxPermissionState { .unknown }
    func trackingStatus() async -> NuxPermissionState { .unknown }
    func requestTrackingPermission() async -> NuxPermissionState { .unknown }
}

/// Default standalone `nux/app` adapter backed by `UIApplication.shared.open`,
/// `UNUserNotificationCenter`, and (on iOS when configured in `Info.plist`)
/// `ATTrackingManager`. Any individual hook may be overridden via closures.
public struct NuxDefaultAppAdapter: NuxAppAdapter, Sendable {
    private let openLinkOverride: (@Sendable (URL) async -> Bool)?
    private let notificationStatusOverride: (@Sendable () async -> NuxPermissionState)?
    private let requestNotificationPermissionOverride: (@Sendable () async -> NuxPermissionState)?
    private let trackingStatusOverride: (@Sendable () async -> NuxPermissionState)?
    private let requestTrackingPermissionOverride: (@Sendable () async -> NuxPermissionState)?

    public init(
        openLink: (@Sendable (URL) async -> Bool)? = nil,
        notificationStatus: (@Sendable () async -> NuxPermissionState)? = nil,
        requestNotificationPermission: (@Sendable () async -> NuxPermissionState)? = nil,
        trackingStatus: (@Sendable () async -> NuxPermissionState)? = nil,
        requestTrackingPermission: (@Sendable () async -> NuxPermissionState)? = nil
    ) {
        self.openLinkOverride = openLink
        self.notificationStatusOverride = notificationStatus
        self.requestNotificationPermissionOverride = requestNotificationPermission
        self.trackingStatusOverride = trackingStatus
        self.requestTrackingPermissionOverride = requestTrackingPermission
    }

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

    private static var supportsUserNotificationCenter: Bool {
        guard let bundleIdentifier = Bundle.main.bundleIdentifier, !bundleIdentifier.isEmpty else {
            return false
        }
        let pathExtension = Bundle.main.bundleURL.pathExtension.lowercased()
        return pathExtension == "app" || pathExtension == "appex"
    }

    public func notificationStatus() async -> NuxPermissionState {
        if let notificationStatusOverride {
            return await notificationStatusOverride()
        }
        guard Self.supportsUserNotificationCenter else {
            return .unknown
        }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        return Self.mapNotificationStatus(settings.authorizationStatus)
    }

    public func requestNotificationPermission() async -> NuxPermissionState {
        if let requestNotificationPermissionOverride {
            return await requestNotificationPermissionOverride()
        }
        guard Self.supportsUserNotificationCenter else {
            return .unknown
        }
        do {
            _ = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound])
        } catch {
            // Re-read current status so callers still receive an accurate state.
        }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        return Self.mapNotificationStatus(settings.authorizationStatus)
    }

    public func trackingStatus() async -> NuxPermissionState {
        if let trackingStatusOverride {
            return await trackingStatusOverride()
        }
        #if os(iOS) && !targetEnvironment(macCatalyst) && canImport(AppTrackingTransparency)
        return Self.mapTrackingStatus(ATTrackingManager.trackingAuthorizationStatus)
        #else
        return .unknown
        #endif
    }

    public func requestTrackingPermission() async -> NuxPermissionState {
        if let requestTrackingPermissionOverride {
            return await requestTrackingPermissionOverride()
        }
        #if os(iOS) && !targetEnvironment(macCatalyst) && canImport(AppTrackingTransparency)
        // Guard against TCC abort when the host app does not declare NSUserTrackingUsageDescription.
        guard Bundle.main.object(forInfoDictionaryKey: "NSUserTrackingUsageDescription") != nil else {
            return Self.mapTrackingStatus(ATTrackingManager.trackingAuthorizationStatus)
        }
        let status = await ATTrackingManager.requestTrackingAuthorization()
        return Self.mapTrackingStatus(status)
        #else
        return .unknown
        #endif
    }

    private static func mapNotificationStatus(_ status: UNAuthorizationStatus) -> NuxPermissionState {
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
    @MainActor
    private static func openURLOnMainActor(_ url: URL) async -> Bool {
        await UIApplication.shared.open(url)
    }

    #if canImport(AppTrackingTransparency)
    private static func mapTrackingStatus(_ status: ATTrackingManager.AuthorizationStatus) -> NuxPermissionState {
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
