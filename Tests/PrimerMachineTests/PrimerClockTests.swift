#if os(iOS) && !targetEnvironment(macCatalyst)
import Foundation
import PrimerMachine
import XCTest

/// The person's clock in her time zone. Each expected moment is the UTC
/// instant written out by hand from the zone's offset on that day (Tokyo
/// +9 all year; Lisbon +0 in winter, +1 in summer, its clock going from
/// 01:00 to 02:00 on 28 March 2027), as milliseconds since the epoch.
final class PrimerClockTests: XCTestCase {
    private static let tokyo = PrimerClock(timeZone: TimeZone(identifier: "Asia/Tokyo")!)
    private static let lisbon = PrimerClock(timeZone: TimeZone(identifier: "Europe/Lisbon")!)

    /// 2026-12-02T00:00:00Z.
    private static let decemberMidnightUTC: Int64 = 1_796_169_600_000

    func testSixInTheEveningInTokyo() {
        // 18:00 in Tokyo is 09:00 UTC: 2026-12-02T09:00:00Z.
        XCTAssertEqual(Self.tokyo.next(after: Self.decemberMidnightUTC, hour: 18, minute: 0), 1_796_202_000_000)
    }

    func testSixInTheEveningInLisbonInWinter() {
        // Lisbon keeps UTC in December: 2026-12-02T18:00:00Z.
        XCTAssertEqual(Self.lisbon.next(after: Self.decemberMidnightUTC, hour: 18, minute: 0), 1_796_234_400_000)
    }

    func testSixInTheEveningInLisbonInSummer() {
        // 2027-07-01T00:00:00Z; Lisbon is UTC+1 in July, so 17:00:00Z.
        XCTAssertEqual(Self.lisbon.next(after: 1_814_400_000_000, hour: 18, minute: 0), 1_814_461_200_000)
    }

    func testTheMomentItselfIsNotAfterIt() {
        // At 18:00 in Tokyo the next 18:00 is the next day's: 2026-12-03T09:00:00Z.
        XCTAssertEqual(Self.tokyo.next(after: 1_796_202_000_000, hour: 18, minute: 0), 1_796_288_400_000)
    }

    func testATimeTheClockSkipsIsTheFirstMomentAfterIt() {
        // 01:30 never shows in Lisbon on 2027-03-28; 02:00 local, 01:00:00Z, is the first moment after it.
        XCTAssertEqual(Self.lisbon.next(after: 1_806_192_000_000, hour: 1, minute: 30), 1_806_195_600_000)
    }
}
#endif
