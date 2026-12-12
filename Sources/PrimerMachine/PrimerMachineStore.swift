#if os(iOS) && !targetEnvironment(macCatalyst)
import Foundation

/// Where the edge performs the machine's `call` rows that a store answers.
package protocol PrimerMachineStore: Sendable {
    /// Take `call` and give the work that answers it: the fields of its
    /// declaration's answer type, or the failure the store met before it
    /// could answer, with its code, reason and message. A call the store
    /// cannot perform throws from that work, and the edge faults.
    ///
    /// This is the lane's rule ([`PrimerMachineLane.post(_:)`]): a call takes
    /// its place synchronously, here, never from a task the store starts.
    /// The edge calls this on its actor, one call at a time, in the order of
    /// a delivery's rows, so inside this synchronous part a store fixes its
    /// order and records the ask. It must not block or do the work here:
    /// the work goes in the returned task, which the edge awaits beside the
    /// others it has taken, never inside a delivery. The reply is delivered
    /// at the next frame after it arrives.
    func perform(_ call: PrimerMachineCall) -> Task<PrimerMachineReply, any Error>
}

/// A call no store here can perform.
package enum PrimerMachineStoreFault: Error, Equatable, Sendable {
    case unknownExtern(String)
}

/// The `status` of `nuxie/store`'s `Purchase`, the answer of `purchase` and
/// `restore`.
package enum PrimerMachinePurchaseStatus: String, Sendable {
    case completed, cancelled, failed, pending
}

extension PrimerMachineReply {
    /// A `Purchase` with this status: its one field, the enum value by name.
    package static func purchase(_ status: PrimerMachinePurchaseStatus) -> PrimerMachineReply {
        .answer([.enumeration(status.rawValue)])
    }
}

#endif
