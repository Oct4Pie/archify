//
//  SpaceMap.swift
//  archify
//

import AppKit
import CoreServices
import Foundation

/// Whose data an item is, which decides its color on the map and whether
/// Archify offers to move it to the Trash.
extension String {
    /// The path as people write it, with ~ for the home folder.
    var abbreviatedPath: String {
        let home = SpaceKind.home
        return self == home ? "Home" : hasPrefix(home + "/") ? "~" + dropFirst(home.count) : self
    }
}

enum SpaceKind: Int, CaseIterable {
    case yours
    case apps
    case appData
    case system

    var title: String {
        switch self {
        case .yours: return "Your files"
        case .apps: return "Apps"
        case .appData: return "App and tool data"
        case .system: return "macOS and other"
        }
    }

    /// The home folder with links resolved, as a scan finds it.
    static let home: String = {
        let path = NSHomeDirectory()
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }()

    /// The kind of `name` inside the folder at `parent`.
    static func of(_ name: String, in parent: String, parentKind: SpaceKind) -> SpaceKind {
        if parentKind == .apps || name.lowercased().hasSuffix(".app") { return .apps }
        // Another disk may hold a whole macOS, or an old Mac's files.
        let isOtherDisk = parent.hasPrefix("/Volumes/")
        let folder = pathOnDisk(parent)
        if folder == "/" {
            switch name {
            case "Applications": return .apps
            case "Users": return .yours
            case "Library", "opt": return .appData
            default: return isOtherDisk && !isPartOfMacOS(name) ? .yours : .system
            }
        }
        if folder == "/System", name == "Applications" { return .apps }
        guard parentKind == .yours else { return parentKind }
        if isHomeFolder(parent) {
            if name == "Library" || name.hasPrefix(".") { return .appData }
            if name == "Applications" { return .apps }
        }
        return .yours
    }

    /// What macOS or Time Machine keeps at the top of a disk, such as
    /// .Spotlight-V100.
    private static func isPartOfMacOS(_ name: String) -> Bool {
        name.hasPrefix(".")
            || ["System", "bin", "sbin", "usr", "private"].contains(name)
            || [".backupdb", ".previous", ".inprogress", ".interrupted"].contains { name.hasSuffix($0) }
    }

    /// The path seen from the top of the disk it is on.
    static func pathOnDisk(_ path: String) -> String {
        guard path.hasPrefix("/Volumes/") else { return path }
        return "/" + path.split(separator: "/").dropFirst(2).joined(separator: "/")
    }

    /// The kind of a folder a scan starts at.
    static func ofRoot(_ path: String) -> SpaceKind {
        if path == "/" { return .system }
        if isVolume(path) { return .yours }
        var kind = SpaceKind.system
        var parent = "/"
        var names = path[...]
        // A home folder may be somewhere other than /Users.
        if path == home || path.hasPrefix(home + "/") {
            kind = .yours
            parent = home
            names = path.dropFirst(home.count)
        }
        for name in names.split(separator: "/").map(String.init) {
            if parent == "/", name == "Volumes" { kind = .yours; parent = "/Volumes"; continue }
            kind = of(name, in: parent, parentKind: kind)
            parent = parent == "/" ? "/" + name : parent + "/" + name
        }
        return kind
    }

    static func isHomeFolder(_ path: String) -> Bool {
        if path == SpaceKind.home { return true }
        let path = pathOnDisk(path)
        return path.hasPrefix("/Users/") && path != "/Users/Shared" && path.split(separator: "/").count == 2
    }

    static func isVolume(_ path: String) -> Bool {
        path.hasPrefix("/Volumes/") && path.split(separator: "/").count == 2
    }

    /// Folders that hold several kinds take the kind that uses most of them.
    static func isMixed(_ path: String) -> Bool {
        ["/", "/Users"].contains(pathOnDisk(path)) || isHomeFolder(path)
    }
}

/// A file or folder on the map. Small items are not kept one by one: their
/// folder counts them in `smallerSize` and `smallerCount`.
final class SpaceNode: Identifiable {
    /// The full path for the folder a scan starts at, else the item's name.
    let name: String
    let isDirectory: Bool
    /// The item on the map, before anyone asks to move it.
    let reviewed: ReviewedItem?
    fileprivate(set) weak var parent: SpaceNode?
    fileprivate(set) var kind: SpaceKind
    fileprivate(set) var size: UInt64
    fileprivate(set) var fileCount: Int
    /// When the item, or the newest file in it, was last changed.
    fileprivate(set) var modified: Date?
    /// When the item was put in its folder.
    let added: Date?
    /// Largest first.
    fileprivate(set) var children: [SpaceNode] = []
    fileprivate(set) var smallerSize: UInt64 = 0
    fileprivate(set) var smallerCount = 0
    /// macOS didn't let Archify look inside all of it.
    fileprivate(set) var isIncomplete = false
    /// Files not shown because an earlier one uses the same storage.
    fileprivate(set) var copyCount = 0
    /// Folders not shown because they aren't on this Mac.
    fileprivate(set) var cloudFolderCount = 0

    init(
        name: String,
        isDirectory: Bool,
        kind: SpaceKind,
        size: UInt64 = 0,
        modified: Date? = nil,
        added: Date? = nil,
        parent: SpaceNode? = nil,
        stamp: FileStamp? = nil
    ) {
        self.name = name
        self.isDirectory = isDirectory
        reviewed = stamp.flatMap { $0.file == 0 ? nil : ReviewedItem(stamp: $0, isFolder: isDirectory) }
        self.kind = kind
        self.size = size
        self.modified = modified
        self.added = added
        self.fileCount = isDirectory ? 0 : 1
        self.parent = parent
    }

    var id: ObjectIdentifier { ObjectIdentifier(self) }

    var path: String {
        guard let parent else { return name }
        let base = parent.path
        return base == "/" ? "/" + name : base + "/" + name
    }

    /// The name on one line, as Finder shows it: a "/" typed in Finder is
    /// stored as ":".
    var finderName: String {
        guard name.contains(where: { $0.isNewline || $0 == ":" }) else { return name }
        return String(name.map { $0.isNewline ? " " : $0 == ":" ? "/" : $0 })
    }

    var displayName: String {
        guard parent == nil else { return finderName }
        if name == NSHomeDirectory() { return "Home" }
        return FileManager.default.displayName(atPath: name)
    }

    /// The folders from the scanned one down to this item.
    var trail: [SpaceNode] {
        var trail = [self]
        while let parent = trail[0].parent { trail.insert(parent, at: 0) }
        return trail
    }

    var canOpen: Bool { isDirectory && !children.isEmpty }

    func share(of whole: SpaceNode) -> Double {
        whole.size > 0 ? Double(size) / Double(whole.size) : 0
    }

    /// Takes the item off the map once it has moved away.
    func removeFromParent() {
        guard let parent, let index = parent.children.firstIndex(where: { $0 === self }) else { return }
        parent.children.remove(at: index)
        var ancestor: SpaceNode? = parent
        while let folder = ancestor {
            folder.size -= min(size, folder.size)
            folder.fileCount -= min(fileCount, folder.fileCount)
            folder.parent?.children.sort { $0.size > $1.size }
            ancestor = folder.parent
        }
        self.parent = nil
    }
}

/// Adds up the space every folder uses, several folders at a time.
///
/// Reads names, sizes, and dates in bulk and never opens a file. Stays on
/// the disk it starts on and never makes iCloud download anything. Files
/// that share all their storage, as hard links or as copies APFS has cloned,
/// are counted once: otherwise folders could add up to more than the disk.
final class SpaceScanner {
    struct Progress {
        var bytes: UInt64 = 0
        var files = 0
        var folder = ""
    }

    private struct FileIdentity: Hashable {
        let device: dev_t
        let file: UInt64
    }

    /// Files that share all their storage. The first by path stands for all
    /// of them, so every scan counts it in the same folder.
    private struct Copies {
        var found = 1
        let total: UInt32
        let device: dev_t
        var entry: Entry
        var folder: Folder
        var kind: SpaceKind
    }

    private final class Folder {
        let node: SpaceNode
        let path: String
        let parent: Folder?
        /// Subfolders not finished yet, plus one while it is being read.
        var pending = 1

        init(node: SpaceNode, path: String, parent: Folder?) {
            self.node = node
            self.path = path
            self.parent = parent
        }
    }

    struct Entry {
        var name = ""
        var type: UInt32 = 0
        var flags: UInt32 = 0
        var fileID: UInt64 = 0
        var links: UInt32 = 1
        var cloneID: UInt64 = 0
        var clones: UInt32 = 1
        /// Storage only this file uses, when asked for and known.
        var own: UInt64?
        /// What it uses on the disk.
        var size: UInt64 = 0
        var length: UInt64 = 0
        var modified: Date?
        /// Changes with every edit, also one within the same second.
        var version: [Int] = []
        var added: Date?

        /// What a copy that was edited since still shares with the other.
        /// macOS counts only part of a compressed file as its own.
        var sharedPart: UInt64 {
            guard let own, flags & UInt32(UF_COMPRESSED) == 0 else { return 0 }
            return size - min(own, size)
        }
    }

    /// Items smaller than this are counted in their folder but not kept.
    let smallestItem: UInt64
    /// The largest items a folder keeps even when they are small.
    static let alwaysKept = 20

    private let condition = NSCondition()
    private var waiting: [Folder] = []
    private var unfinished = 0
    private var canceled = false
    private var progressNow = Progress()
    private var linkedFiles: [FileIdentity: Copies] = [:]
    private var clonedFiles: [FileIdentity: Copies] = [:]
    private var contents = SpaceContents()
    private var devices: Set<dev_t> = []
    private var skippedPaths: Set<String> = []

    /// Also notes what in it is valuable, which a map doesn't need.
    private let readsContents: Bool
    private let rules = ShrinkRules()

    init(smallestItem: UInt64 = 1_000_000, readsContents: Bool = false) {
        self.smallestItem = smallestItem
        self.readsContents = readsContents
    }

    var progress: Progress {
        condition.lock()
        defer { condition.unlock() }
        return progressNow
    }

    func cancel() {
        condition.lock()
        canceled = true
        condition.broadcast()
        condition.unlock()
    }

    /// Nil when canceled or when `path` isn't a folder. Blocks until done.
    func scan(_ path: String) -> SpaceNode? {
        var info = stat()
        guard stat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { return nil }
        devices = [info.st_dev]
        if path == "/" {
            // The startup disk is a sealed system volume and a data volume
            // that macOS shows as one. Its other volumes are not files.
            var data = stat()
            if stat("/System/Volumes/Data", &data) == 0 { devices.insert(data.st_dev) }
            skippedPaths = ["/System/Volumes", "/Volumes", "/dev"]
        }

        let root = SpaceNode(name: path, isDirectory: true, kind: SpaceKind.ofRoot(path))
        condition.lock()
        waiting = [Folder(node: root, path: path, parent: nil)]
        unfinished = 1
        condition.unlock()

        let workers = min(max(ProcessInfo.processInfo.activeProcessorCount - 1, 1), 8)
        DispatchQueue.concurrentPerform(iterations: workers) { _ in work() }

        condition.lock()
        defer { condition.unlock() }
        guard !canceled else { return nil }
        placeCopies()
        return root
    }

    /// Adds each file that has copies to the one folder it counts in. Which
    /// one that is shows only once all are found. Called with the lock held.
    private func placeCopies() {
        var placed: [Copies] = []
        for copies in linkedFiles.values {
            // A file with several names can have a clone too.
            if copies.entry.clones > 1, copies.entry.cloneID != 0 {
                noteCopy(
                    copies.entry, id: copies.entry.cloneID, of: copies.entry.clones,
                    on: copies.device, kind: copies.kind, in: copies.folder, \.clonedFiles
                )
            } else {
                // When all names are here, an edited clone may still share
                // blocks outside. Missing names are counted in scannedContents.
                if copies.found == copies.total { contents.shared += copies.entry.sharedPart }
                placed.append(copies)
            }
        }
        placed += clonedFiles.values

        var touched: [ObjectIdentifier: Folder] = [:]
        for copies in placed {
            let entry = copies.entry
            contents.size += entry.size
            progressNow.bytes += entry.size
            progressNow.files += 1
            copies.folder.node.children.append(SpaceNode(
                name: entry.name, isDirectory: false, kind: copies.kind, size: entry.size,
                modified: entry.modified, added: entry.added, parent: copies.folder.node,
                stamp: FileStamp(entry, device: copies.device)
            ))
            var current: Folder? = copies.folder
            while let folder = current {
                folder.node.size += entry.size
                folder.node.fileCount += 1
                folder.node.copyCount -= 1
                if let modified = entry.modified {
                    folder.node.modified = max(folder.node.modified ?? modified, modified)
                }
                touched[ObjectIdentifier(folder)] = folder
                current = folder.parent
            }
        }
        // A folder with many subfolders need only be searched once.
        var listed = Set<ObjectIdentifier>()
        for folder in touched.values {
            for child in folder.node.children where child.isDirectory { listed.insert(child.id) }
        }
        // The deepest first, as each may be large enough now to be listed in
        // the one above it.
        for folder in touched.values.sorted(by: { $0.path.utf8.count > $1.path.utf8.count }) {
            settle(folder.node, path: folder.path)
            guard let parent = folder.parent?.node else { continue }
            forgetSmall(folder.node)
            if !listed.contains(folder.node.id) { parent.children.append(folder.node) }
        }
    }

    /// What the last scan found, in more detail than the map shows.
    var scannedContents: SpaceContents {
        condition.lock()
        defer { condition.unlock() }
        var contents = contents
        var sharedClones = Set<FileIdentity>()
        for copies in [linkedFiles, clonedFiles] {
            for copy in copies.values where copy.found < copy.total {
                // Both a hard link and a clone can point to the same storage.
                if copy.entry.clones > 1, copy.entry.cloneID != 0,
                   !sharedClones.insert(FileIdentity(device: copy.device, file: copy.entry.cloneID)).inserted { continue }
                contents.shared += copy.entry.size
            }
        }
        return contents
    }

    /// The details of one file, without scanning the folder it is in.
    static func contents(ofFile path: String) -> SpaceContents? {
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) != S_IFDIR else { return nil }
        let capacity = 4096
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
        defer { buffer.deallocate() }
        var request = Self.request(errors: false, own: true)
        guard getattrlist(path, &request, buffer, capacity, UInt32(FSOPT_NOFOLLOW | FSOPT_ATTR_CMN_EXTENDED)) == 0,
              var entry = Self.entry(at: buffer)?.entry, entry.fileID == 0 || entry.fileID == UInt64(info.st_ino) else { return nil }
        // A file with several names may be known by another one.
        entry.name = (path as NSString).lastPathComponent
        if entry.type == VREG.rawValue, entry.size == 0 {
            entry.size = UInt64(max(info.st_blocks, 0)) * 512
            entry.length = UInt64(max(info.st_size, 0))
        }
        var contents = SpaceContents()
        contents.note(entry, in: "")
        contents.add(entry.modified)
        contents.files = 1
        contents.size = entry.size
        contents.shared = entry.links > 1 || (entry.clones > 1 && entry.cloneID != 0) ? entry.size : entry.sharedPart
        contents.hasCloudFiles = entry.flags & UInt32(SF_DATALESS) != 0
        return contents
    }

    private func work() {
        // Listing a folder that is only in iCloud would download it.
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
            while waiting.isEmpty && unfinished > 0 && !canceled { condition.wait() }
            guard !canceled, let folder = waiting.popLast() else {
                condition.unlock()
                return
            }
            progressNow.folder = folder.path
            condition.unlock()
            autoreleasepool { read(folder, into: buffer, capacity: capacity) }
        }
    }

    private func read(_ folder: Folder, into buffer: UnsafeMutableRawPointer, capacity: Int) {
        let node = folder.node
        var subfolders: [Folder] = []
        var files: [SpaceNode] = []
        var bytes: UInt64 = 0
        var fileCount = 0
        var found = SpaceContents()

        let descriptor = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if descriptor < 0 {
            node.isIncomplete = errno != ENOENT
            found.isIncomplete = node.isIncomplete
            if node.isIncomplete { noteUnread(folder.path) }
        } else {
            defer { close(descriptor) }
            var info = stat()
            if fstat(descriptor, &info) == 0, devices.contains(info.st_dev) {
                let isComplete = Self.entries(of: descriptor, buffer: buffer, capacity: capacity, own: readsContents) { entry in
                    found.add(entry.modified)
                    if readsContents { found.note(entry, in: folder.path) }
                    if readsContents, rules.marksSync(entry.name, in: folder.path) { found.hasSyncedFolders = true }
                    if readsContents, node.kind != .apps, let kind = SpaceTrashRules.valuable(entry.name) {
                        found.valuables.insert(kind)
                    }
                    if entry.type == VDIR.rawValue {
                        let path = folder.path == "/" ? "/" + entry.name : folder.path + "/" + entry.name
                        found.folders += 1
                        if readsContents, ShrinkRules.syncService(for: entry.name, atHome: folder.path == SpaceKind.home) != nil {
                            found.hasSyncedFolders = true
                        }
                        if SpaceTrashRules.isLibrary(entry.name) { found.libraries.insert(path) }
                        if node.kind != .apps, entry.name.lowercased().hasSuffix(".app") { found.applications.insert(path) }
                        guard entry.flags & UInt32(SF_DATALESS) == 0 else {
                            found.hasCloudFolders = true
                            node.cloudFolderCount += 1
                            return
                        }
                        guard !skippedPaths.contains(path) else { return }
                        let child = SpaceNode(
                            name: entry.name,
                            isDirectory: true,
                            kind: SpaceKind.of(entry.name, in: folder.path, parentKind: node.kind),
                            added: entry.added,
                            parent: node,
                            stamp: FileStamp(entry, device: info.st_dev)
                        )
                        subfolders.append(Folder(node: child, path: path, parent: folder))
                    } else {
                        found.files += 1
                        guard entry.type == VREG.rawValue else { return }
                        if entry.flags & UInt32(SF_DATALESS) != 0 { found.hasCloudFiles = true }
                        let isLinked = entry.links > 1
                        if isLinked || (entry.clones > 1 && entry.cloneID != 0) {
                            node.copyCount += 1
                            let kind = SpaceKind.of(entry.name, in: folder.path, parentKind: node.kind)
                            condition.lock()
                            noteCopy(
                                entry, id: isLinked ? entry.fileID : entry.cloneID, of: isLinked ? entry.links : entry.clones,
                                on: info.st_dev, kind: kind, in: folder, isLinked ? \.linkedFiles : \.clonedFiles
                            )
                            condition.unlock()
                            return
                        }
                        bytes += entry.size
                        if readsContents { found.shared += entry.sharedPart }
                        fileCount += 1
                        if let modified = entry.modified {
                            node.modified = max(node.modified ?? modified, modified)
                        }
                        if entry.size >= smallestItem || files.count < Self.alwaysKept || folder.parent == nil {
                            files.append(SpaceNode(
                                name: entry.name,
                                isDirectory: false,
                                kind: SpaceKind.of(entry.name, in: folder.path, parentKind: node.kind),
                                size: entry.size,
                                modified: entry.modified,
                                added: entry.added,
                                parent: node,
                                stamp: FileStamp(entry, device: info.st_dev)
                            ))
                        }
                    }
                }
                if !isComplete {
                    node.isIncomplete = true
                    found.isIncomplete = true
                    noteUnread(folder.path)
                }
            } else {
                // Another disk mounted inside this one.
                found.isIncomplete = true
            }
        }

        node.size = bytes
        node.fileCount = fileCount
        node.children = files
        found.size = bytes

        condition.lock()
        contents.add(found)
        progressNow.bytes += bytes
        progressNow.files += fileCount
        folder.pending += subfolders.count
        unfinished += subfolders.count
        waiting.append(contentsOf: subfolders)
        finish(folder)
        condition.broadcast()
        condition.unlock()
    }

    private var unreadNow: [String] = []

    /// Folders that couldn't be read, or only in part.
    var unread: [String] {
        condition.lock()
        defer { condition.unlock() }
        return unreadNow
    }

    private func noteUnread(_ path: String) {
        condition.lock()
        unreadNow.append(path)
        condition.unlock()
    }

    /// Called with the lock held.
    private func noteCopy(
        _ entry: Entry, id: UInt64, of total: UInt32, on device: dev_t, kind: SpaceKind, in folder: Folder,
        _ seen: ReferenceWritableKeyPath<SpaceScanner, [FileIdentity: Copies]>
    ) {
        let identity = FileIdentity(device: device, file: id)
        guard let known = self[keyPath: seen][identity] else {
            self[keyPath: seen][identity] = Copies(total: total, device: device, entry: entry, folder: folder, kind: kind)
            return
        }
        self[keyPath: seen][identity]?.found += 1
        guard (folder.path, entry.name) < (known.folder.path, known.entry.name) else { return }
        self[keyPath: seen][identity]?.entry = entry
        self[keyPath: seen][identity]?.folder = folder
        self[keyPath: seen][identity]?.kind = kind
    }

    /// Adds a folder whose subfolders are all done to its parent, and so on
    /// up. Called with the lock held.
    private func finish(_ folder: Folder) {
        var current: Folder? = folder
        while let folder = current {
            folder.pending -= 1
            guard folder.pending == 0 else { return }
            unfinished -= 1
            settle(folder.node, path: folder.path)
            if let parent = folder.parent?.node {
                parent.size += folder.node.size
                parent.fileCount += folder.node.fileCount
                parent.copyCount += folder.node.copyCount
                parent.cloudFolderCount += folder.node.cloudFolderCount
                parent.isIncomplete = parent.isIncomplete || folder.node.isIncomplete
                if let modified = folder.node.modified {
                    parent.modified = max(parent.modified ?? modified, modified)
                }
                forgetSmall(folder.node)
                parent.children.append(folder.node)
            }
            current = folder.parent
        }
    }

    /// A small folder is shown, but what is in it isn't kept.
    private func forgetSmall(_ node: SpaceNode) {
        guard node.size < smallestItem else { return }
        node.children = []
        node.smallerSize = node.size
        node.smallerCount = node.fileCount
    }

    private func settle(_ node: SpaceNode, path: String) {
        node.children.sort { $0.size > $1.size }
        var kept = node.children.count
        while kept > Self.alwaysKept, node.children[kept - 1].size < smallestItem { kept -= 1 }
        while kept > 0, node.children[kept - 1].size == 0 { kept -= 1 }
        node.children.removeLast(node.children.count - kept)
        node.smallerSize = node.size - min(node.children.reduce(0) { $0 + $1.size }, node.size)
        node.smallerCount = max(node.fileCount - node.children.reduce(0) { $0 + $1.fileCount }, 0)

        if SpaceKind.isMixed(path) {
            var sizes: [SpaceKind: UInt64] = [:]
            for child in node.children { sizes[child.kind, default: 0] += child.size }
            if let largest = sizes.max(by: { $0.value < $1.value }) { node.kind = largest.key }
        }
    }

    /// Calls `body` for each item in the open folder. Returns false when
    /// some of it could not be read.
    static func entries(
        of descriptor: Int32,
        buffer: UnsafeMutableRawPointer,
        capacity: Int,
        own: Bool = false,
        body: (Entry) -> Void
    ) -> Bool {
        var request = request(errors: true, own: own)
        let options = UInt64(FSOPT_ATTR_CMN_EXTENDED)

        var isComplete = true
        while true {
            let count = getattrlistbulk(descriptor, &request, buffer, capacity, options)
            if count == 0 { return isComplete }
            if count < 0 {
                if errno == EINTR { continue }
                return false
            }
            var start = UnsafeRawPointer(buffer)
            for _ in 0..<count {
                let length = Int(start.loadUnaligned(as: UInt32.self))
                defer { start += length }
                guard let found = entry(at: start) else {
                    isComplete = false
                    continue
                }
                var entry = found.entry
                guard !entry.name.isEmpty else { continue }
                // Disks such as FAT32 leave out the size.
                var info = stat()
                if entry.type == VREG.rawValue, !found.hasSize,
                   fstatat(descriptor, entry.name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                    entry.size = UInt64(max(info.st_blocks, 0)) * 512
                    entry.length = UInt64(max(info.st_size, 0))
                    if entry.fileID == 0 { entry.fileID = UInt64(info.st_ino) }
                }
                body(entry)
            }
        }
    }

    private static let returnedBit = attrgroup_t(bitPattern: Int32(truncatingIfNeeded: ATTR_CMN_RETURNED_ATTRS))
    private static let errorBit = attrgroup_t(ATTR_CMN_ERROR)
    private static let nameBit = attrgroup_t(ATTR_CMN_NAME)
    private static let typeBit = attrgroup_t(ATTR_CMN_OBJTYPE)
    private static let modifiedBit = attrgroup_t(ATTR_CMN_MODTIME)
    private static let changedBit = attrgroup_t(ATTR_CMN_CHGTIME)
    private static let flagsBit = attrgroup_t(ATTR_CMN_FLAGS)
    private static let fileIDBit = attrgroup_t(ATTR_CMN_FILEID)
    private static let addedBit = attrgroup_t(ATTR_CMN_ADDEDTIME)
    private static let linksBit = attrgroup_t(ATTR_FILE_LINKCOUNT)
    private static let sizeBit = attrgroup_t(ATTR_FILE_ALLOCSIZE)
    private static let lengthBit = attrgroup_t(ATTR_FILE_DATALENGTH)
    private static let ownBit = attrgroup_t(ATTR_CMNEXT_PRIVATESIZE)
    private static let cloneIDBit = attrgroup_t(ATTR_CMNEXT_CLONEID)
    private static let clonesBit = attrgroup_t(ATTR_CMNEXT_CLONE_REFCNT)

    /// - Parameter errors: Whether each item can carry its own error, as
    ///   when a whole folder is read at once.
    /// - Parameter own: Also the storage only each file uses.
    private static func request(errors: Bool, own: Bool = false) -> attrlist {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = returnedBit | nameBit | typeBit | modifiedBit | changedBit | flagsBit | fileIDBit | addedBit
        if errors { request.commonattr |= errorBit }
        request.fileattr = linksBit | sizeBit | lengthBit
        request.forkattr = cloneIDBit | clonesBit
        if own { request.forkattr |= ownBit }
        return request
    }

    /// Nil for an item macOS couldn't read.
    private static func entry(at start: UnsafeRawPointer) -> (entry: Entry, hasSize: Bool)? {
        var field = start + MemoryLayout<UInt32>.size
        func next<T>(_ type: T.Type) -> T {
            defer { field += MemoryLayout<T>.size }
            return field.loadUnaligned(as: type)
        }

        // Fields come in the order of their bits, except the error, which
        // comes first. Missing ones take no room.
        let returned = next(attribute_set_t.self)
        if returned.commonattr & errorBit != 0, next(UInt32.self) != 0 { return nil }
        var entry = Entry()
        if returned.commonattr & nameBit != 0 {
            let reference = field
            let offset = Int(next(attrreference_t.self).attr_dataoffset)
            entry.name = String(cString: (reference + offset).assumingMemoryBound(to: CChar.self))
        }
        if returned.commonattr & typeBit != 0 { entry.type = next(UInt32.self) }
        for bit in [modifiedBit, changedBit] where returned.commonattr & bit != 0 {
            let time = next(timespec.self)
            if bit == modifiedBit { entry.modified = Date(timeIntervalSince1970: TimeInterval(time.tv_sec)) }
            entry.version += [time.tv_sec, time.tv_nsec]
        }
        if returned.commonattr & flagsBit != 0 { entry.flags = next(UInt32.self) }
        if returned.commonattr & fileIDBit != 0 { entry.fileID = next(UInt64.self) }
        if returned.commonattr & addedBit != 0 {
            let time = next(timespec.self)
            entry.added = time.tv_sec > 0 ? Date(timeIntervalSince1970: TimeInterval(time.tv_sec)) : nil
        }
        if returned.fileattr & linksBit != 0 { entry.links = next(UInt32.self) }
        if returned.fileattr & sizeBit != 0 { entry.size = UInt64(max(next(off_t.self), 0)) }
        if returned.fileattr & lengthBit != 0 { entry.length = UInt64(max(next(off_t.self), 0)) }
        if returned.forkattr & ownBit != 0 { entry.own = UInt64(max(next(off_t.self), 0)) }
        if returned.forkattr & cloneIDBit != 0 { entry.cloneID = next(UInt64.self) }
        if returned.forkattr & clonesBit != 0 { entry.clones = next(UInt32.self) }
        return (entry, returned.fileattr & sizeBit != 0)
    }
}

/// Everything in an item, read just before it moves to the Trash. Two
/// readings are equal only if nothing was added, removed, or changed.
struct SpaceContents: Equatable {
    var fileID: UInt64 = 0
    /// Every file, also ones that share their storage with another.
    var files = 0
    var folders = 0
    var size: UInt64 = 0
    /// Storage that files elsewhere also use, so removing this won't free it.
    var shared: UInt64 = 0
    var newest: Date?
    var applications: Set<String> = []
    var libraries: Set<String> = []
    /// What else in it is worth keeping, such as "a virtual machine".
    var valuables: Set<String> = []
    /// Folders not on this Mac, so what is in them is unknown.
    var hasCloudFolders = false
    var hasCloudFiles = false
    var isInCloud = false
    var isSynced = false
    /// A folder in it has what sync services leave in the ones they sync.
    var hasSyncedFolders = false
    var isIncomplete = false
    /// Every item's name, place, size and dates, in any order. It says only
    /// whether something is different, and only while Archify runs.
    private var evidence: UInt64 = 0

    var freed: UInt64 { size - min(shared, size) }

    mutating func note(_ entry: SpaceScanner.Entry, in folder: String) {
        var hasher = Hasher()
        hasher.combine(folder)
        hasher.combine(entry.name)
        hasher.combine(entry.type)
        hasher.combine(entry.fileID)
        hasher.combine(entry.length)
        hasher.combine(entry.version)
        evidence &+= UInt64(bitPattern: Int64(hasher.finalize()))
    }

    /// Nil when nothing is at `path`. Blocks while it reads.
    static func read(_ path: String) -> SpaceContents? {
        var markers: [String: Bool] = [:]
        return read(path, markers: &markers)
    }

    static func read(_ path: String, markers: inout [String: Bool]) -> SpaceContents? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        var contents: SpaceContents?
        if (info.st_mode & S_IFMT) == S_IFDIR {
            let scanner = SpaceScanner(readsContents: true)
            if scanner.scan(path) != nil { contents = scanner.scannedContents }
        } else {
            contents = SpaceScanner.contents(ofFile: path)
        }
        contents?.fileID = UInt64(info.st_ino)
        contents?.isInCloud = FileManager.default.isUbiquitousItem(at: URL(fileURLWithPath: path))
        contents?.isSynced = ShrinkRules().isInSyncedFolder(path, markers: &markers)
        contents?.add(Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)))
        return contents
    }

    mutating func add(_ date: Date?) {
        if let date { newest = max(newest ?? date, date) }
    }

    mutating func add(_ other: SpaceContents) {
        files += other.files
        folders += other.folders
        size += other.size
        shared += other.shared
        evidence &+= other.evidence
        add(other.newest)
        applications.formUnion(other.applications)
        libraries.formUnion(other.libraries)
        valuables.formUnion(other.valuables)
        hasCloudFolders = hasCloudFolders || other.hasCloudFolders
        hasCloudFiles = hasCloudFiles || other.hasCloudFiles
        hasSyncedFolders = hasSyncedFolders || other.hasSyncedFolders
        isIncomplete = isIncomplete || other.isIncomplete
    }
}

/// When someone last opened a file, as Finder shows it. The file system's
/// own access date also changes when a backup or a search reads the file,
/// so it says little about use.
enum LastOpened {
    static func date(of path: String) -> Date? {
        guard let item = MDItemCreate(nil, path as CFString) else { return nil }
        guard let opened = MDItemCopyAttribute(item, kMDItemLastUsedDate) as? Date else { return nil }
        // For a file Spotlight hasn't indexed, macOS answers with the date
        // it was changed. That isn't a record of anyone opening it.
        if MDItemCopyAttribute(item, "kMDItemUseCount" as CFString) == nil,
           let changed = MDItemCopyAttribute(item, kMDItemContentModificationDate) as? Date,
           abs(opened.timeIntervalSince(changed)) < 1 {
            return nil
        }
        return opened
    }
}

/// A big file of the user's own that has been left alone for a while.
struct ForgottenFile: Identifiable {
    let node: SpaceNode
    let path: String
    let lastOpened: Date?
    /// The latest of when it was opened, changed, or added.
    let lastTouched: Date?

    var id: ObjectIdentifier { node.id }

    static let smallestSize: UInt64 = 50_000_000

    struct Candidate {
        let node: SpaceNode
        let path: String
        let modified: Date?
    }

    /// The files to look up, largest first. Only files Archify may move to
    /// the Trash, with a package, such as a project bundle, as the one file
    /// it looks like in Finder. Reads the map, so nothing may change it
    /// meanwhile.
    static func candidates(in root: SpaceNode) -> [Candidate] {
        var found: [Candidate] = []
        func visit(_ node: SpaceNode, path: String) {
            for child in node.children {
                guard child.size >= smallestSize else { break }
                let childPath = path == "/" ? "/" + child.name : path + "/" + child.name
                if child.isDirectory, !SpaceTrashRules.isPackage(childPath) {
                    if !child.name.hasPrefix(".") { visit(child, path: childPath) }
                } else if SpaceTrashRules.refusal(path: childPath, kind: child.kind) == nil {
                    found.append(Candidate(node: child, path: childPath, modified: child.modified))
                }
            }
        }
        visit(root, path: root.path)
        return found.sorted { $0.node.size > $1.node.size }
    }

    /// Asks Spotlight about each file, which can take a while. Uses nothing
    /// that changes when items leave the map.
    static func find(
        _ candidates: [Candidate],
        lastOpened: (String) -> Date? = LastOpened.date
    ) -> [ForgottenFile] {
        candidates.map { candidate in
            let opened = lastOpened(candidate.path)
            return ForgottenFile(
                node: candidate.node,
                path: candidate.path,
                lastOpened: opened,
                lastTouched: [opened, candidate.modified, candidate.node.added].compactMap { $0 }.max()
            )
        }
    }

    /// Files with no dates at all are left out, as nothing says they are old.
    func isUntouched(since date: Date) -> Bool {
        lastTouched.map { $0 < date } ?? false
    }
}

/// What the map may move to the Trash: files and folders of the user's own,
/// never parts of apps, their data, or macOS.
enum SpaceTrashRules {
    private static let standardFolders = Set(ImportantFolders.standardNames)
    /// Folders and files that hold a lot of someone's work in one item.
    private static let valuables: [String: String] = [
        "pvm": "a virtual machine", "vmwarevm": "a virtual machine", "utm": "a virtual machine", "vbox": "a virtual machine",
        "imovielibrary": "an iMovie library", "fcpbundle": "a Final Cut Pro library", "theater": "an iMovie library",
        "lrcat": "a Lightroom catalog", "lrlibrary": "a Lightroom library",
        "sparsebundle": "a disk image, which may be a backup", "backupbundle": "a Time Machine backup",
        "kdbx": "a password database", "git": "a code project, which may have changes that are nowhere else"
    ]
    private static let toolFolders: Set<String> = [
        "anaconda3", "bin", "flutter", "go", "google-cloud-sdk", "homebrew", "mambaforge", "miniconda3", "miniforge3", "opt"
    ]
    private static let machineFolders: Set<String> = ["parallels", "virtual machines.localized", "virtualbox vms"]
    private static let libraries: Set<String> = [
        "photoslibrary", "photolibrary", "aplibrary", "musiclibrary", "tvlibrary"
    ]

    /// Why the item stays, or nil when it may be moved.
    static func refusal(
        path: String,
        kind: SpaceKind,
        home: String = SpaceKind.home,
        isPackage: (String) -> Bool = SpaceTrashRules.isPackage
    ) -> String? {
        switch kind {
        case .yours: break
        case .apps: return "To remove an app and the data it stores, use Applications."
        case .appData: return "An app or tool may still use this. Cleanup lists what is safe to remove."
        case .system: return "This may be part of macOS."
        }

        let base: String
        if path.hasPrefix(home + "/") {
            base = home
        } else if path.hasPrefix("/Users/Shared/") {
            base = "/Users/Shared"
        } else if path.hasPrefix("/Volumes/"), path.split(separator: "/").count > 2 {
            base = "/" + path.split(separator: "/").prefix(2).joined(separator: "/")
        } else {
            return "Not in your home folder or on another disk."
        }

        let parts = path.dropFirst(base.count + 1).split(separator: "/").map(String.init)
        // The path in someone's home folder, on this disk or another.
        var homeParts: [String]? = base == home ? parts : nil
        if base.hasPrefix("/Volumes/"), parts[0] == "Users" {
            guard parts.count > 2 else { return "This is a home folder. Open it to choose something inside." }
            homeParts = Array(parts.dropFirst(2))
        }
        if let homeParts {
            if homeParts.count == 1, standardFolders.contains(homeParts[0])
                || ImportantFolders.current.contains(path) {
                return "macOS needs this folder, so it can't go to the Trash. Open it to choose something inside."
            }
            switch homeParts.prefix(2).joined(separator: "/") {
            case "Music/Music", "Music/iTunes": return "Music keeps its library here. Remove items in Music instead."
            case "Movies/TV": return "TV keeps its library here. Remove items in TV instead."
            default: break
            }
        }
        if parts.contains(where: { $0.hasPrefix(".") }) {
            return "Hidden files usually belong to an app or tool."
        }
        if isLibrary(path) {
            return "This library holds your photos or media. Remove items in its app instead."
        }
        var folder = base
        for part in parts.dropLast() {
            folder += "/" + part
            if isPackage(folder) { return "Part of \(part). Removing it could break it." }
        }
        return nil
    }

    static func isPackage(_ path: String) -> Bool {
        !URL(fileURLWithPath: path).pathExtension.isEmpty && NSWorkspace.shared.isFilePackage(atPath: path)
    }

    static func isLibrary(_ path: String) -> Bool {
        libraries.contains((path as NSString).pathExtension.lowercased())
    }

    /// Why a folder stays because of what is in it, or nil.
    static func refusal(for contents: SpaceContents, ownApplication: String? = TrashPolicy.realPath(Bundle.main.bundlePath)) -> String? {
        if contents.hasCloudFolders {
            return "Some of it is only in iCloud or another cloud service, so Archify can't list it. Remove it in Finder instead."
        }
        if contents.isIncomplete {
            return "Archify can't read everything in it, so it can't show what would be removed. Remove it in Finder instead."
        }
        if let library = contents.libraries.min() {
            return "It holds “\((library as NSString).lastPathComponent)”, with your photos or media. Remove items in its app instead."
        }
        if let ownApplication, contents.applications.contains(ownApplication) { return "Archify is in it." }
        return nil
    }

    /// What kind of valuable item `name` is, such as "a virtual machine".
    static func valuable(_ name: String) -> String? {
        name == ".git" ? valuables["git"] : valuables[(name as NSString).pathExtension.lowercased()]
    }

    /// Why someone should think twice about an item they may move. Archify
    /// asks again and gives these reasons.
    static func warning(
        path: String,
        isDirectory: Bool,
        contents: SpaceContents,
        isInCloud: Bool = false,
        isSynced: Bool = false,
        home: String = SpaceKind.home
    ) -> String? {
        var reasons: [String] = []
        let name = (path as NSString).lastPathComponent
        var saysItSyncs = false
        if isInCloud {
            reasons.append("It is in iCloud Drive, so it is also removed from your other devices.")
            saysItSyncs = true
        }
        let atHome = path.hasPrefix(home + "/")
        let parts = path.dropFirst(atHome ? home.count + 1 : 0).split(separator: "/").map(String.init)
        for (index, name) in parts.enumerated() {
            guard let service = ShrinkRules.syncService(for: name, atHome: atHome && index == 0) else { continue }
            reasons.append("This may sync with \(service). It could also be removed from the cloud, your other devices, and people you share it with.")
            saysItSyncs = true
            break
        }
        if atHome {
            if toolFolders.contains(parts[0].lowercased()) {
                reasons.append("Command-line tools are often installed here and would stop working.")
            }
            if parts.count == 1, machineFolders.contains(name.lowercased()) {
                reasons.append("Virtual machines are kept here, with everything stored in them.")
            }
        } else if isDirectory, path.hasPrefix("/Users/Shared/"), path.split(separator: "/").count == 3 {
            reasons.append("Apps keep files for everyone who uses this Mac here, and may stop working without them.")
        }
        if !saysItSyncs, isSynced || contents.hasSyncedFolders {
            reasons.append("\(isSynced ? "A" : "Part of it is in a folder that a") sync service\(isSynced ? " keeps this folder" : " keeps") the same on your devices, so it may also be removed from the others.")
        } else if !saysItSyncs, contents.hasCloudFiles {
            reasons.append("Some files are only in the cloud, so they may also be removed from your other devices.")
        }
        if let kind = valuable(name) {
            reasons.append("It is \(kind).")
        } else if !contents.valuables.isEmpty {
            reasons.append("It holds \(contents.valuables.sorted().joined(separator: ", and ")).")
        }
        if let app = contents.applications.min() {
            let name = ((app as NSString).lastPathComponent as NSString).deletingPathExtension
            reasons.append(contents.applications.count == 1
                ? "It holds the app \(name)."
                : "It holds \(contents.applications.count) apps, such as \(name).")
        }
        return reasons.isEmpty ? nil : reasons.joined(separator: " ")
    }

    /// What to know before moving it, or nil.
    static func note(for contents: SpaceContents, format: (UInt64) -> String) -> String? {
        guard contents.shared > 0 else { return nil }
        let freed = contents.freed > 0 ? "only \(format(contents.freed))" : "no space"
        return "Copies share some of this storage, so this may free \(freed)."
    }
}

/// Packs a folder's items into an area as circles whose areas match their
/// sizes, the largest in the middle.
enum BubbleLayout {
    struct Bubble: Identifiable {
        let id: Int
        /// Nil for the bubble that stands for all the smaller items.
        let node: SpaceNode?
        let size: UInt64
        /// Files in the bubble when it stands for the smaller items.
        let count: Int
        let center: CGPoint
        let radius: CGFloat

        func contains(_ point: CGPoint) -> Bool {
            hypot(point.x - center.x, point.y - center.y) <= radius
        }
    }

    /// Smaller bubbles would be hard to click.
    static let smallestRadius: CGFloat = 15
    static let mostBubbles = 40

    static func bubbles(for folder: SpaceNode, in area: CGSize, at origin: CGPoint = .zero) -> [Bubble] {
        guard folder.size > 0, area.width > 0, area.height > 0 else { return [] }
        var shown = folder.children.prefix(mostBubbles).filter { $0.size > 0 }
        while true {
            let shownSize = shown.reduce(0) { $0 + $1.size }
            let rest = folder.size - min(shownSize, folder.size)
            var items: [(node: SpaceNode?, size: UInt64)] = shown.map { ($0, $0.size) }
            if rest > 0 { items.append((nil, rest)) }
            items.sort { $0.size > $1.size }
            var circles = circles(for: items.map { Double($0.size) }, in: area)
            // Too small to see, so only the list has them.
            if let index = items.firstIndex(where: { $0.node == nil }), items.count > 1, circles[index].radius < smallestRadius {
                items.remove(at: index)
                circles = Self.circles(for: items.map { Double($0.size) }, in: area)
            }
            let fitting = zip(items, circles).filter { $0.node != nil && $1.radius >= smallestRadius }.count
            if fitting < shown.count, items.count > 1 {
                shown.removeLast(shown.count - fitting)
                continue
            }
            let shownFiles = shown.reduce(0) { $0 + $1.fileCount }
            return zip(items, circles).enumerated().map { index, pair in
                Bubble(
                    id: index,
                    node: pair.0.node,
                    size: pair.0.size,
                    count: pair.0.node == nil ? max(folder.fileCount - shownFiles, 0) : 0,
                    center: CGPoint(x: origin.x + pair.1.center.x, y: origin.y + pair.1.center.y),
                    radius: pair.1.radius
                )
            }
        }
    }

    /// Circles for sizes that go from large to small, as large as fit.
    static func circles(for sizes: [Double], in area: CGSize) -> [(center: CGPoint, radius: CGFloat)] {
        guard let largest = sizes.first, largest > 0 else { return [] }
        let radii = sizes.map { (max($0, 0) / largest).squareRoot() }
        let gap = 0.03
        var best: (scale: Double, centers: [CGPoint], bounds: CGRect)?
        // Which start fills the area best depends on the sizes.
        for turn in stride(from: 0.0, to: .pi, by: .pi / 8) {
            let centers = pack(radii.map { $0 + gap }, turn: turn, shape: area.width / area.height)
            let bounds = zip(centers, radii).reduce(CGRect.null) {
                $0.union(CGRect(x: $1.0.x - $1.1, y: $1.0.y - $1.1, width: $1.1 * 2, height: $1.1 * 2))
            }
            let scale: Double = min(area.width / bounds.width, area.height / bounds.height)
            if scale > best?.scale ?? 0 { best = (scale, centers, bounds) }
        }
        guard let best else { return [] }
        return zip(best.centers, radii).map { center, radius in
            (
                CGPoint(
                    x: area.width / 2 + (center.x - best.bounds.midX) * best.scale,
                    y: area.height / 2 + (center.y - best.bounds.midY) * best.scale
                ),
                radius * best.scale
            )
        }
    }

    /// Puts each circle against two others, where the whole grows the least.
    /// `turn` is the direction from the first circle to the second, and
    /// `shape` is the width of the area for a height of 1.
    private static func pack(_ radii: [Double], turn: Double, shape: Double) -> [CGPoint] {
        var centers: [CGPoint] = []
        var left = -radii[0], right = radii[0], top = -radii[0], bottom = radii[0]
        for (index, radius) in radii.enumerated() {
            if index == 0 {
                centers.append(.zero)
                continue
            }
            if index == 1 {
                let distance = radii[0] + radius
                let center = CGPoint(x: distance * cos(turn), y: distance * sin(turn))
                centers.append(center)
                left = min(left, center.x - radius)
                right = max(right, center.x + radius)
                top = min(top, center.y - radius)
                bottom = max(bottom, center.y + radius)
                continue
            }
            let middleX = (left + right) / 2, middleY = (top + bottom) / 2
            var least = Double.infinity
            var place = CGPoint.zero
            for first in 0..<(index - 1) {
                for second in (first + 1)..<index {
                    let a = centers[first], b = centers[second]
                    let toA = radii[first] + radius, toB = radii[second] + radius
                    let dx = b.x - a.x, dy = b.y - a.y
                    let between = (dx * dx + dy * dy).squareRoot()
                    guard between > 0, between <= toA + toB else { continue }
                    let along = (toA * toA - toB * toB + between * between) / (2 * between)
                    let away = max(toA * toA - along * along, 0).squareRoot()
                    for side in [away, -away] {
                        let x = a.x + (dx * along - dy * side) / between
                        let y = a.y + (dy * along + dx * side) / between
                        let width = max(right, x + radius) - min(left, x - radius)
                        let height = max(bottom, y + radius) - min(top, y - radius)
                        let away = hypot((x - middleX) / shape, y - middleY)
                        let cost = max(width / shape, height) + away * 0.02
                        guard cost < least else { continue }
                        let isFree = (0..<index).allSatisfy { other in
                            let ox = x - centers[other].x, oy = y - centers[other].y
                            let apart = radii[other] + radius - 1e-7
                            return ox * ox + oy * oy >= apart * apart
                        }
                        if isFree {
                            least = cost
                            place = CGPoint(x: x, y: y)
                        }
                    }
                }
            }
            centers.append(place)
            left = min(left, place.x - radius)
            right = max(right, place.x + radius)
            top = min(top, place.y - radius)
            bottom = max(bottom, place.y + radius)
        }
        return centers
    }

    static func hit(_ point: CGPoint, in bubbles: [Bubble]) -> Bubble? {
        bubbles.first { $0.contains(point) }
    }
}

extension FileStamp {
    /// Nil when the disk didn't say when the file was changed.
    init?(_ entry: SpaceScanner.Entry, device: dev_t) {
        guard entry.version.count >= 2 else { return nil }
        self.init(
            device: device, file: entry.fileID, length: Int64(entry.length),
            modifiedSeconds: entry.version[0], modifiedNanoseconds: entry.version[1]
        )
    }
}
