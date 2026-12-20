import Foundation
import Nux
#if os(iOS) && !targetEnvironment(macCatalyst) && canImport(FamilyControls)
import FamilyControls
#endif

/// Optional Apple FamilyControls (`Screen Time`) permissions provider.
///
/// Packaged as a separate `NuxFamilyControls` SwiftPM product because Apple requires
/// the restricted `com.apple.developer.family-controls` entitlement for apps
/// that link `FamilyControls.framework`.
///
/// Pass an optional `fallback` provider (such as `NuxSystemPermissionsProvider`
/// from `NuxPermissions`) to compose Screen Time with all other iOS permissions.
public struct NuxFamilyControlsPermissionsProvider: NuxPermissionsProvider, Sendable {
    private let fallback: (any NuxPermissionsProvider)?

    public init(wrapping fallback: (any NuxPermissionsProvider)? = nil) {
        self.fallback = fallback
    }

    public func screenTimeStatus() async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst) && canImport(FamilyControls)
        guard #available(iOS 16.0, *) else {
            return .unknown
        }
        return Self.mapStatus(AuthorizationCenter.shared.authorizationStatus)
        #else
        return .unknown
        #endif
    }

    public func requestScreenTimePermission() async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst) && canImport(FamilyControls)
        guard #available(iOS 16.0, *) else {
            return .unknown
        }
        do {
            try await AuthorizationCenter.shared.requestAuthorization(for: .individual)
        } catch let error as FamilyControlsError {
            switch error {
            case .authorizationCanceled:
                break
            case .restricted, .unavailable, .authenticationMethodUnavailable,
                 .invalidAccountType, .invalidArgument, .authorizationConflict,
                 .networkError, .unauthorized:
                return .unknown
            @unknown default:
                return .unknown
            }
        } catch {
            return .unknown
        }
        return Self.mapStatus(AuthorizationCenter.shared.authorizationStatus)
        #else
        return .unknown
        #endif
    }

    #if os(iOS) && !targetEnvironment(macCatalyst) && canImport(FamilyControls)
    @available(iOS 16.0, *)
    private static func mapStatus(_ status: AuthorizationStatus) -> NuxPermissionStatus {
        switch status {
        case .approved:
            return NuxPermissionStatus(state: .granted, canPrompt: false)
        case .approvedWithDataAccess:
            return NuxPermissionStatus(state: .granted, canPrompt: false)
        case .denied:
            return NuxPermissionStatus(state: .denied, canPrompt: false)
        case .notDetermined:
            return NuxPermissionStatus(state: .prompt, canPrompt: true)
        @unknown default:
            return .unknown
        }
    }
    #endif

    // Forward all other permissions to the wrapped provider when supplied.
    public func cameraStatus() async -> NuxPermissionStatus { await fallback?.cameraStatus() ?? .unknown }
    public func requestCameraPermission() async -> NuxPermissionStatus { await fallback?.requestCameraPermission() ?? .unknown }
    public func microphoneStatus() async -> NuxPermissionStatus { await fallback?.microphoneStatus() ?? .unknown }
    public func requestMicrophonePermission() async -> NuxPermissionStatus { await fallback?.requestMicrophonePermission() ?? .unknown }
    public func photosStatus() async -> NuxLimitedPermissionStatus { await fallback?.photosStatus() ?? .unknown }
    public func requestPhotosPermission() async -> NuxLimitedPermissionStatus { await fallback?.requestPhotosPermission() ?? .unknown }
    public func photosAddOnlyStatus() async -> NuxPermissionStatus { await fallback?.photosAddOnlyStatus() ?? .unknown }
    public func requestPhotosAddOnlyPermission() async -> NuxPermissionStatus { await fallback?.requestPhotosAddOnlyPermission() ?? .unknown }
    public func locationStatus() async -> NuxLocationPermissionStatus { await fallback?.locationStatus() ?? .unknown }
    public func requestLocationPermission(accuracy: NuxLocationAccuracy?) async -> NuxLocationPermissionStatus { await fallback?.requestLocationPermission(accuracy: accuracy) ?? .unknown }
    public func requestBackgroundLocationPermission() async -> NuxLocationPermissionStatus { await fallback?.requestBackgroundLocationPermission() ?? .unknown }
    public func contactsStatus() async -> NuxLimitedPermissionStatus { await fallback?.contactsStatus() ?? .unknown }
    public func requestContactsPermission() async -> NuxLimitedPermissionStatus { await fallback?.requestContactsPermission() ?? .unknown }
    public func calendarStatus(access: NuxCalendarAccess?) async -> NuxPermissionStatus { await fallback?.calendarStatus(access: access) ?? .unknown }
    public func requestCalendarPermission(access: NuxCalendarAccess?) async -> NuxPermissionStatus { await fallback?.requestCalendarPermission(access: access) ?? .unknown }
    public func remindersStatus() async -> NuxPermissionStatus { await fallback?.remindersStatus() ?? .unknown }
    public func requestRemindersPermission() async -> NuxPermissionStatus { await fallback?.requestRemindersPermission() ?? .unknown }
    public func bluetoothStatus() async -> NuxPermissionStatus { await fallback?.bluetoothStatus() ?? .unknown }
    public func requestBluetoothPermission() async -> NuxPermissionStatus { await fallback?.requestBluetoothPermission() ?? .unknown }
    public func motionStatus() async -> NuxPermissionStatus { await fallback?.motionStatus() ?? .unknown }
    public func requestMotionPermission() async -> NuxPermissionStatus { await fallback?.requestMotionPermission() ?? .unknown }
    public func localNetworkStatus() async -> NuxPermissionStatus { await fallback?.localNetworkStatus() ?? .unknown }
    public func requestLocalNetworkPermission() async -> NuxPermissionStatus { await fallback?.requestLocalNetworkPermission() ?? .unknown }
    public func speechRecognitionStatus() async -> NuxPermissionStatus { await fallback?.speechRecognitionStatus() ?? .unknown }
    public func requestSpeechRecognitionPermission() async -> NuxPermissionStatus { await fallback?.requestSpeechRecognitionPermission() ?? .unknown }
}
