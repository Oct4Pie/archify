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
            // Those sent while Archify was busy still wait.
            let waiting = self.pendingApps ?? []
            self.pendingApps = waiting + apps.filter { !waiting.contains($0) }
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

extension Notification.Name {
    static let archifyUndoRecovered = Notification.Name("ArchifyUndoRecovered")
}

final class ArchifyAppDelegate: NSObject, NSApplicationDelegate {
    /// One disk after another.
    private let recovery = DispatchQueue(label: "archify.recovery", qos: .utility)

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.servicesProvider = FinderService.shared
        NSUpdateDynamicServices()
        HelperToolManager.shared.startHelperIfNeededAtLaunch()
        // Puts back changes and removes copies a crash cut short. The list
        // is read now, before anything new can start.
        let unfinished = TransactionRegistry.shared.paths
        recover(unfinished)
        // Some of it may be on a disk that is connected later.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { [weak self] _ in
            self?.recover(unfinished)
        }
    }

    private func recover(_ unfinished: [String]) {
        recovery.async {
            FileSwap.recover()
            UndoStore().recoverMoves()
            NotificationCenter.default.post(name: .archifyUndoRecovered, object: nil)
            let left = Set(TransactionRegistry.shared.paths)
            let paths = unfinished.filter(left.contains)
            guard !paths.isEmpty else { return }
            ApplicationThinner.recoverRegisteredWork(paths, in: .shared)
            InterruptedChanges.shared.refresh()
        }
    }
}

/// Apps with a change that was cut short and couldn't be put back yet.
final class InterruptedChanges: ObservableObject {
    static let shared = InterruptedChanges()
    @Published private(set) var apps: [String] = []
    private var own: [String] = [] { didSet { update() } }
    /// Those Archify Helper was changing.
    private var helpers: [String] = [] { didSet { update() } }

    private func update() { apps = Array(Set(own + helpers)).sorted() }

    func setFromHelper(_ apps: [String]) { DispatchQueue.main.async { self.helpers = apps } }

    /// Call when nothing is changing apps. May be called from any thread.
    func refresh() {
        DispatchQueue.global(qos: .utility).async {
            let apps = TransactionRegistry.shared.paths
                .map { URL(fileURLWithPath: $0, isDirectory: true) }
                .compactMap(InterruptedWork.application)
            DispatchQueue.main.async { self.own = apps }
        }
    }
}
