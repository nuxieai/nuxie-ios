import Foundation

/// Availability state returned by `nux/health` `healthAvailability()`.
public enum NuxHealthAvailabilityState: String, Equatable, Hashable, Sendable, CaseIterable {
    case available
    case updateRequired = "update_required"
    case notInstalled = "not_installed"
    case unavailable
}

/// Platform health backend returned by `nux/health` `healthAvailability()`.
public enum NuxHealthPlatformProvider: String, Equatable, Hashable, Sendable, CaseIterable {
    case healthkit
    case healthConnect = "health_connect"
    case none
}

/// Result returned by `nux/health` `healthAvailability()`.
public struct NuxHealthAvailability: Equatable, Hashable, Sendable {
    public let state: NuxHealthAvailabilityState
    public let platformProvider: NuxHealthPlatformProvider

    public init(
        state: NuxHealthAvailabilityState,
        platformProvider: NuxHealthPlatformProvider
    ) {
        self.state = state
        self.platformProvider = platformProvider
    }

    public static let unavailable = NuxHealthAvailability(
        state: .unavailable,
        platformProvider: .none
    )

    package var orderedPrimerFields: [NuxValue] {
        [
            .string(state.rawValue),
            .string(platformProvider.rawValue),
        ]
    }
}

/// Canonical cross-platform health data category declared in `nux/health`.
public enum NuxHealthDataType: String, Equatable, Hashable, Sendable, CaseIterable {
    case steps
    case distance
    case activeEnergy = "active_energy"
    case basalEnergy = "basal_energy"
    case flightsClimbed = "flights_climbed"
    case workouts
    case exerciseTime = "exercise_time"
    case vo2Max = "vo2_max"
    case heartRate = "heart_rate"
    case restingHeartRate = "resting_heart_rate"
    case heartRateVariability = "heart_rate_variability"
    case bloodOxygen = "blood_oxygen"
    case respiratoryRate = "respiratory_rate"
    case bloodPressure = "blood_pressure"
    case bloodGlucose = "blood_glucose"
    case bodyTemperature = "body_temperature"
    case sleep
    case mindfulness
    case bodyMass = "body_mass"
    case height
    case bodyFat = "body_fat"
    case bmi
    case leanBodyMass = "lean_body_mass"
    case water
    case caffeine
    case dietaryEnergy = "dietary_energy"
    case protein
    case carbohydrates
    case fat
    case menstrualFlow = "menstrual_flow"
}

/// Terminal outcome returned by `nux/health` `requestHealthAccess(...)`.
public enum NuxHealthAccessStatus: String, Equatable, Hashable, Sendable, CaseIterable {
    case completed
    case canceled
    case unavailable
}

/// Result returned by `nux/health` `requestHealthAccess(read:write:)`.
///
/// On iOS, Apple HealthKit intentionally hides read-authorization status, so
/// `readGranted` is `nil` while `writeGranted` lists the write categories the
/// user authorized.
public struct NuxHealthAccessResult: Equatable, Hashable, Sendable {
    public let status: NuxHealthAccessStatus
    public let readGranted: [NuxHealthDataType]?
    public let writeGranted: [NuxHealthDataType]

    public init(
        status: NuxHealthAccessStatus,
        readGranted: [NuxHealthDataType]? = nil,
        writeGranted: [NuxHealthDataType] = []
    ) {
        self.status = status
        self.readGranted = readGranted
        self.writeGranted = writeGranted
    }

    public static let unavailable = NuxHealthAccessResult(
        status: .unavailable,
        readGranted: nil,
        writeGranted: []
    )

    package var orderedPrimerFields: [NuxValue] {
        let readValue: NuxValue = readGranted.map { items in
            .list(items.map { .string($0.rawValue) })
        } ?? .null
        let writeValue: NuxValue = .list(writeGranted.map { .string($0.rawValue) })
        return [
            .string(status.rawValue),
            readValue,
            writeValue,
        ]
    }
}

/// Host adapter servicing `nux/health` client externs (`healthAvailability`,
/// `requestHealthAccess`).
///
/// Core `Nux` ships `NuxUnavailableHealthAdapter` so apps that do not use
/// HealthKit never link `HealthKit.framework`. Opt in via the separate
/// `NuxHealth` SwiftPM product (`NuxHealthKitAdapter`).
public protocol NuxHealthAdapter: Sendable {
    func healthAvailability() async -> NuxHealthAvailability
    func requestHealthAccess(
        read: [NuxHealthDataType],
        write: [NuxHealthDataType]
    ) async -> NuxHealthAccessResult
}

/// Default zero-linkage health adapter returning `.unavailable` / `.none`.
public struct NuxUnavailableHealthAdapter: NuxHealthAdapter, Sendable {
    public init() {}

    public func healthAvailability() async -> NuxHealthAvailability {
        .unavailable
    }

    public func requestHealthAccess(
        read: [NuxHealthDataType],
        write: [NuxHealthDataType]
    ) async -> NuxHealthAccessResult {
        .unavailable
    }
}
