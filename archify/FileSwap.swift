//
//  FileSwap.swift
//  archify
//

import Darwin
import Foundation

/// What a file looked like when it was scanned. If any of it is different
/// later, the file changed and is left alone.
struct FileStamp: Hashable {
    let device: dev_t
    let file: UInt64
    let length: Int64
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int

    init(_ info: stat) {
        device = info.st_dev
        file = UInt64(info.st_ino)
        length = Int64(info.st_size)
        modifiedSeconds = info.st_mtimespec.tv_sec
        modifiedNanoseconds = info.st_mtimespec.tv_nsec
    }

    init?(path: String) {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        self.init(info)
    }
}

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

/// The files apps have open right now. Asking macOS about one file takes
/// longer than listing them all, so the list is kept for a moment.
final class OpenFiles {
    private struct Identity: Hashable {
        let device: dev_t
        let file: UInt64
    }

    private let lock = NSLock()
    private var files: Set<Identity> = []
    private var readAt: Date?
    private let maximumAge: TimeInterval

    init(maximumAge: TimeInterval = 2) {
        self.maximumAge = maximumAge
    }

    func contains(_ stamp: FileStamp) -> Bool { contains(device: stamp.device, file: stamp.file) }

    func contains(device: dev_t, file: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if readAt.map({ -$0.timeIntervalSinceNow > maximumAge }) ?? true {
            files = Self.read()
            readAt = Date()
        }
        return files.contains(Identity(device: device, file: file))
    }

    /// Other users' apps, and macOS itself, are not readable. Those don't
    /// write to a person's own files, and a swap checks for changes anyway.
    private static func read() -> Set<Identity> {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let filled = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        let own = getpid()
        let stride = MemoryLayout<proc_fdinfo>.stride
        var found = Set<Identity>()
        for pid in pids.prefix(Int(max(filled, 0))) where pid > 0 && pid != own {
            let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            guard size > 0 else { continue }
            var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride + 32)
            let read = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &descriptors, Int32(descriptors.count * stride))
            for descriptor in descriptors.prefix(Int(max(read, 0)) / stride)
            where descriptor.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
                var info = vnode_fdinfo()
                let length = Int32(MemoryLayout<vnode_fdinfo>.size)
                guard proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDVNODEINFO, &info, length) == length else { continue }
                found.insert(Identity(
                    device: dev_t(bitPattern: info.pvi.vi_stat.vst_dev),
                    file: info.pvi.vi_stat.vst_ino
                ))
            }
        }
        return found
    }
}

/// Puts a file with the same contents, but less storage, in another's
/// place. The new file is finished and compared byte by byte first, and
/// then the two trade places in one step, so there is always a whole file
/// at the path, also if the Mac turns off halfway.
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

    private let openFiles: OpenFiles
    private let lock = NSLock()
    private let swapping = NSLock()
    /// Where new files are made: a folder macOS empties by itself, on the
    /// disk the files are on.
    private var workFolders: [dev_t: URL] = [:]

    init(openFiles: OpenFiles = OpenFiles()) {
        self.openFiles = openFiles
    }

    deinit {
        for folder in workFolders.values { try? FileManager.default.removeItem(at: folder) }
    }

    private static let keepAsIs = UInt32(UF_COMPRESSED | UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND)
        | UInt32(SF_DATALESS) | UInt32(SF_RESTRICTED)

    /// - Parameter prepare: Makes the new file at the path it gets, from the
    ///   original's open descriptor.
    /// - Parameter restoring: The new file is the larger one, and the
    ///   outcome says how much more it uses.
    func replace(_ path: String, expecting stamp: FileStamp, restoring: Bool = false, prepare: (Int32, String) -> Preparation) -> Outcome {
        let url = URL(fileURLWithPath: path)
        let name = url.lastPathComponent
        // Never through a link, wherever in the path it is.
        let folder = open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard folder >= 0 else { return .unchanged(.changed) }
        defer { close(folder) }
        let original = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard original >= 0 else { return errno == ENOENT ? .unchanged(.changed) : .unchanged(.unsupported) }
        defer { close(original) }

        var info = stat()
        guard fstat(original, &info) == 0, FileStamp(info) == stamp else { return .unchanged(.changed) }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_uid == geteuid(),
              info.st_flags & (restoring ? Self.keepAsIs & ~UInt32(UF_COMPRESSED) : Self.keepAsIs) == 0,
              let before = FileStorage(descriptor: original)
        else { return .unchanged(.unsupported) }
        guard !openFiles.contains(stamp) else { return .unchanged(.open) }

        guard let workFolder = workFolder(for: url, device: info.st_dev) else {
            return .failed("There is no place for the new file on this disk.")
        }
        let prepared = workFolder.appendingPathComponent(UUID().uuidString).path
        defer { unlink(prepared) }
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
        guard Self.haveSameContents(original, new, length: info.st_size) else {
            return .failed("The new file isn't identical, so the original was kept.")
        }
        guard fcntl(new, F_BARRIERFSYNC) == 0 || fsync(new) == 0 else { return .failed("The new file couldn't be saved.") }
        guard let after = FileStorage(descriptor: new), restoring || after.own < before.own else { return .unchanged(.notWorthIt) }

        func isStillOriginal(in folder: Int32, _ name: String) -> Bool {
            var now = stat()
            return fstatat(folder, name, &now, AT_SYMLINK_NOFOLLOW) == 0 && FileStamp(now) == stamp
        }
        // One at a time, so the folder can keep the date it was changed.
        swapping.lock()
        defer { swapping.unlock() }
        var folderInfo = stat()
        let hasFolderInfo = fstat(folder, &folderInfo) == 0
        defer {
            if hasFolderInfo {
                var times = [folderInfo.st_atimespec, folderInfo.st_mtimespec]
                futimens(folder, &times)
            }
        }
        guard isStillOriginal(in: folder, name) else { return .unchanged(.changed) }
        guard renameatx_np(AT_FDCWD, prepared, folder, name, UInt32(RENAME_SWAP)) == 0 else {
            return errno == EACCES || errno == EPERM ? .unchanged(.unsupported) : .failed(String(cString: strerror(errno)))
        }
        // An app may have saved the file in the moment before.
        guard isStillOriginal(in: AT_FDCWD, prepared) else {
            guard renameatx_np(AT_FDCWD, prepared, folder, name, UInt32(RENAME_SWAP)) == 0 else {
                // Can't happen on the same disk, but the newer file must
                // never be the one that is removed.
                let kept = url.deletingLastPathComponent().appendingPathComponent("Recovered \(name)").path
                rename(prepared, kept)
                return .failed("The file changed. Its newest version is “Recovered \(name)”.")
            }
            return .unchanged(.changed)
        }
        return .replaced(freed: max(before.own, after.own) - min(before.own, after.own))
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
    func merge(_ path: String, expecting stamp: FileStamp, with source: String, expecting sourceStamp: FileStamp) -> Outcome {
        replace(path, expecting: stamp) { original, prepared in
            let descriptor = open(source, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
            guard descriptor >= 0 else { return .unsupported }
            defer { close(descriptor) }
            var info = stat()
            guard fstat(descriptor, &info) == 0, FileStamp(info) == sourceStamp else { return .unsupported }
            guard fclonefileat(descriptor, AT_FDCWD, prepared, 0) == 0 else {
                return errno == ENOTSUP || errno == EXDEV ? .unsupported : .failed(String(cString: strerror(errno)))
            }
            return Self.copyDetails(from: original, to: prepared) ? .ready : .failed("Its details couldn't be copied.")
        }
    }

    /// Compresses the file the way macOS compresses its own. Apps read it
    /// as before, and it goes back to its full size when one changes it.
    func compress(_ path: String, expecting stamp: FileStamp) -> Outcome {
        replace(path, expecting: stamp) { original, prepared in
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
        }
    }

    /// Gives a merged file storage of its own again, or a compressed one its
    /// full size. The outcome says how much more it uses.
    func restore(_ path: String) -> Outcome {
        guard let stamp = FileStamp(path: path) else { return .unchanged(.changed) }
        return replace(path, expecting: stamp, restoring: true) { original, prepared in
            var info = stat()
            guard fstat(original, &info) == 0, let storage = FileStorage(descriptor: original) else { return .failed("It can't be read.") }
            // Neither compressed nor sharing: someone changed it since.
            guard info.st_flags & UInt32(UF_COMPRESSED) != 0 || storage.own < storage.allocated else { return .notWorthIt }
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
        }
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
