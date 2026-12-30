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

    var id: String { source.path }
    /// The file whose storage the others will share.
    let source: File
    /// The others, which can free space.
    let copies: [File]

    var name: String { (source.path as NSString).lastPathComponent }
    var files: [File] { [source] + copies }
    var length: UInt64 { UInt64(source.stamp.length) }
    var savings: UInt64 { copies.reduce(0) { $0 + $1.own } }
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
