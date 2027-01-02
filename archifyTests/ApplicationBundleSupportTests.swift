import Foundation
import XCTest

final class ApplicationCopierTests: XCTestCase {
    private var sandboxURL: URL!
    private var sourceURL: URL!
    private var outputURL: URL!

    override func setUpWithError() throws {
        sandboxURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("archify-copy-\(UUID().uuidString)", isDirectory: true)
        sourceURL = sandboxURL.appendingPathComponent("Source.app", isDirectory: true)
        outputURL = sandboxURL.appendingPathComponent("Output", isDirectory: true)
        try FileManager.default.createDirectory(
            at: sourceURL.appendingPathComponent("Contents/MacOS", isDirectory: true),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: outputURL,
            withIntermediateDirectories: true
        )
        try Data("payload".utf8).write(
            to: sourceURL.appendingPathComponent("Contents/MacOS/Runner")
        )
    }

    override func tearDownWithError() throws {
        if let sandboxURL {
            try? FileManager.default.removeItem(at: sandboxURL)
        }
    }

    func testCopiesApplicationBundleAndRefusesDestinationCollision() throws {
        let copier = ApplicationCopier()
        let copiedPath = try copier.copyApplication(
            from: sourceURL.path,
            toDirectory: outputURL.path
        )
        let copiedURL = URL(fileURLWithPath: copiedPath, isDirectory: true)

        XCTAssertEqual(copiedURL.lastPathComponent, "Source.app")
        XCTAssertEqual(
            try Data(contentsOf: copiedURL.appendingPathComponent("Contents/MacOS/Runner")),
            Data("payload".utf8)
        )
        XCTAssertThrowsError(
            try copier.copyApplication(
                from: sourceURL.path,
                toDirectory: outputURL.path
            )
        )
    }

    /// Some apps ship their folders read-only. The copy must still be
    /// moved into place, keep those permissions, and leave nothing behind.
    func testCopiesAnAppWhoseFoldersAreReadOnly() throws {
        for folder in ["Contents/MacOS", "Contents", ""] {
            XCTAssertEqual(chmod(sourceURL.appendingPathComponent(folder).path, 0o555), 0)
        }
        defer { ApplicationCopier.removeStagingFolder(at: sandboxURL) }

        let copiedPath = try ApplicationCopier().copyApplication(
            from: sourceURL.path,
            toDirectory: outputURL.path
        )

        XCTAssertEqual(
            try Data(contentsOf: URL(fileURLWithPath: copiedPath)
                .appendingPathComponent("Contents/MacOS/Runner")),
            Data("payload".utf8)
        )
        XCTAssertEqual(
            try FileManager.default.attributesOfItem(atPath: copiedPath)[.posixPermissions] as? Int,
            0o555
        )
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: outputURL.path),
            ["Source.app"]
        )
    }

    func testRemovesAStagingFolderWithReadOnlyFolders() throws {
        let staging = outputURL.appendingPathComponent(ApplicationCopier.stagingPrefix + "test")
        let inner = staging.appendingPathComponent("Copy.app/Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        try Data("payload".utf8).write(to: inner.appendingPathComponent("file"))
        XCTAssertEqual(chmod(inner.path, 0o555), 0)
        XCTAssertEqual(chmod(inner.deletingLastPathComponent().path, 0o555), 0)

        ApplicationCopier.removeStagingFolder(at: staging)

        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
    }

    func testKeepBothSavesUnderANewNameWithoutTouchingTheExistingCopy() throws {
        let copier = ApplicationCopier()
        let first = try copier.copyApplication(from: sourceURL.path, toDirectory: outputURL.path)
        let marker = URL(fileURLWithPath: first).appendingPathComponent("Contents/marker")
        try Data("existing".utf8).write(to: marker)

        let second = try copier.copyApplication(
            from: sourceURL.path,
            toDirectory: outputURL.path,
            named: "Source 2.app"
        )

        XCTAssertEqual(URL(fileURLWithPath: second).lastPathComponent, "Source 2.app")
        XCTAssertEqual(try Data(contentsOf: marker), Data("existing".utf8))
        XCTAssertThrowsError(
            try copier.copyApplication(
                from: sourceURL.path,
                toDirectory: outputURL.path,
                named: "Source 2.app"
            )
        )
    }

    func testRejectsInvalidNamesAndDestinationsInsideTheApp() throws {
        let copier = ApplicationCopier()
        for name in ["Source", "../Escape.app", ".app"] {
            XCTAssertThrowsError(
                try copier.copyApplication(
                    from: sourceURL.path,
                    toDirectory: outputURL.path,
                    named: name
                ),
                name
            )
        }
        XCTAssertThrowsError(
            try copier.copyApplication(
                from: sourceURL.path,
                toDirectory: sourceURL.appendingPathComponent("Contents").path
            )
        )
    }

    func testFailedCopyRemovesPartialDestination() throws {
        let fakeDitto = sandboxURL.appendingPathComponent("fake-ditto")
        let script = """
        #!/bin/sh
        for arg in "$@"; do dest="$arg"; done
        mkdir -p "$dest"
        echo partial > "$dest/partial"
        echo "simulated ditto failure" >&2
        exit 42
        """
        try script.write(to: fakeDitto, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: fakeDitto.path
        )

        let copier = ApplicationCopier(dittoURL: fakeDitto)
        XCTAssertThrowsError(
            try copier.copyApplication(
                from: sourceURL.path,
                toDirectory: outputURL.path
            )
        )

        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: outputURL.appendingPathComponent("Source.app").path
            )
        )
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: outputURL.path),
            []
        )
    }

    func testRefusesDestinationsOtherUsersCanChange() throws {
        let copier = ApplicationCopier()
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o777],
            ofItemAtPath: outputURL.path
        )
        XCTAssertThrowsError(
            try copier.copyApplication(from: sourceURL.path, toDirectory: outputURL.path)
        )
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outputURL.path), [])

        // Sticky folders such as /tmp are fine: others cannot rename our entries.
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o1777],
            ofItemAtPath: outputURL.path
        )
        XCTAssertNoThrow(
            try copier.copyApplication(from: sourceURL.path, toDirectory: outputURL.path)
        )
    }

    func testDestinationCreatedDuringCopyIsNeverMergedOrDeleted() throws {
        let planted = outputURL.appendingPathComponent("Source.app", isDirectory: true)
        for exitStatus in [0, 42] {
            let fakeDitto = sandboxURL.appendingPathComponent("fake-ditto-\(exitStatus)")
            let script = """
            #!/bin/sh
            for arg in "$@"; do dest="$arg"; done
            mkdir -p "$dest" "\(planted.path)"
            echo other > "\(planted.path)/other"
            exit \(exitStatus)
            """
            try script.write(to: fakeDitto, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o755],
                ofItemAtPath: fakeDitto.path
            )

            XCTAssertThrowsError(
                try ApplicationCopier(dittoURL: fakeDitto).copyApplication(
                    from: sourceURL.path,
                    toDirectory: outputURL.path
                )
            )
            XCTAssertEqual(
                try Data(contentsOf: planted.appendingPathComponent("other")),
                Data("other\n".utf8)
            )
            XCTAssertEqual(
                try FileManager.default.contentsOfDirectory(atPath: planted.path),
                ["other"]
            )
            XCTAssertEqual(
                try FileManager.default.contentsOfDirectory(atPath: outputURL.path),
                ["Source.app"]
            )
            try FileManager.default.removeItem(at: planted)
        }
    }
}

final class ApplicationDiscoveryTests: XCTestCase {
    private var sandboxURL: URL!
    private var systemRoot: URL!
    private var userRoot: URL!
    private var outsideRoot: URL!

    override func setUpWithError() throws {
        sandboxURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("archify-discovery-\(UUID().uuidString)", isDirectory: true)
        systemRoot = sandboxURL.appendingPathComponent("Applications", isDirectory: true)
        userRoot = sandboxURL.appendingPathComponent("UserApplications", isDirectory: true)
        outsideRoot = sandboxURL.appendingPathComponent("Outside", isDirectory: true)

        for directory in [systemRoot!, userRoot!, outsideRoot!] {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
        }
    }

    override func tearDownWithError() throws {
        if let sandboxURL {
            try? FileManager.default.removeItem(at: sandboxURL)
        }
    }

    func testDiscoversAppsAcrossRootsAndOneGroupingLevelDeterministically() throws {
        let direct = systemRoot.appendingPathComponent("Zulu.app", isDirectory: true)
        let group = systemRoot.appendingPathComponent("Vendor", isDirectory: true)
        let grouped = group.appendingPathComponent("Alpha.app", isDirectory: true)
        let user = userRoot.appendingPathComponent("User.app", isDirectory: true)
        let deep = systemRoot
            .appendingPathComponent("Deep/Another/TooDeep.app", isDirectory: true)
        let hidden = systemRoot.appendingPathComponent(".Hidden.app", isDirectory: true)

        for app in [direct, grouped, user, deep, hidden] {
            try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        }

        let discovery = ApplicationDiscovery()
        let paths = discovery.discoverApplicationPaths(in: [systemRoot, userRoot])

        XCTAssertEqual(
            paths,
            [
                grouped.standardized.path,
                direct.standardized.path,
                user.standardized.path
            ].sorted()
        )
    }

    func testRejectsSymlinkedAppsThatEscapeARoot() throws {
        let outsideApp = outsideRoot.appendingPathComponent("Escape.app", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideApp, withIntermediateDirectories: true)

        let symlink = systemRoot.appendingPathComponent("Escape.app")
        try FileManager.default.createSymbolicLink(
            atPath: symlink.path,
            withDestinationPath: outsideApp.path
        )

        let paths = ApplicationDiscovery()
            .discoverApplicationPaths(in: [systemRoot])
        XCTAssertTrue(paths.isEmpty)
    }

    func testDuplicateRootsDoNotDuplicateApps() throws {
        let app = systemRoot.appendingPathComponent("Only.app", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)

        let paths = ApplicationDiscovery()
            .discoverApplicationPaths(in: [systemRoot, systemRoot])
        XCTAssertEqual(paths, [app.standardized.path])
    }
}

final class LanguageResourceDiscoveryTests: XCTestCase {
    private var sandboxURL: URL!
    private var appURL: URL!

    override func setUpWithError() throws {
        sandboxURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("archify-languages-\(UUID().uuidString)", isDirectory: true)
        appURL = sandboxURL.appendingPathComponent("Example.app", isDirectory: true)
        try FileManager.default.createDirectory(
            at: appURL,
            withIntermediateDirectories: true
        )
    }

    override func tearDownWithError() throws {
        if let sandboxURL {
            try? FileManager.default.removeItem(at: sandboxURL)
        }
    }

    func testFindsCanonicalLanguageDirectoriesInsideApp() throws {
        let english = appURL
            .appendingPathComponent("Contents/Resources/en.lproj", isDirectory: true)
        let french = appURL
            .appendingPathComponent("Contents/Frameworks/Nested.framework/Resources/fr.lproj", isDirectory: true)
        try FileManager.default.createDirectory(
            at: english,
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: french,
            withIntermediateDirectories: true
        )

        let resources = LanguageResourceDiscovery()
            .languageResources(inApplication: appURL.path)

        XCTAssertEqual(
            resources["en"],
            [english.standardized.resolvingSymlinksInPath().path]
        )
        XCTAssertEqual(
            resources["fr"],
            [french.standardized.resolvingSymlinksInPath().path]
        )
    }

    /// Sparkle ships fr_CA.lproj as a link to fr.lproj. Removing fr.lproj
    /// would leave the link broken, which macOS rejects.
    func testKeepsLanguageFoldersALinkPointsTo() throws {
        let resourcesURL = appURL.appendingPathComponent("Contents/Resources", isDirectory: true)
        for language in ["fr", "de", "pt_BR"] {
            try FileManager.default.createDirectory(
                at: resourcesURL.appendingPathComponent("\(language).lproj"),
                withIntermediateDirectories: true
            )
        }
        try FileManager.default.createSymbolicLink(
            atPath: resourcesURL.appendingPathComponent("fr_CA.lproj").path,
            withDestinationPath: "fr.lproj"
        )
        try Data("help".utf8).write(
            to: resourcesURL.appendingPathComponent("pt_BR.lproj/Help.strings")
        )
        try FileManager.default.createSymbolicLink(
            atPath: resourcesURL.appendingPathComponent("Help.strings").path,
            withDestinationPath: "pt_BR.lproj/Help.strings"
        )

        let resources = LanguageResourceDiscovery()
            .languageResources(inApplication: appURL.path)

        XCTAssertEqual(Set(resources.keys), ["de"])
    }

    func testKeepsLanguageFoldersAnotherLanguageLinksInto() throws {
        let resourcesURL = appURL.appendingPathComponent("Contents/Resources", isDirectory: true)
        for language in ["fr", "es", "de"] {
            let folder = resourcesURL.appendingPathComponent("\(language).lproj", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: folder.appendingPathComponent("file"))
        }
        for (link, target) in [("es", "../fr.lproj/file"), ("de", "file")] {
            try FileManager.default.createSymbolicLink(
                atPath: resourcesURL.appendingPathComponent("\(link).lproj/alias").path, withDestinationPath: target
            )
        }
        XCTAssertEqual(
            Set(LanguageResourceDiscovery().languageResources(inApplication: appURL.path).keys), ["es", "de"]
        )
    }

    func testOffersOnlyLanguageFoldersTheSignatureLetsGo() throws {
        let resourcesURL = appURL.appendingPathComponent("Contents/Resources", isDirectory: true)
        for language in ["fr", "de"] {
            let folder = resourcesURL.appendingPathComponent("\(language).lproj", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: folder.appendingPathComponent("Localizable.strings"))
        }
        // fr is sealed as optional (the default for .lproj), de as required.
        let seal: [String: Any] = [
            "files2": [
                "Resources/fr.lproj/Localizable.strings": [
                    "hash2": Data(count: 32),
                    "optional": true
                ],
                "Resources/de.lproj/Localizable.strings": [
                    "hash2": Data(count: 32)
                ]
            ]
        ]
        let signatureURL = appURL.appendingPathComponent("Contents/_CodeSignature", isDirectory: true)
        try FileManager.default.createDirectory(at: signatureURL, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: seal, format: .xml, options: 0)
            .write(to: signatureURL.appendingPathComponent("CodeResources"))

        let resources = LanguageResourceDiscovery()
            .languageResources(inApplication: appURL.path)

        XCTAssertNotNil(resources["fr"])
        XCTAssertNil(resources["de"])
    }

    func testRejectsLanguageSymlinkEscapingApp() throws {
        let outside = sandboxURL.appendingPathComponent("Outside/fr.lproj", isDirectory: true)
        try FileManager.default.createDirectory(
            at: outside,
            withIntermediateDirectories: true
        )
        let resources = appURL.appendingPathComponent(
            "Contents/Resources",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: resources,
            withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(
            atPath: resources.appendingPathComponent("fr.lproj").path,
            withDestinationPath: outside.path
        )

        let discovery = LanguageResourceDiscovery()
        XCTAssertTrue(
            discovery.languageResources(inApplication: appURL.path).isEmpty
        )
        XCTAssertNil(
            discovery.validatedLanguageResourcePath(
                resources.appendingPathComponent("fr.lproj").path,
                inApplication: appURL.path
            )
        )
    }

    func testRejectsNonLanguageAndOutsidePaths() throws {
        let loose = sandboxURL.appendingPathComponent("Loose.lproj", isDirectory: true)
        let insideFile = appURL.appendingPathComponent("Contents/Resources/readme.txt")
        try FileManager.default.createDirectory(
            at: loose,
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: insideFile.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data().write(to: insideFile)

        let discovery = LanguageResourceDiscovery()
        XCTAssertNil(
            discovery.validatedLanguageResourcePath(
                loose.path,
                inApplication: appURL.path
            )
        )
        XCTAssertNil(
            discovery.validatedLanguageResourcePath(
                insideFile.path,
                inApplication: appURL.path
            )
        )
    }
}

final class ApplicationBundleInspectorTests: XCTestCase {
    private var sandboxURL: URL!

    override func setUpWithError() throws {
        sandboxURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("archify-bundle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: sandboxURL,
            withIntermediateDirectories: true
        )
    }

    override func tearDownWithError() throws {
        if let sandboxURL {
            try? FileManager.default.removeItem(at: sandboxURL)
        }
    }

    func testStandardMacBundleFindsDeclaredAndAdditionalExecutables() throws {
        let app = sandboxURL.appendingPathComponent("Mac.app", isDirectory: true)
        let macOS = app.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        try writePlist(
            ["CFBundleExecutable": "Main"],
            to: app.appendingPathComponent("Contents/Info.plist")
        )
        try Data([1]).write(to: macOS.appendingPathComponent("Main"))
        try Data([2]).write(to: macOS.appendingPathComponent("Helper"))

        XCTAssertEqual(
            ApplicationBundleInspector.executablePaths(in: app.path),
            [
                macOS.appendingPathComponent("Main")
                    .standardized.resolvingSymlinksInPath().path,
                macOS.appendingPathComponent("Helper")
                    .standardized.resolvingSymlinksInPath().path
            ]
        )
    }

    func testRootLevelIOSStyleBundleFindsDeclaredExecutable() throws {
        let app = sandboxURL.appendingPathComponent("IOS.app", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try writePlist(
            ["CFBundleExecutable": "Runner"],
            to: app.appendingPathComponent("Info.plist")
        )
        let executable = app.appendingPathComponent("Runner")
        try Data([1, 2, 3]).write(to: executable)

        XCTAssertEqual(
            ApplicationBundleInspector.executablePaths(in: app.path),
            [executable.standardized.resolvingSymlinksInPath().path]
        )
    }

    func testDeclaredExecutableSymlinkCannotEscapeBundle() throws {
        let app = sandboxURL.appendingPathComponent("Escape.app", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try writePlist(
            ["CFBundleExecutable": "Runner"],
            to: app.appendingPathComponent("Info.plist")
        )

        let outside = sandboxURL.appendingPathComponent("OutsideRunner")
        try Data([1, 2, 3]).write(to: outside)
        try FileManager.default.createSymbolicLink(
            atPath: app.appendingPathComponent("Runner").path,
            withDestinationPath: outside.path
        )

        XCTAssertTrue(ApplicationBundleInspector.executablePaths(in: app.path).isEmpty)
    }

    func testMissingDeclaredExecutableDoesNotInventAPath() throws {
        let app = sandboxURL.appendingPathComponent("Broken.app", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try writePlist(
            ["CFBundleExecutable": "Missing"],
            to: app.appendingPathComponent("Info.plist")
        )

        XCTAssertTrue(ApplicationBundleInspector.executablePaths(in: app.path).isEmpty)
    }

    private func writePlist(_ plist: [String: Any], to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let data = try PropertyListSerialization.data(
            fromPropertyList: plist,
            format: .xml,
            options: 0
        )
        try data.write(to: url)
    }
}

final class ApplicationThinnerTests: XCTestCase {
    private var sandboxURL: URL!
    private var appURL: URL!
    private var macOSURL: URL!

    override func setUpWithError() throws {
        sandboxURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("archify-thinner-\(UUID().uuidString)", isDirectory: true)
        appURL = sandboxURL.appendingPathComponent("Test.app", isDirectory: true)
        macOSURL = appURL.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(
            at: macOSURL,
            withIntermediateDirectories: true
        )
    }

    override func tearDownWithError() throws {
        if let sandboxURL {
            try? FileManager.default.removeItem(at: sandboxURL)
        }
    }

    func testThinningPreservesSignaturePermissionsAndLeavesNoStagingFiles() throws {
        let binary = macOSURL.appendingPathComponent("Runner")
        try FileManager.default.copyItem(
            atPath: "/usr/bin/true",
            toPath: binary.path
        )
        try writeTestAppInfoPlist(executableName: "Runner")
        XCTAssertTrue(signTestApp())

        let originalArchitectures = try architectures(at: binary.path)
        let target = ProcessInfo.processInfo.machineArchitecture
        let expectedArchitecture = try XCTUnwrap(
            ArchitectureUtilities.preferredSlice(
                from: originalArchitectures,
                targetArchitecture: target
            )
        )
        let originalAttributes = try FileManager.default.attributesOfItem(
            atPath: binary.path
        )
        XCTAssertTrue(hasValidCodeSignature(appURL.path, deep: true))

        let completion = expectation(description: "thin application")
        var success = false
        var error: String?
        ApplicationThinner().thinApplication(
            atPath: appURL.path,
            targetArchitecture: target
        ) { result, resultError in
            success = result
            error = resultError
            completion.fulfill()
        }
        wait(for: [completion], timeout: 10)

        XCTAssertTrue(success, error ?? "unknown error")
        XCTAssertEqual(try architectures(at: binary.path), [expectedArchitecture])
        XCTAssertTrue(hasValidCodeSignature(appURL.path, deep: true))

        let newAttributes = try FileManager.default.attributesOfItem(atPath: binary.path)
        XCTAssertEqual(
            originalAttributes[.posixPermissions] as? NSNumber,
            newAttributes[.posixPermissions] as? NSNumber
        )
        XCTAssertEqual(
            originalAttributes[.ownerAccountID] as? NSNumber,
            newAttributes[.ownerAccountID] as? NSNumber
        )
        XCTAssertFalse(try directoryContainsArchifyStagingFiles(macOSURL))
        XCTAssertFalse(try parentContainsArchifyTransactionDirectory())
    }

    func testThinningNeverInstallsABinaryWithADifferentDownloadTag() throws {
        let binary = macOSURL.appendingPathComponent("Runner")
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: binary.path)
        try writeTestAppInfoPlist(executableName: "Runner")
        XCTAssertTrue(signTestApp())
        let name = "com.apple.quarantine"
        let tag = Array("0381;68e1fa0a;Chrome;96CC46B1-A305-466E-96EA-15E6C50EB9E9".utf8)
        XCTAssertEqual(setxattr(binary.path, name, tag, tag.count, 0, 0), 0)
        // The copy inherits this rule before Archify can put the tag back.
        XCTAssertTrue(addACL("everyone deny writeextattr", to: binary))
        let original = try Data(contentsOf: binary)
        let result = try thin()
        if result.changedPaths == nil { XCTAssertEqual(try Data(contentsOf: binary), original) }
        var kept = [UInt8](repeating: 0, count: 256)
        let count = getxattr(binary.path, name, &kept, kept.count, 0, 0)
        XCTAssertEqual(Array(kept.prefix(max(0, count))), tag)
    }

    func testThinningStoresBinariesCompressedAndUnchanged() throws {
        let binary = macOSURL.appendingPathComponent("Runner")
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: binary.path)
        try writeTestAppInfoPlist(executableName: "Runner")
        XCTAssertTrue(signTestApp())

        let target = ProcessInfo.processInfo.machineArchitecture
        let result = try thin(signaturePolicy: .preserve, target: target)

        XCTAssertEqual(result.changedPaths?.count, 1, result.error ?? "unknown error")
        XCTAssertEqual(try architectures(at: binary.path).count, 1)
        XCTAssertTrue(TransparentCompression.isCompressed(atPath: binary.path))
        XCTAssertTrue(hasValidCodeSignature(appURL.path, deep: true))
        XCTAssertFalse(try parentContainsArchifyTransactionDirectory())
    }

    func testCompressionReadsBackIdenticallyAndPreservesMetadata() throws {
        let file = sandboxURL.appendingPathComponent("payload")
        var bytes = [UInt8]()
        for index in 0..<(300 * 1024) {
            bytes.append(UInt8(truncatingIfNeeded: index % 251 == 0 ? index : index % 7))
        }
        try Data(bytes).write(to: file)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o751, .modificationDate: Date(timeIntervalSince1970: 1_000_000)],
            ofItemAtPath: file.path
        )

        XCTAssertEqual(TransparentCompression.compressFile(atPath: file.path), .compressed)
        XCTAssertTrue(TransparentCompression.isCompressed(atPath: file.path))
        XCTAssertEqual(try Data(contentsOf: file), Data(bytes))

        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o751)
        XCTAssertEqual(
            (attributes[.modificationDate] as? Date)?.timeIntervalSince1970,
            1_000_000
        )

        var info = stat()
        XCTAssertEqual(stat(file.path, &info), 0)
        XCTAssertLessThan(Int(info.st_blocks) * 512, bytes.count / 2)
        XCTAssertEqual(TransparentCompression.compressFile(atPath: file.path), .unchanged)
    }

    func testCompressionLeavesIncompressibleAndTinyFilesAlone() throws {
        let random = sandboxURL.appendingPathComponent("random")
        var generator = SystemRandomNumberGenerator()
        let noise = (0..<(200 * 1024)).map { _ in UInt8.random(in: 0...255, using: &generator) }
        try Data(noise).write(to: random)
        XCTAssertEqual(TransparentCompression.compressFile(atPath: random.path), .unchanged)
        XCTAssertFalse(TransparentCompression.isCompressed(atPath: random.path))
        XCTAssertEqual(try Data(contentsOf: random), Data(noise))

        let tiny = sandboxURL.appendingPathComponent("tiny")
        try Data("hello".utf8).write(to: tiny)
        XCTAssertEqual(TransparentCompression.compressFile(atPath: tiny.path), .unchanged)
        XCTAssertEqual(try Data(contentsOf: tiny), Data("hello".utf8))
    }

    func testPreparationFailureLeavesEveryOriginalBinaryUntouched() throws {
        let good = macOSURL.appendingPathComponent("Good")
        let failing = macOSURL.appendingPathComponent("Fail")
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: good.path)
        // A universal binary cut short, so its last slice ends past the file.
        let whole = try Data(contentsOf: URL(fileURLWithPath: "/bin/ls"))
        try whole.prefix(20_000).write(to: failing)
        let goodBefore = try Data(contentsOf: good)
        let failingBefore = try Data(contentsOf: failing)

        let completion = expectation(description: "failed transaction")
        var success = true
        ApplicationThinner().thinApplication(
            atPath: appURL.path,
            targetArchitecture: ProcessInfo.processInfo.machineArchitecture
        ) { result, _ in
            success = result
            completion.fulfill()
        }
        wait(for: [completion], timeout: 10)

        XCTAssertFalse(success)
        XCTAssertEqual(try Data(contentsOf: good), goodBefore)
        XCTAssertEqual(try Data(contentsOf: failing), failingBefore)
        XCTAssertFalse(try directoryContainsArchifyStagingFiles(macOSURL))
        XCTAssertFalse(try parentContainsArchifyTransactionDirectory())
    }

    /// /usr/bin/lipo only forwards to Xcode or the Command Line Tools, which
    /// most Macs don't have.
    func testThinningWorksWithoutDeveloperTools() throws {
        let binary = macOSURL.appendingPathComponent("Runner")
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: binary.path)

        let previous = ProcessInfo.processInfo.environment["DEVELOPER_DIR"]
        setenv("DEVELOPER_DIR", "/nonexistent", 1)
        defer {
            if let previous {
                setenv("DEVELOPER_DIR", previous, 1)
            } else {
                unsetenv("DEVELOPER_DIR")
            }
        }
        let result = try thin()

        XCTAssertEqual(result.changedPaths?.count, 1, result.error ?? "unknown error")
        XCTAssertEqual(MachOInspector.architectures(atPath: binary.path)?.count, 1)
    }

    func testExtractedSlicesMatchLipo() throws {
        for path in ["/usr/bin/true", "/bin/ls", "/usr/bin/ssh", "/usr/bin/python3"] {
            for architecture in try XCTUnwrap(MachOInspector.architectures(atPath: path)) {
                let extracted = sandboxURL.appendingPathComponent(UUID().uuidString)
                let reference = sandboxURL.appendingPathComponent(UUID().uuidString)
                XCTAssertEqual(extract(architecture, from: path, to: extracted), .extracted)

                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/lipo")
                process.arguments = [path, "-thin", architecture, "-output", reference.path]
                try process.run()
                process.waitUntilExit()
                XCTAssertEqual(process.terminationStatus, 0)
                XCTAssertEqual(
                    try Data(contentsOf: extracted),
                    try Data(contentsOf: reference),
                    "\(path) \(architecture)"
                )
            }
        }
    }

    func testThinningLeavesUniversalFilesThatHoldNoCodeAlone() throws {
        let runner = macOSURL.appendingPathComponent("Runner")
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: runner.path)
        // Laid out like a universal static library.
        var library = Data([0xCA, 0xFE, 0xBA, 0xBE, 0, 0, 0, 2])
        for (cpuType, subtype, offset) in [(0x0100_0007, 3, 4096), (0x0100_000C, 0, 8192)] as [(UInt32, UInt32, UInt32)] {
            for value in [cpuType, subtype, offset, 4096, 12] {
                withUnsafeBytes(of: value.bigEndian) { library.append(contentsOf: $0) }
            }
        }
        library.append(Data(count: 4096 - library.count))
        for _ in 0..<2 {
            library.append(Data("!<arch>\n".utf8))
            library.append(Data(count: 4096 - 8))
        }
        let archive = macOSURL.appendingPathComponent("library.a")
        try library.write(to: archive)

        let result = try thin()

        XCTAssertEqual(
            result.changedPaths?.map { URL(fileURLWithPath: $0).lastPathComponent },
            ["Runner"],
            result.error ?? "unknown error"
        )
        XCTAssertEqual(try Data(contentsOf: archive), library)
        // So the scan must not promise any savings from it.
        XCTAssertFalse(MachOInspector.holdsOnlyCode(atPath: archive.path))
        XCTAssertTrue(MachOInspector.holdsOnlyCode(atPath: "/usr/bin/true"))
        XCTAssertFalse(try parentContainsArchifyTransactionDirectory())
    }

    func testThinningLeavesAClonedBinaryWithItsSharedStorage() throws {
        let binary = macOSURL.appendingPathComponent("Runner")
        try Data(contentsOf: URL(fileURLWithPath: "/usr/bin/true")).write(to: binary)
        let twin = sandboxURL.appendingPathComponent("Twin")
        XCTAssertEqual(clonefile(binary.path, twin.path, 0), 0)
        let storage = try XCTUnwrap(FileStorage(path: binary.path))
        XCTAssertLessThan(storage.own, storage.allocated)
        let result = try thin()
        XCTAssertEqual(result.changedPaths, [], result.error ?? "")
        XCTAssertEqual(try Data(contentsOf: binary), try Data(contentsOf: twin))

        let scanned = UniversalApps().scan(appURL.path, systemArch: "arm64")
        XCTAssertTrue(scanned.sharesStorage)
        XCTAssertEqual(scanned.thinSize, 0)
        try FileManager.default.removeItem(at: twin)
        XCTAssertFalse(UniversalApps().scan(appURL.path, systemArch: "arm64").sharesStorage)
    }

    func testThinningKeepsHardLinkedFilesTogether() throws {
        for name in ["Runner", "Linked"] {
            try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: macOSURL.appendingPathComponent(name).path)
        }
        let linked = macOSURL.appendingPathComponent("Linked"), again = macOSURL.appendingPathComponent("Again")
        try FileManager.default.linkItem(at: linked, to: again)

        let result = try thin()

        XCTAssertEqual(result.changedPaths?.map { ($0 as NSString).lastPathComponent }, ["Runner"], result.error ?? "")
        var first = stat(), second = stat()
        XCTAssertEqual(lstat(linked.path, &first), 0)
        XCTAssertEqual(lstat(again.path, &second), 0)
        XCTAssertEqual(first.st_ino, second.st_ino)
        XCTAssertGreaterThan(try architectures(at: linked.path).count, 1)
    }

    func testAPluginForTheOtherMacKeepsTheAppsCode() throws {
        let runner = macOSURL.appendingPathComponent("Runner")
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: runner.path)
        let other = ProcessInfo.processInfo.machineArchitecture == "x86_64" ? "arm64e" : "x86_64"
        let slice = sandboxURL.appendingPathComponent("slice")
        XCTAssertEqual(extract(other, from: "/usr/bin/true", to: slice), .extracted)
        // A loadable bundle instead of a program: the type is the fourth
        // number in the header.
        var data = try Data(contentsOf: slice)
        data.replaceSubrange(12..<16, with: [8, 0, 0, 0])
        let plugIn = appURL.appendingPathComponent("Contents/PlugIns/Old")
        try FileManager.default.createDirectory(at: plugIn.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: plugIn)

        XCTAssertEqual(MachOInspector.image(atPath: plugIn.path)?.isProgram, false)
        XCTAssertEqual(try thin().changedPaths ?? [], [])
        XCTAssertGreaterThan(try architectures(at: runner.path).count, 1)
    }

    func testExtractionRejectsSlicesOutsideTheFile() throws {
        for (offset, size) in [(4096, 1 << 30), (UInt32.max, 4096), (0, 4096), (4096, 0)] as [(UInt32, UInt32)] {
            var data = Data([0xCA, 0xFE, 0xBA, 0xBE, 0, 0, 0, 2])
            for cpuType in [0x0100_0007, 0x0100_000C] as [UInt32] {
                for value in [cpuType, 0, offset, size, 12] {
                    withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
                }
            }
            data.append(Data(count: 16384 - data.count))
            let source = sandboxURL.appendingPathComponent(UUID().uuidString)
            try data.write(to: source)
            let output = sandboxURL.appendingPathComponent(UUID().uuidString)
            XCTAssertEqual(extract("arm64", from: source.path, to: output), .failed)
        }
    }

    private func extract(
        _ architecture: String,
        from path: String,
        to output: URL
    ) -> MachOInspector.ExtractionResult {
        let sourceFD = open(path, O_RDONLY)
        let outputFD = open(output.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        defer { close(sourceFD); close(outputFD) }
        return MachOInspector.extractSlice(architecture, from: sourceFD, to: outputFD)
    }

    func testThinningSkipsBinariesSealedAsResourcesInSignedApp() throws {
        let (runner, resource) = try makeSignedAppWithSealedResource()
        let resourceBefore = try Data(contentsOf: resource)
        let target = ProcessInfo.processInfo.machineArchitecture

        XCTAssertTrue(
            SealedResourceIndex(applicationPath: appURL.path)
                .isSealedResource(resource.path)
        )
        XCTAssertFalse(
            SealedResourceIndex(applicationPath: appURL.path)
                .isSealedResource(runner.path)
        )

        let result = try thin(signaturePolicy: .preserve, target: target)

        XCTAssertEqual(result.changedPaths, [runner.path], result.error ?? "")
        XCTAssertEqual(try Data(contentsOf: resource), resourceBefore)
        XCTAssertTrue(hasValidCodeSignature(appURL.path, deep: true))
        XCTAssertFalse(try parentContainsArchifyTransactionDirectory())
    }

    /// Chromium's updater leaves a Finder flag on its framework, which
    /// `codesign --strict` rejects though macOS still opens the app. The
    /// signature must be kept all the same.
    func testAnAppWithAProgramForTheOtherKindOfMacIsOnlyCompressed() throws {
        for name in ["Runner", "Helper"] {
            try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: macOSURL.appendingPathComponent(name).path)
        }
        let other = ProcessInfo.processInfo.machineArchitecture == "x86_64" ? "arm64e" : "x86_64"
        XCTAssertEqual(extract(other, from: "/usr/bin/true", to: macOSURL.appendingPathComponent("Only")), .extracted)
        chmod(macOSURL.appendingPathComponent("Only").path, 0o755)

        let result = try thin()

        XCTAssertNil(result.changedPaths)
        XCTAssertEqual(result.error, ApplicationThinner.needsAllCodeMessage)
        XCTAssertTrue(ApplicationThinner.allowsCompressingAnyway(result.error))
        XCTAssertGreaterThan(try architectures(at: macOSURL.appendingPathComponent("Runner").path).count, 1)
        XCTAssertTrue(try compress().success)
    }

    func testThinningCanLeaveFilesUncompressed() throws {
        // macOS stores its own compressed, and a copy would be as well.
        let binary = macOSURL.appendingPathComponent("Runner")
        try Data(contentsOf: URL(fileURLWithPath: "/usr/bin/true")).write(to: binary)
        let done = expectation(description: "thin")
        ApplicationThinner().thinApplicationReportingChanges(
            atPath: appURL.path, targetArchitecture: ProcessInfo.processInfo.machineArchitecture, compress: false
        ) { changed, error in
            XCTAssertEqual(changed?.count, 1, error ?? "")
            done.fulfill()
        }
        wait(for: [done], timeout: 20)

        XCTAssertEqual(try architectures(at: binary.path).count, 1)
        XCTAssertFalse(TransparentCompression.isCompressed(atPath: binary.path))
    }

    func testThinningKeepsASignatureOnlyStrictCheckingRejects() throws {
        let (runner, resource) = try makeSignedAppWithSealedResource()
        let resourceBefore = try Data(contentsOf: resource)
        var finderInfo = [UInt8](repeating: 0, count: 32)
        finderInfo[10...13] = [0xFF, 0xFF, 0xFF, 0xFF]
        XCTAssertEqual(
            setxattr(appURL.path, "com.apple.FinderInfo", finderInfo, finderInfo.count, 0, 0),
            0
        )
        XCTAssertFalse(hasValidCodeSignature(appURL.path, deep: true))
        XCTAssertTrue(hasValidCodeSignature(appURL.path, deep: true, strict: false))

        let result = try thin(
            signaturePolicy: .preserve,
            target: ProcessInfo.processInfo.machineArchitecture
        )

        XCTAssertEqual(result.changedPaths, [runner.path], result.error ?? "")
        XCTAssertEqual(try Data(contentsOf: resource), resourceBefore)
        XCTAssertTrue(hasValidCodeSignature(appURL.path, deep: true, strict: false))
    }

    /// Older Sparkle keeps Autoupdate.app in a framework's Resources: it
    /// has its own signature, and the outer seal also hashes its executable.
    func testThinningSkipsExecutablesOfAppsKeptAsResources() throws {
        let runner = macOSURL.appendingPathComponent("Runner")
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: runner.path)
        let helper = appURL.appendingPathComponent("Contents/Resources/Helper.app", isDirectory: true)
        let helperMacOS = helper.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: helperMacOS, withIntermediateDirectories: true)
        let helperBinary = helperMacOS.appendingPathComponent("Helper")
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: helperBinary.path)
        try PropertyListSerialization.data(
            fromPropertyList: [
                "CFBundleExecutable": "Helper",
                "CFBundleIdentifier": "test.archify.helper",
                "CFBundlePackageType": "APPL"
            ],
            format: .xml,
            options: 0
        ).write(to: helper.appendingPathComponent("Contents/Info.plist"))
        try writeTestAppInfoPlist(executableName: "Runner")
        XCTAssertTrue(sign(helper.path))
        XCTAssertTrue(sign(appURL.path))
        XCTAssertTrue(hasValidCodeSignature(appURL.path, deep: true))
        let helperBefore = try Data(contentsOf: helperBinary)

        XCTAssertTrue(
            SealedResourceIndex(applicationPath: appURL.path).isSealedResource(helperBinary.path)
        )
        let result = try thin()

        XCTAssertEqual(result.changedPaths, [runner.path], result.error ?? "")
        XCTAssertEqual(try Data(contentsOf: helperBinary), helperBefore)
        XCTAssertTrue(hasValidCodeSignature(appURL.path, deep: true))
    }

    /// Signs one bundle without signing what's inside it.
    private func sign(_ path: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        process.arguments = ["--force", "--sign", "-", path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }

    func testThinningForResignIncludesBinariesSealedAsResources() throws {
        let (runner, resource) = try makeSignedAppWithSealedResource()
        let target = ProcessInfo.processInfo.machineArchitecture

        let result = try thin(signaturePolicy: .willResign, target: target)

        XCTAssertEqual(
            result.changedPaths?.sorted(),
            [runner.path, resource.path].sorted(),
            result.error ?? ""
        )
        XCTAssertEqual(try architectures(at: resource.path).count, 1)
    }

    func testRefusedCommitLeavesEveryBinaryInPlace() throws {
        let binary = macOSURL.appendingPathComponent("Runner")
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: binary.path)
        let before = try Data(contentsOf: binary)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o555],
            ofItemAtPath: macOSURL.path
        )
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755],
                ofItemAtPath: macOSURL.path
            )
        }

        let result = try thin(
            signaturePolicy: .preserve,
            target: ProcessInfo.processInfo.machineArchitecture
        )

        XCTAssertNil(result.changedPaths)
        XCTAssertEqual(result.error, ApplicationThinner.changeNotPermittedMessage)
        XCTAssertEqual(try Data(contentsOf: binary), before)
        XCTAssertFalse(try parentContainsArchifyTransactionDirectory())
    }

    func testTrustedStagingKeepsTransactionsOutOfTheAppFolder() throws {
        let sandbox = try realSandboxURL()
        let binary = sandbox.appendingPathComponent("Test.app/Contents/MacOS/Runner")
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: binary.path)
        let staging = sandbox.appendingPathComponent("staging", isDirectory: true)

        let result = try thin(
            appPath: sandbox.appendingPathComponent("Test.app").path,
            thinner: ApplicationThinner(stagingDirectory: staging)
        )

        XCTAssertEqual(result.changedPaths?.count, 1, result.error ?? "unknown error")
        XCTAssertEqual(try architectures(at: binary.path).count, 1)
        XCTAssertFalse(try parentContainsArchifyTransactionDirectory())
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: staging.path), [])
    }

    func testTrustedStagingRejectsAppReachedThroughALink() throws {
        let sandbox = try realSandboxURL()
        let binary = sandbox.appendingPathComponent("Test.app/Contents/MacOS/Runner")
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: binary.path)
        let before = try Data(contentsOf: binary)
        let link = sandbox.appendingPathComponent("Link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: sandbox)

        let result = try thin(
            appPath: link.appendingPathComponent("Test.app").path,
            thinner: ApplicationThinner(
                stagingDirectory: sandbox.appendingPathComponent("staging", isDirectory: true)
            )
        )

        XCTAssertNil(result.changedPaths)
        XCTAssertEqual(result.error, "The application path is not a stable directory.")
        XCTAssertEqual(try Data(contentsOf: binary), before)
    }

    func testUntrustedStagingDirectoryIsRefused() throws {
        let sandbox = try realSandboxURL()
        let binary = sandbox.appendingPathComponent("Test.app/Contents/MacOS/Runner")
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: binary.path)
        let before = try Data(contentsOf: binary)

        let shared = sandbox.appendingPathComponent("shared", isDirectory: true)
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: shared.path)
        let linked = sandbox.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: shared)

        XCTAssertFalse(ApplicationThinner.prepareTrustedDirectory(shared))
        XCTAssertFalse(ApplicationThinner.prepareTrustedDirectory(linked))
        XCTAssertFalse(
            ApplicationThinner.prepareTrustedDirectory(shared.appendingPathComponent("inner"))
        )
        XCTAssertTrue(
            ApplicationThinner.prepareTrustedDirectory(sandbox.appendingPathComponent("private"))
        )

        // Permission bits look private, but an ACL lets everyone add entries.
        let opened = sandbox.appendingPathComponent("acl-allow", isDirectory: true)
        let denied = sandbox.appendingPathComponent("acl-deny", isDirectory: true)
        XCTAssertTrue(ApplicationThinner.prepareTrustedDirectory(opened))
        XCTAssertTrue(ApplicationThinner.prepareTrustedDirectory(denied))
        XCTAssertTrue(addACL("everyone allow add_file,delete_child", to: opened))
        XCTAssertTrue(addACL("everyone deny delete", to: denied))
        defer {
            XCTAssertTrue(addACL("everyone deny delete", to: denied, undo: true))
            XCTAssertNoThrow(try FileManager.default.removeItem(at: denied))
        }
        XCTAssertFalse(ApplicationThinner.prepareTrustedDirectory(opened))
        XCTAssertTrue(ApplicationThinner.prepareTrustedDirectory(denied))

        let result = try thin(
            appPath: sandbox.appendingPathComponent("Test.app").path,
            thinner: ApplicationThinner(stagingDirectory: shared)
        )
        XCTAssertNil(result.changedPaths)
        XCTAssertEqual(result.error, "Failed to create a thinning transaction directory.")
        XCTAssertEqual(try Data(contentsOf: binary), before)
    }

    func testCompressionKeepsResourceForksAndHardLinks() throws {
        let payload = Data((0..<(300 * 1024)).map { UInt8($0 % 7) })
        let forked = sandboxURL.appendingPathComponent("forked")
        try payload.write(to: forked)
        let fork = Array("resource data".utf8)
        XCTAssertEqual(setxattr(forked.path, "com.apple.ResourceFork", fork, fork.count, 0, 0), 0)
        XCTAssertEqual(TransparentCompression.compressFile(atPath: forked.path), .unchanged)
        var stored = [UInt8](repeating: 0, count: 64)
        let length = getxattr(forked.path, "com.apple.ResourceFork", &stored, stored.count, 0, 0)
        XCTAssertEqual(Array(stored.prefix(max(0, length))), fork)

        let linked = sandboxURL.appendingPathComponent("linked")
        try payload.write(to: linked)
        try FileManager.default.linkItem(
            at: linked,
            to: sandboxURL.appendingPathComponent("other-name")
        )
        XCTAssertEqual(TransparentCompression.compressFile(atPath: linked.path), .unchanged)
        XCTAssertFalse(TransparentCompression.isCompressed(atPath: linked.path))
    }

    private func addACL(_ entry: String, to url: URL, undo: Bool = false) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/chmod")
        process.arguments = [undo ? "-a" : "+a", entry, url.path]
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }

    func testCompressingAWholeAppKeepsItsContentsAndSignature() throws {
        let runner = macOSURL.appendingPathComponent("Runner")
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: runner.path)
        let resources = appURL.appendingPathComponent("Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)

        let text = Data(String(repeating: "{\"key\": \"value\"}\n", count: 20_000).utf8)
        let json = resources.appendingPathComponent("data.json")
        try text.write(to: json)
        var generator = SystemRandomNumberGenerator()
        let noise = Data((0..<(200 * 1024)).map { _ in UInt8.random(in: 0...255, using: &generator) })
        let random = resources.appendingPathComponent("random.bin")
        try noise.write(to: random)
        let linked = resources.appendingPathComponent("linked.txt")
        try text.write(to: linked)
        try FileManager.default.linkItem(
            at: linked,
            to: resources.appendingPathComponent("linked-again.txt")
        )
        try FileManager.default.createSymbolicLink(
            atPath: resources.appendingPathComponent("alias.json").path,
            withDestinationPath: "data.json"
        )
        try writeTestAppInfoPlist(executableName: "Runner")
        XCTAssertTrue(signTestApp())
        XCTAssertTrue(hasValidCodeSignature(appURL.path, deep: true))

        let result = try compress()

        XCTAssertTrue(result.success, result.error ?? "unknown error")
        XCTAssertTrue(TransparentCompression.isCompressed(atPath: json.path))
        XCTAssertEqual(try Data(contentsOf: json), text)
        // Incompressible and hard-linked files are left as they were.
        XCTAssertFalse(TransparentCompression.isCompressed(atPath: random.path))
        XCTAssertEqual(try Data(contentsOf: random), noise)
        XCTAssertFalse(TransparentCompression.isCompressed(atPath: linked.path))
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(
                atPath: resources.appendingPathComponent("alias.json").path
            ),
            "data.json"
        )
        XCTAssertTrue(hasValidCodeSignature(appURL.path, deep: true))
        XCTAssertFalse(try parentContainsArchifyTransactionDirectory())

        // A second run finds nothing left to do.
        XCTAssertTrue(try compress().success)
    }

    /// macOS drops part of a browser's download tag when it copies it, which
    /// once looked like the file had changed.
    func testCompressingKeepsADownloadTagExactly() throws {
        let app = sandboxURL.appendingPathComponent("Downloaded.app")
        let resources = app.appendingPathComponent("Contents/Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let file = resources.appendingPathComponent("text.txt").path
        let contents = Data(String(repeating: "the same words again and again\n", count: 20_000).utf8)
        try contents.write(to: URL(fileURLWithPath: file))
        let name = "com.apple.quarantine"
        let tag = Array("0381;68e1fa0a;Chrome;96CC46B1-A305-466E-96EA-15E6C50EB9E9".utf8)
        XCTAssertEqual(setxattr(file, name, tag, tag.count, 0, 0), 0)

        let finished = expectation(description: "compress")
        ApplicationThinner().compressApplication(atPath: app.path) { success, error in
            XCTAssertTrue(success, error ?? "")
            finished.fulfill()
        }
        wait(for: [finished], timeout: 60)

        XCTAssertTrue(TransparentCompression.isCompressed(atPath: file))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: file)), contents)
        var kept = [UInt8](repeating: 0, count: 256)
        let count = getxattr(file, name, &kept, kept.count, 0, 0)
        XCTAssertEqual(Array(kept.prefix(max(0, count))), tag)
    }

    func testCompressingAnUnsignedAppNeedsNoSignature() throws {
        let file = appURL.appendingPathComponent("Contents/notes.txt")
        let text = Data(String(repeating: "archify ", count: 10_000).utf8)
        try text.write(to: file)

        let result = try compress()

        XCTAssertTrue(result.success, result.error ?? "unknown error")
        XCTAssertTrue(TransparentCompression.isCompressed(atPath: file.path))
        XCTAssertEqual(try Data(contentsOf: file), text)
    }

    /// Homebrew installs libraries read-only, and apps that bundle them
    /// keep that. They must not stop the rest of the app being compressed.
    func testCompressingLeavesReadOnlyFilesAloneAndCompressesTheRest() throws {
        let text = Data(String(repeating: "archify ", count: 10_000).utf8)
        let notes = appURL.appendingPathComponent("Contents/notes.txt")
        let library = appURL.appendingPathComponent("Contents/library.txt")
        try text.write(to: notes)
        try text.write(to: library)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: library.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: library.path)
        }

        let result = try compress()

        XCTAssertTrue(result.success, result.error ?? "unknown error")
        XCTAssertTrue(TransparentCompression.isCompressed(atPath: notes.path))
        XCTAssertFalse(TransparentCompression.isCompressed(atPath: library.path))
        XCTAssertEqual(try Data(contentsOf: library), text)
        XCTAssertEqual(
            try FileManager.default.attributesOfItem(atPath: library.path)[.posixPermissions] as? Int,
            0o444
        )
    }

    private func compress() throws -> (success: Bool, error: String?) {
        let completion = expectation(description: "compress application")
        var success = false
        var error: String?
        ApplicationThinner().compressApplication(atPath: appURL.path) { result, resultError in
            success = result
            error = resultError
            completion.fulfill()
        }
        wait(for: [completion], timeout: 20)
        return (success, error)
    }

    /// The sandbox without symbolic links (`/var` is one), as trusted
    /// staging requires real paths.
    private func realSandboxURL() throws -> URL {
        let path = try XCTUnwrap(realpath(sandboxURL.path, nil))
        defer { free(path) }
        return URL(fileURLWithPath: String(cString: path), isDirectory: true)
    }

    private func makeSignedAppWithSealedResource() throws -> (URL, URL) {
        let runner = macOSURL.appendingPathComponent("Runner")
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: runner.path)
        let resourcesURL = appURL.appendingPathComponent("Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resourcesURL, withIntermediateDirectories: true)
        let resource = resourcesURL.appendingPathComponent("addon.node")
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: resource.path)
        try writeTestAppInfoPlist(executableName: "Runner")
        XCTAssertTrue(signTestApp())
        XCTAssertTrue(hasValidCodeSignature(appURL.path, deep: true))
        return (runner, resource)
    }

    private func thin(
        signaturePolicy: ApplicationThinner.SignaturePolicy = .preserve,
        target: String = ProcessInfo.processInfo.machineArchitecture,
        appPath: String? = nil,
        thinner: ApplicationThinner = ApplicationThinner()
    ) throws -> (changedPaths: [String]?, error: String?) {
        let completion = expectation(description: "thin application")
        var changedPaths: [String]?
        var error: String?
        thinner.thinApplicationReportingChanges(
            atPath: appPath ?? appURL.path,
            targetArchitecture: target,
            signaturePolicy: signaturePolicy
        ) { paths, resultError in
            changedPaths = paths
            error = resultError
            completion.fulfill()
        }
        wait(for: [completion], timeout: 20)
        return (changedPaths, error)
    }

    private func architectures(at path: String) throws -> [String] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/lipo")
        process.arguments = ["-archs", path]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = Pipe()
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        return String(decoding: data, as: UTF8.self)
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
    }

    private func hasValidCodeSignature(
        _ path: String,
        deep: Bool = false,
        strict: Bool = true
    ) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        var arguments = [
            "--verify",
            "--all-architectures",
            "--verbose=0"
        ]
        if strict {
            arguments.append("--strict")
        }
        if deep {
            arguments.append("--deep")
        }
        arguments.append(path)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }

    private func writeTestAppInfoPlist(executableName: String) throws {
        let infoURL = appURL.appendingPathComponent("Contents/Info.plist")
        let data = try PropertyListSerialization.data(
            fromPropertyList: [
                "CFBundleExecutable": executableName,
                "CFBundleIdentifier": "test.archify.thinner",
                "CFBundlePackageType": "APPL"
            ],
            format: .xml,
            options: 0
        )
        try data.write(to: infoURL)
    }

    private func signTestApp() -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        process.arguments = [
            "--force",
            "--deep",
            "--sign",
            "-",
            appURL.path
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }

    private func directoryContainsArchifyStagingFiles(_ directory: URL) throws -> Bool {
        let items = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        return items.contains {
            $0.hasPrefix(".archify-thin-") || $0.hasPrefix(".archify-backup-")
        }
    }

    private func parentContainsArchifyTransactionDirectory() throws -> Bool {
        let items = try FileManager.default.contentsOfDirectory(
            atPath: appURL.deletingLastPathComponent().path
        )
        return items.contains { $0.hasPrefix(".archify-transaction-") }
    }
}

final class CompressionEstimateTests: XCTestCase {
    private var sandboxURL: URL!

    override func setUpWithError() throws {
        sandboxURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("archify-estimate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandboxURL, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: sandboxURL)
    }

    private func allocatedSize(_ url: URL) -> UInt64 {
        var info = stat()
        XCTAssertEqual(lstat(url.path, &info), 0)
        return UInt64(info.st_blocks) * 512
    }

    func testMeasuredEstimateMatchesWhatCompressionSaves() throws {
        let file = sandboxURL.appendingPathComponent("data.json")
        try Data(String(repeating: "{\"name\": \"archify\", \"n\": 12345}\n", count: 30_000).utf8)
            .write(to: file)
        let before = allocatedSize(file)

        let estimate = CompressionEstimate.measured.savings(
            atPath: file.path,
            isMachO: false,
            allocatedSize: before
        )
        XCTAssertEqual(TransparentCompression.compressFile(atPath: file.path), .compressed)
        let actual = before - allocatedSize(file)

        XCTAssertGreaterThan(estimate, 0)
        // Within a couple of disk blocks.
        XCTAssertLessThanOrEqual(abs(Int64(estimate) - Int64(actual)), 8192, "estimate \(estimate), actual \(actual)")
    }

    func testMeasuredEstimateIsZeroForFilesThatWouldNotShrink() throws {
        let random = sandboxURL.appendingPathComponent("random.bin")
        var generator = SystemRandomNumberGenerator()
        try Data((0..<(300 * 1024)).map { _ in UInt8.random(in: 0...255, using: &generator) }).write(to: random)
        XCTAssertEqual(
            CompressionEstimate.measured.savings(
                atPath: random.path, isMachO: false,
                allocatedSize: allocatedSize(random)
            ),
            0
        )
    }

    func testEstimatesScaleWithWhatThinningKeeps() {
        XCTAssertEqual(CompressionEstimate.scaled(1_000_000, kept: 400_000, of: 800_000), 500_000)
        XCTAssertEqual(CompressionEstimate.scaled(1_000_000, kept: 800_000, of: 800_000), 1_000_000)
        XCTAssertEqual(CompressionEstimate.scaled(5000, kept: 400_000, of: 800_000), 0)
    }

    func testFilesThatShareTheirStorageAreNotCompressed() throws {
        let file = sandboxURL.appendingPathComponent("a.txt")
        try Data(String(repeating: "archify ", count: 100_000).utf8).write(to: file)
        XCTAssertTrue(ApplicationThinner.isCompressionCandidate(atPath: file.path))
        XCTAssertEqual(clonefile(file.path, file.path + ".copy", 0), 0)
        XCTAssertFalse(ApplicationThinner.isCompressionCandidate(atPath: file.path))
        XCTAssertTrue(ApplicationThinner.isCompressionCandidate(atPath: file.path, evenIfShared: true))

        // Its holes take no space.
        let sparse = sandboxURL.appendingPathComponent("sparse")
        try Data("start".utf8).write(to: sparse)
        XCTAssertEqual(truncate(sparse.path, 50_000_000), 0)
        XCTAssertFalse(ApplicationThinner.isCompressionCandidate(atPath: sparse.path))
    }

    func testTypicalSavingsByKindOfFile() {
        XCTAssertEqual(CompressionEstimate.typicalSavings(forPath: "/a/App", isMachO: true), 0.55)
        XCTAssertEqual(CompressionEstimate.typicalSavings(forPath: "/a/main.JS", isMachO: false), 0.65)
        XCTAssertEqual(CompressionEstimate.typicalSavings(forPath: "/a/movie.mov", isMachO: false), 0)
        XCTAssertEqual(CompressionEstimate.typicalSavings(forPath: "/a/icon.png", isMachO: false), 0.05)
        XCTAssertEqual(
            CompressionEstimate.byType.savings(
                atPath: "/a/main.js", isMachO: false, allocatedSize: 100_000
            ),
            65_000
        )
        // Savings under a disk block aren't worth counting.
        XCTAssertEqual(
            CompressionEstimate.byType.savings(
                atPath: "/a/main.js", isMachO: false, allocatedSize: 6_000
            ),
            0
        )
        XCTAssertEqual(
            CompressionEstimate.none.savings(
                atPath: "/a/main.js", isMachO: false, allocatedSize: 100_000
            ),
            0
        )
    }
}

final class LanguageProtectionTests: XCTestCase {
    func testLanguageCodeNormalizesRegionsScriptsAndLegacyNames() {
        XCTAssertEqual(LanguageProtection.languageCode("en_GB"), "en")
        XCTAssertEqual(LanguageProtection.languageCode("en-US"), "en")
        XCTAssertEqual(LanguageProtection.languageCode("English"), "en")
        XCTAssertEqual(LanguageProtection.languageCode("zh-Hans"), "zh")
        XCTAssertEqual(LanguageProtection.languageCode("pt_BR"), "pt")
    }

    func testGroupsFolderNamesByLanguageWithReadableNames() {
        XCTAssertEqual(LanguageProtection.languageKey("English"), "en")
        XCTAssertEqual(LanguageProtection.languageKey("pt_BR"), "pt-BR")
        XCTAssertEqual(LanguageProtection.languageKey("pt-BR"), "pt-BR")
        XCTAssertEqual(LanguageProtection.languageKey("zh-Hans"), "zh-Hans")

        let english = Locale(identifier: "en_US")
        XCTAssertEqual(LanguageProtection.displayName(forKey: "fr", locale: english), "French")
        XCTAssertEqual(
            LanguageProtection.displayName(forKey: "pt-BR", locale: english),
            "Portuguese (Brazil)"
        )
        XCTAssertEqual(LanguageProtection.displayName(forKey: "Base", locale: english), "Base")
    }

    func testProtectsDevelopmentRegionAndPreferredLanguages() {
        let protected = LanguageProtection.protectedLanguages(
            ["Base", "English", "en_GB", "fr", "de", "ja"],
            developmentLanguageCode: "en",
            preferredLanguageCodes: LanguageProtection.preferredLanguageCodes(
                ["de-DE"]
            )
        )

        XCTAssertEqual(protected, ["English", "en_GB", "de"])
    }

    func testEachPartOfAnAppKeepsALanguageItCanFallBackTo() throws {
        let app = FileManager.default.temporaryDirectory.appendingPathComponent("archify-lang-\(UUID().uuidString)/Test.app")
        defer { try? FileManager.default.removeItem(at: app.deletingLastPathComponent()) }
        func bundle(_ path: String, region: String?, languages: [String]) throws -> [String] {
            let contents = app.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            var info = ["CFBundleIdentifier": "test"]
            info["CFBundleDevelopmentRegion"] = region
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: contents.appendingPathComponent("Info.plist"))
            return try languages.map {
                let folder = contents.appendingPathComponent("Resources/\($0).lproj")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                return folder.path
            }
        }
        let main = try bundle("Contents", region: "en", languages: ["Base", "en", "de", "fr"])
        let french = try bundle("Contents/PlugIns/F.appex/Contents", region: "fr", languages: ["fr", "de"])
        let odd = try bundle("Contents/PlugIns/O.appex/Contents", region: "ja", languages: ["it", "es"])

        let kept = LanguageProtection.protectedFolders(
            main + french + odd, inApplication: app.path, preferredLanguageCodes: ["en"]
        )

        XCTAssertEqual(kept, Set([main[0], main[1], french[0]] + odd))
    }

    func testDevelopmentRegionDefaultsToEnglish() throws {
        let appURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("archify-lang-\(UUID().uuidString)/Test.app")
        defer {
            try? FileManager.default.removeItem(
                at: appURL.deletingLastPathComponent()
            )
        }
        try FileManager.default.createDirectory(
            at: appURL.appendingPathComponent("Contents"),
            withIntermediateDirectories: true
        )
        let infoURL = appURL.appendingPathComponent("Contents/Info.plist")

        try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleIdentifier": "test"],
            format: .xml,
            options: 0
        ).write(to: infoURL)
        XCTAssertEqual(
            LanguageProtection.developmentLanguageCode(inApplication: appURL.path),
            "en"
        )

        try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleDevelopmentRegion": "fr_CA"],
            format: .xml,
            options: 0
        ).write(to: infoURL)
        XCTAssertEqual(
            LanguageProtection.developmentLanguageCode(inApplication: appURL.path),
            "fr"
        )
    }
}

final class TransactionRecoveryTests: XCTestCase {
    private var root: URL!
    private var app: URL!
    private var defaults: UserDefaults!
    private var registry: TransactionRegistry!
    private var suiteName: String!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: TrashPolicy.realPath(NSTemporaryDirectory())!)
            .appendingPathComponent("TransactionRecoveryTests-\(UUID().uuidString)", isDirectory: true)
        app = root.appendingPathComponent("Example.app", isDirectory: true)
        try FileManager.default.createDirectory(
            at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true
        )
        suiteName = UserDefaults.testSuiteName()
        defaults = UserDefaults(suiteName: suiteName)
        registry = TransactionRegistry(defaults: defaults)
    }

    override func tearDownWithError() throws {
        defaults.removeTestSuite(named: suiteName)
        try? FileManager.default.removeItem(at: root)
    }

    private func identity(_ url: URL) throws -> (device: UInt64, inode: UInt64) {
        let id = try XCTUnwrap(FileSystemUtilities.identity(atPath: url.path))
        return (id.device, id.inode)
    }

    private func fingerprint(_ url: URL) throws -> [String: Any] {
        let folder = open(url.deletingLastPathComponent().path, O_RDONLY)
        defer { close(folder) }
        let print = try XCTUnwrap(FileFingerprint(name: url.lastPathComponent, in: folder))
        return ["contents": print.contents, "details": print.details]
    }

    func testMissingWorkNeedsMoreThanAMatchingDriveName() {
        let work = root.appendingPathComponent(ApplicationCopier.stagingPrefix + "absent")
        for disk in ["/Volumes/Example", "00000000-0000-0000-0000-000000000000"] {
            registry.volume = { _ in disk }
            registry.add(work)
            ApplicationThinner.recoverRegisteredWork(registry.paths, in: registry)
            XCTAssertEqual(registry.paths, [work.path])
        }
    }

    func testAnotherDiskWithTheSameWorkFolderStaysUntouched() throws {
        let work = root.appendingPathComponent(ApplicationCopier.stagingPrefix + "copy")
        let original = UUID().uuidString, other = UUID().uuidString
        registry.volume = { _ in original }
        registry.add(work)
        registry.volume = { _ in other }
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false)
        let file = work.appendingPathComponent("data")
        try Data("different disk".utf8).write(to: file)
        ApplicationThinner.recoverRegisteredWork(registry.paths, in: registry)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(registry.paths, [work.path])
    }

    func testInterruptedWorkIsKeptUntilItsDiskIsBack() throws {
        let transaction = try interruptedTransaction(["one"], swapped: 1)
        let copy = root.appendingPathComponent(ApplicationCopier.stagingPrefix + "test", isDirectory: true)
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
        registry.add(copy)
        let known = registry.paths
        XCTAssertEqual(known.count, 2)

        XCTAssertEqual(rename(root.path, root.path + "-away"), 0)
        ApplicationThinner.recoverRegisteredWork(known, in: registry)
        XCTAssertEqual(registry.paths, known)

        XCTAssertEqual(rename(root.path + "-away", root.path), 0)
        ApplicationThinner.recoverRegisteredWork(known, in: registry)
        XCTAssertEqual(registry.paths, [])
        XCTAssertEqual(try contents("one"), "original one")
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: transaction.path))
    }

    func testCleanupRemembersWorkIfTheDiskGoesAwayDuringCompression() throws {
        let thinner = ApplicationThinner(registry: registry)
        let away = root.path + "-away"
        thinner.isRunning = { _, patience in
            guard patience == 0 else { return false }
            XCTAssertEqual(rename(self.root.path, away), 0)
            return true
        }
        XCTAssertEqual(compress(thinner).error, ApplicationThinner.runningMessage)
        XCTAssertEqual(rename(away, root.path), 0)
        XCTAssertEqual(registry.paths.count, 1)
        ApplicationThinner.recoverRegisteredWork(registry.paths, in: registry)
        XCTAssertEqual(registry.paths, [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["Example.app"])
    }

    func testRecoveryKeepsAChangeMadeAfterTheInterruption() throws {
        let transaction = try interruptedTransaction(["one", "two"], swapped: 2)
        let file = app.appendingPathComponent("Contents/MacOS/one")
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: Data("NEW".utf8))
        try handle.close()

        XCTAssertFalse(ApplicationThinner(registry: registry).recoverTransaction(at: transaction))
        // The other file goes back, and nothing that has the edit or the
        // original of it is removed, however often it is tried.
        XCTAssertFalse(ApplicationThinner(registry: registry).recoverTransaction(at: transaction))

        XCTAssertEqual(try contents("one"), "NEWnned one")
        XCTAssertEqual(try contents("two"), "original two")
        XCTAssertEqual(try String(contentsOf: transaction.appendingPathComponent("prepared-one"), encoding: .utf8), "original one")
        XCTAssertEqual(registry.paths, [transaction.path])
    }

    private func compress(_ thinner: ApplicationThinner) -> (ok: Bool, error: String?) {
        let done = expectation(description: "compress")
        var result: (Bool, String?) = (false, nil)
        thinner.compressApplication(atPath: app.path) { result = ($0, $1); done.fulfill() }
        wait(for: [done], timeout: 30)
        return result
    }

    func testAnAppThatChangedSinceTheScanIsLeftAlone() throws {
        let info = app.appendingPathComponent("Contents/Info.plist")
        let data = app.appendingPathComponent("Contents/MacOS/data")
        try Data("one".utf8).write(to: info)
        try Data(repeating: 65, count: 400_000).write(to: data)
        let scanned = try XCTUnwrap(AppRevision(path: app.path)).text
        try Data("two, longer".utf8).write(to: info)

        func compress(_ revision: String) -> (Bool, String?) {
            let done = expectation(description: "compress")
            var result: (Bool, String?) = (false, nil)
            ApplicationThinner(registry: registry).compressApplication(atPath: app.path, revision: revision) {
                result = ($0, $1)
                done.fulfill()
            }
            wait(for: [done], timeout: 30)
            return result
        }
        let refused = compress(scanned)
        XCTAssertFalse(refused.0)
        XCTAssertEqual(refused.1, ApplicationThinner.changedSinceScanMessage)
        XCTAssertFalse(TransparentCompression.isCompressed(atPath: data.path))
        XCTAssertEqual(registry.paths, [])
        // Optimizing doesn't count as such a change, so the next step goes on.
        let now = try XCTUnwrap(AppRevision(path: app.path)).text
        XCTAssertTrue(compress(now).0)
        XCTAssertTrue(TransparentCompression.isCompressed(atPath: data.path))
        XCTAssertTrue(compress(now).0)
    }

    func testNoCodeGoesFromAnAppThatCannotAllBeRead() throws {
        let program = app.appendingPathComponent("Contents/MacOS/Test")
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: program.path)
        let before = MachOInspector.architectures(atPath: program.path)
        XCTAssertGreaterThan(before?.count ?? 0, 1)
        let hidden = app.appendingPathComponent("Contents/PlugIns")
        try FileManager.default.createDirectory(at: hidden, withIntermediateDirectories: true)
        chmod(hidden.path, 0)
        defer { chmod(hidden.path, 0o755) }

        let done = expectation(description: "thin")
        var result: (Bool, String?) = (true, nil)
        ApplicationThinner(registry: registry).thinApplication(
            atPath: app.path, targetArchitecture: before?.last ?? "", compress: false
        ) {
            result = ($0, $1)
            done.fulfill()
        }
        wait(for: [done], timeout: 30)
        XCTAssertFalse(result.0)
        XCTAssertEqual(result.1, ApplicationThinner.unreadableMessage)
        XCTAssertEqual(MachOInspector.architectures(atPath: program.path), before)
    }

    func testNothingNewStartsOnAnAppWhoseRecordCannotBeRead() throws {
        let transaction = try interruptedTransaction(["one", "two"], swapped: 1)
        let record = transaction.appendingPathComponent("transaction.plist")
        chmod(record.path, 0)
        defer { chmod(record.path, 0o600) }

        let result = compress(ApplicationThinner(registry: registry))

        XCTAssertFalse(result.ok)
        XCTAssertEqual(result.error, ApplicationThinner.interruptedChangeMessage)
        XCTAssertEqual(registry.paths, [transaction.path])
    }

    func testAnotherChangeToTheSameAppWaitsItsTurn() throws {
        let folder = open(app.path, O_RDONLY)
        defer { close(folder) }
        XCTAssertEqual(flock(folder, LOCK_EX | LOCK_NB), 0)
        XCTAssertEqual(compress(ApplicationThinner(registry: registry)).error, ApplicationThinner.alreadyChangingMessage)
    }

    func testLeavesAnAppAloneWhileAProgramCanWriteToIt() throws {
        let file = app.appendingPathComponent("Contents/MacOS/data")
        try Data(repeating: 65, count: 2_000_000).write(to: file)
        let writer = open(file.path, O_RDWR)
        defer { close(writer) }
        let stamp = OpenFiles.Identity(try XCTUnwrap(FileStamp(path: file.path)))

        // Open before the change, and only seen after it.
        for looks in [1, 2] {
            let thinner = ApplicationThinner(registry: registry)
            var count = 0
            thinner.writers = {
                count += 1
                return (count >= looks ? [stamp] : [], [])
            }
            let result = compress(thinner)
            XCTAssertFalse(result.ok)
            XCTAssertEqual(result.error, ApplicationThinner.inUseMessage)
            XCTAssertEqual(FileStamp(path: file.path).map(OpenFiles.Identity.init), stamp)
        }

        // One nobody sees, that writes and puts the date back.
        let thinner = ApplicationThinner(registry: registry)
        var count = 0
        thinner.writers = {
            count += 1
            if count == 2 {
                var info = stat()
                fstat(writer, &info)
                pwrite(writer, "EDIT", 4, 0)
                var dates = [info.st_atimespec, info.st_mtimespec]
                futimens(writer, &dates)
            }
            return ([], [])
        }
        XCTAssertEqual(compress(thinner).error, ApplicationThinner.inUseMessage)
        XCTAssertEqual(try Data(contentsOf: file).prefix(4), Data("EDIT".utf8))
        XCTAssertTrue(registry.paths.isEmpty)
        // Once nobody writes anymore, it works.
        XCTAssertTrue(compress(ApplicationThinner(registry: registry)).ok)
        XCTAssertEqual(try Data(contentsOf: file).prefix(5), Data("EDITA".utf8))
    }

    /// A transaction directory as a commit leaves it after swapping the
    /// first `swapped` of `names`, with its record.
    private func interruptedTransaction(
        _ names: [String],
        swapped: Int,
        marker: Bool = true,
        record: Bool = true
    ) throws -> URL {
        let transaction = root.appendingPathComponent(ApplicationThinner.transactionPrefix + UUID().uuidString)
        try FileManager.default.createDirectory(at: transaction, withIntermediateDirectories: false)
        if marker {
            FileManager.default.createFile(atPath: transaction.appendingPathComponent("archify-transaction").path, contents: Data())
        }
        var entries: [[String: Any]] = []
        for (index, name) in names.enumerated() {
            let original = app.appendingPathComponent("Contents/MacOS/\(name)")
            try Data("original \(name)".utf8).write(to: original)
            let prepared = transaction.appendingPathComponent("prepared-\(name)")
            try Data("thinned \(name)".utf8).write(to: prepared)
            let originalID = try identity(original)
            let preparedID = try identity(prepared)
            entries.append([
                "relativePath": "Contents/MacOS/\(name)", "backupName": "prepared-\(name)",
                "originalDevice": originalID.device, "originalInode": originalID.inode,
                "replacementDevice": preparedID.device, "replacementInode": preparedID.inode,
                "originalContents": try fingerprint(original), "replacementContents": try fingerprint(prepared)
            ])
            if index < swapped {
                XCTAssertEqual(renamex_np(prepared.path, original.path, UInt32(RENAME_SWAP)), 0)
            }
        }
        if record {
            let appID = try identity(app)
            let manifest: [String: Any] = [
                "applicationPath": app.path, "applicationDevice": appID.device,
                "applicationInode": appID.inode, "entries": entries
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: manifest, format: .binary, options: 0)
            try data.write(to: transaction.appendingPathComponent("transaction.plist"))
        }
        registry.add(transaction)
        return transaction
    }

    private func contents(_ name: String) throws -> String {
        try String(contentsOf: app.appendingPathComponent("Contents/MacOS/\(name)"), encoding: .utf8)
    }

    func testOldTransactionWithoutFingerprintsKeepsBothVersions() throws {
        let transaction = try interruptedTransaction(["one"], swapped: 1)
        let url = transaction.appendingPathComponent("transaction.plist")
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)
        var manifest = try XCTUnwrap(plist as? [String: Any])
        var entries = try XCTUnwrap(manifest["entries"] as? [[String: Any]])
        entries[0].removeValue(forKey: "originalContents")
        entries[0].removeValue(forKey: "replacementContents")
        manifest["entries"] = entries
        try PropertyListSerialization.data(fromPropertyList: manifest, format: .binary, options: 0).write(to: url)
        let file = app.appendingPathComponent("Contents/MacOS/one")
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: Data("changed".utf8))
        try handle.close()

        XCTAssertFalse(ApplicationThinner(registry: registry).recoverTransaction(at: transaction))
        XCTAssertEqual(try contents("one"), "changed one")
        XCTAssertEqual(try String(contentsOf: transaction.appendingPathComponent("prepared-one"), encoding: .utf8), "original one")
    }

    func testOldTransactionWithoutFingerprintsWithRestoredDate() throws {
        let transaction = try interruptedTransaction(["one"], swapped: 1)
        let url = transaction.appendingPathComponent("transaction.plist")
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)
        var manifest = try XCTUnwrap(plist as? [String: Any])
        var entries = try XCTUnwrap(manifest["entries"] as? [[String: Any]])
        entries[0].removeValue(forKey: "originalContents")
        entries[0].removeValue(forKey: "replacementContents")
        manifest["entries"] = entries
        try PropertyListSerialization.data(fromPropertyList: manifest, format: .binary, options: 0).write(to: url)
        let file = app.appendingPathComponent("Contents/MacOS/one")
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: Data("changed".utf8))
        try handle.close()
        let source = open(transaction.appendingPathComponent("prepared-one").path, O_RDONLY)
        let destination = open(file.path, O_RDWR)
        XCTAssertEqual(fcopyfile(source, destination, nil, copyfile_flags_t(COPYFILE_METADATA)), 0)
        close(source)
        close(destination)
        XCTAssertEqual(try contents("one"), "changed one")

        XCTAssertFalse(ApplicationThinner(registry: registry).recoverTransaction(at: transaction))
        XCTAssertEqual(try contents("one"), "changed one")
        XCTAssertEqual(try String(contentsOf: transaction.appendingPathComponent("prepared-one"), encoding: .utf8), "original one")
    }

    func testOldTransactionWithoutFingerprintsAfterSecondInterruption() throws {
        let transaction = try interruptedTransaction(["one"], swapped: 1)
        let url = transaction.appendingPathComponent("transaction.plist")
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)
        var manifest = try XCTUnwrap(plist as? [String: Any])
        var entries = try XCTUnwrap(manifest["entries"] as? [[String: Any]])
        entries[0].removeValue(forKey: "originalContents")
        entries[0].removeValue(forKey: "replacementContents")
        manifest["entries"] = entries
        try PropertyListSerialization.data(fromPropertyList: manifest, format: .binary, options: 0).write(to: url)
        let file = app.appendingPathComponent("Contents/MacOS/one")
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: Data("changed".utf8))
        try handle.close()

        XCTAssertEqual(renamex_np(file.path, transaction.appendingPathComponent("prepared-one").path, UInt32(RENAME_SWAP)), 0)
        XCTAssertFalse(ApplicationThinner(registry: registry).recoverTransaction(at: transaction))
        XCTAssertEqual(try contents("one"), "original one")
        XCTAssertEqual(try String(contentsOf: transaction.appendingPathComponent("prepared-one"), encoding: .utf8), "changed one")
    }

    func testRecoveryKeepsAFileMappedForWritingAfterClose() throws {
        let transaction = try interruptedTransaction(["one"], swapped: 1)
        let file = app.appendingPathComponent("Contents/MacOS/one")
        let saved = transaction.appendingPathComponent("prepared-one")
        let writer = OpenFiles.Identity(try XCTUnwrap(FileStamp(path: file.path)))
        let handle = try FileHandle(forUpdating: file)
        let mapping = try XCTUnwrap(mmap(nil, 11, PROT_READ | PROT_WRITE, MAP_SHARED, handle.fileDescriptor, 0))
        try handle.close()
        guard mapping != MAP_FAILED else { return XCTFail("Could not map the test file") }
        defer { munmap(mapping, 11) }
        let thinner = ApplicationThinner(registry: registry)
        thinner.writers = { ([], [writer]) }
        XCTAssertFalse(thinner.recoverTransaction(at: transaction))
        XCTAssertEqual(try contents("one"), "original one")
        mapping.storeBytes(of: UInt8(ascii: "T"), as: UInt8.self)
        XCTAssertEqual(msync(mapping, 11, MS_SYNC), 0)
        XCTAssertEqual(try String(contentsOf: saved, encoding: .utf8), "Thinned one")
    }

    func testReinstallKeepsAFileStillBeingWrittenDuringRecovery() throws {
        let transaction = try interruptedTransaction(["one"], swapped: 1)
        let file = app.appendingPathComponent("Contents/MacOS/one")
        let saved = transaction.appendingPathComponent("prepared-one")
        let handle = try FileHandle(forWritingTo: file)
        let writer = OpenFiles.Identity(try XCTUnwrap(FileStamp(path: file.path)))
        let thinner = ApplicationThinner(registry: registry)
        thinner.writers = { ([writer], []) }

        // Recovery puts the original back, but the open file follows the swap.
        XCTAssertFalse(thinner.recoverTransaction(at: transaction))
        XCTAssertEqual(try contents("one"), "original one")
        try FileManager.default.removeItem(at: app)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("updated one".utf8).write(to: file)
        XCTAssertTrue(thinner.recoverTransaction(at: transaction))
        XCTAssertTrue(FileManager.default.fileExists(atPath: saved.path))

        try handle.write(contentsOf: Data("changed".utf8))
        try handle.close()
        ApplicationThinner.recoverRegisteredWork(registry.paths, in: registry)
        XCTAssertEqual(try String(contentsOf: saved, encoding: .utf8), "changed one")
        XCTAssertEqual(try contents("one"), "updated one")
        XCTAssertEqual(registry.paths, [transaction.path])
    }

    func testReinstallKeepsAnOriginalEditedThroughAnOpenFile() throws {
        let transaction = try interruptedTransaction(["one"], swapped: 0)
        let file = app.appendingPathComponent("Contents/MacOS/one")
        let saved = transaction.appendingPathComponent("prepared-one")
        let handle = try FileHandle(forWritingTo: file)
        XCTAssertEqual(renamex_np(file.path, saved.path, UInt32(RENAME_SWAP)), 0)
        try handle.write(contentsOf: Data("edited".utf8))
        try handle.close()
        try FileManager.default.removeItem(at: app)

        ApplicationThinner.recoverRegisteredWork(registry.paths, in: registry)
        XCTAssertEqual(try String(contentsOf: saved, encoding: .utf8), "editedal one")
        XCTAssertEqual(registry.paths, [transaction.path])
    }

    func testReinstallKeepsAnEditLeftInAnOldTransaction() throws {
        let transaction = try interruptedTransaction(["one"], swapped: 1)
        let url = transaction.appendingPathComponent("transaction.plist")
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)
        var manifest = try XCTUnwrap(plist as? [String: Any])
        var entries = try XCTUnwrap(manifest["entries"] as? [[String: Any]])
        entries[0].removeValue(forKey: "originalContents")
        entries[0].removeValue(forKey: "replacementContents")
        manifest["entries"] = entries
        try PropertyListSerialization.data(fromPropertyList: manifest, format: .binary, options: 0).write(to: url)

        // 1.7 stopped while putting back the original. Only staging has the edit.
        let file = app.appendingPathComponent("Contents/MacOS/one")
        let saved = transaction.appendingPathComponent("prepared-one")
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: Data("changed".utf8))
        try handle.close()
        XCTAssertEqual(renamex_np(file.path, saved.path, UInt32(RENAME_SWAP)), 0)
        try FileManager.default.removeItem(at: app)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("updated one".utf8).write(to: file)

        ApplicationThinner.recoverRegisteredWork(registry.paths, in: registry)
        XCTAssertEqual(try contents("one"), "updated one")
        XCTAssertEqual(try String(contentsOf: saved, encoding: .utf8), "changed one")
        XCTAssertNotEqual(compress(ApplicationThinner(registry: registry)).error, ApplicationThinner.interruptedChangeMessage)
        XCTAssertEqual(try String(contentsOf: saved, encoding: .utf8), "changed one")
    }

    func testPutsBackEverySwappedFileOfAnInterruptedCommit() throws {
        let transaction = try interruptedTransaction(["one", "two", "three"], swapped: 2)
        XCTAssertEqual(try contents("one"), "thinned one")

        ApplicationThinner.recoverRegisteredWork(registry.paths, in: registry)

        XCTAssertEqual(try contents("one"), "original one")
        XCTAssertEqual(try contents("two"), "original two")
        XCTAssertEqual(try contents("three"), "original three")
        XCTAssertFalse(FileManager.default.fileExists(atPath: transaction.path))
        XCTAssertTrue(registry.paths.isEmpty)
    }

    func testRemovesATransactionWithNoRecordWithoutTouchingTheApp() throws {
        let transaction = try interruptedTransaction(["one"], swapped: 0, record: false)

        XCTAssertTrue(ApplicationThinner(registry: registry).recoverTransaction(at: transaction))

        XCTAssertEqual(try contents("one"), "original one")
        XCTAssertFalse(FileManager.default.fileExists(atPath: transaction.path))
    }

    func testLeavesDirectoriesFromOlderVersionsAlone() throws {
        let transaction = try interruptedTransaction(["one"], swapped: 1, marker: false)

        XCTAssertFalse(ApplicationThinner(registry: registry).recoverTransaction(at: transaction))

        XCTAssertTrue(FileManager.default.fileExists(atPath: transaction.path))
        XCTAssertEqual(try contents("one"), "thinned one")
    }

    func testDoesNotTouchAnAppReplacedSinceTheCrash() throws {
        let transaction = try interruptedTransaction(["one"], swapped: 1)
        // An update replaced the whole app.
        try FileManager.default.removeItem(at: app)
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        try Data("updated one".utf8).write(to: app.appendingPathComponent("Contents/MacOS/one"))

        XCTAssertTrue(ApplicationThinner(registry: registry).recoverTransaction(at: transaction))

        XCTAssertEqual(try contents("one"), "updated one")
        XCTAssertFalse(FileManager.default.fileExists(atPath: transaction.path))
    }

    func testKeepsTheTransactionWhenAFileChangedSince() throws {
        let transaction = try interruptedTransaction(["one"], swapped: 1)
        let file = app.appendingPathComponent("Contents/MacOS/one")
        try FileManager.default.removeItem(at: file)
        try Data("something else".utf8).write(to: file)

        XCTAssertFalse(ApplicationThinner(registry: registry).recoverTransaction(at: transaction))

        XCTAssertEqual(try contents("one"), "something else")
        XCTAssertTrue(FileManager.default.fileExists(atPath: transaction.appendingPathComponent("prepared-one").path))
        XCTAssertEqual(registry.paths, [transaction.path])
    }

    func testFindsAnAppRenamedSinceTheCrash() throws {
        let transaction = try interruptedTransaction(["one"], swapped: 1)
        let renamed = root.appendingPathComponent("Renamed.app")
        try FileManager.default.moveItem(at: app, to: renamed)
        app = renamed

        XCTAssertTrue(ApplicationThinner(registry: registry).recoverTransaction(at: transaction))

        XCTAssertEqual(try contents("one"), "original one")
        XCTAssertFalse(FileManager.default.fileExists(atPath: transaction.path))
    }

    func testKeepsTheOriginalsWhenTheRecordCannotBeRead() throws {
        let transaction = try interruptedTransaction(["one"], swapped: 1)
        try Data("damaged".utf8).write(to: transaction.appendingPathComponent("transaction.plist"))

        XCTAssertFalse(ApplicationThinner(registry: registry).recoverTransaction(at: transaction))

        XCTAssertTrue(FileManager.default.fileExists(atPath: transaction.appendingPathComponent("prepared-one").path))
        XCTAssertEqual(registry.paths, [transaction.path])
    }

    func testLeavesATransactionThatIsStillRunning() throws {
        let transaction = try interruptedTransaction(["one"], swapped: 1)
        let marker = open(transaction.appendingPathComponent("archify-transaction").path, O_RDONLY)
        defer { close(marker) }
        XCTAssertEqual(flock(marker, LOCK_EX | LOCK_NB), 0)

        XCTAssertFalse(ApplicationThinner(registry: registry).recoverTransaction(at: transaction))

        XCTAssertEqual(try contents("one"), "thinned one")
    }

    func testPutsAnInterruptedChangeBackBeforeANewOne() throws {
        _ = try interruptedTransaction(["one"], swapped: 1)
        let done = expectation(description: "compress")
        ApplicationThinner(registry: registry).compressApplication(atPath: app.path) { _, _ in done.fulfill() }
        wait(for: [done], timeout: 20)

        XCTAssertEqual(try contents("one"), "original one")
        XCTAssertTrue(registry.paths.isEmpty)
    }

    func testRemovesUnfinishedCopies() throws {
        let staging = root.appendingPathComponent(ApplicationCopier.stagingPrefix + "abc")
        try FileManager.default.createDirectory(at: staging.appendingPathComponent("Half.app"), withIntermediateDirectories: true)
        registry.add(staging)

        ApplicationThinner.recoverRegisteredWork(registry.paths, in: registry)

        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
        XCTAssertTrue(registry.paths.isEmpty)
    }

    func testCompletedTransactionsLeaveNothingToRecover() throws {
        let binary = app.appendingPathComponent("Contents/MacOS/data")
        try Data(repeating: 0x41, count: 200_000).write(to: binary)
        let done = expectation(description: "compress")
        ApplicationThinner(registry: registry).compressApplication(atPath: app.path) { success, error in
            XCTAssertTrue(success, error ?? "")
            done.fulfill()
        }
        wait(for: [done], timeout: 20)

        XCTAssertTrue(registry.paths.isEmpty)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: root.path)
            .filter { $0.hasPrefix(ApplicationThinner.transactionPrefix) }
        XCTAssertEqual(leftovers, [])
    }
}
