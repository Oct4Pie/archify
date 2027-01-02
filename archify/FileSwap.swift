//
//  FileSwap.swift
//  archify
//

import Darwin
import Foundation

/// Where Archify keeps what it has to remember. Tests use another place.
enum ArchifySupport {
    static var volumes = "/Volumes"
    static var home = NSHomeDirectory()
    static var folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Archify", isDirectory: true)
}

/// A version of a file that was saved while Archify was replacing that file.
struct KeptVersion: Codable, Equatable, Identifiable {
    /// The file it is a version of.
    let original: String
    /// Where it is.
    var place: String
    let identity: FileIdentity
    let date: Date

    var id: FileIdentity { identity }
}

/// The versions Archify kept beside a file. They stay on this list until the
/// person takes them off or the version is gone, whatever else went wrong.
struct KeptVersions {
    static let changed = Notification.Name("KeptVersionsChanged")
    private static let lock = NSLock()
    let file: URL

    init(file: URL = ArchifySupport.folder.appendingPathComponent("Kept Versions.json")) {
        self.file = file
    }

    private func read() throws -> [KeptVersion] {
        do {
            return try JSONDecoder().decode([KeptVersion].self, from: Data(contentsOf: file))
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
    }

    @discardableResult
    private func change(_ update: (inout [KeptVersion]) -> Void, then finish: () -> Bool = { true }) -> Bool {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        // Don't overwrite an unreadable list. The swap notes allow a retry.
        guard var versions = try? read() else { return false }
        update(&versions)
        try? FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        guard (try? JSONEncoder().encode(versions).write(to: file, options: .atomic)) != nil else { return false }
        chmod(file.path, 0o600)
        return finish()
    }

    /// Record the destination before moving. Until the move succeeds the
    /// file and its original note stay together for the next recovery.
    func add(_ source: String, at place: String, of original: String, move: () -> Bool) -> Bool {
        guard let identity = FileIdentity(path: source) else { return false }
        return change({ versions in
            versions.removeAll { $0.identity == identity }
            versions.append(KeptVersion(original: original, place: place, identity: identity, date: Date()))
        }, then: move)
    }

    func remove(_ version: KeptVersion) {
        change { $0.removeAll { $0.identity == version.identity } }
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }

    /// Newest first, without those someone moved or deleted.
    func all() -> [KeptVersion] {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        return ((try? read()) ?? []).filter { version in
            UndoStore.isOnMissingDisk(version.place, version.identity) || FileIdentity(path: version.place) == version.identity
        }.reversed()
    }
}

/// A folder for the new files on one disk. An original waits here under a
/// random name until nobody can write to it anymore, so what each file is, is
/// written down before the two trade places. If Archify or the Mac stops in
/// between, `FileSwap.recover` finishes the work the next time. macOS never
/// empties this folder.
final class SwapFolder {
    struct Entry: Codable {
        /// The file that is replaced, and where its disk was.
        let path: String
        let mount: String
        let original: FileStamp
        let new: FileStamp
        /// What both held when they traded places.
        let contents: FileFingerprint
        /// What it is on the Undo list, and what it frees. Not set when
        /// Archify is taking such a change back.
        var kind: UndoRecord.Kind?
        var freed: UInt64?
    }

    private static let lockName = "lock"
    let url: URL
    private let lock: Int32

    private init(url: URL, lock: Int32) {
        self.url = url
        self.lock = lock
    }

    deinit {
        // Unless there is still something in it.
        if (try? FileManager.default.contentsOfDirectory(atPath: url.path)) == [Self.lockName] {
            unlink(url.appendingPathComponent(Self.lockName).path)
            rmdir(url.path)
            let parent = url.deletingLastPathComponent()
            // Nothing stays on someone's other disks.
            if parent.path.hasPrefix("/Volumes/") { rmdir(parent.path) }
        }
        close(lock)
    }

    private static var folderOnStartupDisk: URL { ArchifySupport.folder.appendingPathComponent("Changes", isDirectory: true) }
    private static func folder(onDiskAt mount: String) -> URL {
        URL(fileURLWithPath: mount, isDirectory: true).appendingPathComponent(".archify-changes-\(geteuid())", isDirectory: true)
    }

    static func mount(of path: String) -> String? {
        var system = statfs()
        guard statfs(path, &system) == 0 else { return nil }
        return withUnsafeBytes(of: system.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    /// A new one on the disk `folder` is on.
    static func make(on device: dev_t, for folder: String) -> SwapFolder? {
        func isUsable(_ parent: URL) -> Bool {
            try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            var info = stat()
            return lstat(parent.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR && info.st_dev == device && info.st_uid == geteuid()
        }
        var parent = folderOnStartupDisk
        if !isUsable(parent) {
            guard let mount = mount(of: folder), mount.hasPrefix("/Volumes/") else { return nil }
            parent = Self.folder(onDiskAt: mount)
            guard isUsable(parent) else { return nil }
        }
        let url = parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
        guard mkdir(url.path, 0o700) == 0 else { return nil }
        let lock = open(url.appendingPathComponent(lockName).path, O_RDWR | O_CREAT | O_EXCL | O_EXLOCK | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else {
            rmdir(url.path)
            return nil
        }
        return SwapFolder(url: url, lock: lock)
    }

    /// Those no running Archify uses, on every disk that is connected.
    static func abandoned() -> [SwapFolder] {
        let disks = (try? FileManager.default.contentsOfDirectory(atPath: ArchifySupport.volumes)) ?? []
        return ([folderOnStartupDisk] + disks.map { folder(onDiskAt: ArchifySupport.volumes + "/" + $0) }).flatMap { parent -> [SwapFolder] in
            var info = stat()
            guard lstat(parent.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid() else { return [] }
            return ((try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []).compactMap { name in
                guard UUID(uuidString: name) != nil else { return nil }
                let url = parent.appendingPathComponent(name, isDirectory: true)
                let lock = open(url.appendingPathComponent(lockName).path, O_RDWR | O_EXLOCK | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
                return lock >= 0 ? SwapFolder(url: url, lock: lock) : nil
            }
        }
    }

    func path(_ name: String) -> String { url.appendingPathComponent(name).path }
    private func note(_ name: String) -> String { path(name + ".json") }

    /// Notes about files that are gone.
    func removeOldNotes() {
        let names = Set((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? [])
        for name in names where name.hasSuffix(".json") && !names.contains(String(name.dropLast(5))) { unlink(path(name)) }
    }

    /// Every new file in it, with what was written down about it. One that
    /// never got that far has no entry.
    func contents() -> [(name: String, entry: Entry?, hasNote: Bool)] {
        let names = Set((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? [])
        return names.filter { UUID(uuidString: $0) != nil }.sorted().map { name in
            let entry = (try? Data(contentsOf: URL(fileURLWithPath: note(name)))).flatMap { try? JSONDecoder().decode(Entry.self, from: $0) }
            return (name, entry, names.contains(name + ".json"))
        }
    }

    /// Has to work before the files trade places.
    func write(_ entry: Entry, for name: String) -> Bool {
        guard let data = try? JSONEncoder().encode(entry) else { return false }
        let descriptor = open(note(name), O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var written = 0
        while written < data.count {
            let count = data.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress! + written, data.count - written) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return false }
            written += count
        }
        return fcntl(descriptor, F_BARRIERFSYNC) == 0 || fsync(descriptor) == 0
    }

    /// The file goes first: without a note, it would count as never used.
    func remove(_ name: String) {
        guard unlink(path(name)) == 0 || errno == ENOENT else { return }
        unlink(note(name))
    }

    /// The file was given a place of its own.
    func forget(_ name: String) { unlink(note(name)) }

    /// Where the file is now, if its disk has another name by now.
    static func currentPath(of entry: Entry, in folder: URL) -> String {
        guard entry.mount.hasPrefix("/Volumes/"), entry.path.hasPrefix(entry.mount + "/"),
              let mount = mount(of: folder.path), mount != entry.mount
        else { return entry.path }
        return mount + entry.path.dropFirst(entry.mount.count)
    }
}

/// Puts a file with the same contents, but less storage, in another's
/// place. The new file is finished and compared byte by byte first, and
/// then the two trade places in one step, so there is always a whole file
/// at the path, also if the Mac turns off halfway.
///
/// An app that had the file open can still save to the original after that.
/// So the original is kept until a new look at what is open shows nobody
/// can write to it anymore, and goes back if someone can or did. Looking
/// takes a moment, so `begin` lets several files share one look.
final class FileSwap {
    enum Outcome: Equatable {
        case replaced(freed: UInt64)
        /// Left as it was, for a reason that needs no attention.
        case unchanged(Reason)
        case failed(String)
        /// Someone saved the file at the same moment, so there are two
        /// versions now. Says where the other one is.
        case kept(String)
    }

    enum Reason: Equatable {
        case changed, open, notWorthIt, unsupported
    }

    enum Preparation: Equatable {
        case ready, notWorthIt, unsupported
        case failed(String)
    }

    /// Gets the outcome and, for a replaced file, what is there now.
    typealias Completion = (Outcome, FileStamp?) -> Void

    /// A new file that stays, before its original is removed.
    struct Finished {
        let path: String
        let new: FileStamp
        let kind: UndoRecord.Kind
        let freed: UInt64
    }

    /// A file that took the original's place, until the original is gone.
    private struct Swapped {
        let folder: Int32
        let path: String
        let place: SwapFolder
        /// The original's name in `place`.
        let waiting: String
        let stamp: FileStamp
        /// What both held when they traded places.
        let contents: FileFingerprint
        let new: FileStamp
        let kind: UndoRecord.Kind?
        let freed: UInt64
        let done: Completion

        var name: String { (path as NSString).lastPathComponent }
        var original: String { place.path(waiting) }
    }

    static let unlistedMessage = "Archify couldn't save it for Undo, so it put the original back."
    private static let largestBatch = 64
    private static let largestBatchSize: Int64 = 512 << 20

    private let openFiles: OpenFiles
    private let recheck: ShrinkRecheck?
    /// Puts the files on the Undo list, and tells whether that worked. The
    /// originals are still there, so if it didn't, they go back, and if
    /// Archify stops before or during this, `recover` does it.
    var remember: (([Finished]) -> Bool)?
    /// Tests replace these two.
    var writers: () -> Set<OpenFiles.Identity> = OpenFiles.writers
    /// Where a version goes whose own folder can't be used anymore.
    var lastResort = ArchifySupport.home
    var exchange: (_ prepared: String, _ folder: Int32, _ name: String) -> Int32 = {
        renameatx_np(AT_FDCWD, $0, $1, $2, UInt32(RENAME_SWAP)) == 0 ? 0 : errno
    }
    private let lock = NSLock()
    private let swapping = NSLock()
    private let settling = NSLock()
    private var swapped: [Swapped] = []
    /// Where new files are made, on the disk the files are on.
    private var workFolders: [dev_t: SwapFolder] = [:]

    init(openFiles: OpenFiles = OpenFiles(), recheck: ShrinkRecheck? = nil) {
        self.recheck = recheck
        self.openFiles = openFiles
    }

    private static let keepAsIs = UInt32(UF_COMPRESSED | UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND)
        | UInt32(SF_DATALESS) | UInt32(SF_RESTRICTED)

    /// - Parameter prepare: Makes the new file at the path it gets, from the
    ///   original's open descriptor.
    /// - Parameter restoring: The new file is the larger one, and the
    ///   outcome says how much more it uses.
    func replace(_ path: String, expecting stamp: FileStamp, restoring: Bool = false, prepare: (Int32, String) -> Preparation) -> Outcome {
        settled { begin(path, expecting: stamp, restoring: restoring, prepare: prepare, done: $0) }
    }

    /// Like `replace`, but `done` may be called later and on another thread,
    /// at the latest by the next `settle`.
    func begin(
        _ path: String, expecting stamp: FileStamp, restoring: Bool = false, kind: UndoRecord.Kind? = nil,
        prepare: (Int32, String) -> Preparation, done: @escaping Completion
    ) {
        if let outcome = trade(path, expecting: stamp, restoring: restoring, kind: kind, prepare: prepare, done: done) {
            done(outcome, nil)
            return
        }
        lock.lock()
        let count = swapped.count, size = swapped.reduce(0) { $0 + $1.stamp.length }
        lock.unlock()
        if count >= Self.largestBatch || size >= Self.largestBatchSize {
            settle()
        } else if count == 1 {
            // Nothing waits long, also not while the run is paused.
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 1) { [weak self] in self?.settle() }
        }
    }

    /// Nil once the new file is in place; `settle` then says how it went.
    private func trade(
        _ path: String, expecting stamp: FileStamp, restoring: Bool, kind: UndoRecord.Kind?,
        prepare: (Int32, String) -> Preparation, done: @escaping Completion
    ) -> Outcome? {
        let url = URL(fileURLWithPath: path)
        let name = url.lastPathComponent
        // Never through a link, wherever in the path it is.
        let folder = open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard folder >= 0 else { return .unchanged([ENOENT, ENOTDIR, ELOOP].contains(errno) ? .changed : .unsupported) }
        var isSwapped = false
        defer { if !isSwapped { close(folder) } }
        let original = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard original >= 0 else { return errno == ENOENT ? .unchanged(.changed) : .unchanged(.unsupported) }
        defer { close(original) }

        var info = stat()
        guard fstat(original, &info) == 0, FileStamp(info) == stamp else { return .unchanged(.changed) }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_uid == geteuid(),
              info.st_flags & (restoring ? Self.keepAsIs & ~UInt32(UF_COMPRESSED) : Self.keepAsIs) == 0,
              let before = FileStorage(descriptor: original), let old = FileFingerprint(descriptor: original)
        else { return .unchanged(.unsupported) }
        // A file with holes would have them filled once this is undone, and
        // take more space than it ever did.
        guard restoring || before.allocated >= UInt64(max(info.st_size, 0)) else { return .unchanged(.unsupported) }
        guard !openFiles.contains(stamp) else { return .unchanged(.open) }

        let parent = url.deletingLastPathComponent().path
        guard let workFolder = workFolder(for: parent, device: info.st_dev), let mount = SwapFolder.mount(of: parent) else {
            return .failed("There is no place for the new file on this disk.")
        }
        let waiting = UUID().uuidString
        let prepared = workFolder.path(waiting)
        defer { if !isSwapped { workFolder.remove(waiting) } }
        switch prepare(original, prepared) {
        case .ready: break
        case .notWorthIt: return .unchanged(.notWorthIt)
        case .unsupported: return .unchanged(.unsupported)
        case .failed(let message): return .failed(message)
        }

        let new = open(prepared, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard new >= 0 else { return .failed("The new file can't be read.") }
        defer { close(new) }
        Self.copyDates(from: original, info: info, to: new)
        guard Self.haveSameContents(original, new, length: info.st_size), let made = FileFingerprint(descriptor: new),
              made.contents == old.contents
        else { return .failed("The new file isn't identical, so the original was kept.") }
        guard fcntl(new, F_BARRIERFSYNC) == 0 || fsync(new) == 0 else { return .failed("The new file couldn't be saved.") }
        guard let after = FileStorage(descriptor: new), restoring || after.own < before.own else { return .unchanged(.notWorthIt) }
        var newInfo = stat()
        guard fstat(new, &newInfo) == 0 else { return .failed("The new file can't be read.") }
        // From here on, someone's change could end up in the original while
        // that has no name of its own.
        let freed = max(before.own, after.own) - min(before.own, after.own)
        let entry = SwapFolder.Entry(
            path: path, mount: mount, original: stamp, new: FileStamp(newInfo), contents: old, kind: kind, freed: freed
        )
        guard workFolder.write(entry, for: waiting) else { return .failed("Archify couldn't write down what it was about to change.") }

        // One at a time, so the folder can keep the date it was changed.
        swapping.lock()
        defer { swapping.unlock() }
        return Self.keepingDate(of: folder) {
            // Tags and permissions change this date, and not the others.
            var now = stat()
            guard fstatat(folder, name, &now, AT_SYMLINK_NOFOLLOW) == 0, FileStamp(now) == stamp,
                  now.st_ctimespec.tv_sec == info.st_ctimespec.tv_sec, now.st_ctimespec.tv_nsec == info.st_ctimespec.tv_nsec
            else { return .unchanged(.changed) }
            guard made.details == old.details, FileFingerprint.details(of: new) == old.details else { return .failed("Its details couldn't be copied.") }
            guard recheck?.allows(path) != false else { return .unchanged(.changed) }
            let problem = exchange(prepared, folder, name)
            guard problem == 0 else {
                return problem == EACCES || problem == EPERM ? .unchanged(.unsupported) : .failed(String(cString: strerror(problem)))
            }
            isSwapped = true
            lock.lock()
            swapped.append(Swapped(
                folder: folder, path: path, place: workFolder, waiting: waiting, stamp: stamp, contents: old, new: entry.new,
                kind: kind, freed: freed, done: done
            ))
            lock.unlock()
            return nil
        }
    }

    /// Removes the originals nobody can write to anymore, and puts the
    /// others back. Returns once every file begun before has its outcome.
    func settle() {
        settling.lock()
        defer { settling.unlock() }
        lock.lock()
        let batch = swapped
        swapped = []
        lock.unlock()
        settle(batch)
    }

    private func settle(_ batch: [Swapped], recoveringInto undo: UndoStore? = nil) {
        guard !batch.isEmpty else { return }
        // Everyone who could write to an original opened it before the swap.
        // Whoever isn't listed now is done writing, and what the file holds
        // after that shows what they wrote.
        let writers = writers()
        let finished = batch.map { file in
            !writers.contains(OpenFiles.Identity(file.stamp)) && holdsTheSame(file.original, at: AT_FDCWD, file, as: file.stamp)
        }
        let listed = zip(batch, finished).compactMap { file, isFinished in
            isFinished ? file.kind.map { Finished(path: file.path, new: file.new, kind: $0, freed: file.freed) } : nil
        }
        // Nothing changes that can't be undone.
        let isListed = listed.isEmpty || remember?(listed) != false
        // If the store is still unavailable after a restart, leave the
        // interrupted exchange and its note together for the next retry.
        let retry = !listed.isEmpty && undo?.addUnlisted(listed) == false
        var returned: [Swapped] = []
        for (file, isFinished) in zip(batch, finished) {
            if isFinished, isListed || file.kind == nil {
                if retry, file.kind != nil {
                    close(file.folder)
                    continue
                }
                // Whatever is at the path now has all of it, and any change
                // someone made since.
                file.place.remove(file.waiting)
                close(file.folder)
                file.done(.replaced(freed: file.freed), file.new)
            } else if !writers.contains(OpenFiles.Identity(file.new)), holdsTheSame(file.name, at: file.folder, file, as: file.new),
                      putBack(file) {
                returned.append(file)
            } else {
                // Someone uses the new file already, it can't be read, or
                // the two can't trade places again. Either may have changes
                // the other doesn't, so both stay.
                let message = keep(file)
                close(file.folder)
                file.done(.kept(message), nil)
            }
        }
        guard !returned.isEmpty else { return }
        // The same for the new files, in case one was changed meanwhile.
        let later = self.writers()
        for (file, isUnlisted) in returned.map({ file in (file, listed.contains { $0.path == file.path }) }) {
            if !later.contains(OpenFiles.Identity(file.new)), holdsTheSame(file.original, at: AT_FDCWD, file, as: file.new) {
                file.place.remove(file.waiting)
                file.done(isUnlisted ? .failed(Self.unlistedMessage)
                    : .unchanged(writers.contains(OpenFiles.Identity(file.stamp)) ? .open : .changed), nil)
            } else {
                file.done(.kept(keep(file)), nil)
            }
            close(file.folder)
        }
    }

    /// Whether the file is the one with this number and still holds exactly
    /// what it did at the swap. The date doesn't tell: apps can set it back,
    /// and a change made through memory leaves it.
    private func holdsTheSame(_ name: String, at folder: Int32, _ file: Swapped, as stamp: FileStamp) -> Bool {
        let descriptor = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { return false }
        return FileStamp(info) == stamp && FileFingerprint(descriptor: descriptor) == file.contents
    }

    private func putBack(_ file: Swapped) -> Bool {
        swapping.lock()
        defer { swapping.unlock() }
        return Self.keepingDate(of: file.folder) { exchange(file.original, file.folder, file.name) == 0 }
    }

    /// Gives a version that has nowhere to go a name of its own, and puts it
    /// on the list of those. It never takes the place of another file, and
    /// is never removed.
    private func keep(_ file: Swapped) -> String {
        let type = (file.name as NSString).pathExtension
        // A name can be too long already.
        let short = "Recovered \(UUID().uuidString)" + (type.isEmpty || type.count > 20 ? "" : "." + type)
        let names = ["Recovered \(file.name)"] + (2...99).map { "Recovered \($0) \(file.name)" } + [short]
        let list = KeptVersions()
        defer { NotificationCenter.default.post(name: KeptVersions.changed, object: nil) }
        if let parent = ApplicationThinner.realPath(ofFileDescriptor: file.folder) {
            for name in names {
                var info = stat()
                guard fstatat(file.folder, name, &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else { continue }
                var collision = false
                let moved = list.add(file.original, at: parent + "/" + name, of: file.path) {
                    if renameatx_np(AT_FDCWD, file.original, file.folder, name, UInt32(RENAME_EXCL)) == 0 { return true }
                    collision = errno == EEXIST
                    return false
                }
                if moved {
                    file.place.forget(file.waiting)
                    return "“\(file.name)” was saved at the same moment. The other version is at \(parent)/\(name)."
                }
                if !collision { break }
            }
        }
        // Its folder can't be used anymore.
        let rescue = lastResort + "/" + short
        if list.add(file.original, at: rescue, of: file.path, move: {
            renamex_np(file.original, rescue, UInt32(RENAME_EXCL)) == 0
        }) {
            file.place.forget(file.waiting)
            return "“\(file.name)” was saved at the same moment. The other version is in your home folder, as “\(short)”."
        }
        _ = list.add(file.original, at: file.original, of: file.path) { true }
        return "“\(file.name)” was saved at the same moment. The other version is at \(file.original)."
    }

    /// Finishes what was cut short when Archify or the Mac stopped, the same
    /// way it would have ended then. Call before anything new starts, and
    /// when a disk is connected.
    static func recover(
        writers: @escaping () -> Set<OpenFiles.Identity> = OpenFiles.writers, lastResort: String = ArchifySupport.home, undo: UndoStore = UndoStore()
    ) {
        for place in SwapFolder.abandoned() {
            let swap = FileSwap()
            swap.writers = writers
            swap.lastResort = lastResort
            swap.recover(place, undo: undo)
        }
    }

    private func recover(_ place: SwapFolder, undo: UndoStore) {
        var batch: [Swapped] = []
        let writers = writers()
        place.removeOldNotes()
        for (name, entry, hasNote) in place.contents() {
            guard let entry else {
                // Never in anyone's place. If its note can't be read, it may
                // have been, so it stays.
                if !hasNote { place.remove(name) }
                continue
            }
            var info = stat()
            guard lstat(place.path(name), &info) == 0 else { continue }
            func current(_ stamp: FileStamp) -> FileStamp {
                FileStamp(
                    device: info.st_dev, file: stamp.file, length: stamp.length,
                    modifiedSeconds: stamp.modifiedSeconds, modifiedNanoseconds: stamp.modifiedNanoseconds
                )
            }
            let path = SwapFolder.currentPath(of: entry, in: place.url)
            let folder = open((path as NSString).deletingLastPathComponent, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
            // Not allowed to look now, so nobody knows. Next time, maybe.
            guard folder >= 0 || [ENOENT, ENOTDIR, ELOOP].contains(errno) else { continue }
            let file = Swapped(
                folder: folder, path: path, place: place, waiting: name, stamp: current(entry.original), contents: entry.contents,
                new: current(entry.new), kind: entry.kind, freed: entry.freed ?? 0, done: { _, _ in }
            )
            if UInt64(info.st_ino) == entry.original.file {
                batch.append(file)
                continue
            }
            // The new file, before the two traded places or after the
            // original went back.
            if !writers.contains(OpenFiles.Identity(FileStamp(info))), holdsTheSame(file.original, at: AT_FDCWD, file, as: file.new) {
                place.remove(name)
            } else {
                _ = keep(file)
            }
            close(folder)
        }
        settle(batch, recoveringInto: undo)
    }

    private static func keepingDate<Result>(of folder: Int32, _ body: () -> Result) -> Result {
        var info = stat()
        let hasInfo = fstat(folder, &info) == 0
        defer {
            if hasInfo {
                var times = [info.st_atimespec, info.st_mtimespec]
                futimens(folder, &times)
            }
        }
        return body()
    }

    private func workFolder(for folder: String, device: dev_t) -> SwapFolder? {
        lock.lock()
        defer { lock.unlock() }
        if let known = workFolders[device] { return known }
        let made = SwapFolder.make(on: device, for: folder)
        workFolders[device] = made
        return made
    }

    /// The dates Finder shows, which copying a file's details leaves out.
    private static func copyDates(from original: Int32, info: stat, to new: Int32) {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        var created = info.st_birthtimespec
        request.commonattr = attrgroup_t(ATTR_CMN_CRTIME)
        fsetattrlist(new, &request, &created, MemoryLayout<timespec>.size, 0)

        request.commonattr = attrgroup_t(ATTR_CMN_ADDEDTIME)
        var added = [UInt8](repeating: 0, count: 32)
        if fgetattrlist(original, &request, &added, added.count, 0) == 0 {
            var date = added.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: timespec.self) }
            if date.tv_sec > 0 { fsetattrlist(new, &request, &date, MemoryLayout<timespec>.size, 0) }
        }
    }

    static func haveSameContents(_ first: Int32, _ second: Int32, length: off_t) -> Bool {
        var info = stat()
        guard fstat(second, &info) == 0, info.st_size == length else { return false }
        let capacity = 1 << 20
        let one = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
        let two = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
        defer {
            one.deallocate()
            two.deallocate()
        }
        var offset: off_t = 0
        while offset < length {
            let count = min(capacity, Int(length - offset))
            guard readFully(first, one, count, at: offset), readFully(second, two, count, at: offset),
                  memcmp(one, two, count) == 0
            else { return false }
            offset += off_t(count)
        }
        return true
    }

    static func readFully(_ descriptor: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int, at offset: off_t) -> Bool {
        var done = 0
        while done < count {
            let read = pread(descriptor, buffer + done, count - done, offset + off_t(done))
            if read < 0, errno == EINTR { continue }
            guard read > 0 else { return false }
            done += read
        }
        return true
    }
}

/// The new files Archify makes.
extension FileSwap {
    /// Makes the file share all its storage with `source`, which has the
    /// same contents. Both stay whole files: changing one leaves the other.
    func beginMerge(
        _ path: String, expecting stamp: FileStamp, with source: String, expecting sourceStamp: FileStamp, done: @escaping Completion
    ) {
        begin(path, expecting: stamp, kind: .merge, prepare: { original, prepared in
            let descriptor = open(source, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
            guard descriptor >= 0 else { return .unsupported }
            defer { close(descriptor) }
            var info = stat()
            guard fstat(descriptor, &info) == 0, FileStamp(info) == sourceStamp else { return .unsupported }
            guard fclonefileat(descriptor, AT_FDCWD, prepared, 0) == 0 else {
                return errno == ENOTSUP || errno == EXDEV ? .unsupported : .failed(String(cString: strerror(errno)))
            }
            return Self.copyDetails(from: original, to: prepared) ? .ready : .failed("Its details couldn't be copied.")
        }, done: done)
    }

    /// Compresses the file the way macOS compresses its own. Apps read it
    /// as before, and it goes back to its full size when one changes it.
    func beginCompressing(_ path: String, expecting stamp: FileStamp, done: @escaping Completion) {
        begin(path, expecting: stamp, kind: .compress, prepare: { original, prepared in
            guard fclonefileat(original, AT_FDCWD, prepared, 0) == 0 else {
                return errno == ENOTSUP || errno == EXDEV ? .unsupported : .failed(String(cString: strerror(errno)))
            }
            var info = stat()
            guard fstat(original, &info) == 0 else { return .failed("It can't be read.") }
            // A file its owner locked against changes, such as one of Go's
            // downloads, still has to be written once.
            let isReadOnly = info.st_mode & S_IWUSR == 0
            if isReadOnly { chmod(prepared, info.st_mode & 0o7777 | S_IWUSR) }
            let outcome = TransparentCompression.compressFile(atPath: prepared)
            if isReadOnly { chmod(prepared, info.st_mode & 0o7777) }
            switch outcome {
            case .compressed: return .ready
            case .unchanged: return .notWorthIt
            case .damaged: return .failed("It couldn't be compressed.")
            }
        }, done: done)
    }

    /// Gives a merged file storage of its own again, or a compressed one its
    /// full size. The outcome says how much more it uses.
    func beginRestoring(_ path: String, expecting stamp: FileStamp, _ kind: UndoRecord.Kind, done: @escaping Completion) {
        begin(path, expecting: stamp, restoring: true, prepare: { original, prepared in
            var info = stat()
            guard fstat(original, &info) == 0, let storage = FileStorage(descriptor: original) else { return .failed("It can't be read.") }
            // Someone changed it back already.
            guard kind == .compress ? info.st_flags & UInt32(UF_COMPRESSED) != 0 : storage.own < storage.allocated else { return .notWorthIt }
            let new = open(prepared, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard new >= 0 else { return .failed(String(cString: strerror(errno))) }
            defer { close(new) }
            guard Self.copyContents(from: original, to: new, length: info.st_size) else {
                return .failed(errno == ENOSPC ? "The disk is full." : "It couldn't be copied.")
            }
            guard fcopyfile(original, new, nil, copyfile_flags_t(COPYFILE_METADATA)) == 0 else { return .failed("Its details couldn't be copied.") }
            var after = stat()
            guard fstat(new, &after) == 0, after.st_flags & UInt32(UF_COMPRESSED) == 0 else { return .failed("It couldn't be copied.") }
            return .ready
        }, done: done)
    }

    func merge(_ path: String, expecting stamp: FileStamp, with source: String, expecting sourceStamp: FileStamp) -> Outcome {
        settled { beginMerge(path, expecting: stamp, with: source, expecting: sourceStamp, done: $0) }
    }

    func compress(_ path: String, expecting stamp: FileStamp) -> Outcome {
        settled { beginCompressing(path, expecting: stamp, done: $0) }
    }

    func restore(_ path: String, _ kind: UndoRecord.Kind) -> Outcome {
        guard let stamp = FileStamp(path: path) else { return .unchanged(.changed) }
        return settled { beginRestoring(path, expecting: stamp, kind, done: $0) }
    }

    private func settled(_ start: (@escaping Completion) -> Void) -> Outcome {
        var outcome = Outcome.unchanged(.changed)
        start { result, _ in outcome = result }
        settle()
        return outcome
    }

    private static func copyContents(from original: Int32, to new: Int32, length: off_t) -> Bool {
        let capacity = 1 << 20
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
        defer { buffer.deallocate() }
        var offset: off_t = 0
        while offset < length {
            let count = min(capacity, Int(length - offset))
            guard readFully(original, buffer, count, at: offset) else { return false }
            var done = 0
            while done < count {
                let written = pwrite(new, buffer + done, count - done, offset + off_t(done))
                if written < 0, errno == EINTR { continue }
                guard written > 0 else { return false }
                done += written
            }
            offset += off_t(count)
        }
        return true
    }

    /// Permissions, tags, and dates, in place of those `path` has.
    private static func copyDetails(from original: Int32, to path: String) -> Bool {
        // A read-only source makes a read-only copy.
        chmod(path, 0o600)
        let new = open(path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        guard new >= 0 else { return false }
        defer { close(new) }
        return fcopyfile(original, new, nil, copyfile_flags_t(COPYFILE_METADATA)) == 0
    }
}
