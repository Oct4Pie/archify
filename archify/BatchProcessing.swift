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
    /// Apps that got smaller, but not in every way that was asked for.
    @Published private(set) var partialApps: [(path: String, reason: String)] = []
    @Published var scanningProgress: Double = 0.0
    @Published var processingProgress: Double = 0.0
    @Published var currentApp: String = ""
    /// The app being changed now, and what is being done to it.
    @Published private(set) var work: OptimizeWork?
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
    /// Apps the current run changed, with what is left to do in them.
    private var changedApps: [String: ScannedApp?] = [:]
    
    private let universalApps = UniversalApps()
    private let applicationDiscovery = ApplicationDiscovery()
    private let localApplicationThinner = ApplicationThinner(registry: .shared)
    private let history = OptimizationHistory()
    private var forgetting: AnyCancellable?
    private var scanStartTime: Date?
    private var processStartTime: Date?
    
    init() {
        forgetting = NotificationCenter.default.publisher(for: OptimizationHistory.wasForgotten)
            .sink { [weak self] _ in self?.updatedApps = [] }
    }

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
        (removesOtherArchitectures ? app.thinSize : 0) + compressSavings(of: app)
    }

    /// What compressing its files would save with the current options.
    func compressSavings(of app: ScannedApp) -> UInt64 {
        compressesFiles ? app.compressSavings(thinning: removesOtherArchitectures) : 0
    }

    /// A scan finished, or apps came from Finder, so an empty list means
    /// nothing can be made smaller.
    @Published private(set) var hasScanned = false

    /// Hides the outcome of the latest run.
    func dismissRunOutcome() {
        processedAppSizes = []
        failedApps = []
        partialApps = []
        notStartedApps = []
    }

    var scannedByPath: [String: ScannedApp] {
        Dictionary(scannedApps.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private func isListed(_ app: ScannedApp) -> Bool {
        (removesOtherArchitectures && app.thinSize > 0)
            || compressSavings(of: app) >= UniversalApps.smallestCompressionSavings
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

    /// Apps that aren't there anymore.
    func drop(_ gone: Set<String>) {
        guard !isBusy, scannedApps.contains(where: { gone.contains($0.path) }) else { return }
        scannedApps.removeAll { gone.contains($0.path) }
        updatedApps.removeAll { gone.contains($0.path) }
        refreshList()
    }

    /// Called off the main thread, so it reads the stored options.
    private func worthOptimizingAgain(_ apps: [ScannedApp]) -> [String] {
        let options = Self.savedOptions
        return apps
            .filter { $0.isWorthOptimizingAgain(thinning: options.thinning, compressing: options.compressing) }
            .map(\.path)
    }

    func startCalculatingSizes() {
        guard !isBusy else { return }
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
        guard !isBusy else {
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
            // Another app may have taken the place of one since it was found.
            self.selectedApps.formIntersection(self.updatedApps.map(\.path))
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
        if RunningArchify.isAt(resolved) { return "Archify can't change itself." }
        if Exclusions.isExcluded(applicationAt: path, in: excluded) {
            return "Is excluded in Settings."
        }
        return nil
    }

    /// What a run does, fixed when the person confirms it. Apps that come
    /// from Finder, or a changed selection, don't change it.
    struct Run {
        fileprivate let apps: [ScannedApp]
        let thins: Bool
        let compresses: Bool
        fileprivate let architecture: String
        var paths: [String] { apps.map(\.path) }

        func without(_ paths: Set<String>) -> Run {
            Run(apps: apps.filter { !paths.contains($0.path) }, thins: thins, compresses: compresses, architecture: architecture)
        }
    }

    /// How a run went, for the page that asked for it.
    struct RunResult {
        var saved: UInt64 = 0
        var changed = 0
        var failed = 0
        var partial = 0
        var stopped = false
    }

    /// Nil when there is nothing to do.
    /// - Parameter only: The apps to process instead of those selected now.
    func plannedRun(only: Set<String>? = nil) -> Run? {
        let chosen = only ?? selectedApps
        // An app excluded in Settings since the scan is left alone.
        let excluded = Exclusions.shared.appIdentifiers
        let scanned = scannedByPath
        let apps = appSizes.map(\.0)
            .filter { chosen.contains($0) && !Exclusions.isExcluded(applicationAt: $0, in: excluded) }
            .compactMap { scanned[$0] }
        return apps.isEmpty ? nil : Run(
            apps: apps, thins: removesOtherArchitectures, compresses: compressesFiles, architecture: systemArchitecture()
        )
    }

    func startProcessingSelectedApps() {
        if let run = plannedRun() { start(run) }
    }

    /// `completion` runs once on every path, with how it went, or nil when it
    /// didn't start. A caller that waits for it is never resumed later by
    /// helper setup.
    func start(_ run: Run, completion: ((RunResult?) -> Void)? = nil) {
        guard !isBusy else {
            completion?(nil)
            return
        }

        // Apps under /Applications go through Archify Helper. If it still
        // needs setting up, show how and resume this run afterwards.
        if needsHelper(for: run.paths),
           !HelperAccess.shared.ensureReady(retry: completion == nil ? { [weak self] in self?.start(run) } : nil) {
            completion?(nil)
            return
        }

        isProcessing = true
        processingProgress = 0.0
        logMessages = ""
        processedAppSizes = []
        failedApps = []
        partialApps = []
        notStartedApps = []
        totalSavedSpace = 0
        initialTotalSize = 0
        finalTotalSize = 0
        savedSpaces = [:]
        processStartTime = Date()
        control.begin()

        // System apps under /Applications go through the privileged helper.
        // User-owned apps under ~/Applications use the same thinning engine
        // directly and do not require root privileges.
        processApps(run, index: 0, completion: completion)
    }

    private func processApps(_ run: Run, index: Int, completion: ((RunResult?) -> Void)?) {
        guard index < run.apps.count else {
            finishRun(run, completion: completion)
            return
        }

        // Pause holds the run here; Cancel ends it before this app. The app
        // in progress always finishes, so none is left half-changed.
        control.proceed({
            self.processApp(at: index, of: run, completion: completion)
        }, orStop: {
            self.notStartedApps = run.apps[index...].map(\.path)
            let left = run.apps.count - index
            self.logMessages += "Canceled. \(left) selected \(left == 1 ? "app was" : "apps were") left unchanged.\n"
            self.finishRun(run, completion: completion)
        })
    }

    private func processApp(at index: Int, of run: Run, completion: ((RunResult?) -> Void)?) {
        let app = run.apps[index]
        currentApp = URL(fileURLWithPath: app.path).lastPathComponent
        let sizes = run.apps.map(\.totalSize)

        let finish = { (outcome: Outcome) in
            self.recordResult(app, outcome)
            // Canceling the administrator prompt cancels the run
            // rather than asking again for every remaining app.
            if outcome.error == HelperToolManager.authorizationCanceledMessage {
                self.control.cancel()
            }
            self.work = nil
            self.processingProgress = OptimizeWork.fraction(of: sizes, finished: index + 1)
            self.processApps(run, index: index + 1, completion: completion)
        }

        // Or left out in Settings while the run was paused.
        guard !Exclusions.isExcluded(applicationAt: app.path, in: Exclusions.shared.appIdentifiers) else {
            return finish(Outcome(error: "You left this app out in Settings."))
        }
        // An app may have been opened since the run started; never change
        // an app while it runs.
        guard !RunningApplications.isRunning(app.path) else {
            return finish(Outcome(error: RunningApplications.skippedWhileRunningMessage))
        }
        // The person agreed to what was scanned, not to what replaced it.
        guard let revision = app.revision, AppRevision(path: app.path) == revision else {
            return finish(Outcome(error: ApplicationThinner.changedSinceScanMessage))
        }

        let thinning = run.thins && app.thinSize > 0
        work = OptimizeWork(
            app: URL(fileURLWithPath: app.path).deletingPathExtension().lastPathComponent,
            number: index + 1, count: run.apps.count, step: thinning ? .removingCode : .compressing, started: Date()
        )
        optimize(
            app.path, thinning: thinning, compressing: run.compresses,
            targetArchitecture: run.architecture, revision: revision.text,
            willCompress: {
                DispatchQueue.main.async {
                    self.work?.step = .compressing
                    if thinning {
                        self.processingProgress = OptimizeWork.fraction(of: sizes, finished: index, halfway: true)
                    }
                }
            }
        ) { outcome in
            DispatchQueue.main.async { finish(outcome) }
        }
    }

    private struct Outcome {
        /// Space on disk right before the change, not when it was scanned:
        /// the app may have updated in between.
        var sizeBefore: UInt64 = 0
        /// Space on disk after thinning, or nil if it didn't run or failed.
        var sizeAfterThinning: UInt64?
        /// Space on disk after compressing, or nil if it didn't run or failed.
        var sizeAfterCompressing: UInt64?
        /// Why one of the two didn't happen while the other did.
        var note: String?
        /// Compressing failed after code was removed, so it is worth
        /// another try.
        var isUnfinished = false
        var error: String?

        var changedApp: Bool {
            sizeAfterThinning != nil || sizeAfterCompressing != nil
        }
    }

    /// Thins, then compresses, each as its own all-or-nothing transaction,
    /// measuring the app before and after each. Compressing is skipped if
    /// thinning failed. Calls `willCompress` and `completion` on a background
    /// queue.
    private func optimize(
        _ app: String,
        thinning: Bool,
        compressing: Bool,
        targetArchitecture: String,
        revision: String,
        willCompress: @escaping () -> Void,
        completion: @escaping (Outcome) -> Void
    ) {
        var outcome = Outcome()
        // Large bundles take a while to walk, so off the main thread.
        let onQueue = { (work: @escaping () -> Void) in
            DispatchQueue.global(qos: .userInitiated).async(execute: work)
        }
        let compressStep = {
            guard compressing else {
                completion(outcome)
                return
            }
            willCompress()
            self.compressApplication(app, revision: revision) { success, error in
                onQueue {
                    if success {
                        outcome.sizeAfterCompressing = self.universalApps.calculateDirectorySize(path: app)
                    } else if outcome.changedApp {
                        outcome.note = "Code for other Macs was removed, but the files weren't compressed. \(error ?? "")"
                        outcome.error = error
                        outcome.isUnfinished = true
                    } else {
                        outcome.error = error ?? "Unknown error"
                    }
                    completion(outcome)
                }
            }
        }
        onQueue {
            outcome.sizeBefore = self.universalApps.calculateDirectorySize(path: app)
            guard thinning else {
                compressStep()
                return
            }
            // Compressing is a step of its own, so each one's savings count
            // as what they are.
            self.thinApplication(app, targetArchitecture: targetArchitecture, compress: false, revision: revision) { success, error in
                onQueue {
                    guard success else {
                        // The app is unchanged, and compressing keeps every
                        // file's contents, so it can still be compressed.
                        if ApplicationThinner.allowsCompressingAnyway(error), compressing {
                            outcome.note = "Compressed, but its code for other Macs was kept. \(error ?? "")"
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
    }

    private func finishRun(_ run: Run, completion: ((RunResult?) -> Void)?) {
        listChangedApps()
        isProcessing = false
        processStartTime = nil
        currentApp = ""
        work = nil
        control.finish()
        offerFullDiskAccessRetryIfNeeded(run)
        completion?(RunResult(
            saved: totalSavedSpace, changed: savedSpaces.values.filter { $0 > 0 }.count,
            failed: failedApps.count, partial: partialApps.count, stopped: !notStartedApps.isEmpty
        ))
    }

    // MARK: - Open apps

    /// Asks the open apps to quit, then starts the run. Apps that
    /// stay open (for example with unsaved work) are skipped, not changed.
    func quitAppsThenProcess(_ run: Run, quitting runningApps: [NSRunningApplication]) {
        guard !isBusy else { return }
        isQuittingApps = true
        RunningApplications.quit(runningApps) { [weak self] in
            self?.isQuittingApps = false
            self?.start(run)
        }
    }

    func processSkippingOpenApps(_ run: Run) {
        let open = RunningApplications.runningAppPaths(in: run.paths)
        selectedApps.subtract(open)
        let rest = run.without(open)
        if !rest.paths.isEmpty { start(rest) }
    }

    private func recordResult(_ scanned: ScannedApp, _ outcome: Outcome) {
        let app = scanned.path
        guard outcome.changedApp else {
            let reason = outcome.error ?? "Unknown error"
            failedApps.append((app, reason))
            logMessages += "Failed to process \(app): \(reason)\n"
            return
        }

        let afterThinning = outcome.sizeAfterThinning ?? outcome.sizeBefore
        let finalSize = outcome.sizeAfterCompressing ?? afterThinning
        let saved = StorageUtilities.savedSpace(originalSize: outcome.sizeBefore, newSize: finalSize)
        let thinned = min(StorageUtilities.savedSpace(originalSize: outcome.sizeBefore, newSize: afterThinning), saved)

        var notes = [outcome.note].compactMap { $0 }
        if saved == 0 {
            notes.append(finalSize > outcome.sizeBefore
                ? "It uses \((finalSize - outcome.sizeBefore).humanReadableSize()) more than before, because something else in it grew."
                : "It was as small as Archify can make it already.")
        } else {
            processedAppSizes.append((app, outcome.sizeBefore, saved))
            savedSpaces[app] = saved
            totalSavedSpace += saved
            initialTotalSize += outcome.sizeBefore
            finalTotalSize += finalSize
            SpaceSaved.shared.record(thinned, as: .optimizedApps)
            SpaceSaved.shared.record(saved - thinned, as: .compressedApps)
            logMessages += "Processed \(app). Saved \(saved.humanReadableSize()) (estimated \(savings(of: scanned).humanReadableSize()))\n"
        }
        if !notes.isEmpty {
            partialApps.append((app, notes.joined(separator: " ")))
            logMessages += notes.joined(separator: "\n") + "\n"
        }

        // An unfinished app stays on the list for what is left to do.
        changedApps[app] = .some(outcome.isUnfinished ? ScannedApp(
            path: app, totalSize: finalSize, thinSize: 0, compressSize: scanned.compressSavings(thinning: outcome.sizeAfterThinning != nil), revision: scanned.revision
        ) : nil)
        history.record(app)
    }

    /// Takes what a run changed off the list. That happens once, at its end,
    /// so the list holds still for whoever is reading it.
    private func listChangedApps() {
        scannedApps = scannedApps.compactMap { app in
            if let now = changedApps[app.path] { return now }
            return app
        }
        updatedApps.removeAll { changedApps[$0.path] != nil }
        changedApps = [:]
        refreshList()
    }

    /// If macOS app protection refused any app, explain how to allow it and
    /// offer to retry just those apps.
    private func offerFullDiskAccessRetryIfNeeded(_ run: Run) {
        let refused = Set(failedApps.filter { HelperToolManager.isProtectedAppRefusal($0.reason) }.map(\.path))
        let apps = run.apps.filter { refused.contains($0.path) }
        guard !apps.isEmpty else { return }
        let retry = Run(apps: apps, thins: run.thins, compresses: run.compresses, architecture: run.architecture)
        HelperAccess.shared.present(.fullDiskAccessNeeded) { [weak self] in self?.start(retry) }
    }

    private func thinApplication(
        _ app: String,
        targetArchitecture: String,
        compress: Bool,
        revision: String,
        completion: @escaping (Bool, String?) -> Void
    ) {
        if isSystemApplication(app) {
            HelperToolManager.shared.interactWithHelperTool(
                command: .thinApplication(
                    path: app,
                    targetArchitecture: targetArchitecture,
                    compress: compress,
                    parallelFiles: OptimizeSpeed.parallelFiles,
                    revision: revision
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
            compress: compress,
            parallelFiles: OptimizeSpeed.parallelFiles,
            revision: revision,
            completion: completion
        )
    }

    private func compressApplication(
        _ app: String,
        revision: String,
        completion: @escaping (Bool, String?) -> Void
    ) {
        if isSystemApplication(app) {
            HelperToolManager.shared.interactWithHelperTool(
                command: .compressApplication(path: app, parallelFiles: OptimizeSpeed.parallelFiles, revision: revision),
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
            revision: revision,
            completion: completion
        )
    }

    /// Whether one of the apps needs Archify Helper.
    func needsHelper(for apps: [String]) -> Bool { apps.contains(where: isSystemApplication) }

    private func isSystemApplication(_ path: String) -> Bool {
        applicationDiscovery.isWithinRoot(path, rootPath: "/Applications")
    }
    
    /// Selects or deselects the given apps, such as those a search shows,
    /// and leaves the others as they are.
    func select(_ selected: Bool, apps: [String]) {
        if selected {
            selectedApps.formUnion(apps)
        } else {
            selectedApps.subtract(apps)
        }
    }

    func selectUpdatedApps() {
        selectedApps = Set(updatedApps.map(\.path)).intersection(appSizes.map(\.0))
    }

    /// Leaves the app at `path`, and every copy of it, out of this and
    /// future scans.
    func alwaysSkip(_ path: String) {
        guard !isProcessing, Exclusions.shared.exclude(applicationAt: path) else { return }
        let excluded = Exclusions.shared.appIdentifiers
        let skipped = Set(scannedApps.map(\.path).filter {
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
        return formatter.string(fromByteCount: Int64(clamping: self))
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
        matches(in: appPaths).map(\.app)
    }

    /// The paths in `appPaths` that have something running from them.
    static func runningAppPaths(in appPaths: [String]) -> Set<String> {
        matches(in: appPaths).reduce(into: []) { $0.formUnion($1.paths) }
    }

    private static func matches(in appPaths: [String]) -> [(app: NSRunningApplication, paths: [String])] {
        guard !appPaths.isEmpty else { return [] }
        let roots = Dictionary(grouping: appPaths, by: canonicalPath)
        let ownPID = ProcessInfo.processInfo.processIdentifier
        return NSWorkspace.shared.runningApplications.compactMap { app in
            guard !app.isTerminated, app.processIdentifier != ownPID else { return nil }
            var found: [String] = []
            for url in [app.bundleURL, app.executableURL].compactMap({ $0 }) {
                var path = canonicalPath(url.path)
                while path.count > 1 {
                    found += roots[path] ?? []
                    path = (path as NSString).deletingLastPathComponent
                }
            }
            return found.isEmpty ? nil : (app, found)
        }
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
