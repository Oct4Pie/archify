//
//  FinderService.swift
//  archify
//

import AppKit

/// The "Optimize with Archify" item in Finder's Services menu. It only
/// brings the chosen apps into Optimize Apps and selects them; nothing
/// changes until the person clicks Optimize there.
final class FinderService: NSObject, ObservableObject {
    static let shared = FinderService()

    /// Apps sent from Finder that no window has picked up yet.
    @Published private(set) var pendingApps: [String]?

    /// Called by macOS through `NSApp.servicesProvider`.
    @objc func optimizeApps(
        _ pasteboard: NSPasteboard,
        userData: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString?>
    ) {
        let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] ?? []
        let apps = urls
            .filter { $0.pathExtension.lowercased() == "app" }
            .map { $0.standardizedFileURL.path }
        guard !apps.isEmpty else {
            error.pointee = "Choose one or more apps in Finder." as NSString
            return
        }

        DispatchQueue.main.async {
            self.pendingApps = apps
            // Opening Archify again brings its window forward, or opens one
            // when macOS started it just for this; the window picks up the
            // apps when it appears.
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            NSWorkspace.shared.openApplication(
                at: Bundle.main.bundleURL,
                configuration: configuration
            )
        }
    }

    /// Hands the pending apps to one window.
    func takePendingApps() -> [String]? {
        defer { pendingApps = nil }
        return pendingApps
    }
}

final class ArchifyAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.servicesProvider = FinderService.shared
        NSUpdateDynamicServices()
        HelperToolManager.shared.startHelperIfNeededAtLaunch()
        // Puts back changes and removes copies a crash cut short. The list
        // is read now, before anything new can start.
        let unfinished = TransactionRegistry.shared.paths
        if !unfinished.isEmpty {
            DispatchQueue.global(qos: .utility).async {
                ApplicationThinner.recoverRegisteredWork(unfinished, in: .shared)
            }
        }
    }
}
