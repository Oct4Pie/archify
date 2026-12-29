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
    private static let exactCloudFolders: Set<String> = ["Box", "Box Sync", "MEGA", "Nextcloud", "pCloud Drive"]
    /// Folders in the home folder that belong to apps or to macOS.
    private static let appFolders: Set<String> = ["Library", "Applications", ".Trash"]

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
        // Git keeps its own files compressed.
        if name == ".git" || name == ".Trash" || name == ".Trashes" { return false }
        if name.hasPrefix("."), !includesHidden { return false }
        if parent == home {
            if Self.appFolders.contains(name) || Self.exactCloudFolders.contains(name)
                || Self.cloudFolders.contains(where: name.hasPrefix) { return false }
            if isInCloud(parent + "/" + name) { return false }
        }
        return !Self.isPackage(name)
    }

    /// Apps, photo libraries, and projects some app keeps as one file.
    private static func isPackage(_ name: String) -> Bool {
        let type = (name as NSString).pathExtension.lowercased()
        guard !type.isEmpty, type.count < 24, !type.contains(" ") else { return false }
        packagesLock.lock()
        defer { packagesLock.unlock() }
        if let known = packages[type] { return known }
        let isPackage = UTType(filenameExtension: type, conformingTo: .package).map { !$0.isDynamic } ?? false
        packages[type] = isPackage
        return isPackage
    }

    private static let packagesLock = NSLock()
    private static var packages: [String: Bool] = ["app": true]

    /// Why a folder someone chose can't be used, or nil.
    func refusal(for path: String) -> String? {
        let isInHome = path == home || path.hasPrefix(home + "/")
        guard isInHome || (path.hasPrefix("/Volumes/") && path.split(separator: "/").count > 1) || path.hasPrefix("/Users/Shared") else {
            return "Choose a folder in your home folder or on another disk."
        }
        if path == home + "/Library" || path.hasPrefix(home + "/Library/") {
            return "Apps keep their data here and may be using it now, so Archify leaves it alone."
        }
        var parent = isInHome ? home : ""
        for name in path.dropFirst(parent.count).split(separator: "/").map(String.init) {
            if parent == home, Self.exactCloudFolders.contains(name) || Self.cloudFolders.contains(where: name.hasPrefix)
                || isInCloud(parent + "/" + name) {
                return "It syncs with a cloud service, which would send every changed file again."
            }
            if Self.isPackage(name) { return "This is an app or a library, not a folder. To make apps smaller, use Optimize Apps." }
            parent += "/" + name
        }
        return nil
    }
}

/// Lists the files in folders, several folders at a time, without opening
/// one or making a cloud service download anything.
enum FileWalk {
    static func run(
        _ roots: [String],
        opens: @escaping (_ name: String, _ parent: String) -> Bool,
        isCanceled: @escaping () -> Bool = { false },
        file: @escaping (_ folder: String, _ entry: SpaceScanner.Entry, _ device: dev_t) -> Void
    ) {
        let condition = NSCondition()
        var waiting: [(path: String, device: dev_t)] = roots.compactMap { root in
            var info = stat()
            return lstat(root, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR ? (root, info.st_dev) : nil
        }
        var unfinished = waiting.count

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
                if !isCanceled() {
                    autoreleasepool {
                        let descriptor = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                        guard descriptor >= 0 else { return }
                        defer { close(descriptor) }
                        // Another disk mounted inside this one is not part of it.
                        var info = stat()
                        guard fstat(descriptor, &info) == 0, info.st_dev == folder.device else { return }
                        _ = SpaceScanner.entries(of: descriptor, buffer: buffer, capacity: capacity) { entry in
                            guard entry.flags & UInt32(SF_DATALESS) == 0 else { return }
                            if entry.type == VDIR.rawValue {
                                if opens(entry.name, folder.path) { subfolders.append((folder.path + "/" + entry.name, folder.device)) }
                            } else if entry.type == VREG.rawValue {
                                file(folder.path, entry, folder.device)
                            }
                        }
                    }
                }
                condition.lock()
                waiting += subfolders
                unfinished += subfolders.count - 1
                condition.broadcast()
                condition.unlock()
            }
        }
        let workers = min(max(ProcessInfo.processInfo.activeProcessorCount - 1, 1), 8)
        DispatchQueue.concurrentPerform(iterations: workers) { _ in work() }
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
