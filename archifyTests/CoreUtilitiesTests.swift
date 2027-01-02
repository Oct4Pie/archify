import Darwin
import Foundation
import XCTest

final class ProcessInfoArchitectureTests: XCTestCase {
    func testAppleSiliconHardwareIsReportedUnderRosetta() {
        var arm64Supported: Int32 = 0
        var size = MemoryLayout<Int32>.size

        guard sysctlbyname(
            "hw.optional.arm64",
            &arm64Supported,
            &size,
            nil,
            0
        ) == 0,
        arm64Supported == 1 else {
            return
        }

        XCTAssertEqual(ProcessInfo.processInfo.machineArchitecture, "arm64")
    }
}

final class MachOUtilitiesTests: XCTestCase {
    func testRecognizesAllSupportedMachOMagicNumbers() {
        for magic in MachOUtilities.magicNumbers {
            let data = bigEndianData(magic)
            XCTAssertTrue(MachOUtilities.isMachOMagic(data), String(format: "0x%08X", magic))
        }
    }

    func testRecognizesMagicWithTrailingBytes() {
        var data = bigEndianData(0xCAFEBABF)
        data.append(contentsOf: [0x00, 0x01, 0x02])
        XCTAssertTrue(MachOUtilities.isMachOMagic(data))
    }

    func testRejectsShortAndUnknownHeaders() {
        XCTAssertFalse(MachOUtilities.isMachOMagic(Data()))
        XCTAssertFalse(MachOUtilities.isMachOMagic(Data([0xFE, 0xED, 0xFA])))
        XCTAssertFalse(MachOUtilities.isMachOMagic(Data([0x00, 0x00, 0x00, 0x00])))
    }

    private func bigEndianData(_ value: UInt32) -> Data {
        Data([
            UInt8((value >> 24) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF)
        ])
    }
}

final class MachOInspectorTests: XCTestCase {
    func testReadsThinArm64Header() throws {
        var data = Data([
            0xCF, 0xFA, 0xED, 0xFE, // MH_MAGIC_64, little endian
            0x0C, 0x00, 0x00, 0x01, // CPU_TYPE_ARM64
            0x00, 0x00, 0x00, 0x00  // CPU_SUBTYPE_ARM64_ALL
        ])
        data.append(Data(repeating: 0, count: 52))

        let path = try writeTemporaryBinary(data)
        defer { try? FileManager.default.removeItem(atPath: path) }

        XCTAssertEqual(
            MachOInspector.slices(atPath: path),
            [MachOSliceInfo(architecture: "arm64", size: UInt64(data.count))]
        )
    }

    func testReadsFat32ArchitectureSizes() throws {
        var data = Data([
            0xCA, 0xFE, 0xBA, 0xBE, // FAT_MAGIC, big endian
            0x00, 0x00, 0x00, 0x02  // 2 slices
        ])

        appendBigEndian32(0x0100_000C, to: &data) // arm64
        appendBigEndian32(0, to: &data)
        appendBigEndian32(0x0000_1000, to: &data)
        appendBigEndian32(0x0000_2000, to: &data)
        appendBigEndian32(12, to: &data)

        appendBigEndian32(0x0100_0007, to: &data) // x86_64
        appendBigEndian32(3, to: &data)
        appendBigEndian32(0x0000_3000, to: &data)
        appendBigEndian32(0x0000_5000, to: &data)
        appendBigEndian32(12, to: &data)

        let path = try writeTemporaryBinary(data)
        defer { try? FileManager.default.removeItem(atPath: path) }

        XCTAssertEqual(
            MachOInspector.architectureSizes(atPath: path),
            ["arm64": 0x2000, "x86_64": 0x5000]
        )
    }

    func testReadsFat64AndSpecialSubtypes() throws {
        var data = Data([
            0xCA, 0xFE, 0xBA, 0xBF, // FAT_MAGIC_64, big endian
            0x00, 0x00, 0x00, 0x02
        ])

        appendBigEndian32(0x0100_000C, to: &data) // arm64e
        appendBigEndian32(2, to: &data)
        appendBigEndian64(0x1_0000_0000, to: &data)
        appendBigEndian64(0x0000_0000_0001_2345, to: &data)
        appendBigEndian32(14, to: &data)
        appendBigEndian32(0, to: &data)

        appendBigEndian32(0x0100_0007, to: &data) // x86_64h
        appendBigEndian32(8, to: &data)
        appendBigEndian64(0x2_0000_0000, to: &data)
        appendBigEndian64(0x0000_0000_0002_3456, to: &data)
        appendBigEndian32(14, to: &data)
        appendBigEndian32(0, to: &data)

        let path = try writeTemporaryBinary(data)
        defer { try? FileManager.default.removeItem(atPath: path) }

        XCTAssertEqual(
            MachOInspector.slices(atPath: path),
            [
                MachOSliceInfo(architecture: "arm64e", size: 0x12345, offset: 0x1_0000_0000),
                MachOSliceInfo(architecture: "x86_64h", size: 0x23456, offset: 0x2_0000_0000)
            ]
        )
    }

    func testReadsArm64eX1Subtype() throws {
        var data = Data([
            0xCA, 0xFE, 0xBA, 0xBE,
            0x00, 0x00, 0x00, 0x02
        ])

        appendBigEndian32(0x0100_000C, to: &data)
        appendBigEndian32(0x8000_0002, to: &data)
        appendBigEndian32(0x1000, to: &data)
        appendBigEndian32(0x2000, to: &data)
        appendBigEndian32(12, to: &data)

        appendBigEndian32(0x0100_000C, to: &data)
        appendBigEndian32(0x8000_000C, to: &data)
        appendBigEndian32(0x3000, to: &data)
        appendBigEndian32(0x4000, to: &data)
        appendBigEndian32(12, to: &data)

        let path = try writeTemporaryBinary(data)
        defer { try? FileManager.default.removeItem(atPath: path) }

        XCTAssertEqual(
            MachOInspector.architectures(atPath: path),
            ["arm64e", "arm64e.x1"]
        )
    }

    func testUnknownArm64SubtypeIsNotMisidentifiedAsArm64() throws {
        var data = Data([
            0xCF, 0xFA, 0xED, 0xFE,
            0x0C, 0x00, 0x00, 0x01,
            0x63, 0x00, 0x00, 0x00
        ])
        data.append(Data(repeating: 0, count: 32))

        let path = try writeTemporaryBinary(data)
        defer { try? FileManager.default.removeItem(atPath: path) }

        XCTAssertEqual(
            MachOInspector.architectures(atPath: path),
            ["arm64_subtype_99"]
        )
    }

    func testRejectsNonMachOData() throws {
        let path = try writeTemporaryBinary(Data("hello".utf8))
        defer { try? FileManager.default.removeItem(atPath: path) }
        XCTAssertNil(MachOInspector.slices(atPath: path))
    }

    func testRejectsFIFOWithoutBlocking() throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).path
        XCTAssertEqual(mkfifo(path, 0o600), 0)
        defer { try? FileManager.default.removeItem(atPath: path) }
        // With no writer, a blocking open of the FIFO would never return.
        XCTAssertNil(MachOInspector.slices(atPath: path))
    }

    private func writeTemporaryBinary(_ data: Data) throws -> String {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try data.write(to: url)
        return url.path
    }

    private func appendBigEndian32(_ value: UInt32, to data: inout Data) {
        data.append(contentsOf: [
            UInt8((value >> 24) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF)
        ])
    }

    private func appendBigEndian64(_ value: UInt64, to data: inout Data) {
        data.append(contentsOf: [
            UInt8((value >> 56) & 0xFF),
            UInt8((value >> 48) & 0xFF),
            UInt8((value >> 40) & 0xFF),
            UInt8((value >> 32) & 0xFF),
            UInt8((value >> 24) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF)
        ])
    }
}

final class ArchitectureUtilitiesTests: XCTestCase {
    func testAppTypeClassification() {
        XCTAssertEqual(
            ArchitectureUtilities.appType(for: [], hostArchitecture: "arm64"),
            "Unknown"
        )
        XCTAssertEqual(
            ArchitectureUtilities.appType(for: ["arm64", "x86_64"], hostArchitecture: "arm64"),
            "Universal"
        )
        XCTAssertEqual(
            ArchitectureUtilities.appType(for: ["arm64"], hostArchitecture: "arm64"),
            "Native"
        )
        XCTAssertEqual(
            ArchitectureUtilities.appType(for: ["x86_64"], hostArchitecture: "arm64"),
            "Intel"
        )
        XCTAssertEqual(
            ArchitectureUtilities.appType(for: ["arm64"], hostArchitecture: "x86_64"),
            "Apple Silicon"
        )
        XCTAssertEqual(
            ArchitectureUtilities.appType(for: ["riscv64"], hostArchitecture: "arm64"),
            "Other"
        )
    }

    func testPreferredSliceUsesNativeTargetWhenAvailable() {
        XCTAssertEqual(
            ArchitectureUtilities.preferredSlice(
                from: ["x86_64", "arm64"],
                targetArchitecture: "arm64"
            ),
            "arm64"
        )
        XCTAssertEqual(
            ArchitectureUtilities.preferredSlice(
                from: ["arm64", "x86_64"],
                targetArchitecture: "x86_64"
            ),
            "x86_64"
        )
    }

    func testPreferredSliceHandlesArm64AndArm64eCompatibility() {
        XCTAssertEqual(
            ArchitectureUtilities.preferredSlice(
                from: ["arm64e", "x86_64"],
                targetArchitecture: "arm64"
            ),
            "arm64e"
        )
        XCTAssertEqual(
            ArchitectureUtilities.preferredSlice(
                from: ["arm64", "x86_64"],
                targetArchitecture: "arm64e"
            ),
            "arm64"
        )
    }

    func testPreferredSliceHandlesArm64eX1Compatibility() {
        XCTAssertEqual(
            ArchitectureUtilities.preferredSlice(
                from: ["x86_64", "arm64e.x1"],
                targetArchitecture: "arm64"
            ),
            "arm64e.x1"
        )
    }

    func testPreferredSliceHandlesX8664hCompatibility() {
        XCTAssertEqual(
            ArchitectureUtilities.preferredSlice(
                from: ["arm64", "x86_64h"],
                targetArchitecture: "x86_64"
            ),
            "x86_64h"
        )
    }

    func testNeverPicksCodeForTheOtherKindOfMac() {
        XCTAssertNil(ArchitectureUtilities.preferredSlice(from: ["i386", "x86_64"], targetArchitecture: "arm64"))
        XCTAssertNil(ArchitectureUtilities.preferredSlice(from: ["arm64", "arm64e"], targetArchitecture: "x86_64"))
    }

    func testAnAppKeepsOneKindOfCodeThroughout() {
        func kept(_ programs: [[String]], _ target: String = "arm64", loads: [[String]] = []) -> String? {
            ArchitectureUtilities.keptArchitecture(
                for: programs.map { .init(isProgram: true, architectures: $0) } + loads.map { .init(isProgram: false, architectures: $0) },
                target: target
            )
        }
        XCTAssertEqual(kept([["arm64", "x86_64"], ["arm64"]]), "arm64")
        XCTAssertEqual(kept([["arm64", "x86_64"], ["arm64"]], "x86_64"), nil)
        // Every program needs Intel code, so its libraries do as well.
        XCTAssertEqual(kept([["x86_64"], ["i386", "x86_64"]]), "x86_64")
        // One program needs it, and shares the libraries of the others.
        XCTAssertNil(kept([["arm64", "x86_64"], ["x86_64"]]))
        // Nothing runs i386 code any more.
        XCTAssertEqual(kept([["arm64", "x86_64"], ["i386"]]), "arm64")
        XCTAssertEqual(kept([]), "arm64")
        // An Intel plug-in runs with Rosetta, and needs the Intel code of
        // the app it is in.
        XCTAssertNil(kept([["arm64", "x86_64"]], loads: [["x86_64"], ["arm64", "x86_64"]]))
        XCTAssertNil(kept([["arm64", "x86_64"]], "x86_64", loads: [["arm64"]]))
        XCTAssertNil(kept([["x86_64"]], loads: [["arm64"]]))
        XCTAssertEqual(kept([["x86_64"]], loads: [["arm64", "x86_64"]]), "x86_64")
        XCTAssertEqual(kept([["arm64", "x86_64"]], loads: [["i386"], ["arm64"]]), "arm64")
        XCTAssertEqual(kept([], loads: [["x86_64"]]), "x86_64")
        // Programs and libraries can't mix the two Apple silicon kinds.
        XCTAssertEqual(kept([["arm64e", "x86_64"], ["arm64e"]]), "arm64e")
        XCTAssertNil(kept([["arm64e", "x86_64"], ["arm64", "x86_64"]]))
        XCTAssertEqual(kept([["arm64e", "arm64", "x86_64"], ["arm64", "x86_64"]]), "arm64")
        // Nor can a program load a library that lacks what it keeps.
        XCTAssertNil(kept([["x86_64", "arm64", "arm64e"]], loads: [["x86_64", "arm64e"]]))
        XCTAssertNil(kept([["x86_64", "arm64"]], "x86_64", loads: [["x86_64h", "arm64"]]))
        XCTAssertEqual(kept([["x86_64h", "arm64"]], "x86_64", loads: [["x86_64", "arm64"]]), "x86_64h")
        XCTAssertEqual(kept([["x86_64", "arm64e"]], loads: [["x86_64", "arm64", "arm64e"]]), "arm64e")
    }

    func testPreferredSliceRejectsSingleArchitectureAndUnsupportedFallbacks() {
        XCTAssertNil(
            ArchitectureUtilities.preferredSlice(
                from: ["arm64"],
                targetArchitecture: "arm64"
            )
        )
        XCTAssertNil(
            ArchitectureUtilities.preferredSlice(
                from: ["arm64", "arm64e"],
                targetArchitecture: "x86_64"
            )
        )
    }

    func testExternalExecutableMustContainHostArchitecture() {
        XCTAssertTrue(
            ArchitectureUtilities.executableSupportsHost(
                architectures: ["arm64", "x86_64"],
                hostArchitecture: "x86_64"
            )
        )
        XCTAssertFalse(
            ArchitectureUtilities.executableSupportsHost(
                architectures: ["arm64"],
                hostArchitecture: "x86_64"
            )
        )
    }

    func testRemovableSizeUsesTheActuallyKeptCompatibleSlice() {
        XCTAssertEqual(
            ArchitectureUtilities.removableSize(
                architectureSizes: ["arm64e": 60, "x86_64": 100],
                targetArchitecture: "arm64"
            ),
            100
        )
        XCTAssertEqual(
            ArchitectureUtilities.removableSize(
                architectureSizes: ["i386": 40, "x86_64": 100],
                targetArchitecture: "x86_64"
            ),
            40
        )
        XCTAssertEqual(
            ArchitectureUtilities.removableSize(
                architectureSizes: ["arm64": 60],
                targetArchitecture: "arm64"
            ),
            0
        )
    }
}

final class HelperVersionUtilitiesTests: XCTestCase {
    func testNumericVersionValidation() {
        XCTAssertTrue(HelperVersionUtilities.isNumericBundleVersion("7"))
        XCTAssertTrue(HelperVersionUtilities.isNumericBundleVersion("7.0"))
        XCTAssertTrue(HelperVersionUtilities.isNumericBundleVersion("10.12.3"))

        XCTAssertFalse(HelperVersionUtilities.isNumericBundleVersion(""))
        XCTAssertFalse(HelperVersionUtilities.isNumericBundleVersion("release"))
        XCTAssertFalse(HelperVersionUtilities.isNumericBundleVersion("1."))
        XCTAssertFalse(HelperVersionUtilities.isNumericBundleVersion(".1"))
        XCTAssertFalse(HelperVersionUtilities.isNumericBundleVersion("1a.2"))
    }

    func testHelperRefreshDecision() {
        XCTAssertTrue(
            HelperVersionUtilities.needsRefresh(installedVersion: nil, bundledVersion: "7.0")
        )
        XCTAssertTrue(
            HelperVersionUtilities.needsRefresh(installedVersion: "release", bundledVersion: "7.0")
        )
        XCTAssertTrue(
            HelperVersionUtilities.needsRefresh(installedVersion: "6.9", bundledVersion: "7.0")
        )
        XCTAssertFalse(
            HelperVersionUtilities.needsRefresh(installedVersion: "7.0", bundledVersion: "7.0")
        )
        XCTAssertFalse(
            HelperVersionUtilities.needsRefresh(installedVersion: "8.0", bundledVersion: "7.0")
        )
        XCTAssertTrue(
            HelperVersionUtilities.needsRefresh(installedVersion: "9.9", bundledVersion: "10.0")
        )
    }
}

final class StorageUtilitiesTests: XCTestCase {
    func testSavedSpaceDoesNotUnderflow() {
        XCTAssertEqual(StorageUtilities.savedSpace(originalSize: 1_000, newSize: 400), 600)
        XCTAssertEqual(StorageUtilities.savedSpace(originalSize: 1_000, newSize: 1_000), 0)
        XCTAssertEqual(StorageUtilities.savedSpace(originalSize: 1_000, newSize: 1_500), 0)
    }

    func testSavedPercentageHandlesZeroAndGrowth() {
        XCTAssertEqual(
            StorageUtilities.savedPercentage(
                originalSize: 1_000,
                newSize: 400
            ),
            60,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            StorageUtilities.savedPercentage(
                originalSize: 0,
                newSize: 0
            ),
            0
        )
        XCTAssertEqual(
            StorageUtilities.savedPercentage(
                originalSize: 1_000,
                newSize: 1_500
            ),
            0
        )
    }
}

final class RunControlTests: XCTestCase {
    func testCheckpointBlocksWhilePausedAndContinuesOnResume() {
        let control = RunControl()
        control.begin()
        control.pause()

        let passed = expectation(description: "checkpoint passed")
        let lock = NSLock()
        var result: Bool?
        DispatchQueue.global().async {
            let value = control.checkpoint()
            lock.lock()
            result = value
            lock.unlock()
            passed.fulfill()
        }

        // Still held after a moment while paused.
        Thread.sleep(forTimeInterval: 0.3)
        lock.lock()
        XCTAssertNil(result, "A paused checkpoint must not return.")
        lock.unlock()
        control.resume()
        wait(for: [passed], timeout: 2)
        XCTAssertEqual(result, true)
    }

    func testCancelReleasesAPausedCheckpointAndStopsTheLoop() {
        let control = RunControl()
        control.begin()
        control.pause()

        let passed = expectation(description: "checkpoint returned")
        var result: Bool?
        DispatchQueue.global().async {
            result = control.checkpoint()
            passed.fulfill()
        }

        control.cancel()
        wait(for: [passed], timeout: 2)
        XCTAssertEqual(result, false)
        XCTAssertEqual(control.state, .stopping)
        XCTAssertFalse(control.checkpoint())
    }

    func testProceedHoldsTheNextStepUntilResumedExactlyOnce() {
        let control = RunControl()
        control.begin()
        var steps = 0
        var stops = 0

        control.proceed({ steps += 1 }, orStop: { stops += 1 })
        XCTAssertEqual(steps, 1)

        control.pause()
        control.proceed({ steps += 1 }, orStop: { stops += 1 })
        XCTAssertEqual(steps, 1, "A paused run must not start the next step.")

        control.resume()
        control.resume()
        XCTAssertEqual(steps, 2, "Resume runs the held step exactly once.")
        XCTAssertEqual(stops, 0)
    }

    func testCancelWhilePausedRunsStopInsteadOfTheHeldStep() {
        let control = RunControl()
        control.begin()
        var steps = 0
        var stops = 0

        control.pause()
        control.proceed({ steps += 1 }, orStop: { stops += 1 })
        control.cancel()

        XCTAssertEqual(steps, 0)
        XCTAssertEqual(stops, 1)

        control.finish()
        XCTAssertEqual(control.state, .idle)
    }
}

final class OptimizationHistoryTests: XCTestCase {
    private var sandboxURL: URL!
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUpWithError() throws {
        sandboxURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("archify-history-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandboxURL, withIntermediateDirectories: true)
        suiteName = UserDefaults.testSuiteName()
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDownWithError() throws {
        defaults.removeTestSuite(named: suiteName)
        try? FileManager.default.removeItem(at: sandboxURL)
    }

    private func makeApp(_ name: String, bundleID: String, version: String, build: String? = nil) throws -> String {
        let contents = sandboxURL.appendingPathComponent("\(name).app/Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try PropertyListSerialization.data(
            fromPropertyList: [
                "CFBundleIdentifier": bundleID,
                "CFBundleShortVersionString": version,
                "CFBundleVersion": build
            ].compactMapValues { $0 },
            format: .xml,
            options: 0
        ).write(to: contents.appendingPathComponent("Info.plist"))
        return contents.deletingLastPathComponent().path
    }

    func testOnlyPreviouslyOptimizedAppsAreReportedWithTheirVersions() throws {
        let history = OptimizationHistory(defaults: defaults)
        XCTAssertTrue(history.isEmpty)

        let optimized = try makeApp("Optimized", bundleID: "com.example.optimized", version: "1.2")
        let other = try makeApp("Other", bundleID: "com.example.other", version: "3.0")
        history.record(optimized)
        XCTAssertFalse(history.isEmpty)

        // The app updates itself.
        _ = try makeApp("Optimized", bundleID: "com.example.optimized", version: "1.3")

        XCTAssertEqual(
            history.updates(among: [optimized, other]),
            [.init(path: optimized, previousVersion: "1.2", currentVersion: "1.3")]
        )
        // Not in the scan means it has nothing to remove: not reported.
        XCTAssertEqual(history.updates(among: [other]), [])
    }

    func testAnUpdateThatChangesOnlyTheBuildIsReported() throws {
        let history = OptimizationHistory(defaults: defaults)
        let path = try makeApp("App", bundleID: "com.example.app", version: "3.0", build: "10")
        history.record(path)
        XCTAssertEqual(history.updates(among: [path]), [])
        _ = try makeApp("App", bundleID: "com.example.app", version: "3.0", build: "11")
        XCTAssertEqual(history.updates(among: [path]), [.init(path: path, previousVersion: "3.0 (10)", currentVersion: "3.0 (11)")])

        // Records of Archify 1.7 don't have the build.
        defaults.set([path: ["bundleID": "com.example.app", "version": "3.0"]], forKey: "OptimizedApps")
        XCTAssertEqual(history.updates(among: [path]), [])
    }

    func testForgettingWhileOthersReadKeepsNothing() throws {
        let history = OptimizationHistory(defaults: defaults)
        let kept = try makeApp("Kept", bundleID: "com.example.kept", version: "1.0")
        let removed = try makeApp("Removed", bundleID: "com.example.removed", version: "1.0")
        for _ in 0..<20 {
            _ = try makeApp("Removed", bundleID: "com.example.removed", version: "1.0")
            [kept, removed].forEach(history.record)
            try FileManager.default.removeItem(atPath: removed)
            DispatchQueue.concurrentPerform(iterations: 4) { index in
                if index == 0 { history.forgetAll() } else { _ = history.optimizedApps() }
            }
            XCTAssertTrue(history.isEmpty)
        }
    }

    func testAnEmptyIdentifierCannotMatchAnAutomaticUpdate() throws {
        let history = OptimizationHistory(defaults: defaults)
        let path = try makeApp("Example", bundleID: "", version: "1.0")
        history.record(path)
        _ = try makeApp("Example", bundleID: "", version: "2.0")
        XCTAssertEqual(history.updatedApps(), [])

        // A record from an older version.
        defaults.set([path: ["bundleID": "", "version": "1.0"]], forKey: "OptimizedApps")
        XCTAssertEqual(history.updates(among: [path]), [])
    }

    func testDifferentAppAtTheSamePathIsNotReported() throws {
        let history = OptimizationHistory(defaults: defaults)
        let path = try makeApp("Example", bundleID: "com.example.first", version: "1.0")
        history.record(path)

        _ = try makeApp("Example", bundleID: "com.example.second", version: "1.0")

        XCTAssertEqual(history.updates(among: [path]), [])
    }

    func testInfoPlistReplacedByAFIFODoesNotBlock() throws {
        let history = OptimizationHistory(defaults: defaults)
        let path = try makeApp("Swapped", bundleID: "com.example.swapped", version: "1.0")
        history.record(path)
        let plist = URL(fileURLWithPath: path).appendingPathComponent("Contents/Info.plist")
        try FileManager.default.removeItem(at: plist)
        XCTAssertEqual(mkfifo(plist.path, 0o600), 0)

        // With no writer, a blocking read of the FIFO would never return.
        XCTAssertEqual(history.updates(among: [path]), [])
    }

    func testOptimizedAppsListsOnlyTheSameAppsThatAreStillThere() throws {
        let history = OptimizationHistory(defaults: defaults)
        let kept = try makeApp("Kept", bundleID: "com.example.kept", version: "1.0")
        let replaced = try makeApp("Replaced", bundleID: "com.example.replaced", version: "1.0")
        let removed = try makeApp("Removed", bundleID: "com.example.removed", version: "1.0")
        _ = try makeApp("Never", bundleID: "com.example.never", version: "1.0")
        [kept, replaced, removed].forEach(history.record)

        _ = try makeApp("Kept", bundleID: "com.example.kept", version: "2.0")
        _ = try makeApp("Replaced", bundleID: "com.example.other", version: "1.0")
        try FileManager.default.removeItem(atPath: removed)

        XCTAssertEqual(history.optimizedApps(), [kept])
    }

    func testRecordsOfRemovedAppsAreDropped() throws {
        let history = OptimizationHistory(defaults: defaults)
        let path = try makeApp("Removed", bundleID: "com.example.removed", version: "1.0")
        history.record(path)
        try FileManager.default.removeItem(atPath: path)

        XCTAssertEqual(history.updates(among: []), [])
        XCTAssertTrue(history.isEmpty)
    }
}

final class ListSelectionTests: XCTestCase {
    func testSelectAllLeavesOutPossibleDocumentsUntilAskedFor() {
        func list(_ selected: Set<String>) -> ListSelection { ListSelection(all: ["a", "b", "doc"], careful: ["doc"], selected: selected) }
        XCTAssertEqual(list([]).state, .none)
        XCTAssertEqual(list([]).leftOut, [])
        XCTAssertEqual(list([]).toggled, ["a", "b"])
        XCTAssertEqual(list(["a"]).toggled, ["a", "b"])
        // What was picked by hand stays picked.
        XCTAssertEqual(list(["doc"]).toggled, ["a", "b", "doc"])
        XCTAssertEqual(list(["a", "b"]).state, .some)
        XCTAssertEqual(list(["a", "b"]).leftOut, ["doc"])
        XCTAssertEqual(list(["a", "b"]).toggled, [])
        XCTAssertEqual(list(["a", "b", "doc"]).state, .all)
        XCTAssertEqual(list(["a", "b", "doc"]).leftOut, [])
        XCTAssertEqual(list(["a", "b", "doc"]).toggled, [])
    }

    func testAListOfOnlyPossibleDocumentsSaysSo() {
        let list = ListSelection(all: ["doc"], careful: ["doc"], selected: [])
        XCTAssertEqual(list.toggled, [])
        XCTAssertEqual(list.leftOut, ["doc"])
    }
}

final class TrashWorkTests: XCTestCase {
    private let started = Date(timeIntervalSince1970: 1_000)

    func testItSaysWhichItemItIsOnAndForHowLong() {
        var work = TrashWork(step: .checking, count: 3, started: started)
        XCTAssertNil(work.fraction)
        work.step = .moving
        work.name = "Old.dmg"
        work.finished = 1
        XCTAssertEqual(work.title, "Old.dmg (2 of 3)")
        XCTAssertEqual(try XCTUnwrap(work.fraction), 1 / 3, accuracy: 0.001)
        XCTAssertEqual(work.status(at: started.addingTimeInterval(65)), "1 min 5 s so far.")
        // One item has nothing to count.
        XCTAssertNil(TrashWork(step: .moving, name: "a", count: 1, started: started).fraction)
        XCTAssertEqual(TrashWork(step: .moving, name: "a", count: 1, started: started).title, "a")
    }

    func testDeletingCountsTheFilesOfAnItem() {
        var work = TrashWork(step: .deleting, name: "cache", finished: 1, count: 2, started: started)
        work.fileCount = 4
        work.files = 2
        XCTAssertEqual(try XCTUnwrap(work.fraction), 0.75, accuracy: 0.001)
        XCTAssertEqual(work.status(at: started), "2 of 4 files and folders, 0 s so far.")
    }

    func testMovesAfterEachOtherCountAsOne() {
        let work = TrashWork(step: .moving, name: "b", finished: 1, count: 2, size: 2, started: started.addingTimeInterval(9))
        let all = work.following(3, size: 40, of: 10, since: started)
        XCTAssertEqual(all.title, "b (5 of 10)")
        XCTAssertEqual(all.size, 42)
        XCTAssertEqual(try XCTUnwrap(all.fraction), 0.4, accuracy: 0.001)
        XCTAssertEqual(all.started, started)
    }

    func testTheNewestUpdateAlwaysArrivesAndNoneAfterTheEnd() {
        var got: [Int] = []
        let updates = LatestUpdate<Int>(every: 0.05) { got.append($0) }
        for number in 1...1_000 { updates.post(number) }
        let arrived = expectation(description: "arrived")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { arrived.fulfill() }
        wait(for: [arrived], timeout: 5)
        XCTAssertEqual(got.last, 1_000)
        XCTAssertLessThan(got.count, 5)
        let count = got.count
        updates.post(1_001)
        updates.end()
        let later = expectation(description: "later")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { later.fulfill() }
        wait(for: [later], timeout: 5)
        XCTAssertEqual(got.count, count)
    }
}

final class OptimizeWorkTests: XCTestCase {
    func testAppsCountBySizeAndMoveHalfwayBetweenSteps() {
        let sizes: [UInt64] = [300, 100]
        XCTAssertEqual(OptimizeWork.fraction(of: sizes, finished: 0), 0)
        XCTAssertEqual(OptimizeWork.fraction(of: sizes, finished: 0, halfway: true), 0.375)
        XCTAssertEqual(OptimizeWork.fraction(of: sizes, finished: 1), 0.75)
        XCTAssertEqual(OptimizeWork.fraction(of: sizes, finished: 1, halfway: true), 0.875)
        XCTAssertEqual(OptimizeWork.fraction(of: sizes, finished: 2), 1)
        XCTAssertEqual(OptimizeWork.fraction(of: sizes, finished: 2, halfway: true), 1)
    }

    func testProgressHandlesNoAppsUnknownSizesAndHugeOnes() {
        XCTAssertEqual(OptimizeWork.fraction(of: [], finished: 0), 0)
        XCTAssertEqual(OptimizeWork.fraction(of: [0, 0], finished: 1), 0.5)
        XCTAssertEqual(OptimizeWork.fraction(of: [.max, .max], finished: 1), 0.5)
    }

    func testStatusSaysWhatIsHappeningAndForHowLong() {
        let started = Date(timeIntervalSince1970: 1_000)
        var work = OptimizeWork(app: "Microsoft Excel", number: 1, count: 12, step: .removingCode, started: started)
        XCTAssertEqual(work.title, "Microsoft Excel (1 of 12)")
        XCTAssertEqual(work.status(at: started.addingTimeInterval(5)), "Removing code your Mac doesn't need, 5 s so far.")
        work.step = .compressing
        XCTAssertEqual(work.status(at: started.addingTimeInterval(80)), "Compressing, 1 min 20 s so far. Large apps can take a few minutes.")
        // The clock can be set back during a run.
        XCTAssertEqual(work.status(at: started.addingTimeInterval(-9)), "Compressing, 0 s so far.")
        XCTAssertEqual(OptimizeWork(app: "Excel", number: 1, count: 1, step: .compressing, started: started).title, "Excel")
    }
}
