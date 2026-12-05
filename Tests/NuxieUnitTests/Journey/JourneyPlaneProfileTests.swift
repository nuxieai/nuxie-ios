import Foundation
import XCTest
@_spi(Testing) @testable import Nuxie

final class JourneyPlaneProfileTests: XCTestCase {
    func testRejectsRetiredProfileWireVersion() throws {
        var root = try fixture()
        root["schemaVersion"] = "nuxie.journey-plane-profile.v1"
        XCTAssertThrowsError(try JourneyPlaneProfile.decode(JSONSerialization.data(withJSONObject: root)))
    }

    func testSharedConversionDeliveryVectors() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("fixtures/journeys/planes/conversion-delivery.json")
        let vectors = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        for vector in try XCTUnwrap(vectors["vectors"] as? [[String: Any]]) {
            var root = try fixture()
            var arms = try XCTUnwrap(root["armedLegs"] as? [[String: Any]])
            arms[0]["conversion"] = vector["conversion"]
            if vector["bindingType"] as? String == "new" { arms[0]["binding"] = ["type": "new"] }
            root["armedLegs"] = arms
            let bytes = try JSONSerialization.data(withJSONObject: root)
            if vector["valid"] as? Bool == true {
                let conversion = try XCTUnwrap(JourneyPlaneProfile.decode(bytes).armedLegs.first?.conversion)
                XCTAssertEqual(conversion.startedAt, 100)
                XCTAssertEqual(conversion.revision, 3)
                let expected = try XCTUnwrap(vector["conversion"] as? [String: Any])
                XCTAssertEqual(conversion.basis?.eventId, (expected["basis"] as? [String: Any])?["eventId"] as? String)
                XCTAssertEqual(conversion.conversion?.eventId, (expected["conversion"] as? [String: Any])?["eventId"] as? String)
            } else {
                XCTAssertThrowsError(try JourneyPlaneProfile.decode(bytes), String(describing: vector["name"]))
            }
        }
    }

    func testOrdinalFactNamesRemainDistinctAtEntryEvaluation() async throws {
        var root = try fixture()
        root["facts"] = try JSONSerialization.jsonObject(with: Data(#"{"properties":{"é":{"present":true,"value":false},"e\u0301":{"present":true,"value":true}},"memberships":{"é":false,"e\u0301":true},"assignments":{"é":{"variantId":"one","isHoldout":false},"e\u0301":{"variantId":"two","isHoldout":true}}}"#.utf8))
        let profile = try JourneyPlaneProfile.decode(JSONSerialization.data(withJSONObject: root))
        XCTAssertEqual(profile.facts.properties.count, 2)
        XCTAssertEqual(profile.facts.properties["é"]?.value?.value as? Bool, false)
        XCTAssertEqual(profile.facts.properties["e\u{0301}"]?.value?.value as? Bool, true)
        XCTAssertEqual(profile.facts.assignments["é"]??.variantId, "one")
        XCTAssertEqual(profile.facts.assignments["e\u{0301}"]??.variantId, "two")
        for (key, expected) in [("é", false), ("e\u{0301}", true)] {
            let matches = await JourneyEntryEvaluator.matches(
                .init(type: .segment, eventName: nil, segmentId: key, member: true, condition: nil),
                facts: profile.facts, references: .init(propertyKeys: [], segmentIds: [key], experimentIds: []),
                foreground: true, event: nil, now: Date())
            XCTAssertEqual(matches, expected)
        }
    }

    func testDecodesCanonicalFactsAndExactContinuation() throws {
        let profile = try JourneyPlaneProfile.decode(JSONSerialization.data(withJSONObject: fixture()))
        XCTAssertEqual(profile.armedLegs.first?.binding.generation, 7)
        XCTAssertEqual(profile.armedLegs.first?.binding.type, .continuation)
        XCTAssertEqual(profile.facts.memberships["opaque"], false)
        XCTAssertEqual(profile.facts.properties["missing"]?.present, false)
        XCTAssertEqual(profile.facts.properties["null"]?.present, true)
        XCTAssertTrue(profile.facts.assignments.keys.contains("unfetched"))
        XCTAssertEqual(profile.releases.count, 1)
    }

    func testMalformedExperimentAssignmentsBecomeUnfetchedFacts() throws {
        var root = try fixture()
        var facts = try XCTUnwrap(root["facts"] as? [String: Any])
        facts["assignments"] = [
            "wrong_shape": "variant_a",
            "missing_holdout": ["variantId": "variant_a"],
            "empty_variant": ["variantId": "", "isHoldout": false],
            "wrong_holdout": ["variantId": "variant_a", "isHoldout": "false"],
            "valid": ["variantId": "variant_b", "isHoldout": true],
        ]
        root["facts"] = facts

        let profile = try JourneyPlaneProfile.decode(
            JSONSerialization.data(withJSONObject: root)
        )

        for key in ["wrong_shape", "missing_holdout", "empty_variant", "wrong_holdout"] {
            let delivered = try XCTUnwrap(profile.facts.assignments[key])
            XCTAssertNil(delivered, key)
        }
        XCTAssertEqual(profile.facts.assignments["valid"]??.variantId, "variant_b")
        XCTAssertEqual(profile.facts.assignments["valid"]??.isHoldout, true)
    }

    func testRejectsUnknownFieldsMissingReleaseDuplicatesAndInvalidGeneration() throws {
        for variant in ["unknown-field", "missing", "duplicate", "unreferenced", "mismatch", "binding", "generation", "fraction", "uuid", "presence", "membership"] {
            var root = try fixture()
            var arms = try XCTUnwrap(root["armedLegs"] as? [[String: Any]])
            var arm = try XCTUnwrap(arms.first)
            switch variant {
            case "unknown-field": root["unexpected"] = []
            case "missing": root["releases"] = []
            case "duplicate": arms.append(arm)
            case "unreferenced": arms = []
            case "mismatch":
                var reference = try XCTUnwrap(arm["reference"] as? [String: Any])
                reference["legId"] = String(repeating: "b", count: 64)
                arm["reference"] = reference; arms[0] = arm
            case "binding", "generation", "fraction", "uuid":
                var binding = try XCTUnwrap(arm["binding"] as? [String: Any])
                if variant == "binding" { binding["epoch"] = 1 }
                if variant == "generation" { binding["generation"] = true }
                if variant == "fraction" { binding["generation"] = 1.5 }
                if variant == "uuid" { binding["journeyId"] = "00000000-0000-4000-8000-000000000001" }
                arm["binding"] = binding; arms[0] = arm
            default:
                var facts = try XCTUnwrap(root["facts"] as? [String: Any])
                if variant == "presence" { facts["properties"] = ["broken": ["present": false, "value": "hidden"]] }
                if variant == "membership" { facts["memberships"] = ["opaque": 0] }
                root["facts"] = facts
            }
            root["armedLegs"] = arms
            XCTAssertThrowsError(try JourneyPlaneProfile.decode(JSONSerialization.data(withJSONObject: root)), variant)
        }
    }

    func testRejectsInvalidReleaseValuesBeforeReplacingDelivery() throws {
        for variant in ["version", "sequence", "environment", "publishedAt", "algorithm", "size", "base64"] {
            var root = try fixture()
            var entries = try XCTUnwrap(root["releases"] as? [[String: Any]])
            var entry = entries[0]
            var locator = try XCTUnwrap(entry["locator"] as? [String: Any])
            var envelope = try XCTUnwrap(entry["envelope"] as? [String: Any])
            switch variant {
            case "version": locator["versionNumber"] = 0
            case "sequence": locator["publishedAtSeq"] = -1
            case "environment": locator["environment"] = "unknown"
            case "publishedAt": locator["publishedAt"] = "2026-02-31T00:00:00Z"
            case "size": envelope["descriptorSizeBytes"] = -1
            case "base64": envelope["descriptorBytesBase64"] = "???"
            default:
                var signature = try XCTUnwrap(envelope["signature"] as? [String: Any])
                signature["algorithm"] = "rsa"; envelope["signature"] = signature
            }
            entry["locator"] = locator; entry["envelope"] = envelope; entries[0] = entry; root["releases"] = entries
            XCTAssertThrowsError(try JourneyPlaneProfile.decode(JSONSerialization.data(withJSONObject: root)), variant)
        }
    }

    func testRequiresCredentialFreeHttpsDeliveryDirectories() throws {
        for url in ["http://example.com/", "https://user:secret@example.com/", "https://example.com/base", "https://example.com/?query=1", "https://example.com/#fragment"] {
            var root = try fixture()
            root["delivery"] = ["renderBaseUrl": "https://example.com/", "assetBaseUrl": url]
            XCTAssertThrowsError(try JourneyPlaneProfile.decode(JSONSerialization.data(withJSONObject: root)), url)
        }
    }

    func testAllowsCurrentFactsForCachedRunsWithoutRearming() throws {
        var root = try fixture()
        root["armedLegs"] = []; root["releases"] = []
        let profile = try JourneyPlaneProfile.decode(JSONSerialization.data(withJSONObject: root))
        XCTAssertEqual(profile.facts.memberships["opaque"], false)
        XCTAssertTrue(profile.armedLegs.isEmpty)
    }

    // MARK: - nuxExperiences (fixtures/journeys/planes/nux-experiences.json)

    func testProfileWithoutNuxExperiencesHasNoneAndEncodesAsBefore() throws {
        let profile = try decode(fixture())
        XCTAssertEqual(profile.nuxExperiences, [])
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(profile)) as? [String: Any])
        XCTAssertEqual(Set(encoded.keys), ["schemaVersion", "status", "delivery", "features", "facts", "armedLegs", "releases"])
    }

    func testEmptyNuxExperiencesGivesNoneAndLeavesTheProfileUnchanged() throws {
        var root = try fixture()
        root["nuxExperiences"] = [Any]()
        let profile = try decode(root)
        XCTAssertEqual(profile.nuxExperiences, [])
        XCTAssertEqual(try otherContent(profile), try otherContent(decode(fixture())))
    }

    func testValidNuxExperienceReadsBackEveryField() throws {
        for entry in try XCTUnwrap(nuxVectors()["valid"] as? [[String: Any]]) {
            var root = try fixture()
            root["nuxExperiences"] = [entry]
            let profile = try decode(root)
            XCTAssertEqual(profile.nuxExperiences.count, 1)
            try assertPublication(XCTUnwrap(profile.nuxExperiences.first), matches: entry)
        }
    }

    func testMalformedNuxEntryIsDroppedAloneAndTheRestKeptInOrder() throws {
        let vectors = try nuxVectors()
        let valid = try XCTUnwrap(vectors["valid"] as? [[String: Any]])
        let dropped = try XCTUnwrap(vectors["dropped"] as? [[String: Any]])
        let expectedOther = try otherContent(decode(fixture()))
        for vector in dropped {
            let name = try XCTUnwrap(vector["name"] as? String)
            var root = try fixture()
            root["nuxExperiences"] = [valid[0], vector["entry"] ?? NSNull(), valid[1]]
            let profile = try decode(root)
            XCTAssertEqual(profile.nuxExperiences.count, 2, name)
            for (publication, entry) in zip(profile.nuxExperiences, valid) {
                try assertPublication(publication, matches: entry, name)
            }
            XCTAssertEqual(try otherContent(profile), expectedOther, name)
        }
        // Every malformed entry at once, interleaved with the valid ones.
        var root = try fixture()
        root["nuxExperiences"] = dropped.map { $0["entry"] ?? NSNull() } + [valid[0]]
            + dropped.map { $0["entry"] ?? NSNull() } + [valid[1]]
        let profile = try decode(root)
        XCTAssertEqual(profile.nuxExperiences.count, 2)
        for (publication, entry) in zip(profile.nuxExperiences, valid) {
            try assertPublication(publication, matches: entry)
        }
    }

    func testNuxExperiencesThatIsNotAListGivesNoneAndKeepsTheProfile() throws {
        let expectedOther = try otherContent(decode(fixture()))
        for value in try XCTUnwrap(nuxVectors()["notLists"] as? [Any]) {
            var root = try fixture()
            root["nuxExperiences"] = value
            let profile = try decode(root)
            XCTAssertEqual(profile.nuxExperiences, [], String(describing: value))
            XCTAssertEqual(try otherContent(profile), expectedOther, String(describing: value))
        }
    }

    func testStillUnknownRootKeyIsRefusedBesideNuxExperiences() throws {
        let valid = try XCTUnwrap(nuxVectors()["valid"] as? [[String: Any]])
        var root = try fixture()
        root["nuxExperiences"] = valid
        root["unexpected"] = []
        XCTAssertThrowsError(try decode(root))
        for nearMiss in ["nuxExperience", "NuxExperiences", "nux_experiences"] {
            var root = try fixture()
            root[nearMiss] = valid
            XCTAssertThrowsError(try decode(root), nearMiss)
        }
    }

    func testNuxExperiencesSurviveTheCacheAndTheCatalogRecheck() throws {
        let valid = try XCTUnwrap(nuxVectors()["valid"] as? [[String: Any]])
        var root = try fixture()
        root["nuxExperiences"] = valid
        let profile = try decode(root)
        // The disk cache stores ProfileResponse through JSONEncoder/JSONDecoder.
        let cached = try JSONDecoder().decode(
            ProfileResponse.self, from: JSONEncoder().encode(ProfileResponse(planeProfile: profile))
        ).planeProfile
        // JourneyProfileCatalog.prepare re-encodes and re-runs the exact decoder.
        let rechecked = try JourneyPlaneProfile.decode(JSONEncoder().encode(cached))
        for reloaded in [cached, rechecked] {
            XCTAssertEqual(reloaded.nuxExperiences.count, valid.count)
            for (publication, entry) in zip(reloaded.nuxExperiences, valid) {
                try assertPublication(publication, matches: entry)
            }
        }
    }

    func testRepeatedKeyInsideANuxEntryDropsThatEntryAlone() throws {
        let vectors = try nuxVectors()
        let valid = try XCTUnwrap(vectors["valid"] as? [[String: Any]])
        let expectedOther = try otherContent(decode(fixture()))
        let good = try valid.map { try XCTUnwrap(String(data: JSONSerialization.data(withJSONObject: $0), encoding: .utf8)) }
        for vector in try XCTUnwrap(vectors["repeatedKeys"] as? [[String: Any]]) {
            let name = try XCTUnwrap(vector["name"] as? String)
            let entry = try XCTUnwrap(vector["entry"] as? String)
            let profile = try JourneyPlaneProfile.decode(profileBytes(nux: "[\(good[0]),\(entry),\(good[1])]"))
            XCTAssertEqual(profile.nuxExperiences.count, 2, name)
            for (publication, json) in zip(profile.nuxExperiences, valid) {
                try assertPublication(publication, matches: json, name)
            }
            XCTAssertEqual(try otherContent(profile), expectedOther, name)
            // Once dropped, the entry cannot come back through the cache or
            // the catalog's re-check: both re-encode the decoded profile.
            let cached = try JSONDecoder().decode(
                ProfileResponse.self, from: JSONEncoder().encode(ProfileResponse(planeProfile: profile))
            ).planeProfile
            XCTAssertEqual(cached.nuxExperiences, profile.nuxExperiences, name)
            XCTAssertEqual(try JourneyPlaneProfile.decode(JSONEncoder().encode(cached)).nuxExperiences,
                           profile.nuxExperiences, name)
        }
    }

    func testRepeatedKeyOutsideTheNuxEntriesStillRefusesTheProfile() throws {
        let valid = try XCTUnwrap(nuxVectors()["valid"] as? [[String: Any]])
        let list = try XCTUnwrap(String(data: JSONSerialization.data(withJSONObject: valid), encoding: .utf8))
        let bytes = try XCTUnwrap(String(data: profileBytes(nux: list), encoding: .utf8))
        XCTAssertNoThrow(try JourneyPlaneProfile.decode(Data(bytes.utf8)))
        for (pair, name) in [(#""status":"ok""#, "root"), (#""opaque":false"#, "facts")] {
            XCTAssertEqual(bytes.components(separatedBy: pair).count, 2, name)
            let repeated = bytes.replacingOccurrences(of: pair, with: pair + "," + pair)
            XCTAssertThrowsError(try JourneyPlaneProfile.decode(Data(repeated.utf8)), name)
        }
        // The root object's own keys stay strict: a second `nuxExperiences`
        // is a repeated root key, so the profile is refused.
        let first = try XCTUnwrap(String(data: JSONSerialization.data(withJSONObject: [valid[0]]), encoding: .utf8))
        let second = try XCTUnwrap(String(data: JSONSerialization.data(withJSONObject: [valid[1]]), encoding: .utf8))
        XCTAssertThrowsError(try JourneyPlaneProfile.decode(profileBytes(nux: #"\#(first),"nuxExperiences":\#(second)"#)))
    }

    // MARK: - nuxAnswers (ingest's profile reply: `nuxAnswers`)

    /// A well-formed answer, as ingest writes one: the Experience, the plan
    /// asked about and the `Answer` bytes in base64.
    private func nuxAnswer(_ experience: String = "stillwater", body: String = "TlVYQwQFAAEAAAEHAAAAAAAAAAAAAAA=")
        -> [String: Any] {
        ["experienceId": experience, "planSha256": String(repeating: "ab", count: 32), "body": body]
    }

    func testProfileWithoutNuxAnswersHasNone() throws {
        XCTAssertEqual(try decode(fixture()).nuxAnswers, [])
    }

    func testWellFormedNuxAnswersReadBackInOrder() throws {
        var root = try fixture()
        root["nuxAnswers"] = [nuxAnswer("stillwater"), nuxAnswer("other", body: "AQID")]
        let profile = try decode(root)
        XCTAssertEqual(profile.nuxAnswers, [
            NuxProfileAnswer(experienceId: "stillwater", planSha256: String(repeating: "ab", count: 32),
                             body: Data(base64Encoded: "TlVYQwQFAAEAAAEHAAAAAAAAAAAAAAA=")!),
            NuxProfileAnswer(experienceId: "other", planSha256: String(repeating: "ab", count: 32),
                             body: Data([1, 2, 3])),
        ])
        XCTAssertEqual(try otherContent(profile), try otherContent(decode(fixture())))
    }

    func testAMalformedNuxAnswerIsDroppedAloneAndTheRestKeptInOrder() throws {
        var missing = nuxAnswer("bad")
        missing["body"] = nil
        var extra = nuxAnswer("bad")
        extra["heardAt"] = 1
        var upper = nuxAnswer("bad")
        upper["planSha256"] = String(repeating: "AB", count: 32)
        var short = nuxAnswer("bad")
        short["planSha256"] = "ab"
        var number = nuxAnswer("bad")
        number["body"] = 7
        let dropped: [(String, Any)] = [
            ("a field missing", missing),
            ("a field ingest does not write", extra),
            ("an empty Experience", nuxAnswer("")),
            ("a plan in capitals", upper),
            ("a plan that is not a SHA-256", short),
            ("a body that is not base64", nuxAnswer("bad", body: "not base64!")),
            ("an empty body", nuxAnswer("bad", body: "")),
            ("a body that is not a text", number),
            ("not an object", "stillwater"),
            ("null", NSNull()),
            ("a second answer for an Experience", nuxAnswer("first", body: "AQID")),
        ]
        let expectedOther = try otherContent(decode(fixture()))
        for (name, entry) in dropped {
            var root = try fixture()
            root["nuxAnswers"] = [nuxAnswer("first"), entry, nuxAnswer("last")]
            let profile = try decode(root)
            XCTAssertEqual(profile.nuxAnswers.map(\.experienceId), ["first", "last"], name)
            XCTAssertEqual(profile.nuxAnswers.first?.body,
                           Data(base64Encoded: "TlVYQwQFAAEAAAEHAAAAAAAAAAAAAAA="), name)
            XCTAssertEqual(try otherContent(profile), expectedOther, name)
        }
    }

    func testNuxAnswersThatIsNotAListGivesNoneAndKeepsTheProfile() throws {
        let expectedOther = try otherContent(decode(fixture()))
        for value in [nuxAnswer(), "answers", 1, true, NSNull()] as [Any] {
            var root = try fixture()
            root["nuxAnswers"] = value
            let profile = try decode(root)
            XCTAssertEqual(profile.nuxAnswers, [], String(describing: value))
            XCTAssertEqual(try otherContent(profile), expectedOther, String(describing: value))
        }
    }

    func testARepeatedKeyInsideANuxAnswerDropsThatAnswerAlone() throws {
        let good = try [nuxAnswer("first"), nuxAnswer("last")].map {
            try XCTUnwrap(String(data: JSONSerialization.data(withJSONObject: $0), encoding: .utf8))
        }
        let repeated = #"{"experienceId":"bad","experienceId":"bad","planSha256":"\#(String(repeating: "ab", count: 32))","body":"AQID"}"#
        let profile = try JourneyPlaneProfile.decode(profileBytes(answers: "[\(good[0]),\(repeated),\(good[1])]"))
        XCTAssertEqual(profile.nuxAnswers.map(\.experienceId), ["first", "last"])
        // The root's own keys stay strict: a second `nuxAnswers` refuses the
        // profile.
        XCTAssertThrowsError(try JourneyPlaneProfile.decode(profileBytes(answers: #"[\#(good[0])],"nuxAnswers":[\#(good[1])]"#)))
    }

    func testNuxAnswersBesideNuxExperiencesAreEachReadAlone() throws {
        let valid = try XCTUnwrap(nuxVectors()["valid"] as? [[String: Any]])
        var root = try fixture()
        root["nuxExperiences"] = valid
        root["nuxAnswers"] = [nuxAnswer()]
        let profile = try decode(root)
        XCTAssertEqual(profile.nuxExperiences.count, valid.count)
        XCTAssertEqual(profile.nuxAnswers.map(\.experienceId), ["stillwater"])
    }

    /// Answers are never written: the disk cache and the catalog's re-check
    /// re-encode the profile, so neither carries any.
    func testNuxAnswersAreNeverEncodedSoTheCacheCarriesNone() throws {
        var root = try fixture()
        root["nuxAnswers"] = [nuxAnswer()]
        let profile = try decode(root)
        XCTAssertEqual(profile.nuxAnswers.count, 1)
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(profile)) as? [String: Any])
        XCTAssertEqual(Set(encoded.keys), ["schemaVersion", "status", "delivery", "features", "facts", "armedLegs", "releases"])
        let cached = try JSONDecoder().decode(
            ProfileResponse.self, from: JSONEncoder().encode(ProfileResponse(planeProfile: profile))
        ).planeProfile
        XCTAssertEqual(cached.nuxAnswers, [])
        XCTAssertEqual(try JourneyPlaneProfile.decode(JSONEncoder().encode(cached)).nuxAnswers, [])
    }

    /// The fixture profile's bytes with `answers` spliced in as the raw JSON
    /// text of its `nuxAnswers` value.
    private func profileBytes(answers: String) throws -> Data {
        var root = try fixture()
        root["nuxAnswers"] = "NUX-PLACEHOLDER"
        let text = try XCTUnwrap(String(data: JSONSerialization.data(withJSONObject: root), encoding: .utf8))
        XCTAssertEqual(text.components(separatedBy: #""NUX-PLACEHOLDER""#).count, 2)
        return Data(text.replacingOccurrences(of: #""NUX-PLACEHOLDER""#, with: answers).utf8)
    }

    /// The fixture profile's bytes with `nux` spliced in as the raw JSON text
    /// of its `nuxExperiences` value.
    private func profileBytes(nux: String) throws -> Data {
        var root = try fixture()
        root["nuxExperiences"] = "NUX-PLACEHOLDER"
        let text = try XCTUnwrap(String(data: JSONSerialization.data(withJSONObject: root), encoding: .utf8))
        XCTAssertEqual(text.components(separatedBy: #""NUX-PLACEHOLDER""#).count, 2)
        return Data(text.replacingOccurrences(of: #""NUX-PLACEHOLDER""#, with: nux).utf8)
    }

    private func decode(_ root: [String: Any]) throws -> JourneyPlaneProfile {
        try JourneyPlaneProfile.decode(JSONSerialization.data(withJSONObject: root))
    }

    /// Everything in the profile except its Nux list, in canonical bytes.
    private func otherContent(_ profile: JourneyPlaneProfile) throws -> Data {
        var profile = profile
        profile.nuxExperiences = []
        return try ExactJSONCodec.encode(profile)
    }

    private func nuxVectors() throws -> [String: Any] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("fixtures/journeys/planes/nux-experiences.json")
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    private func assertPublication(
        _ publication: NuxPublication, matches json: [String: Any], _ message: String = "",
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        XCTAssertEqual(publication.schema, json["schema"] as? String, message, file: file, line: line)
        XCTAssertEqual(publication.experienceId, json["experienceId"] as? String, message, file: file, line: line)
        XCTAssertEqual(publication.experienceVersionId, json["experienceVersionId"] as? String, message, file: file, line: line)
        XCTAssertEqual(publication.versionNumber, json["versionNumber"] as? Int, message, file: file, line: line)
        XCTAssertEqual(publication.environment, json["environment"] as? String, message, file: file, line: line)
        XCTAssertEqual(publication.appPlatformId, json["appPlatformId"] as? String, message, file: file, line: line)
        XCTAssertEqual(publication.buildId, json["buildId"] as? String, message, file: file, line: line)
        for (name, stored) in [("plan", publication.plan), ("views", publication.views)] {
            let expected = try XCTUnwrap(json[name] as? [String: Any], file: file, line: line)
            XCTAssertEqual(stored.key, expected["key"] as? String, message, file: file, line: line)
            XCTAssertEqual(stored.sha256, expected["sha256"] as? String, message, file: file, line: line)
            XCTAssertEqual(stored.sizeBytes, expected["sizeBytes"] as? Int, message, file: file, line: line)
        }
        let assets = try XCTUnwrap(json["assets"] as? [[String: Any]], file: file, line: line)
        XCTAssertEqual(publication.assets.count, assets.count, message, file: file, line: line)
        for (asset, expected) in zip(publication.assets, assets) {
            XCTAssertEqual(asset.path, expected["path"] as? String, message, file: file, line: line)
            XCTAssertEqual(asset.kind, expected["kind"] as? String, message, file: file, line: line)
            XCTAssertEqual(asset.key, expected["key"] as? String, message, file: file, line: line)
            XCTAssertEqual(asset.sha256, expected["sha256"] as? String, message, file: file, line: line)
            XCTAssertEqual(asset.sizeBytes, expected["sizeBytes"] as? Int, message, file: file, line: line)
            XCTAssertEqual(asset.contentType, expected["contentType"] as? String, message, file: file, line: line)
        }
    }

    private func fixture() throws -> [String: Any] {
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("fixtures/journeys/planes/release.json")
        let fixture = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
        let entry = try XCTUnwrap(fixture["entry"] as? [String: Any])
        let locator = try XCTUnwrap(entry["locator"] as? [String: Any])
        let envelope = try XCTUnwrap(entry["envelope"] as? [String: Any])
        return [
            "schemaVersion": "nuxie.journey-plane-profile.v2", "status": "ok",
            "delivery": ["renderBaseUrl": "https://renders.example.com", "assetBaseUrl": "https://assets.example.com"],
            "features": [], "facts": ["properties": ["missing": ["present": false], "null": ["present": true, "value": NSNull()]],
                "memberships": ["opaque": false], "assignments": ["unfetched": NSNull()]],
            "releases": [entry], "armedLegs": [[
                "reference": ["experienceId": locator["experienceId"]!, "versionId": locator["experienceVersionId"]!,
                    "legId": locator["legId"]!, "descriptorSha256": envelope["descriptorSha256"]!],
                "binding": ["type": "continue", "journeyId": "00000000-0000-7000-8000-000000000001", "generation": 7],
                "entryCondition": ["type": "app_foregrounded"], "context": ["event": [:], "responses": [:]],
            ]],
        ]
    }
}
