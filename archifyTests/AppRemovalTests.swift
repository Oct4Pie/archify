import Foundation
import XCTest

/// Records what would go to the Trash instead of moving it.
private final class RecordingFileManager: FileManager {
    var trashed: [String] = []

    override func trashItem(at url: URL, resultingItemURL outResultingURL: AutoreleasingUnsafeMutablePointer<NSURL?>?) throws {
        trashed.append(url.path)
        outResultingURL?.pointee = NSURL(fileURLWithPath: "/Trash/" + url.lastPathComponent)
    }
}

/// Something else takes the item's name right before it moves, and its name
/// again right after.
private final class ReplacingFileManager: FileManager {
    var trash = ""
    var fillsAgain = false

    override func trashItem(at url: URL, resultingItemURL outResultingURL: AutoreleasingUnsafeMutablePointer<NSURL?>?) throws {
        let place = trash + "/" + url.lastPathComponent
        rename(url.path, trash + "/first")
        try Data("someone else's".utf8).write(to: url)
        rename(url.path, place)
        if fillsAgain { try Data("newer".utf8).write(to: url) }
        outResultingURL?.pointee = NSURL(fileURLWithPath: place)
    }
}

final class TrashPolicyTests: XCTestCase {
    private var root: URL!
    private var caches: URL!
    private var applications: URL!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: TrashPolicy.realPath(NSTemporaryDirectory())!)
            .appendingPathComponent("TrashPolicyTests-\(UUID().uuidString)", isDirectory: true)
        caches = root.appendingPathComponent("Library/Caches", isDirectory: true)
        applications = root.appendingPathComponent("Applications", isDirectory: true)
        for directory in [caches!, applications!] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }

    override func tearDownWithError() throws {
        if let enumerator = FileManager.default.enumerator(atPath: root.path) {
            for case let path as String in enumerator {
                chmod(root.appendingPathComponent(path).path, 0o755)
            }
        }
        try? FileManager.default.removeItem(at: root)
    }

    func testAReplacementThatCannotGoBackIsNotReportedAsMoved() throws {
        for fillsAgain in [false, true] {
            let folder = caches.appendingPathComponent("run-\(fillsAgain)"), trash = root.appendingPathComponent("trash-\(fillsAgain)")
            for url in [folder, trash] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
            let path = folder.appendingPathComponent("data").path
            try Data("reviewed".utf8).write(to: URL(fileURLWithPath: path))
            let manager = ReplacingFileManager()
            manager.trash = trash.path
            manager.fillsAgain = fillsAgain
            var trasher = Trasher(policy: TrashPolicy(allowedDirectories: [folder.path]), fileManager: manager)
            trasher.reviewed = ReviewedItem.all([path])
            let outcome = trasher.moveToTrash([path])[0]
            XCTAssertFalse(outcome.succeeded)
            XCTAssertNil(outcome.job)
            let place = trash.appendingPathComponent("data").path
            XCTAssertEqual(outcome.error, fillsAgain ? ReviewedItem.replacedMessage(in: place) : ReviewedItem.changedMessage)
            XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), fillsAgain ? "newer" : "someone else's")
            XCTAssertEqual(FileManager.default.fileExists(atPath: place), fillsAgain)
        }
    }

    func testALateReplyRecordsTheMoveOnlyOnce() {
        for found in [true, false] {
            var answers = 0, moves: [String] = []
            let reply = TrashMoveReply(findMove: { found ? "moved" : nil }, lateMove: { moves.append($0) })
            func report(_ success: Bool, _ message: String?) {
                answers += 1
                XCTAssertEqual(success, found)
                if success, let message { moves.append(message) }
            }
            reply.receive(false, "timeout", report: report)
            reply.receive(true, "moved", report: report)
            XCTAssertEqual(answers, 1)
            XCTAssertEqual(moves, ["moved"])
        }

        var answers = 0
        let reply = TrashMoveReply(findMove: { XCTFail(); return nil }, lateMove: { _ in XCTFail() })
        reply.receive(true, "moved") { success, _ in
            XCTAssertTrue(success)
            answers += 1
        }
        reply.receive(false, "timeout") { _, _ in XCTFail() }
        XCTAssertEqual(answers, 1)
    }

    func testDocumentsMovedToAnotherDiskSinceReviewStayThere() throws {
        let previous = ArchifySupport.home
        ArchifySupport.home = root.path
        defer { ArchifySupport.home = previous }
        let target = caches.appendingPathComponent("New Location")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let policy = TrashPolicy(allowedDirectories: [caches.path])
        XCTAssertNil(policy.refusal(for: target.path))
        let reviewed = ReviewedItem.all([target.path])
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("Documents"), withDestinationURL: target
        )
        let recorder = RecordingFileManager()
        let mover = Trasher(policy: policy, fileManager: recorder, reviewed: reviewed)
        XCTAssertEqual(mover.moveToTrash([target.path]).first?.error, TrashPolicy.Refusal.importantFolder.message)
        XCTAssertTrue(recorder.trashed.isEmpty)
    }

    func testImportantFoldersNeverMove() throws {
        let home = root.appendingPathComponent("home")
        let elsewhere = root.appendingPathComponent("disk/My Documents")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: home.appendingPathComponent("Documents"), withDestinationURL: elsewhere
        )
        let folders = ImportantFolders(home: home.path)
        for path in [
            home.path, home.path + "/Desktop", home.path + "/documents", home.path + "/Library/Keychains",
            home.path + "/Library/Mobile Documents", elsewhere.path, elsewhere.deletingLastPathComponent().path, root.path,
            "/", "/Users", "/Users/someone", "/Applications", "/Library", "/Library/Fonts", "/System", "/usr", "/private/var",
            "/opt/homebrew", "/Volumes/Backup"
        ] {
            XCTAssertTrue(folders.contains(path), path)
        }
        for path in [
            home.path + "/Projects", home.path + "/Documents/Old", home.path + "/Library/Caches/Some App",
            elsewhere.path + "/Old", "/Applications/Tool.app", "/Library/Caches/Some App", "/Volumes/Backup/Old"
        ] {
            XCTAssertFalse(folders.contains(path), path)
        }

        // Even a policy that allows the folder it is in.
        let real = TrashPolicy.realPath(NSHomeDirectory())!
        let policy = TrashPolicy(allowedDirectories: [real, "/", "/Users", real + "/Library"], applicationDirectories: [])
        for path in [real, real + "/Documents", real + "/Library", real + "/Library/Preferences", "/Applications"] {
            XCTAssertEqual(policy.refusal(for: path), .importantFolder, path)
        }
    }

    private var policy: TrashPolicy {
        TrashPolicy(allowedDirectories: [caches.path], applicationDirectories: [applications.path])
    }

    private func makeDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func testAllowsOnlyDirectChildrenOfScannedFolders() throws {
        let item = caches.appendingPathComponent("com.example.App")
        let nested = item.appendingPathComponent("inner")
        try makeDirectory(nested)

        XCTAssertNil(policy.refusal(for: item.path))
        XCTAssertEqual(policy.refusal(for: nested.path), .outsideScannedFolders)
        XCTAssertEqual(policy.refusal(for: caches.path), .outsideScannedFolders)
        XCTAssertEqual(policy.refusal(for: caches.path + "/../Caches/com.example.App"), .outsideScannedFolders)
        XCTAssertEqual(policy.refusal(for: "relative/com.example.App"), .outsideScannedFolders)
    }

    func testRefusesMacOSDataAndMissingItems() throws {
        let apple = caches.appendingPathComponent("com.apple.Safari")
        try makeDirectory(apple)

        XCTAssertEqual(policy.refusal(for: apple.path), .partOfMacOS)
        XCTAssertEqual(policy.refusal(for: caches.appendingPathComponent("missing").path), .missing)
    }

    func testApplicationFoldersAllowOnlyApps() throws {
        let app = applications.appendingPathComponent("Example.app")
        let other = applications.appendingPathComponent("Notes.txt")
        try makeDirectory(app)
        try Data().write(to: other)

        XCTAssertNil(policy.refusal(for: app.path))
        XCTAssertEqual(policy.refusal(for: other.path), .outsideScannedFolders)
    }

    func testDoesNotFollowALinkedParentOutOfTheScannedFolder() throws {
        let outside = root.appendingPathComponent("Outside", isDirectory: true)
        try makeDirectory(outside.appendingPathComponent("victim"))
        try FileManager.default.createSymbolicLink(
            at: caches.appendingPathComponent("link"),
            withDestinationURL: outside
        )

        XCTAssertEqual(
            policy.refusal(for: caches.appendingPathComponent("link/victim").path),
            .outsideScannedFolders
        )
        // The link itself may go: it is moved, not followed.
        XCTAssertNil(policy.refusal(for: caches.appendingPathComponent("link").path))
    }

    func testReportsItemsThatNeedAnAdministrator() throws {
        guard getuid() != 0 else { return }
        let locked = caches.appendingPathComponent("com.example.Locked")
        try makeDirectory(locked)
        chmod(locked.path, 0o555)

        XCTAssertEqual(policy.refusal(for: locked.path), .needsAdministrator)
    }

    func testAnAppWithABackgroundProgramCannotMove() throws {
        let app = applications.appendingPathComponent("Tool.app")
        try makeDirectory(app)
        let program = app.appendingPathComponent("Background")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/cat"), to: program)
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", program.path]
        try sign.run()
        sign.waitUntilExit()
        XCTAssertEqual(sign.terminationStatus, 0)
        let pipe = Pipe(), child = Process()
        child.executableURL = program
        child.standardInput = pipe
        try child.run()
        defer { child.endTestProgram(input: pipe) }
        XCTAssertTrue(OpenFiles.isRunning(in: app.path))
        let manager = RecordingFileManager()
        let result = Trasher(policy: policy, fileManager: manager).moveToTrash([app.path])
        XCTAssertFalse(result[0].succeeded)
        XCTAssertTrue(manager.trashed.isEmpty)
    }

    func testAFailedJobLookupDoesNotMeanTheJobStopped() {
        XCTAssertNil(LaunchControl.isLoaded("test", query: { _ in -1 }))
        XCTAssertNil(LaunchControl.isLoaded("test", query: { _ in 1 }))
        XCTAssertEqual(LaunchControl.isLoaded("test", query: { _ in 0 }), true)
        XCTAssertEqual(LaunchControl.isLoaded("test", query: { _ in 113 }), false)
    }

    func testRefreshingASettingsFileNeverPicksAReplacementFolder() throws {
        let url = caches.appendingPathComponent("com.example.Tool.plist")
        try Data("old".utf8).write(to: url)
        let file = try XCTUnwrap(ReviewedItem(path: url.path))
        try Data("new settings".utf8).write(to: url, options: .atomic)
        XCTAssertTrue(try XCTUnwrap(file.updated(url.path)).matches(url.path))

        try FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        try Data("draft".utf8).write(to: url.appendingPathComponent("Draft.txt"))
        XCTAssertNil(file.updated(url.path))
    }

    func testHelperGetsTheIdentityThatWasReviewed() throws {
        let item = caches.appendingPathComponent("example")
        try Data("first".utf8).write(to: item)
        let reviewed = try XCTUnwrap(ReviewedItem(path: item.path))
        let expected = try XCTUnwrap(ItemToken.of(item.path))
        XCTAssertTrue(reviewed.matches(item.path))
        try Data("later".utf8).write(to: item, options: .atomic)
        XCTAssertNotEqual(ItemToken.of(item.path), expected)
        let submitted = reviewed.token
        XCTAssertEqual(submitted, expected)
    }

    func testOnlyTheItemThatWasReviewedMoves() throws {
        let manager = RecordingFileManager()
        var paths: [String: String] = [:]
        for name in ["same", "replaced", "edited", "folder"] {
            let url = caches.appendingPathComponent(name)
            if name == "folder" {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            } else {
                try Data(name.utf8).write(to: url)
            }
            paths[name] = url.path
        }
        let reviewed = ReviewedItem.all(Array(paths.values))
        try FileManager.default.moveItem(atPath: paths["replaced"]!, toPath: paths["replaced"]! + "-old")
        try Data("replaced".utf8).write(to: URL(fileURLWithPath: paths["replaced"]!))
        try Data("something longer".utf8).write(to: URL(fileURLWithPath: paths["edited"]!))
        try Data("x".utf8).write(to: URL(fileURLWithPath: paths["folder"]! + "/new"))
        let trasher = Trasher(
            policy: TrashPolicy(allowedDirectories: [caches.path]), fileManager: manager,
            reviewed: reviewed, stopLaunchAgent: { _ in .wasNotLoaded }
        )

        let outcomes = trasher.moveToTrash(["same", "replaced", "edited", "folder"].map { paths[$0]! })

        XCTAssertEqual(manager.trashed, [paths["same"]!, paths["folder"]!])
        XCTAssertEqual(outcomes[1].error, ReviewedItem.changedMessage)
        XCTAssertEqual(outcomes[2].error, ReviewedItem.changedMessage)
        XCTAssertEqual(reviewed[paths["replaced"]!]?.currentPath, paths["replaced"]! + "-old")
    }

    func testTrasherMovesOnlyAllowedItemsAndStopsLaunchAgents() throws {
        let allowed = caches.appendingPathComponent("com.example.App")
        try makeDirectory(allowed)
        let fileManager = RecordingFileManager()
        var stopped: [String] = []
        var trasher = Trasher(policy: policy)
        trasher.fileManager = fileManager
        trasher.stopLaunchAgent = {
            stopped.append($0)
            return .stopped
        }

        let outcomes = trasher.moveToTrash([allowed.path, "/etc/hosts"])

        XCTAssertEqual(fileManager.trashed, [allowed.path])
        XCTAssertTrue(outcomes[0].succeeded)
        XCTAssertFalse(outcomes[1].succeeded)
        XCTAssertTrue(stopped.isEmpty)
    }
}

final class LeftoverScannerTests: XCTestCase {
    private var library: URL!

    override func setUpWithError() throws {
        library = FileManager.default.temporaryDirectory
            .appendingPathComponent("LeftoverScannerTests-\(UUID().uuidString)/Library", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: library.deletingLastPathComponent())
    }

    private func make(_ path: String, directory: Bool = false, modified: Date? = nil, contents: Data = Data()) throws {
        let url = library.appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: directory ? url : url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if !directory { try contents.write(to: url) }
        if let modified {
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        }
    }

    func testIdentifierEntries() {
        XCTAssertEqual(LeftoverScanner.identifier(ofEntry: "com.example.App.plist"), "com.example.App")
        XCTAssertEqual(LeftoverScanner.identifier(ofEntry: "com.example.App.savedState"), "com.example.App")
        XCTAssertNil(LeftoverScanner.identifier(ofEntry: "Example"))
        XCTAssertNil(LeftoverScanner.identifier(ofEntry: "com.example"))
        XCTAssertNil(LeftoverScanner.identifier(ofEntry: ".GlobalPreferences.plist"))
        XCTAssertNil(LeftoverScanner.identifier(ofEntry: "com.apple.Safari"))
        XCTAssertNil(LeftoverScanner.identifier(ofEntry: "group.com.example.shared"))
        XCTAssertNil(LeftoverScanner.identifier(ofEntry: "com.example..App"))
        XCTAssertNil(LeftoverScanner.identifier(ofEntry: "com.example.My App"))
        XCTAssertEqual(LeftoverScanner.identifier(ofEntry: "6N38VWS5BX.ru.keepcoder.Telegram"), "ru.keepcoder.Telegram")
        XCTAssertEqual(LeftoverScanner.identifier(ofEntry: "maccatalyst.com.example.App"), "com.example.App")
        XCTAssertNil(LeftoverScanner.identifier(ofEntry: "74J34U3R6X.com.apple.iWork"))
        XCTAssertNil(LeftoverScanner.identifier(ofEntry: "cloudflared-d3e2247a-7676.err.log"))
        XCTAssertNil(LeftoverScanner.identifier(ofEntry: "org.cups.PrintingPrefs.plist"))
        XCTAssertNil(LeftoverScanner.identifier(ofEntry: "org.swift.swiftpm"))
    }

    func testKnownIdentifiersCoverComponentsAndSuites() {
        let known: Set<String> = ["com.example.app", "com.vendor.suite.word"]
        XCTAssertTrue(LeftoverScanner.isKnown("com.example.App", known: known))
        XCTAssertTrue(LeftoverScanner.isKnown("com.example.App.Helper", known: known))
        XCTAssertTrue(LeftoverScanner.isKnown("com.vendor.suite", known: known))
        XCTAssertFalse(LeftoverScanner.isKnown("com.example.Other", known: known))
        XCTAssertFalse(LeftoverScanner.isKnown("com.example.Application", known: known))
    }

    func testCatalystAppsKeepTheirDataWithEitherIdentifier() throws {
        try make("Containers/maccatalyst.com.example.App", directory: true, modified: Date(timeIntervalSinceNow: -9_999_999))
        let scanner = LeftoverScanner(homeLibrary: library)
        XCTAssertTrue(scanner.leftovers(knownIdentifiers: ["com.example.app"]).isEmpty)
        XCTAssertTrue(scanner.leftovers(knownIdentifiers: ["maccatalyst.com.example.app"]).isEmpty)
        XCTAssertTrue(scanner.leftovers(knownIdentifiers: [], isInstalled: { $0 == "maccatalyst.com.example.App" }).isEmpty)
        XCTAssertTrue(LeftoverScanner.isKnown("com.example.App.Helper", known: ["maccatalyst.com.example.app"]))
        XCTAssertTrue(LeftoverScanner.isKnown("com.example.Suite", known: ["maccatalyst.com.example.suite.editor"]))
        XCTAssertEqual(scanner.leftovers(knownIdentifiers: []).map(\.identifier), ["com.example.App"])
    }

    func testFindsDataOfRemovedAppsAndMarksRecentChanges() throws {
        let old = Date(timeIntervalSinceNow: -60 * 24 * 60 * 60)
        try make("Preferences/com.gone.App.plist", modified: old)
        try make("Containers/com.gone.App", directory: true, modified: old)
        try make("Preferences/com.recent.Tool.plist", modified: Date())
        try make("Preferences/com.example.App.plist", modified: old)
        try make("Containers/com.example.Widgets", directory: true, modified: old)
        try make("Preferences/com.cli.tool.plist", modified: old)
        try make("Application Support/Gone App", directory: true, modified: old)

        let groups = LeftoverScanner(homeLibrary: library)
            .leftovers(knownIdentifiers: ["com.example.app"])
        let byID = Dictionary(uniqueKeysWithValues: groups.map { ($0.identifier, $0) })

        XCTAssertEqual(Set(byID.keys), ["com.gone.App", "com.recent.Tool", "com.example.Widgets", "com.cli.tool"])
        XCTAssertEqual(byID["com.gone.App"]?.items.count, 2)
        XCTAssertEqual(byID["com.gone.App"]?.isRecommended, true)
        XCTAssertEqual(byID["com.recent.Tool"]?.isRecentlyModified, true)
        XCTAssertEqual(byID["com.recent.Tool"]?.isRecommended, false)
        XCTAssertEqual(byID["com.example.Widgets"]?.sharesDeveloper, true)
        XCTAssertEqual(byID["com.example.Widgets"]?.isRecommended, false)
        XCTAssertEqual(byID["com.cli.tool"]?.hasAppEvidence, false)
        XCTAssertEqual(byID["com.cli.tool"]?.isRecommended, false)
    }

    func testARecentOrPersonalFileDeepInsideKeepsAFolderUnselected() throws {
        let old = Date(timeIntervalSinceNow: -60 * 24 * 60 * 60)
        for (id, file, date) in [
            ("com.gone.Quiet", "Data/Library/Caches/b/state.db", old),
            ("com.gone.Active", "Data/Library/Caches/b/state.db", Date()),
            ("com.gone.Writer", "Data/Documents/a/Novel.docx", old)
        ] {
            try make("Containers/\(id)/\(file)", modified: date)
            var folder = "Containers/\(id)/\(file)"
            while folder.contains("/") {
                folder = (folder as NSString).deletingLastPathComponent
                try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: library.appendingPathComponent(folder).path)
            }
        }

        let groups = LeftoverScanner(homeLibrary: library).leftovers(knownIdentifiers: [])
        let byID = Dictionary(uniqueKeysWithValues: groups.map { ($0.identifier, $0) })

        XCTAssertEqual(byID["com.gone.Quiet"]?.isRecommended, true)
        XCTAssertEqual(byID["com.gone.Active"]?.cautions, ["Changed recently"])
        XCTAssertEqual(byID["com.gone.Writer"]?.cautions, ["May hold your documents"])
        // Another reason never hides that one.
        let related = LeftoverScanner(homeLibrary: library).leftovers(knownIdentifiers: ["com.gone.other"], now: old)
        XCTAssertEqual(related.first { $0.identifier == "com.gone.Writer" }?.cautions, [
            "May hold your documents", "Changed recently", "Same developer as an installed app"
        ])
        let quiet = try XCTUnwrap(byID["com.gone.Quiet"])
        XCTAssertNil(quiet.without(Set(quiet.items.map(\.path))))
    }

    func testRegisteredAppsAreNeverLeftovers() throws {
        try make("Containers/com.registered.App", directory: true, modified: Date(timeIntervalSinceNow: -9_999_999))

        let groups = LeftoverScanner(homeLibrary: library)
            .leftovers(knownIdentifiers: [], isInstalled: { $0 == "com.registered.App" })

        XCTAssertTrue(groups.isEmpty)
    }

    func testDataOfARegisteredAppsHelperIsNotALeftover() throws {
        let old = Date(timeIntervalSinceNow: -9_999_999)
        try make("Containers/com.registered.App.Helper", directory: true, modified: old)
        try make("Containers/com.registered.Other", directory: true, modified: old)

        let groups = LeftoverScanner(homeLibrary: library)
            .leftovers(knownIdentifiers: [], isInstalled: { $0 == "com.registered.App" })

        XCTAssertEqual(groups.map(\.identifier), ["com.registered.Other"])
    }

    func testAnInstalledAppsXPCServiceKeepsItsOwnContainer() throws {
        let app = library.deletingLastPathComponent().appendingPathComponent("Example.app")
        let service = app.appendingPathComponent("Contents/XPCServices/Worker.xpc")
        for (bundle, identifier) in [(app, "com.example.App"), (service, "org.engine.Worker")] {
            let contents = bundle.appendingPathComponent("Contents")
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            try PropertyListSerialization.data(
                fromPropertyList: ["CFBundleIdentifier": identifier], format: .xml, options: 0
            ).write(to: contents.appendingPathComponent("Info.plist"))
        }
        try make("Containers/org.engine.Worker", directory: true, modified: Date(timeIntervalSinceNow: -9_999_999))

        let known = KnownApplications.find(including: [app.path], spotlightPaths: [app.path])
        XCTAssertTrue(LeftoverScanner(homeLibrary: library).leftovers(knownIdentifiers: known.identifiers).isEmpty)
    }

    func testFindsIdentifiersOfWrappedIPhoneApps() throws {
        let app = library.deletingLastPathComponent().appendingPathComponent("Phone.app")
        let inner = app.appendingPathComponent("Wrapper/Runner.app")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: app.appendingPathComponent("WrappedBundle").path,
            withDestinationPath: "Wrapper/Runner.app"
        )
        let info = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleIdentifier": "com.example.Phone"], format: .xml, options: 0
        )
        try info.write(to: inner.appendingPathComponent("Info.plist"))

        XCTAssertEqual(KnownApplications.bundleIdentifiers(inApplication: app.path), ["com.example.phone"])
    }

    func testSpotlightPathsKeepLineBreaksAndMixedCase() {
        let apps = ["One.APP", "Two\nParts.app", "Three.App"]
        let data = Data((apps.joined(separator: "\0") + "\0").utf8)
        XCTAssertEqual(KnownApplications.applicationPaths(in: data), apps)
    }

    func testAppsArchifyFindsAreKnownWithoutSpotlight() throws {
        let app = library.deletingLastPathComponent().appendingPathComponent("Found.app/Contents")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let info = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleIdentifier": "com.example.Found"], format: .xml, options: 0
        )
        try info.write(to: app.appendingPathComponent("Info.plist"))

        let known = KnownApplications.find(including: [app.deletingLastPathComponent().path], spotlightPaths: [])

        XCTAssertFalse(known.includesSpotlight)

        XCTAssertTrue(known.identifiers.contains("com.example.found"))
    }

    func testLaunchAgentsAreLeftoversOnlyWhenTheirAppIsGone() throws {
        func agent(_ program: String) throws -> Data {
            try PropertyListSerialization.data(
                fromPropertyList: ["Label": "x", "ProgramArguments": [program]],
                format: .xml,
                options: 0
            )
        }
        try make("LaunchAgents/com.gone.agent.plist", contents: try agent("/Applications/Gone-\(UUID().uuidString).app/Contents/MacOS/agent"))
        try make("LaunchAgents/com.tool.agent.plist", contents: try agent("/usr/local/bin/tool"))

        let groups = LeftoverScanner(homeLibrary: library).leftovers(knownIdentifiers: [])

        XCTAssertEqual(groups.map(\.identifier), ["com.gone.agent"])
        XCTAssertEqual(groups.first?.items.first?.category, .backgroundItems)
    }
}

final class InstallerScannerTests: XCTestCase {
    func testMatchesInstallersToInstalledApps() {
        let apps = ["Visual Studio Code", "Code", "Ghostty"]
        XCTAssertEqual(InstallerScanner.matchingApp(forInstaller: "Visual-Studio-Code-1.2.dmg", appNames: apps), "Visual Studio Code")
        XCTAssertEqual(InstallerScanner.matchingApp(forInstaller: "Ghostty.dmg", appNames: apps), "Ghostty")
        XCTAssertNil(InstallerScanner.matchingApp(forInstaller: "bootmod3-v3.3.1-macos.dmg", appNames: apps))
        XCTAssertEqual(InstallerScanner.matchingApp(forInstaller: "VisualStudioCode_v1.2-arm64.dmg", appNames: apps), "Visual Studio Code")
        XCTAssertNil(InstallerScanner.matchingApp(forInstaller: "Archive.dmg", appNames: ["Arc"]))
        XCTAssertNil(InstallerScanner.matchingApp(forInstaller: "Pages-export.dmg", appNames: ["Pages"]))
        XCTAssertEqual(InstallerScanner.matchingApp(forInstaller: "Arc-1.2.3-universal.dmg", appNames: ["Arc"]), "Arc")
    }

    func testFoldersWithDiskImageAndArchiveNamesAreNotInstallers() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for folder in ["Project.dmg", "Notes.xip"] {
            let directory = root.appendingPathComponent(folder, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("Draft".utf8).write(to: directory.appendingPathComponent("draft.txt"))
        }
        try Data().write(to: root.appendingPathComponent("Installer.dmg"))
        XCTAssertEqual(InstallerScanner(roots: [root]).installers(installedAppNames: []).map(\.name), ["Installer.dmg"])
    }

    func testAnInstallerWithAnotherLinkDoesNotPromiseFreeSpace() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("Tool.dmg")
        try Data(repeating: 1, count: 120_000).write(to: file)
        try FileManager.default.linkItem(at: file, to: root.appendingPathComponent("kept"))
        let found = InstallerScanner(roots: [root]).installers(installedAppNames: [])
        XCTAssertEqual(found.first?.size, 0)
    }

    func testFindsInstallersInTheRootAndOneFolderDown() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("InstallerScannerTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let nested = root.appendingPathComponent("Apps/Deeper", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data(count: 10).write(to: root.appendingPathComponent("Ghostty.dmg"))
        try Data(count: 10).write(to: root.appendingPathComponent("Apps/Tool.pkg"))
        try Data(count: 10).write(to: nested.appendingPathComponent("Too Deep.dmg"))
        try Data(count: 10).write(to: root.appendingPathComponent("notes.txt"))

        let found = InstallerScanner(roots: [root]).installers(installedAppNames: ["Ghostty"])

        XCTAssertEqual(Set(found.map(\.name)), ["Ghostty.dmg", "Tool.pkg"])
        XCTAssertEqual(found.first { $0.name == "Ghostty.dmg" }?.installedApp, "Ghostty")
    }
}

final class DeveloperFileScannerTests: XCTestCase {
    private var home: URL!

    override func setUpWithError() throws {
        home = URL(fileURLWithPath: TrashPolicy.realPath(NSTemporaryDirectory())!)
            .appendingPathComponent("DeveloperFileScannerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: home)
    }

    private func make(_ path: String, modified: Date? = nil) throws {
        let url = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data(count: 20_000).write(to: url.appendingPathComponent("data"))
        if let modified {
            for target in [url.appendingPathComponent("data"), url] {
                try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: target.path)
            }
        }
    }

    func testListsFoldersAndSelectsOnlyThoseSafeToRemove() throws {
        let now = Date()
        try make("Library/Developer/Xcode/DerivedData/App-abc")
        try make("Library/Developer/Xcode/Archives/2024-01-01")
        try make("Library/Developer/Xcode/iOS DeviceSupport/9.0 (13A344)", modified: now.addingTimeInterval(-300 * 24 * 3600))
        try make("Library/Developer/Xcode/iOS DeviceSupport/16.0 (20A362)", modified: now.addingTimeInterval(-200 * 24 * 3600))
        try make("Library/Developer/Xcode/iOS DeviceSupport/17.0 (21A329)", modified: now.addingTimeInterval(-3600))
        try make("Library/Developer/Xcode/iOS DeviceSupport/18.0 (22A3354)", modified: now.addingTimeInterval(-300 * 24 * 3600))
        try make(".npm/_cacache/index-v5")
        try FileManager.default.createDirectory(
            at: home.appendingPathComponent("Library/Caches/pip"), withIntermediateDirectories: true
        )

        let files = DeveloperFileScanner(home: home).files(now: now)
        let byTitle = Dictionary(uniqueKeysWithValues: files.map { ($0.title, $0) })

        XCTAssertEqual(Set(byTitle.keys), [
            "Xcode build files", "Xcode archives", "npm cache",
            "iOS debug symbols · 9.0 (13A344)", "iOS debug symbols · 16.0 (20A362)",
            "iOS debug symbols · 17.0 (21A329)", "iOS debug symbols · 18.0 (22A3354)"
        ], "Empty folders aren't listed")
        XCTAssertTrue(byTitle["Xcode build files"]!.isRecommended)
        XCTAssertTrue(byTitle["npm cache"]!.isRecommended)
        XCTAssertFalse(byTitle["Xcode archives"]!.isRecommended)
        XCTAssertTrue(byTitle["iOS debug symbols · 9.0 (13A344)"]!.isRecommended)
        XCTAssertTrue(byTitle["iOS debug symbols · 16.0 (20A362)"]!.isRecommended)
        XCTAssertEqual(byTitle["iOS debug symbols · 17.0 (21A329)"]!.caution, "Added in the last 3 months")
        XCTAssertEqual(byTitle["iOS debug symbols · 18.0 (22A3354)"]!.caution, "Newest version",
                       "Compared as numbers, so 18 is newer than 9")
    }

    func testPoetryEnvironmentsAreNeverListed() throws {
        try make("Library/Caches/pypoetry/virtualenvs/project-py3.12/bin")
        XCTAssertEqual(DeveloperFileScanner(home: home).files().map(\.title), [])
        try make("Library/Caches/pypoetry/artifacts/ab")
        try make("Library/Caches/pypoetry/cache/repositories")
        XCTAssertEqual(Set(DeveloperFileScanner(home: home).files().map(\.path)), [
            home.path + "/Library/Caches/pypoetry/artifacts", home.path + "/Library/Caches/pypoetry/cache"
        ])
    }

    func testBuildFilesAreNotSelectedWhileXcodeIsOpen() throws {
        try make("Library/Developer/Xcode/DerivedData/App-abc")

        let files = DeveloperFileScanner(home: home).files(isRunning: { $0 == "com.apple.dt.Xcode" })

        XCTAssertEqual(files.first?.caution, "Xcode or a build is running")
        XCTAssertTrue(
            DeveloperFileScanner.runningProcessNames().contains(ProcessInfo.processInfo.processName),
            "Lists this user's processes, including this one"
        )
    }

    func testEveryListedFolderMayBeMovedToTheTrash() throws {
        try make("Library/Developer/Xcode/DerivedData/App-abc")
        try make("Library/Developer/Xcode/iOS DeviceSupport/17.0")
        try make(".npm/_cacache/index-v5")
        let scanner = DeveloperFileScanner(home: home)
        let policy = TrashPolicy(allowedDirectories: scanner.allowedDirectories)

        let files = scanner.files()

        XCTAssertEqual(files.count, 3)
        for file in files {
            XCTAssertNil(policy.refusal(for: file.path), file.path)
        }
        XCTAssertEqual(
            policy.refusal(for: home.appendingPathComponent("Library/Developer/Xcode/DerivedData/App-abc").path),
            .outsideScannedFolders,
            "Only the listed folders themselves qualify"
        )
    }

    func testDoesNotFollowALinkedFolder() throws {
        let outside = home.appendingPathComponent("Outside")
        try make("Outside")
        try FileManager.default.createDirectory(
            at: home.appendingPathComponent("Library/Caches"), withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(
            at: home.appendingPathComponent("Library/Caches/Homebrew"),
            withDestinationURL: outside
        )

        XCTAssertTrue(DeveloperFileScanner(home: home).files().isEmpty)
    }
}

extension Process {
    /// A program still being checked by macOS may never read EOF.
    func endTestProgram(input: Pipe, file: StaticString = #filePath, line: UInt = #line) {
        input.fileHandleForWriting.closeFile()
        if isRunning { terminate() }
        let deadline = DispatchTime.now() + 5
        while isRunning && DispatchTime.now() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        XCTAssertFalse(isRunning, "Test program did not exit", file: file, line: line)
    }
}
