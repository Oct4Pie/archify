//
//  UniversalApps.swift
//  archify
//
//  Created by oct4pie on 6/20/24.
//

import Foundation
import AppKit

/// One app's size on disk and what optimizing it would save.
struct ScannedApp: Equatable {
    let path: String
    let totalSize: UInt64
    /// Code for other Macs that thinning removes.
    let thinSize: UInt64
    /// Estimated savings from compressing what's left.
    let compressSize: UInt64

    /// For an app optimized before: an update put back code for other Macs
    /// or replaced many compressed files, and the options that are on would
    /// remove them. Files that never compressed well don't count.
    func isWorthOptimizingAgain(thinning: Bool, compressing: Bool) -> Bool {
        (thinning && thinSize > 0)
            || (compressing
                && compressSize >= max(UniversalApps.smallestCompressionSavings, totalSize / 10))
    }
}

struct ApplicationArchitectureScanResult {
    let totalSize: UInt64
    let removableSize: UInt64
    let fileCount: Int
    /// Space compression would save on top of thinning, as estimated.
    var compressibleSize: UInt64 = 0
}

class UniversalApps {
    static let shared = UniversalApps()
    private static let minimumUniversalBinarySize: UInt64 = 4096
    let fileManager = FileManager.default
    private let applicationDiscovery = ApplicationDiscovery()
    
    
    /// The app's type ("Universal", "Native", "Intel", …) and the
    /// architectures found in its executables.
    func appTypeAndArchitectures(appPath: String) -> (type: String, architectures: [String]) {
        let architectures = executablePaths(in: appPath)
            .flatMap { MachOInspector.architectures(atPath: $0) ?? [] }
        let uniqueArchitectures = Array(Set(architectures)).sorted()
        return (appType(for: uniqueArchitectures), uniqueArchitectures)
    }

    private func executablePaths(in appPath: String) -> [String] {
        ApplicationBundleInspector.executablePaths(
            in: appPath,
            fileManager: fileManager
        )
    }

    private func appType(for architectures: [String]) -> String {
        ArchitectureUtilities.appType(
            for: architectures,
            hostArchitecture: ProcessInfo.processInfo.machineArchitecture
        )
    }

    static func architectureName(_ architecture: String) -> String {
        switch architecture {
        case "x86_64":
            return "Intel 64-bit"
        case "x86_64h":
            return "Intel 64-bit"
        case "i386":
            return "Intel 32-bit"
        case "arm64":
            return "Apple Silicon (arm64)"
        case "arm64e":
            return "Apple Silicon (arm64e)"
        case "arm64e.x1":
            return "Apple Silicon (arm64e.x1)"
        default:
            return architecture
        }
    }

    /// Compression-only savings below this aren't worth listing an app for.
    static let smallestCompressionSavings: UInt64 = 1024 * 1024

    /// Installed apps that thinning or compression would make smaller,
    /// largest savings first.
    func produceSortedAppSizes(
        systemArch: String,
        control: RunControl? = nil,
        excludedIdentifiers: Set<String> = [],
        progressHandler: @escaping (String, Int, Int) -> Void,
        completion: @escaping ([ScannedApp]) -> Void
    ) {
        let excludedNames = Set(defaultMacOSApps())
        let appPaths = applicationDiscovery.discoverApplicationPaths(
            in: ApplicationDiscovery.defaultRoots()
        ).filter {
            !excludedNames.contains(URL(fileURLWithPath: $0).lastPathComponent)
                && !Exclusions.isExcluded(applicationAt: $0, in: excludedIdentifiers)
        }
        var scanned: [ScannedApp] = []

        let totalApps = appPaths.count
        var processedApps = 0

        for app in appPaths {
            // Pausing waits here; canceling keeps the apps scanned so far.
            if let control, !control.checkpoint() {
                break
            }
            progressHandler(app, processedApps, totalApps)
            let result = scan(app, systemArch: systemArch)
            if result.thinSize > 0 || result.compressSize >= Self.smallestCompressionSavings {
                scanned.append(result)
            }
            processedApps += 1
            progressHandler(app, processedApps, totalApps)
        }

        completion(scanned.sorted {
            $0.thinSize + $0.compressSize > $1.thinSize + $1.compressSize
        })
    }

    /// What thinning and compression would save in one app. Compression is
    /// estimated by file type, so this stays as fast as a thinning scan.
    func scan(_ appPath: String, systemArch: String) -> ScannedApp {
        let analysis = analyzeApplication(
            appPath: appPath,
            systemArch: systemArch,
            compression: .byType,
            progressHandler: nil,
            maxConcurrentProcesses: 8
        )
        return ScannedApp(
            path: appPath,
            totalSize: analysis.totalSize,
            thinSize: analysis.removableSize,
            compressSize: analysis.compressibleSize
        )
    }

    public func calculateDirectorySize(path: String) -> UInt64 {
        let root = URL(fileURLWithPath: path, isDirectory: true)
        let keys: [URLResourceKey] = [
            .isRegularFileKey,
            .isSymbolicLinkKey,
            // Space on disk, so transparent compression is reflected.
            .totalFileAllocatedSizeKey
        ]
        guard let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: keys,
            options: []
        ) else {
            return 0
        }

        var totalSize: UInt64 = 0
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(
                forKeys: Set(keys)
            ),
            values.isRegularFile == true,
            values.isSymbolicLink != true
            else {
                continue
            }
            totalSize += UInt64(values.totalFileAllocatedSize ?? 0)
        }
        return totalSize
    }

    func analyzeApplication(
        appPath: String,
        systemArch: String,
        compression: CompressionEstimate = .none,
        progressHandler: ((Int, Int) -> Void)?,
        maxConcurrentProcesses: Int
    ) -> ApplicationArchitectureScanResult {
        let root = URL(fileURLWithPath: appPath, isDirectory: true)
        let keys: [URLResourceKey] = [
            .isRegularFileKey,
            .isSymbolicLinkKey,
            .fileSizeKey,
            .totalFileAllocatedSizeKey
        ]
        guard let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: keys,
            options: []
        ) else {
            return ApplicationArchitectureScanResult(
                totalSize: 0,
                removableSize: 0,
                fileCount: 0
            )
        }

        var files: [(path: String, size: UInt64, allocatedSize: UInt64, thinnable: Bool, compressible: Bool)] = []
        var totalSize: UInt64 = 0
        // Match ApplicationThinner: binaries sealed as resources are left
        // alone in signed apps, so they are not removable savings.
        let sealedResources = SealedResourceIndex(applicationPath: root.path)

        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(
                forKeys: Set(keys)
            ),
            values.isRegularFile == true,
            values.isSymbolicLink != true
            else {
                continue
            }

            let size = UInt64(values.fileSize ?? 0)
            let allocatedSize = UInt64(values.totalFileAllocatedSize ?? Int(size))
            totalSize += allocatedSize
            // Slices in a universal binary are page aligned, so anything
            // smaller than a page cannot have a removable slice.
            let thinnable = size >= Self.minimumUniversalBinarySize
                && !sealedResources.isSealedResource(url.path)
            let compressible = compression != .none
                && ApplicationThinner.isCompressionCandidate(atPath: url.path)
            if thinnable || compressible {
                files.append((url.path, size, allocatedSize, thinnable, compressible))
            }
        }

        let totalFiles = files.count
        guard totalFiles > 0 else {
            if let progressHandler {
                DispatchQueue.main.async {
                    progressHandler(0, 0)
                }
            }
            return ApplicationArchitectureScanResult(
                totalSize: totalSize,
                removableSize: 0,
                fileCount: 0
            )
        }

        let workerCount = max(
            1,
            min(
                maxConcurrentProcesses,
                min(8, ProcessInfo.processInfo.activeProcessorCount)
            )
        )
        let reportEvery = max(1, min(32, totalFiles / 20))
        let queue = DispatchQueue(
            label: "com.oct4pie.archify.architecture-scan",
            qos: .userInitiated,
            attributes: .concurrent
        )
        let group = DispatchGroup()
        let semaphore = DispatchSemaphore(value: workerCount)
        let lock = NSLock()
        var removableSize: UInt64 = 0
        var compressibleSize: UInt64 = 0
        var processedFiles = 0

        if let progressHandler {
            DispatchQueue.main.async {
                progressHandler(0, totalFiles)
            }
        }

        for file in files {
            semaphore.wait()
            group.enter()
            queue.async {
                defer {
                    semaphore.signal()
                    group.leave()
                }

                var removable: UInt64 = 0
                let architectureSizes = file.size >= Self.minimumUniversalBinarySize
                    ? MachOInspector.architectureSizes(atPath: file.path, fileSize: file.size)
                    : nil
                if file.thinnable,
                   let architectureSizes,
                   architectureSizes.count > 1,
                   MachOInspector.holdsOnlyCode(atPath: file.path) {
                    removable = ArchitectureUtilities.removableSize(
                        architectureSizes: architectureSizes,
                        targetArchitecture: systemArch
                    )
                    // Report space on disk: a binary macOS stores compressed
                    // frees proportionally less than its slice sizes suggest.
                    if file.allocatedSize < file.size, file.size > 0 {
                        removable = UInt64(
                            Double(removable) * Double(file.allocatedSize) / Double(file.size)
                        )
                    }
                }

                var compressible: UInt64 = 0
                if file.compressible {
                    let kept = file.size > removable ? file.size - removable : 0
                    compressible = compression.savings(
                        atPath: file.path,
                        isMachO: architectureSizes != nil,
                        allocatedSize: file.allocatedSize > removable
                            ? file.allocatedSize - removable
                            : 0,
                        keptBytes: kept
                    )
                }

                lock.lock()
                removableSize += removable
                compressibleSize += compressible
                processedFiles += 1
                let processed = processedFiles
                let shouldReport = processed == totalFiles
                    || processed % reportEvery == 0
                lock.unlock()

                if shouldReport, let progressHandler {
                    DispatchQueue.main.async {
                        progressHandler(processed, totalFiles)
                    }
                }
            }
        }

        group.wait()
        return ApplicationArchitectureScanResult(
            totalSize: totalSize,
            removableSize: removableSize,
            fileCount: totalFiles,
            compressibleSize: compressibleSize
        )
    }
}
