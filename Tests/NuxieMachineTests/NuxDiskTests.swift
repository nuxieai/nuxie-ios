#if os(iOS) && !targetEnvironment(macCatalyst)
import Foundation
import NuxieMachine
import XCTest

/// What each Experience's device kept: one file for each Experience and
/// plan. The oracle is the bytes each test writes.
final class NuxDiskTests: XCTestCase {
    private var directory: URL!

    override func setUp() {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
    }

    func testWhatIsWrittenIsReadBackForThatExperienceAndPlanOnly() throws {
        let disk = NuxDisk(directory: directory)
        XCTAssertNil(disk.read(experience: "exp_1", plan: "aa"))
        try disk.write(Data([1, 2, 3]), experience: "exp_1", plan: "aa")
        XCTAssertEqual(disk.read(experience: "exp_1", plan: "aa"), Data([1, 2, 3]))
        XCTAssertNil(disk.read(experience: "exp_1", plan: "bb"), "another plan of the same Experience")
        XCTAssertNil(disk.read(experience: "exp_2", plan: "aa"), "another Experience on the same plan")
        try disk.write(Data([4]), experience: "exp_1", plan: "aa")
        XCTAssertEqual(disk.read(experience: "exp_1", plan: "aa"), Data([4]), "a write replaces what was kept")
    }

    func testAnyIdMakesAFileUnderTheFolder() throws {
        let disk = NuxDisk(directory: directory)
        try disk.write(Data([9]), experience: "../../outside/exp", plan: "aa")
        XCTAssertEqual(disk.read(experience: "../../outside/exp", plan: "aa"), Data([9]))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 1)
    }

    func testKeepRemovesWhatNoListedExperienceAndPlanNames() throws {
        let disk = NuxDisk(directory: directory)
        try disk.write(Data([1]), experience: "exp_1", plan: "aa")
        try disk.write(Data([2]), experience: "exp_1", plan: "bb")
        try disk.write(Data([3]), experience: "exp_2", plan: "aa")
        disk.keep([("exp_1", "bb"), ("exp_2", "aa")])
        XCTAssertNil(disk.read(experience: "exp_1", plan: "aa"))
        XCTAssertEqual(disk.read(experience: "exp_1", plan: "bb"), Data([2]))
        XCTAssertEqual(disk.read(experience: "exp_2", plan: "aa"), Data([3]))
    }
}
#endif
