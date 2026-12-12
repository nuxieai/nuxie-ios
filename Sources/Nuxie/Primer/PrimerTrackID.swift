import CryptoKit
import Foundation

/// The event id of a track a Nux Experience made on this device: the same
/// every time the same track is read, in this launch or after a kill and a
/// restore, so the SDK's queue keeps it once and the server drops a resend.
///
/// It is a UUID version 5 (RFC 9562, SHA-1) in the namespace
/// `96cbb7c6-a032-5e95-abe8-982bc54823ed`, itself the version 5 UUID of the
/// URL `https://nuxie.io/ns/nux-track` in RFC 9562's URL namespace. The name
/// hashed is this text, in UTF-8:
///
///     nux-track:v1:<install>:<record>:<generation>:<counter>:<at>:<experience length>:<experience>:<name length>:<name>:<properties>
///
/// - `install` is this install's own id ([`PrimerExperienceServices.install`]),
///   lowercase with hyphens.
/// - `record`, `generation` and `counter` are the send's id as the machine
///   gives it, and `at` the moment it was made in milliseconds since the
///   Unix epoch, each in decimal.
/// - `experience` is the Experience's id and `name` the event's, each after
///   its length in UTF-8 bytes, in decimal, so neither can run into the
///   next.
/// - `properties` is the JSON text of her properties exactly as the machine
///   gives it, to the end.
///
/// The send's id alone does not tell two tracks apart: after a kill the
/// phone runs a new copy of the record whose counters can repeat an old
/// one's. Two tracks share an id only when they also share the Experience,
/// the moment to the millisecond, the name and the properties: a track that
/// is indistinguishable from a resend of the first.
package enum PrimerTrackID {
    /// The namespace every track's id is made in.
    package static let namespace = UUID(uuidString: "96cbb7c6-a032-5e95-abe8-982bc54823ed")!

    /// The text hashed for the track ([`PrimerTrackID`]).
    package static func name(install: UUID, experience: String, event: String, properties: String,
                             record: UInt64, generation: UInt32, counter: UInt64, at: Int64) -> String {
        "nux-track:v1:\(install.uuidString.lowercased()):\(record):\(generation):\(counter):\(at):"
            + "\(experience.utf8.count):\(experience):\(event.utf8.count):\(event):\(properties)"
    }

    /// The track's event id ([`PrimerTrackID`]).
    package static func make(install: UUID, experience: String, event: String, properties: String,
                             record: UInt64, generation: UInt32, counter: UInt64, at: Int64) -> UUID {
        version5(name: name(install: install, experience: experience, event: event, properties: properties,
                            record: record, generation: generation, counter: counter, at: at))
    }

    /// The version 5 UUID of `name` in [`namespace`].
    static func version5(name: String) -> UUID {
        var input = withUnsafeBytes(of: namespace.uuid) { Data($0) }
        input.append(Data(name.utf8))
        var bytes = Array(Insecure.SHA1.hash(data: input).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}
