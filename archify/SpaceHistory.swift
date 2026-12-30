//
//  SpaceHistory.swift
//  archify
//

import Foundation

/// The size of every large folder at the time of a scan, so a later scan
/// can show what grew. Only folder names and sizes, kept only on this Mac.
struct SpaceRecord: Codable, Equatable, Identifiable {
    var id: Date { date }
    let date: Date
    /// The folder that was scanned.
    let root: String
    /// A scan that macOS lets see more finds more, which isn't growth.
    let hasFullDiskAccess: Bool
    let size: UInt64
    /// Relative to the root. Folders that aren't listed were smaller than
    /// `smallestFolder`.
    let folders: [String: UInt64]
    /// The disk, as another one can be mounted under the same name.
    var volume: String?
    /// Folders macOS didn't let Archify read, relative to the root.
    var unread: Set<String>?

    static let smallestFolder: UInt64 = 10_000_000

    init(
        date: Date, root: String, hasFullDiskAccess: Bool, size: UInt64, folders: [String: UInt64],
        volume: String? = nil, unread: Set<String>? = nil
    ) {
        self.volume = volume
        self.unread = unread
        self.date = date
        self.root = root
        self.hasFullDiskAccess = hasFullDiskAccess
        self.size = size
        self.folders = folders
    }

    init(_ root: SpaceNode, hasFullDiskAccess: Bool, unread: [String] = [], date: Date = Date()) {
        var folders: [String: UInt64] = [:]
        func visit(_ node: SpaceNode, path: String) {
            for child in node.children {
                guard child.size >= Self.smallestFolder else { break }
                guard child.isDirectory else { continue }
                let childPath = path.isEmpty ? child.name : path + "/" + child.name
                folders[childPath] = child.size
                visit(child, path: childPath)
            }
        }
        visit(root, path: "")
        let prefix = root.name.hasSuffix("/") ? root.name : root.name + "/"
        self.init(
            date: date, root: root.name, hasFullDiskAccess: hasFullDiskAccess, size: root.size, folders: folders,
            volume: try? URL(fileURLWithPath: root.name).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString,
            unread: Set(unread.map { $0.hasPrefix(prefix) ? String($0.dropFirst(prefix.count)) : "" })
        )
    }

    /// Whether a difference between the two scans means something changed.
    /// Not when the disk is unknown, or its top folder couldn't be read.
    func isComparable(with other: SpaceRecord) -> Bool {
        root == other.root && volume != nil && volume == other.volume && hasFullDiskAccess == other.hasFullDiskAccess
            && !missesRoot && !other.missesRoot
    }

    /// An empty path stands for the scanned folder itself.
    private var missesRoot: Bool { unread?.contains("") ?? false }

    /// Folders only one of the scans could read.
    func readDifferently(from other: SpaceRecord) -> Set<String> {
        (unread ?? []).symmetricDifference(other.unread ?? [])
    }
}

/// A folder that uses more, or less, than it did.
struct SpaceChange: Identifiable, Equatable {
    var id: String { path }
    let path: String
    let before: UInt64
    let now: UInt64
    /// Wasn't there before, or was too small to be noted.
    var isNew: Bool { before == 0 }
    var grown: Int64 { Int64(now) - Int64(before) }

    /// The folders that explain the difference, largest growth first. A
    /// folder is listed instead of those above it when most of their growth
    /// is in it.
    static func between(_ old: SpaceRecord, _ new: SpaceRecord, smallest: Int64 = 50_000_000) -> [SpaceChange] {
        var children: [String: [String]] = [:]
        for path in Set(old.folders.keys).union(new.folders.keys) {
            children[(path as NSString).deletingLastPathComponent, default: []].append(path)
        }
        func change(_ path: String) -> SpaceChange {
            SpaceChange(path: path, before: old.folders[path] ?? 0, now: new.folders[path] ?? 0)
        }
        // A parent that only one scan could read fully must not replace
        // changes in the subfolders that both scans could read.
        let differing = old.readDifferently(from: new)
        func isComparable(_ path: String) -> Bool {
            !differing.contains { $0.isEmpty || ($0 + "/").hasPrefix(path + "/") || path.hasPrefix($0 + "/") }
        }
        /// What to list for `path`, and how much of its change that is.
        func visit(_ path: String) -> (listed: [SpaceChange], explained: Int64) {
            var listed: [SpaceChange] = []
            var explained: Int64 = 0
            for child in children[path] ?? [] {
                let own = change(child)
                // Something in it may have grown while something else shrank.
                let inside = visit(child)
                let rest = own.grown - inside.explained
                guard abs(rest) >= smallest, abs(own.grown) >= smallest, isComparable(child) else {
                    listed += inside.listed
                    explained += inside.explained
                    continue
                }
                if inside.listed.allSatisfy({ ($0.grown > 0) == (own.grown > 0) }) {
                    // What it holds is part of it, so it is listed only once.
                    // A smaller net change can hide how much the child grew.
                    let isMostlyInside = !inside.listed.isEmpty
                        && ((rest > 0) != (own.grown > 0) || abs(rest) <= abs(own.grown) / 2)
                    listed += isMostlyInside ? inside.listed : [own]
                    explained += isMostlyInside ? inside.explained : own.grown
                } else {
                    // What went the other way would be hidden in the sum.
                    listed += inside.listed + [own]
                    explained += own.grown
                }
            }
            return (listed, explained)
        }
        return visit("").listed.sorted { ($0.grown, $1.path) > ($1.grown, $0.path) }
    }
}

/// Keeps the records in Archify's own folder.
struct SpaceHistory {
    static let maximumCount = 24
    let folder: URL

    init(folder: URL? = nil) {
        self.folder = folder ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Archify/Space History", isDirectory: true)
    }

    /// Newest first, for scans of the same folder.
    func records(of root: String) -> [SpaceRecord] {
        all().filter { $0.record.root == root }.map(\.record)
    }

    private func all() -> [(url: URL, record: SpaceRecord)] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.compactMap { url in
            guard let data = try? Data(contentsOf: url), let record = try? JSONDecoder().decode(SpaceRecord.self, from: data) else { return nil }
            return (url, record)
        }.sorted { $0.record.date > $1.record.date }
    }

    /// Of several scans on one day, the first and the last are kept.
    func add(_ record: SpaceRecord, calendar: Calendar = .current) {
        guard let data = try? JSONEncoder().encode(record) else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = folder.appendingPathComponent(UUID().uuidString + ".json")
        guard (try? data.write(to: url, options: .atomic)) != nil else { return }
        chmod(url.path, 0o600)
        let same = all().filter { $0.record.root == record.root }
        let today = same.filter { calendar.isDate($0.record.date, inSameDayAs: record.date) }
        for old in today.dropFirst().dropLast() + same.dropFirst(Self.maximumCount) {
            try? FileManager.default.removeItem(at: old.url)
        }
    }

    /// - Parameter root: Nil for every folder that was ever scanned.
    func removeAll(of root: String? = nil) {
        for (url, record) in all() where root == nil || record.root == root { try? FileManager.default.removeItem(at: url) }
    }
}

/// Says which app a folder belongs to, for folders that apps keep in Library.
enum FolderOwner {
    private static let places = [
        "Library/Application Support/", "Library/Caches/", "Library/Containers/", "Library/Group Containers/", "Library/HTTPStorages/",
        "Library/WebKit/", "Library/Logs/", "Library/Saved Application State/"
    ]

    /// - Parameter path: Relative to the home folder.
    static func name(of path: String, appName: (String) -> String?) -> String? {
        if path.hasPrefix("Library/Developer/") { return "Xcode" }
        guard let place = places.first(where: path.hasPrefix),
              let folder = path.dropFirst(place.count).split(separator: "/").first.map(String.init)
        else { return nil }
        // A group's name starts with the developer's team, or "group.".
        var identifier = folder
        for _ in 0..<2 {
            let parts = identifier.split(separator: ".", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { break }
            let isTeam = parts[0].count == 10 && parts[0].allSatisfy { $0.isNumber || ($0.isLetter && $0.isUppercase) }
            guard isTeam || parts[0] == "group" else { break }
            identifier = parts[1]
        }
        if let name = appName(identifier) { return name }
        return identifier.contains(".") ? nil : folder
    }
}
