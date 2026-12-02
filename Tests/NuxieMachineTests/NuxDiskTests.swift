#if os(iOS) && !targetEnvironment(macCatalyst)
import Foundation
import NuxieMachine
import XCTest

/// What each Experience's device kept for a person: one file for each
/// person, Experience and plan. The oracle is the bytes each test writes.
final class NuxDiskTests: XCTestCase {
    private var directory: URL!
    private let her: UInt64 = 1
    private let him: UInt64 = 11

    override func setUp() {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
    }

    private func kept(_ experience: String, _ plan: String, of person: UInt64? = nil) -> NuxDisk.Kept {
        NuxDisk.Kept(person: person ?? her, experience: experience, plan: plan)
    }

    func testWhatIsWrittenIsReadBackForThatPersonExperienceAndPlanOnly() throws {
        let disk = NuxDisk(directory: directory)
        XCTAssertNil(disk.read(kept("exp_1", "aa")))
        try disk.write(Data([1, 2, 3]), as: kept("exp_1", "aa"))
        XCTAssertEqual(disk.read(kept("exp_1", "aa")), Data([1, 2, 3]))
        XCTAssertNil(disk.read(kept("exp_1", "bb")), "another plan of the same Experience")
        XCTAssertNil(disk.read(kept("exp_2", "aa")), "another Experience on the same plan")
        XCTAssertNil(disk.read(kept("exp_1", "aa", of: him)), "another person on the same Experience and plan")
        try disk.write(Data([4]), as: kept("exp_1", "aa"))
        XCTAssertEqual(disk.read(kept("exp_1", "aa")), Data([4]), "a write replaces what was kept")
    }

    func testAnyIdMakesAFileUnderTheFolder() throws {
        let disk = NuxDisk(directory: directory)
        try disk.write(Data([9]), as: kept("../../outside/exp", "aa"))
        XCTAssertEqual(disk.read(kept("../../outside/exp", "aa")), Data([9]))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 1)
    }

    func testKeepRemovesWhatNothingKeptNamesAnotherPersonsIncluded() throws {
        let disk = NuxDisk(directory: directory)
        try disk.write(Data([1]), as: kept("exp_1", "aa"))
        try disk.write(Data([2]), as: kept("exp_1", "bb"))
        try disk.write(Data([3]), as: kept("exp_2", "aa"))
        try disk.write(Data([4]), as: kept("exp_2", "aa", of: him))
        disk.keep([kept("exp_1", "bb"), kept("exp_2", "aa")])
        XCTAssertNil(disk.read(kept("exp_1", "aa")))
        XCTAssertEqual(disk.read(kept("exp_1", "bb")), Data([2]))
        XCTAssertEqual(disk.read(kept("exp_2", "aa")), Data([3]))
        XCTAssertNil(disk.read(kept("exp_2", "aa", of: him)), "another person's disk stayed")
    }

    /// Keeping her removes everyone else's, his included, whose key begins
    /// with hers.
    func testKeepingAPersonRemovesEveryoneElsesAndNoneOfHers() throws {
        let disk = NuxDisk(directory: directory)
        try disk.write(Data([1]), as: kept("exp_1", "aa"))
        try disk.write(Data([2]), as: kept("exp_2", "bb"))
        try disk.write(Data([3]), as: kept("exp_1", "aa", of: him))
        disk.keep(person: her)
        XCTAssertEqual(disk.read(kept("exp_1", "aa")), Data([1]))
        XCTAssertEqual(disk.read(kept("exp_2", "bb")), Data([2]))
        XCTAssertNil(disk.read(kept("exp_1", "aa", of: him)), "another person's disk stayed")
    }
}
#endif
