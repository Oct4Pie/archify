import Foundation
import XCTest

final class SpaceMapTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: TrashPolicy.realPath(NSTemporaryDirectory())!)
            .appendingPathComponent("SpaceMapTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        chmod(root.appendingPathComponent("locked").path, 0o755)
        try? FileManager.default.removeItem(at: root)
    }

    @discardableResult
    private func write(_ path: String, _ bytes: Int) throws -> URL {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 7, count: bytes).write(to: url)
        return url
    }

    private func diskUsage(_ path: String) throws -> UInt64 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/du")
        process.arguments = ["-skx", path]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: output, as: UTF8.self)
        return try XCTUnwrap(UInt64(text.prefix { $0.isNumber })) * 1024
    }

    func testTrashReviewKeepsTheItemFromTheMap() throws {
        let file = try write("report", 100_000)
        let other = try write("another", 100_000)
        let dir = try write("folder/file", 100_000).deletingLastPathComponent()
        let map = try XCTUnwrap(SpaceScanner().scan(root.path))
        for url in [file, other, dir] {
            let expected = try XCTUnwrap(map.children.first { $0.name == url.lastPathComponent }?.reviewed)
            XCTAssertTrue(expected.matches(url.path))
            try FileManager.default.moveItem(at: url, to: url.appendingPathExtension("old"))
            if url == other {
                try write("another", 100_000)
            } else {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            }
            XCTAssertFalse(expected.matches(url.path))
        }
    }

    func testEditedCopyWithBothHardLinksInsideTheFolder() throws {
        let file = try write("outside.bin", 4_000_000)
        let folder = root.appendingPathComponent("copies")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let copy = folder.appendingPathComponent("copy.bin")
        XCTAssertEqual(clonefile(file.path, copy.path, 0), 0)
        let handle = try FileHandle(forWritingTo: copy)
        try handle.write(contentsOf: Data([1]))
        try handle.synchronize()
        try handle.close()
        let before = try XCTUnwrap(SpaceContents.read(folder.path))
        XCTAssertLessThan(before.freed, 1_000_000)
        try FileManager.default.linkItem(at: copy, to: folder.appendingPathComponent("another.bin"))
        let after = try XCTUnwrap(SpaceContents.read(folder.path))
        XCTAssertEqual(after.size, before.size)
        XCTAssertEqual(after.freed, before.freed)
    }

    func testACopyEditedSinceCountsWhatItStillShares() throws {
        let file = try write("one/file.bin", 4_000_000)
        let copy = root.appendingPathComponent("copies/copy.bin")
        try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
        XCTAssertEqual(clonefile(file.path, copy.path, 0), 0)
        let handle = try FileHandle(forWritingTo: copy)
        try handle.write(contentsOf: Data([1]))
        try handle.synchronize()
        try handle.close()
        try write("copies/alone.bin", 1_000_000)

        XCTAssertLessThan(try XCTUnwrap(SpaceContents.read(copy.path)).freed, 1_000_000)
        let folder = try XCTUnwrap(SpaceContents.read(copy.deletingLastPathComponent().path))
        XCTAssertGreaterThanOrEqual(folder.size, 5_000_000)
        XCTAssertGreaterThanOrEqual(folder.freed, 1_000_000)
        XCTAssertLessThan(folder.freed, 2_000_000)
        XCTAssertNotNil(SpaceTrashRules.note(for: folder) { "\($0)" })
    }

    func testAddsUpFoldersAndSortsThem() throws {
        try write("small/a.bin", 40_000)
        try write("big/deep/b.bin", 400_000)
        try write("big/c.bin", 100_000)
        try write("top.bin", 200_000)

        let node = try XCTUnwrap(SpaceScanner().scan(root.path))
        XCTAssertEqual(node.children.map(\.name), ["big", "top.bin", "small"])
        XCTAssertEqual(node.fileCount, 4)
        XCTAssertEqual(node.size, try diskUsage(root.path))
        XCTAssertEqual(node.children[0].path, root.path + "/big")
        XCTAssertFalse(node.isIncomplete)
    }

    func testMatchesDuOnARealFolder() throws {
        let path = "/usr/share"
        let node = try XCTUnwrap(SpaceScanner().scan(path))
        let expected = Double(try diskUsage(path))
        XCTAssertEqual(Double(node.size), expected, accuracy: expected * 0.01)
    }

    func testCountsHardLinksOnceAndNeverFollowsLinks() throws {
        let file = try write("a/file.bin", 300_000)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("b"), withIntermediateDirectories: true)
        try FileManager.default.linkItem(at: file, to: root.appendingPathComponent("b/file.bin"))
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("loop"), withDestinationURL: root
        )
        let node = try XCTUnwrap(SpaceScanner().scan(root.path))
        XCTAssertEqual(node.fileCount, 1)
        XCTAssertEqual(node.size, try diskUsage(root.path))
    }

    func testEveryScanCountsCopiesInTheSameFolder() throws {
        let file = try write("b/deep/file.bin", 3_000_000)
        try write("a/other.bin", 10_000)
        for folder in ["a/x", "c"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        try FileManager.default.linkItem(at: file, to: root.appendingPathComponent("a/x/file.bin"))
        XCTAssertEqual(clonefile(file.path, root.path + "/c/clone.bin", 0), 0)
        let size = try diskUsage(root.appendingPathComponent("b").path)
        for _ in 0..<20 {
            let node = try XCTUnwrap(SpaceScanner().scan(root.path))
            XCTAssertEqual(node.fileCount, 2)
            XCTAssertEqual(node.copyCount, 2)
            let x = try XCTUnwrap(SystemDataScanner.node("a/x", in: node))
            XCTAssertEqual(x.size, size)
            XCTAssertEqual(x.children.map(\.name), ["file.bin"])
            XCTAssertEqual(node.children.first?.name, "a")
            XCTAssertEqual(node.size, x.size + (try diskUsage(root.appendingPathComponent("a/other.bin").path)))
        }
    }

    func testReadsOneFileLikeTheFolderItIsIn() throws {
        let file = try write("one/file.bin", 300_000)
        let link = root.appendingPathComponent("two.bin")
        let folder = try XCTUnwrap(SpaceContents.read(root.path + "/one"))
        let alone = try XCTUnwrap(SpaceContents.read(file.path))
        XCTAssertEqual(alone.files, 1)
        XCTAssertEqual(alone.size, folder.size)
        XCTAssertEqual(alone.freed, folder.size)
        XCTAssertEqual(alone, SpaceContents.read(file.path))

        try FileManager.default.linkItem(at: file, to: link)
        XCTAssertEqual(try XCTUnwrap(SpaceContents.read(link.path)).freed, 0)
        try Data("changed".utf8).write(to: file)
        XCTAssertNotEqual(alone, SpaceContents.read(file.path))
        XCTAssertNil(SpaceContents.read(root.path + "/missing"))
    }

    func testCountsClonesOnceUntilTheyChange() throws {
        let file = try write("file.bin", 300_000)
        let clone = root.appendingPathComponent("clone.bin")
        XCTAssertEqual(clonefile(file.path, clone.path, 0), 0)
        XCTAssertEqual(try XCTUnwrap(SpaceScanner().scan(root.path)).fileCount, 1)

        try Data(repeating: 1, count: 300_000).write(to: clone)
        XCTAssertEqual(try XCTUnwrap(SpaceScanner().scan(root.path)).fileCount, 2)
    }

    func testMapHasABubbleForEveryLargeItem() throws {
        try write("a/one.bin", 3_000_000)
        try write("a/two.bin", 2_000_000)
        try write("b.bin", 2_000_000)
        let node = try XCTUnwrap(SpaceScanner().scan(root.path))
        let bubbles = BubbleLayout.bubbles(for: node, in: CGSize(width: 600, height: 400))
        XCTAssertEqual(bubbles.map { $0.node?.name }, ["a", "b.bin"])
        XCTAssertEqual(BubbleLayout.hit(bubbles[1].center, in: bubbles)?.node?.name, "b.bin")
        XCTAssertNil(BubbleLayout.hit(CGPoint(x: -5, y: 0), in: bubbles))
        XCTAssertTrue(BubbleLayout.bubbles(for: node, in: .zero).isEmpty)
    }

    func testMapGathersWhatIsTooSmallToClick() throws {
        try write("large.bin", 40_000_000)
        for index in 0..<40 { try write("many \(index).bin", 1_200_000) }
        let node = try XCTUnwrap(SpaceScanner().scan(root.path))
        for area in [CGSize(width: 640, height: 480), CGSize(width: 220, height: 220), CGSize(width: 90, height: 400)] {
            let bubbles = BubbleLayout.bubbles(for: node, in: area)
            XCTAssertEqual(bubbles.reduce(0) { $0 + $1.size }, node.size)
            XCTAssertEqual(bubbles.reduce(0) { $0 + ($1.node?.fileCount ?? $1.count) }, node.fileCount)
            XCTAssertEqual(bubbles.filter { $0.node == nil }.count, 1)
            XCTAssertLessThanOrEqual(bubbles.count, BubbleLayout.mostBubbles + 1)
            XCTAssertTrue(bubbles.allSatisfy { $0.radius >= BubbleLayout.smallestRadius })
        }
    }

    func testSmallItemsAreCountedButNotKept() throws {
        for index in 0..<60 { try write("many/\(index).bin", 5_000) }
        try write("many/large.bin", 2_000_000)
        let node = try XCTUnwrap(SpaceScanner().scan(root.path))
        let many = try XCTUnwrap(node.children.first)
        XCTAssertEqual(many.children.first?.name, "large.bin")
        XCTAssertEqual(many.children.count, SpaceScanner.alwaysKept)
        XCTAssertEqual(many.fileCount, 61)
        XCTAssertEqual(many.smallerCount, 61 - SpaceScanner.alwaysKept)
        XCTAssertEqual(many.children.reduce(0) { $0 + $1.size } + many.smallerSize, many.size)
    }

    func testReportsFoldersItCannotRead() throws {
        try write("locked/a.bin", 10_000)
        try write("open/b.bin", 10_000)
        chmod(root.appendingPathComponent("locked").path, 0)
        let node = try XCTUnwrap(SpaceScanner().scan(root.path))
        XCTAssertTrue(node.isIncomplete)
        XCTAssertEqual(node.children.map(\.name), ["open"])
    }

    func testCanceledScanReturnsNothing() throws {
        try write("a.bin", 10)
        let scanner = SpaceScanner()
        scanner.cancel()
        XCTAssertNil(scanner.scan(root.path))
        XCTAssertNil(SpaceScanner().scan(root.path + "/a.bin"))
    }

    func testRemovingAnItemUpdatesEveryFolderAboveIt() throws {
        try write("a/b/c.bin", 2_000_000)
        try write("a/d.bin", 1_500_000)
        try write("e.bin", 1_800_000)
        let node = try XCTUnwrap(SpaceScanner().scan(root.path))
        let a = try XCTUnwrap(node.children.first { $0.name == "a" })
        let before = node.size
        let b = try XCTUnwrap(a.children.first { $0.name == "b" })
        b.removeFromParent()
        XCTAssertEqual(node.size, before - b.size)
        XCTAssertEqual(node.fileCount, 2)
        XCTAssertEqual(node.children.map(\.name), ["e.bin", "a"])
    }

    func testKinds() {
        func kind(_ path: String) -> SpaceKind { SpaceKind.ofRoot(path) }
        let home = SpaceKind.home
        XCTAssertEqual(kind(home + "/Documents/report.pdf"), .yours)
        XCTAssertEqual(kind(home + "/Library/Caches"), .appData)
        XCTAssertEqual(kind(home + "/.npm/cache"), .appData)
        XCTAssertEqual(kind(home + "/Downloads/Tool.app/Contents"), .apps)
        XCTAssertEqual(kind("/Applications/Tool.app"), .apps)
        XCTAssertEqual(kind("/System/Applications/Mail.app"), .apps)
        XCTAssertEqual(kind("/System/Library"), .system)
        XCTAssertEqual(kind("/private/var"), .system)
        XCTAssertEqual(kind("/opt/homebrew"), .appData)
        XCTAssertEqual(kind("/Volumes/Disk/Movies"), .yours)
        XCTAssertEqual(kind("/Volumes/Disk/.Spotlight-V100"), .system)
    }

    func testOnlyTheUsersOwnFilesMayMoveToTheTrash() {
        func refusal(_ path: String, _ kind: SpaceKind = .yours) -> String? {
            SpaceTrashRules.refusal(path: path, kind: kind, home: "/Users/me") { $0.hasSuffix(".logicx") }
        }
        XCTAssertNil(refusal("/Users/me/Movies/old.mov"))
        XCTAssertNil(refusal("/Users/me/Projects/old"))
        XCTAssertNil(refusal("/Users/me/Music/Song.logicx"))
        XCTAssertNil(refusal("/Volumes/Disk/old.mov"))
        XCTAssertNil(refusal("/Users/Shared/old.mov"))

        XCTAssertNotNil(refusal("/Users/me"))
        XCTAssertNotNil(refusal("/Users/me/Movies"))
        XCTAssertNotNil(refusal("/Users/other/Movies/old.mov"))
        XCTAssertNotNil(refusal("/Users/Shared"))
        XCTAssertNotNil(refusal("/Volumes/Disk"))
        XCTAssertNotNil(refusal("/Users/me/Project/.git/objects"))
        XCTAssertNotNil(refusal("/Users/me/Music/Song.logicx/Media/a.wav"))
        XCTAssertNotNil(refusal("/Users/me/Pictures/Photos Library.photoslibrary"))
        XCTAssertNotNil(refusal("/private/var/db"))
        for kind in [SpaceKind.apps, .appData, .system] {
            XCTAssertNotNil(refusal("/Users/me/Movies/old.mov", kind))
        }
    }

    func testNoticesAnyChangeAfterTheReview() throws {
        let folder = root.appendingPathComponent("folder").path
        let file = try write("folder/a.bin", 10_000)
        try write("folder/deep/b.bin", 10_000)
        let before = try XCTUnwrap(SpaceContents.read(folder))
        XCTAssertEqual(SpaceContents.read(folder), before)
        XCTAssertEqual(before.files, 2)
        XCTAssertEqual(before.folders, 1)
        XCTAssertEqual(before.size, try diskUsage(folder))

        // The same size and date, within the same second.
        let handle = try FileHandle(forUpdating: root.appendingPathComponent("folder/deep/b.bin"))
        try handle.write(contentsOf: Data("EDIT".utf8))
        try handle.close()
        let edited = try XCTUnwrap(SpaceContents.read(folder))
        XCTAssertNotEqual(edited, before)
        try write("folder/deep/new.txt", 0)
        XCTAssertNotEqual(SpaceContents.read(folder), edited)

        let single = try XCTUnwrap(SpaceContents.read(file.path))
        XCTAssertEqual(single.files, 1)
        XCTAssertEqual(SpaceContents.read(file.path), single)
        try write("new.bin", 10_000)
        XCTAssertEqual(rename(root.appendingPathComponent("new.bin").path, file.path), 0)
        XCTAssertNotEqual(SpaceContents.read(file.path), single)
        XCTAssertNil(SpaceContents.read(root.path + "/missing"))
    }

    func testFindsLibrariesAndAppsInsideAFolder() throws {
        try write("Old Mac/Pictures/Family.photoslibrary/originals/1.jpg", 5_000)
        try write("Tools/Helper.app/Contents/MacOS/Helper", 5_000)
        try write("Tools/Helper.app/Contents/Helpers/Inner.app/Contents/MacOS/Inner", 5_000)
        let old = try XCTUnwrap(SpaceContents.read(root.path + "/Old Mac"))
        XCTAssertTrue(try XCTUnwrap(SpaceTrashRules.refusal(for: old)).contains("Family.photoslibrary"))

        let tools = try XCTUnwrap(SpaceContents.read(root.path + "/Tools"))
        XCTAssertNil(SpaceTrashRules.refusal(for: tools))
        XCTAssertEqual(
            SpaceTrashRules.warning(path: root.path + "/Tools", isDirectory: true, contents: tools), "It holds the app Helper."
        )
        XCTAssertNotNil(SpaceTrashRules.refusal(for: tools, ownApplication: root.path + "/Tools/Helper.app"))
    }

    func testSyncedFoldersAskAgain() throws {
        try write("Sync/.stfolder/marker", 10)
        try write("Sync/project/a.bin", 10_000)
        try write("Plain/a.bin", 10_000)
        func warning(_ path: String, isInCloud: Bool = false) throws -> String? {
            let path = root.path + "/" + path
            return SpaceTrashRules.warning(
                path: path, isDirectory: true, contents: try XCTUnwrap(SpaceContents.read(path)),
                isInCloud: isInCloud, isSynced: ShrinkRules().isInSyncedFolder(path)
            )
        }
        XCTAssertNotNil(try warning("Sync"))
        XCTAssertNotNil(try warning("Sync/project"))
        XCTAssertNil(try warning("Plain"))
        XCTAssertNotNil(try warning("Plain", isInCloud: true))
    }

    func testSyncStartingAboveAnItemChangesItsReview() throws {
        let file = try write("Project/Work/notes", 10_000)
        let before = try XCTUnwrap(SpaceContents.read(file.path))
        XCTAssertEqual(SpaceContents.read(file.path), before)
        try write("Project/.stfolder/marker", 10)
        XCTAssertNotEqual(SpaceContents.read(file.path), before)
    }

    func testRecognizedSyncFoldersWarnBelowDocuments() {
        for folder in ["Dropbox", "ownCloud", "OneDrive - Work"] {
            let warning = SpaceTrashRules.warning(
                path: "/Users/me/Documents/" + folder + "/Work", isDirectory: true, contents: SpaceContents(), home: "/Users/me"
            )
            XCTAssertNotNil(warning, folder)
        }
    }

    func testFoldersItCannotFullyListStay() throws {
        try write("folder/locked/a.bin", 10_000)
        let locked = root.appendingPathComponent("folder/locked").path
        chmod(locked, 0)
        defer { chmod(locked, 0o755) }
        XCTAssertNotNil(SpaceTrashRules.refusal(for: try XCTUnwrap(SpaceContents.read(root.path + "/folder"))))
        var contents = SpaceContents()
        XCTAssertNil(SpaceTrashRules.refusal(for: contents))
        contents.hasCloudFolders = true
        XCTAssertNotNil(SpaceTrashRules.refusal(for: contents))
    }

    func testStorageSharedWithACopyElsewhereIsNotFreed() throws {
        let file = try write("a/file.bin", 300_000)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("b"), withIntermediateDirectories: true)
        XCTAssertEqual(clonefile(file.path, root.path + "/b/clone.bin", 0), 0)
        try write("a/own.bin", 100_000)

        let a = try XCTUnwrap(SpaceContents.read(root.path + "/a"))
        XCTAssertEqual(a.freed, try XCTUnwrap(SpaceContents.read(root.path + "/a/own.bin")).size)
        XCTAssertNotNil(SpaceTrashRules.note(for: a) { "\($0) bytes" })
        XCTAssertEqual(try XCTUnwrap(SpaceContents.read(file.path)).freed, 0)
        // With both copies in it, a folder frees all of its space.
        let both = try XCTUnwrap(SpaceContents.read(root.path))
        XCTAssertEqual(both.shared, 0)
        XCTAssertEqual(both.files, 3)
        XCTAssertEqual(try XCTUnwrap(SpaceScanner().scan(root.path)).copyCount, 1)
    }

    func testAnOutsideLinkAndCloneDoNotDiscountUnrelatedFiles() throws {
        let file = try write("chosen/shared.bin", 300_000)
        let other = try write("chosen/own.bin", 100_000)
        XCTAssertEqual(link(file.path, root.path + "/link.bin"), 0)
        XCTAssertEqual(clonefile(file.path, root.path + "/clone.bin", 0), 0)
        let chosen = try XCTUnwrap(SpaceContents.read(root.path + "/chosen"))
        XCTAssertEqual(chosen.shared, try XCTUnwrap(SpaceContents.read(file.path)).size)
        XCTAssertEqual(chosen.freed, try XCTUnwrap(SpaceContents.read(other.path)).size)
    }

    func testPartialOffsetDoesNotHideTheFolderThatGrewMost() {
        func record(_ total: UInt64, _ child: UInt64) -> SpaceRecord {
            SpaceRecord(date: Date(), root: "/h", hasFullDiskAccess: true, size: total, folders: ["A": total, "A/B": child])
        }
        let old = record(500_000_000, 100_000_000)
        let new = record(600_000_000, 400_000_000)
        XCTAssertEqual(SpaceChange.between(old, new).map(\.path), ["A/B"])
        XCTAssertEqual(SpaceChange.between(new, old).map(\.path), ["A/B"])
    }

    func testOtherDisksWithAMacOnThem() {
        func kind(_ path: String) -> SpaceKind { SpaceKind.ofRoot("/Volumes/Old Mac" + path) }
        XCTAssertEqual(kind("/System/Library"), .system)
        XCTAssertEqual(kind("/usr/bin"), .system)
        XCTAssertEqual(kind("/private/var"), .system)
        XCTAssertEqual(kind("/Backups.backupdb/Mac"), .system)
        XCTAssertEqual(kind("/Library/Fonts"), .appData)
        XCTAssertEqual(kind("/opt/homebrew"), .appData)
        XCTAssertEqual(kind("/Applications/Tool.app"), .apps)
        XCTAssertEqual(kind("/Users/me/Library/Mail"), .appData)
        XCTAssertEqual(kind("/Users/me/.ssh"), .appData)
        XCTAssertEqual(kind("/Users/me/Documents/a.pdf"), .yours)
        XCTAssertEqual(kind("/Photos 2019"), .yours)

        func refusal(_ path: String) -> String? {
            SpaceTrashRules.refusal(path: "/Volumes/Old Mac" + path, kind: kind(path), home: "/Users/me") { _ in false }
        }
        XCTAssertNil(refusal("/Users/me/Documents/a.pdf"))
        XCTAssertNil(refusal("/Photos 2019"))
        for path in ["/System", "/usr", "/Library", "/Users", "/Users/me", "/Users/me/Documents", "/Users/me/Music/Music"] {
            XCTAssertNotNil(refusal(path), path)
        }
    }

    func testAsksAgainAboutWhatIsEasyToRegret() throws {
        func warning(_ path: String, _ contents: SpaceContents = SpaceContents()) -> String? {
            SpaceTrashRules.warning(path: path, isDirectory: true, contents: contents, home: "/Users/me")
        }
        for path in [
            "Dropbox", "Dropbox (Personal)/Taxes", "OneDrive - Work", "Google Drive", "Box", "Parallels", "VirtualBox VMs", "go",
            "miniconda3/lib", "Movies/Wedding.fcpbundle", "Documents/Windows.pvm", "Pictures/Catalog.lrcat"
        ] {
            XCTAssertNotNil(warning("/Users/me/" + path), path)
        }
        XCTAssertNotNil(warning("/Users/Shared/Some App"))
        for path in ["Movies/Trip", "Documents/Boxes", "Boxes", "Documents/go", "Downloads/old.zip"] {
            XCTAssertNil(warning("/Users/me/" + path), path)
        }

        try write("Work/site/.git/HEAD", 10)
        try write("Work/vm/Windows.pvm/disk.hdd", 10)
        try write("Plain/a.txt", 10)
        let work = try XCTUnwrap(SpaceContents.read(root.path + "/Work"))
        let reason = try XCTUnwrap(warning("/Users/me/Work", work))
        XCTAssertTrue(reason.contains("code project") && reason.contains("virtual machine"), reason)
        XCTAssertNil(warning("/Users/me/Plain", try XCTUnwrap(SpaceContents.read(root.path + "/Plain"))))
    }

    func testMediaLibraryFoldersStay() {
        for path in ["Music/Music", "Music/Music/Media/a.mp3", "Movies/TV", "Music/iTunes"] {
            XCTAssertNotNil(SpaceTrashRules.refusal(path: "/Users/me/" + path, kind: .yours, home: "/Users/me") { _ in false }, path)
        }
        XCTAssertNil(SpaceTrashRules.refusal(path: "/Users/me/Music/Demos", kind: .yours, home: "/Users/me") { _ in false })
    }

    func testNamesReadAsInFinder() {
        XCTAssertEqual(SpaceNode(name: "Q1:Q2\nreport", isDirectory: false, kind: .yours).finderName, "Q1/Q2 report")
    }

    func testForgottenFilesOutliveTheMapChanging() throws {
        let node = try XCTUnwrap(SpaceScanner().scan(root.path))
        XCTAssertTrue(ForgottenFile.candidates(in: node).isEmpty)
        let file = try write("folder/big.bin", 60_000_000)
        try write("folder/small.bin", 1_000)
        let map = try XCTUnwrap(SpaceScanner().scan(root.path))
        let candidates = ForgottenFile.candidates(in: map).filter { $0.path == file.path }
        // The rules only allow a home folder, so a test folder has none.
        XCTAssertTrue(candidates.isEmpty)
        let big = try XCTUnwrap(map.children.first?.children.first)
        big.removeFromParent()
        XCTAssertFalse(big.trail[0] === map)
        // The latest date counts, whichever it is.
        let added = try XCTUnwrap(big.added)
        for modified in [added.addingTimeInterval(-5), added.addingTimeInterval(5)] {
            let found = ForgottenFile.find([.init(node: big, path: file.path, modified: modified)]) { _ in nil }
            XCTAssertEqual(found.first?.lastTouched, max(added, modified))
        }
    }

    func testAFileNobodyOpenedHasNoLastOpenedDate() throws {
        XCTAssertNil(LastOpened.date(of: try write("new.bin", 10).path))
        XCTAssertNil(LastOpened.date(of: root.path + "/missing"))
    }

    func testForgottenFilesUseTheLatestDate() {
        let old = Date(timeIntervalSinceNow: -900 * 86_400)
        let recent = Date(timeIntervalSinceNow: -10 * 86_400)
        let year = Date(timeIntervalSinceNow: -365 * 86_400)
        let node = SpaceNode(name: "/a", isDirectory: false, kind: .yours)
        func file(_ date: Date?) -> ForgottenFile {
            ForgottenFile(node: node, path: "/a", lastOpened: nil, lastTouched: date)
        }
        XCTAssertTrue(file(old).isUntouched(since: year))
        XCTAssertFalse(file(recent).isUntouched(since: year))
        XCTAssertFalse(file(nil).isUntouched(since: year))
    }

    func testBubblesMatchTheirSizesAndNeverOverlap() {
        let sizes: [Double] = [50, 20, 10, 8, 5, 4, 2, 1, 1, 0.5]
        for area in [CGSize(width: 640, height: 480), CGSize(width: 900, height: 300), CGSize(width: 260, height: 600)] {
            let circles = BubbleLayout.circles(for: sizes, in: area)
            XCTAssertEqual(circles.count, sizes.count)
            for (index, circle) in circles.enumerated() {
                XCTAssertEqual(circle.radius * circle.radius / (circles[0].radius * circles[0].radius), sizes[index] / 50, accuracy: 0.0001)
                XCTAssertGreaterThanOrEqual(circle.center.x - circle.radius, -0.01)
                XCTAssertGreaterThanOrEqual(circle.center.y - circle.radius, -0.01)
                XCTAssertLessThanOrEqual(circle.center.x + circle.radius, area.width + 0.01)
                XCTAssertLessThanOrEqual(circle.center.y + circle.radius, area.height + 0.01)
                for other in circles[(index + 1)...] {
                    let apart = hypot(circle.center.x - other.center.x, circle.center.y - other.center.y)
                    XCTAssertGreaterThan(apart, circle.radius + other.radius)
                }
            }
        }
        XCTAssertTrue(BubbleLayout.circles(for: [], in: CGSize(width: 10, height: 10)).isEmpty)
    }

    func testScannedHomeFolderIsCalledHome() {
        XCTAssertEqual(SpaceNode(name: NSHomeDirectory(), isDirectory: true, kind: .yours).displayName, "Home")
        XCTAssertEqual(SpaceNode(name: "/Applications", isDirectory: true, kind: .apps).displayName, "Applications")
    }
}
