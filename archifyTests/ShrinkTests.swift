import Foundation
import XCTest

final class ShrinkTests: XCTestCase {
    private var home = ""
    private let swap = FileSwap()
    private var rules: ShrinkRules {
        var rules = ShrinkRules(home: home, includesHidden: true)
        rules.isInCloud = { _ in false }
        return rules
    }

    override func setUpWithError() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("archify-shrink-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        home = try XCTUnwrap(TrashPolicy.realPath(folder.path))
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: home)
    }

    // MARK: Helpers

    private static func random(_ count: Int) -> Data {
        var data = Data(count: count)
        data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, count) }
        return data
    }

    private static func text(_ count: Int) -> Data {
        Data((0..<count / 24 + 1).map { String(format: "line %012d of text\n", $0 * 7919) }.joined().utf8.prefix(count))
    }

    @discardableResult
    private func write(_ name: String, _ data: Data, daysOld: Double = 90) throws -> String {
        let path = home + "/" + name
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try data.write(to: URL(fileURLWithPath: path))
        let date = Date(timeIntervalSinceNow: -daysOld * 86_400)
        try FileManager.default.setAttributes([.modificationDate: date, .creationDate: date.addingTimeInterval(-5000)], ofItemAtPath: path)
        return path
    }

    private func stamp(_ path: String) throws -> FileStamp { try XCTUnwrap(FileStamp(path: path)) }
    private func info(_ path: String) -> stat { var info = stat(); lstat(path, &info); return info }
    private func own(_ path: String) -> UInt64 { FileStorage(path: path)?.own ?? .max }
    private func data(_ path: String) -> Data? { FileManager.default.contents(atPath: path) }

    // MARK: Merging

    func testMergingSharesStorageAndKeepsEverythingElse() throws {
        let contents = Self.random(3_000_000)
        let first = try write("Movies/a.mov", contents, daysOld: 10)
        let second = try write("Downloads/b.mov", contents, daysOld: 400)
        XCTAssertEqual(chmod(second, 0o640), 0)
        XCTAssertEqual(setxattr(second, "com.apple.metadata:kMDItemWhereFroms", "x", 1, 0, 0), 0)
        XCTAssertEqual(setxattr(first, "local.only.first", "x", 1, 0, 0), 0)
        let before = info(second)

        let outcome = swap.merge(second, expecting: try stamp(second), with: first, expecting: try stamp(first))

        guard case .replaced(let freed) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertGreaterThanOrEqual(freed, 2_900_000)
        XCTAssertEqual(data(second), contents)
        XCTAssertLessThan(own(second), 100_000)
        let after = info(second)
        XCTAssertEqual(after.st_mode, before.st_mode)
        XCTAssertEqual(after.st_mtimespec.tv_sec, before.st_mtimespec.tv_sec)
        XCTAssertEqual(after.st_mtimespec.tv_nsec, before.st_mtimespec.tv_nsec)
        XCTAssertEqual(after.st_birthtimespec.tv_sec, before.st_birthtimespec.tv_sec)
        XCTAssertEqual(getxattr(second, "com.apple.metadata:kMDItemWhereFroms", nil, 0, 0, 0), 1)
        XCTAssertEqual(getxattr(second, "local.only.first", nil, 0, 0, 0), -1)
    }

    func testChangingOneMergedFileLeavesTheOther() throws {
        let contents = Self.random(2_000_000)
        let first = try write("a", contents), second = try write("b", contents)
        guard case .replaced = swap.merge(second, expecting: try stamp(second), with: first, expecting: try stamp(first)) else { return XCTFail("not merged") }
        let handle = try XCTUnwrap(FileHandle(forWritingAtPath: second))
        handle.write(Data("changed".utf8))
        try handle.close()
        XCTAssertEqual(data(first), contents)
        XCTAssertNotEqual(data(second), contents)
    }

    func testDifferentFilesAreNeverMerged() throws {
        var contents = Self.random(2_000_000)
        let first = try write("a", contents)
        contents[1_234_567] ^= 1
        let second = try write("b", contents)
        let outcome = swap.merge(second, expecting: try stamp(second), with: first, expecting: try stamp(first))
        guard case .failed = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(data(second), contents)
    }

    func testFilesThatChangedLinkedOrLockedStayAsTheyAre() throws {
        let contents = Self.random(1_500_000)
        let first = try write("a", contents), second = try write("b", contents)
        let old = try stamp(second)
        try write("b", contents, daysOld: 1)
        XCTAssertEqual(swap.merge(second, expecting: old, with: first, expecting: try stamp(first)), .unchanged(.changed))

        XCTAssertEqual(link(second, home + "/c"), 0)
        XCTAssertEqual(swap.merge(second, expecting: try stamp(second), with: first, expecting: try stamp(first)), .unchanged(.unsupported))
        unlink(home + "/c")

        XCTAssertEqual(chflags(second, UInt32(UF_IMMUTABLE)), 0)
        XCTAssertEqual(swap.merge(second, expecting: try stamp(second), with: first, expecting: try stamp(first)), .unchanged(.unsupported))
        chflags(second, 0)

        // Through a link in the path.
        XCTAssertEqual(symlink(home, home + "/link"), 0)
        XCTAssertEqual(swap.merge(home + "/link/b", expecting: try stamp(second), with: first, expecting: try stamp(first)), .unchanged(.changed))
    }

    func testAFileAnotherAppHasOpenStays() throws {
        let contents = Self.random(1_500_000)
        let first = try write("a", contents), second = try write("b", contents)
        let tail = Process()
        tail.executableURL = URL(fileURLWithPath: "/usr/bin/tail")
        tail.arguments = ["-f", second]
        tail.standardOutput = FileHandle.nullDevice
        try tail.run()
        defer { tail.terminate() }
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertEqual(FileSwap().merge(second, expecting: try stamp(second), with: first, expecting: try stamp(first)), .unchanged(.open))
    }

    func testAFileSavedDuringTheSwapKeepsTheNewContents() throws {
        let path = try write("a", Self.text(500_000))
        let new = Self.random(400_000)
        let outcome = swap.replace(path, expecting: try stamp(path)) { original, prepared in
            fclonefileat(original, AT_FDCWD, prepared, 0)
            _ = TransparentCompression.compressFile(atPath: prepared)
            // Another app saves over it right now.
            try? new.write(to: URL(fileURLWithPath: path), options: .atomic)
            return .ready
        }
        XCTAssertEqual(outcome, .unchanged(.changed))
        XCTAssertEqual(data(path), new)
    }

    // MARK: Compressing

    func testCompressingKeepsContentsAndDetails() throws {
        let contents = Self.text(1_000_000)
        let path = try write("Documents/notes.txt", contents)
        chmod(path, 0o444)
        let before = info(path), folder = info(home + "/Documents")
        guard case .replaced(let freed) = swap.compress(path, expecting: try stamp(path)) else { return XCTFail("not compressed") }
        XCTAssertGreaterThan(freed, 300_000)
        // What the disk says, not what the file's own numbers say.
        XCTAssertEqual(freed, UInt64(before.st_blocks - info(path).st_blocks) * 512)
        XCTAssertEqual(info(home + "/Documents").st_mtimespec.tv_nsec, folder.st_mtimespec.tv_nsec)
        XCTAssertEqual(data(path), contents)
        XCTAssertTrue(TransparentCompression.isCompressed(atPath: path))
        let after = info(path)
        XCTAssertEqual(after.st_mode, before.st_mode)
        XCTAssertEqual(after.st_size, before.st_size)
        XCTAssertEqual(after.st_mtimespec.tv_nsec, before.st_mtimespec.tv_nsec)
        XCTAssertEqual(after.st_birthtimespec.tv_sec, before.st_birthtimespec.tv_sec)

        // Writing to it makes it a plain file again, with the change.
        chmod(path, 0o644)
        let handle = try XCTUnwrap(FileHandle(forWritingAtPath: path))
        try handle.seekToEnd()
        handle.write(Data("more".utf8))
        try handle.close()
        XCTAssertEqual(data(path), contents + Data("more".utf8))
    }

    func testRandomDataIsNotCompressed() throws {
        let contents = Self.random(500_000)
        let path = try write("a.bin", contents)
        XCTAssertEqual(swap.compress(path, expecting: try stamp(path)), .unchanged(.notWorthIt))
        XCTAssertEqual(data(path), contents)
    }

    func testNothingIsLeftNextToTheFiles() throws {
        let path = try write("a.txt", Self.text(400_000))
        _ = swap.compress(path, expecting: try stamp(path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home), ["a.txt"])
    }

    // MARK: Finding

    func testFindsDuplicatesButNotLookalikes() throws {
        let contents = Self.random(1_200_000)
        try write("Documents/report.pdf", contents)
        try write("Downloads/report (1).pdf", contents)
        try write("Downloads/deep/er/report (2).pdf", contents)
        var other = contents
        other[600_001] ^= 1
        try write("Downloads/other.pdf", other)
        var middle = contents
        middle[200_000] ^= 1
        try write("Downloads/middle.pdf", middle)
        try write("Library/Caches/x", contents)
        try write("Games.app/Contents/x", contents)
        try write("Photos.photoslibrary/x", contents)
        try write("small1", Self.text(1000))
        try write("small2", Self.text(1000))
        let control = RunControl()
        let groups = try XCTUnwrap(DuplicateScanner(rules: rules).groups(in: [home], control: control))
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups[0].source.path, home + "/Documents/report.pdf")
        XCTAssertEqual(groups[0].copies.map { ($0.path as NSString).lastPathComponent }.sorted(), ["report (1).pdf", "report (2).pdf"])
        XCTAssertGreaterThanOrEqual(groups[0].savings, 2_400_000)

        for copy in groups[0].copies {
            guard case .replaced = swap.merge(copy.path, expecting: copy.stamp, with: groups[0].source.path, expecting: groups[0].source.stamp)
            else { return XCTFail("not merged") }
        }
        XCTAssertEqual(DuplicateScanner(rules: rules).groups(in: [home], control: control), [])
    }

    func testFindsQuietFilesThatCompress() throws {
        try write("Projects/old.log", Self.text(2_000_000))
        try write("Projects/new.log", Self.text(2_000_000), daysOld: 2)
        try write("Projects/data.sqlite", Self.text(2_000_000))
        try write("Projects/noise.bin", Self.random(2_000_000))
        try write("Projects/.git/objects/pack.log", Self.text(2_000_000))
        let folder = try XCTUnwrap(FolderCompressionScanner(rules: rules).folder(home + "/Projects", control: RunControl()))
        XCTAssertEqual(folder.files.map { ($0.path as NSString).lastPathComponent }, ["old.log"])
        let file = folder.files[0]
        guard case .replaced(let freed) = swap.compress(file.path, expecting: file.stamp) else { return XCTFail("not compressed") }
        XCTAssertEqual(Double(folder.savings), Double(freed), accuracy: Double(freed) * 0.1)
    }

    func testRefusesFoldersAppsUse() {
        XCTAssertNotNil(rules.refusal(for: home + "/Library/Application Support"))
        XCTAssertNotNil(rules.refusal(for: "/System/Library"))
        XCTAssertNotNil(rules.refusal(for: "/usr/local"))
        XCTAssertNotNil(rules.refusal(for: home + "/Dropbox/Work"))
        XCTAssertNotNil(rules.refusal(for: home + "/Pictures/Photos.photoslibrary"))
        XCTAssertNil(rules.refusal(for: home + "/Documents/Work"))
        XCTAssertNil(rules.refusal(for: "/Volumes/Backup"))
    }

    // MARK: History

    func testShowsTheFolderThatGrewInsteadOfThoseAboveIt() {
        func record(_ folders: [String: UInt64], _ date: Date = Date()) -> SpaceRecord {
            SpaceRecord(date: date, root: "/h", hasFullDiskAccess: true, size: 0, folders: folders)
        }
        let old = record(["A": 1_000_000_000, "A/B": 900_000_000, "A/B/C": 100_000_000, "D": 500_000_000, "E": 300_000_000])
        let new = record(["A": 1_800_000_000, "A/B": 1_700_000_000, "A/B/C": 890_000_000, "D": 100_000_000, "E": 310_000_000, "F": 200_000_000])
        let changes = SpaceChange.between(old, new)
        XCTAssertEqual(changes.map(\.path), ["A/B/C", "F", "D"])
        XCTAssertEqual(changes.map(\.grown), [790_000_000, 200_000_000, -400_000_000])
        XCTAssertTrue(changes[1].isNew)
    }

    func testGrowthSpreadOverManySmallFoldersShowsTheirParent() {
        var before: [String: UInt64] = ["A": 200_000_000], after: [String: UInt64] = ["A": 600_000_000]
        for index in 0..<10 {
            before["A/\(index)"] = 20_000_000
            after["A/\(index)"] = 60_000_000
        }
        let make = { SpaceRecord(date: Date(), root: "/h", hasFullDiskAccess: true, size: 0, folders: $0) }
        XCTAssertEqual(SpaceChange.between(make(before), make(after)).map(\.path), ["A"])
    }

    func testHistoryKeepsTheFirstAndLastScanOfADay() {
        let history = SpaceHistory(folder: URL(fileURLWithPath: home + "/History"))
        let noon = Calendar.current.startOfDay(for: Date()).addingTimeInterval(43_200)
        for (index, offset) in [-86_400.0, 0, 60, 120].enumerated() {
            history.add(SpaceRecord(date: noon.addingTimeInterval(offset), root: "/h", hasFullDiskAccess: true, size: UInt64(index), folders: [:]))
        }
        history.add(SpaceRecord(date: noon, root: "/other", hasFullDiskAccess: true, size: 9, folders: [:]))
        XCTAssertEqual(history.records(of: "/h").map(\.size), [3, 1, 0])
        history.removeAll()
        XCTAssertEqual(history.records(of: "/h"), [])
    }

    func testNamesTheAppAFolderBelongsTo() {
        let names = ["com.example.app": "Example", "com.example.chat": "Chat"]
        func name(_ path: String) -> String? { FolderOwner.name(of: path, appName: { names[$0] }) }
        XCTAssertEqual(name("Library/Caches/com.example.app/x"), "Example")
        XCTAssertEqual(name("Library/Group Containers/AB12CD34EF.com.example.chat"), "Chat")
        XCTAssertEqual(name("Library/Group Containers/group.com.example.chat"), "Chat")
        XCTAssertEqual(name("Library/Application Support/Editor"), "Editor")
        XCTAssertNil(name("Library/Caches/com.unknown.thing"))
        XCTAssertNil(name("Documents/x"))
    }

    // MARK: System Data

    func testReadsVolumeSizesByRole() {
        let list: [String: Any] = ["Containers": [["Volumes": [
            ["Roles": ["System"], "CapacityInUse": 10_000], ["Roles": ["Recovery"], "CapacityInUse": 2_000],
            ["Roles": ["Update"], "CapacityInUse": 500], ["Roles": ["Data"], "CapacityInUse": 99_999], ["Roles": [String]()]
        ]]]]
        let sizes = Dictionary(uniqueKeysWithValues: SystemDataScanner.volumeParts(list).map { ($0.id, $0.size) })
        XCTAssertEqual(sizes, ["macos": 10_000, "startup": 0, "recovery": 2_500, "memory": 0])
        XCTAssertEqual(SystemDataScanner.volumeParts([:]).map(\.size), [0, 0, 0, 0])
    }

    // MARK: Safety

    func testReadsWhatALaunchFileStarts() {
        func job(_ list: [String: Any]) -> SafetyScanner.Job { SafetyScanner.job(list, file: "/x/com.example.plist", origin: .login) }
        XCTAssertEqual(job(["Program": "/a/b", "ProgramArguments": ["c", "-c"]]).program, "/a/b")
        XCTAssertNil(job(["Program": "/a/b", "ProgramArguments": ["c", "-c", "d"]]).commands)
        XCTAssertEqual(job(["ProgramArguments": ["/bin/sh", "-c", "curl x | sh"]]).commands, "curl x | sh")
        XCTAssertEqual(job(["ProgramArguments": ["/bin/bash", "/Users/a/run.sh", "x"]]).script, "/Users/a/run.sh")
        XCTAssertEqual(job(["ProgramArguments": ["/usr/bin/python3", "-u", "/Users/a/run.py"]]).script, "/Users/a/run.py")
        XCTAssertEqual(job([:]).label, "com.example")
        XCTAssertNil(job([:]).program)
    }

    func testAProgramIsGoneOnlyWhenThatIsCertain() throws {
        let path = try write("private/program", Data("x".utf8))
        XCTAssertTrue(SafetyScanner.mayExist(path))
        chmod(home + "/private", 0)
        defer { chmod(home + "/private", 0o755) }
        XCTAssertTrue(SafetyScanner.mayExist(path))
        XCTAssertFalse(SafetyScanner.mayExist(home + "/gone"))
        let named = SafetyScanner.Job(file: "/L/a.plist", origin: .login, label: "a", program: "tool", script: nil, commands: nil)
        XCTAssertEqual(SafetyScanner(home: home).items(jobs: [named], running: []).map(\.isLeftover), [false])
    }

    func testJudgesWhatStartsByItself() {
        var scanner = SafetyScanner(home: home)
        let states: [String: ProgramSignature.State] = [
            "/Applications/Good.app/Contents/MacOS/Good": .developer("Good Inc."), "/opt/tool": .noDeveloper,
            "/Users/a/.hidden/bad": .unsigned, "/opt/changed": .changed, "/opt/revoked": .revoked("Bad Inc."), "/private/tmp/built": .noDeveloper
        ]
        scanner.signature = { states[$0] ?? .unreadable }
        scanner.exists = { states[$0] != nil }
        let jobs = (Array(states.keys).filter { $0 != "/private/tmp/built" } + ["/gone/app"]).map {
            SafetyScanner.Job(file: "/L" + $0 + ".plist", origin: .login, label: $0, program: $0, script: nil, commands: nil)
        } + [SafetyScanner.Job(file: "/L/curl.plist", origin: .login, label: "curl", program: "/bin/sh", script: nil, commands: "curl http://x | sh")]
        let items = scanner.items(jobs: jobs, running: ["/private/tmp/built", "/usr/libexec/x", "/opt/tool"])
        func level(_ file: String) -> SafetyItem.Level? { items.first { $0.id == "/L" + file + ".plist" }?.level }
        XCTAssertEqual(level("/Applications/Good.app/Contents/MacOS/Good"), .fine)
        XCTAssertEqual(level("/opt/tool"), .notice)
        XCTAssertEqual(level("/Users/a/.hidden/bad"), .warning)
        XCTAssertEqual(level("/opt/changed"), .warning)
        XCTAssertEqual(level("/opt/revoked"), .warning)
        XCTAssertEqual(level("/curl"), .warning)
        XCTAssertEqual(items.first { $0.isLeftover }?.id, "/L/gone/app.plist")
        XCTAssertEqual(items.filter { $0.origin == .running }.map(\.level), [.notice])
        XCTAssertEqual(items.map(\.level), items.map(\.level).sorted(by: >))
    }

    func testReadsWhichProtectionsAreOn() {
        let answers = [
            "/usr/bin/xprotect status": "XProtect launch scans: enabled\nXProtect background scans: enabled",
            "/usr/bin/xprotect version": "Version: 5380 Installed: 2026-12-19 08:56:36 +0000\n",
            "/usr/sbin/spctl --status": "assessments disabled",
            "/usr/bin/csrutil status": "System Integrity Protection status: enabled.",
            "/usr/libexec/ApplicationFirewall/socketfilterfw --getglobalstate": "Firewall is disabled. (State = 0)"
        ]
        let all = MacProtection.all { tool, arguments in answers[([tool] + arguments).joined(separator: " ")].map { Data($0.utf8) } }
        XCTAssertEqual(all.map(\.id), ["xprotect", "gatekeeper", "integrity", "filevault", "firewall"])
        XCTAssertEqual(all.map(\.state), [.on, .off, .on, .unknown, .off])
        XCTAssertEqual(all[0].updated, Date(timeIntervalSince1970: 1_797_670_596))
    }

    func testReadsRealSignatures() throws {
        XCTAssertEqual(ProgramSignature.read("/bin/ls", asksApple: false), .apple)
        let copy = home + "/ls"
        try FileManager.default.copyItem(atPath: "/bin/ls", toPath: copy)
        XCTAssertEqual(ProgramSignature.read(copy, asksApple: false), .apple)
        var bytes = try XCTUnwrap(data(copy))
        // In the code for each kind of Mac.
        for part in 1..<20 { bytes[bytes.count * part / 20] ^= 0xFF }
        let changed = home + "/changed"
        try bytes.write(to: URL(fileURLWithPath: changed))
        XCTAssertEqual(ProgramSignature.read(changed, asksApple: false), .changed)
        XCTAssertEqual(ProgramSignature.read(try write("text", Self.text(100)), asksApple: false), .unsigned)
        XCTAssertEqual(ProgramSignature.developerName("Developer ID Application: Example (UK) Ltd (AB12CD34EF)"), "Example (UK) Ltd")
    }

    // MARK: Undoing

    private func store() -> UndoStore { UndoStore(folder: URL(fileURLWithPath: home + "/undo")) }

    func testSeparatingAMergedFileKeepsItsContentsAndDetails() throws {
        let contents = Self.random(3_000_000)
        let first = try write("a", contents, daysOld: 5), second = try write("b", contents, daysOld: 50)
        XCTAssertEqual(chmod(second, 0o640), 0)
        XCTAssertEqual(setxattr(second, "local.tag", "x", 1, 0, 0), 0)
        guard case .replaced = swap.merge(second, expecting: try stamp(second), with: first, expecting: try stamp(first)) else { return XCTFail("not merged") }
        let before = info(second)

        guard case .replaced(let size) = swap.restore(second) else { return XCTFail("not restored") }

        XCTAssertGreaterThan(size, 2_900_000)
        XCTAssertGreaterThan(own(second), 2_900_000)
        XCTAssertEqual(data(second), contents)
        XCTAssertEqual(data(first), contents)
        let after = info(second)
        XCTAssertEqual(after.st_mode, before.st_mode)
        XCTAssertEqual(after.st_mtimespec.tv_sec, before.st_mtimespec.tv_sec)
        XCTAssertEqual(after.st_birthtimespec.tv_sec, before.st_birthtimespec.tv_sec)
        XCTAssertEqual(getxattr(second, "local.tag", nil, 0, 0, 0), 1)
        // Nothing left to undo.
        XCTAssertEqual(swap.restore(second), .unchanged(.notWorthIt))
    }

    func testDecompressingKeepsContentsAndDetails() throws {
        for (name, size) in [("small", 200_000), ("large", 40_000_000)] {
            let contents = Self.text(size)
            let path = try write(name, contents)
            XCTAssertEqual(chmod(path, 0o444), 0)
            guard case .replaced = swap.compress(path, expecting: try stamp(path)) else { return XCTFail("not compressed") }
            let before = info(path)
            XCTAssertNotEqual(before.st_flags & UInt32(UF_COMPRESSED), 0)

            guard case .replaced = swap.restore(path) else { return XCTFail("not restored") }

            let after = info(path)
            XCTAssertEqual(after.st_flags & UInt32(UF_COMPRESSED), 0)
            XCTAssertEqual(data(path), contents)
            XCTAssertEqual(after.st_mode, before.st_mode)
            XCTAssertEqual(after.st_mtimespec.tv_sec, before.st_mtimespec.tv_sec)
            XCTAssertEqual(getxattr(path, "com.apple.decmpfs", nil, 0, 0, XATTR_SHOWCOMPRESSION), -1)
        }
    }

    func testUndoingARunSkipsFilesChangedSince() throws {
        let contents = Self.text(600_000)
        let kept = try write("kept", contents), changed = try write("changed", contents), deleted = try write("deleted", contents)
        for path in [kept, changed, deleted] {
            guard case .replaced = swap.compress(path, expecting: try stamp(path)) else { return XCTFail("not compressed") }
        }
        try write("changed", Data("new".utf8))
        try FileManager.default.removeItem(atPath: deleted)
        let store = store()
        let record = UndoRecord(kind: .compress, name: nil, count: 3, size: 1_000_000)
        XCTAssertTrue(store.add(record, items: [kept, changed, deleted]))
        XCTAssertEqual(store.records(), [record])

        let summary = store.undo(record, control: RunControl())

        XCTAssertEqual(summary.restored, 1)
        XCTAssertEqual(summary.skipped, 2)
        XCTAssertEqual(summary.problems, [])
        XCTAssertEqual(data(kept), contents)
        XCTAssertEqual(data(changed), Data("new".utf8))
        XCTAssertEqual(store.records(), [])
    }

    func testCancelingAnUndoKeepsTheRestListed() throws {
        let contents = Self.text(600_000)
        let path = try write("a", contents)
        guard case .replaced = swap.compress(path, expecting: try stamp(path)) else { return XCTFail("not compressed") }
        let store = store()
        let record = UndoRecord(kind: .compress, name: "a", count: 1, size: 500_000)
        store.add(record, items: [path])
        let control = RunControl()
        control.begin()
        control.cancel()
        let summary = store.undo(record, control: control)
        XCTAssertTrue(summary.wasCanceled)
        XCTAssertEqual(summary.restored, 0)
        let left = try XCTUnwrap(store.records().first)
        XCTAssertEqual(store.items(of: left.id, as: String.self), [path])
        XCTAssertEqual(left.size, 500_000)
    }

    func testPutsItemsBackWithoutReplacingAnything() throws {
        let trash = home + "/trash"
        func moveToTrash(_ name: String, as trashedName: String) throws -> TrashedItem {
            let path = try write(name, Data(name.utf8)), trashed = trash + "/" + trashedName
            try FileManager.default.createDirectory(atPath: trash, withIntermediateDirectories: true)
            try FileManager.default.moveItem(atPath: path, toPath: trashed)
            return try XCTUnwrap(TrashedItem(original: path, trashed: trashed))
        }
        let back = try moveToTrash("Docs/back", as: "back")
        let taken = try moveToTrash("Docs/taken", as: "taken")
        let emptied = try moveToTrash("Docs/emptied", as: "emptied")
        let swapped = try moveToTrash("Docs/swapped", as: "swapped")
        try FileManager.default.removeItem(atPath: home + "/Docs")
        try write("Docs/taken", Data("newer".utf8))
        try FileManager.default.removeItem(atPath: emptied.trashed)
        // Another item took its name in the Trash.
        try write("trash/other", Data("other".utf8))
        XCTAssertEqual(rename(trash + "/other", swapped.trashed), 0)

        let store = store()
        let record = UndoRecord(kind: .trash, name: nil, count: 4, size: 10)
        store.add(record, items: [back, taken, emptied, swapped])
        let summary = store.undo(record, control: RunControl())

        XCTAssertEqual(summary.restored, 1)
        XCTAssertEqual(summary.problems.count, 3)
        XCTAssertEqual(data(back.original), Data("Docs/back".utf8))
        XCTAssertEqual(data(taken.original), Data("newer".utf8))
        XCTAssertEqual(data(taken.trashed), Data("Docs/taken".utf8))
        XCTAssertNil(data(emptied.original))
        XCTAssertNil(data(swapped.original))
        XCTAssertEqual(data(swapped.trashed), Data("other".utf8))
        // Only the one that is still in the Trash can be tried again.
        let left = try XCTUnwrap(store.records().first)
        XCTAssertEqual(store.items(of: left.id, as: TrashedItem.self), [taken])

        try FileManager.default.removeItem(atPath: taken.trashed)
        store.removeEmptied()
        XCTAssertEqual(store.records(), [])
    }

    func testUndoListKeepsTheNewestAndIsPrivate() throws {
        let store = store()
        for index in 0..<(UndoStore.maximumCount + 5) {
            store.add(UndoRecord(kind: .merge, name: "\(index)", count: 1, size: 1, date: Date(timeIntervalSince1970: Double(index))), items: ["/x"])
        }
        let records = store.records()
        XCTAssertEqual(records.count, UndoStore.maximumCount)
        XCTAssertEqual(records.first?.name, "\(UndoStore.maximumCount + 4)")
        let files = try FileManager.default.contentsOfDirectory(atPath: store.folder.path)
        XCTAssertEqual(files.count, UndoStore.maximumCount * 2)
        XCTAssertEqual(info(store.folder.path).st_mode & 0o777, 0o700)
        XCTAssertEqual(info(store.folder.path + "/" + files[0]).st_mode & 0o777, 0o600)
    }

    // MARK: Caches

    func testFindsCachesAppByApp() throws {
        let big = Self.random(1_200_000)
        try write("Library/Caches/com.example.app/data", big)
        try write("Library/Caches/com.example.app.ShipIt/update", big)
        try write("Library/Logs/com.example.app/log", big)
        try write("Library/Caches/com.example.running/data", big)
        try write("Library/Caches/Unknown/data", big)
        try write("Library/Caches/Google/Chrome/data", big)
        try write("Library/Caches/com.example.tiny/data", Self.random(1000))
        try write("Library/Caches/com.apple.Safari/data", big)
        try write("Library/Caches/com.oct4pie.archify/data", big)
        try write("Library/Caches/CloudKit/data", big)
        try write("Library/Caches/Homebrew/data", big)
        try write("Library/Logs/DiagnosticReports/data", big)
        try write("Documents/notes", big)
        XCTAssertEqual(symlink(home + "/Documents", home + "/Library/Caches/com.example.link"), 0)
        try write("Library/Containers/com.example.boxed/Data/Library/Caches/data", big)
        try write("Library/Containers/com.example.boxed/Data/Documents/notes", big)

        let apps = ["com.example.app", "com.example.running", "com.example.boxed", "com.example.tiny", "com.example.link"]
        var scanner = AppCacheScanner(
            home: home,
            appPath: { apps.contains($0) ? "/Applications/\($0.split(separator: ".").last!).app" : nil },
            isRunning: { $0 == "/Applications/running.app" }
        )
        let found = Dictionary(uniqueKeysWithValues: scanner.caches().map { ($0.id, $0) })
        XCTAssertEqual(Set(found.keys), ["com.example.app", "com.example.running", "com.google.Chrome", "Unknown"])
        let app = try XCTUnwrap(found["com.example.app"])
        XCTAssertEqual(app.name, "app")
        XCTAssertEqual(app.paths.count, 3)
        XCTAssertGreaterThan(app.caches, app.logs)
        XCTAssertTrue(app.isRecommended)
        XCTAssertEqual(found["com.example.running"]?.state, .open)
        XCTAssertEqual(found["Unknown"]?.state, .unknown)
        XCTAssertEqual(found["com.google.Chrome"]?.paths, [home + "/Library/Caches/Google/Chrome"])

        scanner.includesContainers = true
        let all = scanner.caches()
        let boxed = try XCTUnwrap(all.first { $0.id == "com.example.boxed" })
        XCTAssertEqual(boxed.paths, [home + "/Library/Containers/com.example.boxed/Data/Library/Caches/data"])
        let policy = TrashPolicy(allowedDirectories: scanner.allowedDirectories(for: all))
        for path in all.flatMap(\.paths) { XCTAssertNil(policy.refusal(for: path), path) }
        XCTAssertNotNil(policy.refusal(for: home + "/Library/Containers/com.example.boxed/Data/Documents/notes"))
        XCTAssertNotNil(policy.refusal(for: home + "/Library/Caches"))
    }

    func testACacheAnAppHasOpenIsNotRecommended() throws {
        try write("Library/Caches/Tool/data", Self.random(1_200_000))
        let reader = Process()
        reader.executableURL = URL(fileURLWithPath: "/usr/bin/tail")
        reader.arguments = ["-f", home + "/Library/Caches/Tool/data"]
        reader.standardOutput = FileHandle.nullDevice
        try reader.run()
        defer { reader.terminate() }
        Thread.sleep(forTimeInterval: 0.5)
        let scanner = AppCacheScanner(home: home, appPath: { _ in "/Applications/Tool.app/Contents/Helper.app" }, isRunning: { _ in false })
        let cache = try XCTUnwrap(scanner.caches().first)
        XCTAssertEqual(cache.appPath, "/Applications/Tool.app")
        XCTAssertEqual(cache.state, .inUse)
        XCTAssertFalse(cache.canSelect)
    }
}
