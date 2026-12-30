//
//  SystemData.swift
//  archify
//

import Foundation

/// One of the things macOS shows only as "System Data" or "macOS" in its
/// storage settings, with what it is and what someone can do about it.
struct SystemDataPart: Identifiable, Equatable {
    enum Advice: Equatable {
        /// macOS or an app looks after it.
        case leave
        /// Opens the folder on the Storage map.
        case look(String)
        /// Cleanup lists what of it can go.
        case cleanup
        /// Cleanup lists it app by app.
        case caches
        /// Opens a page of System Settings.
        case settings(String)
        case trash
    }

    let id: String
    let title: String
    let explanation: String
    let size: UInt64
    let advice: Advice
    /// macOS didn't let Archify read all of it.
    var isIncomplete = false
}

struct SystemDataReport: Equatable {
    /// Largest first.
    let parts: [SystemDataPart]
    /// What macOS frees by itself when space runs low, already counted as
    /// available in Finder. Nil when macOS didn't say.
    let purgeable: UInt64?
    let snapshotCount: Int?
    let isIncomplete: Bool
    /// Whether macOS said how large its own parts are.
    var hasVolumes = true
}

struct SystemDataScanner {
    typealias Run = (_ tool: String, _ arguments: [String]) -> Data?

    var home = SpaceKind.home
    var run: Run = SystemDataScanner.output
    var isCanceled: () -> Bool = { false }

    static let smallestPart: UInt64 = 20_000_000
    private static let neverComplete: Set<String> = ["temporary", "shared", "services"]

    /// Blocks until done. Only reads.
    func report() -> SystemDataReport {
        var parts = volumeParts()
        let hasVolumes = parts.count == Self.volumePartCount
        parts += libraryParts()
        parts += folderParts()
        return SystemDataReport(
            parts: parts.filter { $0.size >= Self.smallestPart }.sorted { $0.size > $1.size },
            purgeable: Self.purgeable(),
            snapshotCount: snapshotCount(),
            // No app can read all of what macOS keeps for itself.
            isIncomplete: !parts.contains { $0.id == "library" } || parts.contains { $0.isIncomplete && !Self.neverComplete.contains($0.id) },
            hasVolumes: hasVolumes
        )
    }

    // MARK: Volumes

    private func volumeParts() -> [SystemDataPart] {
        guard let info = propertyList("/usr/sbin/diskutil", ["info", "-plist", "/"]),
              let container = info["APFSContainerReference"] as? String,
              let list = propertyList("/usr/sbin/diskutil", ["apfs", "list", "-plist", container])
        else { return [] }
        return Self.volumeParts(list)
    }

    static let volumePartCount = 4

    /// Without the parts whose size macOS didn't say.
    static func volumeParts(_ list: [String: Any]) -> [SystemDataPart] {
        let volumes = (list["Containers"] as? [[String: Any]])?.first?["Volumes"] as? [[String: Any]] ?? []
        var sizes: [String: UInt64] = [:]
        for volume in volumes {
            guard let role = (volume["Roles"] as? [String])?.first, let size = volume["CapacityInUse"] as? NSNumber else { continue }
            sizes[role, default: 0] += size.uint64Value
        }
        func part(_ id: String, _ title: String, _ explanation: String, _ roles: [String]) -> SystemDataPart? {
            // Not every Mac has a volume for updates.
            guard sizes[roles[0]] != nil else { return nil }
            return SystemDataPart(id: id, title: title, explanation: explanation, size: roles.reduce(0) { $0 + (sizes[$1] ?? 0) }, advice: .leave)
        }
        return [
            part("macos", "macOS", "The system itself. It is locked, so nothing can change or remove it.", ["System"]),
            part("startup", "Startup files", "What your Mac needs to start, and parts of macOS it loads, such as Safari and Apple Intelligence. macOS updates can leave this larger for a while.", ["Preboot"]),
            part("recovery", "Recovery and updates", "Repairs or reinstalls macOS when it can't start, and gets updates ready.", ["Recovery", "Update"]),
            part("memory", "Memory kept on disk", "Your Mac moves memory here when apps need more than it has, and when it sleeps. It shrinks after a restart.", ["VM"])
        ].compactMap { $0 }
    }

    static let startupDisk = FileManager.default.fileExists(atPath: "/System/Volumes/Data") ? "/System/Volumes/Data" : "/"

    static var isHomeOnStartupDisk: Bool {
        var home = stat(), disk = stat()
        return stat(NSHomeDirectory(), &home) != 0 || stat(startupDisk, &disk) != 0 || home.st_dev == disk.st_dev
    }

    private func snapshotCount() -> Int? {
        guard let data = run("/usr/bin/tmutil", ["listlocalsnapshots", Self.startupDisk]) else { return nil }
        return String(decoding: data, as: UTF8.self).components(separatedBy: "\n").filter { $0.hasPrefix("com.apple.TimeMachine.") }.count
    }

    private static func purgeable() -> UInt64? {
        let keys: Set<URLResourceKey> = [.volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey]
        guard let values = try? URL(fileURLWithPath: startupDisk).resourceValues(forKeys: keys),
              let free = values.volumeAvailableCapacity, let available = values.volumeAvailableCapacityForImportantUsage
        else { return nil }
        return UInt64(max(available - Int64(free), 0))
    }

    // MARK: Folders

    private struct Place {
        let id: String
        let title: String
        let explanation: String
        /// In the home folder's Library.
        let folders: [String]
        var advice: SystemDataPart.Advice?
    }

    /// What is worth telling apart in Library. Each is taken out of the
    /// folder it is in, so nothing counts twice.
    private static let places: [Place] = [
        Place(id: "backups", title: "iPhone and iPad backups", explanation: "Made when a device is backed up to this Mac. Delete old ones in Finder: select your device, then Manage Backups.", folders: ["Application Support/MobileSync/Backup"]),
        Place(id: "docker", title: "Docker", explanation: "One large file with all of Docker's images and containers. Remove what you don't use in Docker, and it shrinks.", folders: ["Containers/com.docker.docker"], advice: .leave),
        Place(id: "messages", title: "Messages", explanation: "Your conversations, with every photo and video in them.", folders: ["Messages"], advice: .settings("x-apple.systempreferences:com.apple.settings.Storage")),
        Place(id: "mail", title: "Mail", explanation: "Your email and its attachments, kept here so you can read them offline.", folders: ["Mail"], advice: .leave),
        Place(id: "developer", title: "Xcode and simulators", explanation: "Build files, debug symbols, and simulated devices. Cleanup lists what Xcode can make again.", folders: ["Developer"], advice: .cleanup),
        Place(id: "photos", title: "Photo analysis", explanation: "What your Mac works out about photos, such as who is in them.", folders: ["Containers/com.apple.mediaanalysisd", "Containers/com.apple.photoanalysisd"], advice: .leave),
        Place(id: "caches", title: "Caches", explanation: "Copies apps keep so they don't have to download or work something out again. Apps make them again when needed.", folders: ["Caches"], advice: .caches),
        Place(id: "logs", title: "Logs", explanation: "Notes apps write about what they did, for finding problems.", folders: ["Logs"], advice: .caches),
        Place(id: "appData", title: "App data", explanation: "What your apps store: settings, downloads, and your work in some of them. To remove an app with its data, use Applications.", folders: ["Application Support", "Containers", "Group Containers"])
    ]

    private func libraryParts() -> [SystemDataPart] {
        let library = home + "/Library"
        guard !isCanceled(), let root = scan(library) else { return [] }
        var taken: [String: UInt64] = [:]
        var parts: [SystemDataPart] = []
        var listed: UInt64 = 0
        for place in Self.places {
            var size: UInt64 = 0
            var isIncomplete = false
            for folder in place.folders {
                guard let node = Self.node(folder, in: root) else { continue }
                let inside = taken.filter { $0.key.hasPrefix(folder + "/") }.reduce(0) { $0 + $1.value }
                size += node.size - min(inside, node.size)
                isIncomplete = isIncomplete || node.isIncomplete
                taken[folder] = node.size - min(inside, node.size)
            }
            listed += size
            parts.append(SystemDataPart(
                id: place.id, title: place.title, explanation: place.explanation, size: size,
                advice: place.advice ?? .look(library + "/" + place.folders[0]), isIncomplete: isIncomplete
            ))
        }
        parts.append(SystemDataPart(
            id: "library", title: "Other files in your Library",
            explanation: "What macOS and apps keep for you alone, such as downloaded voices, web data, and iCloud files.",
            size: root.size - min(listed, root.size), advice: .look(library), isIncomplete: root.isIncomplete
        ))
        return parts
    }

    static func node(_ path: String, in root: SpaceNode) -> SpaceNode? {
        path.split(separator: "/").reduce(root) { node, name in node?.children.first { $0.name == name } }
    }

    private func folderParts() -> [SystemDataPart] {
        func part(_ id: String, _ title: String, _ explanation: String, _ paths: [String], _ advice: SystemDataPart.Advice) -> SystemDataPart {
            var size: UInt64 = 0
            var isIncomplete = false
            for path in paths where !isCanceled() {
                guard let node = scan(path) else {
                    isIncomplete = isIncomplete || FileManager.default.fileExists(atPath: path)
                    continue
                }
                size += node.size
                isIncomplete = isIncomplete || node.isIncomplete
            }
            return SystemDataPart(id: id, title: title, explanation: explanation, size: size, advice: advice, isIncomplete: isIncomplete)
        }
        // Apple silicon and Intel Macs keep them in different places.
        let homebrew = FileManager.default.fileExists(atPath: "/opt/homebrew") ? "/opt/homebrew" : "/usr/local"
        return [
            part("trash", "Trash", "Files you deleted. They use space until you empty it.", [home + "/.Trash"], .trash),
            part("temporary", "Temporary files", "What apps are working on right now. macOS clears it, mostly when you restart.", ["/private/var/folders", "/private/tmp"], .leave),
            part("shared", "Files for all users", "What apps and macOS keep for everyone on this Mac, such as sounds, fonts, and simulators.", ["/Library"], .look("/Library")),
            part("services", "macOS databases and logs", "What macOS keeps while it runs, such as the search index and logs.", ["/private/var/db", "/private/var/log"], .leave),
            part("homebrew", "Command-line tools", "Tools installed with Homebrew or by other installers.", ["/opt/homebrew", "/usr/local"], .look(homebrew))
        ]
    }

    private func scan(_ path: String) -> SpaceNode? {
        SpaceScanner().scan(path)
    }

    // MARK: Tools

    private func propertyList(_ tool: String, _ arguments: [String]) -> [String: Any]? {
        guard let data = run(tool, arguments) else { return nil }
        return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    }

    static func output(_ tool: String, _ arguments: [String]) -> Data? {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? data : nil
    }
}
