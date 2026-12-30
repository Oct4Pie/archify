import Foundation
import XCTest

final class AppFootprintScannerTests: XCTestCase {
    private var root: URL!
    private var home: URL!
    private var system: URL!
    private var applications: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppFootprintTests-\(UUID().uuidString)", isDirectory: true)
        home = root.appendingPathComponent("home/Library", isDirectory: true)
        system = root.appendingPathComponent("Library", isDirectory: true)
        applications = root.appendingPathComponent("Applications", isDirectory: true)
        try FileManager.default.createDirectory(at: applications, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        // Restore permissions changed by a test so the folder can be removed.
        if let enumerator = FileManager.default.enumerator(atPath: root.path) {
            for case let path as String in enumerator {
                chmod(root.appendingPathComponent(path).path, 0o755)
            }
        }
        try? FileManager.default.removeItem(at: root)
    }

    private var scanner: AppFootprintScanner {
        AppFootprintScanner(homeLibrary: home, systemLibrary: system, lastUsedDate: { _ in nil })
    }

    @discardableResult
    private func makeApp(
        _ name: String,
        identifier: String?,
        executable: String? = nil,
        displayName: String? = nil
    ) throws -> InstalledApplication {
        let app = applications.appendingPathComponent("\(name).app", isDirectory: true)
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        var info: [String: Any] = ["CFBundleExecutable": executable ?? name]
        info["CFBundleIdentifier"] = identifier
        info["CFBundleDisplayName"] = displayName
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"))
        return scanner.application(atPath: app.path)
    }

    private func make(_ path: String, in library: URL, directory: Bool = false, contents: Data = Data()) throws {
        let url = library.appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: directory ? url : url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if !directory {
            try contents.write(to: url)
        }
    }

    private func related(_ apps: [InstalledApplication]) -> [String: [String: FootprintConfidence]] {
        scanner.relatedItems(for: apps).mapValues { items in
            Dictionary(uniqueKeysWithValues: items.map {
                (String($0.path.dropFirst(root.path.count + 1)), $0.confidence)
            })
        }
    }

    func testIdentifierEntriesBelongToTheMostSpecificInstalledApp() throws {
        let app = try makeApp("Example", identifier: "com.example.App")
        let pro = try makeApp("Example Pro", identifier: "com.example.App.Pro")
        try make("Preferences/com.example.App.plist", in: home)
        try make("Preferences/com.example.App.Pro.plist", in: home)
        try make("Preferences/com.example.App.helper.plist", in: home)
        try make("Preferences/com.example.Application.plist", in: home)
        try make("Preferences/ByHost/com.example.App.0A1B2C3D-0000-0000-0000-000000000000.plist", in: home)
        try make("Caches/com.example.App", in: home, directory: true)
        try make("Saved Application State/com.example.App.savedState", in: home, directory: true)

        let result = related([app, pro])

        XCTAssertEqual(Set(result[app.path]?.keys ?? [:].keys), [
            "home/Library/Preferences/com.example.App.plist",
            "home/Library/Preferences/com.example.App.helper.plist",
            "home/Library/Preferences/ByHost/com.example.App.0A1B2C3D-0000-0000-0000-000000000000.plist",
            "home/Library/Caches/com.example.App",
            "home/Library/Saved Application State/com.example.App.savedState"
        ])
        XCTAssertEqual(Set(result[pro.path]?.keys ?? [:].keys), [
            "home/Library/Preferences/com.example.App.Pro.plist"
        ])
        // Part of the identifier matches, so it may be another app's.
        for (path, confidence) in result[app.path] ?? [:] {
            XCTAssertEqual(confidence, path.hasSuffix("helper.plist") ? .related : .exact, path)
        }
    }

    func testNameMatchesAreMarkedAndGenericNamesAreIgnored() throws {
        let app = try makeApp("Sketchbook", identifier: "com.example.sketchbook")
        let vendorNamed = try makeApp("Google", identifier: "com.example.google")
        try make("Application Support/Sketchbook", in: home, directory: true)
        try make("Application Support/Google", in: home, directory: true)
        try make("Application Support/Sketch", in: home, directory: true)
        // Containers only match by identifier.
        try make("Containers/Sketchbook", in: home, directory: true)

        let result = related([app, vendorNamed])

        XCTAssertEqual(result[app.path], ["home/Library/Application Support/Sketchbook": .name])
        XCTAssertNil(result[vendorNamed.path])
    }

    func testGroupContainersMatchEntitledAppsOnly() throws {
        var word = try makeApp("Word", identifier: "com.example.word")
        var excel = try makeApp("Excel", identifier: "com.example.excel")
        var code = try makeApp("Code", identifier: "com.example.code")
        word.applicationGroups = ["TEAM123456.Office", "TEAM123456.word"]
        excel.applicationGroups = ["TEAM123456.Office"]
        code.applicationGroups = []
        try make("Group Containers/TEAM123456.Office", in: home, directory: true)
        try make("Group Containers/TEAM123456.word", in: home, directory: true)
        try make("Group Containers/TEAM123456.teams", in: home, directory: true)

        let result = related([word, excel, code])

        XCTAssertEqual(result[word.path], [
            "home/Library/Group Containers/TEAM123456.Office": .shared,
            "home/Library/Group Containers/TEAM123456.word": .exact
        ])
        XCTAssertEqual(result[excel.path], ["home/Library/Group Containers/TEAM123456.Office": .shared])
        XCTAssertNil(result[code.path])
    }

    func testItemsClaimedByIdentifierAreNotSharedWithNameMatches() throws {
        let app = try makeApp("Studio", identifier: "com.example.studio")
        let preview = try makeApp("Studio Preview", identifier: "com.example.studio-preview", displayName: "Studio")
        let other = try makeApp("Studio Beta", identifier: "com.example.beta", displayName: "Studio")
        try make("Caches/com.example.studio", in: home, directory: true)
        try make("Caches/Studio", in: home, directory: true)

        let result = related([app, preview, other])

        XCTAssertEqual(result[app.path], [
            "home/Library/Caches/com.example.studio": .exact,
            "home/Library/Caches/Studio": .shared
        ])
        XCTAssertEqual(result[preview.path], ["home/Library/Caches/Studio": .shared])
    }

    func testSharedItemsAreNotCountedInAnAppsTotal() {
        let app = InstalledApplication(
            path: "/Applications/Example.app", name: "Example", bundleIdentifier: "com.example.App",
            version: nil, executableName: nil, alternateNames: [], teamIdentifier: nil,
            vendor: nil, source: .other, lastUsed: nil
        )
        let footprint = AppFootprint(app: app, appType: "Native", architectures: ["arm64"], items: [
            FootprintItem(path: app.path, category: .application, confidence: .exact, size: 100, isComplete: true),
            FootprintItem(path: "/c/own", category: .caches, confidence: .exact, size: 20, isComplete: true),
            FootprintItem(path: "/c/shared", category: .caches, confidence: .shared, size: 1000, isComplete: true),
            FootprintItem(path: "/c/locked", category: .containers, confidence: .exact, size: nil, isComplete: false)
        ])

        XCTAssertEqual(footprint.totalSize, 120)
        XCTAssertEqual(footprint.dataSize, 20)
        XCTAssertEqual(footprint.sharedSize, 1000)
        XCTAssertEqual(footprint.size(of: .caches), 20)
        XCTAssertTrue(footprint.hasUnreadableItems)
    }

    func testOnlyASurelyNewerCopyMakesAnotherOneOlder() {
        func copy(_ version: String?, _ build: String? = nil, opened: TimeInterval? = nil) -> InstalledApplication {
            InstalledApplication(
                path: "/a/\(UUID().uuidString).app", name: "Example", bundleIdentifier: "com.example.App",
                version: version, build: build, executableName: nil, alternateNames: [], teamIdentifier: nil,
                vendor: nil, source: .other, lastUsed: opened.map(Date.init(timeIntervalSince1970:))
            )
        }
        func older(_ copies: [InstalledApplication]) -> [Bool] { copies.map { $0.isOlder(than: copies) } }

        XCTAssertEqual(older([copy("9.3"), copy("9.10"), copy("9.4")]), [true, false, true])
        // The build that was opened last isn't the newest one.
        XCTAssertEqual(older([copy("3.0", "10", opened: 200), copy("3.0", "11", opened: 100)]), [true, false])
        // Nothing says which of these is newer.
        XCTAssertEqual(older([copy("2.0", "7", opened: 100), copy("2.0", "7", opened: 200)]), [false, false])
        XCTAssertEqual(older([copy("2.0"), copy("2.0.0"), copy(nil), copy("2.0 beta"), copy("")]), [false, false, false, false, false])
    }

    func testAnotherCopyElsewhereMakesDataShared() throws {
        let app = try makeApp("Example", identifier: "com.example.App")
        try make("Caches/com.example.App", in: home, directory: true)
        XCTAssertEqual(related([app])[app.path]?.values.map { $0 }, [.exact])
        let copy = InstalledApplication(
            path: "/Volumes/Other/Example.app", name: "Example", bundleIdentifier: "com.example.App", version: nil,
            executableName: nil, alternateNames: [], teamIdentifier: nil, vendor: nil, source: .other, lastUsed: nil
        )
        XCTAssertEqual(related([app, copy])[app.path]?.values.map { $0 }, [.shared])
    }

    func testWebsiteDataIsFoundAtAnyDepth() throws {
        let scanner = AppFootprintScanner()
        for (index, path) in ["IndexedDB/site/data", "Default/IndexedDB/site/data", "a/b/Local Storage/leveldb/1.log", "LocalStorage/x"].enumerated() {
            let folder = "Library/Caches/com.example.App\(index)"
            try make(folder + "/" + path, in: home)
            XCTAssertTrue(scanner.inspect(path: home.appendingPathComponent(folder).path, category: .caches).mayHoldDocuments, path)
        }
        try make("Library/Caches/IndexedDB/data", in: home)
        XCTAssertTrue(scanner.inspect(path: home.appendingPathComponent("Library/Caches/IndexedDB").path, category: .caches).mayHoldDocuments)
        try make("Library/Caches/com.example.Plain/fsCachedData/IndexedDB", in: home)
        XCTAssertFalse(scanner.inspect(path: home.appendingPathComponent("Library/Caches/com.example.Plain").path, category: .caches).mayHoldDocuments)
    }

    func testACacheThatCannotBeReadIsNotPicked() throws {
        let app = try makeApp("Example", identifier: "com.example.App")
        let folder = home.appendingPathComponent("Library/Caches/com.example.App")
        try make("Library/Caches/com.example.App/plain/data", in: home)
        let scanner = AppFootprintScanner()
        func item() throws -> FootprintItem {
            let related = AppFootprintScanner.RelatedItem(path: folder.path, category: .caches, confidence: .exact)
            return try XCTUnwrap(scanner.footprintItems(for: app, related: [related], inspected: [:]).first { $0.category == .caches })
        }
        let before = try item()
        XCTAssertTrue(before.isSafeToPick)

        try make("Library/Caches/com.example.App/closed/IndexedDB/site", in: home)
        let closed = folder.appendingPathComponent("closed").path
        XCTAssertEqual(chmod(closed, 0), 0)
        defer { chmod(closed, 0o755) }
        let after = try item()
        XCTAssertFalse(after.isComplete)
        XCTAssertTrue(after.mayHoldDocuments)
        XCTAssertFalse(after.isSafeToPick)
        XCTAssertNotNil(before.concern(scanner.inspect(path: folder.path, category: .caches)))
    }

    func testAFileWithTwoNamesCountsOnce() throws {
        let folder = home.appendingPathComponent("Library/Caches/com.example.App")
        try make("Library/Caches/com.example.App/a", in: home, contents: Data(count: 100_000))
        let scanner = AppFootprintScanner()
        let single = try XCTUnwrap(scanner.inspect(path: folder.path, category: .caches).size)
        XCTAssertEqual(link(folder.path + "/a", folder.path + "/b"), 0)
        XCTAssertEqual(scanner.inspect(path: folder.path, category: .caches).size, single)
        // Its space stays in use as long as it has a name somewhere else.
        XCTAssertEqual(link(folder.path + "/a", home.path + "/kept"), 0)
        XCTAssertEqual(scanner.inspect(path: folder.path, category: .caches).size, 0)
    }

    func testLooseCacheFilesWithOtherNamesDoNotPromiseFreeSpace() throws {
        let name = "Caches/com.example.Tool"
        try make(name, in: home, contents: Data(repeating: 7, count: 1_200_000))
        let file = home.appendingPathComponent(name).path
        let caches = AppCacheScanner(home: home.deletingLastPathComponent().path, appPath: { _ in nil }, isRunning: { _ in false })
        XCTAssertGreaterThan(try XCTUnwrap(scanner.measure(path: file).size), 0)
        XCTAssertEqual(caches.caches().count, 1)

        XCTAssertEqual(link(file, file + ".copy"), 0)
        XCTAssertEqual(scanner.measure(path: file).size, 0)
        XCTAssertEqual(scanner.measure(path: file + ".copy").size, 0)
        XCTAssertTrue(caches.caches().isEmpty)
    }

    func testAppleAppsGetNoRelatedItems() throws {
        let safari = try makeApp("Safari", identifier: "com.apple.Safari")
        XCTAssertEqual(safari.source, .apple)
        try make("Containers/com.apple.Safari", in: home, directory: true)
        try make("Caches/Safari", in: home, directory: true)

        XCTAssertNil(related([safari])[safari.path])
    }

    func testApplesAppStoreAppsCanBeRemovedButTheirDataIsNotListed() throws {
        let pagesURL = applications.appendingPathComponent("Pages.app/Contents/_MASReceipt", isDirectory: true)
        try FileManager.default.createDirectory(at: pagesURL, withIntermediateDirectories: true)
        try Data("receipt".utf8).write(to: pagesURL.appendingPathComponent("receipt"))
        let pages = try makeApp("Pages", identifier: "com.apple.iWork.Pages")
        try make("Containers/com.apple.iWork.Pages", in: home, directory: true)

        XCTAssertEqual(pages.source, .appStore)
        XCTAssertNil(related([pages])[pages.path])
    }

    func testLaunchItemsMatchWhatTheyRunAndIncludeTheirHelperTool() throws {
        let app = try makeApp("Example", identifier: "com.example.App")
        let helper = system.appendingPathComponent("PrivilegedHelperTools/com.vendor.updater").path
        try make("PrivilegedHelperTools/com.vendor.updater", in: system)
        let daemon: [String: Any] = ["Label": "com.vendor.updater", "Program": helper, "AssociatedBundleIdentifiers": ["com.example.App"]]
        try make(
            "LaunchDaemons/com.vendor.updater.plist", in: system,
            contents: try PropertyListSerialization.data(fromPropertyList: daemon, format: .xml, options: 0)
        )
        let agent: [String: Any] = ["Label": "com.vendor.agent", "ProgramArguments": [app.path + "/Contents/MacOS/Agent", "--run"]]
        try make(
            "LaunchAgents/com.vendor.agent.plist", in: home,
            contents: try PropertyListSerialization.data(fromPropertyList: agent, format: .xml, options: 0)
        )
        let unrelated: [String: Any] = ["Label": "com.other.agent", "Program": "/usr/local/bin/other"]
        try make(
            "LaunchAgents/com.other.agent.plist", in: home,
            contents: try PropertyListSerialization.data(fromPropertyList: unrelated, format: .xml, options: 0)
        )

        XCTAssertEqual(related([app])[app.path], [
            "Library/LaunchDaemons/com.vendor.updater.plist": .exact,
            "Library/PrivilegedHelperTools/com.vendor.updater": .exact,
            "home/Library/LaunchAgents/com.vendor.agent.plist": .exact
        ])
    }

    func testUserLaunchAgentCannotClaimAHelperTool() throws {
        let app = try makeApp("Example", identifier: "com.example.App")
        let helper = system.appendingPathComponent("PrivilegedHelperTools/com.other.helper").path
        try make("PrivilegedHelperTools/com.other.helper", in: system)
        let agent: [String: Any] = ["Label": "com.example.App.agent", "Program": helper]
        try make(
            "LaunchAgents/com.example.App.agent.plist", in: home,
            contents: try PropertyListSerialization.data(fromPropertyList: agent, format: .xml, options: 0)
        )

        XCTAssertEqual(related([app])[app.path], [
            "home/Library/LaunchAgents/com.example.App.agent.plist": .related
        ])
    }

    func testLaunchJobDoesNotMatchAnAppWithASharedPathPrefix() {
        let app = InstalledApplication(
            path: "/Applications/Example.app", name: "Example", bundleIdentifier: "com.example.App",
            version: nil, executableName: nil, alternateNames: [], teamIdentifier: nil,
            vendor: nil, source: .other, lastUsed: nil
        )
        let job = LaunchJob(plist: ["Label": "com.example.Appendix", "Program": "/Applications/Example.app Copy/Contents/MacOS/x"])
        XCTAssertNil(job.confidence(for: app))
        // It can be another app of the same developer.
        XCTAssertEqual(LaunchJob(plist: ["Label": "com.example.App.companion", "Program": "/opt/x"]).confidence(for: app), .related)
        XCTAssertEqual(LaunchJob(plist: ["Label": "com.example.app"]).confidence(for: app), .exact)
        XCTAssertEqual(LaunchJob(plist: ["Label": "x", "Program": "/Applications/Example.app/Contents/x"]).confidence(for: app), .exact)
    }

    func testDocumentsAddedAfterTheReviewKeepAnItem() throws {
        let folder = home.appendingPathComponent("Library/Containers/com.example.App")
        try make("Library/Containers/com.example.App/Data/Library/Caches/a", in: home)
        let scanner = AppFootprintScanner()
        func item(_ found: AppFootprintScanner.Inspection) -> FootprintItem {
            FootprintItem(
                path: folder.path, category: .containers, confidence: .exact, size: found.size,
                isComplete: found.isComplete, mayHoldDocuments: found.mayHoldDocuments
            )
        }
        let before = item(scanner.inspect(path: folder.path, category: .containers))
        XCTAssertNil(before.concern(scanner.inspect(path: folder.path, category: .containers)))
        try make("Library/Containers/com.example.App/Data/Documents/Novel", in: home)
        let now = scanner.inspect(path: folder.path, category: .containers)
        XCTAssertNotNil(before.concern(now))
        // The person was asked about this one.
        XCTAssertNil(item(now).concern(now))
    }

    func testCrashReportsAreMatchedByExecutable() {
        XCTAssertEqual(AppFootprintScanner.executableName(ofReport: "Example_2026-01-01-120000_Mac.ips"), "Example")
        XCTAssertEqual(AppFootprintScanner.executableName(ofReport: "Example-2026-01-01-120000.crash"), "Example")
        XCTAssertNil(AppFootprintScanner.executableName(ofReport: "Example_2026.txt"))
        XCTAssertNil(AppFootprintScanner.executableName(ofReport: "_2026.ips"))
    }

    func testVendorNameComesFromTheDeveloperCertificate() {
        XCTAssertEqual(AppFootprintScanner.vendorName(fromCertificateSummary: "Developer ID Application: Example Inc (ABCDE12345)"), "Example Inc")
        XCTAssertEqual(AppFootprintScanner.vendorName(fromCertificateSummary: "Software Signing"), "Apple")
        XCTAssertNil(AppFootprintScanner.vendorName(fromCertificateSummary: "Apple Mac OS Application Signing"))
        XCTAssertNil(AppFootprintScanner.vendorName(fromCertificateSummary: "Unparseable"))
    }

    func testMeasureReportsUnreadableFoldersAndDoesNotFollowLinks() throws {
        try make("Caches/big/file", in: home, contents: Data(repeating: 1, count: 64 * 1024))
        try FileManager.default.createSymbolicLink(
            atPath: home.appendingPathComponent("Caches/link").path,
            withDestinationPath: home.appendingPathComponent("Caches/big").path
        )
        try make("Caches/locked/file", in: home, contents: Data(repeating: 1, count: 4096))
        chmod(home.appendingPathComponent("Caches/locked").path, 0)

        let measured = scanner.measure(path: home.appendingPathComponent("Caches/big").path)
        XCTAssertGreaterThanOrEqual(measured.size ?? 0, 64 * 1024)
        XCTAssertTrue(measured.isComplete)

        let link = scanner.measure(path: home.appendingPathComponent("Caches/link").path)
        XCTAssertLessThan(link.size ?? .max, 64 * 1024)

        if getuid() != 0 {
            let locked = scanner.measure(path: home.appendingPathComponent("Caches/locked").path)
            XCTAssertNil(locked.size)
        }
    }
}
