import Darwin
import Compression
import Foundation
import Security

/// Folders Archify is working in, kept in its preferences until the work
/// finishes. A folder still listed when Archify opens was left by a crash,
/// a forced quit, or a power loss, and is recovered then.
final class TransactionRegistry {
    static let shared = TransactionRegistry()

    private static let key = "PendingTransactions"
    private static let disksKey = "PendingTransactionDisks"
    private let defaults: UserDefaults
    var volume: (String) -> String? = FileIdentity.volume(holding:)
    private let lock = NSLock()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var paths: [String] {
        lock.lock()
        defer { lock.unlock() }
        return defaults.stringArray(forKey: Self.key) ?? []
    }

    func add(_ directory: URL) {
        let disk = volume(directory.deletingLastPathComponent().path)
        change({ $0.insert(directory.path) }, disk: { $0[directory.path] = disk })
    }

    func remove(_ directory: URL) {
        change({ $0.remove(directory.path) }, disk: { $0[directory.path] = nil })
    }

    /// Cleanup can fail if the disk goes away while Archify is working.
    func removeIfGone(_ directory: URL) {
        var info = stat()
        if lstat(directory.path, &info) != 0, errno == ENOENT, canFind(directory) { remove(directory) }
    }

    /// A mount point or a folder name can belong to another disk now.
    /// Older records have no disk ID. Keep those on other volumes for review.
    func canFind(_ directory: URL) -> Bool {
        guard let disk = volume(directory.deletingLastPathComponent().path) else { return false }
        let known = defaults.dictionary(forKey: Self.disksKey)?[directory.path] as? String
        guard let known else { return !directory.path.hasPrefix("/Volumes/") }
        return known == disk && FileIdentity.isVolumeID(known)
    }

    private func change(_ update: (inout Set<String>) -> Void, disk: (inout [String: String]) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        var paths = Set(defaults.stringArray(forKey: Self.key) ?? [])
        update(&paths)
        defaults.set(paths.sorted(), forKey: Self.key)
        var disks = defaults.dictionary(forKey: Self.disksKey) as? [String: String] ?? [:]
        disk(&disks)
        defaults.set(disks, forKey: Self.disksKey)
        // Recorded before the work starts, so it must survive a crash.
        defaults.synchronize()
    }
}

struct ApplicationCopier {
    private let fileManager: FileManager
    private let dittoURL: URL
    private let registry: TransactionRegistry?

    init(
        fileManager: FileManager = .default,
        dittoURL: URL = URL(fileURLWithPath: "/usr/bin/ditto"),
        registry: TransactionRegistry? = nil
    ) {
        self.fileManager = fileManager
        self.dittoURL = dittoURL
        self.registry = registry
    }

    static let stagingPrefix = ".archify-copy-"
    static let destinationOpenMessage = "The app you want to replace is open. Quit it and try again."

    /// The unfinished copy was opened and hasn't quit, so its folder has to
    /// stay for now.
    struct CopyStillOpen: LocalizedError {
        var errorDescription: String? {
            "The copy is still open, so Archify stopped. Quit it when you are done with it. Archify tries to remove the unfinished copy when it next opens."
        }
    }

    /// Removes a staging folder, including a copy whose folders are
    /// read-only, as some apps' are.
    @discardableResult
    static func removeStagingFolder(at url: URL) -> Bool {
        if (try? FileManager.default.removeItem(at: url)) != nil {
            return true
        }
        makeFoldersChangeable(atPath: url.path)
        return (try? FileManager.default.removeItem(at: url)) != nil
    }

    /// Lets the owner change every folder at and under `path`, without
    /// following links.
    private static func makeFoldersChangeable(atPath path: String) {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            return
        }
        if info.st_mode & S_IRWXU != S_IRWXU {
            _ = chmod(path, (info.st_mode & 0o7777) | S_IRWXU)
        }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: path) else {
            return
        }
        for name in names {
            makeFoldersChangeable(atPath: (path as NSString).appendingPathComponent(name))
        }
    }

    /// Copies the app into `outputDirectory`, as `name` when given (for
    /// example "Example 2.app" to keep an existing copy), otherwise under
    /// its own name. Never overwrites anything.
    ///
    /// - Parameters:
    ///   - replacing: Moves the item that has the name out of the way once
    ///     the copy is ready, and returns how to put it back. That returns
    ///     where the item is instead when it can't be put back.
    ///   - prepare: Changes the copy before it gets its place and name.
    func copyApplication(
        from appPath: String,
        toDirectory outputDirectory: String,
        named name: String? = nil,
        replacing: ((String) throws -> () -> String?)? = nil,
        prepare: ((String) throws -> Void)? = nil
    ) throws -> String {
        let inputURL = URL(fileURLWithPath: appPath, isDirectory: true)
            .standardized
            .resolvingSymlinksInPath()
        let outputRootURL = URL(
            fileURLWithPath: outputDirectory,
            isDirectory: true
        )
        .standardized
        .resolvingSymlinksInPath()
        let outputName = name ?? inputURL.lastPathComponent
        guard outputName.lowercased().hasSuffix(".app"),
              !outputName.contains("/"),
              outputName != ".app"
        else {
            throw copyError(6, "The copy needs a valid app name.")
        }
        let outputURL = outputRootURL.appendingPathComponent(
            outputName,
            isDirectory: true
        )

        var isDirectory: ObjCBool = false
        guard inputURL.pathExtension.lowercased() == "app",
              fileManager.fileExists(
                atPath: inputURL.path,
                isDirectory: &isDirectory
              ),
              isDirectory.boolValue else {
            throw copyError(1, "Input is not an application bundle.")
        }

        isDirectory = false
        guard fileManager.fileExists(
            atPath: outputRootURL.path,
            isDirectory: &isDirectory
        ), isDirectory.boolValue else {
            throw copyError(2, "Output directory does not exist.")
        }

        guard !Self.contains(inputURL.path, outputRootURL.path) else {
            throw copyError(
                7,
                "Choose a destination outside the app you're copying."
            )
        }
        guard !Self.contains(outputURL.path, inputURL.path) else {
            throw copyError(
                11,
                "The app you're copying is inside the one that has this name. Choose another folder or name."
            )
        }

        guard inputURL.path != outputURL.path else {
            throw copyError(
                3,
                "Input and output application paths are identical."
            )
        }

        guard replacing != nil || !fileManager.fileExists(atPath: outputURL.path) else {
            throw copyError(
                4,
                "An application with the same name already exists at the destination."
            )
        }

        // Copy into a private folder Archify creates, then move the result
        // into place only if nothing exists there yet. A failed copy never
        // touches, or cleans up, anything Archify did not create. That folder
        // could be swapped out if other users can change the destination.
        guard let realOutputRoot = realpath(outputRootURL.path, nil) else {
            throw copyError(2, "Output directory does not exist.")
        }
        let trustedOutputRoot = String(cString: realOutputRoot)
        free(realOutputRoot)
        guard ApplicationThinner.isTrustedDirectory(trustedOutputRoot) else {
            throw copyError(
                10,
                "Choose a destination folder that other users can't change."
            )
        }
        // From here on use only the folder that was checked.
        let checkedRootURL = URL(fileURLWithPath: trustedOutputRoot, isDirectory: true)
        let checkedOutputURL = checkedRootURL.appendingPathComponent(
            outputName,
            isDirectory: true
        )
        let stagingURL = checkedRootURL.appendingPathComponent(
            Self.stagingPrefix + UUID().uuidString,
            isDirectory: true
        )
        registry?.add(stagingURL)
        guard mkdir(stagingURL.path, 0o700) == 0 else {
            registry?.remove(stagingURL)
            throw copyError(
                8,
                "Unable to prepare the destination folder for copying."
            )
        }
        var keepsStaging = false
        defer {
            if !keepsStaging {
                if Self.removeStagingFolder(at: stagingURL) {
                    registry?.remove(stagingURL)
                } else {
                    registry?.removeIfGone(stagingURL)
                }
            }
        }
        let stagedURL = stagingURL.appendingPathComponent(
            outputName,
            isDirectory: true
        )

        let process = Process()
        process.executableURL = dittoURL
        process.arguments = [
            "--rsrc",
            "--extattr",
            "--acl",
            inputURL.path,
            stagedURL.path
        ]
        var environment = ProcessInfo.processInfo.environment
        environment["DITTOABORT"] = "1"
        process.environment = environment

        let errorPipe = Pipe()
        process.standardError = errorPipe

        try process.run()
        // Drain stderr before waiting so a full pipe cannot stall ditto.
        let errorOutput = errorPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            let detail = String(
                data: errorOutput,
                encoding: .utf8
            )?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let detail, !detail.isEmpty {
                throw copyError(
                    Int(process.terminationStatus),
                    "Failed to copy app: \(detail)"
                )
            }
            throw copyError(
                Int(process.terminationStatus),
                "Failed to copy the application bundle."
            )
        }

        isDirectory = false
        guard fileManager.fileExists(
            atPath: stagedURL.path,
            isDirectory: &isDirectory
        ), isDirectory.boolValue else {
            throw copyError(
                5,
                "Copy completed without a valid destination app bundle."
            )
        }

        do {
            try prepare?(stagedURL.path)
            // The main app can quit before a program it started.
            if OpenFiles.isRunning(in: stagingURL.path) { throw CopyStillOpen() }
        } catch {
            guard error is CopyStillOpen || OpenFiles.isRunning(in: stagingURL.path) else { throw error }
            keepsStaging = true
            throw CopyStillOpen()
        }
        // Moving a folder to another parent needs write permission on the
        // folder itself, which some apps don't give their owner. Lend it
        // for the move, then put the app's permissions back.
        var stagedInfo = stat()
        guard lstat(stagedURL.path, &stagedInfo) == 0 else {
            throw copyError(5, "Copy completed without a valid destination app bundle.")
        }
        // Everything that can fail before this has. The old item is only
        // away until the next step works, or it is back.
        var putBack: (() -> String?)?
        if let replacing, fileManager.fileExists(atPath: checkedOutputURL.path) {
            guard !OpenFiles.isRunning(in: checkedOutputURL.path, patience: 0) else {
                throw copyError(12, Self.destinationOpenMessage)
            }
            putBack = try replacing(checkedOutputURL.path)
        }
        let originalMode = stagedInfo.st_mode & 0o7777
        let lendsWrite = originalMode & S_IWUSR == 0
        if lendsWrite {
            _ = chmod(stagedURL.path, originalMode | S_IWUSR)
        }
        let renameStatus = stagedURL.path.withCString { from in
            checkedOutputURL.path.withCString { to in
                renamex_np(from, to, UInt32(RENAME_EXCL))
            }
        }
        let renameError = errno
        if lendsWrite {
            _ = chmod(
                renameStatus == 0 ? checkedOutputURL.path : stagedURL.path,
                originalMode
            )
        }
        guard renameStatus == 0 else {
            let place = putBack?().map { " The app that was there is at \($0)." } ?? ""
            if renameError == EEXIST {
                throw copyError(
                    4,
                    "An application with the same name already exists at the destination." + place
                )
            }
            throw copyError(
                9,
                "Unable to move the copied app into place." + place
            )
        }

        return checkedOutputURL.path
    }

    /// Whether `path` is the folder or is in it, whatever their spelling.
    static func contains(_ folder: String, _ path: String) -> Bool {
        guard let wanted = FileSystemUtilities.identity(atPath: folder) else { return false }
        var path = path
        while true {
            if FileSystemUtilities.identity(atPath: path) == wanted { return true }
            guard path.count > 1 else { return false }
            path = (path as NSString).deletingLastPathComponent
        }
    }

    private func copyError(_ code: Int, _ description: String) -> NSError {
        NSError(
            domain: "Archify.Copy",
            code: code,
            userInfo: [NSLocalizedDescriptionKey: description]
        )
    }
}

struct ApplicationDiscovery {
    let fileManager: FileManager

    init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
    }

    static func defaultRoots(fileManager: FileManager = .default) -> [URL] {
        let roots = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            fileManager.homeDirectoryForCurrentUser
                .appendingPathComponent("Applications", isDirectory: true)
        ]

        return roots.filter {
            var isDirectory: ObjCBool = false
            return fileManager.fileExists(atPath: $0.path, isDirectory: &isDirectory)
                && isDirectory.boolValue
        }
    }

    func discoverApplicationPaths(in roots: [URL]) -> [String] {
        var discovered = Set<String>()

        for root in roots {
            guard let entries = try? fileManager.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }

            for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                if RunningArchify.isAt(entry.path) { continue }
                if isApplicationDirectory(entry), isWithinRoot(entry.path, rootPath: root.path) {
                    discovered.insert(entry.standardized.resolvingSymlinksInPath().path)
                    continue
                }

                guard isPlainDirectory(entry),
                      let children = try? fileManager.contentsOfDirectory(
                        at: entry,
                        includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                        options: [.skipsHiddenFiles]
                      )
                else {
                    continue
                }

                for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
                where isApplicationDirectory(child) && isWithinRoot(child.path, rootPath: root.path) && !RunningArchify.isAt(child.path) {
                    discovered.insert(child.standardized.resolvingSymlinksInPath().path)
                }
            }
        }

        return discovered.sorted()
    }

    func isWithinRoot(_ path: String, rootPath: String) -> Bool {
        let candidate = URL(fileURLWithPath: path)
            .standardized
            .resolvingSymlinksInPath()
            .path
        let root = URL(fileURLWithPath: rootPath)
            .standardized
            .resolvingSymlinksInPath()
            .path
        return candidate.hasPrefix(root + "/")
    }

    private func isApplicationDirectory(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == "app" && isPlainDirectory(url)
    }

    private func isPlainDirectory(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(
            forKeys: [.isDirectoryKey, .isSymbolicLinkKey]
        ) else {
            return false
        }
        return values.isDirectory == true && values.isSymbolicLink != true
    }
}

struct LanguageResourceDiscovery {
    private let fileManager: FileManager

    init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
    }

    func languageResources(inApplication appPath: String) -> [String: [String]] {
        let appRoot = URL(fileURLWithPath: appPath, isDirectory: true)
            .standardized
            .resolvingSymlinksInPath()
            .path
        guard URL(fileURLWithPath: appRoot).pathExtension.lowercased() == "app",
              let enumerator = fileManager.enumerator(
                at: URL(fileURLWithPath: appRoot, isDirectory: true),
                includingPropertiesForKeys: [
                    .isDirectoryKey,
                    .isSymbolicLinkKey
                ],
                options: [.skipsHiddenFiles],
                errorHandler: { _, _ in true }
              )
        else {
            return [:]
        }

        var result: [String: [String]] = [:]
        // Only offer folders the code signature lets go; removing a folder
        // the seal requires would make the app fail signature checks.
        let sealedResources = SealedResourceIndex(applicationPath: appRoot)
        // Folders a link in the app points into, such as Sparkle's
        // fr_CA.lproj -> fr.lproj. Removing one leaves the link broken,
        // and macOS then rejects the app's signature.
        var linkedFolders = Set<String>()

        for case let url as URL in enumerator {
            let values = try? url.resourceValues(
                forKeys: [.isDirectoryKey, .isSymbolicLinkKey]
            )
            if values?.isSymbolicLink == true {
                if let folder = languageFolder(linkedFrom: url) {
                    linkedFolders.insert(folder)
                }
                continue
            }
            guard url.pathExtension.lowercased() == "lproj" else { continue }
            linkedFolders.formUnion(foldersLinked(fromInside: url))

            guard values?.isDirectory == true,
                  values?.isSymbolicLink != true,
                  let validatedPath = validatedLanguageResourcePath(
                    url.path,
                    inApplication: appRoot
                  )
            else {
                enumerator.skipDescendants()
                continue
            }

            if sealedResources.containsRequiredResources(
                inDirectory: validatedPath
            ) {
                enumerator.skipDescendants()
                continue
            }

            let language = url.deletingPathExtension().lastPathComponent
            result[language, default: []].append(validatedPath)
            enumerator.skipDescendants()
        }

        return result
            .mapValues { $0.filter { !linkedFolders.contains($0) }.sorted() }
            .filter { !$0.value.isEmpty }
    }

    /// The other language folders that links in this one need.
    private func foldersLinked(fromInside folder: URL) -> Set<String> {
        let enumerator = fileManager.enumerator(
            at: folder, includingPropertiesForKeys: [.isSymbolicLinkKey], options: [], errorHandler: { _, _ in true }
        )
        var found = Set<String>()
        while let url = enumerator?.nextObject() as? URL {
            guard (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true,
                  let linked = languageFolder(linkedFrom: url)
            else { continue }
            found.insert(linked)
        }
        // Its own links go with it.
        found.remove(folder.standardized.resolvingSymlinksInPath().path)
        return found
    }

    /// The language folder that the link at `url` points to or into, if any.
    private func languageFolder(linkedFrom url: URL) -> String? {
        guard let destination = try? fileManager.destinationOfSymbolicLink(
            atPath: url.path
        ) else {
            return nil
        }
        // Joined first: older versions of macOS drop a leading ../ when they
        // standardize a relative URL.
        let folder = url.deletingLastPathComponent().path
        var target = URL(
            fileURLWithPath: destination.hasPrefix("/") ? destination : folder + "/" + destination
        )
        .standardized
        .resolvingSymlinksInPath()
        while target.path != "/" {
            if target.pathExtension.lowercased() == "lproj" {
                return target.path
            }
            target.deleteLastPathComponent()
        }
        return nil
    }

    func validatedLanguageResourcePath(
        _ path: String,
        inApplication appPath: String
    ) -> String? {
        let appRoot = URL(fileURLWithPath: appPath, isDirectory: true)
            .standardized
            .resolvingSymlinksInPath()
            .path
        let candidate = URL(fileURLWithPath: path, isDirectory: true)
            .standardized
            .resolvingSymlinksInPath()
            .path

        guard URL(fileURLWithPath: appRoot).pathExtension.lowercased() == "app",
              candidate.hasPrefix(appRoot + "/"),
              URL(fileURLWithPath: candidate).pathExtension.lowercased() == "lproj"
        else {
            return nil
        }

        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(
            atPath: candidate,
            isDirectory: &isDirectory
        ), isDirectory.boolValue else {
            return nil
        }

        return candidate
    }
}

enum LanguageProtection {
    /// Legacy `.lproj` names used before ISO language codes.
    private static let legacyNames: [String: String] = [
        "english": "en",
        "french": "fr",
        "german": "de",
        "italian": "it",
        "japanese": "ja",
        "spanish": "es",
        "dutch": "nl"
    ]

    /// One key per language as people think of it: "English" and "en"
    /// share a key, as do "pt_BR" and "pt-BR".
    static func languageKey(_ folderName: String) -> String {
        if let code = legacyNames[folderName.lowercased()] {
            return code
        }
        return folderName.replacingOccurrences(of: "_", with: "-")
    }

    /// A readable name such as "French" or "Portuguese (Brazil)".
    static func displayName(
        forKey key: String,
        locale: Locale = .current
    ) -> String {
        if key.caseInsensitiveCompare("Base") == .orderedSame {
            return "Base"
        }
        let name = locale.localizedString(forIdentifier: key)
            ?? locale.localizedString(forLanguageCode: key)
            ?? key
        return name.prefix(1).uppercased() + name.dropFirst()
    }

    /// The base language code of an `.lproj` name or locale identifier,
    /// e.g. "en" for "en_GB", "en-US", or "English".
    static func languageCode(_ identifier: String) -> String {
        let lowercased = identifier.lowercased()
        if let code = legacyNames[lowercased] {
            return code
        }
        return lowercased
            .split(whereSeparator: { $0 == "-" || $0 == "_" })
            .first
            .map(String.init) ?? lowercased
    }

    /// Language codes of the languages the user reads, from their system
    /// language preferences.
    static func preferredLanguageCodes(
        _ preferredLanguages: [String] = Locale.preferredLanguages
    ) -> Set<String> {
        Set(preferredLanguages.map(languageCode))
    }

    /// The app's development region, which macOS falls back to when no other
    /// localization matches. Bundles that omit it default to English.
    static func developmentLanguageCode(
        inApplication appPath: String
    ) -> String {
        let appURL = URL(fileURLWithPath: appPath, isDirectory: true)
        for plistURL in [
            appURL.appendingPathComponent("Contents/Info.plist"),
            appURL.appendingPathComponent("Info.plist")
        ] {
            guard let data = try? Data(contentsOf: plistURL),
                  let plist = try? PropertyListSerialization.propertyList(
                    from: data,
                    options: [],
                    format: nil
                  ) as? [String: Any]
            else {
                continue
            }
            if let region = plist["CFBundleDevelopmentRegion"] as? String,
               !region.isEmpty {
                return languageCode(region)
            }
            return "en"
        }
        return "en"
    }

    /// The folders to keep, whichever languages are chosen. An app is made
    /// of bundles with a language of their own to fall back to, so each one
    /// is looked at by itself. A bundle where nothing the person reads would
    /// be left keeps everything.
    static func protectedFolders(
        _ folders: [String],
        inApplication appPath: String,
        preferredLanguageCodes: Set<String>
    ) -> Set<String> {
        var owners: [String: (key: String, language: String)] = [:]
        func owner(of folder: String) -> (key: String, language: String) {
            let start = (folder as NSString).deletingLastPathComponent
            if let known = owners[start] { return known }
            var found = (key: appPath, language: developmentLanguageCode(inApplication: appPath))
            var directory = start
            while directory.count > appPath.count {
                if let info = NSDictionary(contentsOfFile: directory + "/Info.plist") {
                    let region = info["CFBundleDevelopmentRegion"] as? String ?? ""
                    // An app's own folder is the one with Contents in it.
                    if (directory as NSString).deletingLastPathComponent != appPath {
                        found = (directory, region.isEmpty ? "en" : languageCode(region))
                    }
                    break
                }
                directory = (directory as NSString).deletingLastPathComponent
            }
            owners[start] = found
            return found
        }
        var protected = Set<String>()
        for (_, folders) in Dictionary(grouping: folders, by: { owner(of: $0).key }) {
            let kept = folders.filter {
                let code = languageCode((($0 as NSString).lastPathComponent as NSString).deletingPathExtension)
                return code == "base" || code == owner(of: $0).language || preferredLanguageCodes.contains(code)
            }
            protected.formUnion(kept.isEmpty ? folders : kept)
        }
        return protected
    }

    static func protectedLanguages(
        _ languages: [String],
        developmentLanguageCode: String,
        preferredLanguageCodes: Set<String>
    ) -> Set<String> {
        Set(languages.filter {
            let code = languageCode($0)
            return code == developmentLanguageCode
                || preferredLanguageCodes.contains(code)
        })
    }
}

enum ApplicationBundleInspector {
    static func executablePaths(
        in appPath: String,
        fileManager: FileManager = .default
    ) -> [String] {
        let appURL = URL(fileURLWithPath: appPath, isDirectory: true)
        let resolvedAppPath = appURL.standardized.resolvingSymlinksInPath().path
        var paths: [String] = []

        let plistCandidates: [(URL, URL)] = [
            (
                appURL.appendingPathComponent("Contents/Info.plist"),
                appURL.appendingPathComponent("Contents/MacOS", isDirectory: true)
            ),
            (
                appURL.appendingPathComponent("Info.plist"),
                appURL
            )
        ]

        for (plistURL, executableDirectory) in plistCandidates {
            guard let data = try? Data(contentsOf: plistURL),
                  let plist = try? PropertyListSerialization.propertyList(
                    from: data,
                    options: [],
                    format: nil
                  ) as? [String: Any],
                  let executable = plist["CFBundleExecutable"] as? String,
                  !executable.isEmpty
            else {
                continue
            }

            let executableURL = executableDirectory.appendingPathComponent(executable)
            if let executablePath = canonicalRegularFilePath(
                executableURL,
                withinResolvedAppPath: resolvedAppPath,
                fileManager: fileManager
            ), !paths.contains(executablePath) {
                paths.append(executablePath)
            }
        }

        let macOSDirectory = appURL.appendingPathComponent("Contents/MacOS", isDirectory: true)
        if let executables = try? fileManager.contentsOfDirectory(at: macOSDirectory, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) {
            for executable in executables.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                guard let path = canonicalRegularFilePath(
                    executable,
                    withinResolvedAppPath: resolvedAppPath,
                    fileManager: fileManager
                ) else {
                    continue
                }
                if !paths.contains(path) {
                    paths.append(path)
                }
            }
        }

        return paths
    }

    private static func canonicalRegularFilePath(
        _ url: URL,
        withinResolvedAppPath appPath: String,
        fileManager: FileManager
    ) -> String? {
        let resolved = url.standardized.resolvingSymlinksInPath().path
        guard resolved.hasPrefix(appPath + "/"),
              let attributes = try? fileManager.attributesOfItem(atPath: resolved),
              (attributes[.type] as? FileAttributeType) == .typeRegular
        else {
            return nil
        }
        return resolved
    }
}

/// Identifies files that a bundle's code signature seals as plain resources.
///
/// A signed bundle records nested code (frameworks, helpers, plug-ins) by
/// cdhash, which survives removing an unused slice. Any other file, including
/// Mach-O files under Resources such as Electron `.node` modules, is sealed by
/// a hash of its full contents, so thinning it invalidates the enclosing
/// bundle's signature.
///
/// Not thread-safe; use from one thread at a time.
final class SealedResourceIndex {
    private struct Seal {
        /// Files sealed by content hash (resources, not nested code).
        var resources = Set<String>()
        /// Resources the signature requires to be present. Localization
        /// folders are normally sealed as optional and may be removed.
        var requiredResources = Set<String>()
    }

    private let rootPath: String
    private var sealingDirectories: [String: String?] = [:]
    private var seals: [String: Seal] = [:]

    init(applicationPath: String) {
        rootPath = applicationPath
    }

    /// Whether any bundle enclosing `path` seals it by content hash. Not
    /// only the innermost: a helper app kept in a framework's Resources
    /// folder (as older Sparkle versions do) has its own signature, yet the
    /// framework's seal also hashes its executables as plain files.
    func isSealedResource(_ path: String) -> Bool {
        enclosingSeals(of: (path as NSString).deletingLastPathComponent).contains { directory in
            path.hasPrefix(directory + "/")
                && seal(of: directory).resources.contains(String(path.dropFirst(directory.count + 1)))
        }
    }

    /// Whether removing `directory` would break an enclosing bundle's
    /// signature because its seal requires a file inside it.
    func containsRequiredResources(inDirectory directory: String) -> Bool {
        enclosingSeals(of: (directory as NSString).deletingLastPathComponent).contains { sealingDirectory in
            guard directory.hasPrefix(sealingDirectory + "/") else { return false }
            let prefix = String(directory.dropFirst(sealingDirectory.count + 1)) + "/"
            return seal(of: sealingDirectory).requiredResources.contains {
                $0.hasPrefix(prefix)
            }
        }
    }

    /// Every sealing directory at or above `directory`, innermost first.
    private func enclosingSeals(of directory: String) -> [String] {
        var result: [String] = []
        var next = sealingDirectory(for: directory)
        while let current = next {
            result.append(current)
            guard current != rootPath else { break }
            next = sealingDirectory(for: (current as NSString).deletingLastPathComponent)
        }
        return result
    }

    /// The innermost directory at or above `directory` whose
    /// `_CodeSignature/CodeResources` seals it, without leaving the app.
    private func sealingDirectory(for directory: String) -> String? {
        if let cached = sealingDirectories[directory] {
            return cached
        }

        let result: String?
        if directory != rootPath, !directory.hasPrefix(rootPath + "/") {
            result = nil
        } else if FileSystemUtilities.identity(
            atPath: codeResourcesPath(in: directory),
            requireRegularFile: true
        ) != nil {
            result = directory
        } else if directory == rootPath {
            result = nil
        } else {
            result = sealingDirectory(
                for: (directory as NSString).deletingLastPathComponent
            )
        }

        sealingDirectories[directory] = result
        return result
    }

    private func seal(of directory: String) -> Seal {
        if let cached = seals[directory] {
            return cached
        }

        var seal = Seal()
        if let data = FileManager.default.contents(
            atPath: codeResourcesPath(in: directory)
        ),
        let plist = try? PropertyListSerialization.propertyList(
            from: data,
            options: [],
            format: nil
        ) as? [String: Any],
        let files = (plist["files2"] ?? plist["files"]) as? [String: Any] {
            for (relativePath, entry) in files {
                let attributes = entry as? [String: Any]
                if attributes?["cdhash"] != nil || attributes?["symlink"] != nil {
                    continue
                }
                seal.resources.insert(relativePath)
                if attributes?["optional"] as? Bool != true {
                    seal.requiredResources.insert(relativePath)
                }
            }
        }

        seals[directory] = seal
        return seal
    }

    private func codeResourcesPath(in directory: String) -> String {
        (directory as NSString)
            .appendingPathComponent("_CodeSignature/CodeResources")
    }
}

final class ApplicationThinner {
    /// macOS protects notarized apps that have been opened from changes by
    /// other developers' software; Full Disk Access lifts that protection.
    static let changeNotPermittedMessage =
        "macOS protected this app from changes. No files were changed."
    /// Thinning was rolled back because the app's signature would break;
    /// every file is as it was.
    static let changedSinceScanMessage = "The app changed after it was scanned. Scan again to optimize it."
    static let unreadableMessage =
        "Archify can't read all of this app, so it can't tell which code the app needs."

    static let needsAllCodeMessage =
        "Parts of this app need different kinds of code, so removing any could break it."

    /// Refusals that leave the app as it was and don't stop it from being
    /// compressed.
    static func allowsCompressingAnyway(_ message: String?) -> Bool {
        message == thinningWouldBreakSignatureMessage || message == needsAllCodeMessage
    }

    static let inUseMessage =
        "A program is changing files in this app, so Archify left it as it was. Quit the program and try again."
    static let runningMessage =
        "A program in this app is running, maybe in the background, so Archify left the app as it was. Quit it and try again."
    static let archifyItselfMessage = "Archify can't change itself while it is open."
    static let alreadyChangingMessage = "Archify is changing this app already. Try again once that is done."

    static let thinningWouldBreakSignatureMessage =
        "Thinning would invalidate the application's existing code signature."

    enum SignaturePolicy {
        /// Keep the existing signature as it is: skip binaries sealed as
        /// resources, and roll back if the signature no longer passes the
        /// checks it passed before.
        case preserve
        /// The caller re-signs the whole app afterwards, so every universal
        /// binary may be thinned and the old signature is not checked.
        case willResign
    }

    /// What a transaction does to each file it replaces.
    private enum Operation {
        /// Remove every slice but this architecture's from universal binaries.
        /// Those stored compressed before stay compressed, whatever
        /// `compress` says.
        case thin(targetArchitecture: String, compress: Bool)
        /// Store files with macOS transparent compression. Their contents,
        /// and so the app's signature, stay the same.
        case compress

        var isCompress: Bool {
            if case .compress = self { return true }
            return false
        }
    }

    /// Files larger than this are left uncompressed; compressing reads the
    /// whole file into memory, several at a time.
    static let largestCompressibleFile: Int64 = 256 * 1024 * 1024

    private struct PreparedReplacement {
        let originalPath: String
        let relativePath: String
        let preparedPath: String
        let preparedName: String
        let originalIdentity: FileSystemIdentity
        /// The original's size and modification time when it was read, so
        /// a write into the same file before the swap is never undone.
        let originalStamp: ContentStamp
        let preparedIdentity: FileSystemIdentity
        /// What each held when it was ready.
        let originalContents: FileFingerprint
        let preparedContents: FileFingerprint
    }

    /// A file's size and modification time.
    struct ContentStamp: Equatable {
        let size: Int64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int

        init(_ info: stat) {
            size = Int64(info.st_size)
            modifiedSeconds = Int(info.st_mtimespec.tv_sec)
            modifiedNanoseconds = Int(info.st_mtimespec.tv_nsec)
        }

        init?(fileDescriptor fd: Int32) {
            var info = stat()
            guard fstat(fd, &info) == 0 else { return nil }
            self.init(info)
        }

        init?(directoryFD: Int32, name: String) {
            var info = stat()
            guard fstatat(directoryFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return nil }
            self.init(info)
        }
    }

    /// Writes a staged file's data to disk before it replaces an original,
    /// whose copy is deleted once the transaction succeeds.
    private func syncEntry(_ name: String, in directoryFD: Int32) -> Bool {
        let fd = openat(directoryFD, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return fsync(fd) == 0
    }

    private struct CommittedReplacement {
        let originalPath: String
        let relativePath: String
        let backupName: String
        let originalIdentity: FileSystemIdentity
        let replacementIdentity: FileSystemIdentity
        let originalContents: FileFingerprint
        let replacementContents: FileFingerprint
    }

    /// Tests replace this one.
    var writers: () -> (open: Set<OpenFiles.Identity>, mapped: Set<OpenFiles.Identity>) = OpenFiles.writersInApps
    var isRunning: (_ app: String, _ patience: TimeInterval) -> Bool = OpenFiles.isRunning
    /// For a copy that has to be small wherever it goes. Compressing a file
    /// that shares its storage with another one frees nothing on this disk.
    var compressesSharedFiles = false

    private let fileManager: FileManager
    /// Where transactions are staged instead of beside the app. The
    /// privileged helper passes a directory only root can change, so no other
    /// process can redirect the files it writes; it then also requires the
    /// app path to be the app's real path.
    private let stagingDirectory: URL?
    /// Records transactions beside apps, so a crash can be recovered from
    /// when Archify next opens. The helper finds its own in its staging
    /// directory instead.
    private let registry: TransactionRegistry?
    private let thinningQueue = DispatchQueue(
        label: "com.oct4pie.archify.thinning",
        qos: .userInitiated
    )

    /// The most files a transaction prepares at once: every core but one,
    /// so the Mac always has a core for other work.
    static var maximumParallelFiles: Int {
        max(1, ProcessInfo.processInfo.activeProcessorCount - 1)
    }

    /// Files prepared at once when the caller doesn't choose.
    static var defaultParallelFiles: Int {
        min(8, maximumParallelFiles)
    }

    init(
        fileManager: FileManager = .default,
        stagingDirectory: URL? = nil,
        registry: TransactionRegistry? = nil
    ) {
        self.fileManager = fileManager
        self.stagingDirectory = stagingDirectory
        self.registry = registry
    }

    /// `parallelFiles` is how many files are prepared at once, up to
    /// `maximumParallelFiles`.
    func thinApplication(
        atPath appPath: String,
        targetArchitecture: String,
        compress: Bool = true,
        parallelFiles: Int = ApplicationThinner.defaultParallelFiles,
        revision: String? = nil,
        completion: @escaping (Bool, String?) -> Void
    ) {
        thinApplicationReportingChanges(
            atPath: appPath,
            targetArchitecture: targetArchitecture,
            compress: compress,
            parallelFiles: parallelFiles,
            revision: revision
        ) { changedPaths, error in
            completion(changedPaths != nil, error)
        }
    }

    func thinApplicationReportingChanges(
        atPath appPath: String,
        targetArchitecture: String,
        compress: Bool = true,
        signaturePolicy: SignaturePolicy = .preserve,
        parallelFiles: Int = ApplicationThinner.defaultParallelFiles,
        revision: String? = nil,
        completion: @escaping ([String]?, String?) -> Void
    ) {
        thinningQueue.async {
            self.performTransaction(
                .thin(targetArchitecture: targetArchitecture, compress: compress),
                in: appPath,
                signaturePolicy: signaturePolicy,
                parallelFiles: parallelFiles,
                revision: revision,
                completion: completion
            )
        }
    }

    /// Compresses every file in the app that macOS's transparent
    /// compression makes smaller, with the same all-or-nothing transaction
    /// as thinning. A signature that was valid must still verify, or every
    /// file is put back.
    func compressApplication(
        atPath appPath: String,
        parallelFiles: Int = ApplicationThinner.defaultParallelFiles,
        revision: String? = nil,
        completion: @escaping (Bool, String?) -> Void
    ) {
        thinningQueue.async {
            self.performTransaction(
                .compress,
                in: appPath,
                signaturePolicy: .preserve,
                parallelFiles: parallelFiles,
                revision: revision
            ) { changedPaths, error in
                completion(changedPaths != nil, error)
            }
        }
    }

    private func performTransaction(
        _ operation: Operation,
        in appPath: String,
        signaturePolicy: SignaturePolicy,
        parallelFiles: Int,
        revision: String?,
        completion: @escaping ([String]?, String?) -> Void
    ) {
        guard !RunningArchify.isAt(appPath) else {
            completion(nil, Self.archifyItselfMessage)
            return
        }

        // An earlier change that was cut short is put back first. Starting
        // over it would mix two sets of originals.
        guard recoverPendingWork(forApplicationPath: appPath) else {
            completion(nil, Self.interruptedChangeMessage)
            return
        }

        let appDirectoryFD = openDirectoryNoFollow(atPath: appPath)
        guard appDirectoryFD >= 0,
              let appIdentity = FileSystemUtilities.identity(
                ofFileDescriptor: appDirectoryFD,
                requireDirectory: true
              )
        else {
            if appDirectoryFD >= 0 {
                close(appDirectoryFD)
            }
            completion(nil, "The application path is not a stable directory.")
            return
        }
        defer { close(appDirectoryFD) }

        // Opening follows links in the folders above the app. With trusted
        // staging, insist the app really lives at the path that was checked.
        if stagingDirectory != nil,
           Self.realPath(ofFileDescriptor: appDirectoryFD) != appPath {
            completion(nil, "The application path is not a stable directory.")
            return
        }

        // One change at a time, whoever makes it: this app, its helper, or
        // the recovery of an earlier one.
        guard flock(appDirectoryFD, LOCK_EX | LOCK_NB) == 0 || errno != EWOULDBLOCK else {
            completion(nil, Self.alreadyChangingMessage)
            return
        }

        // It may have updated while the person typed their password.
        guard revision == nil || AppRevision(path: appPath)?.text == revision else {
            completion(nil, Self.changedSinceScanMessage)
            return
        }
        // Or been opened.
        guard !isRunning(appPath, 3) else {
            completion(nil, Self.runningMessage)
            return
        }

        guard let transactionDirectory = createTransactionDirectory(
            forApplicationPath: appPath,
            identity: appIdentity
        ) else {
            completion(nil, "Failed to create a thinning transaction directory.")
            return
        }

        let transactionFD = openDirectoryNoFollow(
            atPath: transactionDirectory.path
        )
        // Held until the end, so nothing takes this for interrupted work.
        let markerFD = transactionFD >= 0
            ? openat(transactionFD, Self.markerName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            : -1
        defer { if markerFD >= 0 { close(markerFD) } }
        guard transactionFD >= 0,
              markerFD >= 0, flock(markerFD, LOCK_EX | LOCK_NB) == 0,
              // Binaries are swapped in place, which needs one volume.
              FileSystemUtilities.identity(
                ofFileDescriptor: transactionFD,
                requireDirectory: true
              )?.device == appIdentity.device
        else {
            if transactionFD >= 0 {
                close(transactionFD)
            }
            cleanupTransactionDirectory(transactionDirectory)
            completion(nil, "Failed to secure the thinning transaction directory.")
            return
        }
        defer { close(transactionFD) }

        guard pathIdentityMatches(
            appPath,
            expected: appIdentity,
            requireDirectory: true
        ) else {
            cleanupTransactionDirectory(transactionDirectory)
            completion(nil, "The application changed before thinning began.")
            return
        }

        // The strongest check the signature passes now, which it must still
        // pass afterwards. Without one, the signature is broken already.
        let signatureCheck: SignatureCheck?
        switch signaturePolicy {
        case .preserve:
            signatureCheck = SignatureCheck.strongestFirst.first {
                hasValidCodeSignature(atPath: appPath, check: $0)
            }
        case .willResign:
            signatureCheck = nil
        }

        guard let enumerator = fileManager.enumerator(atPath: appPath) else {
            cleanupTransactionDirectory(transactionDirectory)
            completion(nil, "Failed to enumerate the application bundle.")
            return
        }

        // Snapshot the tree before creating any temporary files so the directory
        // enumerator can never discover Archify's own staging files.
        var relativePaths: [String] = []
        var isAllRead = true
        for case let relativePath as String in enumerator {
            relativePaths.append(relativePath)
            let type = enumerator.fileAttributes?[.type] as? FileAttributeType
            if type != .typeSymbolicLink, access((appPath as NSString).appendingPathComponent(relativePath), R_OK) != 0 {
                isAllRead = false
            }
        }

        var operation = operation
        if case .thin(let targetArchitecture, let compress) = operation {
            // What can't be read may need the code that would go.
            guard isAllRead else {
                cleanupTransactionDirectory(transactionDirectory)
                completion(nil, Self.unreadableMessage)
                return
            }
            guard let kept = ArchitectureUtilities.keptArchitecture(
                forFiles: relativePaths.map { (appPath as NSString).appendingPathComponent($0) },
                target: targetArchitecture
            ) else {
                cleanupTransactionDirectory(transactionDirectory)
                completion(nil, Self.needsAllCodeMessage)
                return
            }
            operation = .thin(targetArchitecture: kept, compress: compress)
        }

        // Compression keeps every file's contents, so sealed resources
        // stay valid. Thinning leaves them alone even when the signature
        // fails a check now: changing them would break it for good.
        if case .preserve = signaturePolicy, case .thin = operation {
            let sealedResources = SealedResourceIndex(applicationPath: appPath)
            relativePaths.removeAll {
                sealedResources.isSealedResource(
                    (appPath as NSString).appendingPathComponent($0)
                )
            }
        }

        let workerQueue = DispatchQueue(
            label: "com.oct4pie.archify.thinning.files",
            qos: .userInitiated,
            attributes: .concurrent
        )
        let group = DispatchGroup()
        let maxConcurrentOperations = min(max(1, parallelFiles), Self.maximumParallelFiles)
        let semaphore = DispatchSemaphore(value: maxConcurrentOperations)
        let stateLock = NSLock()
        var firstFailure: String?
        var preparedReplacements: [PreparedReplacement] = []

        for relativePath in relativePaths {
            semaphore.wait()
            group.enter()
            workerQueue.async {
                defer {
                    semaphore.signal()
                    group.leave()
                }

                // Once one file fails, the transaction is abandoned.
                stateLock.lock()
                let hasFailed = firstFailure != nil
                stateLock.unlock()
                guard !hasFailed else { return }

                let fullPath = (appPath as NSString).appendingPathComponent(relativePath)
                let result: (replacement: PreparedReplacement?, error: String?)
                switch operation {
                case .thin(let targetArchitecture, let compress):
                    guard let architecture = self.thinnableArchitecture(
                        atPath: fullPath,
                        targetArchitecture: targetArchitecture
                    ) else {
                        return
                    }
                    result = self.prepareBinary(
                        atPath: fullPath,
                        relativePath: relativePath,
                        architecture: architecture,
                        compress: compress,
                        appDirectoryFD: appDirectoryFD,
                        transactionDirectory: transactionDirectory,
                        transactionFD: transactionFD
                    )
                case .compress:
                    guard Self.isCompressionCandidate(atPath: fullPath, evenIfShared: self.compressesSharedFiles) else {
                        return
                    }
                    result = self.prepareCompressedFile(
                        atPath: fullPath,
                        relativePath: relativePath,
                        appDirectoryFD: appDirectoryFD,
                        transactionDirectory: transactionDirectory,
                        transactionFD: transactionFD
                    )
                }

                stateLock.lock()
                if let replacement = result.replacement {
                    preparedReplacements.append(replacement)
                }
                if let error = result.error {
                    if firstFailure == nil {
                        firstFailure = error
                    }
                }
                stateLock.unlock()
            }
        }

        group.wait()
        stateLock.lock()
        let failure = firstFailure
        let prepared = preparedReplacements.sorted {
            $0.originalPath < $1.originalPath
        }
        stateLock.unlock()

        if let failure {
            cleanupTransactionDirectory(transactionDirectory)
            completion(nil, failure)
            return
        }

        guard pathIdentityMatches(
            appPath,
            expected: appIdentity,
            requireDirectory: true
        ) else {
            cleanupTransactionDirectory(transactionDirectory)
            completion(nil, operation.isCompress
                ? "The application changed while files were being compressed."
                : "The application changed while binaries were being prepared.")
            return
        }

        // Whoever has a file open now would go on writing to the old one.
        guard !isAnyInUse(prepared.map { ($0.originalIdentity, $0.originalPath) }) else {
            cleanupTransactionDirectory(transactionDirectory)
            completion(nil, Self.inUseMessage)
            return
        }

        guard !isRunning(appPath, 0) else {
            cleanupTransactionDirectory(transactionDirectory)
            completion(nil, Self.runningMessage)
            return
        }

        // A record of every swap goes to disk first, so an interrupted
        // commit can be put back the next time Archify or its helper starts.
        guard writeManifest(
            prepared,
            applicationPath: appPath,
            applicationIdentity: appIdentity,
            transactionFD: transactionFD
        ) else {
            cleanupTransactionDirectory(transactionDirectory)
            completion(nil, "Failed to save a record of the changes. No files were changed.")
            return
        }

        // Every staged file is on the disk itself, not only in its cache,
        // before any original is swapped out.
        _ = fcntl(transactionFD, F_FULLFSYNC)

        let commitResult = commitPreparedReplacements(
            prepared,
            appDirectoryFD: appDirectoryFD,
            transactionFD: transactionFD,
            transactionDirectory: transactionDirectory
        )
        guard let committed = commitResult.committed else {
            completion(nil, commitResult.error)
            return
        }

        guard pathIdentityMatches(
            appPath,
            expected: appIdentity,
            requireDirectory: true
        ) else {
            let rollbackError = rollback(
                committed,
                appDirectoryFD: appDirectoryFD,
                transactionFD: transactionFD
            )
            if rollbackError == nil {
                cleanupTransactionDirectory(transactionDirectory)
            }
            completion(
                nil,
                transactionFailure(
                    operation.isCompress
                        ? "The application path changed during compression."
                        : "The application path changed during thinning.",
                    rollbackError: rollbackError
                )
            )
            return
        }

        if let signatureCheck,
           !hasValidCodeSignature(atPath: appPath, check: signatureCheck) {
            let rollbackError = rollback(
                committed,
                appDirectoryFD: appDirectoryFD,
                transactionFD: transactionFD
            )
            if rollbackError == nil {
                cleanupTransactionDirectory(transactionDirectory)
            }
            completion(
                nil,
                transactionFailure(
                    operation.isCompress
                        ? "Compressing would invalidate the application's existing code signature."
                        : Self.thinningWouldBreakSignatureMessage,
                    rollbackError: rollbackError
                )
            )
            return
        }

        guard pathIdentityMatches(
            appPath,
            expected: appIdentity,
            requireDirectory: true
        ) else {
            let rollbackError = rollback(
                committed,
                appDirectoryFD: appDirectoryFD,
                transactionFD: transactionFD
            )
            if rollbackError == nil {
                cleanupTransactionDirectory(transactionDirectory)
            }
            completion(
                nil,
                transactionFailure(
                    "The application path changed while its signature was being verified.",
                    rollbackError: rollbackError
                )
            )
            return
        }

        // A program may have opened a file just before the swap. Its original
        // is only deleted once nobody can write to it and nobody did.
        guard !isAnyInUse(committed.map { ($0.originalIdentity, $0.originalPath) }),
              Self.allMatch(committed, { FileFingerprint(name: $0.backupName, in: transactionFD) == $0.originalContents })
        else {
            let rollbackError = rollback(
                committed,
                appDirectoryFD: appDirectoryFD,
                transactionFD: transactionFD
            )
            if rollbackError == nil {
                cleanupTransactionDirectory(transactionDirectory)
            }
            completion(nil, transactionFailure(Self.inUseMessage, rollbackError: rollbackError))
            return
        }

        // The transaction is complete once its record is gone. Only then
        // are the originals deleted: recovery never finds a record next to
        // some originals but not others.
        guard unlinkEntry(directoryFD: transactionFD, name: Self.manifestName, removeDirectory: false) else {
            // Practically never happens. The record would undo the change at
            // the next start, so it is undone now and reported.
            let rollbackError = rollback(
                committed,
                appDirectoryFD: appDirectoryFD,
                transactionFD: transactionFD
            )
            if rollbackError == nil {
                cleanupTransactionDirectory(transactionDirectory)
            }
            completion(nil, transactionFailure(
                "Archify couldn't finish the change, so it put the app back as it was.",
                rollbackError: rollbackError
            ))
            return
        }
        _ = fsync(transactionFD)
        finalizeCommittedReplacements(
            committed,
            transactionFD: transactionFD
        )
        cleanupTransactionDirectory(transactionDirectory)
        completion(prepared.map(\.originalPath), nil)
    }

    private func prepareBinary(
        atPath path: String,
        relativePath: String,
        architecture: String,
        compress: Bool,
        appDirectoryFD: Int32,
        transactionDirectory: URL,
        transactionFD: Int32
    ) -> (replacement: PreparedReplacement?, error: String?) {
        // Read the binary only through a descriptor opened without following
        // links inside the app. If a folder in the app is swapped mid-way,
        // Archify still never reads, or copies ownership from, a file outside
        // the app. A write into the binary meanwhile changes its stamp, which
        // is checked again before the swap.
        let originalFD = openEntry(
            relativePath: relativePath,
            under: appDirectoryFD
        )
        guard originalFD >= 0 else {
            return (nil, "A binary changed before it could be prepared.")
        }
        defer { close(originalFD) }
        guard let originalIdentity = FileSystemUtilities.identity(
            ofFileDescriptor: originalFD,
            requireRegularFile: true
        ), let originalStamp = ContentStamp(fileDescriptor: originalFD),
              let originalContents = FileFingerprint(descriptor: originalFD) else {
            return (nil, "A binary changed before it could be prepared.")
        }

        // A new slice would use extra blocks while the other copy
        // keeps the old ones. Only Optimize a Copy asks for this.
        if !compressesSharedFiles {
            guard let storage = FileStorage(descriptor: originalFD), storage.own == storage.allocated else {
                return (nil, nil)
            }
        }

        let preparedName = "prepared-\(UUID().uuidString)"
        let preparedPath = transactionDirectory
            .appendingPathComponent(preparedName).path
        let preparedFD = openat(
            transactionFD,
            preparedName,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            0o600
        )
        guard preparedFD >= 0 else {
            return (nil, "Failed to stage a binary for thinning.")
        }

        func discard(_ message: String?) -> (replacement: PreparedReplacement?, error: String?) {
            _ = unlinkEntry(
                directoryFD: transactionFD,
                name: preparedName,
                removeDirectory: false
            )
            return (nil, message)
        }

        let extraction = MachOInspector.extractSlice(
            architecture,
            from: originalFD,
            to: preparedFD
        )
        close(preparedFD)
        switch extraction {
        case .extracted:
            break
        case .notMachO:
            // Not code the app runs; left as it is.
            return discard(nil)
        case .failed:
            NSLog("Failed to extract %@ from %@", architecture, path)
            return discard("Failed to thin one or more binaries in the application.")
        }

        guard architectures(atPath: preparedPath) == [architecture] else {
            return discard("The thinned binary failed architecture validation.")
        }

        guard copyMetadata(
            from: originalFD,
            toEntry: preparedName,
            in: transactionFD
        ) else {
            NSLog("Failed to copy metadata for %@", path)
            return discard("Failed to preserve binary metadata while thinning.")
        }

        // Compress last: copying metadata from an uncompressed file onto a
        // compressed one clears its flag and leaves it reading as empty.
        if compress || TransparentCompression.isCompressed(atPath: path),
           TransparentCompression.compressFile(atPath: preparedPath) == .damaged {
            return discard("Failed to compress a thinned binary.")
        }

        guard entryIdentity(
            relativePath: relativePath,
            under: appDirectoryFD
        ) == originalIdentity else {
            return discard("A binary changed while it was being prepared.")
        }

        guard let preparedIdentity = FileSystemUtilities.identity(
            atDirectoryFD: transactionFD,
            name: preparedName,
            requireRegularFile: true
        ) else {
            return discard("The prepared binary is not a stable regular file.")
        }

        guard syncEntry(preparedName, in: transactionFD) else {
            return discard("Failed to save a thinned binary.")
        }
        // Thinning changes the code, but must keep the download tag and permissions.
        guard let preparedContents = FileFingerprint(name: preparedName, in: transactionFD),
              preparedContents.details == originalContents.details else {
            return discard("A binary changed while it was being prepared.")
        }

        return (
            PreparedReplacement(
                originalPath: path,
                relativePath: relativePath,
                preparedPath: preparedPath,
                preparedName: preparedName,
                originalIdentity: originalIdentity,
                originalStamp: originalStamp,
                preparedIdentity: preparedIdentity,
                originalContents: originalContents,
                preparedContents: preparedContents
            ),
            nil
        )
    }

    /// A regular file, not yet compressed and not shared with another
    /// link, that is large enough to gain from compression and small enough
    /// to compress in memory. The size is checked again on the staged copy.
    ///
    /// Nor one that shares its storage with a copy, which would keep all of
    /// it, or that has holes, which take no space now.
    static func isCompressionCandidate(atPath path: String, evenIfShared: Bool = false) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0,
              (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              info.st_flags & UInt32(UF_COMPRESSED) == 0,
              info.st_nlink == 1,
              info.st_size > 8 * 1024,
              info.st_size <= largestCompressibleFile,
              info.st_blocks * 512 >= info.st_size
        else { return false }
        guard !evenIfShared, let storage = FileStorage(path: path) else { return true }
        return storage.own >= storage.allocated
    }

    /// Stages a compressed copy of one file. Files that don't get smaller
    /// are left out without an error.
    private func prepareCompressedFile(
        atPath path: String,
        relativePath: String,
        appDirectoryFD: Int32,
        transactionDirectory: URL,
        transactionFD: Int32
    ) -> (replacement: PreparedReplacement?, error: String?) {
        // As with thinning, read only through a descriptor opened without
        // following links inside the app.
        let originalFD = openEntry(
            relativePath: relativePath,
            under: appDirectoryFD
        )
        guard originalFD >= 0 else {
            return (nil, "A file changed before it could be compressed.")
        }
        defer { close(originalFD) }
        guard let originalIdentity = FileSystemUtilities.identity(
            ofFileDescriptor: originalFD,
            requireRegularFile: true
        ), let originalStamp = ContentStamp(fileDescriptor: originalFD),
              let originalContents = FileFingerprint(descriptor: originalFD) else {
            return (nil, "A file changed before it could be compressed.")
        }

        // Compressing rewrites the staged copy, which keeps the original's
        // permissions. Unless Archify runs as root, a file its owner may
        // not write, such as a library Homebrew installed read-only, stays
        // as it is.
        var originalInfo = stat()
        guard fstat(originalFD, &originalInfo) == 0 else {
            return (nil, "A file changed before it could be compressed.")
        }
        if geteuid() != 0, originalInfo.st_mode & S_IWUSR == 0 {
            return (nil, nil)
        }

        let preparedName = "prepared-\(UUID().uuidString)"
        guard cloneFile(originalFD, into: transactionFD, name: preparedName) else {
            return (nil, "Failed to stage a file for compression.")
        }

        func discard(_ message: String?) -> (replacement: PreparedReplacement?, error: String?) {
            _ = unlinkEntry(
                directoryFD: transactionFD,
                name: preparedName,
                removeDirectory: false
            )
            return (nil, message)
        }

        guard copyMetadata(
            from: originalFD,
            toEntry: preparedName,
            in: transactionFD
        ) else {
            return discard("Failed to preserve file metadata while compressing.")
        }

        let preparedPath = transactionDirectory
            .appendingPathComponent(preparedName).path
        switch TransparentCompression.compressFile(atPath: preparedPath) {
        case .compressed:
            break
        case .unchanged:
            return discard(nil)
        case .damaged:
            return discard("Failed to compress a file.")
        }

        guard entryIdentity(
            relativePath: relativePath,
            under: appDirectoryFD
        ) == originalIdentity else {
            return discard("A file changed while it was being compressed.")
        }

        guard let preparedIdentity = FileSystemUtilities.identity(
            atDirectoryFD: transactionFD,
            name: preparedName,
            requireRegularFile: true
        ) else {
            return discard("The compressed file is not a stable regular file.")
        }

        guard syncEntry(preparedName, in: transactionFD) else {
            return discard("Failed to save a compressed file.")
        }
        guard let preparedContents = FileFingerprint(name: preparedName, in: transactionFD), preparedContents == originalContents else {
            return discard("A file changed while it was being prepared.")
        }

        return (
            PreparedReplacement(
                originalPath: path,
                relativePath: relativePath,
                preparedPath: preparedPath,
                preparedName: preparedName,
                originalIdentity: originalIdentity,
                originalStamp: originalStamp,
                preparedIdentity: preparedIdentity,
                originalContents: originalContents,
                preparedContents: preparedContents
            ),
            nil
        )
    }

    /// Opens a file inside the app for reading without following any link.
    private func openEntry(relativePath: String, under rootFD: Int32) -> Int32 {
        guard let parent = openParentDirectory(
            rootFD: rootFD,
            relativePath: relativePath
        ) else {
            return -1
        }
        defer { close(parent.fd) }
        // O_NONBLOCK keeps a FIFO swapped in for the entry from stalling the
        // open; only regular files are returned.
        let fd = parent.leaf.withCString { pointer in
            openat(
                parent.fd,
                pointer,
                O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
            )
        }
        guard fd >= 0 else {
            return -1
        }
        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG)
        else {
            close(fd)
            return -1
        }
        return fd
    }

    private func entryIdentity(
        relativePath: String,
        under rootFD: Int32
    ) -> FileSystemIdentity? {
        guard let parent = openParentDirectory(
            rootFD: rootFD,
            relativePath: relativePath
        ) else {
            return nil
        }
        defer { close(parent.fd) }
        return FileSystemUtilities.identity(
            atDirectoryFD: parent.fd,
            name: parent.leaf,
            requireRegularFile: true
        )
    }

    /// Clones a file into the transaction directory, or copies it on volumes
    /// that cannot clone.
    private func cloneFile(
        _ sourceFD: Int32,
        into directoryFD: Int32,
        name: String
    ) -> Bool {
        if name.withCString({ fclonefileat(sourceFD, directoryFD, $0, 0) }) == 0 {
            return true
        }
        let destinationFD = name.withCString { pointer in
            openat(
                directoryFD,
                pointer,
                O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
                0o600
            )
        }
        guard destinationFD >= 0 else {
            return false
        }
        defer { close(destinationFD) }
        if fcopyfile(sourceFD, destinationFD, nil, copyfile_flags_t(COPYFILE_DATA)) == 0 {
            return true
        }
        _ = unlinkEntry(directoryFD: directoryFD, name: name, removeDirectory: false)
        return false
    }

    private func copyMetadata(
        from sourceFD: Int32,
        toEntry name: String,
        in directoryFD: Int32
    ) -> Bool {
        let destinationFD = name.withCString { pointer in
            openat(directoryFD, pointer, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        }
        guard destinationFD >= 0 else {
            return false
        }
        defer { close(destinationFD) }
        return FileFingerprint.copyDetails(from: sourceFD, to: destinationFD)
    }

    /// How thoroughly `codesign` verifies an app.
    private struct SignatureCheck {
        /// Also verify every helper, framework and plug-in inside the app.
        var deep: Bool
        /// Also reject extra metadata, such as the Finder flag Chromium's
        /// updater leaves on a framework. macOS still opens such an app.
        var strict: Bool

        static let strongestFirst = [
            SignatureCheck(deep: true, strict: true),
            SignatureCheck(deep: true, strict: false),
            SignatureCheck(deep: false, strict: true),
            SignatureCheck(deep: false, strict: false)
        ]
    }

    enum SignatureState { case valid, unsigned, invalid }

    /// Whether macOS can check the app's signature, and if not, why.
    static func signatureState(ofApplication path: String) -> SignatureState {
        if SignatureCheck.strongestFirst.contains(where: { ApplicationThinner().hasValidCodeSignature(atPath: path, check: $0) }) {
            return .valid
        }
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess, let code else {
            return .invalid
        }
        let status = SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSBasicValidateOnly), nil)
        return status == errSecCSUnsigned ? .unsigned : .invalid
    }

    /// The strongest check the signature passes, for `passes(_:_:)` later.
    static func signatureStrength(ofApplication path: String) -> Int? {
        SignatureCheck.strongestFirst.firstIndex { ApplicationThinner().hasValidCodeSignature(atPath: path, check: $0) }
    }

    /// Whether the signature still passes the check it passed before.
    static func keepsSignature(ofApplication path: String, strength: Int?) -> Bool {
        guard let strength else { return true }
        return ApplicationThinner().hasValidCodeSignature(atPath: path, check: SignatureCheck.strongestFirst[strength])
    }

    private func hasValidCodeSignature(
        atPath path: String,
        check: SignatureCheck
    ) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        var arguments = [
            "--verify",
            "--all-architectures",
            "--verbose=0"
        ]
        if check.strict {
            arguments.append("--strict")
        }
        if check.deep {
            arguments.append("--deep")
        }
        arguments.append(path)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }

    private func commitPreparedReplacements(
        _ replacements: [PreparedReplacement],
        appDirectoryFD: Int32,
        transactionFD: Int32,
        transactionDirectory: URL
    ) -> (committed: [CommittedReplacement]?, error: String?) {
        var committed: [CommittedReplacement] = []

        func fail(
            _ message: String,
            alsoRollingBack extra: [CommittedReplacement] = []
        ) -> (committed: [CommittedReplacement]?, error: String?) {
            let rollbackError = rollback(
                committed + extra,
                appDirectoryFD: appDirectoryFD,
                transactionFD: transactionFD
            )
            if rollbackError == nil {
                cleanupTransactionDirectory(transactionDirectory)
            }
            let recovery = rollbackError == nil
                ? ""
                : " Recovery data remains at \(transactionDirectory.path)."
            return (
                nil,
                transactionFailure(
                    "\(message)\(recovery)",
                    rollbackError: rollbackError
                )
            )
        }

        for replacement in replacements {
            guard let parent = openParentDirectory(
                rootFD: appDirectoryFD,
                relativePath: replacement.relativePath
            ) else {
                return fail("A binary path became unsafe before replacement.")
            }
            defer { close(parent.fd) }

            guard FileSystemUtilities.identity(
                atDirectoryFD: parent.fd,
                name: parent.leaf,
                requireRegularFile: true
            ) == replacement.originalIdentity,
            ContentStamp(directoryFD: parent.fd, name: parent.leaf) == replacement.originalStamp else {
                return fail("A binary changed before replacement.")
            }

            // Exchange the prepared binary and the original in one atomic
            // step. If macOS refuses the change (for example app protection),
            // nothing moves; a separate move-out/move-in could be allowed to
            // remove the original but refused when putting anything back.
            let swapError = swapEntries(
                transactionFD,
                replacement.preparedName,
                parent.fd,
                parent.leaf
            )
            guard swapError == 0 else {
                if swapError == EPERM || swapError == EACCES {
                    return fail(Self.changeNotPermittedMessage)
                }
                return fail(
                    "Failed to commit a prepared binary: "
                        + String(cString: strerror(swapError))
                )
            }

            // The original now sits in the transaction directory under the
            // prepared name and serves as the rollback copy.
            let swapped = CommittedReplacement(
                originalPath: replacement.originalPath,
                relativePath: replacement.relativePath,
                backupName: replacement.preparedName,
                originalIdentity: replacement.originalIdentity,
                replacementIdentity: replacement.preparedIdentity,
                originalContents: replacement.originalContents,
                replacementContents: replacement.preparedContents
            )

            guard FileSystemUtilities.identity(
                atDirectoryFD: parent.fd,
                name: parent.leaf,
                requireRegularFile: true
            ) == replacement.preparedIdentity,
            FileSystemUtilities.identity(
                atDirectoryFD: transactionFD,
                name: replacement.preparedName,
                requireRegularFile: true
            ) == replacement.originalIdentity
            else {
                return fail(
                    "A binary changed during replacement.",
                    alsoRollingBack: [swapped]
                )
            }

            committed.append(swapped)
        }

        return (committed, nil)
    }

    private func createTransactionDirectory(
        forApplicationPath appPath: String,
        identity appIdentity: FileSystemIdentity
    ) -> URL? {
        let parent: URL
        if let stagingDirectory {
            guard Self.prepareTrustedDirectory(stagingDirectory) else {
                NSLog(
                    "Refusing untrusted staging directory %@",
                    stagingDirectory.path
                )
                return nil
            }
            parent = stagingDirectory
        } else {
            parent = URL(fileURLWithPath: appPath, isDirectory: true)
                .deletingLastPathComponent()
        }
        let directory = parent
            .appendingPathComponent(
                Self.transactionPrefix + UUID().uuidString,
                isDirectory: true
            )

        do {
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
            registry?.add(directory)
            // Tells recovery this directory has a record when it matters.
            // Directories from older versions don't, and are left alone.
            guard fileManager.createFile(
                atPath: directory.appendingPathComponent(Self.markerName).path,
                contents: Self.encoded(Owner(path: appPath, identity: appIdentity))
            ) else {
                cleanupTransactionDirectory(directory)
                return nil
            }
            return directory
        } catch {
            NSLog(
                "Failed to create Archify transaction directory %@: %@",
                directory.path,
                error.localizedDescription
            )
            return nil
        }
    }

    /// Creates `directory` if needed and confirms that only this user or root
    /// can change it or any directory above it, so no other process can swap
    /// it for a link while files are staged there.
    static func prepareTrustedDirectory(_ directory: URL) -> Bool {
        let path = directory.standardized.path
        guard path.hasPrefix("/") else {
            return false
        }
        if mkdir(path, 0o700) != 0, errno != EEXIST {
            return false
        }
        return isTrustedDirectory(path, requirePrivate: true)
    }

    /// Whether no one but this user and administrators can add, remove or
    /// rename entries in `path` or any folder above it, so a name Archify
    /// creates there cannot be swapped out. Sticky folders such as /tmp qualify,
    /// since others cannot rename what they don't own. `requirePrivate`
    /// also requires the folder itself to be owned by this user and closed
    /// to everyone else. `path` must be absolute and free of links.
    static func isTrustedDirectory(_ path: String, requirePrivate: Bool = false) -> Bool {
        guard path.hasPrefix("/") else {
            return false
        }
        let user = geteuid()
        var current = ""
        let components = [""] + path.split(separator: "/").map(String.init)
        for (index, component) in components.enumerated() {
            current = index == 0 ? "/" : (current as NSString)
                .appendingPathComponent(component)
            var info = stat()
            guard lstat(current, &info) == 0,
                  // Rejects symbolic links as well.
                  info.st_mode & S_IFMT == S_IFDIR,
                  info.st_uid == 0 || info.st_uid == user
            else {
                return false
            }
            guard !Self.aclAllowsOthersToChange(current) else {
                return false
            }
            if requirePrivate, index == components.count - 1 {
                guard info.st_uid == user, info.st_mode & 0o077 == 0 else {
                    return false
                }
            } else if info.st_mode & S_ISVTX == 0,
                      info.st_mode & 0o002 != 0
                        || (info.st_mode & 0o020 != 0
                            && !Self.privilegedGroups.contains(info.st_gid)) {
                return false
            }
        }
        return true
    }

    /// wheel and admin: their members can already act as root, so a folder
    /// they can change, such as /Applications, is no less safe.
    private static let privilegedGroups: Set<gid_t> = [0, 80]

    /// Whether an access control list lets anyone add, remove or rename
    /// entries in the directory, or change its permissions or owner. Deny
    /// entries, such as the one macOS puts on "/", are harmless.
    private static func aclAllowsOthersToChange(_ path: String) -> Bool {
        guard let acl = acl_get_link_np(path, ACL_TYPE_EXTENDED) else {
            // No ACL, or one that cannot be read.
            return errno != ENOENT
        }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }

        let risky: [acl_perm_t] = [
            ACL_ADD_FILE, ACL_ADD_SUBDIRECTORY, ACL_DELETE_CHILD, ACL_DELETE,
            ACL_WRITE_SECURITY, ACL_CHANGE_OWNER
        ]
        var entry: acl_entry_t?
        var which = ACL_FIRST_ENTRY.rawValue
        while acl_get_entry(acl, which, &entry) == 0, let current = entry {
            which = ACL_NEXT_ENTRY.rawValue
            var tag = ACL_UNDEFINED_TAG
            var permissions: acl_permset_t?
            guard acl_get_tag_type(current, &tag) == 0 else {
                return true
            }
            guard tag == ACL_EXTENDED_ALLOW else {
                continue
            }
            guard acl_get_permset(current, &permissions) == 0,
                  let permissions
            else {
                return true
            }
            if risky.contains(where: { acl_get_perm_np(permissions, $0) == 1 }) {
                return true
            }
        }
        return false
    }

    static func realPath(ofFileDescriptor fd: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &buffer) == 0 else {
            return nil
        }
        return String(cString: buffer)
    }

    private func cleanupTransactionDirectory(_ directory: URL) {
        guard fileManager.fileExists(atPath: directory.path) else {
            registry?.removeIfGone(directory)
            return
        }
        do {
            try fileManager.removeItem(at: directory)
            registry?.remove(directory)
        } catch {
            NSLog(
                "Failed to remove Archify transaction directory %@: %@",
                directory.path,
                error.localizedDescription
            )
        }
    }

    private func finalizeCommittedReplacements(
        _ committed: [CommittedReplacement],
        transactionFD: Int32
    ) {
        for item in committed {
            if !unlinkEntry(
                directoryFD: transactionFD,
                name: item.backupName,
                removeDirectory: false
            ) {
                // The new app is already committed and valid. A leftover backup
                // is preferable to undoing a successful transaction at this point.
                NSLog(
                    "Failed to remove Archify backup %@: %s",
                    item.backupName,
                    strerror(errno)
                )
            }
        }
    }

    /// Whether a program could still write to one of the files.
    private func isAnyInUse(_ files: [(identity: FileSystemIdentity, path: String)]) -> Bool {
        let writers = self.writers()
        return files.contains { file in
            let identity = OpenFiles.Identity(device: dev_t(truncatingIfNeeded: file.identity.device), file: file.identity.inode)
            // Running code is mapped the same way as a file someone edits.
            return writers.open.contains(identity)
                || (writers.mapped.contains(identity) && MachOInspector.architectures(atPath: file.path) == nil)
        }
    }

    /// Whether all of them pass a check that reads each file.
    private static func allMatch<Item>(_ items: [Item], _ check: @escaping (Item) -> Bool) -> Bool {
        let lock = NSLock()
        var isMatch = true
        DispatchQueue.concurrentPerform(iterations: items.count) { index in
            lock.lock()
            let goesOn = isMatch
            lock.unlock()
            guard goesOn, !autoreleasepool(invoking: { check(items[index]) }) else { return }
            lock.lock()
            isMatch = false
            lock.unlock()
        }
        return isMatch
    }

    private func rollback(
        _ committed: [CommittedReplacement],
        appDirectoryFD: Int32,
        transactionFD: Int32
    ) -> String? {
        var failures: [String] = []
        var restored: [CommittedReplacement] = []

        for item in committed.reversed() {
            guard let parent = openParentDirectory(
                rootFD: appDirectoryFD,
                relativePath: item.relativePath
            ) else {
                failures.append("Unable to reopen a binary parent directory.")
                continue
            }
            defer { close(parent.fd) }

            // A change someone made to the new file stays where it is.
            guard FileSystemUtilities.identity(
                atDirectoryFD: parent.fd,
                name: parent.leaf,
                requireRegularFile: true
            ) == item.replacementIdentity,
            FileFingerprint(name: parent.leaf, in: parent.fd) == item.replacementContents else {
                failures.append("A replacement binary changed before rollback.")
                continue
            }

            // Swap the original back in atomically; the replacement moves
            // into the transaction directory and is removed with it.
            let swapError = swapEntries(
                transactionFD,
                item.backupName,
                parent.fd,
                parent.leaf
            )
            if swapError != 0 {
                failures.append(
                    "Failed to restore a backup during rollback: "
                        + String(cString: strerror(swapError))
                )
            } else {
                restored.append(item)
            }
        }

        // Or was changed right then. It is kept with the record.
        if !restored.isEmpty, isAnyInUse(restored.map { ($0.replacementIdentity, $0.originalPath) })
            || !Self.allMatch(restored, { FileFingerprint(name: $0.backupName, in: transactionFD) == $0.replacementContents }) {
            failures.append("A replacement file changed during rollback, so it was kept.")
        }
        return failures.isEmpty ? nil : failures.joined(separator: "; ")
    }

    // MARK: - Interrupted transactions

    static let transactionPrefix = ".archify-transaction-"
    private static let markerName = "archify-transaction"
    private static let manifestName = "transaction.plist"

    /// Every swap a transaction is about to make. It exists only while
    /// originals and replacements may be mixed in the app.
    private struct Manifest: Codable {
        struct Entry: Codable {
            let relativePath: String
            /// Where the original sits in the transaction once swapped.
            let backupName: String
            let originalDevice: UInt64
            let originalInode: UInt64
            let replacementDevice: UInt64
            let replacementInode: UInt64
            /// What both held. Records of 1.7 don't say.
            var originalContents: FileFingerprint?
            var replacementContents: FileFingerprint?
        }

        let applicationPath: String
        let applicationDevice: UInt64
        let applicationInode: UInt64
        let entries: [Entry]
    }

    /// Which app a transaction is for, kept apart from its record in case
    /// that can't be read.
    private struct Owner: Codable {
        let path: String
        let device: UInt64
        let inode: UInt64

        init(path: String, identity: FileSystemIdentity) {
            self.path = path
            device = identity.device
            inode = identity.inode
        }
    }

    private static func encoded(_ owner: Owner) -> Data { (try? PropertyListEncoder().encode(owner)) ?? Data() }

    private func writeManifest(
        _ prepared: [PreparedReplacement],
        applicationPath: String,
        applicationIdentity: FileSystemIdentity,
        transactionFD: Int32
    ) -> Bool {
        let manifest = Manifest(
            applicationPath: applicationPath,
            applicationDevice: applicationIdentity.device,
            applicationInode: applicationIdentity.inode,
            entries: prepared.map {
                Manifest.Entry(
                    relativePath: $0.relativePath,
                    backupName: $0.preparedName,
                    originalDevice: $0.originalIdentity.device,
                    originalInode: $0.originalIdentity.inode,
                    replacementDevice: $0.preparedIdentity.device,
                    replacementInode: $0.preparedIdentity.inode,
                    originalContents: $0.originalContents,
                    replacementContents: $0.preparedContents
                )
            }
        )
        guard let data = try? PropertyListEncoder().encode(manifest) else { return false }
        let temporaryName = Self.manifestName + ".partial"
        let fd = openat(
            transactionFD,
            temporaryName,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            0o600
        )
        guard fd >= 0 else { return false }
        let written = data.withUnsafeBytes { buffer in
            write(fd, buffer.baseAddress, buffer.count)
        }
        let synced = fsync(fd) == 0
        close(fd)
        guard written == data.count, synced,
              renameat(transactionFD, temporaryName, transactionFD, Self.manifestName) == 0
        else {
            _ = unlinkEntry(directoryFD: transactionFD, name: temporaryName, removeDirectory: false)
            return false
        }
        return fsync(transactionFD) == 0
    }

    static let interruptedChangeMessage =
        "An earlier change to this app was interrupted and Archify hasn't been able to put it back. "
        + "Installing the app again fixes this."

    /// Puts back any interrupted change to the app before a new one. Returns
    /// false when one couldn't be.
    private func recoverPendingWork(forApplicationPath appPath: String) -> Bool {
        var directories: [URL] = []
        if let stagingDirectory {
            directories = ((try? fileManager.contentsOfDirectory(atPath: stagingDirectory.path)) ?? [])
                .map { stagingDirectory.appendingPathComponent($0, isDirectory: true) }
        } else if let registry {
            directories = registry.paths.map { URL(fileURLWithPath: $0, isDirectory: true) }
        }
        return directories
            .filter { $0.lastPathComponent.hasPrefix(Self.transactionPrefix) }
            .filter { Self.mayConcern($0, applicationPath: appPath) }
            .allSatisfy { recoverTransaction(at: $0, waits: true) }
    }

    /// Whether an unfinished transaction was changing the app, also if it was
    /// renamed since. One that doesn't say, but has a record, may be for any
    /// app next to it.
    private static func mayConcern(_ directory: URL, applicationPath: String) -> Bool {
        var info = stat()
        guard lstat(directory.appendingPathComponent(manifestName).path, &info) == 0 else { return false }
        guard let owner = owner(at: directory) else {
            return lstat(directory.appendingPathComponent(markerName).path, &info) == 0
                && directory.deletingLastPathComponent().path == (applicationPath as NSString).deletingLastPathComponent
        }
        return owner.path == applicationPath || FileSystemUtilities.identity(atPath: applicationPath)?.inode == owner.inode
    }

    private static func owner(at directory: URL) -> Owner? {
        let decoder = PropertyListDecoder()
        if let data = try? Data(contentsOf: directory.appendingPathComponent(manifestName)),
           let manifest = try? decoder.decode(Manifest.self, from: data) {
            return Owner(
                path: manifest.applicationPath,
                identity: FileSystemIdentity(device: manifest.applicationDevice, inode: manifest.applicationInode)
            )
        }
        return (try? Data(contentsOf: directory.appendingPathComponent(markerName))).flatMap { try? decoder.decode(Owner.self, from: $0) }
    }

    /// The app an unfinished transaction was changing. Nil when it hadn't
    /// started to.
    static func interruptedApplication(at directory: URL) -> String? {
        var info = stat()
        guard lstat(directory.appendingPathComponent(manifestName).path, &info) == 0 else {
            return errno == ENOENT ? nil : InterruptedWork.unknown
        }
        return owner(at: directory)?.path ?? InterruptedWork.unknown
    }

    private enum Original {
        case found(Int32)
        case gone
        /// It may still be there, but can't be opened now.
        case unreachable
    }

    /// The app a transaction changed, even if it was renamed or moved since.
    /// Disks can get new device numbers when the Mac restarts, so the app is
    /// known by its file number on the disk the transaction is on.
    private func application(of manifest: Manifest, onDeviceOf transactionFD: Int32) -> Original {
        guard let device = FileSystemUtilities.identity(
            ofFileDescriptor: transactionFD,
            requireDirectory: true
        )?.device else { return .unreachable }
        let expected = FileSystemIdentity(device: device, inode: manifest.applicationInode)

        for path in [manifest.applicationPath, "/.vol/\(device)/\(manifest.applicationInode)"] {
            let fd = openDirectoryNoFollow(atPath: path)
            if fd < 0 {
                guard errno == ENOENT || errno == ENOTDIR || errno == ELOOP else { return .unreachable }
                continue
            }
            if FileSystemUtilities.identity(ofFileDescriptor: fd, requireDirectory: true) == expected {
                return .found(fd)
            }
            close(fd)
        }
        return .gone
    }

    /// Puts back what an interrupted transaction changed, then removes its
    /// directory. Returns false, and keeps the directory with the originals
    /// in it, when something couldn't be put back, couldn't be read, was
    /// changed since, or belongs to an older version.
    ///
    /// - Parameter waits: For a recovery that is under way already.
    @discardableResult
    func recoverTransaction(at directory: URL, waits: Bool = false) -> Bool {
        guard directory.lastPathComponent.hasPrefix(Self.transactionPrefix) else { return false }
        let transactionFD = openDirectoryNoFollow(atPath: directory.path)
        guard transactionFD >= 0 else {
            guard errno == ENOENT, registry?.canFind(directory) != false else { return false }
            registry?.remove(directory)
            return true
        }
        defer { close(transactionFD) }

        var info = stat()
        guard fstatat(transactionFD, Self.markerName, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            NSLog("Leaving an Archify transaction directory from an older version: %@", directory.path)
            return false
        }
        // Whoever works in here holds the marker's lock, and so does this
        // until the end.
        let markerFD = openat(transactionFD, Self.markerName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard markerFD >= 0 else { return false }
        defer { close(markerFD) }
        guard flock(markerFD, waits ? LOCK_EX : LOCK_EX | LOCK_NB) == 0 else { return false }
        // It may be finished by now.
        guard fstatat(transactionFD, Self.markerName, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            registry?.remove(directory)
            return true
        }

        let manifestFD = openat(transactionFD, Self.manifestName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard manifestFD >= 0 else {
            guard errno == ENOENT else {
                NSLog("Couldn't open an Archify transaction record: %@", directory.path)
                return false
            }
            // No record: nothing in the app was swapped, or everything was
            // and the transaction completed. The rest are staged copies.
            cleanupTransactionDirectory(directory)
            return true
        }
        let handle = FileHandle(fileDescriptor: manifestFD, closeOnDealloc: true)
        guard let data = try? handle.readToEnd(),
              let manifest = try? PropertyListDecoder().decode(Manifest.self, from: data)
        else {
            NSLog("Couldn't read an Archify transaction record: %@", directory.path)
            return false
        }

        let appFD: Int32
        switch application(of: manifest, onDeviceOf: transactionFD) {
        case .found(let fd):
            appFD = fd
        case .gone:
            // A reinstall can proceed. Either side of a swap can still
            // receive writes here through a file opened before the swap.
            if manifest.entries.contains(where: { $0.replacementContents == nil }) { return true }
            let writers = self.writers()
            for entry in manifest.entries {
                guard let saved = FileSystemUtilities.identity(atDirectoryFD: transactionFD, name: entry.backupName, requireRegularFile: true),
                      saved.inode == entry.originalInode || saved.inode == entry.replacementInode,
                      let expected = saved.inode == entry.originalInode ? entry.originalContents : entry.replacementContents
                else { return true }
                let file = OpenFiles.Identity(device: dev_t(truncatingIfNeeded: saved.device), file: saved.inode)
                guard !writers.open.contains(file), !writers.mapped.contains(file),
                      FileFingerprint(name: entry.backupName, in: transactionFD) == expected else { return true }
            }
            cleanupTransactionDirectory(directory)
            return true
        case .unreachable:
            NSLog("Couldn't open %@ to put back an interrupted change", manifest.applicationPath)
            return false
        }
        defer { close(appFD) }
        guard flock(appFD, waits ? LOCK_EX : LOCK_EX | LOCK_NB) == 0 || errno != EWOULDBLOCK else { return false }

        var failures = 0
        var displaced: [Manifest.Entry] = []
        for entry in manifest.entries.reversed() {
            guard let parent = openParentDirectory(rootFD: appFD, relativePath: entry.relativePath) else {
                failures += 1
                continue
            }
            defer { close(parent.fd) }
            let current = FileSystemUtilities.identity(atDirectoryFD: parent.fd, name: parent.leaf)
            let backup = FileSystemUtilities.identity(atDirectoryFD: transactionFD, name: entry.backupName)
            guard let device = current?.device else {
                failures += 1
                continue
            }
            let original = FileSystemIdentity(device: device, inode: entry.originalInode)
            let replacement = FileSystemIdentity(device: device, inode: entry.replacementInode)
            // Archify 1.7 didn't note what it installed, so an edited file
            // can't be told apart. It may even be in here, if 1.7 stopped
            // while it put things back. Keep both versions for repair.
            guard let expected = entry.replacementContents else {
                failures += 1
                continue
            }
            if current == original {
                // Put back already, or never swapped.
                if backup == replacement { displaced.append(entry) }
                continue
            }
            // A change made since then is worth more than the old file.
            guard current == replacement, backup == original,
                  FileFingerprint(name: parent.leaf, in: parent.fd) == expected,
                  swapEntries(transactionFD, entry.backupName, parent.fd, parent.leaf) == 0
            else {
                failures += 1
                continue
            }
            displaced.append(entry)
        }
        // A shared mapping can still write after the file is closed.
        var writers: Set<OpenFiles.Identity> = []
        if !displaced.isEmpty {
            let active = self.writers()
            writers = active.open.union(active.mapped)
        }
        failures += displaced.filter { entry in
            guard let contents = entry.replacementContents else { return false }
            let device = FileSystemUtilities.identity(atDirectoryFD: transactionFD, name: entry.backupName)?.device ?? 0
            return writers.contains(OpenFiles.Identity(device: dev_t(truncatingIfNeeded: device), file: entry.replacementInode))
                || FileFingerprint(name: entry.backupName, in: transactionFD) != contents
        }.count

        guard failures == 0 else {
            NSLog("Couldn't put back %d files of an interrupted Archify change: %@", failures, directory.path)
            return false
        }
        NSLog("Put back an interrupted Archify change to %@", manifest.applicationPath)
        cleanupTransactionDirectory(directory)
        return true
    }

    /// Recovers every interrupted transaction in the staging directory.
    /// The helper calls this when it starts, before taking any request.
    func recoverStagedTransactions() {
        guard let stagingDirectory, Self.prepareTrustedDirectory(stagingDirectory) else { return }
        let entries = (try? fileManager.contentsOfDirectory(atPath: stagingDirectory.path)) ?? []
        for entry in entries where entry.hasPrefix(Self.transactionPrefix) {
            recoverTransaction(at: stagingDirectory.appendingPathComponent(entry, isDirectory: true))
        }
    }

    /// Recovers `paths`, the work `registry` listed when Archify opened,
    /// before it started anything new: interrupted changes are put back and
    /// unfinished copies removed.
    static func recoverRegisteredWork(_ paths: [String], in registry: TransactionRegistry) {
        let thinner = ApplicationThinner(registry: registry)
        for path in paths {
            let url = URL(fileURLWithPath: path, isDirectory: true)
            guard registry.canFind(url) else { continue }
            let name = url.lastPathComponent
            if name.hasPrefix(ApplicationCopier.stagingPrefix) {
                var info = stat()
                if lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR {
                    // Still open since last time. It stays until it isn't.
                    let realPath = realpath(path, nil).map { resolved -> String in
                        defer { free(resolved) }
                        return String(cString: resolved)
                    } ?? path
                    guard !OpenFiles.isRunning(in: realPath) else { continue }
                    ApplicationCopier.removeStagingFolder(at: url)
                }
                // It may also be on a disk that isn't connected now.
                registry.removeIfGone(url)
            } else if name.hasPrefix(transactionPrefix) {
                thinner.recoverTransaction(at: url)
            } else if name.hasPrefix(SecureDirectoryRemover.stagingPrefix) {
                SecureDirectoryRemover.recover(at: url, registry: registry)
            } else {
                registry.remove(url)
            }
        }
    }

    private func openDirectoryNoFollow(atPath path: String) -> Int32 {
        path.withCString { pointer in
            Darwin.open(
                pointer,
                O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
            )
        }
    }

    private func openParentDirectory(
        rootFD: Int32,
        relativePath: String
    ) -> (fd: Int32, leaf: String)? {
        let components = relativePath
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
        guard let leaf = components.last,
              leaf != ".",
              leaf != ".."
        else {
            return nil
        }

        var currentFD = dup(rootFD)
        guard currentFD >= 0 else { return nil }

        for component in components.dropLast() {
            guard component != ".", component != ".." else {
                close(currentFD)
                return nil
            }

            let nextFD = component.withCString { pointer in
                openat(
                    currentFD,
                    pointer,
                    O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
                )
            }
            close(currentFD)
            guard nextFD >= 0 else {
                return nil
            }
            currentFD = nextFD
        }

        return (currentFD, leaf)
    }

    private func unlinkEntry(
        directoryFD: Int32,
        name: String,
        removeDirectory: Bool
    ) -> Bool {
        name.withCString { pointer in
            unlinkat(
                directoryFD,
                pointer,
                removeDirectory ? AT_REMOVEDIR : 0
            ) == 0
        }
    }

    /// Atomically exchanges two directory entries on the same volume.
    /// Returns 0 on success, otherwise the `errno` value.
    private func swapEntries(
        _ firstDirectoryFD: Int32,
        _ firstName: String,
        _ secondDirectoryFD: Int32,
        _ secondName: String
    ) -> Int32 {
        let status = firstName.withCString { firstPointer in
            secondName.withCString { secondPointer in
                renameatx_np(
                    firstDirectoryFD,
                    firstPointer,
                    secondDirectoryFD,
                    secondPointer,
                    UInt32(RENAME_SWAP)
                )
            }
        }
        return status == 0 ? 0 : errno
    }

    private func pathIdentityMatches(
        _ path: String,
        expected: FileSystemIdentity,
        requireDirectory: Bool
    ) -> Bool {
        FileSystemUtilities.identity(
            atPath: path,
            requireDirectory: requireDirectory
        ) == expected
    }

    private func transactionFailure(
        _ message: String,
        rollbackError: String?
    ) -> String {
        guard let rollbackError, !rollbackError.isEmpty else {
            return message
        }
        return "\(message) Rollback also reported: \(rollbackError)"
    }

    private func architectures(atPath path: String) -> [String]? {
        MachOInspector.architectures(atPath: path)
    }

    private func thinnableArchitecture(
        atPath path: String,
        targetArchitecture: String
    ) -> String? {
        // Replacing one name of a file would leave the others with the old
        // one, and store both.
        var info = stat()
        guard lstat(path, &info) == 0, info.st_nlink == 1,
              let architectures = architectures(atPath: path)
        else { return nil }
        return ArchitectureUtilities.preferredSlice(
            from: architectures,
            targetArchitecture: targetArchitecture
        )
    }
}

/// macOS transparent file compression (decmpfs), the format Apple's installers
/// use for app bundles. The file keeps its exact contents when read, so code
/// signatures are unaffected; only its size on disk changes.
enum TransparentCompression {
    enum Outcome: Equatable {
        /// The file is compressed and reads back identically.
        case compressed
        /// The file was left as it was (unsupported, too small to gain, or
        /// compression failed cleanly).
        case unchanged
        /// Compression failed and the original contents could not be
        /// restored. The file must not be used.
        case damaged
    }

    private static let chunkSize = 64 * 1024
    private static let largeFileSize: Int64 = 32 * 1024 * 1024
    private static let largeFiles = DispatchSemaphore(value: 2)
    /// LZFSE chunks stored in the resource fork.
    private static let lzfseResourceForkType: UInt32 = 12
    private static let resourceForkName = "com.apple.ResourceFork"
    private static let headerName = "com.apple.decmpfs"
    private static let compressedFlag = UInt32(UF_COMPRESSED)

    static func isCompressed(atPath path: String) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0 else { return false }
        return info.st_flags & compressedFlag != 0
    }

    /// Compresses a regular file in place, then reads it back and compares it
    /// with the original bytes. Only use this after every other metadata
    /// change: copying flags from an uncompressed file onto a compressed one
    /// leaves it reading as empty.
    @discardableResult
    static func compressFile(atPath path: String) -> Outcome {
        // Opening a compressed file for writing decompresses it.
        guard !isCompressed(atPath: path) else { return .unchanged }
        let fd = open(path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return .unchanged }
        defer { close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG,
              info.st_flags & compressedFlag == 0,
              // Other links would change too.
              info.st_nlink == 1,
              info.st_size > 0,
              // Chunk offsets are 32-bit.
              info.st_size < Int64(UInt32.max / 2),
              // Compression stores its data in these attributes, so an
              // existing resource fork would be overwritten.
              !hasAttribute(fd, resourceForkName),
              !hasAttribute(fd, headerName)
        else {
            return .unchanged
        }

        // Compressing holds the file about three times over in memory, so
        // large files are left as they are, and only a couple of big ones
        // are compressed at a time however many run at once.
        guard info.st_size <= ApplicationThinner.largestCompressibleFile else { return .unchanged }
        let isLarge = info.st_size > largeFileSize
        if isLarge { largeFiles.wait() }
        defer { if isLarge { largeFiles.signal() } }

        let size = Int(info.st_size)
        var original = [UInt8](repeating: 0, count: size)
        guard readFully(fd, into: &original),
              let fork = resourceFork(for: original),
              // Worth it only when at least one disk block is saved.
              fork.count + 4096 <= size
        else {
            return .unchanged
        }

        var header = [UInt8]("fpmc".utf8)
        withUnsafeBytes(of: lzfseResourceForkType.littleEndian) { header += $0 }
        withUnsafeBytes(of: UInt64(size).littleEndian) { header += $0 }

        // XATTR_CREATE never replaces an attribute that appeared since the
        // check; on failure only the attributes created here are removed.
        let create = XATTR_SHOWCOMPRESSION | XATTR_CREATE
        guard fsetxattr(fd, resourceForkName, fork, fork.count, 0, create) == 0 else {
            return .unchanged
        }
        guard fsetxattr(fd, headerName, header, header.count, 0, create) == 0 else {
            fremovexattr(fd, resourceForkName, XATTR_SHOWCOMPRESSION)
            return .unchanged
        }

        guard ftruncate(fd, 0) == 0 else {
            removeCompressionAttributes(fd)
            return .unchanged
        }

        guard fchflags(fd, info.st_flags | compressedFlag) == 0 else {
            return restore(fd, path: path, original: original, info: info)
        }
        restoreTimes(fd, info: info)

        guard contents(atPath: path) == original else {
            return restore(fd, path: path, original: original, info: info)
        }
        return .compressed
    }

    /// Bytes the file would take compressed, worked out a chunk at a time
    /// in memory. Nothing is written. Nil if the file can't be read.
    static func compressedSize(ofFileAtPath path: String) -> UInt64? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }

        let scratch = UnsafeMutableRawPointer.allocate(
            byteCount: compression_encode_scratch_buffer_size(COMPRESSION_LZFSE),
            alignment: 16
        )
        defer { scratch.deallocate() }
        var chunk = [UInt8](repeating: 0, count: chunkSize)
        var encoded = [UInt8](repeating: 0, count: chunkSize + 1024)
        // The chunk table: one offset per chunk, plus the end.
        var total = UInt64(MemoryLayout<UInt32>.size)
        var offset: off_t = 0
        while offset < info.st_size {
            let count = chunk.withUnsafeMutableBytes { bytes in
                pread(fd, bytes.baseAddress!, chunkSize, offset)
            }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return nil }
            let encodedLength = chunk.withUnsafeBufferPointer { source in
                encoded.withUnsafeMutableBufferPointer { destination in
                    compression_encode_buffer(
                        destination.baseAddress!,
                        destination.count,
                        source.baseAddress!,
                        count,
                        scratch,
                        COMPRESSION_LZFSE
                    )
                }
            }
            guard encodedLength > 0 else { return nil }
            total += UInt64(encodedLength) + UInt64(MemoryLayout<UInt32>.size)
            offset += off_t(count)
        }
        return total
    }

    /// How small a few chunks spread over the file get. Quick also for a
    /// large file. Nothing is written. Nil if the file can't be read.
    static func sample(ofFileAtPath path: String) -> (read: UInt64, compressed: UInt64)? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 else { return nil }
        let chunks = (Int(info.st_size) + chunkSize - 1) / chunkSize
        var read: UInt64 = 0
        var compressed: UInt64 = 0
        var chunk = [UInt8](repeating: 0, count: chunkSize)
        var encoded = [UInt8](repeating: 0, count: chunkSize + 1024)
        for index in Set((0..<4).map { $0 * (chunks - 1) / 3 }) {
            let count = pread(fd, &chunk, chunkSize, off_t(index * chunkSize))
            guard count > 0 else { return nil }
            let length = compression_encode_buffer(&encoded, encoded.count, &chunk, count, nil, COMPRESSION_LZFSE)
            guard length > 0 else { return nil }
            read += UInt64(count)
            compressed += UInt64(length)
        }
        return (read, compressed)
    }

    /// Anything but a clear "no such attribute" counts as present.
    private static func hasAttribute(_ fd: Int32, _ name: String) -> Bool {
        fgetxattr(fd, name, nil, 0, 0, XATTR_SHOWCOMPRESSION) >= 0
            || errno != ENOATTR
    }

    private static func resourceFork(for data: [UInt8]) -> [UInt8]? {
        let chunkCount = (data.count + chunkSize - 1) / chunkSize
        let tableSize = (chunkCount + 1) * MemoryLayout<UInt32>.size
        var fork = [UInt8](repeating: 0, count: tableSize)
        fork.reserveCapacity(tableSize + data.count / 2)

        let scratch = UnsafeMutableRawPointer.allocate(
            byteCount: compression_encode_scratch_buffer_size(COMPRESSION_LZFSE),
            alignment: 16
        )
        defer { scratch.deallocate() }
        // LZFSE stores incompressible input raw with a small header.
        var encoded = [UInt8](repeating: 0, count: chunkSize + 1024)
        var offsets: [UInt32] = []

        for index in 0..<chunkCount {
            let start = index * chunkSize
            let length = min(chunkSize, data.count - start)
            let encodedLength = data.withUnsafeBufferPointer { source in
                encoded.withUnsafeMutableBufferPointer { destination in
                    compression_encode_buffer(
                        destination.baseAddress!,
                        destination.count,
                        source.baseAddress! + start,
                        length,
                        scratch,
                        COMPRESSION_LZFSE
                    )
                }
            }
            guard encodedLength > 0 else { return nil }
            offsets.append(UInt32(fork.count))
            fork += encoded[0..<encodedLength]
        }
        offsets.append(UInt32(fork.count))

        for (index, offset) in offsets.enumerated() {
            withUnsafeBytes(of: offset.littleEndian) { bytes in
                fork.replaceSubrange(index * 4..<index * 4 + 4, with: bytes)
            }
        }
        return fork
    }

    /// Puts the original bytes back after a failed attempt.
    private static func restore(
        _ fd: Int32,
        path: String,
        original: [UInt8],
        info: stat
    ) -> Outcome {
        NSLog("Transparent compression failed for %@; restoring.", path)
        guard fchflags(fd, info.st_flags & ~compressedFlag) == 0 else {
            return .damaged
        }
        removeCompressionAttributes(fd)
        guard ftruncate(fd, 0) == 0,
              writeFully(fd, original)
        else {
            return .damaged
        }
        restoreTimes(fd, info: info)
        return contents(atPath: path) == original ? .unchanged : .damaged
    }

    private static func removeCompressionAttributes(_ fd: Int32) {
        _ = fremovexattr(fd, headerName, XATTR_SHOWCOMPRESSION)
        _ = fremovexattr(fd, resourceForkName, XATTR_SHOWCOMPRESSION)
    }

    private static func restoreTimes(_ fd: Int32, info: stat) {
        var times = [info.st_atimespec, info.st_mtimespec]
        _ = futimens(fd, &times)
    }

    /// Reads through a fresh descriptor so the kernel decompresses the file.
    private static func contents(atPath path: String) -> [UInt8]? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: Int(info.st_size))
        return readFully(fd, into: &buffer) ? buffer : nil
    }

    private static func readFully(_ fd: Int32, into buffer: inout [UInt8]) -> Bool {
        var offset = 0
        while offset < buffer.count {
            let count = buffer.withUnsafeMutableBytes { bytes in
                pread(fd, bytes.baseAddress! + offset, bytes.count - offset, off_t(offset))
            }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return false }
            offset += count
        }
        return true
    }

    private static func writeFully(_ fd: Int32, _ data: [UInt8]) -> Bool {
        var offset = 0
        while offset < data.count {
            let count = data.withUnsafeBytes { bytes in
                pwrite(fd, bytes.baseAddress! + offset, bytes.count - offset, off_t(offset))
            }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return false }
            offset += count
        }
        return true
    }
}

/// How much transparent compression would save, without changing anything.
enum CompressionEstimate {
    case none
    /// Instant: typical savings for each kind of file, measured across
    /// real apps and rounded down.
    case byType
    /// Exact: compresses each file in memory, the way Archify would, and
    /// discards the result.
    case measured

    private static let blockSize: UInt64 = 4096

    /// Space saved by compressing the file at `path`, which uses
    /// `allocatedSize` on disk.
    func savings(atPath path: String, isMachO: Bool, allocatedSize: UInt64) -> UInt64 {
        let saved: UInt64
        switch self {
        case .none:
            return 0
        case .byType:
            saved = UInt64(Double(allocatedSize) * Self.typicalSavings(forPath: path, isMachO: isMachO))
        case .measured:
            // Only files that gain at least a block are compressed.
            guard let compressed = TransparentCompression.compressedSize(ofFileAtPath: path),
                  compressed + Self.blockSize <= Self.fileSize(atPath: path) else { return 0 }
            let stored = (compressed + Self.blockSize - 1) / Self.blockSize * Self.blockSize
            saved = allocatedSize > stored ? allocatedSize - stored : 0
        }
        return saved >= Self.blockSize ? min(saved, allocatedSize) : 0
    }

    /// What is left of a whole file's savings when thinning keeps only part
    /// of it.
    static func scaled(_ savings: UInt64, kept: UInt64, of size: UInt64) -> UInt64 {
        guard size > 0, kept < size else { return savings }
        let saved = UInt64(Double(savings) * Double(kept) / Double(size))
        return saved >= blockSize ? saved : 0
    }

    /// Fraction of a file's size that compression typically saves.
    static func typicalSavings(forPath path: String, isMachO: Bool) -> Double {
        if isMachO { return 0.55 }
        switch (path as NSString).pathExtension.lowercased() {
        case "js", "mjs", "cjs", "json", "css", "html", "htm", "txt", "strings",
             "stringsdict", "loctable", "plist", "xml", "svg", "md", "map", "ts",
             "py", "lua", "sh", "rb", "pl", "yaml", "yml", "csv", "h", "swift":
            return 0.65
        case "pak":
            return 0.6
        case "asar", "nib":
            return 0.45
        case "ttf", "otf", "ttc":
            return 0.4
        case "dat", "bin", "db", "sqlite":
            return 0.35
        case "zip", "gz", "xz", "7z", "dmg", "jar", "bz2", "zst", "br", "lz4", "pkg":
            return 0.3
        case "car":
            return 0.15
        case "png", "jpg", "jpeg", "gif", "heic", "webp", "tiff", "tif", "bmp", "icns":
            return 0.05
        case "mp3", "mp4", "mov", "m4a", "m4v", "aac", "caf", "wav", "aiff", "ogg",
             "opus", "woff", "woff2":
            return 0
        default:
            return 0.2
        }
    }

    private static func fileSize(atPath path: String) -> UInt64 {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_size > 0 else { return 0 }
        return UInt64(info.st_size)
    }
}

enum InterruptedWork {
    /// A record we couldn't read still needs attention. App paths are absolute.
    static let unknown = "Unknown app"

    /// The app a folder of unfinished work belongs to, if it had started to
    /// change it.
    static func application(at folder: URL) -> String? {
        let name = folder.lastPathComponent
        if name.hasPrefix(ApplicationThinner.transactionPrefix) { return ApplicationThinner.interruptedApplication(at: folder) }
        if name.hasPrefix(SecureDirectoryRemover.stagingPrefix) { return SecureDirectoryRemover.interruptedApplication(at: folder) }
        return nil
    }
}
