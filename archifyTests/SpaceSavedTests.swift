import Foundation
import XCTest

final class SpaceSavedTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        suiteName = UserDefaults.testSuiteName()
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDownWithError() throws {
        defaults.removeTestSuite(named: suiteName)
    }

    func testTotalsPersistAndTheTrashIsNotCountedAsSaved() {
        let spaceSaved = SpaceSaved(defaults: defaults)
        XCTAssertNil(spaceSaved.since)
        spaceSaved.record(3_000_000_000, as: .optimizedApps)
        spaceSaved.record(2_000_000_000, as: .optimizedApps)
        spaceSaved.record(40_000, as: .languages)
        spaceSaved.record(9_000_000, as: .movedToTrash)
        spaceSaved.record(0, as: .languages)
        spaceSaved.record(700, as: .mergedDuplicates)
        spaceSaved.record(30, as: .compressedFolders)

        let reloaded = SpaceSaved(defaults: defaults)
        XCTAssertEqual(reloaded.total(.optimizedApps), 5_000_000_000)
        XCTAssertEqual(reloaded.total(.languages), 40_000)
        XCTAssertEqual(reloaded.total(.movedToTrash), 9_000_000)
        XCTAssertEqual(reloaded.saved, 5_000_040_730)
        XCTAssertNotNil(reloaded.since)
    }

    func testCountingStartsOnceAndResetClearsEverything() {
        let spaceSaved = SpaceSaved(defaults: defaults)
        spaceSaved.record(0, as: .optimizedApps)
        XCTAssertNil(spaceSaved.since)

        spaceSaved.record(1, as: .languages)
        let since = spaceSaved.since
        spaceSaved.record(1, as: .languages)
        XCTAssertEqual(spaceSaved.since, since)

        spaceSaved.reset()
        XCTAssertNil(spaceSaved.since)
        XCTAssertEqual(SpaceSaved(defaults: defaults).saved, 0)
    }

    func testUndoingAChangeFromBeforeAResetTakesNothingBack() {
        let spaceSaved = SpaceSaved(defaults: defaults)
        let before = Date()
        spaceSaved.record(500, as: .mergedDuplicates)
        spaceSaved.takeBack(100, from: .mergedDuplicates, changedOn: before)
        XCTAssertEqual(spaceSaved.saved, 400)
        spaceSaved.reset()
        spaceSaved.record(100, as: .mergedDuplicates)
        spaceSaved.takeBack(500, from: .mergedDuplicates, changedOn: before)
        XCTAssertEqual(spaceSaved.saved, 100)
        spaceSaved.takeBack(40, from: .mergedDuplicates, changedOn: Date())
        XCTAssertEqual(spaceSaved.saved, 60)
    }

    func testTotalsStopAtTheLargestValueInsteadOfOverflowing() {
        let spaceSaved = SpaceSaved(defaults: defaults)
        spaceSaved.record(.max - 1, as: .optimizedApps)
        spaceSaved.record(5, as: .optimizedApps)
        XCTAssertEqual(spaceSaved.total(.optimizedApps), .max)
    }
}

extension UserDefaults {
    /// A suite kept in a file of its own among the temporary files, as macOS
    /// leaves one in Library/Preferences for every named suite.
    static func testSuiteName() -> String {
        NSTemporaryDirectory() + "archify-test-\(UUID().uuidString)"
    }

    func removeTestSuite(named name: String) {
        removePersistentDomain(forName: name)
        synchronize()
        try? FileManager.default.removeItem(atPath: name + ".plist")
    }
}
