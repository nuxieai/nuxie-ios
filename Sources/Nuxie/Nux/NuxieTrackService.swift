import Foundation

/// The SDK's own event queue as a Nux Experience's `track` reaches it: the
/// event log's stable capture, which takes the track's own event id and
/// moment, keeps one row per id, and routes the event the first time it is
/// captured, as `Nuxie.track` does: to the Journey runtime's triggers, the
/// app's delegate and, through the person and moment it carries, the Nux
/// runner's starts. So an Experience that starts on an event and tracks
/// that event can start again once it has ended; nothing on the device
/// stops it.
struct NuxieTrackService: NuxTrackService {
    let events: any RoutedStableSystemEventCapturing
    /// Who is on the device, read as each track is captured.
    let identity: IdentityServiceProtocol

    /// Her properties as given, with `experience_id` set to the Experience
    /// that made it (over a property of hers of the same name), under her
    /// distinct ID as it is now. A track of someone no longer here is let
    /// go: it was hers, and her records and disks went when she did.
    func capture(_ track: NuxTrack) async -> Bool {
        let here = identity.distinctIdAndPerson()
        guard here.person == track.person else {
            LogInfo("Nux: \(track.name) not captured: the person it was made for is no longer here")
            return true
        }
        var properties = Self.properties(track)
        properties["experience_id"] = track.experienceId
        let request = StableSystemEventCaptureRequest(
            name: track.name,
            properties: properties,
            eventId: track.eventId.uuidString.lowercased(),
            distinctId: here.distinctId,
            capture: EventCapture(person: track.person, at: track.at))
        return await events.captureAndRouteSystemEvent(request, occurredAt: track.at) != nil
    }

    /// Her properties: the JSON object the machine gave, or none, logged,
    /// when its text is not one.
    private static func properties(_ track: NuxTrack) -> [String: Any] {
        guard let object = try? JSONSerialization.jsonObject(with: Data(track.properties.utf8)),
              let properties = object as? [String: Any] else {
            LogWarning("Nux: \(track.name) properties are not a JSON object; captured without them")
            return [:]
        }
        return properties
    }
}
