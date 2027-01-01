//
//  Duplicates.swift
//  archify
//

import CryptoKit
import Foundation

/// Files with the same contents, each stored on its own. Merging lets them
/// share one copy's storage: every file stays where it is, and changing one
/// leaves the others as they are.
struct DuplicateGroup: Identifiable, Equatable {
    struct File: Equatable {
        let path: String
        let stamp: FileStamp
        /// What only this file uses.
        let own: UInt64
    }

    /// Stays the same when the source goes to the Trash and others remain.
    let id: String
    /// The file whose storage the others will share.
    let source: File
    /// The others, which can free space.
    let copies: [File]

    init(source: File, copies: [File], id: String? = nil) {
        self.id = id ?? source.path
        self.source = source
        self.copies = copies
    }

    var name: String { (source.path as NSString).lastPathComponent }
    var files: [File] { [source] + copies }
    var length: UInt64 { UInt64(source.stamp.length) }
    var savings: UInt64 { copies.reduce(0) { $0 + $1.own } }

    /// The group without files that moved away, led by `kept`. Nil when only
    /// that one is left.
    func removing(_ moved: Set<String>, keeping kept: File) -> DuplicateGroup? {
        let left = files.filter { $0.path != kept.path && !moved.contains($0.path) }
        return left.isEmpty ? nil : DuplicateGroup(source: kept, copies: left, id: id)
    }

    /// The group without files that moved or changed since the scan.
    func without(_ changed: Set<String>) -> DuplicateGroup? {
        files.first { !changed.contains($0.path) }.flatMap { removing(changed, keeping: $0) }
    }

    /// Files that aren't what was scanned anymore.
    static func changedFiles(in groups: [DuplicateGroup]) -> Set<String> {
        Set(groups.flatMap(\.files).filter { FileStamp(path: $0.path) != $0.stamp }.map(\.path))
    }
}

/// Keeps one file of a group while the others go to the Trash. Right before
/// each one moves, it has to be the same as the kept file, byte by byte, and
/// that file has to be where it was. Used by one thread at a time.
final class KeepOnlyOne {
    let kept: DuplicateGroup.File
    let others: [DuplicateGroup.File]
    var reviewedWarnings: [String: String] = [:]

    static let keptChangedMessage = "The file you keep changed or can't be read now, so this one was left alone. Scan again to see them as they are now."

    init?(_ group: DuplicateGroup, keeping path: String) {
        guard let kept = group.files.first(where: { $0.path == path }) else { return nil }
        self.kept = kept
        others = group.files.filter { $0.path != path }
    }

    /// A move can take long enough for a different app to remove the keeper.
    var stillKept: Bool {
        let descriptor = open(kept.path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        return Self.stamp(descriptor) == kept.stamp
    }

    /// Why the file stays after all, or nil. Reads both files once.
    func reasonToStay(_ path: String) -> String? {
        guard let other = others.first(where: { $0.path == path }) else { return ReviewedItem.changedMessage }
        let first = open(kept.path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard first >= 0 else { return Self.keptChangedMessage }
        defer { close(first) }
        guard Self.stamp(first) == kept.stamp else { return Self.keptChangedMessage }
        let second = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard second >= 0 else { return "Archify can't read it now, so it was left alone." }
        defer { close(second) }
        guard Self.stamp(second) == other.stamp else { return ReviewedItem.changedMessage }
        // Two names of one file, not two files.
        guard other.stamp.file != kept.stamp.file || other.stamp.device != kept.stamp.device else {
            return "It is the file you keep, under another name."
        }
        // The data fork alone cannot tell us whether a Mac document is a duplicate.
        for descriptor in [first, second] {
            let size = fgetxattr(descriptor, "com.apple.ResourceFork", nil, 0, 0, 0)
            guard size == 0 || (size < 0 && errno == ENOATTR) else {
                return "Archify couldn't rule out extra data in a resource fork, so it kept both files."
            }
        }
        guard FileSwap.haveSameContents(first, second, length: off_t(kept.stamp.length)) else {
            return "It isn't the same as the file you keep, or can't be read now, so it was left alone."
        }
        let openFiles = OpenFiles()
        guard !openFiles.contains(kept.stamp), !openFiles.contains(other.stamp) else {
            return "Another app has one of these files open. Close it and try again."
        }
        var projects: [String: Bool] = [:]
        guard let contents = SpaceContents.read(path),
              Self.warning(for: path, contents: contents, projects: &projects) == reviewedWarnings[path] else {
            return ReviewedItem.changedMessage
        }
        // Reading takes a while for a large file.
        guard FileStamp(path: kept.path) == kept.stamp else { return Self.keptChangedMessage }
        return FileStamp(path: path) == other.stamp ? nil : ReviewedItem.changedMessage
    }

    private static func stamp(_ descriptor: Int32) -> FileStamp? {
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
        return FileStamp(info)
    }

    /// What shows that a folder is a project or website, whose files are
    /// used from the place they are in.
    private static let projectFiles = [
        ".git", "package.json", "Package.swift", "Cargo.toml", "go.mod", "pyproject.toml", "requirements.txt", "Gemfile",
        "composer.json", "pom.xml", "build.gradle", "build.gradle.kts", "CMakeLists.txt", "Makefile", "index.html"
    ]

    /// The outermost project folder the file is in, or nil. The home folder
    /// and the top of a disk can hold such files without being a project.
    ///
    /// - Parameter known: Answers for folders already looked at.
    static func project(of path: String, home: String = SpaceKind.home, known: inout [String: Bool]) -> String? {
        var found: String?
        var folder = (path as NSString).deletingLastPathComponent
        while folder.count > 1, folder != home, folder != "/Users/Shared", !["/Volumes", "/Users"].contains((folder as NSString).deletingLastPathComponent) {
            let isProject = known[folder] ?? projectFiles.contains { name in
                var info = stat()
                return lstat(folder + "/" + name, &info) == 0
            }
            known[folder] = isProject
            if isProject { found = folder }
            folder = (folder as NSString).deletingLastPathComponent
        }
        return found
    }

    static func warning(for path: String, contents: SpaceContents, projects: inout [String: Bool]) -> String? {
        let reasons = [
            project(of: path, home: ArchifySupport.home, known: &projects).map(projectWarning),
            SpaceTrashRules.warning(path: path, isDirectory: false, contents: contents,
                                    isInCloud: contents.isInCloud, isSynced: contents.isSynced)
        ].compactMap { $0 }
        return reasons.isEmpty ? nil : reasons.joined(separator: " ")
    }

    static func projectWarning(_ folder: String) -> String {
        "It is in the project or website “\((folder as NSString).lastPathComponent)”, which may stop working without it."
    }
}

struct DuplicateScanner {
    enum Step: Equatable {
        case listing(files: Int)
        /// Reading files that have the same size.
        case comparing(done: UInt64, total: UInt64)
    }

    /// Smaller files take long to compare and free little.
    static let smallestFile: UInt64 = 1_000_000

    var smallestFile = DuplicateScanner.smallestFile
    let rules: ShrinkRules
    var cores = min(max(ProcessInfo.processInfo.activeProcessorCount / 2, 1), 4)

    private struct Candidate {
        let path: String
        let device: dev_t
        let length: UInt64
        /// Files with the same number already share all their storage.
        let clone: UInt64
    }

    /// Largest savings first. Nil when canceled. Blocks until done.
    ///
    /// - Parameter unread: Gets the folders that couldn't be read.
    func groups(
        in roots: [String], control: RunControl, unread: ([String]) -> Void = { _ in }, progress: @escaping (Step) -> Void = { _ in }
    ) -> [DuplicateGroup]? {
        let lock = NSLock()
        var listed = 0
        var candidates: [Candidate] = []
        let skipped = UInt32(UF_COMPRESSED) | UInt32(UF_IMMUTABLE) | UInt32(SF_IMMUTABLE)
        let missed = FileWalk.run(roots, opens: rules.opens, marksSync: rules.marksSync, isCanceled: { !control.checkpoint() }) { folder, entry, device in
            lock.lock()
            defer { lock.unlock() }
            listed += 1
            if listed % 5000 == 0 { progress(.listing(files: listed)) }
            guard entry.length >= smallestFile, entry.links == 1, entry.flags & skipped == 0 else { return }
            candidates.append(Candidate(path: folder + "/" + entry.name, device: device, length: entry.length, clone: entry.cloneID))
        }
        guard !control.isCanceled else { return nil }
        unread(missed)

        struct Size: Hashable {
            let device: dev_t
            let length: UInt64
        }
        // Only files of the same size can be the same. Those that already
        // share their storage are read once.
        var toRead: [[Candidate]] = []
        for (_, sameSize) in Dictionary(grouping: candidates, by: { Size(device: $0.device, length: $0.length) }) where sameSize.count > 1 {
            var families: [[Candidate]] = sameSize.filter { $0.clone == 0 }.map { [$0] }
            families += Dictionary(grouping: sameSize.filter { $0.clone != 0 }, by: \.clone).values
            if families.count > 1 { toRead += families }
        }

        // The start, middle, and end tell most files apart at once.
        let sampled = hashed(toRead, control: control, by: Self.sample)
        guard !control.isCanceled else { return nil }
        let alike = Dictionary(grouping: sampled, by: \.hash).values.filter { $0.count > 1 }.flatMap { $0.map(\.family) }
        let total = alike.reduce(0) { $0 + $1[0].length }
        var done: UInt64 = 0
        progress(.comparing(done: 0, total: total))
        let read = hashed(alike, control: control) { path in
            let hash = Self.hash(path, isCanceled: { !control.checkpoint() })
            lock.lock()
            done += FileStamp(path: path).map { UInt64($0.length) } ?? 0
            progress(.comparing(done: min(done, total), total: total))
            lock.unlock()
            return hash
        }
        guard !control.isCanceled else { return nil }
        return Dictionary(grouping: read, by: \.hash).values
            .compactMap { Self.group($0.map(\.family)) }
            .sorted { ($0.savings, $1.id) > ($1.savings, $0.id) }
    }

    private func hashed(
        _ families: [[Candidate]],
        control: RunControl,
        by hash: @escaping (String) -> Data?
    ) -> [(family: [Candidate], hash: Data)] {
        let lock = NSLock()
        var result: [(family: [Candidate], hash: Data)] = []
        FileWalk.each(families, cores: cores, control: control) { family in
            guard let hash = hash(family[0].path) else { return }
            // Never compares files of different sizes or disks.
            var key = Data()
            withUnsafeBytes(of: family[0].length) { key.append(contentsOf: $0) }
            withUnsafeBytes(of: family[0].device) { key.append(contentsOf: $0) }
            lock.lock()
            result.append((family, key + hash))
            lock.unlock()
        }
        return result
    }

    private static func group(_ families: [[Candidate]]) -> DuplicateGroup? {
        guard families.count > 1 else { return nil }
        func file(_ candidate: Candidate) -> DuplicateGroup.File? {
            guard let stamp = FileStamp(path: candidate.path), UInt64(stamp.length) == candidate.length,
                  let storage = FileStorage(path: candidate.path)
            else { return nil }
            return DuplicateGroup.File(path: candidate.path, stamp: stamp, own: storage.own)
        }
        // The one that is shared the most already stays. Otherwise the
        // shortest path, which is most likely the original.
        let ordered = families.sorted {
            $0.count != $1.count ? $0.count > $1.count : ($0[0].path.count, $0[0].path) < ($1[0].path.count, $1[0].path)
        }
        guard let source = file(ordered[0][0]) else { return nil }
        let smallest = max(UInt64(source.stamp.length) / 2, 4096)
        let copies = ordered.dropFirst().flatMap { $0 }.compactMap(file)
            .filter { $0.own >= smallest }
            .sorted { $0.path < $1.path }
        return copies.isEmpty ? nil : DuplicateGroup(source: source, copies: copies)
    }

    private static func open(_ path: String) -> Int32 {
        Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    }

    private static func sample(_ path: String) -> Data? {
        let descriptor = open(path)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_size > 0 else { return nil }
        let count = min(16 * 1024, Int(info.st_size))
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: count, alignment: 16)
        defer { buffer.deallocate() }
        var hash = SHA256()
        for offset in [0, (info.st_size - off_t(count)) / 2, info.st_size - off_t(count)] {
            guard FileSwap.readFully(descriptor, buffer, count, at: offset) else { return nil }
            hash.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: count))
        }
        return Data(hash.finalize())
    }

    private static func hash(_ path: String, isCanceled: () -> Bool) -> Data? {
        let descriptor = open(path)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        // Keeps what other apps use in memory from being pushed out.
        _ = fcntl(descriptor, F_NOCACHE, 1)
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { return nil }
        let capacity = 4 << 20
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16384)
        defer { buffer.deallocate() }
        var hash = SHA256()
        var offset: off_t = 0
        while offset < info.st_size {
            guard !isCanceled() else { return nil }
            let count = min(capacity, Int(info.st_size - offset))
            guard FileSwap.readFully(descriptor, buffer, count, at: offset) else { return nil }
            hash.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: count))
            offset += off_t(count)
        }
        return Data(hash.finalize())
    }
}
