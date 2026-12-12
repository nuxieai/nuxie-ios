#if os(iOS) && !targetEnvironment(macCatalyst)
import Foundation
@testable import Nuxie
import XCTest

/// What each Experience's device kept for a person: one file for each
/// person, Experience and plan. The oracle is the bytes each test writes.
final class PrimerDiskTests: XCTestCase {
    private var directory: URL!
    private let her: UInt64 = 1
    private let him: UInt64 = 11

    override func setUp() {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
    }

    private func kept(_ experience: String, _ plan: String, of person: UInt64? = nil) -> PrimerDisk.Kept {
        PrimerDisk.Kept(person: person ?? her, experience: experience, plan: plan)
    }

    func testWhatIsWrittenIsReadBackForThatPersonExperienceAndPlanOnly() throws {
        let disk = PrimerDisk(directory: directory)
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
        let disk = PrimerDisk(directory: directory)
        try disk.write(Data([9]), as: kept("../../outside/exp", "aa"))
        XCTAssertEqual(disk.read(kept("../../outside/exp", "aa")), Data([9]))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 1)
    }

    func testKeepRemovesWhatNothingKeptNamesAnotherPersonsIncluded() throws {
        let disk = PrimerDisk(directory: directory)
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

    /// Before a prune, it says which of her files it removes, each with
    /// what was said of it and its bytes: not a file it keeps, not one
    /// nothing describes and not another person's. What is said of a file
    /// stays while the file does and goes with it.
    func testLeavingNamesHerDescribedFilesAPruneRemovesAndKeepRemovesWhatWasSaid() throws {
        let disk = PrimerDisk(directory: directory)
        try disk.describe(kept("exp_1", "aa"), views: "va")
        try disk.write(Data([1]), as: kept("exp_1", "aa"))
        try disk.describe(kept("exp_1", "bb"), views: "vb")
        try disk.write(Data([2]), as: kept("exp_1", "bb"))
        try disk.write(Data([3]), as: kept("exp_2", "aa"))
        try disk.describe(kept("exp_1", "aa", of: him), views: "va")
        try disk.write(Data([4]), as: kept("exp_1", "aa", of: him))

        let leaving = disk.leaving([kept("exp_1", "bb")], person: her)
        XCTAssertEqual(leaving.map(\.kept), [kept("exp_1", "aa")])
        XCTAssertEqual(leaving.map(\.about), [PrimerDisk.About(experience: "exp_1", plan: "aa", views: "va")])
        XCTAssertEqual(leaving.map(\.bytes), [Data([1])])
        XCTAssertEqual(disk.leaving([kept("exp_1", "bb")], person: him).map(\.bytes), [Data([4])])

        disk.keep([kept("exp_1", "bb")])
        XCTAssertEqual(disk.read(kept("exp_1", "bb")), Data([2]))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 2,
                       "the kept file and what was said of it stay; the rest go")
        try disk.write(Data([5]), as: kept("exp_1", "aa"))
        XCTAssertEqual(disk.leaving([kept("exp_1", "bb")], person: her).count, 0,
                       "what was said of a removed file came back with a new write")
    }

    /// Keeping her removes everyone else's, his included, whose key begins
    /// with hers.
    func testKeepingAPersonRemovesEveryoneElsesAndNoneOfHers() throws {
        let disk = PrimerDisk(directory: directory)
        try disk.write(Data([1]), as: kept("exp_1", "aa"))
        try disk.write(Data([2]), as: kept("exp_2", "bb"))
        try disk.write(Data([3]), as: kept("exp_1", "aa", of: him))
        disk.keep(person: her)
        XCTAssertEqual(disk.read(kept("exp_1", "aa")), Data([1]))
        XCTAssertEqual(disk.read(kept("exp_2", "bb")), Data([2]))
        XCTAssertNil(disk.read(kept("exp_1", "aa", of: him)), "another person's disk stayed")
    }

    /// The fence counts a step once for the same bytes, written or not: a
    /// write that failed is not tried again for them, so the device does
    /// not say and post again for a state that did not change.
    func testTheFenceCountsTheSameBytesOnceEvenWhenTheWriteFailed() throws {
        // A file where the folder should be: every write fails.
        try Data().write(to: directory)
        let disk = PrimerDisk(directory: directory)
        XCTAssertThrowsError(try disk.write(Data([1]), as: kept("exp_1", "aa")))
        let fence = PrimerDiskFence(views: "va")
        let first = fence.write(Data([1]), to: disk, as: kept("exp_1", "aa"))
        XCTAssertTrue(first.changed, "new bytes are a step")
        XCTAssertFalse(first.held, "a write that failed holds nothing")
        let again = fence.write(Data([1]), to: disk, as: kept("exp_1", "aa"))
        XCTAssertFalse(again.changed, "the same bytes again are not, though their write failed")
        XCTAssertFalse(again.held)
        XCTAssertTrue(fence.write(Data([2]), to: disk, as: kept("exp_1", "aa")).changed, "other bytes are")
        fence.close()
        XCTAssertFalse(fence.write(Data([3]), to: disk, as: kept("exp_1", "aa")).changed,
                       "nothing after the fence closes")
    }

    /// The fence says what a disk is kept for beside it before its first
    /// write, so a prune can read the disk's tracks before it goes
    /// ([`PrimerDisk.leaving(_:person:)`]); and says the disk holds the bytes,
    /// for the same bytes again too, so a device hands their tracks again
    /// after a capture that failed.
    func testTheFenceDescribesTheDiskBeforeItsFirstWriteAndSaysItHoldsTheBytes() throws {
        let disk = PrimerDisk(directory: directory)
        let fence = PrimerDiskFence(views: "va")
        let first = fence.write(Data([1]), to: disk, as: kept("exp_1", "aa"))
        XCTAssertTrue(first.changed)
        XCTAssertTrue(first.held)
        XCTAssertEqual(disk.leaving([], person: her).map(\.about),
                       [PrimerDisk.About(experience: "exp_1", plan: "aa", views: "va")])
        XCTAssertEqual(disk.leaving([], person: her).map(\.bytes), [Data([1])])
        let again = fence.write(Data([1]), to: disk, as: kept("exp_1", "aa"))
        XCTAssertFalse(again.changed, "the same bytes are not a step")
        XCTAssertTrue(again.held, "the disk still holds them")
    }
}
#endif
