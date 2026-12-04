#if os(iOS) && !targetEnvironment(macCatalyst)
import Foundation
import Nuxie

/// The answers her profile requests brought for this install's sessions,
/// held in memory for the process, never on disk, beside the host's
/// devices. One place holds the hand-in rule ([`answers(_:plan:asksNow:holdsCopy:)`]);
/// the device applies it as its launch or return asks.
///
/// A request is a round: it begins just before the profile request leaves
/// ([`begin(for:)`]) and settles with the answers its reply carried, or
/// none ([`answered(_:to:)`]). While a round of hers is out, the ask of
/// each of her sessions that launches or comes back waits for it
/// ([`take(_:)`]), and takes the answer held for its Experience and plan,
/// once. An answer is held:
///
/// - only from a round still out, for the person it asked for, and newer
///   than any round of hers that settled before it;
/// - until a session takes it, a newer round of hers begins, she leaves the
///   app, someone else is on the device, or her profiles are cleared.
///
/// So an answer is for the launch or return it came with: a session that
/// asked the server before its round began never takes it later.
@MainActor
package final class NuxProfileRounds {
    /// One answer held for a session: the plan it is for, its `Answer`
    /// bytes, and the ask bytes the request named for that Experience, or
    /// none when it named nothing for it.
    package struct Held: Equatable, Sendable {
        package let planSha256: String
        package let body: Data
        package let sent: Data?

        package init(planSha256: String, body: Data, sent: Data?) {
            self.planSha256 = planSha256
            self.body = body
            self.sent = sent
        }
    }

    private var made: UInt64 = 0
    /// The rounds out, and whose profile each asks for.
    private var out: [UInt64: UInt64] = [:]
    /// The newest round of each person that has settled.
    private var newest: [UInt64: UInt64] = [:]
    private var held: [NuxDisk.Kept: Held] = [:]
    /// The asks waiting for a round of their person to settle.
    private var waiting: [Int: (person: UInt64, go: CheckedContinuation<Void, Never>)] = [:]
    private var waiters = 0

    package init() {}

    /// The hand-in rule, beyond what the round holds already (the answer
    /// came from the network, in this process, for her): `held` answers the
    /// ask a session over `plan` would post now when it is for that plan,
    /// the session asks (`asksNow`, its `ask_if_current`, is not none), and
    /// either the request named this session's copy and the bytes are still
    /// the ones it sent, or it named nothing for it and the session holds no
    /// copy (`holdsCopy`, read only then).
    package nonisolated static func answers(_ held: Held, plan: String, asksNow: Data?,
                                            holdsCopy: () throws -> Bool) rethrows -> Bool {
        guard held.planSha256 == plan, let asksNow else { return false }
        if let sent = held.sent { return asksNow == sent }
        return try !holdsCopy()
    }

    /// A request for `person`'s profile is about to leave: its round is out
    /// from now, and what was held for her goes, since its answers are
    /// newer.
    package func begin(for person: UInt64) -> UInt64 {
        made += 1
        out[made] = person
        held = held.filter { $0.key.person != person }
        return made
    }

    /// The round `asks` settled with `answers`: none when the request
    /// failed, its reply carried none, or it was not heard from the network
    /// in this process. A round no longer out, or older than one of hers
    /// that settled already, holds nothing. An answer for an Experience
    /// whose copy the request named on another plan is not the answer to
    /// that copy's ask, and is not held.
    package func answered(_ answers: [NuxProfileAnswer], to asks: NuxProfileAsks) {
        guard out.removeValue(forKey: asks.round) == asks.person else { return }
        defer { wake(asks.person) }
        guard asks.round > newest[asks.person, default: 0] else { return }
        newest[asks.person] = asks.round
        var named: [String: NuxProfileCopy] = [:]
        for copy in asks.copies where named[copy.experienceId] == nil { named[copy.experienceId] = copy }
        for answer in answers {
            let copy = named[answer.experienceId]
            if let copy, copy.planSha256 != answer.planSha256 { continue }
            held[NuxDisk.Kept(person: asks.person, experience: answer.experienceId, plan: answer.planSha256)] =
                Held(planSha256: answer.planSha256, body: answer.body, sent: copy?.body)
        }
    }

    /// The answer held for the session `kept`, taken, so it is never handed
    /// twice: once no round of hers is out. None when nothing is held for
    /// it. A task cancelled while it waits takes nothing.
    package func take(_ kept: NuxDisk.Kept) async -> Held? {
        while out.values.contains(kept.person) {
            guard !Task.isCancelled else { return nil }
            waiters += 1
            let id = waiters
            await withTaskCancellationHandler {
                await withCheckedContinuation { go in waiting[id] = (kept.person, go) }
            } onCancel: {
                Task { @MainActor [weak self] in self?.resume(id) }
            }
        }
        guard !Task.isCancelled else { return nil }
        return held.removeValue(forKey: kept)
    }

    /// She left the app: what is held was for the launch or return that is
    /// over.
    package func dropHeld() {
        held = [:]
    }

    /// `person` is on the device: every round and answer of anyone else
    /// goes, and whatever waited for one goes on.
    package func keepOnly(_ person: UInt64) {
        out = out.filter { $0.value == person }
        held = held.filter { $0.key.person == person }
        newest = newest.filter { $0.key == person }
        for (id, waiter) in waiting where waiter.person != person { resume(id) }
    }

    /// Her profiles were cleared, or the host ends: every round and answer
    /// goes, and whatever waited goes on.
    package func dropAll() {
        out = [:]
        held = [:]
        newest = [:]
        for id in waiting.keys { resume(id) }
    }

    /// Each ask of `person` waiting goes on, once none of her rounds is out.
    private func wake(_ person: UInt64) {
        guard !out.values.contains(person) else { return }
        for (id, waiter) in waiting where waiter.person == person { resume(id) }
    }

    private func resume(_ id: Int) {
        waiting.removeValue(forKey: id)?.go.resume()
    }
}
#endif
