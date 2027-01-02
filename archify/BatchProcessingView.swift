//
//  BatchProcessingView.swift
//  archify
//
//  Created by oct4pie on 6/20/24.
//

import SwiftUI

struct BatchProcessingView: View {
    @ObservedObject private var interrupted = InterruptedChanges.shared
    @EnvironmentObject var batchProcessing: BatchProcessing
    let measureOthers: () -> Void

    @State private var searchText = ""
    @State private var sortOption: BatchSortOption = .savingsDescending
    @State private var showProcessingConfirmation = false
    @State private var showActivity = false
    /// Selected apps that were open when Optimize was clicked.
    @State private var openApps: [NSRunningApplication] = []
    /// What the question on screen is about.
    @State private var asked: BatchProcessing.Run?

    var body: some View {
        let shown = showsList ? filteredAndSortedApps : []
        ArchifyPage(fillsHeight: showsList) {
            header

            optionsCard

            if batchProcessing.isScanning {
                ArchifyProgressCard(
                    title: "Checking your apps…",
                    detail: batchProcessing.currentApp,
                    progress: batchProcessing.scanningProgress,
                    control: batchProcessing.control
                )
            } else {
                if batchProcessing.isQuittingApps {
                    ArchifyProgressCard(
                        title: "Waiting for open apps to quit…",
                        detail: "Apps that stay open, for example to save your work, are skipped and left unchanged."
                    )
                } else if batchProcessing.isProcessing {
                    ArchifyProgressCard(
                        title: "Optimizing…",
                        detail: batchProcessing.work?.title ?? batchProcessing.currentApp,
                        progress: batchProcessing.processingProgress,
                        work: batchProcessing.work,
                        control: batchProcessing.control
                    )
                }

                if hasRunOutcome {
                    resultsCard
                }

                if batchProcessing.scanWasStopped {
                    ArchifyNotice(
                        title: "Scan canceled",
                        message: "Only the apps checked before you canceled are listed. Scan again to check every app.",
                        kind: .info
                    )
                }

                if !batchProcessing.finderSkips.isEmpty {
                    finderSkipsNotice
                }

                if !interrupted.apps.isEmpty, !batchProcessing.isProcessing {
                    let unknown = interrupted.apps.contains(InterruptedWork.unknown)
                    ArchifyNotice(
                        title: unknown ? "Archify couldn't check an interrupted change" : interrupted.apps.count == 1
                            ? "A change to “\((interrupted.apps[0] as NSString).lastPathComponent)” was interrupted"
                            : "Changes to \(interrupted.apps.count) apps were interrupted",
                        message: (unknown
                            ? "Archify couldn't read all its recovery records. Check the apps you were changing before trying again."
                            : "Archify couldn't put back everything it changed. You may need to reinstall these apps.")
                            + interrupted.apps.filter { $0 != InterruptedWork.unknown }.map { "\n" + $0 }.joined(),
                        kind: .warning
                    )
                }

                if !batchProcessing.removesOtherArchitectures && !batchProcessing.compressesFiles {
                    ArchifyCard {
                        ArchifyEmptyState(
                            title: "Both options are off",
                            message: "Turn on at least one option above to see which apps it would make smaller.",
                            systemImage: "slider.horizontal.3"
                        )
                    }
                } else if !batchProcessing.appSizes.isEmpty {
                    appListCard(shown)
                } else if batchProcessing.hasScanned {
                    ArchifyCard {
                        ArchifyEmptyState(
                            title: "Nothing to make smaller",
                            message: "Archify found no savings to show for the apps it checked with these options.",
                            systemImage: "checkmark.circle"
                        )
                    }
                } else {
                    introCard
                }
            }

            if !batchProcessing.logMessages.isEmpty, !batchProcessing.isScanning {
                ArchifyDisclosure(
                    "Technical details",
                    isExpanded: $showActivity
                ) {
                    ArchifyLogView(text: batchProcessing.logMessages)
                        .padding(.top, 8)
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }
        }
        .archifyActionBar(isShown: showsList) {
            optimizeBar(shown)
        }
        .confirmationDialog(
            openApps.isEmpty
                ? "Optimize selected apps?"
                : "Quit open apps before optimizing?",
            isPresented: $showProcessingConfirmation,
            titleVisibility: .visible
        ) {
            if openApps.isEmpty {
                Button(
                    askedPaths.count == 1
                        ? "Optimize 1 App"
                        : "Optimize \(askedPaths.count) Apps",
                    role: .destructive
                ) {
                    if let asked { batchProcessing.start(asked) }
                }
            } else {
                Button("Quit and Optimize", role: .destructive) {
                    if let asked { batchProcessing.quitAppsThenProcess(asked, quitting: openApps) }
                }
                if RunningApplications.runningAppPaths(in: askedPaths).count < askedPaths.count {
                    Button("Skip Open Apps") {
                        if let asked { batchProcessing.processSkippingOpenApps(asked) }
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(processingConfirmationMessage)
        }
    }

    private var showsList: Bool {
        !batchProcessing.isScanning
            && !batchProcessing.appSizes.isEmpty
            && (batchProcessing.removesOtherArchitectures || batchProcessing.compressesFiles)
    }

    private var isBusy: Bool {
        batchProcessing.isScanning || batchProcessing.isProcessing || batchProcessing.isQuittingApps
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            ArchifyPageHeader(
                title: "Optimize Apps",
                subtitle: "Make your apps take less space on this Mac.",
                tone: UtilityType.batchProcessor.tone
            )

            Button("Measure Other Apps…", action: measureOthers)
                .buttonStyle(.bordered)
                .help("See how much apps outside your Applications folders would save")

            if batchProcessing.hasScanned {
                Button {
                    batchProcessing.startCalculatingSizes()
                } label: {
                    Label("Scan Again", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .disabled(isBusy)
            }
        }
    }

    private var introCard: some View {
        ArchifyCard {
            VStack(spacing: 14) {
                ArchifyPyramid(tone: .blue)
                    .frame(width: 96, height: 96)
                Text("Find apps that can be smaller")
                    .font(.headline)
                Text("Archify checks the apps in your Applications folders and shows how much each one can save. Nothing changes until you choose apps and click Optimize.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 460)
                Button {
                    batchProcessing.startCalculatingSizes()
                } label: {
                    Label("Scan Apps", systemImage: "magnifyingglass")
                        .padding(.horizontal, 6)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .disabled(isBusy)

                ExcludedAppsHint()
                    .frame(maxWidth: 460)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 18)
        }
    }

    private var optionsCard: some View {
        ArchifyCard {
            HStack(spacing: 28) {
                ArchifyOptionToggle(
                    title: "Remove code for other Macs",
                    info: "Many apps include code for both Apple silicon and Intel Macs. "
                        + "Archify keeps the code this Mac uses. An app with a helper, library or plug-in for only one kind of Mac keeps all of its code. "
                        + "Leave this off if you open apps with Rosetta, or add Intel-only plug-ins to them yourself. "
                        + "When an app updates itself, the other code comes back, and Archify lets you know so you can optimize it again.",
                    isOn: $batchProcessing.removesOtherArchitectures
                )
                .disabled(isBusy)
                ArchifyOptionToggle(
                    title: "Compress app files",
                    info: "Stores the app's files compressed, the same way macOS stores its own apps. "
                        + "They open just as before and macOS reads them without you noticing. "
                        + "Copies on other drives, in zip files, or in backups are full size. "
                        + "When an app updates itself, its new files aren't compressed, and Archify lets you know so you can optimize it again.",
                    isOn: $batchProcessing.compressesFiles
                )
                .disabled(isBusy)
                Spacer(minLength: 0)
                // Stays adjustable during a run; it applies from the next app.
                ArchifySpeedControl()
            }
        }
    }

    private func appListCard(_ shown: [(String, UInt64, UInt64)]) -> some View {
        let scanned = batchProcessing.scannedByPath
        let biggest = Double(max(batchProcessing.appSizes.map(\.1).max() ?? 1, 1))
        let count = batchProcessing.appSizes.count
        return ArchifyCard(
            title: count == 1 ? "1 app can be smaller" : "\(count) apps can be smaller",
            subtitle: "Up to \(totalPotentialSavings.humanReadableSize()) in total. Select the apps to optimize.",
            systemImage: "checklist"
        ) {
            VStack(spacing: 12) {
                if !batchProcessing.updatedApps.isEmpty {
                    updatedAppsNotice
                }

                HStack(spacing: 8) {
                    ArchifySearchField(
                        placeholder: "Search apps",
                        text: $searchText
                    )

                    Picker("Sort", selection: $sortOption) {
                        ForEach(BatchSortOption.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 190)

                    Button(allSelected(shown) ? "Select None" : "Select All") {
                        let current = filteredAndSortedApps
                        batchProcessing.select(!allSelected(current), apps: current.map(\.0))
                    }
                    .help(searchText.isEmpty ? "" : "Applies to the apps your search shows.")
                    .disabled(shown.isEmpty)
                    .buttonStyle(.bordered)
                    .frame(minWidth: 96)
                }

                if shown.isEmpty {
                    ArchifyEmptyState(
                        title: "No matching apps",
                        message: "Try a different search.",
                        systemImage: "magnifyingglass"
                    )
                } else {
                    AppSizeLegend()
                    ArchifyRowList(data: shown.map(ListedApp.init), fills: true, isFixed: true) { listed in
                        let app = listed.path
                        BatchAppRow(
                            app: app,
                            totalSize: listed.totalSize,
                            savableSize: listed.savableSize,
                            breakdown: breakdown(for: scanned[app]),
                            parts: parts(of: listed, scanned: scanned[app], biggest: biggest),
                            update: batchProcessing.updatedApps.first { $0.path == app },
                            isSelected: batchProcessing.selectedApps.contains(app)
                        ) {
                            if batchProcessing.selectedApps.contains(app) {
                                batchProcessing.selectedApps.remove(app)
                            } else {
                                batchProcessing.selectedApps.insert(app)
                            }
                        }
                        .contextMenu {
                            Button("Show in Finder") {
                                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: app)])
                            }
                            Button("Always Skip This App") {
                                batchProcessing.alwaysSkip(app)
                            }
                            .disabled(batchProcessing.isProcessing)
                        }
                    }
                    .disabled(isBusy)
                }

                ExcludedAppsHint()
            }
        }
    }

    private func parts(of app: ListedApp, scanned: ScannedApp?, biggest: Double) -> [Double] {
        let code = batchProcessing.removesOtherArchitectures ? scanned?.thinSize ?? 0 : 0
        let compressing = app.savableSize - min(code, app.savableSize)
        return [app.totalSize - min(app.savableSize, app.totalSize), min(code, app.savableSize), compressing].map { Double($0) / biggest }
    }

    private func allSelected(_ shown: [(String, UInt64, UInt64)]) -> Bool {
        !shown.isEmpty && shown.allSatisfy { batchProcessing.selectedApps.contains($0.0) }
    }

    private var finderSkipsNotice: some View {
        let skips = batchProcessing.finderSkips
        let lines = skips.prefix(5).map {
            "\(URL(fileURLWithPath: $0.path).deletingPathExtension().lastPathComponent): \($0.reason)"
        }
        let more = skips.count > 5 ? "\n…and \(skips.count - 5) more." : ""
        return ArchifyNotice(
            title: skips.count == 1
                ? "1 app from Finder isn't listed"
                : "\(skips.count) apps from Finder aren't listed",
            message: lines.joined(separator: "\n") + more,
            kind: .info
        )
    }

    private var updatedAppsNotice: some View {
        let count = batchProcessing.updatedApps.count
        return HStack(alignment: .center, spacing: 12) {
            ArchifyNotice(
                title: count == 1
                    ? "1 app updated since you optimized it"
                    : "\(count) apps updated since you optimized them",
                message: "Updates bring back the code for other Macs and uncompressed files. "
                    + "Optimize them again to make them smaller.",
                kind: .info
            )

            Button("Optimize Again…") {
                batchProcessing.selectUpdatedApps()
                askToOptimize()
            }
            .buttonStyle(.borderedProminent)
            .disabled(isBusy)
        }
    }

    private func optimizeBar(_ shown: [(String, UInt64, UInt64)]) -> some View {
        let detail = selectionDetail(shown)
        return HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(selectionTitle)
                    .font(.headline)
                    .monospacedDigit()
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(detail)
            }

            Spacer()

            Button {
                askToOptimize()
            } label: {
                Label(
                    batchProcessing.selectedApps.count < 2
                        ? "Optimize…"
                        : "Optimize \(batchProcessing.selectedApps.count) Apps…",
                    systemImage: "arrow.down.right.and.arrow.up.left"
                )
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
            .disabled(batchProcessing.selectedApps.isEmpty || isBusy)
        }
    }

    /// Every finished run shows an outcome, including runs where every app
    /// failed, so a failure is never hidden in the collapsed activity log.
    private var hasRunOutcome: Bool {
        !batchProcessing.isProcessing
            && (
                !batchProcessing.processedAppSizes.isEmpty
                    || !batchProcessing.failedApps.isEmpty
                    || !batchProcessing.partialApps.isEmpty
                    || !batchProcessing.notStartedApps.isEmpty
            )
    }

    private var resultsTitle: String {
        if !batchProcessing.notStartedApps.isEmpty {
            return "Optimization canceled"
        }
        if savedNothing {
            return "No space saved"
        }
        if batchProcessing.failedApps.isEmpty {
            return "Saved \(batchProcessing.totalSavedSpace.humanReadableSize())"
        }
        if batchProcessing.processedAppSizes.isEmpty {
            return "Optimization didn't complete"
        }
        return "Optimization finished with problems"
    }

    /// Every app was optimized and none got smaller.
    private var savedNothing: Bool {
        batchProcessing.failedApps.isEmpty && batchProcessing.processedAppSizes.isEmpty
    }

    private var resultsSubtitle: String {
        var parts: [String] = []
        if savedNothing, !batchProcessing.partialApps.isEmpty {
            let count = batchProcessing.partialApps.count
            parts.append("\(count) \(count == 1 ? "app" : "apps") didn't get smaller. "
                + "Archify can only estimate what compressing saves.")
        }
        let failed = batchProcessing.failedApps.count
        if failed > 0 {
            parts.append(
                "\(failed) \(failed == 1 ? "app was" : "apps were") not changed. "
                    + "The reasons are below."
            )
        }
        let notStarted = batchProcessing.notStartedApps.count
        if notStarted > 0 {
            parts.append(
                "Canceled before \(notStarted) \(notStarted == 1 ? "app" : "apps"), "
                    + "which \(notStarted == 1 ? "is" : "are") unchanged and still selected."
            )
        }
        let smaller = batchProcessing.processedAppSizes.filter { $0.2 > 0 }.count
        let same = batchProcessing.processedAppSizes.count - smaller
        if smaller > 0 {
            parts.insert(
                "\(smaller) \(smaller == 1 ? "app is" : "apps are") smaller: "
                    + "\(batchProcessing.initialTotalSize.humanReadableSize()) → "
                    + "\(batchProcessing.finalTotalSize.humanReadableSize()).",
                at: 0
            )
        }
        if same > 0 {
            parts.append("\(same) had nothing left to save.")
        }
        return parts.joined(separator: " ")
    }

    private var resultsCard: some View {
        ArchifyCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: resultsIcon.name)
                        .font(.title2)
                        .foregroundStyle(resultsIcon.color)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(resultsTitle)
                            .font(.headline)
                        Text(resultsSubtitle)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 12)
                    Button("Done") {
                        batchProcessing.dismissRunOutcome()
                    }
                    .buttonStyle(.bordered)
                }

                // A few at most, so a long list never pushes the page out
                // of the window; the rest are in the details.
                ForEach(batchProcessing.partialApps.prefix(3), id: \.path) { app in
                    ArchifyNotice(
                        title: (app.path as NSString).lastPathComponent,
                        message: app.reason,
                        kind: savedNothing ? .info : .warning
                    )
                }
                ForEach(batchProcessing.failedApps.prefix(3), id: \.path) { failure in
                    ArchifyNotice(
                        title: (failure.path as NSString).lastPathComponent,
                        message: failure.reason,
                        kind: .destructive
                    )
                }
                if batchProcessing.failedApps.count > 3 {
                    Text("\(batchProcessing.failedApps.count - 3) more couldn't be optimized. Technical details lists every one.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if !batchProcessing.processedAppSizes.isEmpty {
                    ArchifyRowList(
                        data: batchProcessing.processedAppSizes.map(ListedApp.init),
                        maxHeight: 150,
                        rowHeight: 36
                    ) { listed in
                        HStack(spacing: 10) {
                            Image(nsImage: NSWorkspace.shared.icon(forFile: listed.path))
                                .resizable()
                                .frame(width: 22, height: 22)
                                .accessibilityHidden(true)
                            Text(URL(fileURLWithPath: listed.path).deletingPathExtension().lastPathComponent)
                                .font(.subheadline)
                            Spacer()
                            Text("\(listed.savableSize.humanReadableSize()) saved")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.green)
                                .monospacedDigit()
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
    }

    private var resultsIcon: (name: String, color: Color) {
        if !batchProcessing.notStartedApps.isEmpty {
            return ("stop.circle.fill", .secondary)
        }
        if savedNothing {
            return ("equal.circle.fill", .secondary)
        }
        if batchProcessing.failedApps.isEmpty {
            return ("checkmark.circle.fill", .green)
        }
        return ("exclamationmark.triangle.fill", .orange)
    }

    private var filteredAndSortedApps: [(String, UInt64, UInt64)] {
        let filtered = batchProcessing.appSizes.filter {
            searchText.isEmpty
                || ($0.0 as NSString).lastPathComponent
                    .localizedCaseInsensitiveContains(searchText)
        }

        return filtered.sorted { lhs, rhs in
            switch sortOption {
            case .savingsDescending:
                return lhs.2 > rhs.2
            case .savingsAscending:
                return lhs.2 < rhs.2
            case .nameAscending:
                return (lhs.0 as NSString).lastPathComponent
                    .localizedCaseInsensitiveCompare(
                        (rhs.0 as NSString).lastPathComponent
                    ) == .orderedAscending
            case .nameDescending:
                return (lhs.0 as NSString).lastPathComponent
                    .localizedCaseInsensitiveCompare(
                        (rhs.0 as NSString).lastPathComponent
                    ) == .orderedDescending
            }
        }
    }

    /// Where the savings come from.
    private func breakdown(for scanned: ScannedApp?) -> String? {
        guard let scanned else { return nil }
        var parts: [String] = []
        if batchProcessing.removesOtherArchitectures, scanned.thinSize > 0 {
            parts.append("\(scanned.thinSize.humanReadableSize()) of code for other Macs")
        }
        let compressSavings = batchProcessing.compressSavings(of: scanned)
        if compressSavings >= UniversalApps.smallestCompressionSavings {
            parts.append("about \(compressSavings.humanReadableSize()) by compressing")
        }
        if batchProcessing.removesOtherArchitectures, scanned.needsAllCode {
            parts.append("keeps its code for other Macs, which part of it needs")
        }
        if batchProcessing.removesOtherArchitectures, scanned.sharesStorage {
            parts.append("keeps code it shares with a copy of the app")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var totalPotentialSavings: UInt64 {
        batchProcessing.appSizes.reduce(0) { $0 + $1.2 }
    }

    private var selectedPotentialSavings: UInt64 {
        batchProcessing.appSizes.reduce(0) { total, item in
            batchProcessing.selectedApps.contains(item.0)
                ? total + item.2
                : total
        }
    }

    private var hasSelectedSystemApp: Bool {
        batchProcessing.selectedApps.contains {
            URL(fileURLWithPath: $0).path.hasPrefix("/Applications/")
        }
    }

    private var selectionTitle: String {
        guard !batchProcessing.selectedApps.isEmpty else {
            return "No apps selected"
        }
        return "Saves about \(selectedPotentialSavings.humanReadableSize())"
    }

    private func selectionDetail(_ shown: [(String, UInt64, UInt64)]) -> String {
        guard !batchProcessing.selectedApps.isEmpty else {
            return "Click apps in the list to select them."
        }
        let count = batchProcessing.selectedApps.count
        var detail = "\(count) \(count == 1 ? "app" : "apps") selected."
        let hiddenSelectedCount = batchProcessing.selectedApps.subtracting(shown.map(\.0)).count
        if hiddenSelectedCount > 0 {
            detail += " \(hiddenSelectedCount) of them \(hiddenSelectedCount == 1 ? "isn't" : "aren't") shown now."
        }
        if hasSelectedSystemApp {
            detail += " Apps in /Applications need your password or Touch ID."
        }
        return detail
    }

    /// What is confirmed is what runs, even if apps from Finder change the
    /// selection while the question is open.
    private func askToOptimize() {
        asked = batchProcessing.plannedRun()
        openApps = RunningApplications.running(in: askedPaths)
        showProcessingConfirmation = asked != nil
    }

    private var askedPaths: [String] { asked?.paths ?? [] }

    private var processingConfirmationMessage: String {
        var message = ""
        if !openApps.isEmpty {
            let names = ListFormatter.localizedString(
                byJoining: RunningApplications.names(of: openApps)
            )
            message += "\(names) \(openApps.count == 1 ? "is" : "are") open. "
                + "Changing an app while it runs can make it misbehave until it's reopened. "
                + "Archify asks each app to quit, as the Quit menu item would, so you can still save your work.\n\n"
        }
        message += "This changes the apps themselves. To undo it, reinstall the app."

        if askedPaths.contains(where: { $0.hasPrefix("/Applications/") }) {
            message += " Apps in /Applications need an administrator password."
        }

        return message
    }
}

private struct ListedApp: Identifiable {
    let path: String
    let totalSize: UInt64
    let savableSize: UInt64
    var id: String { path }

    init(_ app: (String, UInt64, UInt64)) {
        (path, totalSize, savableSize) = app
    }
}

private enum BatchSortOption: String, CaseIterable, Identifiable {
    case savingsDescending
    case savingsAscending
    case nameAscending
    case nameDescending

    var id: String { rawValue }

    var title: String {
        switch self {
        case .savingsDescending: return "Savings: High to Low"
        case .savingsAscending: return "Savings: Low to High"
        case .nameAscending: return "Name: A to Z"
        case .nameDescending: return "Name: Z to A"
        }
    }
}

private struct BatchAppRow: View {
    let app: String
    let totalSize: UInt64
    let savableSize: UInt64
    var breakdown: String?
    /// What stays, the code for other Macs, and what compressing saves,
    /// as shares of the biggest app listed.
    let parts: [Double]
    var update: OptimizationHistory.Update?
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                ArchifySelectionMark(isSelected: isSelected)

                Image(nsImage: NSWorkspace.shared.icon(forFile: app))
                    .resizable()
                    .frame(width: 32, height: 32)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(URL(fileURLWithPath: app).deletingPathExtension().lastPathComponent)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                        if let update {
                            Text(Self.updateLabel(update))
                                .font(.caption.weight(.medium))
                                .foregroundStyle(Color.accentColor)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(
                                    Capsule().fill(Color.accentColor.opacity(0.12))
                                )
                        }
                    }
                    GeometryReader { geometry in
                        HStack(spacing: 2) {
                            ForEach(parts.indices, id: \.self) { index in
                                if parts[index] > 0 {
                                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                                        .fill(AppSizeLegend.colors[index])
                                        .frame(width: max(geometry.size.width * parts[index] - 2, 3))
                                }
                            }
                        }
                    }
                    .frame(height: 7)
                    .padding(.top, 3)
                }
                .help(breakdown.map { "\($0)\n\(app)" } ?? app)

                Spacer(minLength: 20)

                VStack(alignment: .trailing, spacing: 2) {
                    Text(savableSize.humanReadableSize())
                        .font(.subheadline.weight(.semibold))
                        .monospacedDigit()
                    Text("of \(totalSize.humanReadableSize())")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                .frame(width: 84, alignment: .trailing)
            }
            .contentShape(Rectangle())
            .padding(.vertical, 8)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(spokenLabel)
        // What the bar shows, and which of two apps with one name this is.
        .accessibilityValue(breakdown ?? "")
        .accessibilityHint(app)
    }

    private var spokenLabel: String {
        var words = [isSelected ? "Selected" : "Not selected", (app as NSString).lastPathComponent]
        if let update { words.append(Self.updateLabel(update)) }
        words.append("\(savableSize.humanReadableSize()) potential savings of \(totalSize.humanReadableSize())")
        return words.joined(separator: ", ")
    }

    /// "Updated 1.2 → 1.3", or just "Updated" when the version is unknown
    /// or unchanged.
    static func updateLabel(_ update: OptimizationHistory.Update) -> String {
        guard let previous = update.previousVersion,
              let current = update.currentVersion,
              previous != current
        else {
            return "Updated since optimizing"
        }
        return "Updated \(previous) → \(current)"
    }
}

/// What the colors of an app's bar mean.
private struct AppSizeLegend: View {
    static let colors = [Color(hex: 0x64748F), ArchifyTone.blue.left, Color(hex: 0x6CCBFA)]

    var body: some View {
        HStack(spacing: 16) {
            ForEach(Array(["Stays", "Code for other Macs", "Saved by compressing"].enumerated()), id: \.offset) { index, title in
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(Self.colors[index])
                        .frame(width: 10, height: 10)
                    Text(title)
                }
            }
            Spacer(minLength: 0)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }
}

struct BatchProcessingView_Previews: PreviewProvider {
    static var previews: some View {
        let batchProcessing = BatchProcessing()
        batchProcessing.appSizes = [
            ("/Applications/Sample.app", 1_000_000_000, 200_000_000),
            ("/Applications/Another.app", 2_000_000_000, 500_000_000)
        ]
        return BatchProcessingView {}
            .environmentObject(batchProcessing)
    }
}
