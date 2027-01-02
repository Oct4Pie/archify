//
//  UndoHistory.swift
//  archify
//

import Foundation

/// Something Archify did that it can take back.
struct UndoRecord: Codable, Equatable, Identifiable {
    enum Kind: String, Codable {
        case trash, merge, compress
    }

    let id: UUID
    let date: Date
    let kind: Kind
    /// The name of the item, when there is only one.
    let name: String?
    let count: Int
    let size: UInt64
    /// Archify stopped before the end, so the last of it may be missing.
    var wasInterrupted = false

    private enum CodingKeys: String, CodingKey { case id, date, kind, name, count, size }

    init(id: UUID = UUID(), kind: Kind, name: String?, count: Int, size: UInt64, date: Date = Date()) {
        self.id = id
        self.date = date
        self.kind = kind
        self.name = name
        self.count = count
        self.size = size
    }
}

/// An item in the Trash and where it was.
struct TrashedItem: Codable, Equatable {
    let original: String
    let trashed: String
    let size: UInt64
    /// Tells it apart from another item that got the same name in the
    /// Trash later.
    let identity: FileIdentity
    /// For the file that starts a job: it was running, so it starts again.
    var wasLoaded: Bool?

    init?(original: String, trashed: String, size: UInt64 = 0, resolved: Bool = false) {
        guard let identity = FileIdentity(path: trashed) else { return nil }
        // Never follow a new link while reading a pre-move location.
        self.original = resolved ? original : (TrashPolicy.location(of: original) ?? original)
        self.trashed = trashed
        self.size = size
        self.identity = identity
    }

    enum State { case inTrash, gone, unknown }

    var state: State {
        guard !UndoStore.isOnMissingDisk(trashed, identity) else { return .unknown }
        var info = stat()
        guard lstat(trashed, &info) == 0 else {
            return (errno == ENOENT || errno == ENOTDIR) && !UndoStore.isOnMissingDisk(trashed, identity) ? .gone : .unknown
        }
        if FileIdentity(path: trashed) == identity { return .inTrash }
        // Another disk can have the name of the one it is on.
        return UndoStore.isOnMissingDisk(trashed, identity) ? .unknown : .gone
    }

    /// Never replaces anything. Returns why it couldn't, or nil.
    func putBack() -> String? {
        let name = (original as NSString).lastPathComponent
        switch state {
        case .gone: return "“\(name)” is no longer in the Trash."
        case .unknown where UndoStore.isOnMissingDisk(trashed, identity): return "Archify can't identify the disk “\(name)” was on. If it's connected, use Put Back in Finder."
        case .unknown: return "macOS doesn't let Archify take “\(name)” out of the Trash. Use Put Back in Finder."
        case .inTrash: break
        }
        let folder = (original as NSString).deletingLastPathComponent
        // A folder on the way back may now be a link. Even creating a
        // missing subfolder through that link would change the wrong place.
        let unavailable = "Check the original folder for “\(name)”. The item is still in the Trash."
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var parent = open("/", flags)
        guard parent >= 0 else { return unavailable }
        defer { close(parent) }
        for component in folder.split(separator: "/") {
            let part = String(component)
            guard part != ".", part != ".." else { return unavailable }
            var child = openat(parent, part, flags)
            if child < 0, errno == ENOENT, mkdirat(parent, part, 0o700) == 0 {
                child = openat(parent, part, flags)
            }
            guard child >= 0 else { return unavailable }
            close(parent)
            parent = child
        }
        guard renameatx_np(AT_FDCWD, trashed, parent, name, UInt32(RENAME_EXCL)) != 0 else { return nil }
        switch errno {
        case EEXIST: return "There is a new “\(name)” where it was."
        case EACCES, EPERM:
            return "“\(name)” needs an administrator. Open the Trash and drag it to \(folder). Finder asks for your password."
        default: return "“\(name)” couldn't be put back: \(String(cString: strerror(errno)))."
        }
    }
}

/// An item in the Trash, and what it was like when Archify moved it there.
struct TrashedCopy {
    let item: TrashedItem
    private let moved: ReviewedItem

    init?(_ item: TrashedItem) {
        guard let moved = ReviewedItem(path: item.trashed) else { return nil }
        self.item = item
        self.moved = moved
    }

    var name: String { (item.original as NSString).lastPathComponent }

    /// A file also has to be unchanged, and a folder the same one.
    fileprivate var isSame: Bool { item.state == .inTrash && moved.matches(item.trashed) }
}

/// How deleting things from the Trash went. Nothing brings them back.
struct TrashDeletion: Equatable {
    var deleted = 0
    var size: UInt64 = 0
    /// Put back, or deleted by someone else, in the meantime.
    var missing = 0
    var problems: [String] = []

    /// Deletes only these items, and nothing else in the Trash. One that
    /// can't be deleted as a whole stays as it is. Blocks.
    static func delete(
        _ copies: [TrashedCopy], isRunning: (String) -> Bool = { OpenFiles.isRunning(in: $0, patience: 0) },
        progress: @escaping (TrashWork) -> Void = { _ in }
    ) -> TrashDeletion {
        var result = TrashDeletion()
        let started = Date()
        for (index, copy) in copies.enumerated() {
            var work = TrashWork(step: .deleting, name: copy.name, finished: index, count: copies.count, started: started)
            progress(work)
            let path = copy.item.trashed
            func leave(_ reason: String) { result.problems.append("“\(copy.name)” \(reason)") }
            switch copy.item.state {
            case .gone:
                result.missing += 1
                continue
            case .unknown:
                leave("couldn't be checked, so it is still in the Trash.")
                continue
            case .inTrash: break
            }
            guard UndoStore.isTrashItem(path), copy.isSame else {
                leave("changed since it was moved, so it was left alone.")
                continue
            }
            guard !isRunning(path) else {
                leave("is open. Quit it, then empty the Trash in Finder.")
                continue
            }
            var closed: [(path: String, mode: mode_t)] = []
            if let reason = reasonToStay(path, &closed, &work.fileCount) {
                leave(reason)
                continue
            }
            // Looking through a large folder takes a while.
            guard copy.isSame else {
                leave("changed since it was moved, so it was left alone.")
                continue
            }
            // Folders their owner may not write to keep what is in them.
            for folder in closed { fchmodat(AT_FDCWD, folder.path, folder.mode | S_IRWXU, AT_SYMLINK_NOFOLLOW) }
            let error = remove(path) {
                work.files += 1
                progress(work)
            }
            if let error {
                let reason = String(cString: strerror(error))
                leave("couldn't be deleted completely (\(reason)). What is left is still in the Trash.")
                continue
            }
            result.deleted += 1
            result.size += copy.item.size
        }
        return result
    }

    /// Returns why it stopped, or nil. `onEach` is called for each file and
    /// folder that is gone.
    private static func remove(_ path: String, onEach: @escaping () -> Void) -> Int32? {
        final class Listener {
            let onEach: () -> Void
            init(_ onEach: @escaping () -> Void) { self.onEach = onEach }
        }
        let flags = removefile_flags_t(REMOVEFILE_RECURSIVE)
        guard let state = removefile_state_alloc() else { return removefile(path, nil, flags) == 0 ? nil : errno }
        defer { removefile_state_free(state) }
        let listener = Listener(onEach)
        let callback: @convention(c) (removefile_state_t?, UnsafePointer<CChar>?, UnsafeMutableRawPointer?) -> Int32 = { _, _, context in
            if let context { Unmanaged<Listener>.fromOpaque(context).takeUnretainedValue().onEach() }
            return Int32(REMOVEFILE_PROCEED)
        }
        return withExtendedLifetime(listener) {
            removefile_state_set(state, UInt32(REMOVEFILE_STATE_STATUS_CALLBACK), unsafeBitCast(callback, to: UnsafeRawPointer.self))
            removefile_state_set(state, UInt32(REMOVEFILE_STATE_STATUS_CONTEXT), Unmanaged.passUnretained(listener).toOpaque())
            return removefile(path, state, flags) == 0 ? nil : errno
        }
    }

    /// Why an item can't be deleted as a whole, before any of it is.
    /// Never follows links, or looks on another disk.
    private static func reasonToStay(_ path: String, _ closed: inout [(path: String, mode: mode_t)], _ count: inout Int) -> String? {
        let administrator = "needs an administrator. Empty the Trash in Finder to delete it."
        guard let root = strdup(path) else { return "couldn't be checked, so it is still in the Trash." }
        defer { free(root) }
        var paths: [UnsafeMutablePointer<CChar>?] = [root, nil]
        guard let tree = fts_open(&paths, FTS_PHYSICAL | FTS_NOCHDIR, nil) else { return "couldn't be checked, so it is still in the Trash." }
        defer { fts_close(tree) }
        var disk: dev_t?
        errno = 0
        while let entry = fts_read(tree) {
            switch Int32(entry.pointee.fts_info) {
            case FTS_DP: continue
            case FTS_DNR, FTS_ERR, FTS_NS: return administrator
            default: break
            }
            guard let info = entry.pointee.fts_statp?.pointee else { return administrator }
            if let disk, info.st_dev != disk { return "has another disk in it, so it was left alone." }
            disk = info.st_dev
            let locked = UInt32(UF_IMMUTABLE | UF_APPEND), system = UInt32(SF_IMMUTABLE | SF_APPEND | SF_RESTRICTED | SF_NOUNLINK)
            if info.st_flags & system != 0 { return administrator }
            if info.st_flags & locked != 0 { return "is locked, or has locked files in it. Empty the Trash in Finder to delete it." }
            if Int32(entry.pointee.fts_info) == FTS_D, access(entry.pointee.fts_path, W_OK | X_OK) != 0 {
                guard info.st_uid == geteuid() else { return administrator }
                closed.append((String(cString: entry.pointee.fts_path), info.st_mode & 0o7777))
            }
            count += 1
            errno = 0
        }
        return errno == 0 ? nil : "couldn't be checked, so it is still in the Trash."
    }
}

/// A file Archify merged or compressed, and what it was like right after.
struct ShrunkFile: Codable, Equatable {
    let path: String
    let identity: FileIdentity
    let length: Int64
    let seconds: Int
    let nanoseconds: Int

    /// Nil when it changed already.
    init?(path: String, stamp: FileStamp) {
        guard let identity = FileIdentity(path: path), identity.file == stamp.file else { return nil }
        self.path = path
        self.identity = identity
        length = stamp.length
        seconds = stamp.modifiedSeconds
        nanoseconds = stamp.modifiedNanoseconds
    }

    enum State {
        /// The stamp to change it with.
        case same(FileStamp)
        /// It is gone, another file, or someone changed it since.
        case changed
        /// Archify can't look at it now, so nobody knows.
        case unreadable
    }

    var state: State {
        guard !UndoStore.isOnMissingDisk(path, identity) else { return .unreadable }
        errno = 0
        guard let stamp = FileStamp(path: path) else { return errno == ENOENT || errno == ENOTDIR ? .changed : .unreadable }
        guard let now = FileIdentity(path: path) else { return .unreadable }
        return now == identity && stamp.length == length && stamp.modifiedSeconds == seconds && stamp.modifiedNanoseconds == nanoseconds
            ? .same(stamp) : .changed
    }
}

/// How taking something back went.
struct UndoSummary: Equatable {
    var restored = 0
    /// What it uses again.
    var size: UInt64 = 0
    var skipped = 0
    var problems: [String] = []
    /// How many of those are about a file that has two versions now.
    var kept = 0
    var wasCanceled = false
}

/// What can be undone, kept in this person's Application Support folder.
///
/// Each record is one file that only grows: a part for every group of items,
/// with the total so far. A part that was cut off is left out, so the list
/// and the total always belong together.
struct UndoStore {
    static let maximumCount = 60
    let folder: URL

    init(folder: URL? = nil) {
        self.folder = folder ?? ArchifySupport.folder.appendingPathComponent("Undo", isDirectory: true)
    }

    fileprivate func url(_ id: UUID) -> URL { folder.appendingPathComponent(id.uuidString + ".undo") }

    // MARK: Parts

    private struct Header: Codable {
        let record: UndoRecord
        let isLast: Bool
    }

    private struct Part {
        let header: Header
        let offset: Int
        let length: Int
    }

    /// Paths of hundreds of thousands of files are kept compressed.
    fileprivate static func part<Item: Encodable>(_ record: UndoRecord, _ items: [Item], isLast: Bool) throws -> Data {
        let header = try JSONEncoder().encode(Header(record: record, isLast: isLast))
        let list = try (JSONEncoder().encode(items) as NSData).compressed(using: .lzfse) as Data
        var part = Data()
        for length in [header.count, list.count] { withUnsafeBytes(of: UInt32(length).littleEndian) { part.append(contentsOf: $0) } }
        return part + header + list
    }

    private static func read(_ descriptor: Int32, at offset: Int, _ length: Int) -> Data? {
        var data = Data(count: length)
        let count = data.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, length, off_t(offset)) }
        return count == length ? data : nil
    }

    private static func parts(_ descriptor: Int32) -> [Part] {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { return [] }
        let size = Int(info.st_size)
        var offset = 0
        var parts: [Part] = []
        while offset + 8 <= size, let lengths = read(descriptor, at: offset, 8) {
            let first = Int(lengths.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) })
            let second = Int(lengths.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self)) })
            guard offset + 8 + first + second <= size, let data = read(descriptor, at: offset + 8, first),
                  let header = try? JSONDecoder().decode(Header.self, from: data)
            else { break }
            parts.append(Part(header: header, offset: offset + 8 + first, length: second))
            offset += 8 + first + second
        }
        return parts
    }

    // MARK: Records

    /// Newest first, without those still being written.
    func records() -> [UndoRecord] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "undo" }.compactMap { file in
            let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { return nil }
            defer { close(descriptor) }
            guard flock(descriptor, LOCK_SH | LOCK_NB) == 0, let header = Self.parts(descriptor).last?.header else { return nil }
            var record = header.record
            record.wasInterrupted = !header.isLast
            return record
        }.sorted { $0.date > $1.date }
    }

    /// Adds a record in one step, or replaces it. If this doesn't work, one
    /// that was there already stays.
    @discardableResult
    func add<Item: Encodable>(_ record: UndoRecord, items: [Item]) -> Bool {
        guard !items.isEmpty else { return true }
        do {
            try prepare()
            try Self.part(record, items, isLast: true).write(to: url(record.id), options: .atomic)
        } catch {
            return false
        }
        chmod(url(record.id).path, 0o600)
        prune()
        return true
    }

    fileprivate func prepare() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    fileprivate func prune() { records().dropFirst(Self.maximumCount).forEach { remove($0.id) } }

    /// Nil when the list can't be read or isn't whole, which is not the same
    /// as empty.
    func items<Item: Decodable>(of id: UUID, as type: Item.Type) -> [Item]? {
        let descriptor = open(url(id).path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        let parts = Self.parts(descriptor)
        var items: [Item] = []
        for part in parts where part.length > 0 {
            guard let data = Self.read(descriptor, at: part.offset, part.length),
                  let list = try? (data as NSData).decompressed(using: .lzfse) as Data,
                  let more = try? JSONDecoder().decode([Item].self, from: list)
            else { return nil }
            items += more
        }
        guard let last = parts.last?.header.record, last.id == id, !items.isEmpty, items.count == last.count,
              parts.allSatisfy({ $0.header.record.kind == last.kind })
        else { return nil }
        return items
    }

    @discardableResult
    func remove(_ id: UUID) -> Bool {
        unlink(url(id).path) == 0 || errno == ENOENT
    }

    /// Files a run had finished when Archify stopped. It may have listed them.
    /// - Returns: False when some of it isn't listed and should be tried again.
    func addUnlisted(_ files: [FileSwap.Finished]) -> Bool {
        var isUnread = false
        for (kind, files) in Dictionary(grouping: files, by: \.kind) {
            let listed = Set(records().filter { $0.kind == kind }.flatMap { items(of: $0.id, as: ShrunkFile.self) ?? [] }.map(\.identity))
            let missing = files.compactMap { file -> (file: ShrunkFile, freed: UInt64)? in
                errno = 0
                guard let now = FileStamp(path: file.path) else {
                    // It is gone, or Archify can't look at it now.
                    if errno != ENOENT, errno != ENOTDIR { isUnread = true }
                    return nil
                }
                guard now.file == file.new.file else { return nil }
                guard let shrunk = ShrunkFile(path: file.path, stamp: file.new) else {
                    isUnread = true
                    return nil
                }
                return (shrunk, file.freed)
            }.filter { !listed.contains($0.file.identity) }
            let name = missing.count == 1 ? (missing[0].file.path as NSString).lastPathComponent : nil
            let record = UndoRecord(kind: kind, name: name, count: missing.count, size: missing.reduce(0) { $0 + $1.freed })
            guard add(record, items: missing.map(\.file)) else { return false }
        }
        return !isUnread
    }

    /// A move lands directly in this user’s Trash, never in a subfolder.
    static func isTrashItem(_ path: String) -> Bool {
        let parent = (path as NSString).deletingLastPathComponent
        if (parent as NSString).lastPathComponent == ".Trash",
           let trash = FileIdentity(path: ArchifySupport.home + "/.Trash") {
            return FileIdentity(path: parent) == trash
        }
        guard parent.hasSuffix("/.Trashes/\(geteuid())"), let mount = SwapFolder.mount(of: parent) else { return false }
        return parent == mount + "/.Trashes/\(geteuid())"
    }

    /// Lists what had just moved to the Trash when Archify stopped.
    func recoverMoves() {
        for note in PendingMove.abandoned(in: folder) {
            switch note.identity.place(from: note.original) {
            case .unknown: continue
            case .at(let place) where place != note.original && Self.isTrashItem(place):
                guard let item = TrashedItem(original: note.original, trashed: place, resolved: true), item.identity == note.identity else { continue }
                let isListed = records().contains { record in
                    record.kind == .trash && items(of: record.id, as: TrashedItem.self)?.contains {
                        $0.identity == item.identity && $0.original == item.original && $0.trashed == item.trashed
                    } == true
                }
                let name = (note.original as NSString).lastPathComponent
                guard isListed || add(UndoRecord(kind: .trash, name: name, count: 1, size: note.size, date: note.date), items: [item]) else { continue }
            // It never moved, someone took it out, or it is gone.
            case .at, .gone: break
            }
            note.finish()
        }
    }

    /// Forgets what went to the Trash once none of it is there anymore.
    func removeEmptied() {
        for record in records() where record.kind == .trash {
            if items(of: record.id, as: TrashedItem.self)?.allSatisfy({ $0.state == .gone }) == true { remove(record.id) }
        }
    }

    /// The disk isn't connected, or another one has its name now.
    static func isOnMissingDisk(
        _ path: String, _ identity: FileIdentity, volume: (String) -> String? = FileIdentity.volume(holding:)
    ) -> Bool {
        let parts = path.split(separator: "/")
        guard parts.count > 2, parts[0] == "Volumes" else { return false }
        guard FileIdentity.isVolumeID(identity.volume) else { return true }
        return volume("/Volumes/" + parts[1]) != identity.volume
    }

    /// What undoing takes on every disk the files are on.
    private struct Need {
        let path: String
        /// What the files use again.
        var size: UInt64 = 0
        /// What compressed files use until the full ones are in place.
        var stored: UInt64 = 0
        var largest: UInt64 = 0

        /// Several files are there twice for a moment, and the disk needs
        /// some to spare.
        func free(_ spare: UInt64) -> UInt64 { size + min(stored, largest * 3 + 512 << 20) + spare }
    }

    /// Files that changed since aren't touched, so they need nothing.
    private func needs(of record: UndoRecord) -> [Need] {
        guard record.kind != .trash, let files = items(of: record.id, as: ShrunkFile.self) else { return [] }
        var needs: [String: Need] = [:]
        for file in files {
            var info = stat()
            guard case .same = file.state, lstat(file.path, &info) == 0 else { continue }
            // Whole blocks, as the disk counts them.
            let full = (UInt64(max(file.length, 0)) + 4095) / 4096 * 4096
            let stored = info.st_flags & UInt32(UF_COMPRESSED) != 0 ? min(UInt64(max(info.st_blocks, 0)) * 512, full) : 0
            var need = needs[file.identity.volume] ?? Need(path: file.path)
            need.size += full - stored
            need.stored += stored
            need.largest = max(need.largest, stored)
            needs[file.identity.volume] = need
        }
        return Array(needs.values)
    }

    /// The space undoing it uses, and what has to be free for that. Reads
    /// the whole list, so it takes a moment.
    func neededSpace(for record: UndoRecord, spare: UInt64 = 1_000_000_000) -> (used: UInt64, free: UInt64) {
        let needs = needs(of: record)
        return (needs.reduce(0) { $0 + $1.size }, needs.reduce(0) { $0 + $1.free(spare) })
    }

    /// Set when the files can't get their storage back.
    func missingSpace(for record: UndoRecord, spare: UInt64 = 1_000_000_000) -> (needed: UInt64, free: UInt64)? {
        for need in needs(of: record) {
            var system = statfs()
            guard statfs(need.path, &system) == 0 else { continue }
            let free = UInt64(system.f_bavail) * UInt64(system.f_bsize)
            if free < need.free(spare) { return (need.free(spare), free) }
        }
        return nil
    }

    // MARK: Undoing

    /// Blocks until done. What couldn't be undone stays in the record.
    func undo(
        _ record: UndoRecord, control: RunControl, cores: Int = 3, start: (String) -> Bool = LaunchControl.start,
        isAgent: (String) -> Bool = Trasher.isUserLaunchAgent,
        progress: @escaping (Double) -> Void = { _ in }
    ) -> UndoSummary {
        var summary = UndoSummary()
        let lock = NSLock()
        func finish<Item: Encodable>(_ left: [Item], size: UInt64) {
            summary.wasCanceled = control.isCanceled
            guard !left.isEmpty else {
                if !remove(record.id) { summary.problems.append("Archify couldn't remove this entry from Undo.") }
                return
            }
            // If this can't be saved, the old list stays. What is back
            // already is skipped the next time.
            let isSaved = add(UndoRecord(id: record.id, kind: record.kind, name: left.count == 1 ? record.name : nil, count: left.count, size: size, date: record.date), items: left)
            if !isSaved { summary.problems.append("Archify couldn't update its list, so this still shows what is back already.") }
        }
        let unreadable = "The list of these items is damaged, so Archify can't undo this."
            + (record.kind == .trash ? " If they are still in the Trash, use Put Back in Finder." : " The files are fine as they are.")
        switch record.kind {
        case .trash:
            var left: [TrashedItem] = []
            var agents: [String] = []
            guard let items = items(of: record.id, as: TrashedItem.self) else {
                summary.problems = [unreadable]
                return summary
            }
            for (index, item) in items.enumerated() {
                guard control.checkpoint() else {
                    left += items[index...]
                    break
                }
                if let problem = item.putBack() {
                    summary.problems.append(problem)
                    if item.state != .gone { left.append(item) }
                } else {
                    summary.restored += 1
                    summary.size += item.size
                    // Only what was running before. The rest waits as it did.
                    if item.wasLoaded == true, isAgent(item.original) { agents.append(item.original) }
                }
                progress(Double(index + 1) / Double(items.count))
            }
            // Last, as each one runs a program that may only be back by now.
            for agent in agents where !start(agent) {
                summary.problems.append("“\((agent as NSString).lastPathComponent)” is back, but didn't start. It starts the next time you log in.")
            }
            finish(left, size: left.reduce(0) { $0 + $1.size })
        case .merge, .compress:
            guard let files = items(of: record.id, as: ShrunkFile.self) else {
                summary.problems = [unreadable]
                return summary
            }
            let swap = FileSwap()
            var done = Set<String>()
            var finished = 0
            func add(_ outcome: FileSwap.Outcome, _ path: String) {
                lock.lock()
                defer { lock.unlock() }
                finished += 1
                if finished % 50 == 0 || finished == files.count { progress(Double(finished) / Double(files.count)) }
                switch outcome {
                case .replaced(let size):
                    summary.restored += 1
                    summary.size += size
                    done.insert(path)
                case .unchanged(.open): summary.problems.append("“\((path as NSString).lastPathComponent)” is open in an app.")
                case .unchanged(.unsupported): summary.problems.append("“\((path as NSString).lastPathComponent)” can't be changed safely right now.")
                case .unchanged:
                    // Changed or deleted since, so there is nothing to undo.
                    summary.skipped += 1
                    done.insert(path)
                case .failed(let message): summary.problems.append("“\((path as NSString).lastPathComponent)”: \(message)")
                case .kept(let message):
                    // Before anything that can wait.
                    summary.problems.insert(message, at: 0)
                    summary.kept += 1
                }
            }
            FileWalk.each(files, cores: cores, control: control) { file in
                if Self.isOnMissingDisk(file.path, file.identity) {
                    add(.failed("Archify can't identify the disk this file was on."), file.path)
                    return
                }
                switch file.state {
                case .same(let stamp): swap.beginRestoring(file.path, expecting: stamp, record.kind) { outcome, _ in add(outcome, file.path) }
                case .changed: add(.unchanged(.changed), file.path)
                case .unreadable: add(.failed("Archify can't read it now."), file.path)
                }
            }
            swap.settle()
            finish(files.filter { !done.contains($0.path) }, size: record.size - min(summary.size, record.size))
        }
        return summary
    }
}

/// Written down before an item goes to the Trash, whose place there isn't
/// known yet. It stays until the item is on the Undo list, so if Archify
/// stops in between, `UndoStore.recoverMoves` can still find it.
final class PendingMove {
    private struct Note: Codable {
        let original: String
        let identity: FileIdentity
        let size: UInt64
        let date: Date
    }

    private static let type = "move"
    private let file: String
    /// Its lock tells that Archify is still at it.
    private let descriptor: Int32
    private let note: Note
    var original: String { note.original }
    var identity: FileIdentity { note.identity }
    var size: UInt64 { note.size }
    var date: Date { note.date }

    /// Nil when it can't be saved. The item can move anyway, as the Trash is
    /// how someone makes space on a full disk.
    init?(_ path: String, size: UInt64, store: UndoStore = UndoStore()) {
        guard let location = TrashPolicy.location(of: path), let identity = FileIdentity(path: location),
              (try? store.prepare()) != nil else { return nil }
        note = Note(original: location, identity: identity, size: size, date: Date())
        file = store.folder.appendingPathComponent(UUID().uuidString + "." + Self.type).path
        guard let data = try? JSONEncoder().encode(note) else { return nil }
        descriptor = open(file, O_RDWR | O_CREAT | O_EXCL | O_EXLOCK | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return nil }
        guard data.withUnsafeBytes({ write(descriptor, $0.baseAddress, data.count) }) == data.count, fsync(descriptor) == 0 else {
            finish()
            return nil
        }
    }

    private init?(abandoned file: String) {
        let descriptor = open(file, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            return nil
        }
        // A read error is temporary. Keep the note for the next try.
        let data: Data
        do {
            data = try FileHandle(fileDescriptor: descriptor, closeOnDealloc: false).readToEnd() ?? Data()
        } catch {
            close(descriptor)
            return nil
        }
        guard let note = try? JSONDecoder().decode(Note.self, from: data) else {
            // Cut off while it was written, so nothing had moved yet.
            unlink(file)
            close(descriptor)
            return nil
        }
        self.file = file
        self.descriptor = descriptor
        self.note = note
    }

    deinit { if descriptor >= 0 { close(descriptor) } }

    /// Those no running Archify uses.
    /// Open one at a time so large runs leave room to write Undo.
    static func abandoned(in folder: URL) -> some Sequence<PendingMove> {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix("." + type) }.sorted()
            .lazy.compactMap { PendingMove(abandoned: folder.appendingPathComponent($0).path) }
    }

    /// The item is on the list, or it stayed where it was.
    func finish() { unlink(file) }
}

/// Writes a record while the work goes on, so everything done so far can be
/// undone if Archify or the Mac stops. Only new items are written each time.
/// The record isn't on the list until this is finished.
final class UndoJournal {
    private let store: UndoStore
    private let id = UUID(), date = Date()
    private let kind: UndoRecord.Kind
    private var descriptor: Int32 = -1
    private var record: UndoRecord?
    /// Something was done that isn't on the list.
    private(set) var isMissingItems = false
    /// The file may end with a part that wasn't saved. Another one after it
    /// would make all of it unreadable.
    private var isClosed = false
    /// Tests replace these two.
    var flush: (Int32) -> Int32 = fsync
    var truncate: (Int32, off_t) -> Int32 = ftruncate

    init(_ kind: UndoRecord.Kind, store: UndoStore = UndoStore()) {
        self.kind = kind
        self.store = store
    }

    deinit { if descriptor >= 0 { close(descriptor) } }

    /// Whether anything is on the list.
    var hasItems: Bool { record != nil }

    func noteMissing() { isMissingItems = true }

    /// - Parameters:
    ///   - size: What all of the record frees, so far.
    ///   - name: Shown when it is the only item.
    ///   - isRetried: Nothing is missing if this doesn't work, as the files
    ///     go back or are added again.
    @discardableResult
    func add<Item: Encodable>(_ items: [Item], size: UInt64, name: String, isRetried: Bool = false) -> Bool {
        guard !items.isEmpty else { return true }
        let count = (record?.count ?? 0) + items.count
        let next = UndoRecord(id: id, kind: kind, name: count == 1 ? name : nil, count: count, size: size, date: date)
        guard write(next, items) else {
            if !isRetried { isMissingItems = true }
            return false
        }
        record = next
        return true
    }

    /// Puts the record on the list.
    /// - Parameter size: What it freed in the end.
    func finish(size: UInt64? = nil) {
        guard descriptor >= 0 else { return }
        if let record {
            let last = UndoRecord(id: id, kind: kind, name: record.name, count: record.count, size: size ?? record.size, date: date)
            _ = write(last, [String](), isLast: true)
        }
        close(descriptor)
        descriptor = -1
        if record == nil, !isClosed { store.remove(id) }
        store.prune()
    }

    private func write<Item: Encodable>(_ record: UndoRecord, _ items: [Item], isLast: Bool = false) -> Bool {
        guard !isClosed else { return false }
        if descriptor < 0 {
            guard (try? store.prepare()) != nil else { return false }
            // The lock keeps it off the list, and goes away with Archify.
            descriptor = open(store.url(id).path, O_RDWR | O_CREAT | O_EXCL | O_EXLOCK | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { return false }
        }
        guard let part = try? UndoStore.part(record, items, isLast: isLast) else { return false }
        let end = lseek(descriptor, 0, SEEK_END)
        /// The same part may come again, so nothing of it stays.
        func takeBack() -> Bool {
            if end < 0 || truncate(descriptor, end) != 0 { isClosed = true }
            return false
        }
        var written = 0
        while written < part.count {
            let count = part.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress! + written, part.count - written) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return takeBack() }
            written += count
        }
        return flush(descriptor) == 0 || takeBack()
    }
}
