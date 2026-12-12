#if PRIMER_MACHINE_ENABLED && canImport(PrimerMachine) && os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || PRIMER_MACHINE_SIM_X86_64)
import Foundation

/// The answers a person's profile requests brought for this install's sessions,
/// held in memory for the process, never on disk, beside the host's devices.
/// One place holds the hand-in rule ([`answers(_:plan:asksNow:)`])
/// and the round rule below; the host and devices call it.
///
/// The round rule:
///
/// 1. At most one live round per person. Each person has at most one live
///    round: the newest begun ([`begin(for:)`]) and neither settled nor
///    retired. A live round is retired the moment a newer round for the same
///    person begins, they leave the app ([`leave()`]), another person is on
///    the device ([`keepOnly(_:)`]), or profiles are cleared or the host ends
///    ([`dropAll()`]). A retired round's settlement holds nothing and wakes
///    nobody.
/// 2. Only the live round holds answers, replacing prior ones. When a
///    person's live round settles ([`answered(_:to:)`]), it is no longer live
///    and its answers replace everything previously held for that person (an
///    empty settlement leaves nothing held for them). Everything held for a
///    person also goes on the same four events that retire a live round.
/// 3. Asks wait only on their person's live round. An ask waits
///    ([`take(_:)`]) only while its person has a live round and the ask is
///    still the newest uncanceled ask for its session. When that live round
///    settles or is retired (unless replaced by a newer live round for the
///    same person), or when the ask is superseded or canceled, the waiter
///    resumes immediately.
/// 4. Each held answer belongs to the newest ask of its session. Starting an
///    ask ([`ask(for:)`]) immediately supersedes and releases every earlier
///    waiting ask for that session, and leaving, switching people, or
///    clearing retires earlier asks too. Only the newest uncanceled ask for
///    a session may take its held answer, at most once; a superseded or
///    canceled ask takes nothing and leaves the held answer untouched.
@MainActor
package final class PrimerProfileRounds {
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

    /// One ask of a session, numbered across the rounds so a newer ask
    /// (including one on a renewed device for the same session) supersedes
    /// every earlier ask for that session.
    package struct Ask: Equatable, Sendable {
        package let kept: PrimerDisk.Kept
        fileprivate let id: UInt64
    }

    private struct Waiter {
        let kept: PrimerDisk.Kept
        let ask: UInt64
        let go: CheckedContinuation<Void, Never>
    }

    private var madeRounds: UInt64 = 0
    private var madeAsks: UInt64 = 0
    /// Each person's single live round, if one is out.
    private var live: [UInt64: UInt64] = [:]
    private var held: [PrimerDisk.Kept: Held] = [:]
    /// The newest active ask id for each session.
    private var newestAsk: [PrimerDisk.Kept: UInt64] = [:]
    /// The asks waiting for their person's live round to settle.
    private var waiting: [Int: Waiter] = [:]
    private var waiters = 0

    package init() {}

    /// Whether `ask` (`ask_if_current` bytes) carries a copy, read from the
    /// `PRMC` conversation header (4-byte magic `"PRMC"`, kind `6`, 2-byte
    /// version) and the optional-copy presence byte that follows (`0` with
    /// no trailing bytes for none; `1` with the copy's bytes for a copy).
    /// Nil when `ask` is not a well-formed `ask_if_current` message, so
    /// callers fail closed.
    package nonisolated static func askCarriesCopy(_ ask: Data) -> Bool? {
        guard ask.count >= 8 else { return nil }
        let base = ask.startIndex
        guard ask[base] == 0x50,
              ask[base + 1] == 0x52,
              ask[base + 2] == 0x4d,
              ask[base + 3] == 0x43,
              ask[base + 4] == 0x06
        else {
            return nil
        }
        switch ask[base + 7] {
        case 0:
            return ask.count == 8 ? false : nil
        case 1:
            return ask.count > 8 ? true : nil
        default:
            return nil
        }
    }

    /// The hand-in rule, beyond what the round holds already (the answer
    /// came from the network, in this process, for them): `held` answers the
    /// ask a session over `plan` would post now when it is for that plan,
    /// the session asks (`asksNow`, its `ask_if_current`, is not none), and
    /// either the request named this session's copy and the bytes are still
    /// the ones it sent, or it named nothing for it and `asksNow` carries no
    /// copy ([`askCarriesCopy(_:)`]).
    package nonisolated static func answers(_ held: Held, plan: String, asksNow: Data?) -> Bool {
        guard held.planSha256 == plan, let asksNow else { return false }
        if let sent = held.sent { return asksNow == sent }
        return askCarriesCopy(asksNow) == false
    }

    /// A request for `person`'s profile is about to leave: its round becomes
    /// their sole live round, retiring any earlier live round of theirs, and
    /// what was held for them goes. Waiters for `person` keep waiting for
    /// this new live round.
    package func begin(for person: UInt64) -> UInt64 {
        madeRounds += 1
        live[person] = madeRounds
        held = held.filter { $0.key.person != person }
        return madeRounds
    }

    /// The round `asks` settled with `answers`: none when the request
    /// failed, returned 304, carried none, or was not heard from the network
    /// in this process. Only the person's live round settles: a retired round
    /// holds nothing and wakes nobody. What it holds replaces everything
    /// previously held for that person. An answer for an Experience whose
    /// copy the request named on another plan is not held.
    package func answered(_ answers: [PrimerProfileAnswer], to asks: PrimerProfileAsks) {
        guard live[asks.person] == asks.round else { return }
        live.removeValue(forKey: asks.person)
        held = held.filter { $0.key.person != asks.person }
        var named: [String: PrimerProfileCopy] = [:]
        for copy in asks.copies where named[copy.experienceId] == nil { named[copy.experienceId] = copy }
        for answer in answers {
            let copy = named[answer.experienceId]
            if let copy, copy.planSha256 != answer.planSha256 { continue }
            held[PrimerDisk.Kept(person: asks.person, experience: answer.experienceId, plan: answer.planSha256)] =
                Held(planSha256: answer.planSha256, body: answer.body, sent: copy?.body)
        }
        wake { $0.kept.person == asks.person }
    }

    /// Begin a new ask for `kept`, superseding and releasing any earlier
    /// waiting ask for that session.
    package func ask(for kept: PrimerDisk.Kept) -> Ask {
        madeAsks += 1
        let id = madeAsks
        newestAsk[kept] = id
        wake { $0.kept == kept && $0.ask != id }
        return Ask(kept: kept, id: id)
    }

    /// The answer held for `ask`'s session, taken once, after its person's
    /// live round settles. None when nothing is held, or when `ask` is
    /// superseded, retired, or canceled; in those cases any held answer is
    /// left untouched.
    package func take(_ ask: Ask) async -> Held? {
        while live[ask.kept.person] != nil, newestAsk[ask.kept] == ask.id, !Task.isCancelled {
            waiters += 1
            let id = waiters
            await withTaskCancellationHandler {
                await withCheckedContinuation { go in
                    if Task.isCancelled || live[ask.kept.person] == nil || newestAsk[ask.kept] != ask.id {
                        go.resume()
                        return
                    }
                    waiting[id] = Waiter(kept: ask.kept, ask: ask.id, go: go)
                }
            } onCancel: {
                Task { @MainActor [weak self] in self?.resume(id) }
            }
        }
        guard !Task.isCancelled, newestAsk[ask.kept] == ask.id else { return nil }
        return held.removeValue(forKey: ask.kept)
    }

    /// The person left the app: every live round is retired, held answers and
    /// active asks go, and every waiting ask resumes with nothing.
    package func leave() {
        clearAll()
    }

    /// `person` is on the device: every live round, held answer, and active
    /// ask of anyone else goes, and whatever waited for one resumes.
    package func keepOnly(_ person: UInt64) {
        live = live.filter { $0.key == person }
        held = held.filter { $0.key.person == person }
        newestAsk = newestAsk.filter { $0.key.person == person }
        wake { $0.kept.person != person }
    }

    /// Profiles were cleared, or the host ends: every live round, held
    /// answer, and active ask goes, and whatever waited resumes.
    package func dropAll() {
        clearAll()
    }

    private func clearAll() {
        live = [:]
        held = [:]
        newestAsk = [:]
        wake { _ in true }
    }

    private func wake(_ matching: (Waiter) -> Bool) {
        let ids = waiting.compactMap { id, waiter in matching(waiter) ? id : nil }
        for id in ids { resume(id) }
    }

    private func resume(_ id: Int) {
        waiting.removeValue(forKey: id)?.go.resume()
    }
}
#endif
