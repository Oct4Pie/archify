//
//  DeveloperFiles.swift
//  archify
//

import AppKit
import Foundation

/// A folder developer tools fill with files they can download or build
/// again, such as Xcode's build files or a package manager's downloads.
struct DeveloperFile: Identifiable, Hashable {
    var id: String { path }
    let path: String
    let title: String
    /// What the tool does when the folder is gone.
    let explanation: String
    let size: UInt64?
    let isComplete: Bool
    /// Why it isn't selected by default, if it isn't.
    let caution: String?

    /// Xcode, or a build, may be writing to it.
    var belongsToXcode = false

    var isRecommended: Bool { caution == nil }
}

struct DeveloperFileScanner {
    /// A folder to list, relative to the home folder.
    struct Location {
        let path: String
        let title: String
        let explanation: String
        /// List each folder inside it instead, such as one per iOS version.
        var listsContents = false
        /// Never selected by default, with this reason.
        var caution: String?
        /// Not selected while this app is open.
        var appIdentifier: String?
    }

    /// Debug symbols for a device version not connected for this long are
    /// selected by default.
    static let staleInterval: TimeInterval = 90 * 24 * 60 * 60

    static let locations: [Location] = [
        Location(
            path: "Library/Developer/Xcode/DerivedData",
            title: "Xcode build files",
            explanation: "Xcode builds projects again when you next build them.",
            appIdentifier: "com.apple.dt.Xcode"
        ),
        Location(
            path: "Library/Developer/Xcode/iOS DeviceSupport",
            title: "iOS debug symbols",
            explanation: "Xcode copies them again the next time you connect a device with this version.",
            listsContents: true
        ),
        Location(
            path: "Library/Developer/Xcode/watchOS DeviceSupport",
            title: "watchOS debug symbols",
            explanation: "Xcode copies them again the next time you connect a device with this version.",
            listsContents: true
        ),
        Location(
            path: "Library/Developer/Xcode/tvOS DeviceSupport",
            title: "tvOS debug symbols",
            explanation: "Xcode copies them again the next time you connect a device with this version.",
            listsContents: true
        ),
        Location(
            path: "Library/Developer/Xcode/visionOS DeviceSupport",
            title: "visionOS debug symbols",
            explanation: "Xcode copies them again the next time you connect a device with this version.",
            listsContents: true
        ),
        Location(
            path: "Library/Developer/Xcode/Archives",
            title: "Xcode archives",
            explanation: "Builds you archived. Keep the ones you need to read crash reports from.",
            caution: "Can't be made again"
        ),
        Location(
            path: "Library/Developer/Xcode/UserData/Previews",
            title: "SwiftUI preview files",
            explanation: "Xcode builds previews again when you open them.",
            appIdentifier: "com.apple.dt.Xcode"
        ),
        Location(
            path: "Library/Developer/CoreSimulator/Caches",
            title: "Simulator caches",
            explanation: "The simulator makes them again when needed."
        ),
        Location(
            path: "Library/Caches/Homebrew",
            title: "Homebrew downloads",
            explanation: "Homebrew downloads them again if it needs them."
        ),
        Location(
            path: ".npm/_cacache",
            title: "npm cache",
            explanation: "npm downloads packages again when it needs them."
        ),
        Location(
            path: "Library/Caches/Yarn",
            title: "Yarn cache",
            explanation: "Yarn downloads packages again when it needs them."
        ),
        Location(
            path: "Library/Caches/pip",
            title: "pip cache",
            explanation: "pip downloads packages again when it needs them."
        ),
        // The environments projects run with are next to these.
        Location(
            path: "Library/Caches/pypoetry/cache",
            title: "Poetry cache",
            explanation: "Poetry downloads packages again when it needs them."
        ),
        Location(
            path: "Library/Caches/pypoetry/artifacts",
            title: "Poetry downloads",
            explanation: "Poetry downloads packages again when it needs them."
        ),
        Location(
            path: "Library/Caches/CocoaPods",
            title: "CocoaPods cache",
            explanation: "CocoaPods downloads pods again when it needs them."
        ),
        Location(
            path: "Library/Caches/org.carthage.CarthageKit",
            title: "Carthage cache",
            explanation: "Carthage downloads dependencies again when it needs them."
        ),
        Location(
            path: "Library/Caches/go-build",
            title: "Go build cache",
            explanation: "Go builds packages again when it needs them."
        ),
        Location(
            path: ".cargo/registry/cache",
            title: "Cargo downloads",
            explanation: "Cargo downloads crates again when it needs them."
        ),
        Location(
            path: ".gradle/caches",
            title: "Gradle caches",
            explanation: "Gradle downloads and builds them again on the next build."
        ),
        Location(
            path: "Library/Caches/ms-playwright",
            title: "Playwright browsers",
            explanation: "Playwright installs browsers again when you run its install command.",
            caution: "Must be installed again"
        )
    ]

    let home: URL
    let fileManager: FileManager

    init(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        fileManager: FileManager = .default
    ) {
        self.home = home
        self.fileManager = fileManager
    }

    /// Folders whose direct children may be moved to the Trash.
    var allowedDirectories: [String] {
        Self.locations.map { location in
            let url = home.appendingPathComponent(location.path, isDirectory: true)
            return location.listsContents ? url.path : url.deletingLastPathComponent().path
        }
    }

    /// Folders that exist and aren't empty, largest first. `isRunning` is
    /// asked whether an app with the identifier is open.
    func files(
        isRunning: (String) -> Bool = { _ in false },
        now: Date = Date()
    ) -> [DeveloperFile] {
        let measurer = AppFootprintScanner(fileManager: fileManager, lastUsedDate: { _ in nil })
        var result: [DeveloperFile] = []
        for location in Self.locations {
            let url = home.appendingPathComponent(location.path, isDirectory: true)
            guard isRealDirectory(url.path),
                  TrashPolicy.realPath(url.path) == TrashPolicy.resolvingHome(url.path, home: home.path)
            else { continue }

            let runningCaution = location.appIdentifier.flatMap { identifier in
                isRunning(identifier) ? "Xcode or a build is running" : nil
            }
            let entries: [(path: String, title: String, caution: String?)]
            if location.listsContents {
                let children = ((try? fileManager.contentsOfDirectory(atPath: url.path)) ?? [])
                    .filter { !$0.hasPrefix(".") && isRealDirectory(url.appendingPathComponent($0).path) }
                // Xcode writes a version's folder only when it first sees it,
                // so a device still on that version may be used every day:
                // the newest version is never selected by default.
                let newest = children.max { $0.compare($1, options: .numeric) == .orderedAscending }
                entries = children.map { name in
                    let path = url.appendingPathComponent(name).path
                    let modified = measurer.inspect(path: path, category: .caches).modified
                    let isStale = modified.map { now.timeIntervalSince($0) > Self.staleInterval } ?? true
                    let caution = name == newest ? "Newest version" : isStale ? nil : "Added in the last 3 months"
                    return (path, "\(location.title) · \(name)", caution)
                }
            } else {
                entries = [(url.path, location.title, location.caution ?? runningCaution)]
            }

            for entry in entries {
                let measured = measurer.measure(path: entry.path)
                guard measured.size != 0 else { continue }
                result.append(
                    DeveloperFile(
                        path: entry.path,
                        title: entry.title,
                        explanation: location.explanation,
                        size: measured.size,
                        isComplete: measured.isComplete,
                        caution: entry.caution,
                        belongsToXcode: location.appIdentifier == "com.apple.dt.Xcode"
                    )
                )
            }
        }
        return result.sorted { ($0.size ?? 0) > ($1.size ?? 0) }
    }

    /// Tools that build with Xcode's build files outside the Xcode app.
    static let buildToolNames: Set<String> = [
        "xcodebuild", "XCBBuildService", "SWBBuildService", "swift-build", "swift-frontend"
    ]

    /// Whether Xcode, or a build run from Terminal or a script, is running.
    static func isXcodeOrBuildRunning() -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dt.Xcode").isEmpty
            || !buildToolNames.isDisjoint(with: runningProcessNames())
    }

    /// The names of this user's running processes.
    static func runningProcessNames() -> Set<String> {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        // Room for processes that start in between.
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let filled = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        var names = Set<String>()
        var buffer = [CChar](repeating: 0, count: 256)
        for pid in pids.prefix(Int(max(filled, 0))) where pid > 0 {
            if proc_name(pid, &buffer, UInt32(buffer.count)) > 0 {
                names.insert(String(cString: buffer))
            }
        }
        return names
    }

    /// A folder, not a link to one.
    private func isRealDirectory(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }
}
