//
//  AppCaches.swift
//  archify
//

import Foundation

/// What one app keeps so it doesn't have to download or work it out again,
/// and the notes it wrote about its work.
struct AppCache: Identifiable, Equatable {
    struct Item: Equatable {
        let path: String
        let size: UInt64
        let isLog: Bool
    }

    enum State: Equatable {
        case ready
        /// Its app is open and has to quit first.
        case open
        /// Something Archify can't ask to quit is using it.
        case inUse
        /// No installed app is behind it.
        case unknown
    }

    /// The app's bundle identifier, or else the folder's name.
    let id: String
    let name: String
    let appPath: String?
    let items: [Item]
    var state: State

    var paths: [String] { items.map(\.path) }
    var size: UInt64 { caches + logs }
    var caches: UInt64 { items.reduce(0) { $0 + ($1.isLog ? 0 : $1.size) } }
    var logs: UInt64 { items.reduce(0) { $0 + ($1.isLog ? $1.size : 0) } }
    var isRecommended: Bool { state == .ready }
    var canSelect: Bool { state != .inUse }

    /// Why it isn't selected by default, if it isn't.
    var caution: String? {
        switch state {
        case .ready: return nil
        case .open: return "Open now"
        case .inUse: return "In use now"
        case .unknown: return "No app found for it"
        }
    }
}

struct AppCacheScanner {
    var home = SpaceKind.home
    /// macOS asks before an app looks into other apps' containers.
    var includesContainers = false
    /// The app with a bundle identifier, or with a name.
    var appPath: (String) -> String?
    /// Whether the app at a path is open.
    var isRunning: (String) -> Bool
    var openFiles = OpenFiles(maximumAge: 60)

    static let smallestSize: UInt64 = 1_000_000

    /// Kept by macOS under names that don't say so.
    private static let macOSNames: Set<String> = [
        "animoji", "assistant", "baseband", "cloudkit", "colorsync", "commcenter", "crashreporter", "diagnosticreports",
        "diagnosticreportsfornewhardware", "discrecording.log", "familycircle", "fsck_hfs.log", "gamekit", "geoservices", "metadata", "passkit",
        "photossearch.aapbz", "siritts", "temporaryitems"
    ]

    /// Folders shared by all apps of one company.
    private static let companies: Set<String> = ["bravesoftware", "google", "jetbrains", "mozilla"]

    /// Browsers that don't use their bundle identifier.
    private static let identifiers: [String: String] = [
        "bravesoftware/brave-browser": "com.brave.Browser", "chromium": "org.chromium.Chromium", "firefox": "org.mozilla.firefox",
        "google/chrome": "com.google.Chrome", "microsoft edge": "com.microsoft.edgemac", "vivaldi": "com.vivaldi.Vivaldi"
    ]

    private var folders: [(path: String, isLog: Bool)] {
        [(home + "/Library/Caches", false), (home + "/Library/Logs", true)]
    }

    private func containerFolders(_ container: String) -> [(path: String, isLog: Bool)] {
        let library = home + "/Library/Containers/" + container + "/Data/Library"
        return [(library + "/Caches", false), (library + "/Logs", true)]
    }

    /// Largest first. Blocks until done. Only reads.
    func caches() -> [AppCache] {
        // Those are listed among the developer files.
        let listedElsewhere = Set(DeveloperFileScanner.locations.map { home + "/" + $0.path })
        var found: [String: [AppCache.Item]] = [:]
        var inUse = Set<String>()
        func add(_ path: String, isLog: Bool, to id: String) {
            guard !listedElsewhere.contains(path) else { return }
            let measured = measure(path)
            guard measured.size > 0 else { return }
            found[id, default: []].append(AppCache.Item(path: path, size: measured.size, isLog: isLog))
            if measured.isOpen { inUse.insert(id) }
        }
        for folder in folders {
            for name in names(in: folder.path) where !Self.macOSNames.contains(name.lowercased()) {
                guard Self.companies.contains(name.lowercased()) else {
                    add(folder.path + "/" + name, isLog: folder.isLog, to: owner(of: name))
                    continue
                }
                for part in names(in: folder.path + "/" + name) {
                    add(folder.path + "/" + name + "/" + part, isLog: folder.isLog, to: owner(of: name + "/" + part))
                }
            }
        }
        if includesContainers {
            for container in names(in: home + "/Library/Containers") {
                // The folders stay, as the app's container has to be whole.
                for folder in containerFolders(container) {
                    for name in names(in: folder.path) { add(folder.path + "/" + name, isLog: folder.isLog, to: container) }
                }
            }
        }
        return found.compactMap { id, items in
            guard items.reduce(0, { $0 + $1.size }) >= Self.smallestSize else { return nil }
            let app = appPath(id).flatMap(Self.outermostApp)
            let state: AppCache.State
            if let app, isRunning(app) {
                state = .open
            } else if inUse.contains(id) {
                state = .inUse
            } else {
                state = app == nil ? .unknown : .ready
            }
            return AppCache(
                id: id,
                name: app.map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension } ?? id.replacingOccurrences(of: "/", with: " "),
                appPath: app, items: items.sorted { $0.path < $1.path }, state: state
            )
        }.sorted { ($0.size, $1.id) > ($1.size, $0.id) }
    }

    /// The app a person opens, for one of its parts.
    private static func outermostApp(_ path: String) -> String? {
        guard let end = path.range(of: ".app/")?.lowerBound else { return path.hasSuffix(".app") ? path : nil }
        return path[..<end] + ".app"
    }

    /// Folders whose direct children may be moved to the Trash.
    func allowedDirectories(for caches: [AppCache]) -> [String] {
        let known = Set(folders.map(\.path))
        let containers = home + "/Library/Containers/"
        return Array(Set(caches.flatMap(\.paths).map { ($0 as NSString).deletingLastPathComponent })).filter { folder in
            guard !known.contains(folder) else { return true }
            let parent = (folder as NSString).deletingLastPathComponent
            guard !known.contains(parent) else { return Self.companies.contains((folder as NSString).lastPathComponent.lowercased()) }
            guard folder.hasPrefix(containers), let container = folder.dropFirst(containers.count).split(separator: "/").first else { return false }
            return containerFolders(String(container)).contains { $0.path == folder }
        }
    }

    /// Without what is Apple's, Archify's own, hidden, or a link.
    private func names(in folder: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).filter { name in
            let lowered = name.lowercased()
            guard !name.hasPrefix("."), !lowered.hasPrefix("com.apple."), !lowered.hasPrefix("group.com.apple."),
                  !lowered.hasPrefix("com.oct4pie.archify")
            else { return false }
            var info = stat()
            return lstat(folder + "/" + name, &info) == 0 && [S_IFDIR, S_IFREG].contains(info.st_mode & S_IFMT)
        }
    }

    /// The app behind a folder: "com.example.app" for its updater's
    /// "com.example.app.ShipIt" too.
    private func owner(of name: String) -> String {
        if let known = Self.identifiers[name.lowercased()] { return known }
        var identifier = name
        while identifier.contains(".") {
            if appPath(identifier) != nil { return identifier }
            identifier = (identifier as NSString).deletingPathExtension
        }
        return name
    }

    private func measure(_ path: String) -> (size: UInt64, isOpen: Bool) {
        var info = stat()
        guard lstat(path, &info) == 0 else { return (0, false) }
        guard info.st_mode & S_IFMT == S_IFDIR else {
            return (UInt64(max(info.st_blocks, 0)) * 512, openFiles.contains(FileStamp(info)))
        }
        let lock = NSLock()
        var size: UInt64 = 0
        var isOpen = false
        FileWalk.run([path], opens: { _, _ in true }) { _, entry, device in
            let isFileOpen = openFiles.contains(device: device, file: entry.fileID)
            lock.lock()
            size += entry.size
            if isFileOpen { isOpen = true }
            lock.unlock()
        }
        return (size, isOpen)
    }
}
