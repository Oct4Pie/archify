//
//  FileSwap.swift
//  archify
//

import Darwin
import Foundation

/// How much of the disk a file uses.
struct FileStorage {
    /// All its storage, also what it shares with copies.
    let allocated: UInt64
    /// What only this file uses, so what is free once it is gone.
    let own: UInt64

    init?(descriptor: Int32) {
        // macOS counts only part of a compressed file in its own numbers.
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { return nil }
        guard info.st_flags & UInt32(UF_COMPRESSED) == 0 else {
            allocated = UInt64(max(info.st_blocks, 0)) * 512
            own = allocated
            return
        }
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(bitPattern: Int32(truncatingIfNeeded: ATTR_CMN_RETURNED_ATTRS))
        request.fileattr = attrgroup_t(ATTR_FILE_ALLOCSIZE)
        request.forkattr = attrgroup_t(ATTR_CMNEXT_PRIVATESIZE)
        var buffer = [UInt8](repeating: 0, count: 128)
        guard fgetattrlist(descriptor, &request, &buffer, buffer.count, UInt32(FSOPT_ATTR_CMN_EXTENDED)) == 0 else { return nil }
        var offset = MemoryLayout<UInt32>.size
        func next<T>(_ type: T.Type) -> T {
            defer { offset += MemoryLayout<T>.size }
            return buffer.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: type) }
        }
        let returned = next(attribute_set_t.self)
        guard returned.fileattr & attrgroup_t(ATTR_FILE_ALLOCSIZE) != 0 else { return nil }
        allocated = UInt64(max(next(off_t.self), 0))
        // Disks that can't share storage don't say.
        guard returned.forkattr & attrgroup_t(ATTR_CMNEXT_PRIVATESIZE) != 0 else {
            own = allocated
            return
        }
        own = min(UInt64(max(next(off_t.self), 0)), allocated)
    }

    init?(path: String) {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        self.init(descriptor: descriptor)
    }
}

/// Tells a file apart from others, also after a restart. Device numbers can
/// change then, so the disk's own identifier is used.
struct FileIdentity: Codable, Hashable {
    let volume: String
    let file: UInt64

    init?(path: String) {
        var info = stat()
        guard lstat(path, &info) == 0, let volume = Self.volume(of: path) else { return nil }
        self.volume = volume
        file = UInt64(info.st_ino)
    }

    private static func volume(of path: String) -> String? {
        var system = statfs()
        // A link's own disk, not that of what it points to.
        let folder = (path as NSString).deletingLastPathComponent
        guard statfs(folder.isEmpty ? "." : folder, &system) == 0 else { return nil }
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.volattr = attrgroup_t(bitPattern: Int32(truncatingIfNeeded: ATTR_VOL_INFO)) | attrgroup_t(ATTR_VOL_UUID)
        var buffer = [UInt8](repeating: 0, count: 32)
        let mount = withUnsafeBytes(of: system.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        guard getattrlist(mount, &request, &buffer, buffer.count, 0) == 0,
              buffer.withUnsafeBytes({ $0.loadUnaligned(as: UInt32.self) }) >= 20
        else { return mount }
        return NSUUID(uuidBytes: Array(buffer[4..<20])).uuidString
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

    /// A file that took the original's place, until the original is gone.
    private struct Swapped {
        let folder: Int32
        let name: String
        let original: String
        let stamp: FileStamp
        /// What both held when they traded places.
        let contents: FileFingerprint
        let new: FileStamp
        let freed: UInt64
        let done: Completion
    }

    private static let largestBatch = 64
    private static let largestBatchSize: Int64 = 512 << 20

    private let openFiles: OpenFiles
    /// Tests replace these two.
    var writers: () -> Set<OpenFiles.Identity> = OpenFiles.writers
    /// Where a version goes whose own folder can't be used anymore.
    var lastResort = NSHomeDirectory()
    var exchange: (_ prepared: String, _ folder: Int32, _ name: String) -> Int32 = {
        renameatx_np(AT_FDCWD, $0, $1, $2, UInt32(RENAME_SWAP)) == 0 ? 0 : errno
    }
    private let lock = NSLock()
    private let swapping = NSLock()
    private let settling = NSLock()
    private var swapped: [Swapped] = []
    /// Where new files are made: a folder macOS empties by itself, on the
    /// disk the files are on.
    private var workFolders: [dev_t: URL] = [:]
    /// A file that couldn't be put anywhere else is still in one of them.
    private var keepsWorkFolders = false

    init(openFiles: OpenFiles = OpenFiles()) {
        self.openFiles = openFiles
    }

    deinit {
        guard !keepsWorkFolders else { return }
        for folder in workFolders.values { try? FileManager.default.removeItem(at: folder) }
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
        _ path: String, expecting stamp: FileStamp, restoring: Bool = false,
        prepare: (Int32, String) -> Preparation, done: @escaping Completion
    ) {
        if let outcome = trade(path, expecting: stamp, restoring: restoring, prepare: prepare, done: done) {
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
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 1) { self.settle() }
        }
    }

    /// Nil once the new file is in place; `settle` then says how it went.
    private func trade(
        _ path: String, expecting stamp: FileStamp, restoring: Bool,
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

        guard let workFolder = workFolder(for: url, device: info.st_dev) else {
            return .failed("There is no place for the new file on this disk.")
        }
        let prepared = workFolder.appendingPathComponent(UUID().uuidString).path
        defer { if !isSwapped { unlink(prepared) } }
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

        // One at a time, so the folder can keep the date it was changed.
        swapping.lock()
        defer { swapping.unlock() }
        return Self.keepingDate(of: folder) {
            // Tags and permissions change this date, and not the others.
            var now = stat(), newInfo = stat()
            guard fstatat(folder, name, &now, AT_SYMLINK_NOFOLLOW) == 0, FileStamp(now) == stamp,
                  now.st_ctimespec.tv_sec == info.st_ctimespec.tv_sec, now.st_ctimespec.tv_nsec == info.st_ctimespec.tv_nsec
            else { return .unchanged(.changed) }
            guard made.details == old.details, FileFingerprint.details(of: new) == old.details else { return .failed("Its details couldn't be copied.") }
            guard fstat(new, &newInfo) == 0 else { return .failed("The new file can't be read.") }
            let problem = exchange(prepared, folder, name)
            guard problem == 0 else {
                return problem == EACCES || problem == EPERM ? .unchanged(.unsupported) : .failed(String(cString: strerror(problem)))
            }
            isSwapped = true
            lock.lock()
            swapped.append(Swapped(
                folder: folder, name: name, original: prepared, stamp: stamp, contents: old, new: FileStamp(newInfo),
                freed: max(before.own, after.own) - min(before.own, after.own), done: done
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
        guard !batch.isEmpty else { return }

        // Everyone who could write to an original opened it before the swap.
        // Whoever isn't listed now is done writing, and what the file holds
        // after that shows what they wrote.
        let writers = writers()
        var returned: [Swapped] = []
        for file in batch {
            let isOpen = writers.contains(OpenFiles.Identity(file.stamp))
            if !isOpen, holdsTheSame(file.original, at: AT_FDCWD, file, as: file.stamp) {
                // Whatever is at the path now has all of it, and any change
                // someone made since.
                unlink(file.original)
                close(file.folder)
                file.done(.replaced(freed: file.freed), file.new)
            } else if !writers.contains(OpenFiles.Identity(file.new)), holdsTheSame(file.name, at: file.folder, file, as: file.new),
                      putBack(file) {
                returned.append(file)
            } else {
                // Someone uses the new file already, it can't be read, or
                // the two can't trade places again. Either may have changes
                // the other doesn't, so both stay.
                let message = keep(file.original, for: file)
                close(file.folder)
                file.done(.failed(message), nil)
            }
        }
        guard !returned.isEmpty else { return }
        // The same for the new files, in case one was changed meanwhile.
        let later = self.writers()
        for file in returned {
            if !later.contains(OpenFiles.Identity(file.new)), holdsTheSame(file.original, at: AT_FDCWD, file, as: file.new) {
                unlink(file.original)
                file.done(.unchanged(writers.contains(OpenFiles.Identity(file.stamp)) ? .open : .changed), nil)
            } else {
                file.done(.failed(keep(file.original, for: file)), nil)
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

    /// Gives a version that has nowhere to go a name of its own. It never
    /// takes the place of another file, and is never removed.
    private func keep(_ path: String, for file: Swapped) -> String {
        let type = (file.name as NSString).pathExtension
        // A name can be too long already.
        let short = "Recovered \(UUID().uuidString)" + (type.isEmpty || type.count > 20 ? "" : "." + type)
        let names = ["Recovered \(file.name)"] + (2...99).map { "Recovered \($0) \(file.name)" } + [short]
        for name in names where renameatx_np(AT_FDCWD, path, file.folder, name, UInt32(RENAME_EXCL)) == 0 {
            return "“\(file.name)” was saved at the same moment. The other version is next to it, as “\(name)”."
        }
        // Its folder can't be used anymore. macOS never empties this one.
        let home = open(lastResort, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        defer { if home >= 0 { close(home) } }
        if home >= 0, renameatx_np(AT_FDCWD, path, home, short, UInt32(RENAME_EXCL)) == 0 {
            return "“\(file.name)” was saved at the same moment. The other version is in your home folder, as “\(short)”."
        }
        lock.lock()
        keepsWorkFolders = true
        lock.unlock()
        return "“\(file.name)” was saved at the same moment. The other version is at \(path). Copy it before you restart your Mac."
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

    private func workFolder(for url: URL, device: dev_t) -> URL? {
        lock.lock()
        defer { lock.unlock() }
        if let folder = workFolders[device] { return folder }
        let folder = try? FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true)
        var info = stat()
        guard let folder, stat(folder.path, &info) == 0, info.st_dev == device else { return nil }
        workFolders[device] = folder
        return folder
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
        begin(path, expecting: stamp, prepare: { original, prepared in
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
        begin(path, expecting: stamp, prepare: { original, prepared in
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
