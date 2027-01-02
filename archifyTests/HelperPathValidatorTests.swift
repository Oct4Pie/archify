import Foundation
import XCTest

final class HelperPathValidatorTests: XCTestCase {
    private var sandboxURL: URL!
    private var allowedURL: URL!
    private var outsideURL: URL!
    private var validator: HelperPathValidator!

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("archify-tests-\(UUID().uuidString)", isDirectory: true)
        sandboxURL = base
        allowedURL = base.appendingPathComponent("Applications", isDirectory: true)
        outsideURL = base.appendingPathComponent("Outside", isDirectory: true)

        try FileManager.default.createDirectory(
            at: allowedURL,
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: outsideURL,
            withIntermediateDirectories: true
        )

        validator = HelperPathValidator(allowedDirectories: [allowedURL.path])
    }

    override func tearDownWithError() throws {
        if let sandboxURL {
            try? FileManager.default.removeItem(at: sandboxURL)
        }
    }

    func testRejectsAllowlistedRootItselfAndPrefixSibling() throws {
        XCTAssertNil(validator.allowedPath(allowedURL.path))

        let sibling = sandboxURL.appendingPathComponent("ApplicationsEvil", isDirectory: true)
        let app = sibling.appendingPathComponent("Fake.app", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)

        XCTAssertNil(validator.allowedPath(app.path))
        XCTAssertNil(validator.applicationPath(app.path))
    }

    func testAcceptsApplicationDirectoryInsideAllowedRoot() throws {
        let app = allowedURL.appendingPathComponent("Example.app", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)

        XCTAssertEqual(
            validator.applicationPath(app.path),
            app.standardized.resolvingSymlinksInPath().path
        )
    }

    func testRejectsAnAppInsideAnotherApp() throws {
        let outer = allowedURL.appendingPathComponent("Outer.app", isDirectory: true)
        let inner = outer.appendingPathComponent("Contents/Applications/Inner.app", isDirectory: true)
        let folder = allowedURL.appendingPathComponent("Utilities/Tool.app", isDirectory: true)
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        XCTAssertNil(validator.applicationPath(inner.path))
        XCTAssertNotNil(validator.applicationPath(folder.path), "Apps in an ordinary folder are fine")
    }

    func testRejectsNonApplicationDirectoryForApplicationOperation() throws {
        let directory = allowedURL.appendingPathComponent("Example", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        XCTAssertNil(validator.applicationPath(directory.path))
    }

    func testAcceptsLanguageResourceOnlyInsideApplicationBundle() throws {
        let language = allowedURL
            .appendingPathComponent("Example.app", isDirectory: true)
            .appendingPathComponent("Contents/Resources/fr.lproj", isDirectory: true)
        try FileManager.default.createDirectory(at: language, withIntermediateDirectories: true)

        XCTAssertEqual(
            validator.languageResourcePath(language.path),
            language.standardized.resolvingSymlinksInPath().path
        )

        let looseLanguage = allowedURL.appendingPathComponent("fr.lproj", isDirectory: true)
        try FileManager.default.createDirectory(at: looseLanguage, withIntermediateDirectories: true)
        XCTAssertNil(validator.languageResourcePath(looseLanguage.path))
    }

    func testRejectsBaseLocalizationAtPrivilegedBoundary() throws {
        let baseLanguage = allowedURL
            .appendingPathComponent("Example.app", isDirectory: true)
            .appendingPathComponent(
                "Contents/Resources/Base.lproj",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: baseLanguage,
            withIntermediateDirectories: true
        )

        XCTAssertNil(
            validator.languageResourceTarget(baseLanguage.path)
        )
    }

    func testRejectsSymlinkedIntermediateComponent() throws {
        let realApp = allowedURL
            .appendingPathComponent("Real.app", isDirectory: true)
        let resources = realApp
            .appendingPathComponent("Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(
            at: resources,
            withIntermediateDirectories: true
        )
        let language = resources.appendingPathComponent(
            "fr.lproj",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: language,
            withIntermediateDirectories: true
        )

        let aliasApp = allowedURL.appendingPathComponent(
            "Alias.app",
            isDirectory: true
        )
        try FileManager.default.createSymbolicLink(
            atPath: aliasApp.path,
            withDestinationPath: realApp.path
        )

        XCTAssertNil(
            validator.languageResourceTarget(
                aliasApp
                    .appendingPathComponent(
                        "Contents/Resources/fr.lproj",
                        isDirectory: true
                    )
                    .path
            )
        )
    }

    func testRemovingOfferedLanguageFolderKeepsSignedAppValid() throws {
        let appURL = allowedURL.appendingPathComponent("Signed.app", isDirectory: true)
        let contentsURL = appURL.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(
            at: contentsURL.appendingPathComponent("MacOS", isDirectory: true),
            withIntermediateDirectories: true
        )
        try FileManager.default.copyItem(
            atPath: "/usr/bin/true",
            toPath: contentsURL.appendingPathComponent("MacOS/Runner").path
        )
        try PropertyListSerialization.data(
            fromPropertyList: [
                "CFBundleExecutable": "Runner",
                "CFBundleIdentifier": "test.archify.languages",
                "CFBundlePackageType": "APPL"
            ],
            format: .xml,
            options: 0
        ).write(to: contentsURL.appendingPathComponent("Info.plist"))
        for language in ["en", "fr"] {
            let folder = contentsURL.appendingPathComponent(
                "Resources/\(language).lproj",
                isDirectory: true
            )
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("\"k\" = \"v\";".utf8)
                .write(to: folder.appendingPathComponent("Localizable.strings"))
        }
        XCTAssertEqual(runCodesign(["--force", "--sign", "-", appURL.path]), 0)
        XCTAssertEqual(runCodesign(["--verify", "--deep", "--strict", appURL.path]), 0)

        // Discovery offers the folder because codesign seals .lproj as optional.
        let offered = try XCTUnwrap(
            LanguageResourceDiscovery()
                .languageResources(inApplication: appURL.path)["fr"]?
                .first
        )
        let target = try XCTUnwrap(validator.languageResourceTarget(offered))
        XCTAssertNil(try remover().remove([target], fromApplication: appURL.path))

        XCTAssertFalse(FileManager.default.fileExists(atPath: offered))
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: contentsURL.appendingPathComponent("Resources/en.lproj").path
            )
        )
        XCTAssertEqual(runCodesign(["--verify", "--deep", "--strict", appURL.path]), 0)
    }

    private func runCodesign(_ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        } catch {
            return -1
        }
    }

    private func remover() throws -> SecureDirectoryRemover {
        let staging = sandboxURL.appendingPathComponent("Staging", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        return SecureDirectoryRemover(staging: staging)
    }

    private func makeLanguages(_ names: [String]) throws -> (app: String, targets: [ValidatedHelperPath]) {
        let app = allowedURL.appendingPathComponent("Example.app", isDirectory: true)
        let targets = try names.map { name -> ValidatedHelperPath in
            let folder = app.appendingPathComponent("Contents/Resources/\(name).lproj", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(name.utf8).write(to: folder.appendingPathComponent("a.strings"))
            return try XCTUnwrap(validator.languageResourceTarget(folder.path))
        }
        return (app.path, targets)
    }

    private func languages(_ app: String) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: app + "/Contents/Resources").sorted()
    }

    func testAReplacementLanguageFolderChangesTheReview() throws {
        let (app, targets) = try makeLanguages(["fr"])
        let revision = try XCTUnwrap(AppRevision(path: app))
        let original = try XCTUnwrap(targets.first)
        let reviewed = revision.includingLanguages([original.identity])
        try FileManager.default.moveItem(atPath: original.path, toPath: original.path + ".old")
        try FileManager.default.createDirectory(atPath: original.path, withIntermediateDirectories: false)
        let replacement = try XCTUnwrap(validator.languageResourceTarget(original.path))
        XCTAssertNotEqual(replacement.identity, original.identity)
        let current = try XCTUnwrap(AppRevision(path: app))
        XCTAssertEqual(current, revision)
        XCTAssertEqual(current.includingLanguages([original.identity]), reviewed)
        XCTAssertNotEqual(current.includingLanguages([replacement.identity]), reviewed)
    }

    func testALockedFileDoesNotStopALanguageHalfway() throws {
        let (app, targets) = try makeLanguages(["de", "fr"])
        let locked = app + "/Contents/Resources/fr.lproj/a.strings"
        XCTAssertEqual(chflags(locked, UInt32(UF_IMMUTABLE)), 0)
        let remover = try remover()

        XCTAssertNil(remover.remove(targets, fromApplication: app))

        XCTAssertEqual(try languages(app), [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: remover.staging.path), [])
    }

    func testAllLanguagesComeBackWhenOneCannotGo() throws {
        let (app, targets) = try makeLanguages(["de", "es", "fr"])
        // Another folder has the last one's name by now.
        let last = app + "/Contents/Resources/fr.lproj"
        try FileManager.default.moveItem(atPath: last, toPath: last + "-old")
        try FileManager.default.createDirectory(atPath: last, withIntermediateDirectories: false)
        let remover = try remover()

        XCTAssertEqual(remover.remove(targets, fromApplication: app), SecureDirectoryRemover.appChangedMessage)

        XCTAssertEqual(try languages(app), ["de.lproj", "es.lproj", "fr.lproj", "fr.lproj-old"])
        XCTAssertEqual(try String(contentsOfFile: app + "/Contents/Resources/de.lproj/a.strings", encoding: .utf8), "de")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: remover.staging.path), [])
    }

    func testAnUpdateDuringARemovalKeepsEveryLanguage() throws {
        let (app, targets) = try makeLanguages(["de", "fr"])
        let info = URL(fileURLWithPath: app + "/Contents/Info.plist")
        try Data("one".utf8).write(to: info)
        let revision = try XCTUnwrap(AppRevision(path: app))

        let error = try remover().remove(targets, fromApplication: app) {
            try? Data("version two".utf8).write(to: info)
            return AppRevision(path: app) == revision
        }

        XCTAssertEqual(error, SecureDirectoryRemover.appChangedMessage)
        XCTAssertEqual(try languages(app), ["de.lproj", "fr.lproj"])
    }

    /// A removal that stops right after the first folder is out, as when the
    /// Mac turns off.
    private func interruptedRemoval() throws -> (app: String, remover: SecureDirectoryRemover, place: URL) {
        let (app, targets) = try makeLanguages(["de", "fr"])
        let remover = try remover()
        let copy = sandboxURL.appendingPathComponent("Interrupted", isDirectory: true)
        // What is on the disk at the end of the removal, before it is done.
        XCTAssertNotNil(remover.remove(targets, fromApplication: app) {
            let name = try! FileManager.default.contentsOfDirectory(atPath: remover.staging.path)[0]
            XCTAssertEqual(try? self.languages(app), [])
            try? FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
            try? FileManager.default.copyItem(
                at: remover.staging.appendingPathComponent(name + "/removal.plist"), to: copy.appendingPathComponent("removal.plist")
            )
            return false
        })
        XCTAssertEqual(try languages(app), ["de.lproj", "fr.lproj"])
        let place = remover.staging.appendingPathComponent(SecureDirectoryRemover.stagingPrefix + "test", isDirectory: true)
        try FileManager.default.moveItem(at: copy, to: place)
        XCTAssertEqual(rename(app + "/Contents/Resources/de.lproj", place.path + "/0"), 0)
        return (app, remover, place)
    }

    func testAnInterruptedRemovalIsPutBack() throws {
        let (app, remover, place) = try interruptedRemoval()
        XCTAssertEqual(SecureDirectoryRemover.interruptedApplication(at: place), app)

        remover.recoverLeftovers()

        XCTAssertEqual(try languages(app), ["de.lproj", "fr.lproj"])
        XCTAssertEqual(try String(contentsOfFile: app + "/Contents/Resources/de.lproj/a.strings", encoding: .utf8), "de")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: remover.staging.path), [])
    }

    func testANewLanguageFolderDoesNotEraseTheInterruptedOne() throws {
        let (app, remover, place) = try interruptedRemoval()
        let folder = URL(fileURLWithPath: app + "/Contents/Resources/de.lproj")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data("new".utf8).write(to: folder.appendingPathComponent("a.strings"))
        XCTAssertFalse(SecureDirectoryRemover.recover(at: place))
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("a.strings"), encoding: .utf8), "new")
        XCTAssertEqual(try String(contentsOf: place.appendingPathComponent("0/a.strings"), encoding: .utf8), "de")
        try FileManager.default.removeItem(at: folder)
        remover.recoverLeftovers()
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("a.strings"), encoding: .utf8), "de")
    }

    func testAnUnreadableRemovalStillNeedsAttention() throws {
        let (_, _, place) = try interruptedRemoval()
        try Data("cut short".utf8).write(to: place.appendingPathComponent("removal.plist"))
        XCTAssertFalse(SecureDirectoryRemover.recover(at: place))
        XCTAssertNotNil(InterruptedWork.application(at: place))
    }

    func testAnInterruptedRemovalIsPutBackInARenamedApp() throws {
        let (app, remover, _) = try interruptedRemoval()
        XCTAssertEqual(rename(app, app + "-2"), 0)
        remover.recoverLeftovers()
        XCTAssertEqual(try languages(app + "-2"), ["de.lproj", "fr.lproj"])
    }

    func testAnInterruptedRemovalIsKeptUntilItsDiskIsBack() throws {
        let (app, remover, place) = try interruptedRemoval()
        let suite = UserDefaults.testSuiteName()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removeTestSuite(named: suite) }
        let registry = TransactionRegistry(defaults: defaults)
        registry.add(place)

        let away = remover.staging.path + "-away"
        XCTAssertEqual(rename(remover.staging.path, away), 0)
        ApplicationThinner.recoverRegisteredWork(registry.paths, in: registry)
        XCTAssertEqual(registry.paths, [place.path])
        XCTAssertEqual(try languages(app), ["fr.lproj"])

        XCTAssertEqual(rename(away, remover.staging.path), 0)
        ApplicationThinner.recoverRegisteredWork(registry.paths, in: registry)
        XCTAssertEqual(registry.paths, [])
        XCTAssertEqual(try languages(app), ["de.lproj", "fr.lproj"])
    }

    func testWhatCannotGoBackNowIsKept() throws {
        let (app, remover, place) = try interruptedRemoval()
        let resources = app + "/Contents/Resources"
        XCTAssertEqual(chmod(resources, 0o555), 0)
        remover.recoverLeftovers()
        let removal = remover.remove([], fromApplication: app)
        XCTAssertEqual(chmod(resources, 0o755), 0)

        XCTAssertEqual(removal, ApplicationThinner.interruptedChangeMessage)
        XCTAssertTrue(FileManager.default.fileExists(atPath: place.path + "/0/a.strings"))
        remover.recoverLeftovers()
        XCTAssertEqual(try languages(app), ["de.lproj", "fr.lproj"])
    }

    func testAnAppOpenedDuringARemovalKeepsItsLanguages() throws {
        let (app, targets) = try makeLanguages(["de", "fr"])
        var remover = try remover()
        remover.isRunning = { _, patience in patience == 0 }
        XCTAssertEqual(remover.remove(targets, fromApplication: app), ApplicationThinner.runningMessage)
        XCTAssertEqual(try languages(app), ["de.lproj", "fr.lproj"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: remover.staging.path), [])
    }

    func testLeftoverLanguagesAreDeletedLater() throws {
        let remover = try remover()
        let left = remover.staging.appendingPathComponent(SecureDirectoryRemover.stagingPrefix + "x/0/deep")
        let other = remover.staging.appendingPathComponent("other")
        for folder in [left, other] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }

        remover.recoverLeftovers()

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: remover.staging.path), ["other"])
    }

    func testSecureDirectoryRemoverDeletesTargetWithoutFollowingSymlinks()
        throws
    {
        let language = allowedURL
            .appendingPathComponent("Example.app", isDirectory: true)
            .appendingPathComponent(
                "Contents/Resources/fr.lproj",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: language,
            withIntermediateDirectories: true
        )
        let nested = language.appendingPathComponent(
            "Nested",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: nested,
            withIntermediateDirectories: true
        )
        try Data("hello".utf8).write(
            to: nested.appendingPathComponent("Localizable.strings")
        )

        let outsideFile = outsideURL.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: outsideFile)
        try FileManager.default.createSymbolicLink(
            atPath: language.appendingPathComponent("outside-link").path,
            withDestinationPath: outsideFile.path
        )

        let target = try XCTUnwrap(
            validator.languageResourceTarget(language.path)
        )
        XCTAssertNil(try remover().remove([target], fromApplication: allowedURL.path + "/Example.app"))
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: language.path)
        )
        XCTAssertEqual(
            try String(contentsOf: outsideFile, encoding: .utf8),
            "keep"
        )
    }

    func testRejectsApplicationSymlinkEscapingAllowedRoot() throws {
        let outsideApp = outsideURL.appendingPathComponent("Escape.app", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideApp, withIntermediateDirectories: true)

        let link = allowedURL.appendingPathComponent("Escape.app")
        try FileManager.default.createSymbolicLink(
            atPath: link.path,
            withDestinationPath: outsideApp.path
        )

        XCTAssertNil(validator.allowedPath(link.path))
        XCTAssertNil(validator.applicationPath(link.path))
    }

    func testRejectsLanguageResourceSymlinkEscapingAllowedRoot() throws {
        let appResources = allowedURL
            .appendingPathComponent("Example.app/Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: appResources, withIntermediateDirectories: true)

        let outsideLanguage = outsideURL.appendingPathComponent("fr.lproj", isDirectory: true)
        try FileManager.default.createDirectory(
            at: outsideLanguage,
            withIntermediateDirectories: true
        )

        let link = appResources.appendingPathComponent("fr.lproj")
        try FileManager.default.createSymbolicLink(
            atPath: link.path,
            withDestinationPath: outsideLanguage.path
        )

        XCTAssertNil(validator.languageResourcePath(link.path))
    }
}

final class PrivilegedTrashTests: XCTestCase {
    private var root: URL!
    private var applications: URL!
    private var daemons: URL!
    private var support: URL!
    private var home: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrivilegedTrashTests-\(UUID().uuidString)", isDirectory: true)
        applications = root.appendingPathComponent("Applications", isDirectory: true)
        daemons = root.appendingPathComponent("LaunchDaemons", isDirectory: true)
        support = root.appendingPathComponent("Application Support", isDirectory: true)
        home = root.appendingPathComponent("home", isDirectory: true)
        for directory in [applications!, daemons!, support!, home.appendingPathComponent(".Trash")] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private var roots: [(path: String, kind: PrivilegedTrashRules.Kind)] {
        [
            (applications.path, .application),
            (daemons.path, .launchdJob(isDaemon: true)),
            (support.path, .libraryItem)
        ]
    }

    private func target(_ url: URL, excluding: String? = nil) -> PrivilegedTrashRules.Kind? {
        PrivilegedTrashRules.target(for: url.path, excludedApplication: excluding, roots: roots)?.kind
    }

    private func makeApp(_ url: URL, identifier: String) throws {
        let contents = url.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let info = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleIdentifier": identifier], format: .xml, options: 0
        )
        try info.write(to: contents.appendingPathComponent("Info.plist"))
    }

    func testAcceptsAppsAndInstalledItemsOnly() throws {
        let app = applications.appendingPathComponent("Example.app")
        let foldered = applications.appendingPathComponent("Suite/Tool.app")
        let tooDeep = applications.appendingPathComponent("Suite/More/Deep.app")
        let inside = app.appendingPathComponent("Contents")
        let notApp = applications.appendingPathComponent("Readme.txt")
        let daemon = daemons.appendingPathComponent("com.example.daemon.plist")
        let daemonFolder = daemons.appendingPathComponent("com.example.folder.plist")
        let supportItem = support.appendingPathComponent("Example")
        try makeApp(app, identifier: "com.example.App")
        try makeApp(foldered, identifier: "com.example.Tool")
        try makeApp(tooDeep, identifier: "com.example.Deep")
        try Data().write(to: notApp)
        try Data().write(to: daemon)
        try FileManager.default.createDirectory(at: daemonFolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: supportItem, withIntermediateDirectories: true)

        XCTAssertEqual(target(app), .application)
        XCTAssertEqual(target(foldered), .application)
        XCTAssertNil(target(tooDeep))
        XCTAssertNil(target(inside))
        XCTAssertNil(target(notApp))
        XCTAssertEqual(target(daemon), .launchdJob(isDaemon: true))
        XCTAssertNil(target(daemonFolder))
        XCTAssertEqual(target(supportItem), .libraryItem)
        XCTAssertNil(target(supportItem.appendingPathComponent("nested")))
        XCTAssertNil(target(root.appendingPathComponent("elsewhere")))
    }

    func testRefusesMacOSArchifyAndLinkedItems() throws {
        let apple = applications.appendingPathComponent("Safari.app")
        let archify = applications.appendingPathComponent("Archify.app")
        let appleDaemon = daemons.appendingPathComponent("com.apple.example.plist")
        let ownHelper = daemons.appendingPathComponent("com.oct4pie.archify.helper.plist")
        let link = support.appendingPathComponent("Linked")
        try makeApp(apple, identifier: "com.apple.Safari")
        try makeApp(archify, identifier: "com.oct4pie.archify")
        try Data().write(to: appleDaemon)
        try Data().write(to: ownHelper)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: home)

        XCTAssertNil(target(apple))
        XCTAssertNil(target(archify, excluding: archify.path))
        XCTAssertNil(target(appleDaemon))
        XCTAssertNil(target(ownHelper))
        XCTAssertNil(target(link.appendingPathComponent(".Trash")))
        XCTAssertEqual(
            PrivilegedTrashRules.enclosingApplication(of: "/Applications/Archify.app/Contents/MacOS/helper"),
            "/Applications/Archify.app"
        )
    }

    func testAcceptsApplesAppStoreAppsButNeverArchify() throws {
        let pages = applications.appendingPathComponent("Pages.app")
        let archify = applications.appendingPathComponent("Archify.app")
        try makeApp(pages, identifier: "com.apple.iWork.Pages")
        try makeApp(archify, identifier: "com.oct4pie.archify")
        for app in [pages, archify] {
            let receipt = app.appendingPathComponent("Contents/_MASReceipt")
            try FileManager.default.createDirectory(at: receipt, withIntermediateDirectories: true)
            try Data("receipt".utf8).write(to: receipt.appendingPathComponent("receipt"))
        }

        XCTAssertEqual(target(pages), .application)
        XCTAssertNil(target(archify))
    }

    func testMovesIntoTheUsersTrashWithoutReplacingAnything() throws {
        let item = support.appendingPathComponent("Example")
        try FileManager.default.createDirectory(at: item, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: home.appendingPathComponent(".Trash/Example"),
            withIntermediateDirectories: true
        )
        let validated = try XCTUnwrap(PrivilegedTrashRules.target(for: item.path, excludedApplication: nil, roots: roots))

        let result = SecureTrashMover().move(validated.target, toTrashOfUser: getuid(), homeDirectory: home.path)

        XCTAssertEqual(result, .moved(home.appendingPathComponent(".Trash/Example 2").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: item.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: home.appendingPathComponent(".Trash/Example").path))
    }

    func testRefusesATrashThatIsALinkOrBelongsToSomeoneElse() throws {
        let item = support.appendingPathComponent("Example")
        try FileManager.default.createDirectory(at: item, withIntermediateDirectories: true)
        let validated = try XCTUnwrap(PrivilegedTrashRules.target(for: item.path, excludedApplication: nil, roots: roots))

        // Someone else's Trash.
        XCTAssertNil(SecureTrashMover.openTrash(ofUser: getuid() + 1, homeDirectory: home.path))

        // A Trash that points elsewhere.
        try FileManager.default.removeItem(at: home.appendingPathComponent(".Trash"))
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent(".Trash"), withDestinationURL: daemons)
        let result = SecureTrashMover().move(validated.target, toTrashOfUser: getuid(), homeDirectory: home.path)

        if case .moved = result { XCTFail("Moved through a linked Trash") }
        XCTAssertTrue(FileManager.default.fileExists(atPath: item.path))
    }

    func testRefusesAnItemReplacedAfterValidation() throws {
        let item = support.appendingPathComponent("Example")
        try FileManager.default.createDirectory(at: item, withIntermediateDirectories: true)
        let validated = try XCTUnwrap(PrivilegedTrashRules.target(for: item.path, excludedApplication: nil, roots: roots))
        try FileManager.default.removeItem(at: item)
        try FileManager.default.createDirectory(at: item, withIntermediateDirectories: true)

        let result = SecureTrashMover().move(validated.target, toTrashOfUser: getuid(), homeDirectory: home.path)

        if case .moved = result { XCTFail("Moved a replaced item") }
        XCTAssertTrue(FileManager.default.fileExists(atPath: item.path))
    }

    func testRefusesMacOSItemsWithoutAppleNames() throws {
        let macOS = support.appendingPathComponent("CrashReporter")
        let vendor = support.appendingPathComponent("Example")
        let locked = support.appendingPathComponent("Locked")
        for directory in [macOS, vendor, locked] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        XCTAssertEqual(chflags(locked.path, UInt32(UF_IMMUTABLE)), 0)
        defer { chflags(locked.path, 0) }

        XCTAssertNil(target(macOS))
        XCTAssertNil(target(locked))
        XCTAssertEqual(target(vendor), .libraryItem)
    }

    func testChecksTheIdentifierOfAppsWhereverTheyAre() throws {
        let renamed = applications.appendingPathComponent("Renamed.app")
        let wrapped = applications.appendingPathComponent("Phone Game.app")
        let unreadable = applications.appendingPathComponent("Empty.app")
        try makeApp(renamed, identifier: "com.oct4pie.archify")
        let inner = wrapped.appendingPathComponent("Wrapper/Game.app")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleIdentifier": "com.example.game"], format: .xml, options: 0
        ).write(to: inner.appendingPathComponent("Info.plist"))
        try FileManager.default.createSymbolicLink(
            atPath: wrapped.appendingPathComponent("WrappedBundle").path,
            withDestinationPath: "Wrapper/Game.app"
        )
        try FileManager.default.createDirectory(at: unreadable, withIntermediateDirectories: true)

        XCTAssertNil(target(renamed))
        XCTAssertEqual(target(wrapped), .application)
        XCTAssertNil(target(unreadable))
    }

    func testStopsNothingWhenTheMoveCannotHappen() throws {
        let item = daemons.appendingPathComponent("com.example.daemon.plist")
        try Data().write(to: item)
        let validated = try XCTUnwrap(PrivilegedTrashRules.target(for: item.path, excludedApplication: nil, roots: roots))
        try FileManager.default.removeItem(at: home.appendingPathComponent(".Trash"))

        var stopped = false
        let result = SecureTrashMover().move(validated.target, toTrashOfUser: getuid(), homeDirectory: home.path) {
            stopped = true
        }

        if case .moved = result { XCTFail("Moved without a Trash") }
        XCTAssertFalse(stopped)
    }

    func testTrashNamesAvoidClashes() {
        XCTAssertEqual(Array(SecureTrashMover.trashNames(for: "Example.app").prefix(3)), ["Example.app", "Example 2.app", "Example 3.app"])
        XCTAssertEqual(Array(SecureTrashMover.trashNames(for: "Folder").prefix(2)), ["Folder", "Folder 2"])
    }
}
