#if os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import Foundation

/// The person's clock, as a session asks it (`nux_machine_clock`): the first
/// moment after a moment at which her clock, in her time zone, shows an hour
/// and a minute. A `next 18:00` is read on it.
package struct PrimerClock: Equatable, Sendable {
    package let timeZone: TimeZone

    /// Her clock in `timeZone`, the phone's own by default. The host hands a
    /// new one in when the phone's time zone changes.
    package init(timeZone: TimeZone = .current) {
        self.timeZone = timeZone
    }

    /// The first moment after `after` (milliseconds since the Unix epoch,
    /// not `after` itself) at which the clock shows `hour`:`minute`, in
    /// milliseconds since the Unix epoch. A time the clock skips (a change
    /// to summer time) is read as the first moment after it the clock shows.
    /// None when the calendar cannot say.
    package func next(after: Int64, hour: UInt32, minute: UInt32) -> Int64? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let start = Date(timeIntervalSince1970: Double(after) / 1000)
        guard let date = calendar.nextDate(
            after: start, matching: DateComponents(hour: Int(hour), minute: Int(minute), second: 0, nanosecond: 0),
            matchingPolicy: .nextTime) else { return nil }
        let moment = Int64((date.timeIntervalSince1970 * 1000).rounded(.down))
        return moment > after ? moment : nil
    }
}
#endif
