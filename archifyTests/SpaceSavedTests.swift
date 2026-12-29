import Foundation
import XCTest

final class SpaceSavedTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        suiteName = "SpaceSavedTests-\(UUID().uuidString)"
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

    func testTotalsStopAtTheLargestValueInsteadOfOverflowing() {
        let spaceSaved = SpaceSaved(defaults: defaults)
        spaceSaved.record(.max - 1, as: .optimizedApps)
        spaceSaved.record(5, as: .optimizedApps)
        XCTAssertEqual(spaceSaved.total(.optimizedApps), .max)
    }
}

extension UserDefaults {
    /// Clears a suite a test made and deletes its file, which macOS keeps,
    /// empty, after the suite is cleared.
    func removeTestSuite(named name: String) {
        removePersistentDomain(forName: name)
        let file = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/\(name).plist")
        try? FileManager.default.removeItem(at: file)
    }
}
