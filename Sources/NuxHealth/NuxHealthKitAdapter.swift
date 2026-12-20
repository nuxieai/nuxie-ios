import Foundation
import Nux
#if os(iOS) && !targetEnvironment(macCatalyst) && canImport(HealthKit)
import HealthKit
#endif

/// Optional Apple HealthKit adapter implementing `NuxHealthAdapter` for `nux/health`.
///
/// Packaged as a separate `NuxHealth` SwiftPM product so apps that do not use
/// HealthKit never link `HealthKit.framework` or trigger App Store HealthKit
/// entitlement/usage-description checks.
public struct NuxHealthKitAdapter: NuxHealthAdapter, Sendable {
    private let infoPlistLookup: @Sendable (String) -> String?

    public init() {
        self.infoPlistLookup = { key in
            Bundle.main.object(forInfoDictionaryKey: key) as? String
        }
    }

    package init(infoPlistLookup: @escaping @Sendable (String) -> String?) {
        self.infoPlistLookup = infoPlistLookup
    }

    private func hasUsageDescription(_ key: String) -> Bool {
        guard let raw = infoPlistLookup(key) else { return false }
        return !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public func healthAvailability() async -> NuxHealthAvailability {
        #if os(iOS) && !targetEnvironment(macCatalyst) && canImport(HealthKit)
        if HKHealthStore.isHealthDataAvailable() {
            return NuxHealthAvailability(state: .available, platformProvider: .healthkit)
        }
        return NuxHealthAvailability(state: .unavailable, platformProvider: .none)
        #else
        return .unavailable
        #endif
    }

    public func requestHealthAccess(
        read: [NuxHealthDataType],
        write: [NuxHealthDataType]
    ) async -> NuxHealthAccessResult {
        #if os(iOS) && !targetEnvironment(macCatalyst) && canImport(HealthKit)
        guard HKHealthStore.isHealthDataAvailable() else {
            return .unavailable
        }
        let readTypes = Set(read.flatMap(Self.readObjectTypes(for:)))
        let writeTypes = Set(write.flatMap(Self.shareSampleTypes(for:)))
        if !readTypes.isEmpty && !hasUsageDescription("NSHealthShareUsageDescription") {
            return .unavailable
        }
        if !writeTypes.isEmpty && !hasUsageDescription("NSHealthUpdateUsageDescription") {
            return .unavailable
        }
        guard !readTypes.isEmpty || !writeTypes.isEmpty else {
            return NuxHealthAccessResult(status: .completed, readGranted: nil, writeGranted: [])
        }
        let store = HKHealthStore()
        do {
            try await store.requestAuthorization(toShare: writeTypes, read: readTypes)
            let grantedWrites = write.filter { dataType in
                let sampleTypes = Self.shareSampleTypes(for: dataType)
                return !sampleTypes.isEmpty && sampleTypes.allSatisfy {
                    store.authorizationStatus(for: $0) == .sharingAuthorized
                }
            }
            // Apple HealthKit deliberately hides read-authorization status from apps.
            return NuxHealthAccessResult(
                status: .completed,
                readGranted: nil,
                writeGranted: grantedWrites
            )
        } catch let hkError as HKError {
            switch hkError.code {
            case .errorAuthorizationDenied, .errorAuthorizationNotDetermined, .errorUserCanceled:
                return NuxHealthAccessResult(status: .canceled, readGranted: nil, writeGranted: [])
            default:
                return .unavailable
            }
        } catch {
            return .unavailable
        }
        #else
        return .unavailable
        #endif
    }

    #if os(iOS) && !targetEnvironment(macCatalyst) && canImport(HealthKit)
    package static func shareSampleTypes(for dataType: NuxHealthDataType) -> [HKSampleType] {
        switch dataType {
        case .steps:
            return quantity(.stepCount)
        case .distance:
            return quantity(.distanceWalkingRunning)
        case .activeEnergy:
            return quantity(.activeEnergyBurned)
        case .basalEnergy:
            return quantity(.basalEnergyBurned)
        case .flightsClimbed:
            return quantity(.flightsClimbed)
        case .workouts:
            return [HKObjectType.workoutType()]
        case .exerciseTime:
            // `.appleExerciseTime` is read-only in HealthKit; requesting share/write
            // authorization raises an uncatchable NSInvalidArgumentException.
            return []
        case .vo2Max:
            return quantity(.vo2Max)
        case .heartRate:
            return quantity(.heartRate)
        case .restingHeartRate:
            return quantity(.restingHeartRate)
        case .heartRateVariability:
            return quantity(.heartRateVariabilitySDNN)
        case .bloodOxygen:
            return quantity(.oxygenSaturation)
        case .respiratoryRate:
            return quantity(.respiratoryRate)
        case .bloodPressure:
            return quantity(.bloodPressureSystolic) + quantity(.bloodPressureDiastolic)
        case .bloodGlucose:
            return quantity(.bloodGlucose)
        case .bodyTemperature:
            return quantity(.bodyTemperature)
        case .sleep:
            return category(.sleepAnalysis)
        case .mindfulness:
            return category(.mindfulSession)
        case .bodyMass:
            return quantity(.bodyMass)
        case .height:
            return quantity(.height)
        case .bodyFat:
            return quantity(.bodyFatPercentage)
        case .bmi:
            return quantity(.bodyMassIndex)
        case .leanBodyMass:
            return quantity(.leanBodyMass)
        case .water:
            return quantity(.dietaryWater)
        case .caffeine:
            return quantity(.dietaryCaffeine)
        case .dietaryEnergy:
            return quantity(.dietaryEnergyConsumed)
        case .protein:
            return quantity(.dietaryProtein)
        case .carbohydrates:
            return quantity(.dietaryCarbohydrates)
        case .fat:
            return quantity(.dietaryFatTotal)
        case .menstrualFlow:
            return category(.menstrualFlow)
        }
    }

    package static func readObjectTypes(for dataType: NuxHealthDataType) -> [HKObjectType] {
        switch dataType {
        case .exerciseTime:
            return quantity(.appleExerciseTime)
        default:
            return shareSampleTypes(for: dataType)
        }
    }

    private static func quantity(_ id: HKQuantityTypeIdentifier) -> [HKSampleType] {
        HKObjectType.quantityType(forIdentifier: id).map { [$0] } ?? []
    }

    private static func category(_ id: HKCategoryTypeIdentifier) -> [HKSampleType] {
        HKObjectType.categoryType(forIdentifier: id).map { [$0] } ?? []
    }
    #endif
}
