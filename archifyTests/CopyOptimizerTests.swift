import Foundation
import XCTest

/// Optimize a Copy, with real programs signed on this Mac.
final class CopyOptimizerTests: XCTestCase {
    private var root: URL!
    private var app: URL!
    private var output: URL!
    private let target = ProcessInfo.processInfo.machineArchitecture

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: TrashPolicy.realPath(NSTemporaryDirectory())!)
            .appendingPathComponent("CopyOptimizerTests-\(UUID().uuidString)")
        app = root.appendingPathComponent("Example.app")
        output = root.appendingPathComponent("Output")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try makeBundle(app, program: "Example", identifier: "test.example")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeBundle(_ bundle: URL, program: String, identifier: String) throws {
        let contents = bundle.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: contents.path + "/MacOS/" + program)
        try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleExecutable": program, "CFBundleIdentifier": identifier, "CFBundlePackageType": "APPL"],
            format: .xml, options: 0
        ).write(to: contents.appendingPathComponent("Info.plist"))
    }

    private func sign(_ path: String, _ entitlements: [String: Any] = [:]) throws {
        let file = root.appendingPathComponent("entitlements.plist")
        try PropertyListSerialization.data(fromPropertyList: entitlements, format: .xml, options: 0).write(to: file)
        XCTAssertEqual(run("/usr/bin/codesign", ["--force", "--sign", "-", "--entitlements", file.path, path]), 0)
    }

    private func run(_ tool: String, _ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return -1 }
        process.waitUntilExit()
        return process.terminationStatus
    }

    private func optimizer(openOnce: ((String) throws -> Void)? = nil) -> CopyOptimizer {
        var optimizer = CopyOptimizer(measure: { _ in 1 }, log: { _ in }, openOnce: openOnce)
        optimizer.registry = nil
        optimizer.undo = UndoStore(folder: root.appendingPathComponent("Undo"))
        return optimizer
    }

    private func options(_ signing: CopyOptions.Signing = .preserve) -> CopyOptions {
        CopyOptions(app: app.path, folder: output.path, architecture: target, signing: signing)
    }

    private func architectures(_ path: String) -> Int {
        MachOInspector.architectures(atPath: path)?.count ?? 0
    }

    func testMakesASmallerCopyAndLeavesTheOriginalAlone() throws {
        try sign(app.path)
        let program = "/Contents/MacOS/Example"
        let before = try Data(contentsOf: URL(fileURLWithPath: app.path + program))

        let result = try optimizer().run(options())

        XCTAssertEqual(result.path, output.path + "/Example.app")
        XCTAssertEqual(result.notes, [])
        XCTAssertEqual(architectures(result.path + program), 1)
        XCTAssertTrue(TransparentCompression.isCompressed(atPath: result.path + program))
        XCTAssertEqual(run("/usr/bin/codesign", ["--verify", "--deep", "--strict", result.path]), 0)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: app.path + program)), before)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: output.path), ["Example.app"])
    }

    func testCompressionCanBeOff() throws {
        try sign(app.path)
        var options = options()
        options.compresses = false
        let result = try optimizer().run(options)
        XCTAssertFalse(TransparentCompression.isCompressed(atPath: result.path + "/Contents/MacOS/Example"))
    }

    func testEachProgramKeepsItsOwnEntitlements() throws {
        let helper = app.appendingPathComponent("Contents/Library/Helper.app")
        try makeBundle(helper, program: "Helper", identifier: "test.example.helper")
        try sign(helper.path, ["com.apple.security.network.client": true])
        try sign(app.path, ["com.apple.security.device.camera": true, "com.apple.developer.icloud-services": ["CloudKit"]])

        let result = try optimizer().run(options(.adHoc(keepsEntitlements: true)))

        let signer = CopySigner()
        XCTAssertEqual(Set(try signer.entitlements(of: result.path)?.keys.map { $0 } ?? []), ["com.apple.security.device.camera"])
        XCTAssertEqual(
            Set(try signer.entitlements(of: result.path + "/Contents/Library/Helper.app")?.keys.map { $0 } ?? []),
            ["com.apple.security.network.client"]
        )
        XCTAssertEqual(result.notes.count, 1)
        XCTAssertTrue(result.notes[0].hasPrefix("Example loses"), result.notes[0])
        // macOS starts it, and signing didn't undo the compression.
        XCTAssertEqual(run(result.path + "/Contents/MacOS/Example", []), 0)
        XCTAssertTrue(TransparentCompression.isCompressed(atPath: result.path + "/Contents/MacOS/Example"))
    }

    func testAFailureLeavesNoCopy() throws {
        try sign(app.path)
        XCTAssertThrowsError(try optimizer(openOnce: { _ in throw CopyOptimizer.Failure(message: "No") }).run(options()))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: output.path), [])
    }

    func testAnAppThatChangesDuringTheCopyLeavesTheOldCopyAlone() throws {
        let resource = app.appendingPathComponent("Contents/Resources/data")
        try FileManager.default.createDirectory(at: resource.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("one".utf8).write(to: resource)
        try sign(app.path)
        let old = output.appendingPathComponent("Example.app")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        for signing in [CopyOptions.Signing.preserve, .adHoc(keepsEntitlements: false)] {
            try Data("one".utf8).write(to: resource)
            var options = options(signing)
            options.replaces = ReviewedItem(path: old.path)
            // After it was checked, and before it is copied.
            var optimizer = CopyOptimizer(measure: { _ in 1 }, log: { message in
                if message.contains("Copying it") { try? Data("two".utf8).write(to: resource) }
            })
            optimizer.registry = nil
            optimizer.undo = UndoStore(folder: root.appendingPathComponent("Undo"))
            XCTAssertThrowsError(try optimizer.run(options)) { XCTAssertTrue($0.localizedDescription.contains("changed while"), "\($0)") }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: output.path), ["Example.app"])
            XCTAssertEqual(ReviewedItem(path: old.path), options.replaces)
        }
    }

    func testACopyThatChangedItselfWhenOpenedIsNotKept() throws {
        try sign(app.path)
        XCTAssertThrowsError(try optimizer(openOnce: { copy in
            try Data("x".utf8).write(to: URL(fileURLWithPath: copy + "/Contents/added"))
        }).run(options()))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: output.path), [])
    }

    func testPreservingTheSignatureKeepsTheOriginalLevelOfChecking() throws {
        try sign(app.path)
        XCTAssertEqual(ApplicationThinner.signatureStrength(ofApplication: app.path), 0)
        XCTAssertThrowsError(try optimizer(openOnce: { copy in
            // This Finder flag fails strict verification but passes the ordinary check.
            var info = [UInt8](repeating: 0, count: 32)
            info[10...13] = [0xFF, 0xFF, 0xFF, 0xFF]
            XCTAssertEqual(setxattr(copy, "com.apple.FinderInfo", info, info.count, 0, 0), 0)
            XCTAssertEqual(ApplicationThinner.signatureState(ofApplication: copy), .valid)
            XCTAssertEqual(ApplicationThinner.signatureStrength(ofApplication: copy), 1)
        }).run(options()))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: output.path), [])
    }

    func testAStoppedCopyIsRememberedUntilItsDestinationReturns() throws {
        let suite = UserDefaults.testSuiteName()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removeTestSuite(named: suite) }
        let registry = TransactionRegistry(defaults: defaults)
        let away = root.appendingPathComponent("Away")
        XCTAssertThrowsError(try ApplicationCopier(registry: registry).copyApplication(
            from: app.path, toDirectory: output.path, prepare: { _ in
                try FileManager.default.moveItem(at: self.output, to: away)
                throw CopyOptimizer.Failure(message: "Disconnected")
            }
        ))
        XCTAssertEqual(registry.paths.count, 1)
        try FileManager.default.moveItem(at: away, to: output)
        ApplicationThinner.recoverRegisteredWork(registry.paths, in: registry)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: output.path), [])
        XCTAssertEqual(registry.paths, [])
    }

    /// Runs only a test program, which exits as soon as its input closes.
    private func backgroundProgram(in folder: String, input: Pipe) throws -> Process {
        let program = folder + "/Background"
        try FileManager.default.copyItem(atPath: "/bin/cat", toPath: program)
        try sign(program)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: program)
        process.standardInput = input
        try process.run()
        XCTAssertTrue(OpenFiles.isRunning(in: folder))
        return process
    }

    func testFailedPreparationKeepsTheCopyWhileItsBackgroundProgramRuns() throws {
        let input = Pipe()
        var child: Process?
        defer {
            // One that macOS is still checking never reads its input.
            child?.terminate()
            child?.waitUntilExit()
        }
        var staged = ""
        XCTAssertThrowsError(try ApplicationCopier().copyApplication(
            from: app.path, toDirectory: output.path, prepare: { copy in
                staged = copy
                child = try self.backgroundProgram(in: copy, input: input)
                throw CopyOptimizer.Failure(message: "Stopped")
            }
        )) { XCTAssertTrue($0 is ApplicationCopier.CopyStillOpen) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged + "/Contents/Info.plist"))
    }

    func testReplaceLeavesAnAppThatOpenedDuringTheCopyAlone() throws {
        let old = output.appendingPathComponent("Example.app")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        let input = Pipe()
        var child: Process?
        defer {
            // One that macOS is still checking never reads its input.
            child?.terminate()
            child?.waitUntilExit()
        }
        var moved: [String] = []
        XCTAssertThrowsError(try ApplicationCopier().copyApplication(
            from: app.path, toDirectory: output.path, replacing: { moved.append($0); return { nil } },
            prepare: { _ in child = try self.backgroundProgram(in: old.path, input: input) }
        ))
        XCTAssertEqual(moved, [])
        XCTAssertNotNil(child)
    }

    func testACopyThatIsStillOpenIsNotDeleted() throws {
        try sign(app.path)
        XCTAssertThrowsError(try optimizer(openOnce: { _ in throw ApplicationCopier.CopyStillOpen() }).run(options()))
        let left = try FileManager.default.contentsOfDirectory(atPath: output.path)
        XCTAssertEqual(left.count, 1)
        XCTAssertTrue(left.first?.hasPrefix(ApplicationCopier.stagingPrefix) == true)
    }

    func testNothingIsReplacedUntilTheNewCopyIsReady() throws {
        try sign(app.path)
        let old = output.appendingPathComponent("Example.app")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        var moved: [String] = []
        let copier = ApplicationCopier()

        XCTAssertThrowsError(try copier.copyApplication(
            from: app.path, toDirectory: output.path, replacing: { moved.append($0); return { nil } },
            prepare: { _ in throw CopyOptimizer.Failure(message: "No") }
        ))
        XCTAssertEqual(moved, [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path))

        // The old one is moved away and put back if its place is taken.
        var wasPutBack = false
        XCTAssertThrowsError(try copier.copyApplication(
            from: app.path, toDirectory: output.path, replacing: { _ in { wasPutBack = true; return nil } }
        ))
        XCTAssertTrue(wasPutBack)
    }

    func testTheOldAppStaysWhenTheNewCopyIsGone() throws {
        try sign(app.path)
        let old = output.appendingPathComponent("Example.app")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        var moved: [String] = []
        XCTAssertThrowsError(try ApplicationCopier().copyApplication(
            from: app.path, toDirectory: output.path, replacing: { moved.append($0); return { nil } },
            prepare: { try FileManager.default.removeItem(atPath: $0) }
        ))
        XCTAssertEqual(moved, [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path))
    }

    func testSaysWhereTheOldAppIsWhenItCannotGoBack() throws {
        try sign(app.path)
        let old = output.appendingPathComponent("Example.app")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        XCTAssertThrowsError(try ApplicationCopier().copyApplication(
            from: app.path, toDirectory: output.path, replacing: { _ in { "/somewhere/Example.app" } }
        )) { XCTAssertTrue($0.localizedDescription.contains("/somewhere/Example.app"), $0.localizedDescription) }
    }

    func testSaysWhenTheOriginalWasDamagedOrNotSigned() throws {
        try sign(app.path)
        XCTAssertEqual(ApplicationThinner.signatureState(ofApplication: app.path), .valid)
        try Data("x".utf8).write(to: app.appendingPathComponent("Contents/added"))
        XCTAssertEqual(ApplicationThinner.signatureState(ofApplication: app.path), .invalid)
        let result = try optimizer().run(options())
        XCTAssertTrue(result.notes.contains { $0.contains("signature is damaged") }, "\(result.notes)")

        let plain = root.appendingPathComponent("Plain.app/Contents")
        try FileManager.default.createDirectory(at: plain.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: plain.appendingPathComponent("MacOS/Plain"))
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleExecutable": "Plain"], format: .xml, options: 0)
            .write(to: plain.appendingPathComponent("Info.plist"))
        XCTAssertEqual(ApplicationThinner.signatureState(ofApplication: plain.deletingLastPathComponent().path), .unsigned)
    }

    func testRefusesToReplaceWhatHoldsTheOriginal() throws {
        let outer = root.appendingPathComponent("Outer.app")
        let inner = outer.appendingPathComponent("Contents/Example.app")
        try makeBundle(outer, program: "Outer", identifier: "test.outer")
        try makeBundle(inner, program: "Example", identifier: "test.inner")
        XCTAssertThrowsError(try ApplicationCopier().copyApplication(
            from: inner.path, toDirectory: root.path, named: "Outer.app", replacing: { _ in XCTFail("moved"); return { nil } }
        ))
        XCTAssertTrue(ApplicationCopier.contains(root.path + "/OUTER.app/Contents", inner.path)
            || !FileManager.default.fileExists(atPath: root.path + "/OUTER.app"))
        XCTAssertFalse(ApplicationCopier.contains(output.path, inner.path))
    }
}
