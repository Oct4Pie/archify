//
//  SizeCalculationView.swift
//  archify
//
//  Created by oct4pie on 6/20/24.
//

import SwiftUI

struct SizeCalculationView: View {
    @Environment(\.colorScheme) private var scheme
    private var savingsColor: Color { scheme == .dark ? .green : Color(hex: 0x006033) }
    @EnvironmentObject var sizeCalculation: SizeCalculation
    let goBack: () -> Void

    var body: some View {
        ArchifyPage(fillsHeight: !sizeCalculation.selectedAppPaths.isEmpty) {
            header

            if sizeCalculation.isCalculating {
                ArchifyProgressCard(
                    title: "Measuring…",
                    detail: sizeCalculation.currentApp,
                    progress: sizeCalculation.progress,
                    control: sizeCalculation.control
                )
            } else if sizeCalculation.wasStopped {
                ArchifyNotice(
                    title: "Measuring canceled",
                    message: "Only the apps measured before you canceled show results.",
                    kind: .info
                )
            }

            if sizeCalculation.selectedAppPaths.isEmpty {
                introCard
            } else {
                if hasResults, !sizeCalculation.isCalculating {
                    totalsCard
                }
                appsCard
            }
        }
        .archifyActionBar(isShown: !sizeCalculation.selectedAppPaths.isEmpty) {
            actionBar
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            ArchifyPageHeader(
                title: "Space Savings",
                subtitle: "Measure how much optimizing would save. Nothing is changed.",
                tone: UtilityType.sizeCalculation.tone
            )

            Button("Back to Optimize Apps", action: goBack)
                .buttonStyle(.bordered)

            if !sizeCalculation.selectedAppPaths.isEmpty {
                Button {
                    selectApps()
                } label: {
                    Label("Add Apps…", systemImage: "plus")
                }
                .buttonStyle(.bordered)
                .disabled(sizeCalculation.isCalculating)
            }
        }
    }

    private var introCard: some View {
        ArchifyCard {
            VStack(spacing: 14) {
                Image(systemName: UtilityType.sizeCalculation.icon)
                    .font(.system(size: 34))
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                HStack(spacing: 4) {
                    Text("Measure what you'd save")
                        .font(.headline)
                    measuringInfo
                }
                Text("Choose apps to see how much removing code for other Macs and compressing their files would save, measured file by file. Optimize Apps shows a quicker estimate.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 480)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    selectApps()
                } label: {
                    Label("Choose Apps…", systemImage: "plus")
                        .padding(.horizontal, 6)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 18)
        }
    }

    private var measuringInfo: some View {
        ArchifyInfoButton(
            title: "How it's measured",
            message: "Archify reads each app's code to find the parts this \(architectureName(sizeCalculation.systemArch)) Mac doesn't use, "
                + "and compresses every file in memory the same way Optimize Apps would. Nothing is written to disk and the apps aren't changed. "
                + "Large apps can take a minute."
        )
    }

    private var totalsCard: some View {
        ArchifyCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 4) {
                    Text(measuredCount == sizeCalculation.selectedAppPaths.count
                         ? "Optimizing would save about"
                         : "Optimizing \(measuredCount) of these \(sizeCalculation.selectedAppPaths.count) apps would save about")
                        .font(.headline)
                    measuringInfo
                }
                HStack(spacing: 24) {
                    ArchifyMetric(
                        title: "Total",
                        value: sizeCalculation.humanReadableSize(totalThin + totalCompress),
                        emphasis: savingsColor
                    )
                    ArchifyMetric(title: "Code for other Macs", value: sizeCalculation.humanReadableSize(totalThin))
                    ArchifyMetric(title: "Compressing", value: sizeCalculation.humanReadableSize(totalCompress))
                }
            }
        }
    }

    private var appsCard: some View {
        let count = sizeCalculation.selectedAppPaths.count
        return ArchifyCard(
            title: count == 1 ? "1 app" : "\(count) apps",
            subtitle: hasResults
                ? "Sorted by what each app would save."
                : "Click Measure to see what each app would save.",
            systemImage: "square.grid.2x2"
        ) {
            let results = self.results
            ArchifyRowList(data: orderedApps(results).map(MeasuredApp.init), fills: true, isFixed: true) { app in
                appRow(app.path, result: results[app.path])
            }
        }
    }

    private func appRow(_ path: String, result: ScannedApp?) -> some View {
        HStack(spacing: 10) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: path))
                .resizable()
                .frame(width: 32, height: 32)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Text(result.map(breakdown) ?? "Not measured yet")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .help(path)

            Spacer(minLength: 8)

            if let result {
                VStack(alignment: .trailing, spacing: 2) {
                    Text(result.thinSize + result.compressSize == 0
                         ? "Nothing"
                         : sizeCalculation.humanReadableSize(result.thinSize + result.compressSize))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(result.thinSize + result.compressSize == 0 ? Color.primary.opacity(0.84) : savingsColor)
                        .monospacedDigit()
                    Text("of \(sizeCalculation.humanReadableSize(result.totalSize))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }

            Button {
                sizeCalculation.remove(path)
            } label: {
                Image(systemName: "xmark.circle.fill")
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.tertiary)
            .disabled(sizeCalculation.isCalculating)
            .help("Remove from the list")
            .accessibilityLabel("Remove \(URL(fileURLWithPath: path).lastPathComponent)")
        }
        .padding(.vertical, 8)
        .contextMenu {
            Button("Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
            }
        }
    }

    private var actionBar: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(hasResults
                     ? "Saves about \(sizeCalculation.humanReadableSize(totalThin + totalCompress))"
                     : "Ready to measure")
                    .font(.headline)
                    .monospacedDigit()
                Text("For this \(architectureName(sizeCalculation.systemArch)) Mac. Nothing is changed.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            Menu {
                Picker("Apps' files measured at once", selection: $sizeCalculation.maxConcurrentProcesses) {
                    ForEach([1, 2, 4, 8].filter { $0 == 1 || $0 <= ProcessInfo.processInfo.activeProcessorCount }, id: \.self) { count in
                        Text("\(count)").tag(count)
                    }
                }
            } label: {
                Image(systemName: "speedometer")
            }
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Files measured at once")
            .accessibilityValue("\(sizeCalculation.maxConcurrentProcesses)")
            .help("How many files are measured at once. More is faster but uses more of your Mac.")
            .disabled(sizeCalculation.isCalculating)

            Button {
                sizeCalculation.calculateUnneededArchSizes()
            } label: {
                Label(hasResults ? "Measure Again" : "Measure", systemImage: "ruler")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
            .disabled(sizeCalculation.isCalculating)
        }
    }

    private var results: [String: ScannedApp] {
        Dictionary(sizeCalculation.results.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private var measuredCount: Int { sizeCalculation.results.count }

    private var hasResults: Bool {
        sizeCalculation.showCalculationResult && !sizeCalculation.results.isEmpty
    }

    /// Measured apps by what they'd save, then the rest by name.
    private func orderedApps(_ results: [String: ScannedApp]) -> [String] {
        sizeCalculation.selectedAppPaths.sorted { lhs, rhs in
            let left = results[lhs].map { $0.thinSize + $0.compressSize }
            let right = results[rhs].map { $0.thinSize + $0.compressSize }
            switch (left, right) {
            case let (left?, right?) where left != right: return left > right
            case (.some, nil): return true
            case (nil, .some): return false
            default:
                return URL(fileURLWithPath: lhs).lastPathComponent
                    .localizedCaseInsensitiveCompare(URL(fileURLWithPath: rhs).lastPathComponent) == .orderedAscending
            }
        }
    }

    private func breakdown(_ app: ScannedApp) -> String {
        guard app.thinSize + app.compressSize > 0 else {
            if app.isIncomplete { return "Some of it couldn't be read" }
            if app.sharesStorage { return "A copy of it shares its storage, so removing code won't free space" }
            return app.needsAllCode
                ? "Part of it needs the code for other Macs"
                : "Nothing to save"
        }
        var parts: [String] = []
        if app.thinSize > 0 {
            parts.append("\(sizeCalculation.humanReadableSize(app.thinSize)) of code for other Macs")
        }
        if app.compressSize > 0 {
            parts.append("\(sizeCalculation.humanReadableSize(app.compressSize)) by compressing")
        }
        if app.sharesStorage { parts.append("a copy shares some of its storage") }
        if app.isIncomplete { parts.append("some of it couldn't be read") }
        return parts.joined(separator: " · ")
    }

    private var totalThin: UInt64 {
        sizeCalculation.results.reduce(0) { $0 + $1.thinSize }
    }

    private var totalCompress: UInt64 {
        sizeCalculation.results.reduce(0) { $0 + $1.compressSize }
    }

    private func architectureName(_ architecture: String) -> String {
        switch architecture {
        case "arm64", "arm64e": return "Apple silicon"
        case "x86_64": return "Intel"
        default: return architecture
        }
    }

    private func selectApps() {
        if let urls = sizeCalculation.openPanel(
            canChooseFiles: true,
            canChooseDirectories: false,
            allowsMultipleSelection: true
        ) {
            let newPaths = urls.map(\.path)
            sizeCalculation.selectedAppPaths = Array(
                Set(sizeCalculation.selectedAppPaths + newPaths)
            ).sorted()
        }
    }
}

private struct MeasuredApp: Identifiable {
    let path: String
    var id: String { path }

    init(_ path: String) {
        self.path = path
    }
}

struct SizeCalculationView_Previews: PreviewProvider {
    static var previews: some View {
        SizeCalculationView {}
            .environmentObject(SizeCalculation())
    }
}
