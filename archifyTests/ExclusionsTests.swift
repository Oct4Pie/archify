import Foundation
import XCTest

final class ExclusionsTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var root: URL!

    override func setUpWithError() throws {
        suiteName = "ExclusionsTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ExclusionsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: root)
    }

    private func makeApp(_ name: String, identifier: String?) throws -> String {
        let contents = root.appendingPathComponent("\(name).app/Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        var info: [String: Any] = ["CFBundleName": name]
        info["CFBundleIdentifier"] = identifier
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"))
        return contents.deletingLastPathComponent().path
    }

    func testExcludedAppIsRememberedByIdentifierAcrossInstances() throws {
        let path = try makeApp("Sample", identifier: "com.Example.Sample")
        let exclusions = Exclusions(defaults: defaults)
        XCTAssertTrue(exclusions.exclude(applicationAt: path))

        let reloaded = Exclusions(defaults: defaults)
        XCTAssertEqual(reloaded.apps, [Exclusions.ExcludedApp(id: "com.example.sample", name: "Sample")])
        XCTAssertTrue(reloaded.isExcluded(bundleIdentifier: "com.example.SAMPLE"))
        XCTAssertFalse(reloaded.isExcluded(bundleIdentifier: nil))

        reloaded.include(bundleIdentifier: "com.example.Sample")
        XCTAssertTrue(Exclusions(defaults: defaults).apps.isEmpty)
    }

    func testEveryCopyOfAnExcludedAppIsExcluded() throws {
        let original = try makeApp("Sample", identifier: "com.example.sample")
        let copy = try makeApp("Sample copy", identifier: "com.example.sample")
        let other = try makeApp("Other", identifier: "com.example.other")
        let exclusions = Exclusions(defaults: defaults)
        exclusions.exclude(applicationAt: original)

        let identifiers = exclusions.appIdentifiers
        XCTAssertTrue(Exclusions.isExcluded(applicationAt: copy, in: identifiers))
        XCTAssertFalse(Exclusions.isExcluded(applicationAt: other, in: identifiers))
    }

    func testAppWithoutIdentifierCannotBeExcluded() throws {
        let path = try makeApp("Unnamed", identifier: nil)
        let exclusions = Exclusions(defaults: defaults)
        XCTAssertFalse(exclusions.exclude(applicationAt: path))
        XCTAssertTrue(exclusions.apps.isEmpty)
        XCTAssertFalse(Exclusions.isExcluded(applicationAt: path, in: ["unnamed"]))
    }

    func testIgnoredLeftoversAreStoredLowercasedAndCanBeRestored() {
        let exclusions = Exclusions(defaults: defaults)
        exclusions.ignoreLeftover("com.Example.Gone")
        exclusions.ignoreLeftover("com.example.gone")
        XCTAssertEqual(Exclusions(defaults: defaults).ignoredLeftovers, ["com.example.gone"])

        exclusions.restoreLeftover("COM.example.gone")
        XCTAssertTrue(Exclusions(defaults: defaults).ignoredLeftovers.isEmpty)
    }
}
