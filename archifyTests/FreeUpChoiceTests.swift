//
//  FreeUpChoiceTests.swift
//  archifyTests
//

import XCTest

final class FreeUpChoiceTests: XCTestCase {
    private let all = ["a", "b", "c", "hidden"]
    private let shown = ["a", "b", "c"]

    private func picked(_ choice: FreeUpChoice<Int>, _ ids: [String]? = nil) -> [String] {
        (ids ?? all).filter { choice.includes($0, in: 1) }
    }

    func testFindsAFolderAPathIsIn() {
        func holds(_ folders: Set<String>, _ path: String) -> Bool { pathOrFolder(of: path, meets: folders.contains) }
        XCTAssertTrue(holds(["/A/B"], "/A/B"))
        XCTAssertTrue(holds(["/A/B"], "/A/B/c/d.txt"))
        XCTAssertTrue(holds(["/A"], "/A/B/c"))
        XCTAssertFalse(holds(["/A/B"], "/A/Bc/d"))
        XCTAssertFalse(holds(["/A/B/c"], "/A/B"))
        XCTAssertFalse(holds(["/"], "/A"))
        XCTAssertFalse(holds([""], "/A"))
        XCTAssertFalse(holds([], "/A/B"))
        // The same name can be stored in two ways.
        XCTAssertTrue(holds(["/A/Caf\u{E9}"], "/A/Cafe\u{301}/d"))
        // As Foundation cuts them.
        for path in ["/A/B/c.d/e f", "/Users/x/Library/Caches/org.é/🙂/a", "/A", "/"] {
            var folders: [String] = [], left = path as NSString
            while left.length > 1 {
                folders.append(left as String)
                left = left.deletingLastPathComponent as NSString
            }
            var cut: [String] = []
            _ = pathOrFolder(of: path) { cut.append($0); return false }
            XCTAssertEqual(cut, folders)
        }
    }

    func testKnowsWhetherAnythingIsLeftOut() {
        var choice = FreeUpChoice<String>()
        XCTAssertTrue(choice.isEverything)
        choice.set("a", false, in: "apps", shown: ["a", "b"], all: ["a", "b"])
        XCTAssertFalse(choice.isEverything)
        choice.set("a", true, in: "apps", shown: ["a", "b"], all: ["a", "b"])
        XCTAssertTrue(choice.isEverything)
        choice.set("apps", false)
        XCTAssertFalse(choice.isEverything)
    }

    func testEverythingIsPickedAtFirst() {
        XCTAssertEqual(picked(FreeUpChoice()), all)
    }

    func testOneThingCanBeLeftOutAndPutBack() {
        var choice = FreeUpChoice<Int>()
        choice.set("b", false, in: 1, shown: shown, all: all)
        XCTAssertEqual(picked(choice), ["a", "c", "hidden"])
        XCTAssertTrue(choice.includes("b", in: 2), "Another part keeps its own choice")
        choice.set("b", true, in: 1, shown: shown, all: all)
        XCTAssertEqual(picked(choice), all)
    }

    func testLeavingOutEverythingShownSkipsThePart() {
        var choice = FreeUpChoice<Int>()
        for id in shown { choice.set(id, false, in: 1, shown: shown, all: all) }
        XCTAssertEqual(choice.skipped, [1])
        XCTAssertEqual(picked(choice), [], "What appears later must not be picked")
    }

    func testLeavingOutLastItemStillProtectsItInOtherParts() {
        var choice = FreeUpChoice<Int>()
        choice.set("installer", false, in: 1, shown: ["installer"], all: ["installer"])
        XCTAssertEqual(choice.skipped, [1])
        XCTAssertEqual(choice.left[1], ["installer"])
        choice.set(1, true)
        XCTAssertNil(choice.left[1])
    }

    func testPickingOneThingOfASkippedPartPicksOnlyThat() {
        var choice = FreeUpChoice<Int>()
        choice.set(1, false)
        choice.set("a", true, in: 1, shown: shown, all: all)
        XCTAssertEqual(picked(choice), ["a"], "Nor what isn't shown yet")
    }

    func testPickingThePartAgainPicksAllOfIt() {
        var choice = FreeUpChoice<Int>()
        choice.set("a", false, in: 1, shown: shown, all: all)
        choice.set(1, true)
        XCTAssertEqual(picked(choice), all)
    }

    func testKeptPathsCoverWhatIsInThemAndWhatTheyAreIn() {
        let kept = KeptPaths(["/Sample/Caches/org.example"])
        XCTAssertTrue(kept.touches("/Sample/Caches/org.example"))
        XCTAssertTrue(kept.touches("/Sample/Caches/org.example/data"))
        XCTAssertTrue(kept.touches("/Sample/Caches"))
        XCTAssertFalse(kept.touches("/Sample/Caches/org.example2"))
        XCTAssertFalse(kept.touches("/Sample/Other"))
        XCTAssertFalse(KeptPaths([]).touches("/Sample"))
    }
}
