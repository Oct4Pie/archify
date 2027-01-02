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
        let previous = (ArchifySupport.folder, ArchifySupport.volumes, ArchifySupport.home)
        let support = folder.appendingPathExtension("support")
        addTeardownBlock {
            (ArchifySupport.folder, ArchifySupport.volumes, ArchifySupport.home) = previous
            try? FileManager.default.removeItem(at: support)
            try? FileManager.default.removeItem(at: folder)
        }
        home = try XCTUnwrap(TrashPolicy.realPath(folder.path))
        ArchifySupport.folder = support.resolvingSymlinksInPath()
        ArchifySupport.volumes = home + "/Volumes"
        ArchifySupport.home = home
        swap.lastResort = home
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
        let pair = DuplicateGroup(
            source: .init(path: first, stamp: try stamp(first), own: 0),
            copies: [.init(path: second, stamp: try stamp(second), own: 0)]
        )
        XCTAssertNotNil(try XCTUnwrap(KeepOnlyOne(pair, keeping: first)).reasonToStay(second))
        XCTAssertNotNil(try XCTUnwrap(KeepOnlyOne(pair, keeping: second)).reasonToStay(first))
    }

    func testAFolderThatStartsSyncingDuringPreparationStaysAsItWas() throws {
        let path = try write("Code/plain/a", Self.text(500_000))
        let before = try stamp(path)
        let recheck = ShrinkRecheck(rules)
        let swap = FileSwap(recheck: recheck)
        XCTAssertTrue(recheck.allows(path))
        let outcome = swap.replace(path, expecting: before) { original, prepared in
            fclonefileat(original, AT_FDCWD, prepared, 0)
            _ = TransparentCompression.compressFile(atPath: prepared)
            XCTAssertTrue(FileManager.default.createFile(atPath: home + "/Code/.stfolder", contents: Data()))
            return .ready
        }
        XCTAssertEqual(outcome, .unchanged(.changed))
        XCTAssertEqual(try stamp(path), before)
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

    /// An app that opened the file before the swap saves after it. The two
    /// kinds are a plain file and one the app only keeps mapped in memory.
    func testASaveThroughAnEarlierOpenIsKept() throws {
        let programs = [
            "f = open(sys.argv[1], 'r+b'); ready(); f.write(b'EDIT'); f.close()",
            """
            import ctypes
            c = ctypes.CDLL(None); c.mmap.restype = ctypes.c_void_p
            c.mmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_longlong]
            f = os.open(sys.argv[1], os.O_RDWR); m = c.mmap(None, 1500000, 3, 1, f, 0); os.close(f); ready(); ctypes.memmove(m, b'EDIT', 4)
            """
        ]
        let contents = Self.random(1_500_000)
        for (index, program) in programs.enumerated() {
            let first = try write("a\(index)", contents), second = try write("b\(index)", contents)
            let openFiles = OpenFiles(maximumAge: 60)
            let swap = FileSwap(openFiles: openFiles)
            // What is open was read before the app opened the file.
            XCTAssertFalse(openFiles.contains(try stamp(second)))
            let writer = Process(), input = Pipe(), output = Pipe()
            writer.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            writer.arguments = ["-B", "-c", "import os, sys\ndef ready():\n  print('ready', flush=True); sys.stdin.readline()\n" + program, second]
            writer.standardInput = input
            writer.standardOutput = output
            let old = try stamp(second)
            try writer.run()
            _ = output.fileHandleForReading.availableData

            let outcome = swap.merge(second, expecting: old, with: first, expecting: try stamp(first))

            XCTAssertEqual(outcome, .unchanged(.open))
            input.fileHandleForWriting.write(Data("\n".utf8))
            writer.waitUntilExit()
            XCTAssertEqual(writer.terminationStatus, 0)
            XCTAssertEqual(data(second)?.prefix(4), Data("EDIT".utf8))
            XCTAssertEqual(data(first), contents)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home).count, 4)
    }

    /// The app is done before Archify looks, so only the original shows it.
    func testAFinishedSaveToTheOriginalIsFound() throws {
        let contents = Self.random(1_500_000)
        let changes: [(Int32) -> Void] = [
            { file in _ = pwrite(file, "EDIT", 4, 0) },
            { file in _ = fsetxattr(file, "com.example.tag", "x", 1, 0, 0) },
        ]
        for (index, change) in changes.enumerated() {
            let first = try write("a\(index)", contents), second = try write("b\(index)", contents)
            let file = open(second, O_RDWR)
            defer { close(file) }
            let swap = FileSwap()
            swap.writers = {
                change(file)
                return []
            }
            XCTAssertEqual(swap.merge(second, expecting: try stamp(second), with: first, expecting: try stamp(first)), .unchanged(.changed))
            XCTAssertEqual(index == 0 ? data(second)?.prefix(4) : contents.prefix(4), index == 0 ? Data("EDIT".utf8) : contents.prefix(4))
            XCTAssertEqual(getxattr(second, "com.example.tag", nil, 0, 0, 0), index == 0 ? -1 : 1)
        }
    }

    func testATagAddedWhilePreparingIsKept() throws {
        let path = try write("a", Self.text(500_000))
        let outcome = swap.replace(path, expecting: try stamp(path)) { original, prepared in
            fclonefileat(original, AT_FDCWD, prepared, 0)
            _ = TransparentCompression.compressFile(atPath: prepared)
            setxattr(path, "com.example.tag", "x", 1, 0, 0)
            return .ready
        }
        XCTAssertEqual(outcome, .unchanged(.changed))
        XCTAssertEqual(getxattr(path, "com.example.tag", nil, 0, 0, 0), 1)
    }

    /// Both versions changed, or the original can't go back: neither is lost,
    /// and no other file is replaced.
    func testBothVersionsStayWhenTheOriginalCannotGoBack() throws {
        let contents = Self.random(1_500_000)
        try write("Recovered b", Data("someone's own".utf8))
        for isTaken in [true, false] {
            let first = try write("a", contents), second = try write("b", contents)
            let file = open(second, O_RDWR)
            defer { close(file) }
            let swap = FileSwap()
            let exchange = swap.exchange
            var count = 0
            swap.exchange = { count += 1; return count == 1 || isTaken ? exchange($0, $1, $2) : EIO }
            swap.writers = {
                pwrite(file, "EDIT", 4, 0)
                if isTaken { try? Data("newer".utf8).write(to: URL(fileURLWithPath: second)) }
                return []
            }
            guard case .kept(let message) = swap.merge(second, expecting: try stamp(second), with: first, expecting: try stamp(first))
            else { return XCTFail("lost a version") }
            let recovered = isTaken ? "Recovered 2 b" : "Recovered 3 b"
            XCTAssertTrue(message.contains(recovered), message)
            XCTAssertEqual(data(home + "/" + recovered)?.prefix(4), Data("EDIT".utf8))
            XCTAssertEqual(data(second), isTaken ? Data("newer".utf8) : contents)
            // Also after a restart, and until someone took care of it.
            let kept = try XCTUnwrap(KeptVersions().all().first)
            XCTAssertEqual(kept.original, second)
            XCTAssertEqual(kept.place, home + "/" + recovered)
        }
        XCTAssertEqual(data(home + "/Recovered b"), Data("someone's own".utf8))
    }

    func testAVersionWithNowhereToGoIsKeptAnyway() throws {
        // In the home folder, or when that fails too, where it is.
        try keepsAVersion(whenHomeIsUsable: true)
        try keepsAVersion(whenHomeIsUsable: false)
    }

    private func keepsAVersion(whenHomeIsUsable isUsable: Bool) throws {
        let contents = Self.random(1_500_000)
        let first = try write("a\(isUsable)", contents), second = try write("Folder/b\(isUsable)", contents)
        var kept: String?
        do {
            let file = open(second, O_RDWR)
            defer { close(file) }
            let swap = FileSwap()
            let rescue = home + "/Rescue"
            try FileManager.default.createDirectory(atPath: rescue, withIntermediateDirectories: true)
            swap.lastResort = isUsable ? rescue : rescue + "/missing"
            let exchange = swap.exchange
            swap.exchange = { [home] in
                guard kept == nil else { return EIO }
                kept = $0
                let result = exchange($0, $1, $2)
                chmod(home + "/Folder", 0o500)
                return result
            }
            swap.writers = { pwrite(file, "EDIT", 4, 0); return [] }
            let outcome = swap.merge(second, expecting: try stamp(second), with: first, expecting: try stamp(first))
            chmod(home + "/Folder", 0o755)
            guard case .kept(let message) = outcome else { return XCTFail("\(outcome)") }
            if isUsable {
                let name = try XCTUnwrap(try FileManager.default.contentsOfDirectory(atPath: rescue).first)
                XCTAssertTrue(message.contains(name), message)
                XCTAssertEqual(data(rescue + "/" + name)?.prefix(4), Data("EDIT".utf8))
                return
            }
            XCTAssertTrue(message.contains(try XCTUnwrap(kept)), message)
        }
        let path = try XCTUnwrap(kept)
        XCTAssertEqual(data(path)?.prefix(4), Data("EDIT".utf8))
        XCTAssertEqual(KeptVersions().all().first?.place, path)
        // The next time Archify opens, its folder works again. Nobody
        // changed the new file, so the saved version just goes back.
        FileSwap.recover(writers: { [] }, lastResort: home + "/missing")
        XCTAssertNil(data(path))
        XCTAssertEqual(data(second)?.prefix(4), Data("EDIT".utf8))
        XCTAssertEqual(KeptVersions().all().filter { $0.original == second }, [])
        XCTAssertEqual(try leftInWorkFolders(), [])
    }

    private func leftInWorkFolders() throws -> [String] {
        let folder = ArchifySupport.folder.appendingPathComponent("Changes")
        return (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
    }

    /// Archify stops right after the two traded places, before it looked at
    /// the original again.
    func testASaveBeforeArchifyStoppedIsFoundTheNextTime() throws {
        let contents = Self.random(1_500_000)
        for (index, isTaken) in [false, true].enumerated() {
            let first = try write("a\(index)", contents), second = try write("b\(index)", contents)
            let file = open(second, O_RDWR)
            let number = info(second).st_ino
            stopAfterTheExchange(second, first)
            // Saved by an app that had it open, then nothing has it open.
            XCTAssertEqual(pwrite(file, "EDIT", 4, 0), 4)
            close(file)
            XCTAssertEqual(data(second), contents)
            if isTaken { try Data("newer".utf8).write(to: URL(fileURLWithPath: second)) }

            FileSwap.recover(writers: { [] })

            if isTaken {
                XCTAssertEqual(data(second), Data("newer".utf8))
                XCTAssertEqual(data(home + "/Recovered b1")?.prefix(4), Data("EDIT".utf8))
                XCTAssertEqual(KeptVersions().all().map(\.original), [second])
            } else {
                XCTAssertEqual(data(second)?.prefix(4), Data("EDIT".utf8))
                XCTAssertEqual(info(second).st_ino, number)
                XCTAssertEqual(KeptVersions().all(), [])
            }
            XCTAssertEqual(try leftInWorkFolders(), [])
        }
    }

    func testRecoveryCanRetryWhenTheKeptVersionsListCannotBeSaved() throws {
        let contents = Self.random(1_500_000)
        let first = try write("source", contents), second = try write("original", contents)
        let file = open(second, O_RDWR)
        stopAfterTheExchange(second, first)
        XCTAssertEqual(pwrite(file, "EDIT", 4, 0), 4)
        close(file)
        try Data("new".utf8).write(to: URL(fileURLWithPath: second))
        let list = KeptVersions().file
        try FileManager.default.createDirectory(at: list, withIntermediateDirectories: false)
        FileSwap.recover(writers: { [] }, lastResort: home)
        try FileManager.default.removeItem(at: list)
        FileSwap.recover(writers: { [] }, lastResort: home)
        XCTAssertEqual(data(second), Data("new".utf8))
        let kept = try XCTUnwrap(KeptVersions().all().first)
        XCTAssertEqual(kept.original, second)
        XCTAssertEqual(data(kept.place)?.prefix(4), Data("EDIT".utf8))
        XCTAssertEqual(try leftInWorkFolders(), [])
    }

    func testAStopWithoutASaveLeavesTheNewFile() throws {
        let contents = Self.random(1_500_000)
        let first = try write("a", contents), second = try write("Folder/b", contents)
        stopAfterTheExchange(second, first)
        // An app still has the original open, so it goes back.
        let original = try waiting()
        FileSwap.recover(writers: { [OpenFiles.Identity(original)] })
        XCTAssertEqual(try stamp(second).file, original.file)
        XCTAssertEqual(try leftInWorkFolders(), [])

        stopAfterTheExchange(second, first)
        // Not allowed to look at its folder now.
        XCTAssertEqual(chmod(home + "/Folder", 0), 0)
        FileSwap.recover(writers: { [] })
        chmod(home + "/Folder", 0o755)
        XCTAssertEqual(try leftInWorkFolders().count, 1)

        FileSwap.recover(writers: { [] })
        XCTAssertEqual(data(second), contents)
        XCTAssertLessThan(own(second), 100_000)
        XCTAssertEqual(try leftInWorkFolders(), [])
        XCTAssertEqual(KeptVersions().all(), [])
    }

    func testAStopBeforeTheExchangeLeavesTheOriginal() throws {
        let contents = Self.random(1_500_000)
        let first = try write("a", contents), second = try write("b", contents)
        let old = try stamp(second)
        interrupt(second, first) { _, _, _ in EIO }
        XCTAssertEqual(try leftInWorkFolders().count, 1)
        FileSwap.recover(writers: { [] })
        XCTAssertEqual(try stamp(second), old)
        XCTAssertEqual(try leftInWorkFolders(), [])
        // A running Archify's own files are left alone.
        let place = try XCTUnwrap(SwapFolder.make(on: info(first).st_dev, for: home))
        try Data("new".utf8).write(to: URL(fileURLWithPath: place.path(UUID().uuidString)))
        FileSwap.recover(writers: { [] })
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: place.url.path).count, 2)
    }

    /// What the original is while it waits.
    private func waiting() throws -> FileStamp {
        let folder = ArchifySupport.folder.appendingPathComponent("Changes").path
        let name = try XCTUnwrap(try FileManager.default.subpathsOfDirectory(atPath: folder).first {
            UUID(uuidString: ($0 as NSString).lastPathComponent) != nil && $0.contains("/")
        })
        return try stamp(folder + "/" + name)
    }

    private func stopAfterTheExchange(_ path: String, _ source: String) {
        interrupt(path, source) { renameatx_np(AT_FDCWD, $0, $1, $2, UInt32(RENAME_SWAP)) }
    }

    /// Leaves everything as it is when Archify stops there: a copy of its
    /// folder, which no running Archify holds.
    private func interrupt(_ path: String, _ source: String, exchange: @escaping (String, Int32, String) -> Int32) {
        let swap = FileSwap()
        let changes = ArchifySupport.folder.appendingPathComponent("Changes").path
        let copy = changes + "/" + UUID().uuidString
        swap.exchange = { prepared, folder, name in
            let result = exchange(prepared, folder, name)
            let place = (prepared as NSString).deletingLastPathComponent
            // Links, so it is the same file.
            mkdir(copy, 0o700)
            for name in (try? FileManager.default.contentsOfDirectory(atPath: place)) ?? [] {
                if name == "lock" { FileManager.default.createFile(atPath: copy + "/lock", contents: nil) } else { link(place + "/" + name, copy + "/" + name) }
            }
            return result == 0 ? 0 : EIO
        }
        swap.writers = { [] }
        _ = try? swap.merge(path, expecting: stamp(path), with: source, expecting: stamp(source))
    }


    func testABatchSettlesByItselfAndReportsEveryFile() throws {
        let contents = Self.text(300_000)
        let paths = try (0..<150).map { try write("batch/\($0).txt", contents) }
        let swap = FileSwap(), lock = NSLock()
        var looks = 0
        swap.writers = { looks += 1; return OpenFiles.writers() }
        var files: [ShrunkFile] = []
        for path in paths {
            swap.beginCompressing(path, expecting: try stamp(path)) { outcome, stamp in
                lock.lock()
                defer { lock.unlock() }
                guard case .replaced = outcome, let stamp, let file = ShrunkFile(path: path, stamp: stamp) else { return XCTFail("\(outcome)") }
                files.append(file)
            }
        }
        swap.settle()
        XCTAssertEqual(files.count, 150)
        XCTAssertLessThan(looks, 20)
        XCTAssertTrue(files.allSatisfy { if case .same = $0.state { return true } else { return false } })
        XCTAssertTrue(paths.allSatisfy { data($0) == contents && TransparentCompression.isCompressed(atPath: $0) })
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

    func testCompressingAndMergingKeepADownloadTagExactly() throws {
        let name = "com.apple.quarantine"
        let tag = Array("0381;68e1fa0a;Chrome;96CC46B1-A305-466E-96EA-15E6C50EB9E9".utf8)
        func tagOf(_ path: String) -> [UInt8] {
            var value = [UInt8](repeating: 0, count: 256)
            let count = getxattr(path, name, &value, value.count, 0, 0)
            return Array(value.prefix(max(0, count)))
        }
        let contents = Self.text(1_000_000)
        let compressed = try write("Documents/download.txt", contents)
        XCTAssertEqual(setxattr(compressed, name, tag, tag.count, 0, 0), 0)
        // Also for a file nobody may write to.
        chmod(compressed, 0o444)
        guard case .replaced = swap.compress(compressed, expecting: try stamp(compressed)) else { return XCTFail("not compressed") }
        XCTAssertEqual(tagOf(compressed), tag)
        XCTAssertEqual(info(compressed).st_mode & 0o777, 0o444)
        guard case .replaced = swap.restore(compressed, .compress) else { return XCTFail("not restored") }
        XCTAssertEqual(tagOf(compressed), tag)

        let source = try write("Documents/one.bin", contents)
        let merged = try write("Documents/two.bin", contents)
        XCTAssertEqual(setxattr(merged, name, tag, tag.count, 0, 0), 0)
        guard case .replaced = swap.merge(merged, expecting: try stamp(merged), with: source, expecting: try stamp(source)) else {
            return XCTFail("not merged")
        }
        XCTAssertEqual(tagOf(merged), tag)
    }

    // MARK: Keeping only one

    func testAGroupLosesFilesThatMovedOrChangedSinceTheScan() throws {
        let four = try group(["a", "b", "c", "d"], Data(repeating: 7, count: 8_192))
        XCTAssertEqual(DuplicateGroup.changedFiles(in: [four]), [])
        XCTAssertEqual(unlink(four.source.path), 0)
        try Data("edited".utf8).write(to: URL(fileURLWithPath: four.copies[0].path))
        let changed = DuplicateGroup.changedFiles(in: [four])
        XCTAssertEqual(changed, [four.source.path, four.copies[0].path])
        let left = try XCTUnwrap(four.without(changed))
        XCTAssertEqual(left.id, four.id)
        XCTAssertEqual(left.files, Array(four.copies[1...]))
        XCTAssertEqual(left.savings, four.copies[2].own)
        XCTAssertEqual(unlink(four.copies[1].path), 0)
        XCTAssertNil(four.without(DuplicateGroup.changedFiles(in: [four])))
    }

    private func group(_ names: [String], _ contents: Data) throws -> DuplicateGroup {
        let files = try names.map { name -> DuplicateGroup.File in
            let path = try write(name, contents)
            return DuplicateGroup.File(path: path, stamp: try stamp(path), own: UInt64(contents.count))
        }
        return DuplicateGroup(source: files[0], copies: Array(files.dropFirst()))
    }

    func testOnlyUnchangedCopiesOfTheKeptFileMayGo() throws {
        let contents = Self.random(300_000)
        let group = try group(["a", "b", "c", "d", "e"], contents)
        let keep = try XCTUnwrap(KeepOnlyOne(group, keeping: home + "/c"))
        XCTAssertEqual(keep.others.map(\.path), ["a", "b", "d", "e"].map { home + "/" + $0 })
        XCTAssertNil(keep.reasonToStay(home + "/a"))
        XCTAssertNil(keep.reasonToStay(home + "/a"))
        // Never the kept file, or one that wasn't listed.
        XCTAssertNotNil(keep.reasonToStay(home + "/c"))
        XCTAssertNotNil(keep.reasonToStay(home + "/f"))
        // Changed since the scan, before and after it was compared.
        try write("b", Self.random(300_000))
        XCTAssertEqual(keep.reasonToStay(home + "/b"), ReviewedItem.changedMessage)
        try write("a", Self.random(300_000))
        XCTAssertEqual(keep.reasonToStay(home + "/a"), ReviewedItem.changedMessage)
        // Without the kept file, everything stays.
        XCTAssertNil(keep.reasonToStay(home + "/d"))
        try FileManager.default.moveItem(atPath: home + "/c", toPath: home + "/moved")
        for name in ["d", "e"] { XCTAssertEqual(keep.reasonToStay(home + "/" + name), KeepOnlyOne.keptChangedMessage) }
        try FileManager.default.createSymbolicLink(atPath: home + "/c", withDestinationPath: home + "/e")
        XCTAssertEqual(keep.reasonToStay(home + "/e"), KeepOnlyOne.keptChangedMessage)
        XCTAssertNil(KeepOnlyOne(group, keeping: home + "/f"))
    }

    func testKeepChecksForANewProjectBeforeMoving() throws {
        let pair = try group(["one", "Code/two"], Data("first".utf8))
        let keep = try XCTUnwrap(KeepOnlyOne(pair, keeping: pair.source.path))
        let path = pair.copies[0].path
        XCTAssertNil(keep.reasonToStay(path))
        try write("Code/Package.swift", Data())
        XCTAssertNotNil(keep.reasonToStay(path))
        keep.reviewedWarnings[path] = KeepOnlyOne.projectWarning(home + "/Code")
        XCTAssertNil(keep.reasonToStay(path))
        try write("Code/.stfolder", Data())
        XCTAssertNotNil(keep.reasonToStay(path))
    }

    func testKeepChecksBytesAgainAfterAPause() throws {
        let pair = try group(["kept", "other"], Data("first".utf8))
        let kept = pair.source.path, other = pair.copies[0].path
        let keep = try XCTUnwrap(KeepOnlyOne(pair, keeping: kept))
        XCTAssertNil(keep.reasonToStay(other))

        let before = info(kept)
        let descriptor = open(kept, O_WRONLY)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        defer { close(descriptor) }
        XCTAssertEqual(pwrite(descriptor, "later", 5, 0), 5)
        XCTAssertEqual(futimens(descriptor, [before.st_atimespec, before.st_mtimespec]), 0)
        XCTAssertEqual(try stamp(kept), pair.source.stamp)
        XCTAssertNotNil(keep.reasonToStay(other))
    }

    func testKeepLeavesFilesWithAResourceForkAlone() throws {
        for index in 0...1 {
            let pair = try group(["a-\(index)", "b-\(index)"], Data("same".utf8))
            let path = pair.files[index].path
            XCTAssertEqual(setxattr(path, "com.apple.ResourceFork", "extra", 5, 0, 0), 0)
            let files = try pair.files.map { DuplicateGroup.File(path: $0.path, stamp: try stamp($0.path), own: $0.own) }
            let current = DuplicateGroup(source: files[0], copies: [files[1]])
            let keep = try XCTUnwrap(KeepOnlyOne(current, keeping: current.source.path))
            XCTAssertNotNil(keep.reasonToStay(files[1].path))
        }
    }

    func testKeepsACopyThatGainedAnotherNameSinceTheScan() throws {
        let pair = try group(["first", "second"], Data("pair".utf8))
        let keep = try XCTUnwrap(KeepOnlyOne(pair, keeping: pair.source.path))
        let path = pair.copies[0].path
        XCTAssertEqual(link(path, home + "/another"), 0)
        XCTAssertNotNil(keep.reasonToStay(path))
    }

    func testKeepsTheOtherFileIfTheKeeperVanishesDuringTheMove() throws {
        final class MovingManager: FileManager {
            var trash = ""
            var kept = ""
            var fillsAgain = false
            override func trashItem(at url: URL, resultingItemURL result: AutoreleasingUnsafeMutablePointer<NSURL?>?) throws {
                try removeItem(atPath: kept)
                try moveItem(atPath: url.path, toPath: trash)
                if fillsAgain { try Data("new".utf8).write(to: url) }
                result?.pointee = NSURL(fileURLWithPath: trash)
            }
        }
        let pair = try group(["first", "second"], Data("only".utf8))
        let path = pair.copies[0].path
        let keep = try XCTUnwrap(KeepOnlyOne(pair, keeping: pair.source.path))
        let manager = MovingManager()
        manager.kept = pair.source.path
        manager.trash = home + "/simulated-trash"
        var mover = Trasher(policy: TrashPolicy(allowedDirectories: [home]), fileManager: manager)
        mover.reviewed = ReviewedItem.all([path])
        mover.keeping = keep
        XCTAssertNil(keep.reasonToStay(path))
        let result = mover.moveToTrash([path])[0]
        XCTAssertFalse(result.succeeded)
        XCTAssertNotNil(result.error)
        XCTAssertEqual(data(path), Data("only".utf8))

        let other = try group(["third", "fourth"], Data("last".utf8))
        manager.kept = other.source.path
        manager.fillsAgain = true
        let fourth = other.copies[0].path
        mover.reviewed = ReviewedItem.all([fourth])
        mover.keeping = try XCTUnwrap(KeepOnlyOne(other, keeping: manager.kept))
        let outcome = mover.moveToTrash([fourth])[0]
        XCTAssertEqual(data(fourth), Data("new".utf8))
        XCTAssertEqual(data(manager.trash), Data("last".utf8))
        XCTAssertEqual(outcome.trashedPath, manager.trash)
        XCTAssertNotNil(outcome.error)
    }

    func testSafetyCheckUsesTheJobItReadBeforeCheckingSignatures() throws {
        let plist = ["Program": "/Example/Tool", "Label": "org.example"]
        let contents = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
        let path = try write("job.plist", contents)
        let jobs = SafetyScanner.jobs(in: home, origin: .login)
        let scanner = SafetyScanner(signature: { _ in
            try? Data("new".utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
            return .unsigned
        }, exists: { _ in true })
        let items = scanner.items(jobs: jobs, running: [])
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(data(path), Data("new".utf8))
        XCTAssertFalse(try XCTUnwrap(items.first?.reviewed).matches(path))
    }

    func testCloudChangeInAnAncestorDuringTheSameBatch() throws {
        let file = try write("Work/Docs/file", Data())
        var rules = self.rules
        var synced = false
        rules.isInCloud = { synced && $0 == self.home + "/Work" }
        let check = ShrinkRecheck(rules)
        XCTAssertTrue(check.allows(file))
        synced = true
        XCTAssertFalse(check.allows(file))
    }

    func testCloudStatusIsCheckedEvenWhenDirectoryDatesStayTheSame() throws {
        let path = try write("Cloud/file", Data("data".utf8))
        var status = false
        var rules = self.rules
        rules.isInCloud = { _ in status }
        let check = ShrinkRecheck(rules, maximumAge: 0)
        XCTAssertTrue(check.allows(path))
        status = true
        XCTAssertFalse(check.allows(path))
    }

    func testFilesThatOnlyLookIdenticalOrAreOneFileStay() throws {
        let contents = Self.random(300_000)
        let kept = try write("a", contents)
        var other = contents
        other[150_000] ^= 1
        let different = try write("b", other)
        try FileManager.default.linkItem(atPath: kept, toPath: home + "/link")
        let files = try [kept, different, home + "/link"].map { DuplicateGroup.File(path: $0, stamp: try stamp($0), own: 1) }
        let keep = try XCTUnwrap(KeepOnlyOne(DuplicateGroup(source: files[0], copies: Array(files.dropFirst())), keeping: kept))
        XCTAssertNotNil(keep.reasonToStay(different))
        XCTAssertNotNil(keep.reasonToStay(home + "/link"))
    }

    func testAGroupKeepsItsPlaceWhenItsSourceGoes() throws {
        let group = try group(["a", "b", "c"], Self.random(20_000))
        let kept = group.copies[1]
        XCTAssertNil(group.removing([home + "/a", home + "/b"], keeping: kept))
        let left = try XCTUnwrap(group.removing([home + "/a"], keeping: kept))
        XCTAssertEqual(left.id, group.id)
        XCTAssertEqual(left.source, kept)
        XCTAssertEqual(left.copies, [group.copies[0]])
        // What someone wrongly says moved can't take the kept file along.
        XCTAssertEqual(group.removing([kept.path], keeping: kept)?.files.count, 3)
    }

    func testFindsTheProjectAFileIsIn() throws {
        try write("Sites/shop/package.json", Data("{}".utf8))
        try write("Sites/shop/packages/ui/package.json", Data("{}".utf8))
        let image = try write("Sites/shop/packages/ui/images/a.png", Self.random(10))
        let photo = try write("Pictures/a.png", Self.random(10))
        try write("package.json", Data("{}".utf8))
        var known: [String: Bool] = [:]
        XCTAssertEqual(KeepOnlyOne.project(of: image, home: home, known: &known), home + "/Sites/shop")
        XCTAssertNil(KeepOnlyOne.project(of: photo, home: home, known: &known))
        XCTAssertNil(KeepOnlyOne.project(of: home + "/package.json", home: home, known: &known))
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
        // The same folders a scan doesn't look into.
        for path in ["/.Trash", "/Applications", "/Code/.git", "/Code/Dropbox (Work)/x"] { XCTAssertNotNil(rules.refusal(for: home + path), path) }
        XCTAssertNotNil(rules.refusal(for: "/Users/SharedElsewhere"))
        XCTAssertNil(rules.refusal(for: "/Users/Shared/Work"))
        XCTAssertNil(rules.refusal(for: home + "/Documents/Work"))
        XCTAssertNil(rules.refusal(for: "/Volumes/Backup"))
        // Wherever a synced folder is, not only at the top of the home folder.
        for path in ["/Nextcloud", "/Code/Nextcloud/Notes", "/Code/MEGA"] {
            XCTAssertNotNil(rules.refusal(for: home + path), path)
            XCTAssertFalse(rules.opens((path as NSString).lastPathComponent == "Notes" ? "Nextcloud" : (path as NSString).lastPathComponent, in: home + "/Code"), path)
        }
        XCTAssertNil(rules.refusal(for: home + "/Code/Box"))
        XCTAssertNotNil(rules.refusal(for: home + "/Box"))
    }

    func testLeavesFoldersAServiceSyncsUnderAnyName() throws {
        try write("Code/plain/a.log", Self.text(20_000))
        try write("Code/work/deep/b.log", Self.text(20_000))
        try write("Code/work/c.log", Self.text(20_000))
        let file = home + "/Code/work/deep/b.log"
        XCTAssertTrue(ShrinkRecheck(rules).allows(file))
        try write("Code/work/.sync_1a2b.db", Data())
        // Services keep their settings in the home folder itself.
        try write(".dropbox/info.json", Data())

        var found: [String] = []
        let lock = NSLock()
        FileWalk.run([home + "/Code"], opens: rules.opens, marksSync: rules.marksSync) { folder, entry, _ in
            lock.lock()
            found.append(folder + "/" + entry.name)
            lock.unlock()
        }
        XCTAssertEqual(found, [home + "/Code/plain/a.log"])
        XCTAssertNotNil(rules.refusal(for: home + "/Code/work/deep"))
        XCTAssertNil(rules.refusal(for: home + "/Code/plain"))
        // It started to sync after the scan, or halfway through a run.
        let recheck = ShrinkRecheck(rules), quiet = home + "/Code/plain/a.log"
        XCTAssertTrue(recheck.allows(quiet))
        try write("Code/plain/.stfolder", Data())
        XCTAssertFalse(recheck.allows(quiet))
        try FileManager.default.removeItem(atPath: home + "/Code/plain/.stfolder")
        XCTAssertTrue(recheck.allows(quiet))
        XCTAssertFalse(ShrinkRecheck(rules).allows(file))
        XCTAssertTrue(ShrinkRecheck(rules).allows(home + "/Code/plain/a.log"))
    }

    func testSaysWhatItCouldNotReadEvenWhenThereIsNothingToGain() throws {
        try write("Notes/in/a.txt", Data("short".utf8))
        XCTAssertEqual(chmod(home + "/Notes/in", 0), 0)
        defer { chmod(home + "/Notes/in", 0o700) }
        var unread: [String] = []
        let found = FolderCompressionScanner(rules: rules).folders([home + "/Notes"], control: RunControl(), unread: { unread = $0 })
        XCTAssertEqual(found, [])
        XCTAssertEqual(unread, [home + "/Notes/in"])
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

    func testGrowthIsShownThoughSomethingElseWentAway() {
        func between(_ old: [String: UInt64], _ new: [String: UInt64]) -> [String: Int64] {
            func record(_ folders: [String: UInt64]) -> SpaceRecord {
                SpaceRecord(date: Date(), root: "/h", hasFullDiskAccess: true, size: 0, folders: folders)
            }
            return Dictionary(uniqueKeysWithValues: SpaceChange.between(record(old), record(new)).map { ($0.path, $0.grown) })
        }
        let mb: UInt64 = 1_000_000
        XCTAssertEqual(between(["A": 200 * mb, "A/B": 50 * mb], ["A": 200 * mb, "A/B": 150 * mb]), ["A/B": 100_000_000])
        XCTAssertEqual(
            between(["A": 900 * mb, "A/B": 50 * mb], ["A": 460 * mb, "A/B": 110 * mb]), ["A": -440_000_000, "A/B": 60_000_000]
        )
        XCTAssertEqual(
            between(["A": 500 * mb, "A/B": 100 * mb, "A/C": 200 * mb], ["A": 560 * mb, "A/B": 200 * mb, "A/C": 100 * mb]),
            ["A": 60_000_000, "A/B": 100_000_000, "A/C": -100_000_000]
        )
    }

    func testAFolderOnlyOneScanCouldReadIsNotGrowth() {
        func record(_ folders: [String: UInt64], unread: Set<String> = [], volume: String? = "A") -> SpaceRecord {
            SpaceRecord(date: Date(), root: "/h", hasFullDiskAccess: true, size: 0, folders: folders, volume: volume, unread: unread)
        }
        let old = record(["Movies": 100_000_000, "Private": 10_000_000], unread: ["Private/Inner"])
        let new = record(["Movies": 300_000_000, "Private": 900_000_000, "Private/Inner": 890_000_000])

        XCTAssertEqual(SpaceChange.between(old, new).map(\.path), ["Movies"])
        XCTAssertTrue(new.isComparable(with: old))
        XCTAssertFalse(new.isComparable(with: record([:], volume: "B")))
        // Two unknown disks aren't the same one, and a scan that couldn't
        // read the folder itself says nothing about what shrank.
        XCTAssertFalse(record([:], volume: nil).isComparable(with: record([:], volume: nil)))
        XCTAssertFalse(new.isComparable(with: record([:], unread: [""])))
        XCTAssertEqual(SpaceChange.between(record(["x": 90_000_000]), record([:], unread: [""])), [])
    }

    func testAnUnreadableSiblingDoesNotHideGrowthInAReadableFolder() {
        let old = SpaceRecord(date: Date(), root: "/h", hasFullDiskAccess: true, size: 100_000_000,
                              folders: ["A": 100_000_000, "A/B": 100_000_000], volume: "A", unread: ["A/C"])
        let new = SpaceRecord(date: Date(), root: "/h", hasFullDiskAccess: true, size: 450_000_000,
                              folders: ["A": 450_000_000, "A/B": 200_000_000, "A/C": 40_000_000], volume: "A", unread: [])
        XCTAssertEqual(SpaceChange.between(old, new), [SpaceChange(path: "A/B", before: 100_000_000, now: 200_000_000)])
        XCTAssertEqual(SpaceChange.between(new, old), [SpaceChange(path: "A/B", before: 200_000_000, now: 100_000_000)])
    }

    func testForgettingOneFolderKeepsTheOthers() {
        let history = SpaceHistory(folder: URL(fileURLWithPath: home + "/Forget"))
        for root in ["/a", "/b"] {
            history.add(SpaceRecord(date: Date(), root: root, hasFullDiskAccess: true, size: 0, folders: [:]))
        }
        history.removeAll(of: "/a")
        XCTAssertEqual(history.records(of: "/a").count, 0)
        XCTAssertEqual(history.records(of: "/b").count, 1)
        history.removeAll()
        XCTAssertEqual(history.records(of: "/b").count, 0)
    }

    func testKeepsWhateverSomeoneSavesInTheNewFile() throws {
        for mode in ["date", "tag", "memory", "plain"] {
            let content = Data(repeating: 65, count: 1_500_000)
            let source = try write("source-\(mode)", content), path = try write("copy-\(mode)", content)
            let old = open(path, O_RDWR)
            let swap = FileSwap()
            var outcome: FileSwap.Outcome?
            swap.beginMerge(path, expecting: try stamp(path), with: source, expecting: try stamp(source)) { result, _ in outcome = result }
            let new = open(path, O_RDWR)
            var state = stat()
            fstat(new, &state)
            switch mode {
            case "tag":
                XCTAssertEqual(fsetxattr(new, "com.example.test", "tag", 3, 0, 0), 0)
                XCTAssertEqual(pwrite(old, "OLD!", 4, 0), 4)
            case "memory":
                let memory = try XCTUnwrap(mmap(nil, 1_500_000, PROT_READ | PROT_WRITE, MAP_SHARED, new, 0))
                memcpy(memory, "EDIT", 4)
                msync(memory, 1_500_000, MS_SYNC)
                munmap(memory, 1_500_000)
            default:
                XCTAssertEqual(pwrite(new, "EDIT", 4, 0), 4)
                if mode == "date" {
                    var dates = [state.st_atimespec, state.st_mtimespec]
                    futimens(new, &dates)
                }
            }
            close(old)
            close(new)
            swap.settle()

            if mode == "tag" {
                // Each version has something the other doesn't.
                guard case .kept(let message)? = outcome else { return XCTFail("\(String(describing: outcome))") }
                XCTAssertTrue(message.contains("Recovered copy-tag"), message)
                XCTAssertEqual(getxattr(path, "com.example.test", nil, 0, 0, 0), 3)
                XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: home + "/Recovered copy-tag")).prefix(4), Data("OLD!".utf8))
            } else {
                XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)).prefix(4), Data("EDIT".utf8), mode)
            }
        }
    }

    func testFilesWithHolesAreLeftAlone() throws {
        let path = try write("sparse", Data(repeating: 65, count: 1_500_000)), source = try write("sparse2", Data(repeating: 65, count: 1_500_000))
        XCTAssertEqual(truncate(path, 2_500_000), 0)
        XCTAssertEqual(truncate(source, 2_500_000), 0)
        XCTAssertEqual(FileSwap().compress(path, expecting: try stamp(path)), .unchanged(.unsupported))
        XCTAssertEqual(FileSwap().merge(path, expecting: try stamp(path), with: source, expecting: try stamp(source)), .unchanged(.unsupported))
    }

    func testWritesPathsTheWayPeopleDo() {
        XCTAssertEqual((SpaceKind.home + "/Documents/A").abbreviatedPath, "~/Documents/A")
        XCTAssertEqual(SpaceKind.home.abbreviatedPath, "Home")
        XCTAssertEqual((SpaceKind.home + "2/A").abbreviatedPath, SpaceKind.home + "2/A")
        XCTAssertEqual("/Library/LaunchDaemons".abbreviatedPath, "/Library/LaunchDaemons")
    }

    func testNamesFoldersThatCannotBeRead() throws {
        let walked = URL(fileURLWithPath: home + "/Walk")
        let locked = walked.appendingPathComponent("Locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        chmod(locked.path, 0)
        defer { chmod(locked.path, 0o755) }
        XCTAssertEqual(FileWalk.run([walked.path, home + "/Gone"], opens: { _, _ in true }) { _, _, _ in }, [home + "/Gone", locked.path])
        chmod(locked.path, 0o755)
        XCTAssertEqual(FileWalk.run([walked.path], opens: { _, _ in true }) { _, _, _ in }, [])
    }

    func testListsLaunchFilesItCannotRead() throws {
        let folder = home + "/Launch"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try Data("damaged".utf8).write(to: URL(fileURLWithPath: folder + "/com.example.broken.plist"))
        try PropertyListSerialization.data(
            fromPropertyList: ["Label": "limited", "UserName": "_www", "Program": "/usr/local/x"], format: .xml, options: 0
        ).write(to: URL(fileURLWithPath: folder + "/limited.plist"))

        let jobs = SafetyScanner.jobs(in: folder, origin: .startup).sorted { $0.label < $1.label }

        XCTAssertEqual(jobs.map(\.isUnread), [true, false])
        XCTAssertEqual(jobs.last?.origin, .limitedStartup)
        let item = SafetyScanner(signature: { _ in .apple }, exists: { _ in true }).items(jobs: [jobs[0]], running: [])
        XCTAssertEqual(item.first?.level, .notice)
    }

    func testMalwareProtectionIsOnOnlyWhenBothPartsAre() {
        let on = "XProtect launch scans: enabled\nXProtect background scans: enabled"
        XCTAssertEqual(MacProtection.malwareProtection(on), .on)
        XCTAssertEqual(MacProtection.malwareProtection(on.replacingOccurrences(of: "background scans: enabled", with: "background scans: disabled")), .off)
        XCTAssertEqual(MacProtection.malwareProtection("XProtect launch scans: enabled"), .unknown)
        XCTAssertEqual(MacProtection.malwareProtection(""), .unknown)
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
        // Unknown isn't zero.
        XCTAssertEqual(sizes, ["macos": 10_000, "recovery": 2_500])
        XCTAssertEqual(SystemDataScanner.volumeParts([:]), [])
        XCTAssertEqual(SystemDataScanner.volumeParts(["Containers": [["Volumes": [["Roles": ["System"]]]]]]), [])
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

    func testMissingStartupProgramMayBeOnADisconnectedDisk() throws {
        let job = SafetyScanner.job(["Program": "/Volumes/Example/Tool"], file: "/Example.plist", origin: .login)
        let scanner = SafetyScanner(exists: { _ in false })
        let item = try XCTUnwrap(scanner.items(jobs: [job], running: []).first)
        XCTAssertTrue(item.isLeftover)
        XCTAssertFalse(item.reason.contains("gone"))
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

    func testAFileIsListedBeforeItsOriginalGoes() throws {
        let contents = Self.random(1_500_000)
        let first = try write("a", contents), second = try write("b", contents)
        let original = try stamp(second)
        var listed: [FileSwap.Finished] = []
        swap.remember = { files in
            listed += files
            XCTAssertEqual(try? self.waiting(), original)
            return true
        }
        guard case .replaced(let freed) = swap.merge(second, expecting: original, with: first, expecting: try stamp(first)) else { return XCTFail("not merged") }
        XCTAssertEqual(listed.map(\.path), [second])
        XCTAssertEqual(listed.map(\.new), [try stamp(second)])
        XCTAssertEqual(listed.map(\.freed), [freed])
        // Taking it back isn't something to undo.
        guard case .replaced = swap.restore(second, .merge) else { return XCTFail("not restored") }
        XCTAssertEqual(listed.count, 1)
    }

    func testAFileThatCannotBeListedGoesBack() throws {
        let contents = Self.random(1_500_000), text = Self.text(1_500_000)
        let first = try write("a", contents), second = try write("b", contents), third = try write("c", text)
        let merged = try stamp(second), compressed = try stamp(third)
        swap.remember = { _ in false }
        XCTAssertEqual(swap.merge(second, expecting: merged, with: first, expecting: try stamp(first)), .failed(FileSwap.unlistedMessage))
        XCTAssertEqual(swap.compress(third, expecting: compressed), .failed(FileSwap.unlistedMessage))
        XCTAssertEqual(try stamp(second), merged)
        XCTAssertEqual(try stamp(third), compressed)
        XCTAssertEqual(data(second), contents)
        XCTAssertEqual(data(third), text)
        // Neither version waits anywhere.
        let changes = ArchifySupport.folder.appendingPathComponent("Changes").path
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: changes).filter { $0.contains("/") && !$0.hasSuffix("/lock") }, [])
        XCTAssertEqual(KeptVersions().all(), [])
    }

    func testAMergeCutShortBeforeItWasListedCanBeUndone() throws {
        let contents = Self.random(1_500_000)
        for isListed in [false, true] {
            let name = "\(isListed)"
            let first = try write("a" + name, contents), second = try write("b" + name, contents)
            let store = UndoStore(folder: URL(fileURLWithPath: home + "/undo" + name))
            stopAfterTheExchange(second, first)
            if isListed {
                let journal = UndoJournal(.merge, store: store)
                XCTAssertTrue(journal.add([try XCTUnwrap(ShrunkFile(path: second, stamp: try stamp(second)))], size: 1, name: "b"))
            }

            FileSwap.recover(writers: { [] }, undo: store)
            FileSwap.recover(writers: { [] }, undo: store)

            let record = try XCTUnwrap(store.records().first)
            XCTAssertEqual(store.records().count, 1)
            XCTAssertEqual(record.kind, .merge)
            XCTAssertEqual(record.count, 1)
            if !isListed { XCTAssertGreaterThan(record.size, 1_400_000) }
            XCTAssertLessThan(own(second), 100_000)
            XCTAssertEqual(store.undo(record, control: RunControl()).restored, 1)
            XCTAssertGreaterThan(own(second), 1_400_000)
            XCTAssertEqual(data(second), contents)
            XCTAssertEqual(store.records(), [])
        }
    }

    func testInterruptedMergeRetriesSavingUndoWhenSpaceReturns() throws {
        let contents = Self.random(1_500_000)
        let first = try write("a", contents), second = try write("b", contents)
        stopAfterTheExchange(second, first)
        let store = store()
        // Simulate a store that cannot accept an Undo record.
        try Data().write(to: store.folder)
        FileSwap.recover(writers: { [] }, undo: store)
        XCTAssertEqual(data(second), contents)
        try FileManager.default.removeItem(at: store.folder)
        FileSwap.recover(writers: { [] }, undo: store)
        FileSwap.recover(writers: { [] }, undo: store)
        let record = try XCTUnwrap(store.records().first)
        XCTAssertEqual(store.records().count, 1)
        XCTAssertEqual(store.undo(record, control: RunControl()).restored, 1)
        XCTAssertEqual(data(second), contents)
        XCTAssertEqual(try leftInWorkFolders(), [])
    }

    func testAFileThatCannotBeReadNowIsListedForUndoLater() throws {
        let locked = try write("locked/a", Self.random(20_000)), other = try write("b", Self.random(20_000)), gone = try write("c", Self.random(20_000))
        let finished = try [locked, other, gone].map {
            FileSwap.Finished(path: $0, new: try XCTUnwrap(FileStamp(path: $0)), kind: .merge, freed: 1)
        }
        try FileManager.default.removeItem(atPath: gone)
        let folder = home + "/locked", store = store()
        chmod(folder, 0)
        defer { chmod(folder, 0o755) }
        func paths() -> [String] { store.records().flatMap { store.items(of: $0.id, as: ShrunkFile.self) ?? [] }.map(\.path).sorted() }

        XCTAssertFalse(store.addUnlisted(finished))
        XCTAssertEqual(paths(), [other])
        chmod(folder, 0o755)
        XCTAssertTrue(store.addUnlisted(finished))
        XCTAssertEqual(paths(), [other, locked].sorted())
        // One that is gone doesn't hold up the rest.
        XCTAssertTrue(store.addUnlisted(finished))
        XCTAssertEqual(paths().count, 2)
    }

    func testRecoveryIgnoresOrdinaryFoldersNamedLikeTrash() throws {
        let store = store()
        for folder in [".Trashcan", ".Trash Backup", ".Trash/subfolder", ".Trashes/123/nested"] {
            let path = try write("before", Data("text".utf8))
            _ = try XCTUnwrap(PendingMove(path, size: 4, store: store))
            let destination = home + "/" + folder
            try FileManager.default.createDirectory(atPath: destination, withIntermediateDirectories: true)
            XCTAssertEqual(rename(path, destination + "/after"), 0)
            store.recoverMoves()
            XCTAssertEqual(store.records(), [])
        }
    }

    func testAMergeThatWasTakenBackIsNotListed() throws {
        let contents = Self.random(1_500_000)
        let first = try write("a", contents), second = try write("b", contents)
        stopAfterTheExchange(second, first)
        let original = try waiting()
        FileSwap.recover(writers: { [OpenFiles.Identity(original)] }, undo: store())
        XCTAssertEqual(try stamp(second).file, original.file)
        XCTAssertEqual(store().records(), [])
    }

    func testRecoveringOneMoveLeavesOtherNotesClosed() throws {
        let store = store()
        for name in ["first", "second"] {
            let path = try write(name, Data())
            _ = try XCTUnwrap(PendingMove(path, size: 0, store: store))
        }
        var notes = PendingMove.abandoned(in: store.folder).makeIterator()
        let one = try XCTUnwrap(notes.next())
        // A second reader can still open the note we haven't reached.
        let other = try XCTUnwrap(PendingMove.abandoned(in: store.folder).first { _ in true })
        XCTAssertNotEqual(one.original, other.original)
    }

    // MARK: Deleting from the Trash

    /// Writes a file straight into the made-up Trash, as if it was moved.
    private func trashed(_ name: String, _ contents: String = "x", size: UInt64 = 5) throws -> TrashedCopy {
        try XCTUnwrap(TrashedCopy(try XCTUnwrap(
            TrashedItem(original: home + "/Docs/" + name, trashed: write(".Trash/" + name, Data(contents.utf8)), size: size)
        )))
    }

    private func trashedFolder(_ name: String, size: UInt64 = 5) throws -> TrashedCopy {
        try XCTUnwrap(TrashedCopy(try XCTUnwrap(TrashedItem(original: home + "/Docs/" + name, trashed: home + "/.Trash/" + name, size: size))))
    }

    private func exists(_ path: String) -> Bool { var info = stat(); return lstat(path, &info) == 0 }

    func testDeletingFromTheTrashTakesOnlyWhatWasMoved() throws {
        let other = try write(".Trash/someone else's.txt", Data("mine".utf8))
        let outside = try write("Documents/keep/me.txt", Data("keep".utf8))
        let file = try trashed("cache.db")
        _ = try write(".Trash/cache/a/b.txt", Data("b".utf8))
        // Links go, and what they point to stays.
        XCTAssertEqual(symlink(home + "/Documents/keep", home + "/.Trash/cache/link"), 0)
        XCTAssertEqual(symlink(outside, home + "/.Trash/cache/a/file link"), 0)
        // As package managers leave their folders.
        XCTAssertEqual(chmod(home + "/.Trash/cache/a", 0o555), 0)
        let folder = try trashedFolder("cache")
        XCTAssertEqual(symlink(home + "/Documents/keep", home + "/.Trash/only a link"), 0)
        let link = try trashedFolder("only a link")
        let store = store()
        store.add(UndoRecord(kind: .trash, name: nil, count: 3, size: 15), items: [file, folder, link].map(\.item))

        var steps: [TrashWork] = []
        XCTAssertEqual(TrashDeletion.delete([file, folder, link], progress: { steps.append($0) }), TrashDeletion(deleted: 3, size: 15))
        // Every file and folder that went was counted, and links as themselves.
        let last = try XCTUnwrap(steps.last { $0.name == "cache" })
        XCTAssertEqual(last.fileCount, 5)
        XCTAssertEqual(last.files, 5)
        XCTAssertEqual(steps.compactMap(\.fraction), steps.compactMap(\.fraction).sorted())
        XCTAssertEqual(steps.last?.fraction, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home + "/.Trash"), ["someone else's.txt"])
        XCTAssertEqual(data(other), Data("mine".utf8))
        XCTAssertEqual(data(outside), Data("keep".utf8))
        store.removeEmptied()
        XCTAssertEqual(store.records(), [])
        // Once more changes nothing.
        XCTAssertEqual(TrashDeletion.delete([file, folder, link]), TrashDeletion(missing: 3))
    }

    func testDeletingFromTheTrashLeavesWhatIsNoLongerTheSame() throws {
        let swapped = try trashed("swapped"), changed = try trashed("changed"), putBack = try trashed("back"), renamed = try trashed("renamed")
        // Something else has its name now.
        XCTAssertEqual(rename(swapped.item.trashed, home + "/.Trash/old one"), 0)
        _ = try write(".Trash/swapped", Data("another file".utf8))
        _ = try write(".Trash/changed", Data("edited since".utf8))
        try FileManager.default.createDirectory(atPath: home + "/Docs", withIntermediateDirectories: true)
        XCTAssertNil(putBack.item.putBack())
        XCTAssertEqual(rename(renamed.item.trashed, home + "/.Trash/new name"), 0)

        let result = TrashDeletion.delete([swapped, changed, putBack, renamed])
        XCTAssertEqual(result.deleted, 0)
        XCTAssertEqual(result.size, 0)
        XCTAssertEqual(data(home + "/.Trash/swapped"), Data("another file".utf8))
        XCTAssertEqual(data(home + "/.Trash/changed"), Data("edited since".utf8))
        XCTAssertTrue(exists(home + "/Docs/back"))
        XCTAssertTrue(exists(home + "/.Trash/new name"))
        XCTAssertTrue(exists(home + "/.Trash/old one"))
    }

    func testDeletingFromTheTrashIsAllOrNothingForAnItem() throws {
        // A locked file deep inside keeps all that is around it.
        _ = try write(".Trash/locked/a.txt", Data("a".utf8))
        let inner = try write(".Trash/locked/z/locked.txt", Data("z".utf8))
        XCTAssertEqual(chflags(inner, UInt32(UF_IMMUTABLE)), 0)
        defer { chflags(inner, 0) }
        let locked = try trashedFolder("locked")
        _ = try write(".Trash/Open.app/Contents/MacOS/Open", Data("x".utf8))
        let open = try trashedFolder("Open.app")
        let fine = try trashed("fine")

        let result = TrashDeletion.delete([locked, open, fine], isRunning: { $0.hasSuffix(".app") })
        XCTAssertEqual(result.deleted, 1)
        XCTAssertEqual(result.problems.count, 2)
        XCTAssertTrue(result.problems[0].contains("locked"), result.problems[0])
        XCTAssertTrue(exists(home + "/.Trash/locked/a.txt"))
        XCTAssertTrue(exists(inner))
        XCTAssertTrue(exists(home + "/.Trash/Open.app/Contents/MacOS/Open"))
        XCTAssertFalse(exists(fine.item.trashed))
    }

    func testDeletingNeverLeavesTheTrash() throws {
        try FileManager.default.createDirectory(atPath: home + "/.Trash", withIntermediateDirectories: true)
        // Not in the Trash, in a folder inside it, and in a folder named like it.
        var copies: [TrashedCopy] = []
        for path in ["Documents/file", ".Trash/folder/file", "Other/.Trash/file"] {
            copies.append(try XCTUnwrap(TrashedCopy(try XCTUnwrap(TrashedItem(original: home + "/file", trashed: write(path, Data("x".utf8)))))))
        }
        let result = TrashDeletion.delete(copies)
        XCTAssertEqual(result.deleted, 0)
        XCTAssertEqual(result.problems.count, 3)
        for copy in copies { XCTAssertTrue(exists(copy.item.trashed)) }
    }

    func testAMoveCutShortBeforeItWasListedCanBeUndone() throws {
        let store = store(), trash = home + "/.Trash"
        try FileManager.default.createDirectory(atPath: trash, withIntermediateDirectories: true)
        func notes() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: store.folder.path)) ?? []).filter { $0.hasSuffix(".move") } }
        /// Leaves the note, as when Archify stops.
        func note(_ path: String) throws { _ = try XCTUnwrap(PendingMove(path, size: 7, store: store)) }

        let moved = try write("Folder/moved.txt", Data("moved".utf8))
        var running = PendingMove(moved, size: 7, store: store)
        XCTAssertNotNil(running)
        XCTAssertEqual(rename(moved, trash + "/moved 2.txt"), 0)
        // A running Archify lists it itself.
        store.recoverMoves()
        XCTAssertEqual(store.records(), [])
        running = nil
        // The folder it was in can be gone by then.
        try FileManager.default.removeItem(atPath: home + "/Folder")
        store.recoverMoves()
        store.recoverMoves()
        let record = try XCTUnwrap(store.records().first)
        XCTAssertEqual(store.records().count, 1)
        XCTAssertEqual(record.name, "moved.txt")
        XCTAssertEqual(record.size, 7)
        XCTAssertEqual(notes(), [])
        XCTAssertEqual(store.undo(record, control: RunControl()).restored, 1)
        XCTAssertEqual(data(moved), Data("moved".utf8))

        // On the list already, and stopped before the note went.
        try note(moved)
        XCTAssertEqual(rename(moved, trash + "/again"), 0)
        store.add(UndoRecord(kind: .trash, name: "moved.txt", count: 1, size: 7), items: [try XCTUnwrap(TrashedItem(original: moved, trashed: trash + "/again"))])
        store.recoverMoves()
        XCTAssertEqual(store.records().count, 1)
        XCTAssertEqual(notes(), [])

        // Never moved, moved by someone else, and emptied from the Trash.
        let stayed = try write("stayed", Data()), elsewhere = try write("elsewhere", Data()), emptied = try write("emptied", Data())
        for path in [stayed, elsewhere, emptied] { try note(path) }
        XCTAssertEqual(rename(elsewhere, home + "/new place"), 0)
        XCTAssertEqual(unlink(emptied), 0)
        FileManager.default.createFile(atPath: store.folder.path + "/cut off.move", contents: Data("{".utf8))
        store.recoverMoves()
        XCTAssertEqual(store.records().count, 1)
        XCTAssertEqual(notes(), [])
    }

    func testSeparatingAMergedFileKeepsItsContentsAndDetails() throws {
        let contents = Self.random(3_000_000)
        let first = try write("a", contents, daysOld: 5), second = try write("b", contents, daysOld: 50)
        XCTAssertEqual(chmod(second, 0o640), 0)
        XCTAssertEqual(setxattr(second, "local.tag", "x", 1, 0, 0), 0)
        guard case .replaced = swap.merge(second, expecting: try stamp(second), with: first, expecting: try stamp(first)) else { return XCTFail("not merged") }
        let before = info(second)

        guard case .replaced(let size) = swap.restore(second, .merge) else { return XCTFail("not restored") }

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
        XCTAssertEqual(swap.restore(second, .merge), .unchanged(.notWorthIt))
    }

    func testDecompressingKeepsContentsAndDetails() throws {
        for (name, size) in [("small", 200_000), ("large", 40_000_000)] {
            let contents = Self.text(size)
            let path = try write(name, contents)
            XCTAssertEqual(chmod(path, 0o444), 0)
            guard case .replaced = swap.compress(path, expecting: try stamp(path)) else { return XCTFail("not compressed") }
            let before = info(path)
            XCTAssertNotEqual(before.st_flags & UInt32(UF_COMPRESSED), 0)

            guard case .replaced = swap.restore(path, .compress) else { return XCTFail("not restored") }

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
        let files = try [kept, changed, deleted].map { try XCTUnwrap(ShrunkFile(path: $0, stamp: try stamp($0))) }
        try write("changed", Data("new".utf8))
        try FileManager.default.removeItem(atPath: deleted)
        let store = store()
        let record = UndoRecord(kind: .compress, name: nil, count: 3, size: 1_000_000)
        XCTAssertTrue(store.add(record, items: files))
        XCTAssertEqual(store.records(), [record])

        let summary = store.undo(record, control: RunControl())

        XCTAssertEqual(summary.restored, 1)
        XCTAssertEqual(summary.skipped, 2)
        XCTAssertEqual(summary.problems, [])
        XCTAssertEqual(data(kept), contents)
        XCTAssertEqual(data(changed), Data("new".utf8))
        XCTAssertEqual(store.records(), [])
    }

    func testUndoLeavesAnotherFileWithTheSameNameAlone() throws {
        let contents = Self.random(2_000_000)
        let first = try write("a", contents), second = try write("b", contents)
        guard case .replaced = swap.merge(second, expecting: try stamp(second), with: first, expecting: try stamp(first)) else { return XCTFail("not merged") }
        let file = try XCTUnwrap(ShrunkFile(path: second, stamp: try stamp(second)))
        try FileManager.default.moveItem(atPath: second, toPath: home + "/moved")
        // Same size and date, and compressed, but another file.
        try write("b", Self.text(2_000_000))
        guard case .replaced = swap.compress(second, expecting: try stamp(second)) else { return XCTFail("not compressed") }
        let other = try stamp(second)
        let store = store(), record = UndoRecord(kind: .merge, name: "b", count: 1, size: 2_000_000)
        store.add(record, items: [file])

        let summary = store.undo(record, control: RunControl())

        XCTAssertEqual(summary.restored, 0)
        XCTAssertEqual(summary.skipped, 1)
        XCTAssertEqual(try stamp(second), other)
        XCTAssertTrue(TransparentCompression.isCompressed(atPath: second))
    }

    func testUndoReportsARecordItCannotRemove() throws {
        let path = try write("a", Self.text(1_000))
        let file = try XCTUnwrap(ShrunkFile(path: path, stamp: try stamp(path)))
        let store = store(), record = UndoRecord(kind: .compress, name: "a", count: 1, size: 9)
        XCTAssertTrue(store.add(record, items: [file]))
        try write("a", Data("changed".utf8))
        XCTAssertEqual(chmod(store.folder.path, 0o500), 0)
        defer { chmod(store.folder.path, 0o700) }

        let summary = store.undo(record, control: RunControl())
        XCTAssertEqual(summary.skipped, 1)
        XCTAssertEqual(summary.problems.count, 1)
        XCTAssertEqual(store.records(), [record])
    }

    func testADamagedUndoListIsReportedAndKept() throws {
        let store = store()
        for kind in [UndoRecord.Kind.trash, .merge] {
            let record = UndoRecord(kind: kind, name: "x", count: 1, size: 9)
            // Nothing in it is an item of this kind.
            store.add(record, items: ["x"])
            let summary = store.undo(record, control: RunControl())
            XCTAssertEqual(summary.problems.count, 1)
            store.removeEmptied()
            XCTAssertEqual(store.records(), [record])
            store.remove(record.id)
        }
    }

    func testAnUndoListThatIsNotWholeIsNeverForgotten() throws {
        let store = store()
        let path = try write("b", Self.text(1000))
        let file = try XCTUnwrap(ShrunkFile(path: path, stamp: try stamp(path)))
        // It says two and has one, or none.
        for items in [[file], [ShrunkFile]()] {
            let record = UndoRecord(kind: .compress, name: nil, count: 2, size: 9)
            if items.isEmpty {
                let journal = UndoJournal(.compress, store: store)
                journal.add([file], size: 1, name: "b")
                journal.finish()
                let id = try XCTUnwrap(store.records().first).id
                let url = store.folder.appendingPathComponent(id.uuidString + ".undo")
                // The list is cut off, the total isn't.
                let whole = try Data(contentsOf: url)
                try whole.prefix(whole.count / 3).write(to: url)
                XCTAssertNil(store.items(of: id, as: ShrunkFile.self))
                store.remove(id)
                continue
            }
            store.add(record, items: items)
            let summary = store.undo(record, control: RunControl())
            XCTAssertEqual(summary.problems.count, 1)
            XCTAssertEqual(summary.restored, 0)
            XCTAssertEqual(store.records(), [record])
            store.remove(record.id)
        }
    }

    func testAJournalKeepsWhatWasDoneBeforeAnInterruption() throws {
        let store = store()
        let files = try ["a", "b", "c"].map { name -> ShrunkFile in
            let path = try write(name, Self.text(1000))
            return try XCTUnwrap(ShrunkFile(path: path, stamp: try stamp(path)))
        }
        var journal: UndoJournal? = UndoJournal(.compress, store: store)
        journal?.add([files[0], files[1]], size: 20, name: "a")
        // Still going on, so it isn't offered.
        XCTAssertEqual(store.records(), [])
        journal?.add([files[2]], size: 30, name: "c")
        // Archify stops here, in the middle of writing more.
        journal = nil
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: store.folder, includingPropertiesForKeys: nil).first)
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([200, 0, 0, 0, 9, 0, 0, 0, 1, 2]))
        try handle.close()

        let record = try XCTUnwrap(store.records().first)
        XCTAssertTrue(record.wasInterrupted)
        XCTAssertEqual(record.count, 3)
        XCTAssertEqual(record.size, 30)
        XCTAssertEqual(store.items(of: record.id, as: ShrunkFile.self), files)

        journal = UndoJournal(.merge, store: store)
        journal?.add([files[0]], size: 5, name: "a")
        journal?.finish(size: 7)
        let whole = try XCTUnwrap(store.records().first { $0.kind == .merge })
        XCTAssertFalse(whole.wasInterrupted)
        XCTAssertEqual(whole.name, "a")
        XCTAssertEqual(whole.size, 7)
        XCTAssertEqual(store.items(of: whole.id, as: ShrunkFile.self), [files[0]])
    }

    func testAFileThatCannotBeReadStaysOnTheUndoList() throws {
        let path = try write("in/a", Self.text(1000))
        let file = try XCTUnwrap(ShrunkFile(path: path, stamp: try stamp(path)))
        let store = store(), record = UndoRecord(kind: .compress, name: "a", count: 1, size: 9)
        store.add(record, items: [file])
        XCTAssertEqual(chmod(home + "/in", 0), 0)
        defer { chmod(home + "/in", 0o700) }
        let summary = store.undo(record, control: RunControl())
        XCTAssertEqual(summary.skipped, 0)
        XCTAssertEqual(summary.problems.count, 1)
        XCTAssertEqual(store.records(), [record])
    }

    func testAJobStartsAgainOnlyIfItWasRunning() throws {
        let agents = FileManager.default.homeDirectoryForCurrentUser.path + "/Library/LaunchAgents/"
        XCTAssertTrue(Trasher.isUserLaunchAgent(agents + "x.plist"))
        for (wasLoaded, expected) in [(true, 1), (false, 0), (nil, 0)] as [(Bool?, Int)] {
            let trashed = try write("trash/job.plist", Data("x".utf8))
            // Put back in a folder of its own, never the real one.
            var item = try XCTUnwrap(TrashedItem(original: home + "/LaunchAgents/job.plist", trashed: trashed))
            item.wasLoaded = wasLoaded
            let store = store(), record = UndoRecord(kind: .trash, name: "job", count: 1, size: 0)
            store.add(record, items: [item])
            var started: [String] = []
            _ = store.undo(record, control: RunControl(), start: { started.append($0); return true }, isAgent: { _ in true })
            XCTAssertEqual(started.count, expected)
            try FileManager.default.removeItem(atPath: item.original)
        }
    }

    func testAJobStartsOnlyOnceItsProgramIsBack() throws {
        var job = try XCTUnwrap(TrashedItem(original: home + "/job.plist", trashed: write("trash/job.plist", Data("x".utf8))))
        job.wasLoaded = true
        let tool = try XCTUnwrap(TrashedItem(original: home + "/tool", trashed: write("trash/tool", Data("x".utf8))))
        let store = store(), record = UndoRecord(kind: .trash, name: nil, count: 2, size: 0)
        store.add(record, items: [job, tool])
        var wasThere = false
        _ = store.undo(record, control: RunControl(), start: { _ in
            wasThere = FileManager.default.fileExists(atPath: tool.original)
            return true
        }, isAgent: { _ in true })
        XCTAssertTrue(wasThere)
    }

    func testAFolderThatCannotBeListedKeepsItsUndoList() throws {
        let path = try write("in/a", Self.text(1000))
        let file = try XCTUnwrap(ShrunkFile(path: path, stamp: try stamp(path)))
        let store = store(), record = UndoRecord(kind: .compress, name: "a", count: 1, size: 9)
        store.add(record, items: [file])
        XCTAssertEqual(chmod(home + "/in", 0o311), 0)
        defer { chmod(home + "/in", 0o700) }
        XCTAssertEqual(store.undo(record, control: RunControl()).skipped, 0)
        XCTAssertEqual(store.records(), [record])
    }

    func testADisconnectedDiskKeepsItsUndoList() throws {
        let path = try write("b", Self.text(1000))
        var file = try JSONSerialization.jsonObject(with: JSONEncoder().encode(XCTUnwrap(ShrunkFile(path: path, stamp: try stamp(path))))) as! [String: Any]
        file["path"] = "/Volumes/archify-not-there-\(UUID().uuidString)/b"
        let item = try JSONDecoder().decode(ShrunkFile.self, from: JSONSerialization.data(withJSONObject: file))
        let store = store(), record = UndoRecord(kind: .compress, name: "b", count: 1, size: 9)
        store.add(record, items: [item])
        XCTAssertEqual(store.undo(record, control: RunControl()).problems.count, 1)
        XCTAssertEqual(store.records(), [record])
    }

    func testAnotherDiskWithTheSameNameKeepsTheUndoList() throws {
        let path = try write("b", Self.text(1000))
        let identity = try XCTUnwrap(FileIdentity(path: path))
        // The startup disk is listed there too, under its own name.
        let name = try XCTUnwrap(try FileManager.default.contentsOfDirectory(atPath: "/Volumes").first {
            FileManager.default.fileExists(atPath: "/Volumes/\($0)/System")
        })
        let place = "/Volumes/\(name)/missing-\(UUID().uuidString)/b"
        func item<Item: Codable>(_ item: Item, _ key: String, volume: String) throws -> Item {
            var values = try JSONSerialization.jsonObject(with: JSONEncoder().encode(item)) as! [String: Any]
            values[key] = place
            values["identity"] = ["volume": volume, "file": identity.file] as [String: Any]
            return try JSONDecoder().decode(Item.self, from: JSONSerialization.data(withJSONObject: values))
        }
        let trashed = try XCTUnwrap(TrashedItem(original: home + "/b", trashed: path))
        let shrunk = try XCTUnwrap(ShrunkFile(path: path, stamp: try stamp(path)))
        let own = try XCTUnwrap(FileIdentity.volume(holding: "/Volumes/" + name))
        XCTAssertEqual(try item(trashed, "trashed", volume: own).state, .gone)
        XCTAssertEqual(try item(trashed, "trashed", volume: "another").state, .unknown)
        if case .unreadable = try item(shrunk, "path", volume: "another").state {} else { XCTFail("forgot another disk") }
    }

    func testUndoCannotIdentifyADiskByItsNameAlone() throws {
        let mount = "/Volumes/Backup"
        for value in [mount, "00000000-0000-0000-0000-000000000000"] {
            let data = try JSONSerialization.data(withJSONObject: ["volume": value, "file": 1])
            let identity = try JSONDecoder().decode(FileIdentity.self, from: data)
            XCTAssertTrue(UndoStore.isOnMissingDisk(mount + "/a", identity, volume: { _ in value }))
        }
    }

    func testAFailedFlushDoesNotBreakTheList() throws {
        let store = store()
        let files = try ["a", "b"].map { name -> ShrunkFile in
            let path = try write(name, Self.text(1000))
            return try XCTUnwrap(ShrunkFile(path: path, stamp: try stamp(path)))
        }
        for canTruncate in [true, false] {
            let journal = UndoJournal(.compress, store: store)
            XCTAssertTrue(journal.add([files[0]], size: 1, name: "a"))
            journal.flush = { _ in -1 }
            if !canTruncate { journal.truncate = { _, _ in -1 } }
            XCTAssertFalse(journal.add([files[1]], size: 2, name: "b", isRetried: true))
            XCTAssertFalse(journal.isMissingItems)
            journal.flush = fsync
            XCTAssertEqual(journal.add([files[1]], size: 2, name: "b", isRetried: true), canTruncate)
            journal.finish(size: 2)
            let record = try XCTUnwrap(store.records().first)
            // Everything that is there can be undone, and nothing is twice.
            XCTAssertEqual(store.items(of: record.id, as: ShrunkFile.self), files)
            XCTAssertEqual(record.wasInterrupted, !canTruncate)
            store.remove(record.id)
        }
    }

    func testUndoNeedsRoomOnTheDiskTheFilesAreOn() throws {
        let path = try write("b", Self.text(1_000_000))
        let store = store(), record = UndoRecord(kind: .compress, name: "b", count: 1, size: 9)
        store.add(record, items: [try XCTUnwrap(ShrunkFile(path: path, stamp: try stamp(path)))])
        XCTAssertNil(store.missingSpace(for: record, spare: 0))
        // It isn't compressed, so all of it is what it would use again.
        let size: UInt64 = (1_000_000 + 4095) / 4096 * 4096
        XCTAssertEqual(store.neededSpace(for: record, spare: 0).used, size)
        XCTAssertEqual(store.neededSpace(for: record, spare: 7).free, size + 7)
        // The refusal says the same number.
        XCTAssertEqual(store.missingSpace(for: record, spare: 1 << 60)?.needed, store.neededSpace(for: record, spare: 1 << 60).free)
        // Someone changed it since, so there is nothing to undo.
        try write("b", Self.text(900_000), daysOld: 1)
        XCTAssertEqual(store.neededSpace(for: record, spare: 0).used, 0)
    }

    func testCancelingAnUndoKeepsTheRestListed() throws {
        let contents = Self.text(600_000)
        let path = try write("a", contents)
        guard case .replaced = swap.compress(path, expecting: try stamp(path)) else { return XCTFail("not compressed") }
        let store = store()
        let record = UndoRecord(kind: .compress, name: "a", count: 1, size: 500_000)
        let file = try XCTUnwrap(ShrunkFile(path: path, stamp: try stamp(path)))
        store.add(record, items: [file])
        let control = RunControl()
        control.begin()
        control.cancel()
        let summary = store.undo(record, control: control)
        XCTAssertTrue(summary.wasCanceled)
        XCTAssertEqual(summary.restored, 0)
        let left = try XCTUnwrap(store.records().first)
        XCTAssertEqual(store.items(of: left.id, as: ShrunkFile.self), [file])
        XCTAssertEqual(left.size, 500_000)
    }

    func testPutsItemsBackWithoutReplacingAnything() throws {
        let trash = home + "/trash"
        func moveToTrash(_ name: String, as trashedName: String) throws -> TrashedItem {
            let path = try write(name, Data(name.utf8)), trashed = trash + "/" + trashedName
            try FileManager.default.createDirectory(atPath: trash, withIntermediateDirectories: true)
            try FileManager.default.moveItem(atPath: path, toPath: trashed)
            return try XCTUnwrap(TrashedItem(original: path, trashed: trashed, size: 5))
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
        let record = UndoRecord(kind: .trash, name: nil, count: 4, size: 20)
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
        XCTAssertEqual(summary.size, 5)
        let left = try XCTUnwrap(store.records().first)
        XCTAssertEqual(left.size, 5)
        XCTAssertEqual(store.items(of: left.id, as: TrashedItem.self), [taken])

        try FileManager.default.removeItem(atPath: taken.trashed)
        store.removeEmptied()
        XCTAssertEqual(store.records(), [])
    }

    func testDeveloperCleanupLeavesLinkedDataAlone() throws {
        try write("Projects/caches/notes.bin", Data(repeating: 1, count: 32_768))
        XCTAssertEqual(symlink(home + "/Projects", home + "/.gradle"), 0)
        let scanner = DeveloperFileScanner(home: URL(fileURLWithPath: home))
        let path = home + "/.gradle/caches"
        XCTAssertFalse(scanner.files().contains { $0.path == path })
        XCTAssertNotNil(TrashPolicy(allowedDirectories: scanner.allowedDirectories).refusal(for: path))
    }

    func testTrashRefusesLinksBelowDownloadsAndInOtherFolders() throws {
        let path = try write("Elsewhere/work", Data())
        try FileManager.default.createDirectory(atPath: home + "/Downloads", withIntermediateDirectories: false)
        for folder in ["Downloads/Sub", "Desktop", "library", "Applications"] {
            let link = home + "/" + folder
            XCTAssertEqual(symlink(home + "/Elsewhere", link), 0)
            XCTAssertNotNil(TrashPolicy(allowedDirectories: [link]).refusal(for: link + "/work"), folder)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
    }

    func testFilesInDownloadsKeptOnAnotherDiskCanGoAndComeBack() throws {
        let path = try write("Disk/Downloads/app.dmg", Data("installer".utf8))
        XCTAssertEqual(symlink(home + "/Disk/Downloads", home + "/Downloads"), 0)
        let listed = home + "/Downloads/app.dmg"
        XCTAssertNil(TrashPolicy(allowedDirectories: [home + "/Downloads"]).refusal(for: listed))
        try FileManager.default.createDirectory(atPath: home + "/trash", withIntermediateDirectories: true)
        try FileManager.default.moveItem(atPath: path, toPath: home + "/trash/app.dmg")
        let item = try XCTUnwrap(TrashedItem(original: listed, trashed: home + "/trash/app.dmg"))
        XCTAssertNil(item.putBack())
        XCTAssertEqual(data(listed), Data("installer".utf8))
    }

    func testAHomeFolderBehindALinkStillWorks() throws {
        try FileManager.default.createDirectory(atPath: home + "/Real/Library/Caches", withIntermediateDirectories: true)
        XCTAssertEqual(symlink(home + "/Real", home + "/Link"), 0)
        XCTAssertEqual(TrashPolicy.resolvingHome(home + "/Link/Library/Caches", home: home + "/Link"), home + "/Real/Library/Caches")
        XCTAssertEqual(TrashPolicy.resolvingHome(home + "/Linked/a", home: home + "/Link"), home + "/Linked/a")
    }

    func testDownloadsLinkChangesAsTheMoveStarts() throws {
        final class Move: FileManager {
            var home = ""
            override func trashItem(at url: URL, resultingItemURL result: AutoreleasingUnsafeMutablePointer<NSURL?>?) throws {
                let link = home + "/Downloads"
                XCTAssertEqual(unlink(link), 0)
                XCTAssertEqual(symlink(home + "/Other", link), 0)
                let place = home + "/simulated"
                try moveItem(atPath: url.path, toPath: place)
                result?.pointee = NSURL(fileURLWithPath: place)
            }
        }
        let file = try write("Disk/work", Data("reviewed".utf8))
        let other = try write("Other/work", Data("other".utf8))
        let link = home + "/Downloads", path = link + "/work"
        XCTAssertEqual(symlink(home + "/Disk", link), 0)
        let manager = Move()
        manager.home = home
        let mover = Trasher(policy: TrashPolicy(allowedDirectories: [link]), fileManager: manager, reviewed: ReviewedItem.all([path]))
        XCTAssertTrue(mover.moveToTrash([path])[0].succeeded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file))
        XCTAssertEqual(data(other), Data("other".utf8))
        XCTAssertEqual(data(home + "/simulated"), Data("reviewed".utf8))
    }

    func testInterruptedMoveUsesTheDownloadsFolderFromBeforeTheMove() throws {
        let file = try write("Disk/Downloads/work", Data("mine".utf8))
        let link = home + "/Downloads"
        let store = store()
        try FileManager.default.createDirectory(atPath: home + "/.Trash", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: home + "/Other", withIntermediateDirectories: true)
        XCTAssertEqual(symlink(home + "/Disk/Downloads", link), 0)
        _ = try XCTUnwrap(PendingMove(link + "/work", size: 4, store: store))
        XCTAssertEqual(rename(file, home + "/.Trash/work"), 0)
        XCTAssertEqual(unlink(link), 0)
        XCTAssertEqual(symlink(home + "/Other", link), 0)
        store.recoverMoves()
        let record = try XCTUnwrap(store.records().first)
        XCTAssertEqual(store.undo(record, control: RunControl()).restored, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file))
        XCTAssertFalse(FileManager.default.fileExists(atPath: link + "/work"))
    }

    func testUndoDoesNotFollowAReplacementFolderLink() throws {
        let path = try write("trash/file", Data("mine".utf8))
        let item = try XCTUnwrap(TrashedItem(original: home + "/Docs/Sub/file", trashed: path))
        try FileManager.default.createDirectory(atPath: home + "/Elsewhere", withIntermediateDirectories: true)
        XCTAssertEqual(symlink(home + "/Elsewhere", home + "/Docs"), 0)
        XCTAssertNotNil(item.putBack())
        XCTAssertEqual(data(path), Data("mine".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: home + "/Elsewhere/Sub"))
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
        XCTAssertEqual(files.count, UndoStore.maximumCount)
        XCTAssertEqual(info(store.folder.path).st_mode & 0o777, 0o700)
        let first = try XCTUnwrap(files.first)
        XCTAssertEqual(info(store.folder.path + "/" + first).st_mode & 0o777, 0o600)
    }

    // MARK: Caches

    func testMovingAContainerAlsoRemovesItsCacheRows() {
        let app = "/Library/Containers/com.example.app"
        let cache = AppCache(id: "com.example.app", name: "Example", appPath: nil, items: [
            .init(path: app + "/Data/Library/Caches/cache", size: 100, isLog: false),
            .init(path: app + "/Data/Library/Logs/log", size: 30, isLog: true)
        ], state: .unknown)
        XCTAssertEqual(cache.without(["/Library/Containers/com.example"]), cache)
        XCTAssertEqual(cache.without([app + "/Data/Library/Caches"])?.size, 30)
        XCTAssertNil(cache.without([app]))
    }

    func testContainerCacheLinkDoesNotOfferDocumentsForCleanup() throws {
        try write("Documents/work", Self.random(1_200_000))
        let folder = home + "/Library/Containers/org.example.editor/Data/Library"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let caches = folder + "/Caches"
        XCTAssertEqual(symlink(home + "/Documents", caches), 0)
        let scanner = AppCacheScanner(home: home, includesContainers: true, appPath: { _ in "/Applications/Editor.app" }, isRunning: { _ in false })
        XCTAssertTrue(scanner.caches().isEmpty)
        XCTAssertNotNil(TrashPolicy(allowedDirectories: [caches]).refusal(for: caches + "/work"))
    }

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
        // What a website saved can't be made again.
        try write("Library/Caches/com.example.app/IndexedDB/site/data", Data("x".utf8))
        let changed = try XCTUnwrap(scanner.caches().first { $0.id == "com.example.app" })
        XCTAssertFalse(changed.isRecommended)
        XCTAssertEqual(AppCacheScanner.look(at: app.paths).mayHoldDocuments, [home + "/Library/Caches/com.example.app"])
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

    func testHistoryAndEnvironmentsAreNotCaches() throws {
        let big = Self.random(1_200_000)
        try write("Library/Caches/JetBrains/IntelliJIdea2024.1/LocalHistory/changes.storageData", big)
        try write("Library/Caches/JetBrains/IntelliJIdea2024.1/caches/data", big)
        try write("Library/Caches/Google/AndroidStudio2024.1/LocalHistory/changes.storageData", big)
        try write("Library/Caches/pypoetry/virtualenvs/project/lib/data", big)
        try write("Library/Caches/sometool/env/lib/data", big)
        try write("Library/Caches/sometool/env/pyvenv.cfg", Data("home = /usr/bin".utf8))
        try write("Library/Caches/JetBrains/Toolbox/data", big)
        let scanner = AppCacheScanner(home: home, appPath: { _ in nil }, isRunning: { _ in false })
        XCTAssertEqual(scanner.caches().map(\.id), ["JetBrains/Toolbox"])
        // Also if it was made after the list.
        let ide = home + "/Library/Caches/JetBrains/IntelliJIdea2024.1"
        XCTAssertEqual(AppCacheScanner.look(at: [ide]).mayHoldDocuments, [ide])
    }

    func testAWarningAboutWebsiteDataIsNeverHidden() throws {
        try write("Library/Caches/com.example.app/IndexedDB/site/data", Self.random(1_200_000))
        func cache(app: String?, isOpen: Bool) throws -> AppCache {
            try XCTUnwrap(AppCacheScanner(home: home, appPath: { _ in app }, isRunning: { _ in isOpen }).caches().first)
        }
        let warning = "May hold what websites saved"
        XCTAssertEqual(try cache(app: "/Applications/App.app", isOpen: false).cautions, [warning])
        XCTAssertEqual(try cache(app: "/Applications/App.app", isOpen: true).cautions, [warning, "Open now"])
        XCTAssertEqual(try cache(app: nil, isOpen: false).cautions, [warning, "No app found for it"])
    }

    func testACacheWithTwoNamesForAFileCountsItOnce() throws {
        let path = try write("Library/Caches/Tool/a", Self.random(1_200_000))
        let scanner = AppCacheScanner(home: home, appPath: { _ in nil }, isRunning: { _ in false })
        let size = try XCTUnwrap(scanner.caches().first).size
        XCTAssertEqual(link(path, home + "/Library/Caches/Tool/b"), 0)
        XCTAssertEqual(scanner.caches().first?.size, size)
        XCTAssertEqual(link(path, home + "/kept"), 0)
        XCTAssertEqual(scanner.caches(), [])
    }

    func testAnInstallerFolderThatCannotBeReadIsReported() throws {
        try write("Downloads/App.dmg", Data(count: 1000))
        let scanner = InstallerScanner(roots: [URL(fileURLWithPath: home + "/Downloads"), URL(fileURLWithPath: home + "/Desktop")])
        XCTAssertEqual(scanner.installers(installedAppNames: []).count, 1)
        XCTAssertEqual(scanner.unreadDirectories(), [])
        XCTAssertEqual(chmod(home + "/Downloads", 0), 0)
        defer { chmod(home + "/Downloads", 0o755) }
        XCTAssertEqual(scanner.unreadDirectories().map(\.lastPathComponent), ["Downloads"])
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
