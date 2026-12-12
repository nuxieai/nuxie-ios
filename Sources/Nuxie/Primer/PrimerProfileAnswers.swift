import Foundation

/// What a profile request says of this install's Nux sessions, so the
/// server can answer each listed Experience's ask beside the profile
/// (`POST /profile`'s `installId`, `open` and `nuxCopies`). The runner makes
/// it just before the request leaves
/// ([`PrimerExperienceRunner.profileAsks(for:)`]), and is handed it back with
/// the answers the reply carried
/// ([`PrimerExperienceRunner.profileAnswered(_:to:)`]).
package struct PrimerProfileAsks: Equatable, Sendable {
    /// The runner's own number for this request: the answers are matched
    /// to it.
    package let round: UInt64
    /// Whose profile is asked for ([`PrimerExperienceRunner.personIs(_:)`]).
    package let person: UInt64
    /// Whether the app is open, as `POST /nux` says it.
    package let open: Bool
    /// The ask of each session open in memory that asks with a copy, at
    /// most one for each Experience. Empty after a cold launch, since copies
    /// are never on disk.
    package let copies: [PrimerProfileCopy]

    /// The asks of `round` for `person`. A copy with an empty field, or a
    /// second one for an Experience, is left out: the server reads none of
    /// the Nux fields of a request that names an Experience twice.
    package init(round: UInt64, person: UInt64, open: Bool, copies: [PrimerProfileCopy]) {
        var named = Set<String>()
        self.round = round
        self.person = person
        self.open = open
        self.copies = copies.filter { copy in
            !copy.experienceId.isEmpty && !copy.planSha256.isEmpty && !copy.body.isEmpty
                && named.insert(copy.experienceId).inserted
        }
    }
}

/// One session's ask, as a profile request names it under `nuxCopies`: the
/// Experience, the plan the session runs, and the bytes its
/// `ask_if_current` gives now.
package struct PrimerProfileCopy: Equatable, Sendable {
    package let experienceId: String
    package let planSha256: String
    package let body: Data

    package init(experienceId: String, planSha256: String, body: Data) {
        self.experienceId = experienceId
        self.planSha256 = planSha256
        self.body = body
    }
}

/// One answer a profile reply carries under `nuxAnswers`: the `Answer`
/// bytes a 200 from `POST /nux` `ask_if_current` would carry, for the ask
/// the request named for the Experience on that plan, or for the ask with
/// no copy on the listed plan when it named none.
package struct PrimerProfileAnswer: Equatable, Sendable {
    package let experienceId: String
    package let planSha256: String
    package let body: Data

    package init(experienceId: String, planSha256: String, body: Data) {
        self.experienceId = experienceId
        self.planSha256 = planSha256
        self.body = body
    }
}

extension PrimerProfileAnswer: Decodable {
    private enum CodingKeys: String, CodingKey, CaseIterable {
        case experienceId, planSha256, body
    }

    /// One entry of `nuxAnswers`: exactly its three fields, an Experience
    /// that is not empty, the plan's SHA-256 as 64 lowercase hex digits, and
    /// a body that is base64 of bytes that are not empty.
    package init(from decoder: Decoder) throws {
        let container = try decoder.exactContainer(keyedBy: CodingKeys.self)
        experienceId = try container.decodeNonEmpty(forKey: .experienceId)
        planSha256 = try container.decodeSHA256(forKey: .planSha256)
        guard let body = Data(base64Encoded: try container.decodeNonEmpty(forKey: .body)), !body.isEmpty else {
            throw DecodingError.dataCorruptedError(forKey: .body, in: container,
                                                   debugDescription: "must be base64 of bytes that are not empty")
        }
        self.body = body
    }

    /// Reads the profile's `nuxAnswers` value under `key`, as
    /// [`PrimerPublication.decodeEach(_:forKey:repeatingKeys:)`] reads
    /// `nuxExperiences`: her answers never cost her the profile, so this
    /// never throws. An absent key gives no answers, and so does a value
    /// that is not a list, which is logged. Each entry this SDK cannot read,
    /// or that repeats a key (`repeatingKeys`, as
    /// `StrictJSONDuplicateKeyValidator` found them), is dropped alone and
    /// logged, and so is a second answer for an Experience; the rest are
    /// kept in order.
    static func decodeEach<Key: CodingKey>(
        _ container: KeyedDecodingContainer<Key>,
        forKey key: Key,
        repeatingKeys: Set<Int> = []
    ) -> [PrimerProfileAnswer] {
        guard container.contains(key) else { return [] }
        let entries: [Entry]
        do {
            entries = try container.decode([Entry].self, forKey: key)
        } catch {
            LogWarning("Profile nuxAnswers is not a list; no Nux answer is read from this profile: \(error)")
            return []
        }
        var answered = Set<String>()
        return entries.enumerated().compactMap { index, entry in
            if repeatingKeys.contains(index) {
                LogWarning("Profile nuxAnswers[\(index)] dropped: an object in it repeats a key")
                return nil
            }
            switch entry.result {
            case .success(let answer):
                guard answered.insert(answer.experienceId).inserted else {
                    LogWarning("Profile nuxAnswers[\(index)] dropped: a second answer for \(answer.experienceId)")
                    return nil
                }
                return answer
            case .failure(let error):
                LogWarning("Profile nuxAnswers[\(index)] dropped: \(error)")
                return nil
            }
        }
    }

    /// Holds one list element's outcome so a bad element never fails the
    /// list.
    private struct Entry: Decodable {
        let result: Result<PrimerProfileAnswer, Error>
        init(from decoder: Decoder) {
            result = Result { try PrimerProfileAnswer(from: decoder) }
        }
    }
}
