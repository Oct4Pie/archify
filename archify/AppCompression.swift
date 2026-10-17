//
//  AppCompression.swift
//  archify
//

import AppKit

/// Compress Apps: stores installed apps' files with macOS transparent
/// compression. Apps read the same bytes as before, so they keep working
/// and stay validly signed; only their size on disk changes.
final class AppCompression: ObservableObject {
    struct App: Identifiable, Equatable {
        var id: String { path }
        let path: String
        /// Space on disk.
        var size: UInt64
        /// Bytes in files that are not compressed yet and might shrink.
        var uncompressedSize: UInt64
    }

    /// Apps with less than this left to compress aren't listed.
    static let smallestListedSize: UInt64 = 5 * 1024 * 1024

    @Published private(set) var apps: [App] = []
    @Published var selectedApps: Set<String> = []
    @Published private(set) var isScanning = false
    @Published private(set) var hasScanned = false
    @Published private(set) var isCompressing = false
    @Published private(set) var isQuittingApps = false
    @Published private(set) var progress: Double = 0
    @Published private(set) var currentApp = ""
    /// Space saved by the latest run, per app.
    @Published private(set) var savedSpaces: [String: UInt64] = [:]
    @Published private(set) var failures: [(path: String, reason: String)] = []
    let control = RunControl()

    private let applicationDiscovery = ApplicationDiscovery()
    private let thinner = ApplicationThinner()

    var lastRunSaved: UInt64 {
        savedSpaces.values.reduce(0, +)
    }

    func scan() {
        guard !isScanning, !isCompressing, !isQuittingApps else { return }
        isScanning = true
        control.begin()
        apps = []
        selectedApps = []
        progress = 0

        let excluded = Exclusions.shared.appIdentifiers
        DispatchQueue.global(qos: .userInitiated).async {
            let macOSApps = defaultMacOSApps()
            let paths = self.applicationDiscovery.discoverApplicationPaths(
                in: ApplicationDiscovery.defaultRoots()
            ).filter {
                !macOSApps.contains(URL(fileURLWithPath: $0).lastPathComponent)
                    && !Exclusions.isExcluded(applicationAt: $0, in: excluded)
            }

            var found: [App] = []
            for (index, path) in paths.enumerated() {
                guard self.control.checkpoint() else { break }
                DispatchQueue.main.async {
                    self.currentApp = URL(fileURLWithPath: path).lastPathComponent
                    self.progress = Double(index) / Double(max(paths.count, 1))
                }
                let app = Self.measure(path)
                if app.uncompressedSize >= Self.smallestListedSize {
                    found.append(app)
                }
            }
            found.sort { $0.uncompressedSize > $1.uncompressedSize }

            DispatchQueue.main.async {
                self.apps = found
                self.hasScanned = true
                self.control.finish()
                self.isScanning = false
                self.progress = 1
                self.currentApp = ""
            }
        }
    }

    /// Selected apps that are open right now.
    func runningSelectedApps() -> [NSRunningApplication] {
        RunningApplications.running(in: Array(selectedApps))
    }

    func quitAppsThenCompress(_ runningApps: [NSRunningApplication]) {
        isQuittingApps = true
        RunningApplications.quit(runningApps) { [weak self] in
            self?.isQuittingApps = false
            self?.compressSelected()
        }
    }

    func compressSkippingOpenApps() {
        selectedApps.subtract(RunningApplications.runningAppPaths(in: Array(selectedApps)))
        compressSelected()
    }

    func compressSelected() {
        let paths = apps.map(\.path).filter { selectedApps.contains($0) }
        guard !paths.isEmpty, !isCompressing else { return }

        if paths.contains(where: isSystemApplication),
           !HelperAccess.shared.ensureReady(retry: { [weak self] in
               self?.compressSelected()
           }) {
            return
        }

        isCompressing = true
        progress = 0
        savedSpaces = [:]
        failures = []
        control.begin()
        compressNext(paths, index: 0)
    }

    private func compressNext(_ paths: [String], index: Int) {
        guard index < paths.count else {
            finishRun()
            return
        }
        // Cancel takes effect between apps; the one in progress finishes.
        control.proceed({
            self.compressApp(at: index, of: paths)
        }, orStop: {
            self.finishRun()
        })
    }

    private func compressApp(at index: Int, of paths: [String]) {
        let path = paths[index]
        currentApp = URL(fileURLWithPath: path).lastPathComponent
        let next = {
            self.progress = Double(index + 1) / Double(paths.count)
            self.compressNext(paths, index: index + 1)
        }

        // An app may have been opened since the run started; never change
        // an app while it runs.
        guard !RunningApplications.isRunning(path) else {
            failures.append((path, RunningApplications.skippedWhileRunningMessage))
            next()
            return
        }

        DispatchQueue.global(qos: .userInitiated).async {
            let before = Self.measure(path).size
            self.compress(path) { success, error in
                DispatchQueue.global(qos: .userInitiated).async {
                    let after = success ? Self.measure(path) : nil
                    DispatchQueue.main.async {
                        if let after {
                            let saved = before > after.size ? before - after.size : 0
                            self.savedSpaces[path] = saved
                            SpaceSaved.shared.record(saved, as: .compressedApps)
                            self.apps.removeAll { $0.path == path }
                            self.selectedApps.remove(path)
                        } else {
                            self.failures.append((path, error ?? "Unknown error"))
                        }
                        // Canceling the administrator prompt ends the run
                        // rather than asking again for every app.
                        if error == HelperToolManager.authorizationCanceledMessage {
                            self.control.cancel()
                        }
                        next()
                    }
                }
            }
        }
    }

    private func compress(_ path: String, completion: @escaping (Bool, String?) -> Void) {
        if isSystemApplication(path) {
            HelperToolManager.shared.interactWithHelperTool(
                command: .compressApplication(path: path),
                completion: completion
            )
            return
        }
        let userApplications = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications", isDirectory: true)
            .path
        guard applicationDiscovery.isWithinRoot(path, rootPath: userApplications) else {
            completion(false, "Application is outside Archify's supported application folders.")
            return
        }
        thinner.compressApplication(atPath: path, completion: completion)
    }

    private func finishRun() {
        control.finish()
        isCompressing = false
        progress = 1
        currentApp = ""

        let refused = failures.filter { HelperToolManager.isProtectedAppRefusal($0.reason) }
        if !refused.isEmpty {
            HelperAccess.shared.present(.fullDiskAccessNeeded) { [weak self] in
                guard let self else { return }
                self.selectedApps = Set(refused.map(\.path)).intersection(self.apps.map(\.path))
                self.compressSelected()
            }
        }
    }

    private func isSystemApplication(_ path: String) -> Bool {
        applicationDiscovery.isWithinRoot(path, rootPath: "/Applications")
    }

    /// The app's size on disk and how much of it could still be compressed.
    static func measure(_ path: String) -> App {
        let root = URL(fileURLWithPath: path, isDirectory: true)
        var size: UInt64 = 0
        var uncompressed: UInt64 = 0
        let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey],
            options: []
        )
        while let url = enumerator?.nextObject() as? URL {
            guard let values = try? url.resourceValues(
                forKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey]
            ), values.isRegularFile == true else {
                continue
            }
            let allocated = UInt64(values.totalFileAllocatedSize ?? 0)
            size += allocated
            if ApplicationThinner.isCompressionCandidate(atPath: url.path) {
                uncompressed += allocated
            }
        }
        return App(path: path, size: size, uncompressedSize: uncompressed)
    }
}
