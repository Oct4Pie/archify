//
//  LanguageCleaner.swift
//  archify
//
//  Created by oct4pie on 6/24/24.
//

import AppKit
import Combine
import Foundation

/// The localizations found in one app, grouped by language.
struct AppLanguage: Identifiable {
    let id = UUID()
    let appName: String
    let appPath: String
    /// Language key → the app's folders for that language.
    var languagePaths: [String: [String]]
    /// Folder path → bytes it occupies on disk.
    var folderSizes: [String: UInt64]
    /// Language keys the app or the user needs; never removed.
    var protectedLanguages: Set<String>
    /// What the app was when it was scanned.
    var revision: AppRevision?
    var folderIdentities: [String: FileSystemIdentity] = [:]

    var languages: [String] { languagePaths.keys.sorted() }

    func size(of language: String) -> UInt64 {
        (languagePaths[language] ?? []).reduce(0) { $0 + (folderSizes[$1] ?? 0) }
    }
}

/// One language across every scanned app, as shown in the list.
struct LanguageSummary: Identifiable {
    let key: String
    let displayName: String
    /// Apps that would lose this language if it were selected.
    let removableAppCount: Int
    let removableSize: UInt64
    var id: String { key }
}

final class LanguageCleaner: ObservableObject {
    /// What one app loses, fixed when the person confirms it.
    private struct Removal {
        struct Folder {
            let language: String
            let identity: FileSystemIdentity?
            let path: String
            let size: UInt64
        }

        let appID: UUID
        let appPath: String
        let revision: AppRevision?
        let folders: [Folder]
        var size: UInt64 { folders.reduce(0) { $0 + $1.size } }
    }

    @Published private(set) var apps: [AppLanguage] = []
    /// Languages the user chose to remove.
    @Published var selectedLanguages: Set<String> = []
    /// Apps the user chose to leave unchanged.
    @Published var excludedApps: Set<UUID> = []
    @Published private(set) var isScanning = false
    @Published private(set) var isRemoving = false
    @Published private(set) var progress = 0.0
    @Published private(set) var removedFilesLog = ""
    @Published private(set) var currentlyScanningApp = ""
    @Published private(set) var currentlyRemovingFile = ""
    @Published private(set) var removalFailures: [(path: String, reason: String)] = []
    /// Result of the latest removal, shown until the next one starts.
    @Published private(set) var lastRemoval: (folders: Int, bytes: UInt64)?
    /// Folders a canceled removal did not start; still selected.
    @Published private(set) var notStartedCount = 0
    /// The latest scan was canceled, so results cover only part of the apps.
    @Published private(set) var scanWasStopped = false
    @Published private(set) var isQuittingApps = false
    /// Pause/Resume and Cancel for scanning and removal.
    let control = RunControl()

    private let fileManager = FileManager.default
    private let applicationDiscovery = ApplicationDiscovery()
    private let languageDiscovery = LanguageResourceDiscovery()
    private let preferredLanguageCodes = LanguageProtection.preferredLanguageCodes()

    // MARK: - What the screen shows

    /// Removable languages, largest savings first.
    var languageSummaries: [LanguageSummary] {
        var appCounts: [String: Int] = [:]
        var sizes: [String: UInt64] = [:]
        for app in apps {
            // Removing an empty one frees nothing, so it stays.
            for language in app.languages where !isProtected(language, in: app) && app.size(of: language) > 0 {
                appCounts[language, default: 0] += 1
                sizes[language, default: 0] += app.size(of: language)
            }
        }
        return appCounts.keys
            .map {
                LanguageSummary(
                    key: $0,
                    displayName: LanguageProtection.displayName(forKey: $0),
                    removableAppCount: appCounts[$0] ?? 0,
                    removableSize: sizes[$0] ?? 0
                )
            }
            .sorted {
                $0.removableSize == $1.removableSize
                    ? $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
                    : $0.removableSize > $1.removableSize
            }
    }

    /// The user's own languages, which are kept in every app.
    var keptLanguageNames: [String] {
        let keys = Set(apps.flatMap(\.languages)).filter(isUserLanguage)
        var seen = Set<String>()
        return keys
            .map { LanguageProtection.displayName(forKey: LanguageProtection.languageCode($0)) }
            .filter { seen.insert($0).inserted }
            .sorted()
    }

    var totalRemovableSize: UInt64 {
        languageSummaries.reduce(0) { $0 + $1.removableSize }
    }

    /// Apps that would change with the current language selection.
    var affectedApps: [AppLanguage] {
        apps.filter { removableSize(in: $0, ignoringExclusion: true) > 0 }
    }

    func removableSize(in app: AppLanguage, ignoringExclusion: Bool = false) -> UInt64 {
        guard ignoringExclusion || !excludedApps.contains(app.id) else { return 0 }
        return app.languages
            .filter { selectedLanguages.contains($0) && !isProtected($0, in: app) }
            .reduce(0) { $0 + app.size(of: $1) }
    }

    var selectedSize: UInt64 {
        apps.reduce(0) { $0 + removableSize(in: $1) }
    }

    var selectedAppCount: Int {
        apps.filter { removableSize(in: $0) > 0 }.count
    }

    var selectedFolderCount: Int { selectedRemovals().reduce(0) { $0 + $1.folders.count } }

    func isProtected(_ language: String, in app: AppLanguage) -> Bool {
        isUserLanguage(language) || app.protectedLanguages.contains(language)
    }

    /// Base and the user's preferred languages are kept in every app.
    private func isUserLanguage(_ language: String) -> Bool {
        language.caseInsensitiveCompare("Base") == .orderedSame
            || preferredLanguageCodes.contains(LanguageProtection.languageCode(language))
    }

    // MARK: - Selection

    func toggleLanguage(_ key: String) {
        if selectedLanguages.contains(key) {
            selectedLanguages.remove(key)
        } else {
            selectedLanguages.insert(key)
        }
    }

    /// Changes only these, so a search never selects what it hides.
    func setSelected(_ languages: [String], _ isSelected: Bool) {
        if isSelected { selectedLanguages.formUnion(languages) } else { selectedLanguages.subtract(languages) }
    }

    func setIncluded(_ apps: [UUID], _ isIncluded: Bool) {
        if isIncluded { excludedApps.subtract(apps) } else { excludedApps.formUnion(apps) }
    }

    /// The names of the apps that would change now.
    var selectedAppNames: [String] {
        apps.filter { removableSize(in: $0) > 0 }
            .map { URL(fileURLWithPath: $0.appName).deletingPathExtension().lastPathComponent }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    func toggleApp(_ id: UUID) {
        if excludedApps.contains(id) {
            excludedApps.remove(id)
        } else {
            excludedApps.insert(id)
        }
    }

    /// Leaves the app, and every copy of it, out of this and future scans.
    func alwaysSkip(_ app: AppLanguage) {
        guard !isRemoving, Exclusions.shared.exclude(applicationAt: app.appPath) else { return }
        let excluded = Exclusions.shared.appIdentifiers
        let skipped = Set(apps.filter {
            Exclusions.isExcluded(applicationAt: $0.appPath, in: excluded)
        }.map(\.id))
        apps.removeAll { skipped.contains($0.id) }
        excludedApps.subtract(skipped)
    }

    // MARK: - Open apps

    /// Apps with selected languages that are open right now.
    func runningAffectedApps() -> [NSRunningApplication] {
        RunningApplications.running(in: selectedAppPaths)
    }

    /// Asks the open apps to quit, then removes. Apps that stay open (for
    /// example with unsaved work) are skipped, not changed.
    func quitAppsThenRemove(_ runningApps: [NSRunningApplication]) {
        guard !isBusy else { return }
        let removals = selectedRemovals()
        isQuittingApps = true
        RunningApplications.quit(runningApps) { [weak self] in
            self?.isQuittingApps = false
            self?.remove(removals)
        }
    }

    func removeSkippingOpenApps() {
        let open = RunningApplications.runningAppPaths(in: selectedAppPaths)
        excludedApps.formUnion(apps.filter { open.contains($0.appPath) }.map(\.id))
        removeSelected()
    }

    /// How many affected apps are open, counting each app once.
    var openAffectedAppCount: Int {
        RunningApplications.runningAppPaths(in: selectedAppPaths).count
    }

    private var selectedAppPaths: [String] {
        apps.filter { removableSize(in: $0) > 0 }.map(\.appPath)
    }

    // MARK: - Scanning

    func scanForAppsAndLanguages() {
        guard !isBusy else { return }
        isScanning = true
        scanWasStopped = false
        control.begin()
        progress = 0
        currentlyScanningApp = ""
        selectedLanguages.removeAll()
        excludedApps.removeAll()
        lastRemoval = nil
        notStartedCount = 0
        removedFilesLog = ""
        removalFailures = []

        let excludedIdentifiers = Exclusions.shared.appIdentifiers
        DispatchQueue.global(qos: .userInitiated).async {
            let excludedNames = defaultMacOSApps()
            let appPaths = self.applicationDiscovery
                .discoverApplicationPaths(in: ApplicationDiscovery.defaultRoots())
                .filter {
                    !excludedNames.contains(URL(fileURLWithPath: $0).lastPathComponent)
                        && !Exclusions.isExcluded(applicationAt: $0, in: excludedIdentifiers)
                }
            let totalCount = appPaths.count
            var scannedApps: [AppLanguage] = []
            let queue = OperationQueue()
            queue.qualityOfService = .userInitiated
            queue.maxConcurrentOperationCount = max(
                1,
                min(4, ProcessInfo.processInfo.activeProcessorCount)
            )
            let lock = NSLock()
            var completedCount = 0

            for appPath in appPaths {
                queue.addOperation {
                    // Pausing waits here; canceling skips the apps not yet
                    // scanned and keeps the results so far.
                    guard self.control.checkpoint() else { return }
                    let appName = URL(fileURLWithPath: appPath).lastPathComponent
                    let app = self.scanApp(appPath)

                    lock.lock()
                    if let app {
                        scannedApps.append(app)
                    }
                    completedCount += 1
                    let completed = completedCount
                    lock.unlock()

                    DispatchQueue.main.async {
                        self.currentlyScanningApp = appName
                        self.progress = totalCount == 0
                            ? 1
                            : Double(completed) / Double(totalCount)
                    }
                }
            }

            queue.waitUntilAllOperationsAreFinished()
            scannedApps.sort {
                $0.appName == $1.appName
                    ? $0.appPath < $1.appPath
                    : $0.appName.localizedStandardCompare($1.appName) == .orderedAscending
            }

            DispatchQueue.main.async {
                self.apps = scannedApps
                self.scanWasStopped = self.control.isCanceled
                self.control.finish()
                self.isScanning = false
                self.progress = 1
                self.currentlyScanningApp = ""
            }
        }
    }

    private func scanApp(_ appPath: String, measures: Bool = true) -> AppLanguage? {
        // First, so an update in the middle of this shows.
        let revision = AppRevision(path: appPath)
        let folders = languageDiscovery.languageResources(inApplication: appPath)
        guard !folders.isEmpty else { return nil }

        let preferredLanguageCodes = LanguageProtection.preferredLanguageCodes()
        let kept = LanguageProtection.protectedFolders(
            folders.values.flatMap { $0 }, inApplication: appPath, preferredLanguageCodes: preferredLanguageCodes
        )
        let protectedLanguages = LanguageProtection.protectedLanguages(
            folders.keys.map(LanguageProtection.languageKey),
            developmentLanguageCode: LanguageProtection.developmentLanguageCode(inApplication: appPath),
            preferredLanguageCodes: preferredLanguageCodes
        )
        var languagePaths: [String: [String]] = [:]
        var folderSizes: [String: UInt64] = [:]
        var identities: [String: FileSystemIdentity] = [:]
        for (folderName, paths) in folders {
            let key = LanguageProtection.languageKey(folderName)
            // Folders only a part of the app needs aren't offered. A
            // language the whole app needs is still listed as kept.
            let isKept = isUserLanguage(key) || protectedLanguages.contains(key)
            let paths = isKept ? paths : paths.filter { !kept.contains($0) }
            guard !paths.isEmpty else { continue }
            languagePaths[key, default: []].append(contentsOf: paths)
            for path in paths {
                identities[path] = FileSystemUtilities.identity(atPath: path, requireDirectory: true)
                if measures { folderSizes[path] = allocatedSize(ofDirectory: path) }
            }
        }

        return AppLanguage(
            appName: URL(fileURLWithPath: appPath).lastPathComponent,
            appPath: appPath,
            languagePaths: languagePaths.mapValues { $0.sorted() },
            folderSizes: folderSizes,
            protectedLanguages: protectedLanguages,
            revision: revision,
            folderIdentities: identities
        )
    }

    /// Disk space a folder occupies, which is what removing it frees.
    private func allocatedSize(ofDirectory path: String) -> UInt64 {
        let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .isRegularFileKey]
        guard let enumerator = fileManager.enumerator(
            at: URL(fileURLWithPath: path, isDirectory: true),
            includingPropertiesForKeys: Array(keys),
            options: []
        ) else {
            return 0
        }
        var total: UInt64 = 0
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true
            else {
                continue
            }
            total += UInt64(values.totalFileAllocatedSize ?? 0)
        }
        return total
    }

    // MARK: - Removal

    private var isBusy: Bool { isScanning || isRemoving || isQuittingApps }

    func removeSelected() { remove(selectedRemovals()) }

    /// Removes exactly this, whatever is selected by the time it starts.
    private func remove(_ removals: [Removal]) {
        guard !removals.isEmpty, !isBusy else { return }

        // Apps under /Applications go through Archify Helper. If it still
        // needs setting up, show how and resume this removal afterwards.
        let needsPrivilegedHelper = removals.contains {
            applicationDiscovery.isWithinRoot($0.appPath, rootPath: "/Applications")
        }
        if needsPrivilegedHelper,
           !HelperAccess.shared.ensureReady(retry: { [weak self] in self?.remove(removals) }) {
            return
        }

        isRemoving = true
        progress = 0
        removedFilesLog = ""
        removalFailures = []
        lastRemoval = nil
        notStartedCount = 0
        control.begin()
        removeNext(removals, index: 0, removedFiles: [], freedBytes: 0)
    }

    private func selectedRemovals() -> [Removal] {
        apps.filter { !excludedApps.contains($0.id) }
            .compactMap { app in
                let folders = app.languages
                    .filter { selectedLanguages.contains($0) && !isProtected($0, in: app) }
                    .flatMap { language in
                        // Only what the list and the question count.
                        (app.languagePaths[language] ?? []).map {
                            Removal.Folder(language: language, identity: app.folderIdentities[$0], path: $0, size: app.folderSizes[$0] ?? 0)
                        }.filter { $0.size > 0 }
                    }
                return folders.isEmpty ? nil : Removal(
                    appID: app.id, appPath: app.appPath, revision: app.revision, folders: folders.sorted { $0.path < $1.path }
                )
            }
            .sorted { $0.appPath < $1.appPath }
    }

    /// Why the app has to stay as it is, or nil. Looks up again what it
    /// needs, as it may have been updated, or excluded in Settings, since.
    private func refusal(for removal: Removal, excluded: Set<String>) -> String? {
        if Exclusions.isExcluded(applicationAt: removal.appPath, in: excluded) { return "You left this app out in Settings." }
        guard let revision = removal.revision, let app = scanApp(removal.appPath, measures: false), app.revision == revision else {
            return SecureDirectoryRemover.appChangedMessage
        }
        let removable = Set(app.languagePaths.filter { !isProtected($0.key, in: app) }.values.joined())
        return removal.folders.allSatisfy {
            $0.identity != nil && app.folderIdentities[$0.path] == $0.identity && removable.contains($0.path)
        } ? nil : SecureDirectoryRemover.appChangedMessage
    }

    private func removeNext(
        _ removals: [Removal],
        index: Int,
        removedFiles: [String],
        freedBytes: UInt64
    ) {
        guard index < removals.count else {
            finishRemoval(removals, removedFiles: removedFiles, freedBytes: freedBytes)
            return
        }

        // Pause holds the removal here; Cancel ends it before this app. The
        // app in progress always finishes.
        control.proceed({
            self.removeFolders(
                at: index,
                of: removals,
                removedFiles: removedFiles,
                freedBytes: freedBytes
            )
        }, orStop: {
            let left = removals[index...].reduce(0) { $0 + $1.folders.count }
            self.notStartedCount = left
            self.removedFilesLog += "Canceled. \(left) \(left == 1 ? "folder was" : "folders were") left unchanged.\n"
            self.finishRemoval(removals, removedFiles: removedFiles, freedBytes: freedBytes)
        })
    }

    private func removeFolders(
        at index: Int,
        of removals: [Removal],
        removedFiles: [String],
        freedBytes: UInt64
    ) {
        let removal = removals[index]
        currentlyRemovingFile = URL(fileURLWithPath: removal.appPath).deletingPathExtension().lastPathComponent
        let excluded = Exclusions.shared.appIdentifiers

        DispatchQueue.global(qos: .userInitiated).async {
            let finish = { (success: Bool, errorString: String?) in
                DispatchQueue.main.async {
                    var removedFiles = removedFiles
                    var freedBytes = freedBytes
                    if success {
                        removal.folders.forEach { self.applySuccessfulRemoval($0, from: removal) }
                        removedFiles += removal.folders.map(\.path)
                        freedBytes += removal.size
                    } else {
                        let reason = errorString ?? "unknown error"
                        self.removalFailures.append((removal.appPath, reason))
                        self.removedFilesLog += "Failed: \(removal.appPath): \(reason)\n"
                    }

                    // Canceling the administrator prompt cancels the removal
                    // rather than asking again for every remaining app.
                    if errorString == HelperToolManager.authorizationCanceledMessage {
                        self.control.cancel()
                    }
                    self.progress = Double(index + 1) / Double(removals.count)
                    self.removeNext(removals, index: index + 1, removedFiles: removedFiles, freedBytes: freedBytes)
                }
            }
            if let reason = self.refusal(for: removal, excluded: excluded) { return finish(false, reason) }
            // An app may have been opened since the removal started; never
            // change an app while it runs.
            guard !RunningApplications.isRunning(removal.appPath) else {
                return finish(false, RunningApplications.skippedWhileRunningMessage)
            }
            self.removeResources(removal, completion: finish)
        }
    }

    private func removeResources(_ removal: Removal, completion: @escaping (Bool, String?) -> Void) {
        let paths = removal.folders.map(\.path)
        let identities = removal.folders.compactMap(\.identity)
        guard identities.count == paths.count, let revision = removal.revision else {
            return completion(false, SecureDirectoryRemover.appChangedMessage)
        }
        if applicationDiscovery.isWithinRoot(removal.appPath, rootPath: "/Applications") {
            HelperToolManager.shared.interactWithHelperTool(
                command: .removeLanguageResources(paths: paths, application: removal.appPath, revision: revision.includingLanguages(identities)),
                completion: completion
            )
            return
        }

        let userApplicationsRoot = fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications", isDirectory: true)
            .path
        let validator = HelperPathValidator(allowedDirectories: [userApplicationsRoot])
        let targets = paths.compactMap(validator.languageResourceTarget)
        guard applicationDiscovery.isWithinRoot(removal.appPath, rootPath: userApplicationsRoot),
              targets.count == paths.count,
              paths.allSatisfy({ languageDiscovery.validatedLanguageResourcePath($0, inApplication: removal.appPath) != nil })
        else {
            completion(false, "Language resource is outside a supported application bundle.")
            return
        }
        guard targets.map(\.identity) == identities else {
            return completion(false, SecureDirectoryRemover.appChangedMessage)
        }
        let folder = (removal.appPath as NSString).deletingLastPathComponent
        let error = SecureDirectoryRemover(staging: URL(fileURLWithPath: folder, isDirectory: true), registry: .shared)
            .remove(targets, fromApplication: removal.appPath) { AppRevision(path: removal.appPath) == revision }
        completion(error == nil, error)
    }

    private func applySuccessfulRemoval(_ item: Removal.Folder, from removal: Removal) {
        guard let appIndex = apps.firstIndex(where: { $0.id == removal.appID }) else {
            return
        }
        apps[appIndex].languagePaths[item.language]?.removeAll { $0 == item.path }
        apps[appIndex].folderSizes.removeValue(forKey: item.path)
        if apps[appIndex].languagePaths[item.language]?.isEmpty == true {
            apps[appIndex].languagePaths.removeValue(forKey: item.language)
        }
        if apps[appIndex].languagePaths.isEmpty {
            apps.remove(at: appIndex)
        }
    }

    private func finishRemoval(_ removals: [Removal], removedFiles: [String], freedBytes: UInt64) {
        // Keep the selection only for languages that are still listed, so
        // retrying removes exactly what failed.
        selectedLanguages.formIntersection(languageSummaries.map(\.key))
        isRemoving = false
        control.finish()
        progress = 1
        currentlyRemovingFile = ""
        lastRemoval = (removedFiles.count, freedBytes)
        SpaceSaved.shared.record(freedBytes, as: .languages)
        if !removedFiles.isEmpty {
            let successfulLog = removedFiles.joined(separator: "\n")
            removedFilesLog = removedFilesLog.isEmpty
                ? successfulLog
                : successfulLog + "\n" + removedFilesLog
        }

        if removalFailures.contains(where: {
            HelperToolManager.isProtectedAppRefusal($0.reason)
        }) {
            let refused = Set(removalFailures.filter { HelperToolManager.isProtectedAppRefusal($0.reason) }.map(\.path))
            HelperAccess.shared.present(.fullDiskAccessNeeded) { [weak self] in
                self?.remove(removals.filter { refused.contains($0.appPath) })
            }
        }
    }
}
