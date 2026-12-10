import Foundation

/// Bridges tracks emitted by a Nux Experience directly into `SyncCoordinator.trackNuxEvent(...)`
/// and offers them back locally to `NuxExperienceRunner` strictly on first durable capture.
struct NuxieTrackService: NuxTrackService {
    let syncCoordinator: SyncCoordinator
    let identity: IdentityService
    let contextBuilder: NuxieContextBuilder
    let runner: (any NuxExperienceRunner)?

    func capture(_ track: NuxTrack) async -> Bool {
        let here = identity.distinctIdAndPerson()
        guard here.person == track.person else {
            LogInfo("Nux: \(track.name) not captured: the person it was made for is no longer here")
            return true
        }
        var properties = Self.properties(track)
        properties["experience_id"] = track.experienceId
        let sanitized = EventSanitizer.sanitize(properties)
        let merged = contextBuilder.buildProperties(custom: sanitized)
        let codableProps = merged.mapValues(AnyCodable.init)
        do {
            let inserted = try await syncCoordinator.trackNuxEvent(
                trackId: track.eventId.uuidString.lowercased(),
                name: track.name,
                at: track.at,
                properties: codableProps,
                expectedDistinctId: here.distinctId
            )
            if inserted, let runner {
                await runner.offer(NuxEvent(name: track.name, properties: sanitized, at: track.at, person: track.person))
            }
            return true
        } catch SyncCoordinatorError.identityChangedInFlight {
            LogInfo("Nux: \(track.name) skipped because identity changed before capture")
            return true
        } catch SyncStoreError.identityMismatch {
            LogInfo("Nux: \(track.name) skipped because identity changed before capture")
            return true
        } catch {
            LogWarning("Nux: failed to enqueue tracked event \(track.name): \(error)")
            return false
        }
    }

    private static func properties(_ track: NuxTrack) -> [String: Any] {
        guard let object = try? JSONSerialization.jsonObject(with: Data(track.properties.utf8)),
              let properties = object as? [String: Any] else {
            LogWarning("Nux: \(track.name) properties are not a JSON object; captured without them")
            return [:]
        }
        return properties
    }
}
