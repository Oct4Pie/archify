//
//  FileWalk.swift
//  archify
//

import Foundation
import UniformTypeIdentifiers

/// Which of someone's folders Archify may shrink files in. Files keep their
/// contents, so this is less strict than what may go to the Trash, but apps'
/// live data and synced files are still left alone.
struct ShrinkRules {
    private static let cloudFolders = ["Creative Cloud Files", "Dropbox", "Google Drive", "OneDrive"]
    private static let exactCloudFolders: Set<String> = ["Box Sync", "MEGA", "Nextcloud", "ownCloud", "pCloud Drive"]
    /// What sync services keep in the folder they sync, whatever its name is.
    private static let syncMarkers: Set<String> = [
        ".dropbox", ".dropbox.cache", ".stfolder", ".nextcloudsync.log", ".owncloudsync.log", ".tmp.drivedownload", ".tmp.driveupload"
    ]
    /// Folders in the home folder that belong to apps or to macOS.
    private static let appFolders: Set<String> = ["Library", "Applications"]
    /// Git keeps its own files compressed.
    private static let neverOpened: Set<String> = [".git", ".Trash", ".Trashes"]

    let home: String
    /// Hidden folders mostly hold what tools manage.
    var includesHidden = false
    var isInCloud: (String) -> Bool = { FileManager.default.isUbiquitousItem(at: URL(fileURLWithPath: $0)) }

    init(home: String = SpaceKind.home, includesHidden: Bool = false) {
        self.home = home
        self.includesHidden = includesHidden
    }

    /// Whether to look inside the folder `name` in `parent`.
    func opens(_ name: String, in parent: String) -> Bool {
        if Self.neverOpened.contains(name) { return false }
        if name.hasPrefix("."), !includesHidden { return false }
        if parent == home, Self.appFolders.contains(name) { return false }
        return !Self.isPackage(name) && !isCloudFolder(name, in: parent)
    }

    private func isCloudFolder(_ name: String, in parent: String) -> Bool {
        Self.syncService(for: name, atHome: parent == home) != nil || isInCloud(parent + "/" + name)
    }

    static func syncService(for name: String, atHome: Bool) -> String? {
        // "Box" is too common a name to mean the service anywhere else.
        if exactCloudFolders.contains(name) || (name == "Box" && atHome) { return name }
        return cloudFolders.first(where: name.hasPrefix)
    }

    /// Whether an item called `name` shows that a service syncs `folder`.
    /// The home folder holds the services' own settings.
    func marksSync(_ name: String, in folder: String) -> Bool {
        guard name.hasPrefix("."), folder != home else { return false }
        return Self.syncMarkers.contains(name) || ((name.hasPrefix(".sync_") || name.hasPrefix("._sync_")) && name.hasSuffix(".db"))
    }

    /// Whether a service syncs the item, because of a folder it is in.
    func isInSyncedFolder(_ path: String) -> Bool {
        var markers: [String: Bool] = [:]
        return isInSyncedFolder(path, markers: &markers)
    }

    /// Check each ancestor once per review. Start again after confirmation.
    func isInSyncedFolder(_ path: String, markers: inout [String: Bool]) -> Bool {
        var folder = (path as NSString).deletingLastPathComponent
        while folder.count > 1, folder != home {
            if markers[folder] == nil { markers[folder] = holdsSyncMarker(folder) }
            if markers[folder] == true { return true }
            folder = (folder as NSString).deletingLastPathComponent
        }
        return false
    }

    private func holdsSyncMarker(_ folder: String) -> Bool {
        guard folder != home, let directory = opendir(folder) else { return false }
        defer { closedir(directory) }
        while let entry = readdir(directory) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            if marksSync(name, in: folder) { return true }
        }
        return false
    }

    /// Apps, photo libraries, and projects some app keeps as one file.
    private static func isPackage(_ name: String, rechecking: Bool = false) -> Bool {
        let type = (name as NSString).pathExtension.lowercased()
        guard !type.isEmpty, type.count < 24, !type.contains(" ") else { return false }
        packagesLock.lock()
        defer { packagesLock.unlock() }
        if let known = packages[type], known || !rechecking { return known }
        let isPackage = UTType(filenameExtension: type, conformingTo: .package).map { !$0.isDynamic } ?? false
        packages[type] = isPackage
        return isPackage
    }

    private static let packagesLock = NSLock()
    private static var packages: [String: Bool] = ["app": true]

    /// Why a folder someone chose can't be used, or nil.
    func refusal(for path: String) -> String? {
        let isInHome = path == home || path.hasPrefix(home + "/")
        guard isInHome || (path.hasPrefix("/Volumes/") && path.split(separator: "/").count > 1) || path == "/Users/Shared" || path.hasPrefix("/Users/Shared/") else {
            return "Choose a folder in your home folder or on another disk."
        }
        if path == home + "/Library" || path.hasPrefix(home + "/Library/") {
            return "Apps keep their data here and may be using it now, so Archify leaves it alone."
        }
        var parent = isInHome ? home : ""
        for name in path.dropFirst(parent.count).split(separator: "/").map(String.init) {
            if Self.neverOpened.contains(name) || (parent == home && Self.appFolders.contains(name)) {
                return "Its files belong to macOS, Git, or your apps, so Archify leaves it alone."
            }
            if isCloudFolder(name, in: parent) || holdsSyncMarker(parent + "/" + name) {
                return "It syncs with a cloud service, which would send every changed file again."
            }
            if Self.isPackage(name, rechecking: true) { return "This is an app or a library, not a folder. To make apps smaller, use Optimize Apps." }
            parent += "/" + name
        }
        return nil
    }
}

/// Asks again, right before files change, whether their folders may be used.
/// A folder can start to sync after a scan or halfway through a run. An
/// answer counts for a second, and only while nothing was added to the folder
/// or one it is in. Asking for each file would read the whole folder each
/// time, as the files next to it can mark it as synced.
final class ShrinkRecheck {
    private struct Answer {
        let allows: Bool
        let folders: [FileStamp?]
        let date: Date
    }

    private let rules: ShrinkRules
    private let maximumAge: TimeInterval
    private let lock = NSLock()
    private var known: [String: Answer] = [:]

    init(_ rules: ShrinkRules, maximumAge: TimeInterval = 1) {
        self.rules = rules
        self.maximumAge = maximumAge
    }

    func allows(_ file: String) -> Bool {
        let folder = (file as NSString).deletingLastPathComponent
        // Before the check, so nothing added during it is missed.
        let folders = stamps(folder)
        lock.lock()
        let answer = known[folder]
        lock.unlock()
        if let answer, answer.folders == folders, -answer.date.timeIntervalSinceNow < maximumAge { return answer.allows }
        let allows = folder == rules.home || rules.refusal(for: folder) == nil
        lock.lock()
        known[folder] = Answer(allows: allows, folders: folders, date: Date())
        lock.unlock()
        return allows
    }

    /// Of the folder and those it is in. Adding something changes the date.
    private func stamps(_ folder: String) -> [FileStamp?] {
        var stamps: [FileStamp?] = [], path = folder
        while path.count > 1, path != rules.home {
            stamps.append(FileStamp(path: path))
            path = (path as NSString).deletingLastPathComponent
        }
        return stamps
    }
}

/// Lists the files in folders, several folders at a time, without opening
/// one or making a cloud service download anything.
enum FileWalk {
    /// Returns the folders that couldn't be read, or only in part.
    ///
    /// - Parameter marksSync: An item with such a name means a service syncs
    ///   the folder, so nothing in it is listed.
    @discardableResult
    static func run(
        _ roots: [String],
        opens: @escaping (_ name: String, _ parent: String) -> Bool,
        marksSync: @escaping (_ name: String, _ folder: String) -> Bool = { _, _ in false },
        isCanceled: @escaping () -> Bool = { false },
        file: @escaping (_ folder: String, _ entry: SpaceScanner.Entry, _ device: dev_t) -> Void
    ) -> [String] {
        let condition = NSCondition()
        var waiting: [(path: String, device: dev_t)] = roots.compactMap { root in
            var info = stat()
            return lstat(root, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR ? (root, info.st_dev) : nil
        }
        var unfinished = waiting.count
        let found = Set(waiting.map(\.path))
        var unread = roots.filter { !found.contains($0) }

        func work() {
            let policy = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
            setiopolicy_np(
                IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF
            )
            defer { setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, max(policy, 0)) }
            let capacity = 256 * 1024
            let buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
            defer { buffer.deallocate() }
            while true {
                condition.lock()
                while waiting.isEmpty && unfinished > 0 { condition.wait() }
                guard let folder = waiting.popLast() else {
                    condition.unlock()
                    return
                }
                condition.unlock()
                var subfolders: [(path: String, device: dev_t)] = []
                var isRead = true
                if !isCanceled() {
                    autoreleasepool {
                        let descriptor = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                        guard descriptor >= 0 else {
                            isRead = errno == ENOENT
                            return
                        }
                        defer { close(descriptor) }
                        // Another disk mounted inside this one is not part of it.
                        var info = stat()
                        guard fstat(descriptor, &info) == 0, info.st_dev == folder.device else { return }
                        var files: [SpaceScanner.Entry] = []
                        var isSynced = false
                        isRead = SpaceScanner.entries(of: descriptor, buffer: buffer, capacity: capacity) { entry in
                            if marksSync(entry.name, folder.path) { isSynced = true }
                            guard !isSynced else { return }
                            guard entry.flags & UInt32(SF_DATALESS) == 0 else { return }
                            if entry.type == VDIR.rawValue {
                                if opens(entry.name, folder.path) { subfolders.append((folder.path + "/" + entry.name, folder.device)) }
                            } else if entry.type == VREG.rawValue {
                                files.append(entry)
                            }
                        }
                        guard !isSynced else {
                            subfolders = []
                            return
                        }
                        files.forEach { file(folder.path, $0, folder.device) }
                    }
                }
                condition.lock()
                if !isRead { unread.append(folder.path) }
                waiting += subfolders
                unfinished += subfolders.count - 1
                condition.broadcast()
                condition.unlock()
            }
        }
        let workers = min(max(ProcessInfo.processInfo.activeProcessorCount - 1, 1), 8)
        DispatchQueue.concurrentPerform(iterations: workers) { _ in work() }
        return unread.sorted()
    }

    /// Calls `body` for each item on several cores, and stops early once
    /// the run is canceled. Waits while it is paused.
    static func each<Item>(_ items: [Item], cores: Int, control: RunControl, body: @escaping (Item) -> Void) {
        let lock = NSLock()
        var next = 0
        DispatchQueue.concurrentPerform(iterations: max(min(cores, items.count), 1)) { _ in
            while control.checkpoint() {
                lock.lock()
                let index = next
                next += 1
                lock.unlock()
                guard index < items.count else { return }
                autoreleasepool { body(items[index]) }
            }
        }
    }
}
