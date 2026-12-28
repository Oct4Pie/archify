//
//  BatchProcessing.swift
//  archify
//
//  Created by oct4pie on 6/20/24.
//

import Combine
import Foundation
import AppKit

class BatchProcessing: ObservableObject {
    @Published var appSizes: [(String, UInt64, UInt64)] = []  // (app path, total size, savable size)
    @Published var processedAppSizes: [(String, UInt64, UInt64)] = []  // (app path, total size, savable size)
    @Published var failedApps: [(path: String, reason: String)] = []
    @Published var scanningProgress: Double = 0.0
    @Published var processingProgress: Double = 0.0
    @Published var currentApp: String = ""
    @Published var selectedApps: Set<String> = []
    @Published var isScanning: Bool = false
    @Published var isProcessing: Bool = false
    @Published var totalSavedSpace: UInt64 = 0
    @Published var logMessages: String = ""
    @Published var initialTotalSize: UInt64 = 0
    @Published var finalTotalSize: UInt64 = 0
    @Published var savedSpaces: [String: UInt64] = [:]
    /// Selected apps a canceled run did not start; left unchanged.
    @Published private(set) var notStartedApps: [String] = []
    /// The latest scan was canceled, so results cover only part of the apps.
    @Published private(set) var scanWasStopped = false
    @Published private(set) var isQuittingApps = false
    /// Apps optimized before that have removable code again, usually
    /// because they updated themselves.
    @Published private(set) var updatedApps: [OptimizationHistory.Update] = []
    /// Apps sent from Finder that couldn't be listed, and why.
    @Published private(set) var finderSkips: [(path: String, reason: String)] = []
    /// Remove the code for other Macs from universal apps.
    @Published var removesOtherArchitectures = BatchProcessing.option(BatchProcessing.thinKey) {
        didSet { optionChanged(removesOtherArchitectures, key: Self.thinKey) }
    }
    /// Store apps' files with macOS transparent compression.
    @Published var compressesFiles = BatchProcessing.option(BatchProcessing.compressKey) {
        didSet { optionChanged(compressesFiles, key: Self.compressKey) }
    }
    /// Pause/Resume and Cancel for the scan and for optimization runs.
    let control = RunControl()

    private static let thinKey = "OptimizeRemovesOtherArchitectures"
    private static let compressKey = "OptimizeCompressesFiles"
    /// Every app the latest scan could make smaller, whichever options are
    /// on. `appSizes` lists those the current options apply to.
    private var scannedApps: [ScannedApp] = []
    
    private let universalApps = UniversalApps()
    private let applicationDiscovery = ApplicationDiscovery()
    private let localApplicationThinner = ApplicationThinner(registry: .shared)
    private let history = OptimizationHistory()
    private var scanStartTime: Date?
    private var processStartTime: Date?
    
    private static func option(_ key: String) -> Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? true
    }

    /// The options set in Optimize Apps. Safe to read off the main thread.
    static var savedOptions: (thinning: Bool, compressing: Bool) {
        (option(thinKey), option(compressKey))
    }

    private func optionChanged(_ value: Bool, key: String) {
        UserDefaults.standard.set(value, forKey: key)
        refreshList()
    }

    /// What optimizing the app would save with the current options.
    func savings(of app: ScannedApp) -> UInt64 {
        (removesOtherArchitectures ? app.thinSize : 0) + (compressesFiles ? app.compressSize : 0)
    }

    /// A scan finished, or apps came from Finder, so an empty list means
    /// nothing can be made smaller.
    @Published private(set) var hasScanned = false

    /// Hides the outcome of the latest run.
    func dismissRunOutcome() {
        processedAppSizes = []
        failedApps = []
        notStartedApps = []
    }

    func scanned(_ path: String) -> ScannedApp? {
        scannedApps.first { $0.path == path }
    }

    private func isListed(_ app: ScannedApp) -> Bool {
        (removesOtherArchitectures && app.thinSize > 0)
            || (compressesFiles && app.compressSize >= UniversalApps.smallestCompressionSavings)
    }

    /// Lists the scanned apps the current options would change.
    private func refreshList() {
        appSizes = scannedApps
            .filter(isListed)
            .map { ($0.path, $0.totalSize, savings(of: $0)) }
            .sorted { $0.2 > $1.2 }
        let listed = Set(appSizes.map(\.0))
        selectedApps.formIntersection(listed)
    }

    /// Called off the main thread, so it reads the stored options.
    private func worthOptimizingAgain(_ apps: [ScannedApp]) -> [String] {
        let options = Self.savedOptions
        return apps
            .filter { $0.isWorthOptimizingAgain(thinning: options.thinning, compressing: options.compressing) }
            .map(\.path)
    }

    func startCalculatingSizes() {
        guard !isScanning, !isProcessing, !isQuittingApps else { return }
        isScanning = true
        scanWasStopped = false
        finderSkips = []
        control.begin()
        scannedApps = []
        appSizes = []
        scanningProgress = 0.0
        currentApp = ""
        scanStartTime = Date()
        
        let excluded = Exclusions.shared.appIdentifiers
        DispatchQueue.global(qos: .userInitiated).async {
            let systemArch = self.systemArchitecture()
            self.universalApps.produceSortedAppSizes(
                systemArch: systemArch,
                control: self.control,
                excludedIdentifiers: excluded,
                progressHandler: { app, processed, total in
                    DispatchQueue.main.async {
                        self.currentApp = URL(fileURLWithPath: app).lastPathComponent
                        self.scanningProgress = total == 0
                            ? 1
                            : Double(processed) / Double(total)
                    }
                }
            ) { scanned in
                // Reads each app's Info.plist, so keep it off the main thread.
                let updatedApps = self.history.updates(
                    among: self.worthOptimizingAgain(scanned)
                )
                DispatchQueue.main.async {
                    self.scannedApps = scanned
                    self.refreshList()
                    self.updatedApps = updatedApps
                    self.hasScanned = true
                    self.scanWasStopped = self.control.isCanceled
                    self.control.finish()
                    self.isScanning = false
                    self.scanningProgress = 1
                    self.currentApp = ""
                    self.scanStartTime = nil
                }
            }
        }
    }
    
    /// Lists the apps sent from Finder and selects those that can be
    /// optimized. Nothing changes until the person clicks Optimize.
    /// `completion` runs on the main thread once they are listed.
    func addFromFinder(_ paths: [String], completion: (() -> Void)? = nil) {
        guard !isScanning, !isProcessing, !isQuittingApps else {
            finderSkips = paths.map {
                ($0, "Optimize Apps was busy. Try again when it finishes.")
            }
            return
        }
        isScanning = true
        scanWasStopped = false
        finderSkips = []
        control.begin()
        scanningProgress = 0
        currentApp = ""

        let excluded = Exclusions.shared.appIdentifiers
        let roots = ApplicationDiscovery.defaultRoots().map(\.path)
        let macOSApps = defaultMacOSApps()
        DispatchQueue.global(qos: .userInitiated).async {
            let systemArch = self.systemArchitecture()
            var found: [ScannedApp] = []
            var skips: [(path: String, reason: String)] = []
            for (index, path) in paths.enumerated() {
                guard self.control.checkpoint() else { break }
                DispatchQueue.main.async {
                    self.currentApp = URL(fileURLWithPath: path).lastPathComponent
                    self.scanningProgress = Double(index) / Double(paths.count)
                }
                if let reason = Self.finderSkipReason(
                    path,
                    roots: roots,
                    macOSApps: macOSApps,
                    excluded: excluded,
                    discovery: self.applicationDiscovery
                ) {
                    skips.append((path, reason))
                    continue
                }
                found.append(self.universalApps.scan(path, systemArch: systemArch))
            }
            let updatedApps = self.history.updates(among: self.worthOptimizingAgain(found))
            DispatchQueue.main.async {
                let listed = found.filter(self.isListed)
                skips += found.filter { !self.isListed($0) }.map {
                    ($0.path, "Has nothing to save with the options that are on.")
                }
                let added = Set(found.map(\.path))
                self.scannedApps = self.scannedApps.filter { !added.contains($0.path) } + found
                self.refreshList()
                self.selectedApps = Set(listed.map(\.path))
                self.updatedApps = updatedApps
                self.finderSkips = skips
                self.hasScanned = true
                self.scanWasStopped = self.control.isCanceled
                self.control.finish()
                self.isScanning = false
                self.scanningProgress = 1
                self.currentApp = ""
                completion?()
            }
        }
    }

    /// Lists apps that updated since Archify optimized them and optimizes
    /// them again with the current options. Open apps are left out and stay
    /// listed, so nothing quits without the person choosing it.
    var isBusy: Bool { isScanning || isProcessing || isQuittingApps }

    func optimizeUpdatedApps(_ paths: [String]) {
        guard !isBusy else { return }
        addFromFinder(paths) { [weak self] in
            guard let self, !self.control.isCanceled else { return }
            self.selectedApps.subtract(
                RunningApplications.runningAppPaths(in: Array(self.selectedApps))
            )
            self.startProcessingSelectedApps()
        }
    }

    /// Why an app sent from Finder can't be optimized here, or nil if it
    /// can.
    static func finderSkipReason(
        _ path: String,
        roots: [String],
        macOSApps: Set<String>,
        excluded: Set<String>,
        discovery: ApplicationDiscovery
    ) -> String? {
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        if macOSApps.contains(URL(fileURLWithPath: path).lastPathComponent)
            || resolved.hasPrefix("/System/") {
            return "Comes with macOS."
        }
        guard roots.contains(where: { discovery.isWithinRoot(path, rootPath: $0) }) else {
            return "Isn't in an Applications folder. Use Optimize a Copy to make a smaller copy."
        }
        // Changing an app inside another app breaks the outer app's seal.
        if URL(fileURLWithPath: resolved).deletingLastPathComponent().pathComponents
            .contains(where: { $0.lowercased().hasSuffix(".app") }) {
            return "Is part of another app. Optimize that app instead."
        }
        if Exclusions.isExcluded(applicationAt: path, in: excluded) {
            return "Is excluded in Settings."
        }
        return nil
    }

    func startProcessingSelectedApps(completion: (() -> Void)? = nil) {
        guard !selectedApps.isEmpty, !isProcessing, !isScanning else { return }
        // An app excluded in Settings since the scan is left alone.
        let excluded = Exclusions.shared.appIdentifiers
        let appsToProcess = appSizes.map(\.0).filter {
            selectedApps.contains($0) && !Exclusions.isExcluded(applicationAt: $0, in: excluded)
        }
        guard !appsToProcess.isEmpty else { return }
        let targetArchitecture = systemArchitecture()

        // Apps under /Applications go through Archify Helper. If it still
        // needs setting up, show how and resume this run afterwards.
        if appsToProcess.contains(where: { isSystemApplication($0) }),
           !HelperAccess.shared.ensureReady(retry: { [weak self] in
               self?.startProcessingSelectedApps(completion: completion)
           }) {
            completion?()
            return
        }
        
        isProcessing = true
        processingProgress = 0.0
        logMessages = ""
        processedAppSizes = []
        failedApps = []
        notStartedApps = []
        totalSavedSpace = 0
        initialTotalSize = 0
        finalTotalSize = 0
        savedSpaces = [:]
        processStartTime = Date()
        control.begin()

        // Calculate initial total size and savable size
        for app in appsToProcess {
            if let appInfo = appSizes.first(where: { $0.0 == app }) {
                initialTotalSize += appInfo.1  // Total size
                finalTotalSize += appInfo.1    // Initialize final size as total size
            }
        }
        
        // System apps under /Applications go through the privileged helper.
        // User-owned apps under ~/Applications use the same thinning engine
        // directly and do not require root privileges.
        processApps(
            appsToProcess,
            targetArchitecture: targetArchitecture,
            index: 0,
            completion: completion
        )
    }
    
    private func processApps(
        _ apps: [String],
        targetArchitecture: String,
        index: Int,
        completion: (() -> Void)?
    ) {
        guard index < apps.count else {
            finishRun(completion: completion)
            return
        }

        // Pause holds the run here; Cancel ends it before this app. The app
        // in progress always finishes, so none is left half-changed.
        control.proceed({
            self.processApp(
                at: index,
                of: apps,
                targetArchitecture: targetArchitecture,
                completion: completion
            )
        }, orStop: {
            self.notStartedApps = Array(apps[index...])
            self.logMessages += "Canceled. \(apps.count - index) selected apps were not started and are unchanged.\n"
            self.finishRun(completion: completion)
        })
    }

    private func processApp(
        at index: Int,
        of apps: [String],
        targetArchitecture: String,
        completion: (() -> Void)?
    ) {
        let app = apps[index]
        currentApp = URL(fileURLWithPath: app).lastPathComponent

        let next = {
            self.processingProgress = Double(index + 1) / Double(apps.count)
            self.processApps(
                apps,
                targetArchitecture: targetArchitecture,
                index: index + 1,
                completion: completion
            )
        }

        guard let appInfo = appSizes.first(where: { $0.0 == app }) else {
            next()
            return
        }

        // An app may have been opened since the run started; never change
        // an app while it runs.
        guard !RunningApplications.isRunning(app) else {
            recordResult(
                app: app,
                outcome: Outcome(error: RunningApplications.skippedWhileRunningMessage),
                originalSize: appInfo.1,
                expectedSavableSize: appInfo.2
            )
            next()
            return
        }

        let originalSize = appInfo.1
        let expectedSavableSize = appInfo.2
        let thins = removesOtherArchitectures && (scanned(app)?.thinSize ?? 0) > 0
        let compresses = compressesFiles

        optimize(app, thinning: thins, compressing: compresses, targetArchitecture: targetArchitecture) { outcome in
            DispatchQueue.main.async {
                let errorString = outcome.error
                self.recordResult(
                    app: app,
                    outcome: outcome,
                    originalSize: originalSize,
                    expectedSavableSize: expectedSavableSize
                )
                // Canceling the administrator prompt cancels the run
                // rather than asking again for every remaining app.
                if errorString == HelperToolManager.authorizationCanceledMessage {
                    self.control.cancel()
                }
                next()
            }
        }
    }

    private func logMessages(append line: String) {
        DispatchQueue.main.async { self.logMessages += line + "\n" }
    }

    private struct Outcome {
        /// Space on disk after thinning, or nil if it didn't run or failed.
        var sizeAfterThinning: UInt64?
        /// Space on disk after compressing, or nil if it didn't run or failed.
        var sizeAfterCompressing: UInt64?
        var error: String?

        var changedApp: Bool {
            sizeAfterThinning != nil || sizeAfterCompressing != nil
        }
    }

    /// Thins, then compresses, each as its own all-or-nothing transaction,
    /// measuring the app after each. Compressing is skipped if thinning
    /// failed. Calls `completion` on a background queue.
    private func optimize(
        _ app: String,
        thinning: Bool,
        compressing: Bool,
        targetArchitecture: String,
        completion: @escaping (Outcome) -> Void
    ) {
        var outcome = Outcome()
        let compressStep = {
            guard compressing else {
                completion(outcome)
                return
            }
            self.compressApplication(app) { success, error in
                DispatchQueue.global(qos: .userInitiated).async {
                    if success {
                        // Measure off the main thread; large bundles take a
                        // while to walk.
                        outcome.sizeAfterCompressing = self.universalApps.calculateDirectorySize(path: app)
                    } else {
                        outcome.error = error ?? "Unknown error"
                    }
                    completion(outcome)
                }
            }
        }
        guard thinning else {
            compressStep()
            return
        }
        thinApplication(app, targetArchitecture: targetArchitecture) { success, error in
            DispatchQueue.global(qos: .userInitiated).async {
                guard success else {
                    // The app is unchanged, and compressing keeps every
                    // file's contents, so it can still be compressed.
                    if error == ApplicationThinner.thinningWouldBreakSignatureMessage, compressing {
                        self.logMessages(append: "Kept code for other Macs in \(app): \(error ?? "")")
                        compressStep()
                    } else {
                        outcome.error = error ?? "Unknown error"
                        completion(outcome)
                    }
                    return
                }
                outcome.sizeAfterThinning = self.universalApps.calculateDirectorySize(path: app)
                compressStep()
            }
        }
    }

    private func finishRun(completion: (() -> Void)?) {
        isProcessing = false
        processStartTime = nil
        currentApp = ""
        control.finish()
        offerFullDiskAccessRetryIfNeeded()
        completion?()
    }

    // MARK: - Open apps

    /// Selected apps that are open right now.
    func runningSelectedApps() -> [NSRunningApplication] {
        RunningApplications.running(in: Array(selectedApps))
    }

    /// Asks the open apps to quit, then optimizes the selection. Apps that
    /// stay open (for example with unsaved work) are skipped, not changed.
    func quitAppsThenProcess(_ runningApps: [NSRunningApplication]) {
        guard !isScanning, !isProcessing else { return }
        isQuittingApps = true
        RunningApplications.quit(runningApps) { [weak self] in
            self?.isQuittingApps = false
            self?.startProcessingSelectedApps()
        }
    }

    func processSkippingOpenApps() {
        selectedApps.subtract(
            RunningApplications.runningAppPaths(in: Array(selectedApps))
        )
        startProcessingSelectedApps()
    }

    private func recordResult(
        app: String,
        outcome: Outcome,
        originalSize: UInt64,
        expectedSavableSize: UInt64
    ) {
        guard outcome.changedApp else {
            let reason = outcome.error ?? "Unknown error"
            failedApps.append((app, reason))
            logMessages += "Failed to process \(app): \(reason)\n"
            return
        }

        let afterThinning = outcome.sizeAfterThinning ?? originalSize
        let finalSize = outcome.sizeAfterCompressing ?? afterThinning
        let thinned = StorageUtilities.savedSpace(originalSize: originalSize, newSize: afterThinning)
        let compressed = StorageUtilities.savedSpace(originalSize: afterThinning, newSize: finalSize)
        let actualSavedSpace = thinned + compressed

        processedAppSizes.append((app, originalSize, actualSavedSpace))
        savedSpaces[app] = actualSavedSpace
        totalSavedSpace += actualSavedSpace
        SpaceSaved.shared.record(thinned, as: .optimizedApps)
        SpaceSaved.shared.record(compressed, as: .compressedApps)
        finalTotalSize -= actualSavedSpace
        logMessages += "Processed \(app) successfully. Saved \(actualSavedSpace.humanReadableSize()) (Expected: \(expectedSavableSize.humanReadableSize()))\n"
        if let error = outcome.error {
            // Thinned, but compressing afterwards failed; the app is fine.
            logMessages += "Not compressed: \(error)\n"
        }

        scannedApps.removeAll { $0.path == app }
        appSizes.removeAll { $0.0 == app }
        selectedApps.remove(app)
        history.record(app)
        updatedApps.removeAll { $0.path == app }
    }

    /// If macOS app protection refused any app, explain how to allow it and
    /// offer to retry just those apps.
    private func offerFullDiskAccessRetryIfNeeded() {
        let refusedApps = failedApps
            .filter { HelperToolManager.isProtectedAppRefusal($0.reason) }
            .map(\.path)
        guard !refusedApps.isEmpty else { return }

        HelperAccess.shared.present(.fullDiskAccessNeeded) { [weak self] in
            guard let self else { return }
            self.selectedApps = Set(refusedApps).intersection(
                self.appSizes.map(\.0)
            )
            self.startProcessingSelectedApps()
        }
    }

    private func thinApplication(
        _ app: String,
        targetArchitecture: String,
        completion: @escaping (Bool, String?) -> Void
    ) {
        if isSystemApplication(app) {
            HelperToolManager.shared.interactWithHelperTool(
                command: .thinApplication(
                    path: app,
                    targetArchitecture: targetArchitecture,
                    parallelFiles: OptimizeSpeed.parallelFiles
                ),
                completion: completion
            )
            return
        }

        let userApplicationsRoot = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications", isDirectory: true)
            .path
        guard applicationDiscovery.isWithinRoot(app, rootPath: userApplicationsRoot) else {
            completion(false, "Application is outside Archify's supported application folders.")
            return
        }

        localApplicationThinner.thinApplication(
            atPath: app,
            targetArchitecture: targetArchitecture,
            parallelFiles: OptimizeSpeed.parallelFiles,
            completion: completion
        )
    }

    private func compressApplication(
        _ app: String,
        completion: @escaping (Bool, String?) -> Void
    ) {
        if isSystemApplication(app) {
            HelperToolManager.shared.interactWithHelperTool(
                command: .compressApplication(path: app, parallelFiles: OptimizeSpeed.parallelFiles),
                completion: completion
            )
            return
        }

        let userApplicationsRoot = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications", isDirectory: true)
            .path
        guard applicationDiscovery.isWithinRoot(app, rootPath: userApplicationsRoot) else {
            completion(false, "Application is outside Archify's supported application folders.")
            return
        }

        localApplicationThinner.compressApplication(
            atPath: app,
            parallelFiles: OptimizeSpeed.parallelFiles,
            completion: completion
        )
    }

    private func isSystemApplication(_ path: String) -> Bool {
        applicationDiscovery.isWithinRoot(path, rootPath: "/Applications")
    }
    
    func selectAllApps() {
        selectedApps = Set(appSizes.map { $0.0 })
    }
    
    func deselectAllApps() {
        selectedApps.removeAll()
    }

    func selectUpdatedApps() {
        selectedApps = Set(updatedApps.map(\.path)).intersection(appSizes.map(\.0))
    }

    /// Leaves the app at `path`, and every copy of it, out of this and
    /// future scans.
    func alwaysSkip(_ path: String) {
        guard !isProcessing, Exclusions.shared.exclude(applicationAt: path) else { return }
        let excluded = Exclusions.shared.appIdentifiers
        let skipped = Set(appSizes.map(\.0).filter {
            Exclusions.isExcluded(applicationAt: $0, in: excluded)
        })
        scannedApps.removeAll { skipped.contains($0.path) }
        appSizes.removeAll { skipped.contains($0.0) }
        selectedApps.subtract(skipped)
        updatedApps.removeAll { skipped.contains($0.path) }
    }
    
    private func systemArchitecture() -> String {
        ProcessInfo.processInfo.machineArchitecture
    }
}

extension UInt64 {
    func humanReadableSize() -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: Int64(self))
    }
}

/// Finds apps that are open. Changing an app while it runs can make it
/// misbehave until it is reopened, so Archify offers to quit it first and
/// never changes an app that is still running.
/// How many of the Mac's cores optimizing may use, chosen by the person.
/// Read when each app starts, so a change applies from the next app.
enum OptimizeSpeed {
    static let key = "OptimizeParallelFiles"

    static var range: ClosedRange<Int> { 1...ApplicationThinner.maximumParallelFiles }

    static var parallelFiles: Int {
        guard let stored = UserDefaults.standard.object(forKey: key) as? Int else {
            return ApplicationThinner.defaultParallelFiles
        }
        return min(max(stored, range.lowerBound), range.upperBound)
    }
}

enum RunningApplications {
    /// Running apps whose bundle is, or is inside, one of `appPaths`.
    static func running(in appPaths: [String]) -> [NSRunningApplication] {
        let roots = appPaths.map(canonicalPath)
        let ownPID = ProcessInfo.processInfo.processIdentifier
        return NSWorkspace.shared.runningApplications.filter { app in
            guard !app.isTerminated, app.processIdentifier != ownPID else {
                return false
            }
            let paths = [app.bundleURL, app.executableURL]
                .compactMap { $0 }
                .map { canonicalPath($0.path) }
            return paths.contains { path in
                roots.contains { path == $0 || path.hasPrefix($0 + "/") }
            }
        }
    }

    /// The paths in `appPaths` that have something running from them.
    static func runningAppPaths(in appPaths: [String]) -> Set<String> {
        Set(appPaths.filter { !running(in: [$0]).isEmpty })
    }

    static func isRunning(_ appPath: String) -> Bool {
        !running(in: [appPath]).isEmpty
    }

    /// Names as they appear in /Applications, so two copies of one app
    /// (both called "Keka" in the Dock, say) can be told apart.
    static func names(of apps: [NSRunningApplication]) -> [String] {
        var seen = Set<String>()
        return apps
            .compactMap { $0.bundleURL?.deletingPathExtension().lastPathComponent ?? $0.localizedName }
            .filter { seen.insert($0).inserted }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// Asks each app to quit, as the Quit menu item would; never forces it,
    /// so apps with unsaved work can still ask the user. Calls `completion`
    /// on the main thread once they have quit or `timeout` has passed.
    static func quit(
        _ apps: [NSRunningApplication],
        timeout: TimeInterval = 20,
        completion: @escaping () -> Void
    ) {
        apps.forEach { $0.terminate() }
        DispatchQueue.global(qos: .userInitiated).async {
            let deadline = Date().addingTimeInterval(timeout)
            while apps.contains(where: { !$0.isTerminated }), Date() < deadline {
                Thread.sleep(forTimeInterval: 0.2)
            }
            DispatchQueue.main.async(execute: completion)
        }
    }

    static let skippedWhileRunningMessage =
        "Skipped because the app is open. Quit it and try again."

    private static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardized.resolvingSymlinksInPath().path
    }
}
