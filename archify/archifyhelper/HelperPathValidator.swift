import Darwin
import Foundation

struct ValidatedHelperPath {
    let path: String
    let rootPath: String
    let relativeComponents: [String]
    let identity: FileSystemIdentity
}

/// Removes folders from an app, all of them or none. They move out of the app
/// first, one step each, so the app never has part of a folder. Only once all
/// are out are they deleted. What goes where is written down before, so a
/// removal that was cut short is put back.
struct SecureDirectoryRemover {
    static let appChangedMessage =
        "The app changed after the scan, so it was left alone. Scan again to see what it needs now."
    static let wouldBreakSignatureMessage =
        "Removing these languages would break the app's signature, so they were left as they were."
    static let stagingPrefix = ".archify-languages-"
    private static let recordName = "removal.plist"

    /// What a removal takes out. It exists from before the first move until
    /// all are out and checked.
    private struct Record: Codable {
        struct Folder: Codable {
            /// Its place in the app.
            let path: [String]
            let staged: String
            let inode: UInt64
        }

        let application: String
        let inode: UInt64
        let folders: [Folder]
    }

    /// A folder on the app's disk. The helper's own, which no other user can
    /// change, or the one the app is in.
    let staging: URL
    /// Remembers work outside the helper's own folder.
    var registry: TransactionRegistry?
    /// Tests replace this one.
    var isRunning: (_ app: String, _ patience: TimeInterval) -> Bool = OpenFiles.isRunning

    /// Nil when done, otherwise why nothing was removed. `isCurrent` runs once
    /// the folders are out and nothing is deleted yet.
    func remove(_ targets: [ValidatedHelperPath], fromApplication application: String, isCurrent: () -> Bool = { true }) -> String? {
        let applicationFD = open(application, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard applicationFD >= 0 else { return "Unable to open the app safely." }
        defer { close(applicationFD) }
        guard flock(applicationFD, LOCK_EX | LOCK_NB) == 0 || errno != EWOULDBLOCK else {
            return ApplicationThinner.alreadyChangingMessage
        }
        guard recoverWork(forApplication: application) else { return ApplicationThinner.interruptedChangeMessage }
        // It may have been opened while the person typed their password.
        guard !isRunning(application, 3) else { return ApplicationThinner.runningMessage }
        let signature = ApplicationThinner.signatureStrength(ofApplication: application)

        let place = staging.appendingPathComponent(Self.stagingPrefix + UUID().uuidString, isDirectory: true)
        guard mkdir(place.path, 0o700) == 0 else { return "Unable to prepare the removal." }
        let placeFD = open(place.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard placeFD >= 0 else {
            rmdir(place.path)
            return "Unable to prepare the removal."
        }
        defer { close(placeFD) }
        registry?.add(place)
        // Held until the end, so nothing takes this for interrupted work.
        guard flock(placeFD, LOCK_EX | LOCK_NB) == 0,
              Self.write(targets, ofApplication: application, to: placeFD) else {
            Self.empty(place, registry: registry)
            return "Unable to prepare the removal."
        }

        var moved: [(parent: Int32, name: String, staged: String)] = []
        defer { moved.forEach { close($0.parent) } }
        func undo(_ reason: String) -> String {
            var lost: [String] = []
            for item in moved.reversed() where renameatx_np(placeFD, item.staged, item.parent, item.name, UInt32(RENAME_EXCL)) != 0 {
                lost.append(item.name)
            }
            guard lost.isEmpty else {
                return "\(reason) \(lost.joined(separator: ", ")) couldn't be put back. Installing the app again fixes this."
            }
            Self.empty(place, registry: registry)
            return reason
        }

        for (index, target) in targets.enumerated() {
            let rootFD = open(target.rootPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard rootFD >= 0 else { return undo("Unable to open the folder safely.") }
            defer { close(rootFD) }
            guard let parent = Self.openParentDirectory(rootFD: rootFD, components: target.relativeComponents) else {
                return undo("Unable to open the folder safely.")
            }
            let staged = String(index)
            guard FileSystemUtilities.identity(atDirectoryFD: parent.fd, name: parent.leaf, requireDirectory: true) == target.identity else {
                close(parent.fd)
                return undo(Self.appChangedMessage)
            }
            guard renameatx_np(parent.fd, parent.leaf, placeFD, staged, UInt32(RENAME_EXCL)) == 0 else {
                let error = errno
                close(parent.fd)
                return undo(
                    error == EPERM || error == EACCES
                        ? ApplicationThinner.changeNotPermittedMessage
                        : "A language folder couldn't be removed: \(String(cString: strerror(error)))."
                )
            }
            moved.append((parent.fd, parent.leaf, staged))
            guard FileSystemUtilities.identity(atDirectoryFD: placeFD, name: staged, requireDirectory: true) == target.identity else {
                return undo(Self.appChangedMessage)
            }
        }
        guard ApplicationThinner.keepsSignature(ofApplication: application, strength: signature) else {
            return undo(Self.wouldBreakSignatureMessage)
        }
        guard isCurrent() else { return undo(Self.appChangedMessage) }
        guard !isRunning(application, 0) else { return undo(ApplicationThinner.runningMessage) }

        // The app is done. What can't be deleted now is, the next time.
        guard unlinkat(placeFD, Self.recordName, 0) == 0 else { return undo("Unable to finish the removal.") }
        _ = fcntl(placeFD, F_FULLFSYNC)
        Self.empty(place, registry: registry)
        return nil
    }

    private static func write(_ targets: [ValidatedHelperPath], ofApplication application: String, to placeFD: Int32) -> Bool {
        guard let inode = FileSystemUtilities.identity(atPath: application, requireDirectory: true)?.inode,
              targets.allSatisfy({ $0.path.hasPrefix(application + "/") }) else { return false }
        let record = Record(application: application, inode: inode, folders: targets.enumerated().map { index, target in
            Record.Folder(
                path: target.path.dropFirst(application.count + 1).split(separator: "/").map(String.init),
                staged: String(index), inode: target.identity.inode
            )
        })
        guard let data = try? PropertyListEncoder().encode(record) else { return false }
        let fd = openat(placeFD, recordName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) } == data.count
            && (fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0) && fsync(placeFD) == 0
    }

    // MARK: - Interrupted removals

    private enum Reading {
        case none
        case unreadable
        case found(Record)
    }

    private static func record(in placeFD: Int32) -> Reading {
        let fd = openat(placeFD, recordName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return errno == ENOENT ? .none : .unreadable }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard let data = try? handle.readToEnd(), let record = try? PropertyListDecoder().decode(Record.self, from: data) else {
            return .unreadable
        }
        return .found(record)
    }

    /// The app a removal that was cut short took folders out of.
    static func interruptedApplication(at place: URL) -> String? {
        let placeFD = open(place.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard placeFD >= 0 else { return errno == ENOENT ? nil : InterruptedWork.unknown }
        defer { close(placeFD) }
        switch record(in: placeFD) {
        case .found(let record): return record.application
        case .unreadable: return InterruptedWork.unknown
        case .none: return nil
        }
    }

    /// Puts back what earlier removals were cut short in, and deletes what
    /// finished ones left behind.
    func recoverLeftovers() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: staging.path)) ?? []
        for name in names where name.hasPrefix(Self.stagingPrefix) {
            Self.recover(at: staging.appendingPathComponent(name, isDirectory: true), registry: registry)
        }
    }

    private func recoverWork(forApplication application: String) -> Bool {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: staging.path)) ?? []
        return names.filter { $0.hasPrefix(Self.stagingPrefix) }
            .map { staging.appendingPathComponent($0, isDirectory: true) }
            .filter { Self.interruptedApplication(at: $0) == application }
            .allSatisfy { Self.recover(at: $0, registry: registry, holdsApplication: true) }
    }

    /// Returns false, and keeps everything, when a folder can't go back now.
    @discardableResult
    static func recover(at place: URL, registry: TransactionRegistry? = nil, holdsApplication: Bool = false) -> Bool {
        guard place.lastPathComponent.hasPrefix(stagingPrefix) else { return false }
        let placeFD = open(place.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard placeFD >= 0 else {
            guard errno == ENOENT, registry?.canFind(place) != false else { return false }
            registry?.remove(place)
            return true
        }
        defer { close(placeFD) }
        guard flock(placeFD, LOCK_EX | LOCK_NB) == 0 else { return false }

        let found: Record
        switch record(in: placeFD) {
        case .none:
            // Nothing was moved yet, or all of it was and the app is done.
            empty(place, registry: registry)
            return true
        case .unreadable:
            NSLog("Couldn't read what a language removal took out: %@", place.path)
            return false
        case .found(let record): found = record
        }

        guard let device = FileSystemUtilities.identity(ofFileDescriptor: placeFD, requireDirectory: true)?.device else { return false }
        var application: Int32 = -1
        // The app may have been renamed since.
        for path in [found.application, "/.vol/\(device)/\(found.inode)"] where application < 0 {
            let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else {
                guard [ENOENT, ENOTDIR, ELOOP].contains(errno) else { return false }
                continue
            }
            if FileSystemUtilities.identity(ofFileDescriptor: fd, requireDirectory: true) == FileSystemIdentity(device: device, inode: found.inode) {
                application = fd
            } else {
                close(fd)
            }
        }
        // It was deleted or replaced, so these have nothing to go back to.
        guard application >= 0 else {
            empty(place, registry: registry)
            return true
        }
        defer { close(application) }
        guard holdsApplication || flock(application, LOCK_EX | LOCK_NB) == 0 || errno != EWOULDBLOCK else { return false }

        var isComplete = true
        for folder in found.folders.reversed() {
            var info = stat()
            guard fstatat(placeFD, folder.staged, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                // Never moved, or back already.
                if errno != ENOENT { isComplete = false }
                continue
            }
            guard info.st_mode & S_IFMT == S_IFDIR, UInt64(info.st_ino) == folder.inode else {
                isComplete = false
                continue
            }
            guard let parent = openParentDirectory(rootFD: application, components: folder.path) else {
                isComplete = false
                continue
            }
            // A new folder with the same name may have different contents.
            if renameatx_np(placeFD, folder.staged, parent.fd, parent.leaf, UInt32(RENAME_EXCL)) != 0 { isComplete = false }
            close(parent.fd)
        }
        guard isComplete, unlinkat(placeFD, recordName, 0) == 0 else {
            NSLog("Couldn't put back all languages of an interrupted removal: %@", place.path)
            return false
        }
        NSLog("Put back the languages of an interrupted removal.")
        empty(place, registry: registry)
        return true
    }

    private static func empty(_ place: URL, registry: TransactionRegistry?) {
        let placeFD = open(place.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard placeFD >= 0 else { return }
        let error = SecureDirectoryRemover(staging: place).removeContents(ofDirectoryFD: placeFD)
        close(placeFD)
        guard error == 0, rmdir(place.path) == 0 else {
            NSLog("Couldn't delete all removed language folders: %s", strerror(error == 0 ? errno : error))
            return
        }
        registry?.remove(place)
    }

    static func openParentDirectory(
        rootFD: Int32,
        components: [String]
    ) -> (fd: Int32, leaf: String)? {
        guard let leaf = components.last else {
            return nil
        }

        var currentFD = dup(rootFD)
        guard currentFD >= 0 else {
            return nil
        }

        for component in components.dropLast() {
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

    /// Returns 0 on success, otherwise the `errno` of the first failure.
    private func removeContents(ofDirectoryFD directoryFD: Int32) -> Int32 {
        let streamFD = dup(directoryFD)
        guard streamFD >= 0,
              let directory = fdopendir(streamFD)
        else {
            let error = errno
            if streamFD >= 0 {
                close(streamFD)
            }
            return error
        }
        defer { closedir(directory) }

        // Never follow a mount point out of the language folder: removal
        // runs as root and must stay on the app's own volume.
        var directoryInfo = stat()
        guard fstat(directoryFD, &directoryInfo) == 0 else {
            return errno
        }

        while let entry = readdir(directory) {
            let name = directoryEntryName(entry)
            if name == "." || name == ".." {
                continue
            }

            var info = stat()
            let statStatus = name.withCString { pointer in
                fstatat(
                    directoryFD,
                    pointer,
                    &info,
                    AT_SYMLINK_NOFOLLOW
                )
            }
            guard statStatus == 0 else {
                return errno
            }

            guard info.st_dev == directoryInfo.st_dev else {
                return EXDEV
            }

            let type = info.st_mode & mode_t(S_IFMT)
            if type == mode_t(S_IFDIR) {
                let childFD = name.withCString { pointer in
                    openat(
                        directoryFD,
                        pointer,
                        O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
                    )
                }
                guard childFD >= 0 else {
                    return errno
                }
                // The entry may have been replaced since it was examined.
                var childInfo = stat()
                guard fstat(childFD, &childInfo) == 0,
                      childInfo.st_dev == info.st_dev,
                      childInfo.st_ino == info.st_ino
                else {
                    close(childFD)
                    return EBUSY
                }
                _ = fchflags(childFD, 0)
                let childError = removeContents(ofDirectoryFD: childFD)
                close(childFD)
                guard childError == 0 else {
                    return childError
                }
                guard name.withCString({
                    unlinkat(directoryFD, $0, AT_REMOVEDIR)
                }) == 0 else {
                    return errno
                }
            } else {
                // Locked files can move with their folder, but not go.
                if type == mode_t(S_IFREG), info.st_flags != 0, info.st_nlink == 1 {
                    let fd = openat(directoryFD, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                    if fd >= 0 {
                        _ = fchflags(fd, 0)
                        close(fd)
                    }
                }
                guard name.withCString({
                    unlinkat(directoryFD, $0, 0)
                }) == 0 else {
                    return errno
                }
            }
        }

        return 0
    }

    private func directoryEntryName(
        _ entry: UnsafeMutablePointer<dirent>
    ) -> String {
        withUnsafePointer(to: entry.pointee.d_name) { pointer in
            pointer.withMemoryRebound(
                to: CChar.self,
                capacity: MemoryLayout.size(
                    ofValue: entry.pointee.d_name
                )
            ) {
                String(cString: $0)
            }
        }
    }
}

struct HelperPathValidator {
    private let fileManager: FileManager
    private let allowedRoots: [String]

    init(allowedDirectories: [String], fileManager: FileManager = .default) {
        self.fileManager = fileManager
        self.allowedRoots = allowedDirectories.map {
            URL(fileURLWithPath: $0)
                .standardized
                .resolvingSymlinksInPath()
                .path
        }
    }

    func allowedPath(_ path: String) -> String? {
        validatedTarget(path)?.path
    }

    func applicationPath(_ path: String) -> String? {
        applicationTarget(path)?.path
    }

    func languageResourcePath(_ path: String) -> String? {
        languageResourceTarget(path)?.path
    }

    func applicationTarget(_ path: String) -> ValidatedHelperPath? {
        guard let target = validatedTarget(path),
              URL(fileURLWithPath: target.path)
                .pathExtension
                .lowercased() == "app",
              // Not an app inside another app, whose seal changing it breaks.
              !URL(fileURLWithPath: target.path).deletingLastPathComponent().pathComponents.contains(where: {
                  $0.lowercased().hasSuffix(".app")
              }),
              !RunningArchify.isAt(target.path),
              FileSystemUtilities.identity(
                atPath: target.path,
                requireDirectory: true
              ) == target.identity
        else {
            return nil
        }
        return target
    }

    func languageResourceTarget(_ path: String) -> ValidatedHelperPath? {
        guard let target = validatedTarget(path) else { return nil }

        let url = URL(fileURLWithPath: target.path)
        guard url.pathExtension.lowercased() == "lproj",
              url.lastPathComponent.caseInsensitiveCompare("Base.lproj")
                != .orderedSame,
              url.deletingLastPathComponent().pathComponents.contains(where: {
                   $0.lowercased().hasSuffix(".app")
              }),
              FileSystemUtilities.identity(
                atPath: target.path,
                requireDirectory: true
              ) == target.identity
        else {
            return nil
        }

        return target
    }

    func validatedTarget(_ path: String) -> ValidatedHelperPath? {
        let candidate = URL(fileURLWithPath: path)
            .standardized
            .path

        for allowedRoot in allowedRoots {
            guard candidate.hasPrefix(allowedRoot + "/") else {
                continue
            }

            let relative = String(
                candidate.dropFirst(allowedRoot.count + 1)
            )
            let components = relative
                .split(separator: "/", omittingEmptySubsequences: true)
                .map(String.init)
            guard !components.isEmpty,
                  components.allSatisfy({
                      $0 != "." && $0 != ".."
                  }),
                  pathComponentsContainNoSymlinks(
                      rootPath: allowedRoot,
                      components: components
                  ),
                  let identity = FileSystemUtilities.identity(
                    atPath: candidate
                  )
            else {
                return nil
            }

            return ValidatedHelperPath(
                path: candidate,
                rootPath: allowedRoot,
                relativeComponents: components,
                identity: identity
            )
        }

        return nil
    }

    private func pathComponentsContainNoSymlinks(
        rootPath: String,
        components: [String]
    ) -> Bool {
        var current = rootPath
        for component in components {
            current = (current as NSString)
                .appendingPathComponent(component)

            var info = stat()
            let status = current.withCString { pointer in
                lstat(pointer, &info)
            }
            guard status == 0 else {
                return false
            }
            if (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFLNK) {
                return false
            }
        }
        return true
    }
}

/// What Archify Helper may move to the Trash as root: one app, or one item
/// an app installed in the system-wide Library folders. Never macOS's own
/// items or Archify's.
enum PrivilegedTrashRules {
    enum Kind: Equatable {
        /// An app directly in /Applications or in a folder inside it.
        case application
        /// A launchd property list.
        case launchdJob(isDaemon: Bool)
        /// A file in /Library/PrivilegedHelperTools.
        case helperTool
        /// A file or folder directly inside a Library folder.
        case libraryItem
    }

    static let roots: [(path: String, kind: Kind)] = [
        ("/Applications", .application),
        ("/Library/LaunchDaemons", .launchdJob(isDaemon: true)),
        ("/Library/LaunchAgents", .launchdJob(isDaemon: false)),
        ("/Library/PrivilegedHelperTools", .helperTool),
        ("/Library/Application Support", .libraryItem),
        ("/Library/Caches", .libraryItem),
        ("/Library/Preferences", .libraryItem),
        ("/Library/Logs", .libraryItem)
    ]

    private static func hasAppStoreReceipt(_ target: ValidatedHelperPath) -> Bool {
        var info = stat()
        return lstat(target.path + "/Contents/_MASReceipt/receipt", &info) == 0
            && info.st_mode & S_IFMT == S_IFREG
    }

    static func isProtectedName(_ name: String) -> Bool {
        let lowered = name.lowercased()
        return lowered.hasPrefix(".")
            || lowered.hasPrefix("com.apple.")
            || lowered.hasPrefix("apple")
            || lowered.hasPrefix("org.cups.")
            || lowered.hasPrefix("com.oct4pie.archify")
    }

    /// Items macOS keeps in the system-wide Library folders whose names
    /// don't say they are Apple's.
    static let macOSLibraryNames: Set<String> = [
        "app store", "audio", "bluetooth", "btserver", "colorsync",
        "crashreporter", "desktop pictures", "diagnosticreports",
        "directoryservice", "hidfw-crashlogs", "ilifemediabrowser",
        "keychains", "livefsd", "lkdc-setup.log", "logging", "logic",
        "managed preferences", "mcxtools.log", "opendirectory", "proapps",
        "script editor", "systemconfiguration", "systemmigration",
        "systemmigrationd.plist", "windowserver", "xsan"
    ]

    /// Flags macOS sets on items that must stay put.
    private static let protectedFlags = UInt32(SF_RESTRICTED | SF_NOUNLINK | SF_IMMUTABLE | UF_IMMUTABLE | SF_APPEND | UF_APPEND)

    /// The validated item and what kind it is, or nil when the helper must
    /// refuse it. `excludedApplication` is Archify's own bundle.
    static func target(
        for path: String,
        excludedApplication: String?,
        roots: [(path: String, kind: Kind)] = roots
    ) -> (target: ValidatedHelperPath, kind: Kind)? {
        for root in roots {
            guard let target = HelperPathValidator(allowedDirectories: [root.path])
                .validatedTarget(path)
            else { continue }
            let components = target.relativeComponents
            guard let name = components.last,
                  !components.contains(where: isProtectedName)
            else { return nil }

            var info = stat()
            guard lstat(target.path, &info) == 0,
                  info.st_flags & protectedFlags == 0
            else { return nil }
            let type = info.st_mode & S_IFMT

            switch root.kind {
            case .application:
                let inFolder = components.count == 2
                    && !components[0].lowercased().hasSuffix(".app")
                guard components.count == 1 || inFolder,
                      name.lowercased().hasSuffix(".app"),
                      type == S_IFDIR,
                      target.path.lowercased() != excludedApplication?.lowercased(),
                      let identifier = bundleIdentifier(of: target),
                      // Apple's App Store apps may go; macOS's own apps never.
                      !identifier.lowercased().hasPrefix("com.oct4pie.archify"),
                      !isProtectedName(identifier) || hasAppStoreReceipt(target)
                else { return nil }
            case .launchdJob:
                guard components.count == 1,
                      name.lowercased().hasSuffix(".plist"),
                      type == S_IFREG
                else { return nil }
            case .helperTool:
                guard components.count == 1, type == S_IFREG else { return nil }
            case .libraryItem:
                guard components.count == 1,
                      type == S_IFREG || type == S_IFDIR,
                      !macOSLibraryNames.contains(name.lowercased())
                else { return nil }
            }
            return (target, root.kind)
        }
        return nil
    }

    /// The bundle identifier of the validated app, read without following
    /// symbolic links from the very folder that was validated. Apps from
    /// the App Store made for iPhone and iPad keep it in Wrapper/*.app.
    static func bundleIdentifier(of target: ValidatedHelperPath) -> String? {
        let rootFD = open(target.rootPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard rootFD >= 0 else { return nil }
        defer { close(rootFD) }
        guard let parent = SecureDirectoryRemover.openParentDirectory(
            rootFD: rootFD,
            components: target.relativeComponents
        ) else { return nil }
        defer { close(parent.fd) }

        let bundleFD = openat(parent.fd, parent.leaf, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard bundleFD >= 0 else { return nil }
        defer { close(bundleFD) }
        guard FileSystemUtilities.identity(ofFileDescriptor: bundleFD) == target.identity else { return nil }

        if let contentsFD = openDirectory(bundleFD, "Contents") {
            defer { close(contentsFD) }
            return infoValue("CFBundleIdentifier", in: contentsFD)
        }
        guard let wrapperFD = openDirectory(bundleFD, "Wrapper"),
              let listing = fdopendir(dup(wrapperFD))
        else { return nil }
        defer { close(wrapperFD); closedir(listing) }
        while let entry = readdir(listing) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) {
                String(cString: $0.bindMemory(to: CChar.self).baseAddress!)
            }
            guard name.lowercased().hasSuffix(".app"),
                  let appFD = openDirectory(wrapperFD, name)
            else { continue }
            defer { close(appFD) }
            if let identifier = infoValue("CFBundleIdentifier", in: appFD) {
                return identifier
            }
        }
        return nil
    }

    private static func openDirectory(_ parentFD: Int32, _ name: String) -> Int32? {
        let fd = openat(parentFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        return fd >= 0 ? fd : nil
    }

    /// Reads a value from the Info.plist in `directoryFD`, only from a
    /// regular file of reasonable size.
    private static func infoValue(_ key: String, in directoryFD: Int32) -> String? {
        let fd = openat(directoryFD, "Info.plist", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG,
              info.st_size <= 4 * 1024 * 1024,
              let data = try? handle.readToEnd(),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        return plist[key] as? String
    }

    /// The app bundle containing `executablePath`, if any.
    static func enclosingApplication(of executablePath: String) -> String? {
        guard let range = executablePath.range(of: ".app/Contents/") else { return nil }
        return String(executablePath[..<range.lowerBound]) + ".app"
    }
}

/// Moves a validated item into a user's Trash as root. Every step works on
/// open directories without following symbolic links, and the item is
/// checked to be the one that was validated before it moves.
struct SecureTrashMover {
    enum Outcome: Equatable {
        /// The item's path in the Trash.
        case moved(String)
        case failed(String)
    }

    static let recoveryWarning = "Check the Trash before you empty it."
    static let otherVolumeMessage =
        "This item is on another disk. Move it to the Trash in Finder."

    /// Returns the item's path in the Trash, or an error message.
    /// `beforeMove` runs once every check has passed, right before the
    /// item moves.
    func move(
        _ target: ValidatedHelperPath,
        toTrashOfUser uid: uid_t,
        homeDirectory: String,
        beforeMove: () -> Void = {}
    ) -> Outcome {
        let rootFD = open(target.rootPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard rootFD >= 0 else {
            return .failed("Unable to open the folder safely.")
        }
        defer { close(rootFD) }

        guard let parent = SecureDirectoryRemover.openParentDirectory(
            rootFD: rootFD,
            components: target.relativeComponents
        ) else {
            return .failed("Unable to open the folder safely.")
        }
        defer { close(parent.fd) }

        guard FileSystemUtilities.identity(atDirectoryFD: parent.fd, name: parent.leaf) == target.identity else {
            return .failed("The item changed before it could be moved.")
        }

        guard let trashFD = Self.openTrash(ofUser: uid, homeDirectory: homeDirectory) else {
            return .failed("Your Trash could not be opened safely.")
        }
        defer { close(trashFD) }

        var parentInfo = stat()
        var trashInfo = stat()
        guard fstat(parent.fd, &parentInfo) == 0, fstat(trashFD, &trashInfo) == 0 else {
            return .failed("Your Trash could not be opened safely.")
        }
        guard parentInfo.st_dev == trashInfo.st_dev else {
            return .failed(Self.otherVolumeMessage)
        }
        guard FileSystemUtilities.identity(atDirectoryFD: parent.fd, name: parent.leaf) == target.identity else {
            return .failed("The item changed before it could be moved.")
        }
        beforeMove()

        for candidate in Self.trashNames(for: parent.leaf) {
            let status = parent.leaf.withCString { from in
                candidate.withCString { to in
                    renameatx_np(parent.fd, from, trashFD, to, UInt32(RENAME_EXCL))
                }
            }
            if status == 0 {
                // Something swapped the item in after it was checked: put
                // it back where it was.
                guard FileSystemUtilities.identity(atDirectoryFD: trashFD, name: candidate) == target.identity else {
                    let restored = candidate.withCString { from in
                        parent.leaf.withCString { to in
                            renameatx_np(trashFD, from, parent.fd, to, UInt32(RENAME_EXCL))
                        }
                    }
                    if restored != 0 {
                        return .failed(Self.recoveryWarning + " Look for “\(candidate)” in Finder. Archify couldn't put it back.")
                    }
                    return .failed("The item changed before it could be moved.")
                }
                return .moved(
                    URL(fileURLWithPath: homeDirectory)
                        .appendingPathComponent(".Trash")
                        .appendingPathComponent(candidate)
                        .path
                )
            }
            if errno == EEXIST {
                continue
            }
            if errno == EPERM || errno == EACCES {
                return .failed(ApplicationThinner.changeNotPermittedMessage)
            }
            if errno == EXDEV {
                return .failed(Self.otherVolumeMessage)
            }
            return .failed("The item could not be moved to the Trash.")
        }
        return .failed("The Trash already holds too many items with this name.")
    }

    /// The user's ~/.Trash, only if it is a real folder the user owns.
    static func openTrash(ofUser uid: uid_t, homeDirectory: String) -> Int32? {
        let homeFD = open(homeDirectory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard homeFD >= 0 else { return nil }
        defer { close(homeFD) }
        var homeInfo = stat()
        guard fstat(homeFD, &homeInfo) == 0, homeInfo.st_uid == uid else { return nil }

        let trashFD = openat(homeFD, ".Trash", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard trashFD >= 0 else { return nil }
        var trashInfo = stat()
        guard fstat(trashFD, &trashInfo) == 0,
              trashInfo.st_uid == uid,
              (trashInfo.st_mode & S_IFMT) == S_IFDIR
        else {
            close(trashFD)
            return nil
        }
        return trashFD
    }

    /// "Example.app", then "Example 2.app", "Example 3.app", and so on.
    static func trashNames(for name: String) -> [String] {
        let url = URL(fileURLWithPath: name)
        let ext = url.pathExtension
        let stem = ext.isEmpty ? name : String(name.dropLast(ext.count + 1))
        return [name] + (2...100).map { ext.isEmpty ? "\(stem) \($0)" : "\(stem) \($0).\(ext)" }
    }
}
