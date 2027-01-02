//
//  AppRemoval.swift
//  archify
//

import Foundation

/// Folders that macOS or every app relies on. Nothing in Archify moves one
/// of these, or a folder that holds one, whatever a list or a click says.
struct ImportantFolders {
    static let standardNames = [
        "Applications", "Desktop", "Documents", "Downloads", "Library", "Movies", "Music", "Pictures", "Public", "Sites"
    ]
    private static let libraryNames = [
        "Accounts", "Application Support", "Caches", "Calendars", "CloudStorage", "Containers", "Developer", "Fonts",
        "Group Containers", "Keychains", "LaunchAgents", "LaunchDaemons", "Logs", "Mail", "Messages", "Mobile Documents",
        "Mobile Documents/com~apple~CloudDocs", "Preferences", "PrivilegedHelperTools", "Safari"
    ]
    private static let system = [
        "/Applications/Utilities", "/System", "/Users/Shared", "/Volumes", "/bin", "/cores", "/dev", "/etc",
        "/opt/homebrew", "/private/etc", "/private/tmp", "/private/var", "/sbin", "/tmp", "/usr/local", "/var"
    ]

    static let current = ImportantFolders(home: NSHomeDirectory())

    private let paths: Set<String>

    init(home: String) {
        let home = TrashPolicy.realPath(home) ?? home
        var folders = Self.system + Self.libraryNames.map { "/Library/" + $0 }
        folders += [home] + (Self.standardNames + Self.libraryNames.map { "Library/" + $0 }).map { home + "/" + $0 }
        // Someone may keep Documents on another disk, behind a link.
        folders += folders.compactMap(TrashPolicy.realPath)
        // Every folder above one of them holds it.
        var paths: Set<String> = ["/"]
        for folder in folders {
            var path = folder
            while path != "/", !path.isEmpty, paths.insert(path.lowercased()).inserted {
                path = (path as NSString).deletingLastPathComponent
            }
        }
        self.paths = paths
    }

    func contains(_ path: String) -> Bool {
        // The top of another disk.
        if path.hasPrefix("/Volumes/"), path.split(separator: "/").count == 2 { return true }
        // Another user's home folder.
        if path.hasPrefix("/Users/"), path.split(separator: "/").count == 2 { return true }
        return paths.contains(path.lowercased())
    }
}

/// Decides whether Archify may move an item to the Trash. Only items
/// directly inside a folder Archify scanned qualify, so a stale or edited
/// path can never reach anything else.
struct TrashPolicy {
    /// Folders whose direct children may be moved to the Trash.
    let allowedDirectories: [String]
    /// Folders whose direct children may be moved only if they are apps.
    let applicationDirectories: [String]
    let fileManager: FileManager

    init(
        allowedDirectories: [String],
        applicationDirectories: [String] = [],
        fileManager: FileManager = .default
    ) {
        self.allowedDirectories = allowedDirectories.compactMap(Self.realPath)
        self.applicationDirectories = applicationDirectories.compactMap(Self.realPath)
        self.fileManager = fileManager
    }

    enum Refusal: Equatable {
        case outsideScannedFolders
        case behindLink
        case partOfMacOS
        case missing
        case needsAdministrator
        case protectedByMacOS
        case archifyItself
        case importantFolder
        /// Because of what is in the item.
        case contents(String)

        var message: String {
            switch self {
            case .outsideScannedFolders: return "Not in a folder Archify manages."
            case .behindLink: return "Its folder is a link to another place, so Archify left it alone. You can move it to the Trash in Finder."
            case .partOfMacOS: return "Part of macOS."
            case .missing: return "No longer exists."
            case .needsAdministrator: return "Needs an administrator. You can move it to the Trash in Finder."
            case .protectedByMacOS: return "Protected by macOS. Turn on Full Disk Access for Archify to remove it."
            case .archifyItself: return "Archify can't remove itself. Quit it and move it to the Trash in Finder."
            case .importantFolder: return "macOS and your apps rely on this folder, so Archify never moves it."
            case .contents(let reason): return reason
            }
        }
    }

    /// Nil when the item may be moved to the Trash.
    func refusal(for path: String) -> Refusal? {
        let url = URL(fileURLWithPath: path)
        let name = url.lastPathComponent
        guard path.hasPrefix("/"),
              url.standardized.path == path,
              !name.isEmpty, name != ".", name != ".."
        else {
            return .outsideScannedFolders
        }
        if name.lowercased().hasPrefix("com.apple.") || name.lowercased().hasPrefix("group.com.apple.") {
            return .partOfMacOS
        }
        if ImportantFolders.current.contains(path) { return .importantFolder }
        if let ownApplication = Self.ownApplication, Self.realPath(path) == ownApplication {
            return .archifyItself
        }
        // The parent is resolved, the item itself is not: a symbolic link is
        // moved as a link and never followed.
        guard let parent = Self.realPath(url.deletingLastPathComponent().path) else {
            return .missing
        }
        if ImportantFolders.current.contains(parent == "/" ? "/" + name : parent + "/" + name) { return .importantFolder }
        let isApplication = applicationDirectories.contains { $0.utf8.elementsEqual(parent.utf8) }
            && url.pathExtension.lowercased() == "app"
        guard allowedDirectories.contains(where: { $0.utf8.elementsEqual(parent.utf8) }) || isApplication else {
            return .outsideScannedFolders
        }
        // Someone may keep Downloads on another disk, behind a link. In
        // Library, one can lead from an app's caches to documents.
        let folder = url.deletingLastPathComponent().path
        let home = ArchifySupport.home
        if !parent.utf8.elementsEqual(Self.resolvingHome(folder, home: home).utf8) {
            let downloads = home + "/Downloads"
            guard folder == downloads || folder.hasPrefix(downloads + "/"),
                  let root = Self.realPath(downloads),
                  parent.utf8.elementsEqual((root + folder.dropFirst(downloads.count)).utf8)
            else { return .behindLink }
        }
        var info = stat()
        guard lstat(path, &info) == 0 else {
            return .missing
        }
        if isApplication, (info.st_mode & S_IFMT) != S_IFDIR {
            return .outsideScannedFolders
        }
        // Moving an item needs write access to the folder it is in, and
        // to the item itself when it is a folder. macOS privacy protection
        // reports EPERM; ordinary file permissions report EACCES.
        for target in (info.st_mode & S_IFMT) == S_IFDIR ? [parent, path] : [parent]
        where access(target, W_OK) != 0 {
            return errno == EPERM ? .protectedByMacOS : .needsAdministrator
        }
        return nil
    }

    /// Items that need an administrator but that Archify Helper may move,
    /// after the user enters an administrator password.
    func canMoveWithHelper(_ path: String) -> Bool {
        refusal(for: path) == .needsAdministrator
            && PrivilegedTrashRules.target(for: path, excludedApplication: Self.ownApplication) != nil
    }

    private static let ownApplication = realPath(Bundle.main.bundlePath)

    /// The path when only the home folder itself is behind a link.
    static func resolvingHome(_ path: String, home: String = NSHomeDirectory()) -> String {
        guard path == home || path.hasPrefix(home + "/"), let real = realPath(home) else { return path }
        return real + path.dropFirst(home.count)
    }

    /// Resolve the folder before the move. The last component can itself be a link.
    static func location(of path: String) -> String? {
        let item = path as NSString
        guard let folder = realPath(item.deletingLastPathComponent) else { return nil }
        return (folder == "/" ? "" : folder) + "/" + item.lastPathComponent
    }

    static func realPath(_ path: String) -> String? {
        guard let resolved = Darwin.realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}

struct TrashOutcome {
    let path: String
    /// Where the item went, or nil when it was not moved.
    let trashedPath: String?
    let error: String?
    /// What became of the job, when it is the file that starts one.
    var job: LaunchControl.Result?

    var needsRecovery = false
    var succeeded: Bool { trashedPath != nil }
}

/// A helper reply can arrive after the caller has already found the item.
final class TrashMoveReply {
    private let lock = NSLock()
    private var answered = false
    private var moved = false
    private let findMove: () -> String?
    private let lateMove: (String) -> Void

    init(findMove: @escaping () -> String?, lateMove: @escaping (String) -> Void) {
        self.findMove = findMove
        self.lateMove = lateMove
    }

    func receive(_ success: Bool, _ message: String?, report: (Bool, String?) -> Void) {
        lock.lock()
        let isFirst = !answered
        answered = true
        // Don't let a late answer race the lookup after a timeout.
        let found = isFirst && !success ? findMove() : nil
        let needsRecord = !moved && success
        if success || found != nil { moved = true }
        lock.unlock()

        if isFirst {
            report(success || found != nil, found ?? message)
        } else if needsRecord, let message {
            lateMove(message)
        }
    }
}

/// Starts and stops jobs of the person who is logged in.
enum LaunchControl {
    enum Result { case wasNotLoaded, stopped, stillLoaded, unknown }

    static func isLoaded(_ label: String, isDaemon: Bool = false, query: ([String]) -> Int32 = run) -> Bool? {
        switch query(["print", (isDaemon ? "system/" : "gui/\(getuid())/") + label]) {
        case 0: return true
        case 113: return false // launchctl couldn't find the service.
        default: return nil
        }
    }

    static func stop(_ label: String) -> Result {
        guard let loaded = isLoaded(label) else { return .unknown }
        guard loaded else { return .wasNotLoaded }
        _ = run(["bootout", "gui/\(getuid())/\(label)"])
        return isGone(label) ? .stopped : .stillLoaded
    }

    /// A job gets a moment to end.
    static func isGone(_ label: String, isDaemon: Bool = false) -> Bool {
        for _ in 0..<20 {
            guard let loaded = isLoaded(label, isDaemon: isDaemon) else { return false }
            if !loaded { return true }
            usleep(100_000)
        }
        return false
    }

    /// Starts a job whose property list was put back.
    static func start(_ path: String) -> Bool { run(["bootstrap", "gui/\(getuid())", path]) == 0 }

    private static func run(_ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        // Waiting for a process that never started stops the app.
        guard (try? process.run()) != nil else { return -1 }
        process.waitUntilExit()
        return process.terminationReason == .exit ? process.terminationStatus : -1
    }
}

/// What an item was when it was listed, so that something else that has its
/// name by now is never moved in its place.
struct ReviewedItem: Equatable {
    private let stamp: FileStamp
    private let isFolder: Bool

    init(stamp: FileStamp, isFolder: Bool) {
        self.stamp = stamp
        self.isFolder = isFolder
    }

    init?(path: String) {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        stamp = FileStamp(info)
        isFolder = info.st_mode & S_IFMT == S_IFDIR
    }

    /// Apps write inside their folders all the time, so a folder is the same
    /// as long as it is that folder. A file also has to be unchanged.
    func matches(_ path: String) -> Bool {
        guard let now = ReviewedItem(path: path), now.isFolder == isFolder else { return false }
        return isFolder ? now.stamp.file == stamp.file && now.stamp.device == stamp.device : now == self
    }

    /// Also when it changed since, as a log can while it moves.
    func isSameItem(_ path: String) -> Bool {
        guard let now = ReviewedItem(path: path) else { return false }
        return now.isFolder == isFolder && now.stamp.file == stamp.file && now.stamp.device == stamp.device
    }

    var token: String { ItemToken.of(stamp, isFolder: isFolder) }

    func protectsFolder(_ path: String) -> Bool {
        isFolder && ImportantFolders(home: ArchifySupport.home).contains(path)
    }

    /// Where the item is now, even if it was moved or renamed.
    var currentPath: String? {
        let descriptor = open("/.vol/\(UInt32(bitPattern: stamp.device))/\(stamp.file)", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        return fcntl(descriptor, F_GETPATH, &buffer) == 0 ? String(cString: buffer) : nil
    }

    /// The same folder it was. Files such as settings change all the time, so
    /// for one of those, what it is now.
    func updated(_ path: String) -> ReviewedItem? {
        if isFolder { return self }
        guard let current = ReviewedItem(path: path), !current.isFolder else { return nil }
        return current
    }

    static func all(_ paths: [String]) -> [String: ReviewedItem] {
        Dictionary(paths.compactMap { path in ReviewedItem(path: path).map { (path, $0) } }, uniquingKeysWith: { first, _ in first })
    }

    static let changedMessage = "It changed after it was listed, so it was left alone. Scan again to see it as it is now."

    /// Something else had its name by the time it moved, and couldn't go back.
    static func replacedMessage(in place: String) -> String {
        "It was replaced at the last moment, and what replaced it is now in the Trash as “\((place as NSString).lastPathComponent)”. Archify couldn't put it back. If you need it, move it out of the Trash in Finder."
    }
}

/// Moves items to the Trash, so every removal can be undone from Finder.
struct Trasher {
    let policy: TrashPolicy
    var fileManager: FileManager = .default
    /// What each item has to be still. Without it, only the policy decides.
    var reviewed: [String: ReviewedItem]?
    /// Stops a launchd job, by its label, once its property list is in the
    /// Trash.
    var stopLaunchAgent: (String) -> LaunchControl.Result = LaunchControl.stop

    var keeping: KeepOnlyOne?

    func moveToTrash(_ paths: [String], originals: [String: String] = [:]) -> [TrashOutcome] {
        paths.map { path in
            if let refusal = policy.refusal(for: path) {
                return TrashOutcome(path: path, trashedPath: nil, error: refusal.message)
            }
            guard let source = TrashPolicy.location(of: path),
                  source.utf8.elementsEqual((originals[path] ?? source).utf8),
                  policy.refusal(for: source) == nil else {
                return TrashOutcome(path: path, trashedPath: nil, error: ReviewedItem.changedMessage)
            }
            if let reviewed, reviewed[path]?.matches(source) != true {
                return TrashOutcome(path: path, trashedPath: nil, error: ReviewedItem.changedMessage)
            }
            if reviewed?[path]?.protectsFolder(path) == true || (source != path && reviewed?[path]?.protectsFolder(source) == true) {
                return TrashOutcome(path: path, trashedPath: nil, error: TrashPolicy.Refusal.importantFolder.message)
            }
            if path.lowercased().hasSuffix(".app"), OpenFiles.isRunning(in: source, patience: 0) {
                return TrashOutcome(path: path, trashedPath: nil, error: ApplicationThinner.runningMessage)
            }
            // Read first: the Trash may be closed to launchctl and Archify.
            let label = Self.isUserLaunchAgent(path) ? NSDictionary(contentsOfFile: source)?["Label"] as? String : nil
            do {
                if let reason = keeping?.reasonToStay(path) {
                    return TrashOutcome(path: path, trashedPath: nil, error: reason)
                }
                var trashed: NSURL?
                try fileManager.trashItem(at: URL(fileURLWithPath: source), resultingItemURL: &trashed)
                // Something may have taken its place in the last moment.
                if let expected = reviewed?[path], let place = trashed?.path, !expected.matches(place) {
                    if renamex_np(place, source, UInt32(RENAME_EXCL)) == 0 {
                        return TrashOutcome(path: path, trashedPath: nil, error: ReviewedItem.changedMessage)
                    }
                    // macOS may not let Archify look in the Trash. Only when
                    // it can see something else there is it the wrong item.
                    if ReviewedItem(path: place) != nil {
                        return TrashOutcome(path: path, trashedPath: nil, error: ReviewedItem.replacedMessage(in: place), needsRecovery: true)
                    }
                }
                if let keeping, !keeping.stillKept {
                    let confirmed = trashed?.path.flatMap { reviewed?[path]?.matches($0) == true ? $0 : nil }
                    if let place = confirmed, renamex_np(place, source, UInt32(RENAME_EXCL)) == 0 {
                        return TrashOutcome(path: path, trashedPath: nil, error: KeepOnlyOne.keptChangedMessage)
                    }
                    let name = trashed?.lastPathComponent ?? (path as NSString).lastPathComponent
                    return TrashOutcome(path: path, trashedPath: confirmed, error:
                        "The file you chose to keep changed or disappeared. Check for “\(name)” in Finder's Trash before you empty it. Archify couldn't put it back.",
                        needsRecovery: true)
                }
                // Stopped only once it has moved, so a failed move never
                // leaves a job stopped that loads again at the next login.
                return TrashOutcome(path: path, trashedPath: trashed?.path ?? path, error: nil, job: label.map(stopLaunchAgent))
            } catch {
                return TrashOutcome(path: path, trashedPath: nil, error: error.localizedDescription)
            }
        }
    }

    static func isUserLaunchAgent(_ path: String) -> Bool {
        let agents = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents").path
        let folder = (path as NSString).deletingLastPathComponent
        return path.hasSuffix(".plist") && (TrashPolicy.realPath(folder) ?? folder) == (TrashPolicy.realPath(agents) ?? agents)
    }
}

// MARK: - Leftovers

/// Data in the user's Library named after an app that is no longer on the
/// Mac. Only folders whose entries are named after bundle identifiers are
/// searched, so every match is tied to one identifier.
struct LeftoverGroup: Identifiable, Hashable {
    var id: String { identifier }
    let identifier: String
    let items: [FootprintItem]
    /// Changed recently, so something may still be using it.
    let isRecentlyModified: Bool
    /// An installed app comes from the same developer, so this may be a
    /// part of it, or data its apps share.
    let sharesDeveloper: Bool
    /// Only apps have sandbox containers, saved window state, or app
    /// scripts. Without one, the data may come from a command-line tool or
    /// a framework that is still in use.
    let hasAppEvidence: Bool

    /// The group without the items that are gone, or nil if none is left.
    func without(_ paths: Set<String>) -> LeftoverGroup? {
        let remaining = items.filter { !paths.contains($0.path) }
        return remaining.isEmpty ? nil : LeftoverGroup(
            identifier: identifier, items: remaining, isRecentlyModified: isRecentlyModified,
            sharesDeveloper: sharesDeveloper, hasAppEvidence: hasAppEvidence
        )
    }

    /// What the app kept may be the only copy of something the person made.
    var mayHoldDocuments: Bool { items.contains(where: \.mayHoldDocuments) }
    var isComplete: Bool { items.allSatisfy(\.isComplete) }

    var size: UInt64 { items.reduce(0) { $0 + ($1.size ?? 0) } }

    /// Safe to select without the user looking closer.
    var isRecommended: Bool { cautions.isEmpty }

    /// Why it isn't selected by default. The first matters most, and none
    /// hides another.
    var cautions: [String] {
        [
            mayHoldDocuments ? "May hold your documents" : nil,
            isRecentlyModified ? "Changed recently" : nil,
            sharesDeveloper ? "Same developer as an installed app" : nil,
            hasAppEvidence ? nil : "May belong to a tool, not an app",
            isComplete ? nil : "Couldn't be read completely"
        ].compactMap { $0 }
    }
}

struct LeftoverScanner {
    let homeLibrary: URL
    let fileManager: FileManager
    /// Data changed within this interval is never preselected.
    static let recentInterval: TimeInterval = 14 * 24 * 60 * 60

    init(
        homeLibrary: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library", isDirectory: true),
        fileManager: FileManager = .default
    ) {
        self.homeLibrary = homeLibrary
        self.fileManager = fileManager
    }

    var locations: [(directory: URL, category: FootprintCategory)] {
        [
            ("Application Support", FootprintCategory.applicationSupport),
            ("Application Scripts", .applicationSupport),
            ("Containers", .containers),
            ("Caches", .caches),
            ("HTTPStorages", .caches),
            ("WebKit", .caches),
            ("Cookies", .caches),
            ("Preferences", .preferences),
            ("Saved Application State", .preferences),
            ("Logs", .logs)
        ].map { (homeLibrary.appendingPathComponent($0.0, isDirectory: true), $0.1) }
    }

    var launchAgentsDirectory: URL {
        homeLibrary.appendingPathComponent("LaunchAgents", isDirectory: true)
    }

    /// Data written by macOS, developer tools, and frameworks that many apps
    /// include. It is never listed.
    static let excludedNamespaces = [
        "com.apple.", "group.", "systemgroup.", "org.cups.", "org.swift.", "net.java.",
        "org.python.", "org.sparkle-project.", "com.google.keystone.", "com.crashlytics.",
        "io.branch.", "com.segment.", "com.google.gmp.", "org.webkit.", "org.chromium.",
        "com.github.", "org.nodejs.", "homebrew.", "groups."
    ]
    private static let fileExtensions: Set<String> = [
        "log", "txt", "json", "db", "sqlite", "lock", "pid", "out", "err", "tmp", "dat", "bin", "cache", "xml"
    ]

    /// `com.example.App.plist` → `com.example.App`, if the entry is named
    /// like a bundle identifier with at least three parts. Team identifier
    /// and Mac Catalyst prefixes are removed.
    static func identifier(ofEntry entry: String) -> String? {
        var name = entry
        for suffix in [".plist", ".savedState", ".binarycookies"] where name.hasSuffix(suffix) {
            name.removeLast(suffix.count)
            break
        }
        if let dot = name.firstIndex(of: "."),
           name.distance(from: name.startIndex, to: dot) == 10,
           name[..<dot].allSatisfy({ ($0.isUppercase || $0.isNumber) && $0.isASCII }) {
            name = String(name[name.index(after: dot)...])
        }
        if name.lowercased().hasPrefix("maccatalyst.") {
            name.removeFirst("maccatalyst.".count)
        }
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 3,
              let last = parts.last, !fileExtensions.contains(last.lowercased()),
              parts.allSatisfy({ part in
                  !part.isEmpty && part.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
              }),
              parts[0].allSatisfy({ $0.isASCII })
        else {
            return nil
        }
        let lowered = name.lowercased()
        if excludedNamespaces.contains(where: { lowered.hasPrefix($0) }) {
            return nil
        }
        return name
    }

    /// True when `identifier` belongs to, or is shared by, a known app:
    /// either it starts with a known identifier, or a known identifier
    /// starts with it (data for a suite of apps).
    static func isKnown(_ identifier: String, known: Set<String>) -> Bool {
        let lowered = identifier.lowercased()
        var parts = lowered.split(separator: ".")
        while parts.count >= 2 {
            // A Catalyst app may be registered with the prefix the scanner strips.
            let candidate = parts.joined(separator: ".")
            if known.contains(candidate) || known.contains("maccatalyst." + candidate) { return true }
            parts.removeLast()
        }
        let prefix = lowered + "."
        let catalystPrefix = "maccatalyst." + prefix
        return known.contains { $0.hasPrefix(prefix) || $0.hasPrefix(catalystPrefix) }
    }

    /// True when `isInstalled` knows an app with `identifier` or with an
    /// identifier it starts with, as `isKnown` matches the apps Archify
    /// found: data named `com.example.app.helper` belongs to
    /// `com.example.app`.
    static func isRegistered(_ identifier: String, isInstalled: (String) -> Bool) -> Bool {
        var parts = identifier.split(separator: ".")
        while parts.count >= 2 {
            let candidate = parts.joined(separator: ".")
            if isInstalled(candidate) || isInstalled("maccatalyst." + candidate) { return true }
            parts.removeLast()
        }
        return false
    }

    /// Leftover data, grouped by identifier. `knownIdentifiers` must hold the
    /// lowercased identifier of every app and app component on the Mac.
    ///
    /// `isInstalled` is asked about each candidate as a second check, such
    /// as whether macOS has an app registered under that identifier.
    func leftovers(
        knownIdentifiers: Set<String>,
        isInstalled: (String) -> Bool = { _ in false },
        now: Date = Date()
    ) -> [LeftoverGroup] {
        var groups: [String: [(path: String, category: FootprintCategory)]] = [:]
        var names: [String: String] = [:]

        for location in locations {
            let entries = (try? fileManager.contentsOfDirectory(atPath: location.directory.path)) ?? []
            for entry in entries {
                guard let identifier = Self.identifier(ofEntry: entry),
                      !Self.isKnown(identifier, known: knownIdentifiers)
                else { continue }
                let key = identifier.lowercased()
                names[key] = names[key] ?? identifier
                groups[key, default: []].append(
                    (location.directory.appendingPathComponent(entry).path, location.category)
                )
            }
        }

        // A launch agent is a leftover only when it runs something from an
        // app that is gone.
        let agents = (try? fileManager.contentsOfDirectory(atPath: launchAgentsDirectory.path)) ?? []
        for entry in agents where entry.hasSuffix(".plist") {
            let path = launchAgentsDirectory.appendingPathComponent(entry).path
            guard let job = LaunchJob(contentsOf: URL(fileURLWithPath: path)),
                  let program = job.program,
                  let range = program.range(of: ".app/"),
                  !fileManager.fileExists(atPath: String(program[..<range.lowerBound]) + ".app"),
                  let identifier = Self.identifier(ofEntry: entry),
                  !Self.isKnown(identifier, known: knownIdentifiers)
            else { continue }
            let key = identifier.lowercased()
            names[key] = names[key] ?? identifier
            groups[key, default: []].append((path, .backgroundItems))
        }

        for (key, name) in names where Self.isRegistered(name, isInstalled: isInstalled) {
            groups[key] = nil
        }
        let developers = Set(knownIdentifiers.map(Self.developer))
        let appEvidence: Set<String> = ["Containers", "Saved Application State", "Application Scripts"]
        let scanner = AppFootprintScanner(homeLibrary: homeLibrary, fileManager: fileManager, lastUsedDate: { _ in nil })
        return groups.map { key, entries in
            var recent = false
            let items = entries.map { entry -> FootprintItem in
                let found = scanner.inspect(path: entry.path, category: entry.category)
                if let modified = found.modified, now.timeIntervalSince(modified) < Self.recentInterval {
                    recent = true
                }
                return FootprintItem(
                    path: entry.path,
                    category: entry.category,
                    confidence: .exact,
                    size: found.size,
                    isComplete: found.isComplete,
                    mayHoldDocuments: found.mayHoldDocuments(in: entry.category)
                )
            }
            return LeftoverGroup(
                identifier: names[key] ?? key,
                items: items,
                isRecentlyModified: recent,
                sharesDeveloper: developers.contains(Self.developer(of: key)),
                hasAppEvidence: entries.contains {
                    appEvidence.contains(URL(fileURLWithPath: $0.path).deletingLastPathComponent().lastPathComponent)
                }
            )
        }
        .sorted { $0.size > $1.size }
    }

    /// `com.example.app` → `com.example`.
    static func developer(of identifier: String) -> String {
        identifier.lowercased().split(separator: ".").prefix(2).joined(separator: ".")
    }
}

/// Every app on the Mac that Archify or Spotlight knows about, with the
/// identifiers of the extensions, helpers, and login items inside it.
enum KnownApplications {
    struct Result {
        let identifiers: Set<String>
        let applicationCount: Int
        /// False when Spotlight listed no apps, so apps outside the folders
        /// Archify searched may be missing.
        let includesSpotlight: Bool
    }

    /// The apps Archify found itself and those Spotlight lists. Spotlight
    /// may be off, or miss some apps, such as those in ~/Applications,
    /// which it often doesn't index, so the scanner also asks Launch
    /// Services about each leftover.
    static func find(including discoveredPaths: [String], spotlightPaths: [String] = spotlightApplicationPaths() ?? []) -> Result {
        let paths = Set(spotlightPaths).union(discoveredPaths)
        var identifiers = Set<String>()
        for path in paths {
            identifiers.formUnion(bundleIdentifiers(inApplication: path))
        }
        return Result(
            identifiers: identifiers,
            applicationCount: paths.count,
            includesSpotlight: !spotlightPaths.isEmpty
        )
    }

    static func spotlightApplicationPaths() -> [String]? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
        process.arguments = ["-0", "kMDItemContentType == 'com.apple.application-bundle'"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return applicationPaths(in: data)
    }

    static func applicationPaths(in data: Data) -> [String] {
        String(decoding: data, as: UTF8.self)
            .split(separator: "\0")
            .map(String.init)
            .filter { $0.lowercased().hasSuffix(".app") }
    }

    /// The app's identifier and those of bundles it ships inside it.
    static func bundleIdentifiers(inApplication path: String) -> Set<String> {
        var identifiers = Set<String>()
        func add(_ bundlePath: String) {
            let info = ApplicationBundleInfo.infoDictionary(ofApplication: bundlePath)
                ?? NSDictionary(contentsOfFile: bundlePath + "/Info.plist") as? [String: Any]
            if let id = info?["CFBundleIdentifier"] as? String, !id.isEmpty {
                identifiers.insert(id.lowercased())
            }
        }
        add(path)
        for folder in ["Contents/PlugIns", "Contents/Library/LoginItems", "Contents/Library/LaunchServices",
                       "Contents/Library/SystemExtensions", "Contents/Helpers", "Contents/Frameworks", "Contents/XPCServices",
                       "WrappedBundle/PlugIns", "WrappedBundle/Extensions"] {
            let directory = (path as NSString).appendingPathComponent(folder)
            for entry in (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? [] {
                let ext = (entry as NSString).pathExtension.lowercased()
                if ["app", "appex", "xpc", "systemextension", "framework"].contains(ext) || ext.isEmpty {
                    add((directory as NSString).appendingPathComponent(entry))
                }
            }
        }
        return identifiers
    }
}

// MARK: - Installers

struct InstallerFile: Identifiable, Hashable {
    var id: String { path }
    let path: String
    let size: UInt64
    let modified: Date?
    /// The name of an installed app this installer appears to be for. Only
    /// the names are compared, so it is never a reason to pick the file.
    let installedApp: String?

    var name: String { URL(fileURLWithPath: path).lastPathComponent }
}

struct InstallerScanner {
    static let extensions: Set<String> = ["dmg", "pkg", "mpkg", "xip"]
    let roots: [URL]
    let fileManager: FileManager

    init(
        roots: [URL] = [
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true),
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop", isDirectory: true)
        ],
        fileManager: FileManager = .default
    ) {
        self.roots = roots
        self.fileManager = fileManager
    }

    /// The folders searched: each root and the folders directly inside it.
    func directories() -> [URL] {
        roots.flatMap { root -> [URL] in
            let children = (try? fileManager.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isPackageKey],
                options: [.skipsHiddenFiles]
            )) ?? []
            let folders = children.filter {
                let values = try? $0.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isPackageKey])
                return values?.isDirectory == true && values?.isSymbolicLink != true && values?.isPackage != true
            }
            return [root] + folders
        }
    }

    /// Those of the folders Archify isn't allowed to look in.
    func unreadDirectories() -> [URL] {
        directories().filter { url in
            guard let folder = opendir(url.path) else { return errno != ENOENT && errno != ENOTDIR }
            closedir(folder)
            return false
        }
    }

    func installers(installedAppNames: [String]) -> [InstallerFile] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]
        let scanner = AppFootprintScanner(lastUsedDate: { _ in nil })
        var result: [InstallerFile] = []
        for directory in directories() {
            let entries = (try? fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: Array(keys),
                options: [.skipsHiddenFiles]
            )) ?? []
            for url in entries where Self.extensions.contains(url.pathExtension.lowercased()) {
                guard let values = try? url.resourceValues(forKeys: keys), values.isSymbolicLink != true else { continue }
                // Older installer packages are directories. Disk images and archives are files.
                guard values.isRegularFile == true || (values.isDirectory == true && ["pkg", "mpkg"].contains(url.pathExtension.lowercased())) else { continue }
                let size = scanner.measure(path: url.path).size ?? 0
                result.append(
                    InstallerFile(
                        path: url.path,
                        size: size,
                        modified: values.contentModificationDate,
                        installedApp: Self.matchingApp(forInstaller: url.lastPathComponent, appNames: installedAppNames)
                    )
                )
            }
        }
        return result.sorted { $0.size > $1.size }
    }

    /// Words in installer names that only describe the download.
    private static let downloadWords: Set<String> = [
        "mac", "macos", "osx", "darwin", "universal", "apple", "silicon",
        "arm", "arm64", "aarch64", "intel", "x64", "x86", "amd64",
        "installer", "install", "setup", "latest", "stable", "release",
        "beta", "full", "offline", "signed", "v", "build", "update"
    ]

    /// "Visual-Studio-Code-1.2.dmg" and "VisualStudioCode_arm64.dmg" match
    /// "Visual Studio Code". Anything else in the name must be a version or
    /// describe the download, so "Pages-export.dmg" doesn't match "Pages".
    static func matchingApp(forInstaller fileName: String, appNames: [String]) -> String? {
        let words = Self.words((fileName as NSString).deletingPathExtension)
        return appNames
            .filter { name in
                let joined = Self.words(name).joined()
                guard joined.count >= 3 else { return false }
                var prefix = ""
                for (index, word) in words.enumerated() {
                    prefix += word
                    if prefix == joined {
                        return words.dropFirst(index + 1).allSatisfy(Self.describesDownload)
                    }
                    if !joined.hasPrefix(prefix) { return false }
                }
                return false
            }
            .max { Self.words($0).joined().count < Self.words($1).joined().count }
    }

    private static func words(_ name: String) -> [String] {
        name.lowercased()
            .split { !($0.isLetter || $0.isNumber) }
            .map(String.init)
    }

    private static func describesDownload(_ word: String) -> Bool {
        downloadWords.contains(word)
            || word.allSatisfy(\.isNumber)
            || (word.first == "v" && word.dropFirst().allSatisfy(\.isNumber))
    }
}
