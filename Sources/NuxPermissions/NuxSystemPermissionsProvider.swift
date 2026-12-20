import Foundation
import Nux
#if os(iOS) && !targetEnvironment(macCatalyst)
import AVFoundation
import Contacts
import CoreBluetooth
import CoreLocation
import CoreMotion
import EventKit
import Photos
import Speech
#endif

/// Opt-in iOS system permissions provider backed by Apple's usage-description-gated
/// frameworks (`AVFoundation`, `Photos`, `CoreLocation`, `Contacts`, `EventKit`,
/// `CoreBluetooth`, `CoreMotion`, `Speech`).
///
/// Packaged as a separate `NuxPermissions` SwiftPM product so host apps that only
/// link `Nux` never inherit App Store `ITMS-90683` Info.plist usage requirements.
/// Every prompt checks for its required `Info.plist` usage description key before
/// invoking the OS API so missing keys degrade cleanly to `.unknown` instead of
/// triggering a TCC `SIGABRT`.
public struct NuxSystemPermissionsProvider: NuxPermissionsProvider, Sendable {
    public init() {}

    public func cameraStatus() async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        return Self.mapAVStatus(AVCaptureDevice.authorizationStatus(for: .video))
        #else
        return .unknown
        #endif
    }

    public func requestCameraPermission() async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard Self.hasInfoPlistKey("NSCameraUsageDescription") else {
            return .unknown
        }
        let granted = await AVCaptureDevice.requestAccess(for: .video)
        return granted ? .granted : .denied
        #else
        return .unknown
        #endif
    }

    public func microphoneStatus() async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        return Self.mapAVStatus(AVCaptureDevice.authorizationStatus(for: .audio))
        #else
        return .unknown
        #endif
    }

    public func requestMicrophonePermission() async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard Self.hasInfoPlistKey("NSMicrophoneUsageDescription") else {
            return .unknown
        }
        let granted = await AVCaptureDevice.requestAccess(for: .audio)
        return granted ? .granted : .denied
        #else
        return .unknown
        #endif
    }

    public func photosStatus() async -> NuxLimitedPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        return Self.mapPhotoStatus(PHPhotoLibrary.authorizationStatus(for: .readWrite))
        #else
        return .unknown
        #endif
    }

    public func requestPhotosPermission() async -> NuxLimitedPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard Self.hasInfoPlistKey("NSPhotoLibraryUsageDescription") else {
            return .unknown
        }
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        return Self.mapPhotoStatus(status)
        #else
        return .unknown
        #endif
    }

    public func photosAddOnlyStatus() async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        return Self.mapPhotoAddOnlyStatus(PHPhotoLibrary.authorizationStatus(for: .addOnly))
        #else
        return .unknown
        #endif
    }

    public func requestPhotosAddOnlyPermission() async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard Self.hasInfoPlistKey("NSPhotoLibraryAddUsageDescription") else {
            return .unknown
        }
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        return Self.mapPhotoAddOnlyStatus(status)
        #else
        return .unknown
        #endif
    }

    public func locationStatus() async -> NuxLocationPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        return await MainActor.run {
            let manager = CLLocationManager()
            return Self.mapLocationStatus(manager.authorizationStatus, accuracy: manager.accuracyAuthorization)
        }
        #else
        return .unknown
        #endif
    }

    public func requestLocationPermission(accuracy: NuxLocationAccuracy?) async -> NuxLocationPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard Self.hasInfoPlistKey("NSLocationWhenInUseUsageDescription") else {
            return .unknown
        }
        return await LocationPermissionRequester.request(always: false)
        #else
        return .unknown
        #endif
    }

    public func requestBackgroundLocationPermission() async -> NuxLocationPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard Self.hasInfoPlistKey("NSLocationAlwaysAndWhenInUseUsageDescription") else {
            return .unknown
        }
        return await LocationPermissionRequester.request(always: true)
        #else
        return .unknown
        #endif
    }

    public func contactsStatus() async -> NuxLimitedPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        return Self.mapContactsStatus(CNContactStore.authorizationStatus(for: .contacts))
        #else
        return .unknown
        #endif
    }

    public func requestContactsPermission() async -> NuxLimitedPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard Self.hasInfoPlistKey("NSContactsUsageDescription") else {
            return .unknown
        }
        let store = CNContactStore()
        _ = try? await store.requestAccess(for: .contacts)
        return Self.mapContactsStatus(CNContactStore.authorizationStatus(for: .contacts))
        #else
        return .unknown
        #endif
    }

    public func calendarStatus(access: NuxCalendarAccess?) async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        return Self.mapEventKitStatus(EKEventStore.authorizationStatus(for: .event), writeOnlyAccepted: access == .writeOnly)
        #else
        return .unknown
        #endif
    }

    public func requestCalendarPermission(access: NuxCalendarAccess?) async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        let writeOnly = access == .writeOnly
        let hasKey = writeOnly
            ? (Self.hasInfoPlistKey("NSCalendarsWriteOnlyAccessUsageDescription") || Self.hasInfoPlistKey("NSCalendarsUsageDescription"))
            : (Self.hasInfoPlistKey("NSCalendarsFullAccessUsageDescription") || Self.hasInfoPlistKey("NSCalendarsUsageDescription"))
        guard hasKey else {
            return .unknown
        }
        let store = EKEventStore()
        if #available(iOS 17.0, *) {
            if writeOnly {
                _ = try? await store.requestWriteOnlyAccessToEvents()
            } else {
                _ = try? await store.requestFullAccessToEvents()
            }
        } else {
            _ = try? await store.requestAccess(to: .event)
        }
        return Self.mapEventKitStatus(EKEventStore.authorizationStatus(for: .event), writeOnlyAccepted: writeOnly)
        #else
        return .unknown
        #endif
    }

    public func remindersStatus() async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        return Self.mapEventKitStatus(EKEventStore.authorizationStatus(for: .reminder), writeOnlyAccepted: false)
        #else
        return .unknown
        #endif
    }

    public func requestRemindersPermission() async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard Self.hasInfoPlistKey("NSRemindersFullAccessUsageDescription") || Self.hasInfoPlistKey("NSRemindersUsageDescription") else {
            return .unknown
        }
        let store = EKEventStore()
        if #available(iOS 17.0, *) {
            _ = try? await store.requestFullAccessToReminders()
        } else {
            _ = try? await store.requestAccess(to: .reminder)
        }
        return Self.mapEventKitStatus(EKEventStore.authorizationStatus(for: .reminder), writeOnlyAccepted: false)
        #else
        return .unknown
        #endif
    }

    public func bluetoothStatus() async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        return Self.mapBluetoothStatus(CBManager.authorization)
        #else
        return .unknown
        #endif
    }

    public func requestBluetoothPermission() async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard Self.hasInfoPlistKey("NSBluetoothAlwaysUsageDescription") else {
            return .unknown
        }
        return Self.mapBluetoothStatus(CBManager.authorization)
        #else
        return .unknown
        #endif
    }

    public func motionStatus() async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        return Self.mapMotionStatus(CMMotionActivityManager.authorizationStatus())
        #else
        return .unknown
        #endif
    }

    public func requestMotionPermission() async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard Self.hasInfoPlistKey("NSMotionUsageDescription") else {
            return .unknown
        }
        return Self.mapMotionStatus(CMMotionActivityManager.authorizationStatus())
        #else
        return .unknown
        #endif
    }

    public func speechRecognitionStatus() async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        return Self.mapSpeechStatus(SFSpeechRecognizer.authorizationStatus())
        #else
        return .unknown
        #endif
    }

    public func requestSpeechRecognitionPermission() async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard Self.hasInfoPlistKey("NSSpeechRecognitionUsageDescription") else {
            return .unknown
        }
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: Self.mapSpeechStatus(status))
            }
        }
        #else
        return .unknown
        #endif
    }

    #if os(iOS) && !targetEnvironment(macCatalyst)
    private static func hasInfoPlistKey(_ key: String) -> Bool {
        Bundle.main.object(forInfoDictionaryKey: key) != nil
    }

    private static func mapAVStatus(_ status: AVAuthorizationStatus) -> NuxPermissionStatus {
        switch status {
        case .notDetermined: return .prompt
        case .authorized: return .granted
        case .denied, .restricted: return .denied
        @unknown default: return .unknown
        }
    }

    private static func mapPhotoStatus(_ status: PHAuthorizationStatus) -> NuxLimitedPermissionStatus {
        switch status {
        case .notDetermined: return .prompt
        case .authorized: return .granted
        case .limited: return .limited
        case .denied, .restricted: return .denied
        @unknown default: return .unknown
        }
    }

    private static func mapPhotoAddOnlyStatus(_ status: PHAuthorizationStatus) -> NuxPermissionStatus {
        switch status {
        case .notDetermined: return .prompt
        case .authorized, .limited: return .granted
        case .denied, .restricted: return .denied
        @unknown default: return .unknown
        }
    }

    fileprivate static func mapLocationStatus(
        _ status: CLAuthorizationStatus,
        accuracy: CLAccuracyAuthorization
    ) -> NuxLocationPermissionStatus {
        let mappedAccuracy: NuxLocationAccuracy = {
            switch accuracy {
            case .fullAccuracy: return .precise
            case .reducedAccuracy: return .approximate
            @unknown default: return .unknown
            }
        }()
        switch status {
        case .notDetermined:
            return .prompt
        case .authorizedWhenInUse:
            return NuxLocationPermissionStatus(state: .whenInUse, accuracy: mappedAccuracy, canPrompt: false)
        case .authorizedAlways:
            return NuxLocationPermissionStatus(state: .always, accuracy: mappedAccuracy, canPrompt: false)
        case .denied, .restricted:
            return .denied
        @unknown default:
            return .unknown
        }
    }

    private static func mapContactsStatus(_ status: CNAuthorizationStatus) -> NuxLimitedPermissionStatus {
        switch status {
        case .notDetermined: return .prompt
        case .authorized: return .granted
        case .denied, .restricted: return .denied
        @unknown default:
            if #available(iOS 18.0, *), status == .limited {
                return .limited
            }
            return .unknown
        }
    }

    private static func mapEventKitStatus(
        _ status: EKAuthorizationStatus,
        writeOnlyAccepted: Bool
    ) -> NuxPermissionStatus {
        switch status {
        case .notDetermined: return .prompt
        case .denied, .restricted: return .denied
        case .authorized: return .granted
        @unknown default:
            if #available(iOS 17.0, *) {
                if status == .fullAccess { return .granted }
                if status == .writeOnly { return writeOnlyAccepted ? .granted : .denied }
            }
            return .unknown
        }
    }

    private static func mapBluetoothStatus(_ status: CBManagerAuthorization) -> NuxPermissionStatus {
        switch status {
        case .notDetermined: return .prompt
        case .allowedAlways: return .granted
        case .denied, .restricted: return .denied
        @unknown default: return .unknown
        }
    }

    private static func mapMotionStatus(_ status: CMAuthorizationStatus) -> NuxPermissionStatus {
        switch status {
        case .notDetermined: return .prompt
        case .authorized: return .granted
        case .denied, .restricted: return .denied
        @unknown default: return .unknown
        }
    }

    private static func mapSpeechStatus(_ status: SFSpeechRecognizerAuthorizationStatus) -> NuxPermissionStatus {
        switch status {
        case .notDetermined: return .prompt
        case .authorized: return .granted
        case .denied, .restricted: return .denied
        @unknown default: return .unknown
        }
    }
    #endif
}

#if os(iOS) && !targetEnvironment(macCatalyst)
@MainActor
private final class LocationPermissionRequester: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var continuation: CheckedContinuation<NuxLocationPermissionStatus, Never>?
    private let requestedAlways: Bool
    private var retainedSelf: LocationPermissionRequester?

    private init(always: Bool) {
        self.requestedAlways = always
        super.init()
        manager.delegate = self
    }

    static func request(always: Bool) async -> NuxLocationPermissionStatus {
        let current = CLLocationManager()
        let status = current.authorizationStatus
        if !always && status != .notDetermined {
            return NuxSystemPermissionsProvider.mapLocationStatus(status, accuracy: current.accuracyAuthorization)
        }
        if always && status != .notDetermined && status != .authorizedWhenInUse {
            return NuxSystemPermissionsProvider.mapLocationStatus(status, accuracy: current.accuracyAuthorization)
        }
        return await withCheckedContinuation { continuation in
            let requester = LocationPermissionRequester(always: always)
            requester.continuation = continuation
            requester.retainedSelf = requester
            if always {
                requester.manager.requestAlwaysAuthorization()
            } else {
                requester.manager.requestWhenInUseAuthorization()
            }
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        let accuracy = manager.accuracyAuthorization
        Task { @MainActor in
            if status == .notDetermined {
                return
            }
            if self.requestedAlways && status == .authorizedWhenInUse {
                // Keep waiting only if we started from notDetermined; otherwise resolve.
            }
            let mapped = NuxSystemPermissionsProvider.mapLocationStatus(status, accuracy: accuracy)
            self.finish(with: mapped)
        }
    }

    private func finish(with status: NuxLocationPermissionStatus) {
        guard let continuation else { return }
        self.continuation = nil
        manager.delegate = nil
        retainedSelf = nil
        continuation.resume(returning: status)
    }
}
#endif
