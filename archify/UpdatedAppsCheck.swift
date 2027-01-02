//
//  UpdatedAppsCheck.swift
//  archify
//

import Foundation
import Combine
import SwiftUI

/// When Archify opens, looks at the apps Optimize Apps changed before and
/// counts those that have code for other Macs, or uncompressed files, again,
/// usually because they updated themselves. Only those apps are read, on this Mac; nothing is
/// checked online and nothing runs while Archify is closed.
final class UpdatedAppsCheck: ObservableObject {
    static let shared = UpdatedAppsCheck()
    static let enabledKey = "CheckOptimizedAppsOnLaunch"
    static let optimizesKey = "OptimizeUpdatedAppsOnLaunch"

    /// Updated apps found when Archify opened.
    @Published private(set) var paths: [String] = []
    var count: Int { paths.count }
    @Published private(set) var isDismissed = false

    private var forgetting: AnyCancellable?
    private var hasRun = false
    private var hasTakenPaths = false

    private init() {
        forgetting = NotificationCenter.default.publisher(for: OptimizationHistory.wasForgotten)
            .sink { [weak self] _ in self?.paths = [] }
    }

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
    }

    /// Optimize updated apps again as soon as they are found. Off unless
    /// the person turns it on.
    static var optimizesAutomatically: Bool {
        isEnabled && UserDefaults.standard.bool(forKey: optimizesKey)
    }

    /// Checks once per launch. Called on the main thread.
    func runOnce() {
        guard !hasRun, Self.isEnabled else { return }
        hasRun = true
        let excluded = Exclusions.shared.appIdentifiers
        let options = BatchProcessing.savedOptions
        DispatchQueue.global(qos: .utility).async {
            let universalApps = UniversalApps()
            let systemArch = ProcessInfo.processInfo.machineArchitecture
            let updated = OptimizationHistory().updatedApps().filter { path in
                !Exclusions.isExcluded(applicationAt: path, in: excluded)
                    && universalApps.scan(path, systemArch: systemArch).isWorthOptimizingAgain(
                        thinning: options.thinning,
                        compressing: options.compressing
                    )
            }
            DispatchQueue.main.async {
                // The person may have had them forgotten in the meantime.
                self.paths = OptimizationHistory().isEmpty ? [] : updated
            }
        }
    }

    func dismiss() {
        isDismissed = true
    }

    /// The updated apps, once per launch, for optimizing them again
    /// automatically. A window that opens later gets nothing.
    func takeForAutomaticOptimizing() -> [String]? {
        guard !hasTakenPaths, !paths.isEmpty, Self.optimizesAutomatically else { return nil }
        hasTakenPaths = true
        return paths
    }
}

/// Shown above every page except Optimize Apps, which lists the updated
/// apps itself.
struct UpdatedAppsBanner: View {
    @ObservedObject private var check = UpdatedAppsCheck.shared
    let review: () -> Void

    var body: some View {
        if check.count > 0, !check.isDismissed {
            HStack(spacing: 12) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 1) {
                    Text(check.count == 1
                         ? "1 optimized app has updated"
                         : "\(check.count) optimized apps have updated")
                        .font(.subheadline.weight(.semibold))
                    Text("Updates undo optimizing. Optimize Apps can make them smaller again.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                .layoutPriority(1)
                Spacer(minLength: 8)
                Button("Not Now") { check.dismiss() }
                    .buttonStyle(.borderless)
                Button("Review…") {
                    check.dismiss()
                    review()
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.accentColor.opacity(0.08))
        }
    }
}

/// Files someone saved while Archify was replacing them. Shown above every
/// page until the person has looked at them, also after a restart.
final class KeptVersionsList: ObservableObject {
    static let shared = KeptVersionsList()
    @Published private(set) var versions: [KeptVersion] = []
    private var changes: [AnyCancellable] = []

    private init() {
        changes = [KeptVersions.changed, NSApplication.didBecomeActiveNotification].map { name in
            NotificationCenter.default.publisher(for: name).sink { [weak self] _ in self?.refresh() }
        }
        refresh()
    }

    private func refresh() {
        DispatchQueue.global(qos: .utility).async {
            let versions = KeptVersions().all()
            DispatchQueue.main.async { if self.versions != versions { self.versions = versions } }
        }
    }

    /// Leaves the file where it is.
    func forget(_ version: KeptVersion) { KeptVersions().remove(version) }
}

struct KeptVersionsBanner: View {
    @ObservedObject private var list = KeptVersionsList.shared

    var body: some View {
        if !list.versions.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Label(
                    list.versions.count == 1 ? "1 file has two versions" : "\(list.versions.count) files have two versions",
                    systemImage: "doc.on.doc"
                )
                .font(.subheadline.weight(.semibold))
                Text("They were saved while Archify was replacing them, so it kept both. Compare the two and keep the one you want.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if list.versions.count > 3 {
                    ScrollView { rows }.frame(height: 120)
                } else {
                    rows
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orange.opacity(0.1))
        }
    }

    private var rows: some View {
        VStack(spacing: 6) {
            ForEach(list.versions) { version in
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text((version.original as NSString).lastPathComponent)
                            .font(.subheadline)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text("Other version: " + version.place.abbreviatedPath)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(version.place)
                    }
                    Spacer(minLength: 8)
                    Button("Show Both") {
                        let paths = [version.original, version.place].filter { FileManager.default.fileExists(atPath: $0) }
                        NSWorkspace.shared.activateFileViewerSelecting(paths.map { URL(fileURLWithPath: $0) })
                    }
                    .accessibilityLabel("Show both versions of \((version.original as NSString).lastPathComponent)")
                    Button("Done") { list.forget(version) }
                        .help("Take this off the list. Both files stay where they are.")
                        .accessibilityLabel("Done with \((version.original as NSString).lastPathComponent)")
                }
                .controlSize(.small)
            }
        }
    }
}
