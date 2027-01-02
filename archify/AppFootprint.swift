//
//  AppFootprint.swift
//  archify
//

import CoreServices
import Foundation
import Security

/// The kinds of storage an app uses on the Mac, in the order they are shown.
enum FootprintCategory: Int, CaseIterable, Comparable {
    case application
    case applicationSupport
    case containers
    case caches
    case preferences
    case logs
    case backgroundItems

    var title: String {
        switch self {
        case .application: return "App"
        case .applicationSupport: return "Application Support"
        case .containers: return "Containers"
        case .caches: return "Caches"
        case .preferences: return "Preferences & Saved State"
        case .logs: return "Logs & Crash Reports"
        case .backgroundItems: return "Background Items"
        }
    }

    var systemImage: String {
        switch self {
        case .application: return "macwindow"
        case .applicationSupport: return "folder"
        case .containers: return "shippingbox"
        case .caches: return "archivebox"
        case .preferences: return "gearshape"
        case .logs: return "doc.text"
        case .backgroundItems: return "gearshape.2"
        }
    }

    static func < (lhs: FootprintCategory, rhs: FootprintCategory) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// How sure Archify is that an item belongs to an app.
enum FootprintConfidence: Int, Comparable {
    /// Named after the app's bundle identifier, or points into the app.
    case exact
    /// Used by more than one installed app, so it is not counted in any
    /// one app's total.
    case shared
    /// Named after something that starts with the app's bundle identifier,
    /// which can be another app from the same developer.
    case related
    /// Only the folder name matches the app's name.
    case name

    var note: String? {
        switch self {
        case .exact: return nil
        case .shared: return "Shared with other apps"
        case .related: return "May belong to another app from the same developer"
        case .name: return "Matched by name only"
        }
    }

    static func < (lhs: FootprintConfidence, rhs: FootprintConfidence) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

struct FootprintItem: Identifiable, Hashable {
    var id: String { path }
    let path: String
    let category: FootprintCategory
    let confidence: FootprintConfidence
    /// Space on disk, or nil when macOS did not let Archify read the item.
    let size: UInt64?
    /// False when part of the item could not be read, so `size` is a minimum.
    let isComplete: Bool
    /// Holds files besides caches, logs, and settings.
    var mayHoldDocuments = false

    var name: String { URL(fileURLWithPath: path).lastPathComponent }

    /// Surely the app's, and nothing in it the person may want back.
    var isSafeToPick: Bool {
        confidence == .exact && !mayHoldDocuments && (isComplete || category == .application)
    }

    /// Why it has to stay after all: it holds something by now that the
    /// person wasn't told about when they agreed.
    func concern(_ now: AppFootprintScanner.Inspection) -> String? {
        guard !mayHoldDocuments else { return nil }
        if now.mayHoldDocuments { return "It may hold documents by now, so it was left alone. Scan again to see what is in it." }
        guard isComplete, !now.isComplete else { return nil }
        return "Archify can't read all of it anymore, so it was left alone."
    }
}

enum ApplicationSource: String {
    case appStore = "App Store"
    case apple = "Apple"
    case other = "Other"
}

struct InstalledApplication: Hashable {
    let path: String
    let name: String
    let bundleIdentifier: String?
    let version: String?
    var build: String?
    let executableName: String?
    let alternateNames: [String]
    let teamIdentifier: String?
    let vendor: String?
    /// App group containers the app is entitled to use.
    var applicationGroups: [String] = []
    let source: ApplicationSource
    let lastUsed: Date?
}

extension InstalledApplication {
    /// Whether one of the copies is surely newer. Copies of the same build,
    /// and those whose versions can't be compared, are for the person to tell
    /// apart.
    func isOlder(than copies: [InstalledApplication]) -> Bool {
        copies.contains { copy in
            guard let mine = Self.numbers(version), let other = Self.numbers(copy.version) else { return false }
            if mine != other { return mine.lexicographicallyPrecedes(other) }
            guard let mine = Self.numbers(build), let other = Self.numbers(copy.build) else { return false }
            return mine.lexicographicallyPrecedes(other)
        }
    }

    /// 9.10.0 is 9.10, and comes after 9.3. Nil for one like "2.0 beta".
    private static func numbers(_ version: String?) -> [Int]? {
        guard let parts = version?.split(separator: ".", omittingEmptySubsequences: false), !parts.isEmpty else { return nil }
        var numbers = parts.compactMap { $0.allSatisfy(\.isNumber) ? Int($0) : nil }
        guard numbers.count == parts.count else { return nil }
        while numbers.last == 0 { numbers.removeLast() }
        return numbers
    }
}

struct AppFootprint: Identifiable {
    var id: String { app.path }
    let app: InstalledApplication
    let appType: String
    let architectures: [String]
    var items: [FootprintItem]
    /// Other copies of the same app found on this Mac.
    var duplicatePaths: [String] = []
    /// Another copy of the same app is a newer version or build.
    var isOlderCopy = false
    /// Optimize Apps made this app smaller.
    var isOptimized = false

    /// Space used by this app alone. Items shared with other apps are
    /// listed but not counted, so totals across apps add up.
    var totalSize: UInt64 {
        items.filter { $0.confidence != .shared }.reduce(0) { $0 + ($1.size ?? 0) }
    }

    var bundleSize: UInt64 {
        items.filter { $0.category == .application }.reduce(0) { $0 + ($1.size ?? 0) }
    }

    var dataSize: UInt64 { totalSize - bundleSize }

    var sharedSize: UInt64 {
        items.filter { $0.confidence == .shared }.reduce(0) { $0 + ($1.size ?? 0) }
    }

    var hasUnreadableItems: Bool { items.contains { $0.size == nil || !$0.isComplete } }

    func items(in category: FootprintCategory) -> [FootprintItem] {
        items.filter { $0.category == category }
    }

    func size(of category: FootprintCategory) -> UInt64 {
        items(in: category).filter { $0.confidence != .shared }.reduce(0) { $0 + ($1.size ?? 0) }
    }
}

/// Files with several names in a folder. Their space is free only once the
/// last name is gone, so they count once, and only when all their names are in
/// the folder.
struct HardLinks {
    private struct File: Hashable {
        let device: dev_t
        let number: UInt64
    }

    private var seen: [File: Int] = [:]

    mutating func countsNow(device: dev_t, file: UInt64, links: Int) -> Bool {
        guard links > 1 else { return true }
        let file = File(device: device, number: file)
        seen[file, default: 0] += 1
        return seen[file] == links
    }

    mutating func countsNow(_ path: String, links: Int) -> Bool {
        guard links > 1 else { return true }
        var info = stat()
        guard lstat(path, &info) == 0 else { return false }
        return countsNow(device: info.st_dev, file: UInt64(info.st_ino), links: Int(info.st_nlink))
    }
}

/// Finds the files an app keeps outside its bundle by matching the names
/// in the standard Library folders against each installed app. Only reads.
struct AppFootprintScanner {
    enum Rule {
        /// Entries named after a bundle identifier, such as
        /// `com.example.App`, `com.example.App.plist` or a sub-identifier.
        case identifier
        /// Entries named after a bundle identifier or the app's name.
        case identifierOrName
        /// App group containers named in an app's entitlements.
        case groupContainer
        /// Crash and hang reports, named after the executable.
        case diagnosticReports
        /// launchd property lists, matched by what they run.
        case launchItem
        /// Privileged helper tools, matched by name or by launchd jobs.
        case helperTool
    }

    struct Location {
        let directory: URL
        let category: FootprintCategory
        let rule: Rule
        /// In /Library, where only administrators can add items.
        var isSystemWide = false
    }

    let fileManager: FileManager
    let locations: [Location]
    let lastUsedDate: (URL) -> Date?

    private static let strippedSuffixes = [".plist", ".savedState", ".binarycookies"]
    private static let reportExtensions: Set<String> = ["ips", "crash", "diag", "hang", "spin"]

    init(
        homeLibrary: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library", isDirectory: true),
        systemLibrary: URL = URL(fileURLWithPath: "/Library", isDirectory: true),
        fileManager: FileManager = .default,
        lastUsedDate: @escaping (URL) -> Date? = AppFootprintScanner.spotlightLastUsedDate
    ) {
        self.fileManager = fileManager
        self.lastUsedDate = lastUsedDate

        func at(_ library: URL, _ path: String, _ category: FootprintCategory, _ rule: Rule) -> Location {
            Location(
                directory: library.appendingPathComponent(path, isDirectory: true),
                category: category,
                rule: rule,
                isSystemWide: library == systemLibrary
            )
        }

        locations = [
            at(homeLibrary, "Application Support", .applicationSupport, .identifierOrName),
            at(homeLibrary, "Application Scripts", .applicationSupport, .identifier),
            at(homeLibrary, "Containers", .containers, .identifier),
            at(homeLibrary, "Group Containers", .containers, .groupContainer),
            at(homeLibrary, "Caches", .caches, .identifierOrName),
            at(homeLibrary, "HTTPStorages", .caches, .identifier),
            at(homeLibrary, "WebKit", .caches, .identifier),
            at(homeLibrary, "Cookies", .caches, .identifier),
            at(homeLibrary, "Preferences", .preferences, .identifier),
            at(homeLibrary, "Preferences/ByHost", .preferences, .identifier),
            at(homeLibrary, "Saved Application State", .preferences, .identifier),
            at(homeLibrary, "Logs", .logs, .identifierOrName),
            at(homeLibrary, "Logs/DiagnosticReports", .logs, .diagnosticReports),
            at(homeLibrary, "LaunchAgents", .backgroundItems, .launchItem),
            at(systemLibrary, "Application Support", .applicationSupport, .identifierOrName),
            at(systemLibrary, "Caches", .caches, .identifier),
            at(systemLibrary, "Preferences", .preferences, .identifier),
            at(systemLibrary, "Logs", .logs, .identifierOrName),
            at(systemLibrary, "Logs/DiagnosticReports", .logs, .diagnosticReports),
            at(systemLibrary, "LaunchAgents", .backgroundItems, .launchItem),
            at(systemLibrary, "LaunchDaemons", .backgroundItems, .launchItem),
            at(systemLibrary, "PrivilegedHelperTools", .backgroundItems, .helperTool)
        ]
    }

    // MARK: - Apps

    func application(atPath path: String) -> InstalledApplication {
        let url = URL(fileURLWithPath: path, isDirectory: true)
        let info = ApplicationBundleInfo.infoDictionary(ofApplication: path) ?? [:]
        let fileName = url.deletingPathExtension().lastPathComponent
        let bundleIdentifier = (info["CFBundleIdentifier"] as? String)
            .flatMap { $0.isEmpty ? nil : $0 }
        let alternateNames = [
            info["CFBundleName"] as? String,
            info["CFBundleDisplayName"] as? String,
            fileName
        ]
        .compactMap { $0?.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty }

        let signing = Self.signingInfo(for: url)
        let source: ApplicationSource
        let fromAppStore = fileManager.fileExists(
            atPath: url.appendingPathComponent("Contents/_MASReceipt/receipt").path
        ) || fileManager.fileExists(
            atPath: url.appendingPathComponent("Wrapper/iTunesMetadata.plist").path
        )
        // Apple's App Store apps, such as Pages or Xcode, can be removed;
        // the apps that come with macOS can't.
        if fromAppStore {
            source = .appStore
        } else if bundleIdentifier?.lowercased().hasPrefix("com.apple.") == true {
            source = .apple
        } else {
            source = .other
        }

        return InstalledApplication(
            path: path,
            name: fileName,
            bundleIdentifier: bundleIdentifier,
            version: info["CFBundleShortVersionString"] as? String,
            build: info["CFBundleVersion"] as? String,
            executableName: info["CFBundleExecutable"] as? String,
            alternateNames: Array(NSOrderedSet(array: alternateNames)) as? [String] ?? alternateNames,
            teamIdentifier: signing.teamIdentifier,
            vendor: signing.vendor,
            applicationGroups: signing.applicationGroups,
            source: source,
            lastUsed: lastUsedDate(url)
        )
    }

    static func spotlightLastUsedDate(_ url: URL) -> Date? {
        guard let item = MDItemCreateWithURL(nil, url as CFURL) else { return nil }
        return MDItemCopyAttribute(item, kMDItemLastUsedDate) as? Date
    }

    /// The signing team, the developer name from the signing certificate,
    /// and the app groups the app is entitled to. Reads the signature
    /// without validating it, which is quick.
    static func signingInfo(
        for url: URL
    ) -> (teamIdentifier: String?, vendor: String?, applicationGroups: [String]) {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess,
              let code
        else {
            return (nil, nil, [])
        }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(
            code,
            SecCSFlags(rawValue: kSecCSSigningInformation | kSecCSRequirementInformation),
            &information
        ) == errSecSuccess,
        let info = information as? [String: Any]
        else {
            return (nil, nil, [])
        }

        let teamIdentifier = info[kSecCodeInfoTeamIdentifier as String] as? String
        var vendor: String?
        if let certificates = info[kSecCodeInfoCertificates as String] as? [SecCertificate],
           let leaf = certificates.first,
           let summary = SecCertificateCopySubjectSummary(leaf) as String? {
            vendor = vendorName(fromCertificateSummary: summary)
        }
        let entitlements = info[kSecCodeInfoEntitlementsDict as String] as? [String: Any]
        let groups = entitlements?["com.apple.security.application-groups"] as? [String] ?? []
        return (teamIdentifier, vendor, groups)
    }

    /// "Developer ID Application: Example Inc (ABCDE12345)" → "Example Inc".
    /// Apple's own signing certificates name Apple, not the developer.
    static func vendorName(fromCertificateSummary summary: String) -> String? {
        if summary == "Software Signing" || summary.hasPrefix("Apple ") {
            return summary == "Software Signing" ? "Apple" : nil
        }
        guard let colon = summary.firstIndex(of: ":") else { return nil }
        var name = summary[summary.index(after: colon)...]
            .trimmingCharacters(in: .whitespaces)
        if name.hasSuffix(")"), let open = name.lastIndex(of: "(") {
            name = name[..<open].trimmingCharacters(in: .whitespaces)
        }
        return name.isEmpty ? nil : name
    }

    // MARK: - Matching

    struct RelatedItem: Equatable {
        let path: String
        let category: FootprintCategory
        let confidence: FootprintConfidence
    }

    /// The items each installed app uses, keyed by app path. Identifier
    /// matches go to the app with the most specific bundle identifier and
    /// win over name matches. An item still claimed by several apps is
    /// listed for each of them as shared.
    func relatedItems(for apps: [InstalledApplication]) -> [String: [RelatedItem]] {
        // Apple's apps are part of macOS; their data is not listed.
        // Apple's data is part of macOS, including that of its App Store
        // apps, so none of it is listed.
        let candidates = apps.filter {
            $0.source != .apple && $0.bundleIdentifier?.lowercased().hasPrefix("com.apple.") != true
        }
        var byIdentifier: [String: [InstalledApplication]] = [:]
        var byName: [String: [InstalledApplication]] = [:]
        var byGroup: [String: [InstalledApplication]] = [:]
        var byExecutable: [String: [InstalledApplication]] = [:]
        for app in candidates {
            if let id = app.bundleIdentifier?.lowercased() {
                byIdentifier[id, default: []].append(app)
            }
            for name in Set(app.alternateNames.map { $0.lowercased() }) where Self.isDistinctiveName(name) {
                byName[name, default: []].append(app)
            }
            for group in Set(app.applicationGroups.map { $0.lowercased() }) {
                byGroup[group, default: []].append(app)
            }
            if let executable = app.executableName, Self.isDistinctiveName(executable) {
                byExecutable[executable.lowercased(), default: []].append(app)
            }
        }

        // Each path with the apps that claim it and how strongly.
        var claims: [String: (category: FootprintCategory, owners: [String: FootprintConfidence])] = [:]
        var order: [String] = []
        func claim(_ apps: [InstalledApplication], _ path: String, _ category: FootprintCategory, _ confidence: FootprintConfidence) {
            if claims[path] == nil {
                claims[path] = (category, [:])
                order.append(path)
            }
            for app in apps {
                let current = claims[path]?.owners[app.path]
                if current == nil || confidence < current! {
                    claims[path]?.owners[app.path] = confidence
                }
            }
        }

        var parts: [String: Set<String>] = [:]
        // An app's own extensions and helpers are part of it.
        func isPart(_ identifier: String, of apps: [InstalledApplication]) -> Bool {
            if identifier.hasSuffix(".shipit") { return true }
            return apps.contains { app in
                if parts[app.path] == nil { parts[app.path] = KnownApplications.bundleIdentifiers(inApplication: app.path) }
                return parts[app.path]?.contains(identifier) == true
            }
        }

        for location in locations {
            for entry in entries(in: location.directory) {
                let path = location.directory.appendingPathComponent(entry).path
                switch location.rule {
                case .identifier, .identifierOrName, .helperTool:
                    if let match = Self.owner(ofIdentifierEntry: entry, in: byIdentifier) {
                        let isExact = match.isWhole || isPart(match.identifier, of: match.apps)
                        claim(match.apps, path, location.category, isExact ? .exact : .related)
                    } else if location.rule == .identifierOrName,
                              let owners = byName[entry.lowercased()] {
                        claim(owners, path, location.category, .name)
                    }
                case .groupContainer:
                    if let owners = byGroup[entry.lowercased()] {
                        claim(owners, path, location.category, .exact)
                    }
                case .diagnosticReports:
                    if let executable = Self.executableName(ofReport: entry),
                       let owners = byExecutable[executable.lowercased()] {
                        claim(owners, path, location.category, .name)
                    }
                case .launchItem:
                    guard entry.hasSuffix(".plist"),
                          let job = LaunchJob(contentsOf: URL(fileURLWithPath: path))
                    else { continue }
                    for app in candidates {
                        if let confidence = job.confidence(for: app) { claim([app], path, location.category, confidence) }
                    }
                    let owners = candidates.filter { job.confidence(for: $0) == .exact }
                    guard !owners.isEmpty else { continue }
                    // Anything running as the user can add a launch agent
                    // to their own Library, so only a job an administrator
                    // installed can tie a root helper tool to an app.
                    if location.isSystemWide,
                       let program = job.helperToolPath(under: locations) {
                        claim(owners, program, .backgroundItems, .exact)
                    }
                }
            }
        }

        var result: [String: [RelatedItem]] = [:]
        for path in order {
            guard let claim = claims[path] else { continue }
            let strongest = claim.owners.values.min() ?? .name
            let kept = claim.owners.filter { $0.value == strongest }
            for appPath in kept.keys.sorted() {
                result[appPath, default: []].append(
                    RelatedItem(
                        path: path,
                        category: claim.category,
                        confidence: kept.count > 1 ? .shared : strongest
                    )
                )
            }
        }
        return result
    }

    /// The app with the longest bundle identifier that `entry` is named
    /// after: `com.example.app.helper.plist` belongs to `com.example.app`
    /// unless `com.example.app.helper` is itself installed.
    static func owner(
        ofIdentifierEntry entry: String,
        in byIdentifier: [String: [InstalledApplication]]
    ) -> (apps: [InstalledApplication], identifier: String, isWhole: Bool)? {
        var name = entry.lowercased()
        for suffix in strippedSuffixes where name.hasSuffix(suffix.lowercased()) {
            name.removeLast(suffix.count)
            break
        }
        var components = name.split(separator: ".", omittingEmptySubsequences: false)
        // Settings for this Mac alone end with its identifier.
        if components.count > 2, let last = components.last, UUID(uuidString: String(last)) != nil {
            components.removeLast()
            name = components.joined(separator: ".")
        }
        let count = components.count
        // A bundle identifier has at least two components.
        while components.count >= 2 {
            if let owners = byIdentifier[components.joined(separator: ".")] {
                return (owners, name, components.count == count)
            }
            components.removeLast()
        }
        return nil
    }

    /// "Example_2026-01-01-120000_Mac.ips" → "Example".
    static func executableName(ofReport entry: String) -> String? {
        let url = URL(fileURLWithPath: entry)
        guard reportExtensions.contains(url.pathExtension.lowercased()) else { return nil }
        let stem = url.deletingPathExtension().lastPathComponent
        guard let separator = stem.firstIndex(where: { $0 == "_" || $0 == "-" }) else { return nil }
        let name = String(stem[..<separator])
        return name.isEmpty ? nil : name
    }

    /// Names too short or too generic to tie a folder to one app.
    static func isDistinctiveName(_ name: String) -> Bool {
        let generic: Set<String> = [
            "apple", "google", "microsoft", "adobe", "mozilla", "caches",
            "logs", "crashreporter", "app", "application", "helper", "updater"
        ]
        return name.count >= 3 && !generic.contains(name.lowercased())
    }

    private func entries(in directory: URL) -> [String] {
        (try? fileManager.contentsOfDirectory(atPath: directory.path))?
            .filter { !$0.hasPrefix(".") }
            .sorted() ?? []
    }

    // MARK: - Sizes

    /// Space on disk, without following symbolic links. Returns nil when the
    /// item exists but cannot be read, such as another app's container
    /// before macOS has allowed access.
    func measure(path: String) -> (size: UInt64?, isComplete: Bool) {
        let found = inspect(path: path, category: .caches)
        return (found.size, found.isComplete)
    }

    struct Inspection {
        var size: UInt64?
        var isComplete: Bool
        /// The newest change to the item or anything in it.
        var modified: Date?
        var mayHoldDocuments = false

        /// Whether to warn about it. What can't be read may be a document.
        func mayHoldDocuments(in category: FootprintCategory) -> Bool {
            mayHoldDocuments || !isComplete && [.containers, .applicationSupport, .caches].contains(category)
        }
    }

    func inspect(path: String, category: FootprintCategory) -> Inspection {
        let url = URL(fileURLWithPath: path)
        let keys: Set<URLResourceKey> = [
            .isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey, .totalFileAllocatedSizeKey, .contentModificationDateKey, .linkCountKey
        ]
        guard let values = try? url.resourceValues(forKeys: keys) else {
            return Inspection(size: nil, isComplete: false)
        }
        var found = Inspection(size: 0, isComplete: true, modified: values.contentModificationDate)
        if values.isSymbolicLink == true || values.isDirectory != true {
            // A loose file can't include its other names in this item.
            let shared = values.isRegularFile == true && (values.allValues[.linkCountKey] as? Int ?? 1) > 1
            found.size = shared ? 0 : UInt64(values.totalFileAllocatedSize ?? 0)
            found.mayHoldDocuments = values.isRegularFile == true && Self.mayBeDocument("", in: category)
            return found
        }
        guard (try? fileManager.contentsOfDirectory(atPath: path)) != nil else {
            return Inspection(size: nil, isComplete: false, modified: found.modified)
        }

        // It may be the folder a website's data is in.
        found.mayHoldDocuments = Self.isPersonal(folders: [url.lastPathComponent])
        var total: UInt64 = 0
        var links = HardLinks()
        let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: Array(keys),
            options: [],
            errorHandler: { _, _ in
                found.isComplete = false
                return true
            }
        )
        while let enumerator, let child = enumerator.nextObject() as? URL {
            guard let values = try? child.resourceValues(forKeys: keys) else {
                found.isComplete = false
                continue
            }
            if let modified = values.contentModificationDate, modified > found.modified ?? .distantPast {
                found.modified = modified
            }
            if values.isRegularFile == true, values.isSymbolicLink != true {
                if links.countsNow(child.path, links: values.allValues[.linkCountKey] as? Int ?? 1) {
                    total += UInt64(values.totalFileAllocatedSize ?? 0)
                }
                if !found.mayHoldDocuments, category == .containers || category == .applicationSupport || category == .caches {
                    found.mayHoldDocuments = Self.mayBeDocument(
                        // Not by the length of `path`, which a link can change.
                        child.pathComponents.suffix(enumerator.level).joined(separator: "/"), in: category
                    )
                }
            }
        }
        found.size = total
        return found
    }

    /// Folders in a container for what an app can make again, or for its
    /// settings.
    private static let ordinaryContainerFolders = [
        "Caches", "Cookies", "HTTPStorages", "Logs", "Preferences", "Saved Application State", "SyncedPreferences", "WebKit"
    ].map { "Data/Library/\($0)/" } + ["Data/tmp/", "Data/SystemData/"]

    /// Whether one of the folders holds what a website or a web app saved on
    /// this Mac, or an editor's history of someone's files. No app can make
    /// those again.
    static func isPersonal(folders: [String]) -> Bool {
        let names = Set(folders.map { $0.lowercased() })
        return !names.isDisjoint(with: ["indexeddb", "localstorage", "local storage", "file system", localHistory])
            // Too common a name anywhere else.
            || names.contains("filesystem") && names.contains("websitedata")
    }

    static let localHistory = "localhistory"

    /// Whether a file may be something a person made, by where it is.
    static func mayBeDocument(_ relativePath: String, in category: FootprintCategory) -> Bool {
        let name = (relativePath as NSString).lastPathComponent
        if isPersonal(folders: relativePath.split(separator: "/").dropLast().map(String.init)) { return true }
        if [".DS_Store", ".CFUserTextEncoding", ".com.apple.containermanagerd.metadata.plist", "Container.plist"].contains(name) {
            return false
        }
        switch category {
        case .applicationSupport: return true
        case .containers: return !ordinaryContainerFolders.contains { relativePath.hasPrefix($0) }
        default: return false
        }
    }

    func footprintItems(
        for app: InstalledApplication,
        related: [RelatedItem],
        inspected: [String: Inspection]
    ) -> [FootprintItem] {
        let entries = [RelatedItem(path: app.path, category: .application, confidence: .exact)] + related
        return entries
            .map { entry in
                let found = inspected[entry.path] ?? inspect(path: entry.path, category: entry.category)
                return FootprintItem(
                    path: entry.path,
                    category: entry.category,
                    confidence: entry.confidence,
                    size: found.size,
                    isComplete: found.isComplete,
                    mayHoldDocuments: found.mayHoldDocuments(in: entry.category)
                )
            }
            .sorted {
                if $0.category != $1.category { return $0.category < $1.category }
                return ($0.size ?? 0) > ($1.size ?? 0)
            }
    }
}

/// Reads an app's Info.plist. iPhone and iPad apps installed on a Mac keep
/// theirs inside a wrapper rather than in Contents.
enum ApplicationBundleInfo {
    static let infoPaths = ["Contents/Info.plist", "WrappedBundle/Info.plist"]

    static func infoDictionary(ofApplication path: String) -> [String: Any]? {
        for infoPath in infoPaths {
            let url = URL(fileURLWithPath: path).appendingPathComponent(infoPath)
            if let info = NSDictionary(contentsOf: url) as? [String: Any] {
                return info
            }
        }
        return nil
    }
}

/// The parts of a launchd property list that tie it to an app.
struct LaunchJob {
    let label: String?
    let program: String?
    let associatedBundleIdentifiers: [String]

    init?(contentsOf url: URL) {
        guard let plist = NSDictionary(contentsOf: url) as? [String: Any] else { return nil }
        self.init(plist: plist)
    }

    init(plist: [String: Any]) {
        label = plist["Label"] as? String
        program = plist["Program"] as? String
            ?? (plist["ProgramArguments"] as? [String])?.first
        if let identifiers = plist["AssociatedBundleIdentifiers"] as? [String] {
            associatedBundleIdentifiers = identifiers
        } else if let identifier = plist["AssociatedBundleIdentifiers"] as? String {
            associatedBundleIdentifiers = [identifier]
        } else {
            associatedBundleIdentifiers = []
        }
    }

    /// Nil when nothing ties it to the app. A label that only starts like
    /// the app's identifier can be another app's from the same developer.
    func confidence(for app: InstalledApplication) -> FootprintConfidence? {
        if let program, program.hasPrefix(app.path + "/") {
            return .exact
        }
        guard let id = app.bundleIdentifier?.lowercased() else { return nil }
        if associatedBundleIdentifiers.contains(where: { $0.lowercased() == id }) {
            return .exact
        }
        guard let label = label?.lowercased() else { return nil }
        return label == id ? .exact : label.hasPrefix(id + ".") ? .related : nil
    }

    /// The job's program when it is a privileged helper tool, so it is
    /// listed with the job that runs it.
    func helperToolPath(under locations: [AppFootprintScanner.Location]) -> String? {
        guard let program else { return nil }
        for location in locations where location.rule == .helperTool {
            let directory = location.directory.path + "/"
            if program.hasPrefix(directory),
               !program.dropFirst(directory.count).contains("/") {
                return program
            }
        }
        return nil
    }
}
