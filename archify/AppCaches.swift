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
        /// Such as what websites saved, which can't be made again.
        var mayHoldDocuments = false
    }

    enum State: Equatable {
        case ready
        /// Its app is open and has to quit first.
        case open
        /// Something Archify can't ask to quit is using it.
        case inUse
        /// No installed app is behind it.
        case unknown
        /// Part of it can't be read, so something may be using it.
        case unread
    }

    /// The app's bundle identifier, or else the folder's name.
    let id: String
    let name: String
    let appPath: String?
    private(set) var items: [Item]
    var state: State

    /// The cache without the items that are gone, or nil if none is left.
    func without(_ paths: Set<String>) -> AppCache? {
        var cache = self
        cache.items.removeAll { item in
            // Cleanup may have moved the whole app container.
            var path = item.path
            while path.count > 1 {
                if paths.contains(path) { return true }
                path = (path as NSString).deletingLastPathComponent
            }
            return false
        }
        return cache.items.isEmpty ? nil : cache
    }

    var paths: [String] { items.map(\.path) }
    var size: UInt64 { caches + logs }
    var caches: UInt64 { items.reduce(0) { $0 + ($1.isLog ? 0 : $1.size) } }
    var logs: UInt64 { items.reduce(0) { $0 + ($1.isLog ? $1.size : 0) } }
    var mayHoldDocuments: Bool { items.contains(where: \.mayHoldDocuments) }
    var isRecommended: Bool { cautions.isEmpty }
    var canSelect: Bool { state != .inUse }

    /// Why it isn't selected by default. What it may hold comes first, and
    /// nothing hides that.
    var cautions: [String] { (mayHoldDocuments ? ["May hold what websites saved"] : []) + [stateCaution].compactMap { $0 } }

    private var stateCaution: String? {
        switch state {
        case .ready: return nil
        case .open: return "Open now"
        case .inUse: return "In use now"
        case .unknown: return "No app found for it"
        case .unread: return "Couldn't be read completely"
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
        let listedElsewhere = Set(DeveloperFileScanner.locations.map { home + "/" + $0.path } + [home + "/Library/Caches/pypoetry"])
        var found: [String: [AppCache.Item]] = [:]
        var inUse = Set<String>()
        var unread = Set<String>()
        func add(_ path: String, isLog: Bool, to id: String) {
            guard !listedElsewhere.contains(path) else { return }
            let measured = measure(path)
            guard measured.size > 0, !measured.isKept else { return }
            found[id, default: []].append(AppCache.Item(
                path: path, size: measured.size, isLog: isLog, mayHoldDocuments: measured.mayHoldDocuments || !measured.isRead
            ))
            if measured.isOpen { inUse.insert(id) }
            if !measured.isRead { unread.insert(id) }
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
            // Once it has quit, what is still open is checked again before
            // anything moves.
            if let app, isRunning(app) {
                state = .open
            } else if inUse.contains(id) {
                state = .inUse
            } else {
                state = app == nil ? .unknown : unread.contains(id) ? .unread : .ready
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
        guard let suffix = path.range(of: ".app/", options: .caseInsensitive) else {
            return path.lowercased().hasSuffix(".app") ? path : nil
        }
        return String(path[..<suffix.upperBound].dropLast())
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
        // A link in Library can lead to documents.
        guard TrashPolicy.realPath(folder) == TrashPolicy.resolvingHome(folder, home: home) else { return [] }
        return ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).filter { name in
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

    /// Those of the paths that hold a file something has open right now, and
    /// those that may hold something a person wants to keep.
    static func look(at paths: [String]) -> (inUse: Set<String>, mayHoldDocuments: Set<String>) {
        // One list for all of them, read now.
        let openFiles = OpenFiles(maximumAge: .infinity)
        let measured = paths.map { ($0, measure($0, openFiles)) }
        // What can't be read may hold some too.
        return (Set(measured.filter(\.1.isOpen).map(\.0)), Set(measured.filter { $0.1.mayHoldDocuments || $0.1.isKept || !$0.1.isRead }.map(\.0)))
    }

    /// `isKept`: Not a cache, whatever folder it is in. An editor's history
    /// can be the only record of a file someone deleted, and a Python
    /// environment is one that projects run with.
    private typealias Measure = (size: UInt64, isOpen: Bool, isRead: Bool, mayHoldDocuments: Bool, isKept: Bool)

    private func measure(_ path: String) -> Measure { Self.measure(path, openFiles) }

    private static func measure(_ path: String, _ openFiles: OpenFiles) -> Measure {
        var info = stat()
        guard lstat(path, &info) == 0 else { return (0, false, true, false, false) }
        guard info.st_mode & S_IFMT == S_IFDIR else {
            let size = info.st_nlink > 1 ? 0 : UInt64(max(info.st_blocks, 0)) * 512
            return (size, openFiles.contains(FileStamp(info)), true, false, false)
        }
        let lock = NSLock()
        var size: UInt64 = 0
        var isOpen = false
        // It may be the folder a website's data is in.
        var mayHoldDocuments = AppFootprintScanner.isPersonal(folders: [(path as NSString).lastPathComponent])
        var isKept = false
        var links = HardLinks()
        let unread = FileWalk.run([path], opens: { name, _ in
            guard name.lowercased() == AppFootprintScanner.localHistory else { return true }
            lock.lock()
            isKept = true
            lock.unlock()
            return true
        }) { folder, entry, device in
            let isFileOpen = openFiles.contains(device: device, file: entry.fileID)
            let mayBeDocument = AppFootprintScanner.mayBeDocument(
                String((folder + "/" + entry.name).dropFirst(path.count)), in: .caches
            )
            lock.lock()
            if links.countsNow(device: device, file: entry.fileID, links: Int(entry.links)) { size += entry.size }
            if entry.name == "pyvenv.cfg" { isKept = true }
            if isFileOpen { isOpen = true }
            if mayBeDocument { mayHoldDocuments = true }
            lock.unlock()
        }
        return (size, isOpen, unread.isEmpty, mayHoldDocuments, isKept)
    }
}
