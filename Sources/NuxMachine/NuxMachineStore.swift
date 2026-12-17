#if os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import Foundation

/// Where the edge performs the machine's `call` rows that a store answers.
package protocol NuxMachineStore: Sendable {
    /// Take `call` and give the work that answers it: the fields of its
    /// declaration's answer type, or the failure the store met before it
    /// could answer, with its code, reason and message. A call the store
    /// cannot perform throws from that work, and the edge faults.
    ///
    /// This is the lane's rule ([`NuxMachineLane.post(_:)`]): a call takes
    /// its place synchronously, here, never from a task the store starts.
    /// The edge calls this on its actor, one call at a time, in the order of
    /// a delivery's rows, so inside this synchronous part a store fixes its
    /// order and records the ask. It must not block or do the work here:
    /// the work goes in the returned task, which the edge awaits beside the
    /// others it has taken, never inside a delivery. The reply is delivered
    /// at the next frame after it arrives.
    func perform(_ call: NuxMachineCall) -> Task<NuxMachineReply, any Error>
}

/// A call no store here can perform.
package enum NuxMachineStoreFault: Error, Equatable, Sendable {
    case unknownExtern(String)
}

/// The `status` of `nux/store`'s `Purchase`, the answer of `purchase` and
/// `restore`.
package enum NuxMachinePurchaseStatus: String, Sendable {
    case completed = "completed"
    case cancelled = "canceled"
    case failed = "failed"
    case pending = "pending"
}

extension NuxMachineReply {
    /// A `Purchase` with this status: its one field, the enum value by name.
    package static func purchase(_ status: NuxMachinePurchaseStatus) -> NuxMachineReply {
        .answer([.enumeration(status.rawValue)])
    }
}

#endif
