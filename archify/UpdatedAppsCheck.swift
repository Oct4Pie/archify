//
//  UpdatedAppsCheck.swift
//  archify
//

import Foundation
import SwiftUI

/// When Archify opens, looks at the apps Optimize Apps changed before and
/// counts those that have code for other Macs again, usually because they
/// updated themselves. Only those apps are read, on this Mac; nothing is
/// checked online and nothing runs while Archify is closed.
final class UpdatedAppsCheck: ObservableObject {
    static let shared = UpdatedAppsCheck()
    static let enabledKey = "CheckOptimizedAppsOnLaunch"

    /// Updated apps found when Archify opened.
    @Published private(set) var count = 0
    @Published private(set) var isDismissed = false

    private var hasRun = false

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
    }

    /// Checks once per launch. Called on the main thread.
    func runOnce() {
        guard !hasRun, Self.isEnabled else { return }
        hasRun = true
        let excluded = Exclusions.shared.appIdentifiers
        DispatchQueue.global(qos: .utility).async {
            let universalApps = UniversalApps()
            let systemArch = ProcessInfo.processInfo.machineArchitecture
            let updated = OptimizationHistory().optimizedApps().filter { path in
                !Exclusions.isExcluded(applicationAt: path, in: excluded)
                    && universalApps.analyzeApplication(
                        appPath: path,
                        systemArch: systemArch,
                        progressHandler: nil,
                        maxConcurrentProcesses: 2
                    ).removableSize > 0
            }
            DispatchQueue.main.async {
                self.count = updated.count
            }
        }
    }

    func dismiss() {
        isDismissed = true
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
                    Text("Updates can put back the code for other Macs. Optimize Apps can remove it again.")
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
