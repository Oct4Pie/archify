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
