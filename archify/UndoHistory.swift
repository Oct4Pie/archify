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

    init(kind: Kind, name: String?, count: Int, size: UInt64, date: Date = Date()) {
        id = UUID()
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
    /// Tells it apart from another item that got the same name in the
    /// Trash later.
    let device: Int32
    let file: UInt64

    init?(original: String, trashed: String) {
        var info = stat()
        guard lstat(trashed, &info) == 0 else { return nil }
        self.original = original
        self.trashed = trashed
        device = info.st_dev
        file = UInt64(info.st_ino)
    }

    enum State { case inTrash, gone, unknown }

    var state: State {
        var info = stat()
        guard lstat(trashed, &info) == 0 else { return errno == ENOENT || errno == ENOTDIR ? .gone : .unknown }
        return info.st_dev == device && UInt64(info.st_ino) == file ? .inTrash : .gone
    }

    /// Never replaces anything. Returns why it couldn't, or nil.
    func putBack() -> String? {
        let name = (original as NSString).lastPathComponent
        switch state {
        case .gone: return "“\(name)” is no longer in the Trash."
        case .unknown: return "macOS doesn't let Archify take “\(name)” out of the Trash. Use Put Back in Finder."
        case .inTrash: break
        }
        let folder = (original as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        guard renamex_np(trashed, original, UInt32(RENAME_EXCL)) != 0 else { return nil }
        switch errno {
        case EEXIST: return "There is a new “\(name)” where it was."
        case EACCES, EPERM: return "macOS doesn't let Archify put “\(name)” back. Use Put Back in Finder."
        default: return "“\(name)” couldn't be put back: \(String(cString: strerror(errno)))."
        }
    }
}

/// How taking something back went.
struct UndoSummary: Equatable {
    var restored = 0
    /// What it uses again.
    var size: UInt64 = 0
    var skipped = 0
    var problems: [String] = []
    var wasCanceled = false
}

/// What can be undone, kept in this person's Application Support folder.
struct UndoStore {
    static let maximumCount = 60
    let folder: URL

    init(folder: URL? = nil) {
        self.folder = folder ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Archify/Undo", isDirectory: true)
    }

    private func url(_ id: UUID, _ type: String) -> URL { folder.appendingPathComponent(id.uuidString + "." + type) }

    /// Newest first.
    func records() -> [UndoRecord] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }
            .compactMap { try? JSONDecoder().decode(UndoRecord.self, from: Data(contentsOf: $0)) }
            .sorted { $0.date > $1.date }
    }

    /// A run over a whole home folder changes hundreds of thousands of
    /// files, so their paths are kept compressed.
    @discardableResult
    func add<Item: Encodable>(_ record: UndoRecord, items: [Item]) -> Bool {
        guard !items.isEmpty else { return false }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let list = try (JSONEncoder().encode(items) as NSData).compressed(using: .lzfse) as Data
            // The record comes last, so one without its list never shows.
            try save(list, to: url(record.id, "items"))
            try save(JSONEncoder().encode(record), to: url(record.id, "json"))
        } catch {
            remove(record.id)
            return false
        }
        records().dropFirst(Self.maximumCount).forEach { remove($0.id) }
        return true
    }

    private func save(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        chmod(url.path, 0o600)
    }

    func items<Item: Decodable>(of id: UUID, as type: Item.Type) -> [Item] {
        guard let data = try? Data(contentsOf: url(id, "items")),
              let list = try? (data as NSData).decompressed(using: .lzfse) as Data
        else { return [] }
        return (try? JSONDecoder().decode([Item].self, from: list)) ?? []
    }

    func remove(_ id: UUID) {
        try? FileManager.default.removeItem(at: url(id, "json"))
        try? FileManager.default.removeItem(at: url(id, "items"))
    }

    /// Forgets what went to the Trash once none of it is there anymore.
    func removeEmptied() {
        for record in records() where record.kind == .trash {
            if items(of: record.id, as: TrashedItem.self).allSatisfy({ $0.state == .gone }) { remove(record.id) }
        }
    }

    // MARK: Undoing

    /// Blocks until done. What couldn't be undone stays in the record.
    func undo(_ record: UndoRecord, control: RunControl, cores: Int = 3, progress: @escaping (Double) -> Void = { _ in }) -> UndoSummary {
        var summary = UndoSummary()
        let lock = NSLock()
        func finish<Item: Encodable>(_ left: [Item], size: UInt64) {
            summary.wasCanceled = control.isCanceled
            remove(record.id)
            guard !left.isEmpty else { return }
            add(UndoRecord(kind: record.kind, name: left.count == 1 ? record.name : nil, count: left.count, size: size, date: record.date), items: left)
        }
        switch record.kind {
        case .trash:
            var left: [TrashedItem] = []
            let items = items(of: record.id, as: TrashedItem.self)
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
                    if Trasher.isUserLaunchAgent(item.original) { Trasher.bootstrapLaunchAgent(item.original) }
                }
                progress(Double(index + 1) / Double(items.count))
            }
            // Only all of it says how large it was.
            summary.size = summary.restored == items.count ? record.size : 0
            finish(left, size: left.count == items.count ? record.size : 0)
        case .merge, .compress:
            let paths = items(of: record.id, as: String.self)
            let swap = FileSwap()
            var done = Set<String>()
            var finished = 0
            FileWalk.each(paths, cores: cores, control: control) { path in
                let outcome = swap.restore(path)
                lock.lock()
                defer { lock.unlock() }
                finished += 1
                if finished % 50 == 0 || finished == paths.count { progress(Double(finished) / Double(paths.count)) }
                switch outcome {
                case .replaced(let size):
                    summary.restored += 1
                    summary.size += size
                    done.insert(path)
                case .unchanged(.open): summary.problems.append("“\((path as NSString).lastPathComponent)” is open in an app.")
                case .unchanged:
                    // Changed or deleted since, so there is nothing to undo.
                    summary.skipped += 1
                    done.insert(path)
                case .failed(let message): summary.problems.append("“\((path as NSString).lastPathComponent)”: \(message)")
                }
            }
            finish(paths.filter { !done.contains($0) }, size: record.size - min(summary.size, record.size))
        }
        return summary
    }
}
