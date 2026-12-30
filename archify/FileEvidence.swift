//
//  FileEvidence.swift
//  archify
//

import CryptoKit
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

    init(device: dev_t, file: UInt64, length: Int64, modifiedSeconds: Int, modifiedNanoseconds: Int) {
        self.device = device
        self.file = file
        self.length = length
        self.modifiedSeconds = modifiedSeconds
        self.modifiedNanoseconds = modifiedNanoseconds
    }
}

/// Everything a file holds: its contents, its permissions, and what apps keep
/// with it. A size and a date can be the same after a change. This can't.
struct FileFingerprint: Codable, Equatable {
    let contents: Data
    let details: Data

    /// Nil when some of it can't be read.
    init?(descriptor: Int32) {
        var before = stat(), after = stat()
        guard fstat(descriptor, &before) == 0, let details = Self.details(of: descriptor) else { return nil }
        let capacity = 1 << 20
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
        defer { buffer.deallocate() }
        var hash = SHA256()
        var offset: off_t = 0
        while true {
            let read = pread(descriptor, buffer, capacity, offset)
            if read < 0, errno == EINTR { continue }
            guard read >= 0 else { return nil }
            if read == 0 { break }
            hash.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: read))
            offset += off_t(read)
        }
        guard fstat(descriptor, &after) == 0, offset == before.st_size, after.st_size == before.st_size else { return nil }
        contents = Data(hash.finalize())
        self.details = details
    }

    /// Of a regular file in an open folder, never through a link.
    init?(name: String, in folder: Int32) {
        let descriptor = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        self.init(descriptor: descriptor)
    }

    /// Permissions, tags, and what else apps keep with a file. Two that macOS
    /// sets by itself, and lets no app copy, are left out.
    static func details(of descriptor: Int32) -> Data? {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { return nil }
        var result = Data("\(info.st_mode) \(info.st_uid) \(info.st_gid) \(info.st_flags & UInt32(UF_HIDDEN | UF_NODUMP | UF_OPAQUE))".utf8)
        if let list = acl_get_fd_np(descriptor, ACL_TYPE_EXTENDED) {
            defer { acl_free(UnsafeMutableRawPointer(list)) }
            if let text = acl_to_text(list, nil) {
                result.append(contentsOf: Data(bytes: text, count: strlen(text)))
                acl_free(text)
            }
        }
        let length = flistxattr(descriptor, nil, 0, 0)
        guard length >= 0 else { return errno == ENOTSUP ? result : nil }
        var names = [CChar](repeating: 0, count: length)
        guard length == 0 || flistxattr(descriptor, &names, length, 0) == length else { return nil }
        let ignored: Set<String> = ["com.apple.provenance", "com.apple.macl"]
        for name in names.split(separator: 0).map({ String(decoding: $0.map(UInt8.init(bitPattern:)), as: UTF8.self) }).sorted() where !ignored.contains(name) {
            let size = fgetxattr(descriptor, name, nil, 0, 0, 0)
            guard size >= 0 else { return nil }
            var value = Data(count: size)
            guard size == 0 || value.withUnsafeMutableBytes({ fgetxattr(descriptor, name, $0.baseAddress, size, 0, 0) }) == size else { return nil }
            result.append(Data("\0\(name)\0\(size)\0".utf8))
            result.append(value)
        }
        return Data(SHA256.hash(data: result))
    }
}

/// The files apps have open right now. Asking macOS about one file takes
/// longer than listing them all, so the list is kept for a moment.
final class OpenFiles {
    struct Identity: Hashable {
        let device: dev_t
        let file: UInt64

        init(device: dev_t, file: UInt64) {
            self.device = device
            self.file = file
        }

        init(_ stamp: FileStamp) { self.init(device: stamp.device, file: stamp.file) }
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
            files = Self.read(onlyWriters: false)
            readAt = Date()
        }
        return files.contains(Identity(device: device, file: file))
    }

    /// The files an app could still write to, also those it closed but keeps
    /// mapped in memory. Always asks macOS.
    static func writers() -> Set<Identity> { read(onlyWriters: true).union(mappedForWriting()) }

    /// Like `writers`, for the files of an app. Running code is always
    /// mapped so that it could write, so what is mapped is listed apart.
    static func writersInApps() -> (open: Set<Identity>, mapped: Set<Identity>) {
        (read(onlyWriters: true), mappedForWriting())
    }

    /// Whether a program from inside the folder is running.
    static func isRunning(in folder: String) -> Bool {
        var found = false
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        eachProcess { pid in
            guard !found, proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return }
            found = String(cString: buffer).hasPrefix(folder + "/")
        }
        return found
    }

    private static func eachProcess(_ body: (pid_t) -> Void) {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let filled = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        let own = getpid()
        for pid in pids.prefix(Int(max(filled, 0))) where pid > 0 && pid != own { body(pid) }
    }

    /// Other users' apps, and macOS itself, are not readable. Those don't
    /// write to a person's own files, and a swap checks for changes anyway.
    private static func read(onlyWriters: Bool) -> Set<Identity> {
        let stride = MemoryLayout<proc_fdinfo>.stride
        var found = Set<Identity>()
        eachProcess { pid in
            let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            guard size > 0 else { return }
            var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride + 32)
            let read = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &descriptors, Int32(descriptors.count * stride))
            for descriptor in descriptors.prefix(Int(max(read, 0)) / stride)
            where descriptor.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
                var info = vnode_fdinfo()
                let length = Int32(MemoryLayout<vnode_fdinfo>.size)
                guard proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDVNODEINFO, &info, length) == length,
                      !onlyWriters || info.pfi.fi_openflags & UInt32(FWRITE) != 0
                else { continue }
                found.insert(Identity(device: dev_t(bitPattern: info.pvi.vi_stat.vst_dev), file: info.pvi.vi_stat.vst_ino))
            }
        }
        return found
    }

    /// `PROC_PIDREGIONPATHINFO2`, which the SDK leaves out: the next part of
    /// a process's memory that belongs to a file.
    private static let nextMappedFile: Int32 = 22

    private static func mappedForWriting() -> Set<Identity> {
        let length = Int32(MemoryLayout<proc_regionwithpathinfo>.size)
        var found = Set<Identity>()
        eachProcess { pid in
            var address: UInt64 = 0
            var info = proc_regionwithpathinfo()
            while proc_pidinfo(pid, nextMappedFile, address, &info, length) == length {
                let region = info.prp_prinfo, file = info.prp_vip.vip_vi.vi_stat
                if region.pri_max_protection & UInt32(VM_PROT_WRITE) != 0, file.vst_ino != 0 {
                    found.insert(Identity(device: dev_t(bitPattern: file.vst_dev), file: file.vst_ino))
                }
                let next = region.pri_address + region.pri_size
                guard next > address else { break }
                address = next
            }
        }
        return found
    }
}

/// What an item was when someone agreed to move it, in a form the helper can
/// compare. Apps write in their folders all the time, so a folder only has
/// to be that folder. A file has to be unchanged.
enum ItemToken {
    static func of(_ path: String) -> String? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        let item = "\(UInt32(bitPattern: info.st_dev)):\(info.st_ino)"
        guard info.st_mode & S_IFMT != S_IFDIR else { return item }
        let stamp = FileStamp(info)
        return item + ":\(stamp.length):\(stamp.modifiedSeconds):\(stamp.modifiedNanoseconds)"
    }
}

/// What an app was when someone looked at it. An update changes it. Removing
/// code or compressing doesn't.
struct AppRevision: Codable, Hashable {
    let text: String

    init?(path: String) {
        guard let app = FileSystemUtilities.identity(atPath: path, requireDirectory: true) else { return nil }
        var parts = ["\(app.device):\(app.inode)"]
        for file in ["Contents/Info.plist", "Contents/_CodeSignature/CodeResources", "WrappedBundle/Info.plist"] {
            let stamp = FileStamp(path: path + "/" + file)
            parts.append(stamp.map { "\($0.length):\($0.modifiedSeconds):\($0.modifiedNanoseconds)" } ?? "-")
        }
        text = parts.joined(separator: "/")
    }
}

/// The copy of Archify that is running. It never changes itself.
enum RunningArchify {
    static let path = Bundle.main.executablePath.flatMap(outermostApplication)

    static func isAt(_ path: String) -> Bool { isSame(path, as: self.path) }

    static func isSame(_ path: String, as own: String?) -> Bool {
        guard let own, let identity = FileSystemUtilities.identity(atPath: own) else { return false }
        return FileSystemUtilities.identity(atPath: path) == identity
    }

    /// The app a program belongs to, also when it is in a helper app inside.
    static func outermostApplication(of executable: String) -> String? {
        guard let end = executable.range(of: ".app/", options: .caseInsensitive) else { return nil }
        return String(executable[..<end.upperBound].dropLast())
    }
}
