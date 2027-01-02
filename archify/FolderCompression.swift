//
//  FolderCompression.swift
//  archify
//

import Foundation

/// A folder whose files macOS can store in less space. They keep their
/// contents, and apps open them as before.
struct CompressibleFolder: Identifiable, Equatable {
    struct File: Equatable {
        let path: String
        let stamp: FileStamp
        let savings: UInt64
    }

    var id: String { path }
    let path: String
    /// All files in it, also those that stay as they are.
    let size: UInt64
    let files: [File]
    let savings: UInt64
    /// Folders in it that couldn't be read.
    var unread: [String] = []
}

struct FolderCompressionScanner {
    /// Files someone still works on would go back to full size.
    static let quietInterval: TimeInterval = 30 * 24 * 60 * 60
    /// Files that must gain at least this share to be worth reading twice.
    static let smallestShare = 0.1

    /// Databases and disks of virtual machines change all the time, some
    /// without changing their dates.
    private static let skippedTypes: Set<String> = [
        "db", "db3", "sqlite", "sqlite3", "sqlitedb", "realm", "mdb", "ldb", "wal", "shm", "journal", "lock", "pid", "sock",
        "vmdk", "vdi", "vhd", "vhdx", "qcow2", "hdd", "hds", "raw", "img", "sparseimage", "iso", "dmg", "kdbx"
    ]
    /// Formats that are compressed already.
    private static let packedTypes: Set<String> = [
        "jpg", "jpeg", "png", "gif", "heic", "heif", "webp", "avif", "mp3", "m4a", "aac", "flac", "ogg", "opus", "mp4", "m4v", "mov",
        "mkv", "webm", "avi", "zip", "gz", "tgz", "xz", "7z", "bz2", "zst", "br", "lz4", "rar", "jar", "whl", "crate", "pkg", "docx",
        "xlsx", "pptx", "pages", "numbers", "key", "epub", "woff", "woff2", "ipa", "apk"
    ]

    let rules: ShrinkRules
    var now = Date()
    var cores = min(max(ProcessInfo.processInfo.activeProcessorCount / 2, 1), 6)

    /// Folders in the home folder worth checking: someone's own, and those
    /// developer tools fill with files that rarely change.
    static func suggestions(home: String = SpaceKind.home, rules: ShrinkRules) -> [String] {
        let tools: Set<String> = [
            ".bun", ".cargo", ".composer", ".conda", ".deno", ".gem", ".local", ".m2", ".npm", ".nuget", ".nvm", ".pnpm-store", ".pub-cache",
            ".pyenv", ".rbenv", ".rustup", ".sdkman", ".swiftpm", ".vscode", ".vscode-insiders", ".cursor", ".yarn"
        ]
        let names = (try? FileManager.default.contentsOfDirectory(atPath: home)) ?? []
        return names.sorted().filter { name in
            var info = stat()
            guard lstat(home + "/" + name, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return false }
            return (tools.contains(name) || !name.hasPrefix(".")) && rules.opens(name, in: home)
        }.map { home + "/" + $0 }
    }

    /// Largest savings first, without folders that wouldn't gain anything.
    /// Nil when canceled. Blocks until done.
    ///
    /// - Parameter unread: Gets the folders that couldn't be read, also those
    ///   in a folder that isn't listed.
    func folders(
        _ paths: [String], control: RunControl, unread: ([String]) -> Void = { _ in }, progress: @escaping (String) -> Void = { _ in }
    ) -> [CompressibleFolder]? {
        var missed: [String] = []
        var result: [CompressibleFolder] = []
        for path in paths {
            guard control.checkpoint() else { return nil }
            progress(path)
            guard let folder = folder(path, control: control) else { continue }
            missed += folder.unread
            if folder.savings >= 1_000_000 { result.append(folder) }
        }
        unread(missed)
        return control.isCanceled ? nil : result.sorted { $0.savings > $1.savings }
    }

    private struct Candidate {
        let path: String
        let type: String
        let length: UInt64
        let size: UInt64
        /// As it was when its age was checked.
        let stamp: FileStamp
    }

    /// What someone's folder is made of, measured on some files of every kind.
    private struct Sample {
        var read: UInt64 = 0
        var compressed: UInt64 = 0
        var share: Double { read == 0 ? 1 : min(Double(compressed) / Double(read), 1) }
    }

    func folder(_ path: String, control: RunControl) -> CompressibleFolder? {
        let lock = NSLock()
        var size: UInt64 = 0
        var candidates: [Candidate] = []
        let skippedFlags = UInt32(UF_COMPRESSED) | UInt32(UF_IMMUTABLE) | UInt32(SF_IMMUTABLE)
        let quiet = now.addingTimeInterval(-Self.quietInterval)
        let unread = FileWalk.run([path], opens: rules.opens, marksSync: rules.marksSync, isCanceled: { !control.checkpoint() }) { folder, entry, device in
            lock.lock()
            defer { lock.unlock() }
            size += entry.size
            // A file that shares its storage would need its own once it is
            // compressed. `clones` counts the file itself.
            guard entry.links == 1, entry.clones <= 1, entry.flags & skippedFlags == 0,
                  entry.length > 8 * 1024, entry.length <= UInt64(ApplicationThinner.largestCompressibleFile),
                  // Holes in a file already take no space.
                  entry.size >= entry.length / 2,
                  entry.modified.map({ $0 < quiet }) ?? false
            else { return }
            let type = (entry.name as NSString).pathExtension.lowercased()
            guard !Self.skippedTypes.contains(type), !Self.packedTypes.contains(type) else { return }
            guard let stamp = FileStamp(entry, device: device) else { return }
            candidates.append(Candidate(path: folder + "/" + entry.name, type: type, length: entry.length, size: entry.size, stamp: stamp))
        }
        guard !control.isCanceled else { return nil }

        // Some files of every kind, spread over the folder.
        var samples: [String: Sample] = [:]
        let byType = Dictionary(grouping: candidates, by: \.type)
        let chosen = byType.values.flatMap { files -> [Candidate] in
            let step = max(files.count / 48, 1)
            return stride(from: 0, to: files.count, by: step).map { files[$0] }
        }
        FileWalk.each(chosen, cores: cores, control: control) { file in
            guard let sample = TransparentCompression.sample(ofFileAtPath: file.path) else { return }
            lock.lock()
            samples[file.type, default: Sample()].read += sample.read
            samples[file.type, default: Sample()].compressed += sample.compressed
            lock.unlock()
        }
        guard !control.isCanceled else { return nil }

        var files: [CompressibleFolder.File] = []
        for candidate in candidates {
            guard let share = samples[candidate.type]?.share, share <= 1 - Self.smallestShare else { continue }
            let block: UInt64 = 4096
            let stored = (UInt64(Double(candidate.length) * share) / block + 1) * block
            // One that changed meanwhile isn't quiet any more.
            guard stored < candidate.size, FileStamp(path: candidate.path) == candidate.stamp else { continue }
            files.append(.init(path: candidate.path, stamp: candidate.stamp, savings: candidate.size - stored))
        }
        return CompressibleFolder(path: path, size: size, files: files, savings: files.reduce(0) { $0 + $1.savings }, unread: unread)
    }
}
