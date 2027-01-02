//
//  AppState.swift
//  archify
//
//  Created by oct4pie on 6/12/24.
//

import AppKit
import Combine
import Foundation

class AppState: ObservableObject {
    @Published var inputDir: String = ""
    @Published var outputDir: String = ""
    /// Name for the copy when the app's own name is taken at the
    /// destination ("Keep Both"); nil uses the app's name.
    @Published var outputName: String?
    /// The copy the latest run created, so the screen can show it as the
    /// result rather than as a name conflict.
    @Published var lastCopyPath: String?
    @Published var selectedArch: String = ""
    @Published var useCodesign: Bool = false
    @Published var useLDID: Bool = false
    @Published var ldidPath: String = ""
    @Published var entitlements: Bool = false
    @Published var launchSign: Bool = false
    /// Store the copy's files compressed after thinning and signing.
    @Published var compressCopy = UserDefaults.standard.object(forKey: AppState.compressCopyKey) as? Bool ?? true {
        didSet { UserDefaults.standard.set(compressCopy, forKey: Self.compressCopyKey) }
    }
    private static let compressCopyKey = "OptimizeAppCompressesCopy"
    @Published var logMessages: String = ""
    /// Set once the copy is finished, checked, and in its place.
    @Published private(set) var result: CopyResult?
    /// Why there is no copy.
    @Published private(set) var failure: String?
    /// The app with the copy's name that the person agreed to replace.
    @Published var replaces: ReviewedItem?
    @Published var isProcessing: Bool = false
    
    let architectures = ["arm64", "arm64e", "x86_64"]
    
    private var logBuffer: [String] = []
    private let logQueue = DispatchQueue(label: "com.oct4pie.archify.logs")
    private var logFlushScheduled = false
    
    func appendLog(_ message: String) {
        logQueue.async {
            self.logBuffer.append(message)
            guard !self.logFlushScheduled else { return }
            self.logFlushScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                self.flushLogMessages()
            }
        }
    }
    
    private func flushLogMessages() {
        let messages: [String] = logQueue.sync {
            let messages = self.logBuffer
            self.logBuffer.removeAll()
            self.logFlushScheduled = false
            return messages
        }
        if !messages.isEmpty {
            logMessages += messages.joined(separator: "\n") + "\n"
        }
    }
    
    func findLdid() -> String? {
        if !ldidPath.isEmpty {
            return isCompatibleLdidExecutable(atPath: ldidPath) ? ldidPath : nil
        }

        let pathEnv = ProcessInfo.processInfo.environment["PATH"] ?? ""
        var paths = pathEnv.split(separator: ":").map(String.init)
        for commonPath in ["/opt/homebrew/bin", "/usr/local/bin"] where !paths.contains(commonPath) {
            paths.append(commonPath)
        }

        for path in paths {
            let ldidFullPath = (path as NSString).appendingPathComponent("ldid")
            if isCompatibleLdidExecutable(atPath: ldidFullPath) {
                return ldidFullPath
            }
        }
        return nil
    }

    func isCompatibleLdidExecutable(atPath path: String) -> Bool {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: path),
              fileManager.isExecutableFile(atPath: path)
        else {
            return false
        }

        guard let architectures = MachOInspector.architectures(
            atPath: path
        ) else {
            return false
        }

        return ArchitectureUtilities.executableSupportsHost(
            architectures: architectures,
            hostArchitecture: ProcessInfo.processInfo.machineArchitecture
        )
    }
    
    /// Reads the choices on the main thread, where SwiftUI writes them, so
    /// changing one later doesn't change the run.
    private var options: CopyOptions? {
        var signing = CopyOptions.Signing.preserve
        if useLDID {
            guard let ldid = findLdid() else { return nil }
            signing = .ldid(path: ldid, keepsEntitlements: entitlements)
        } else if useCodesign {
            signing = .adHoc(keepsEntitlements: entitlements)
        }
        return CopyOptions(
            app: inputDir, folder: outputDir, name: outputName, architecture: selectedArch,
            compresses: compressCopy, signing: signing, parallelFiles: OptimizeSpeed.parallelFiles, replaces: replaces
        )
    }

    /// For another app or folder, the last result says nothing.
    func clearResult() {
        guard !isProcessing else { return }
        result = nil
        failure = nil
        logMessages = ""
    }

    func processApp() {
        result = nil
        failure = nil
        logMessages = ""
        guard let options else {
            failure = "Archify couldn't find an LDID program that runs on this Mac."
            return
        }
        let opensOnce = launchSign
        isProcessing = true
        DispatchQueue.global(qos: .userInitiated).async {
            let optimizer = CopyOptimizer(
                measure: { UniversalApps().calculateDirectorySize(path: $0) },
                log: self.appendLog,
                openOnce: opensOnce ? self.openOnce : nil
            )
            let outcome = Result { try optimizer.run(options) }
            DispatchQueue.main.async {
                switch outcome {
                case .success(let result):
                    self.result = result
                    self.lastCopyPath = result.path
                case .failure(let error):
                    self.failure = error.localizedDescription
                    self.appendLog(error.localizedDescription)
                }
                self.replaces = nil
                self.isProcessing = false
            }
        }
    }

    /// Opens the copy for its first launch, and waits for it to quit. Only
    /// ever asks it to, as it may be asking to save something.
    private func openOnce(_ path: String) throws {
        let copy = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        let configuration = NSWorkspace.OpenConfiguration()
        // The original may be open. Without these, macOS could hand back
        // that one instead of opening the copy.
        configuration.createsNewApplicationInstance = true
        configuration.allowsRunningApplicationSubstitution = false
        configuration.addsToRecentItems = false
        let before = Set(NSWorkspace.shared.runningApplications.map(\.processIdentifier))
        let opened = DispatchSemaphore(value: 0)
        var app: NSRunningApplication?
        var problem: String?
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: configuration) {
            app = $0
            problem = $1?.localizedDescription
            opened.signal()
        }
        guard opened.wait(timeout: .now() + 60) == .success else { throw ApplicationCopier.CopyStillOpen() }
        guard let app else {
            throw CopyOptimizer.Failure(message: "The copy couldn't be opened. \(problem ?? "")")
        }
        guard !before.contains(app.processIdentifier),
              app.bundleURL?.resolvingSymlinksInPath().path == copy
        else {
            throw CopyOptimizer.Failure(message: "macOS opened another copy of the app instead, so Archify stopped. Quit the app and try again.")
        }
        // Time for what an app does the first time it opens.
        if !waitForTermination(of: app, timeout: 10) {
            _ = app.terminate()
            guard waitForTermination(of: app, timeout: 60) else { throw ApplicationCopier.CopyStillOpen() }
        }
    }

    private func waitForTermination(of app: NSRunningApplication, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !app.isTerminated, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.1)
        }
        return app.isTerminated
    }
}
