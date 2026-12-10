import Foundation

/// Bridges tracks emitted by a Nux Experience directly into `SyncCoordinator.trackEvent(...)`
/// and offers them back locally to `NuxExperienceRunner`.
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
            _ = try await syncCoordinator.trackEvent(
                id: track.eventId.uuidString.lowercased(),
                name: track.name,
                at: track.at,
                properties: codableProps
            )
            if let runner {
                await runner.offer(NuxEvent(name: track.name, properties: sanitized, at: track.at, person: track.person))
            }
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
