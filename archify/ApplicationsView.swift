//
//  ApplicationsView.swift
//  archify
//

import AppKit
import SwiftUI

struct ApplicationsView: View {
    @Environment(\.colorScheme) private var scheme
    @EnvironmentObject var viewModel: ApplicationsViewModel
    @State private var expandedApps: Set<String> = []
    @State private var review: TrashReview?

    var body: some View {
        ArchifyPage {
            header

            if viewModel.isScanning {
                ArchifyProgressCard(
                    title: "Measuring apps…",
                    detail: viewModel.currentApp,
                    progress: viewModel.progress,
                    control: viewModel.control
                )
            } else if !viewModel.hasScanned {
                introCard
            } else {
                summaryCard
                notices
                filterCard
                appListCard
            }
        }
        .archifyActionBar(isShown: !viewModel.selectedItems.isEmpty && !viewModel.isScanning) {
            selectionBar
        }
        .sheet(item: $review) { review in
            TrashReviewSheet(review: review) { paths in
                viewModel.moveToTrash(paths, review: review)
            }
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            ArchifyPageHeader(
                title: "Applications",
                subtitle: "See how much space each app takes on your Mac, including its data, caches, and background items.",
                tone: UtilityType.applications.tone
            )

            if viewModel.hasScanned {
                Button {
                    viewModel.scan()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .disabled(viewModel.isScanning || viewModel.isRemoving)
            }
        }
    }

    private var selectionBar: some View {
        let apps = viewModel.selectedAppCount
        let items = viewModel.selectedItems.count
        let hidden = viewModel.hiddenSelectionCount
        return HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text("\(FootprintFormat.size(viewModel.selectedSize)) selected")
                    .font(.headline)
                    .monospacedDigit()
                Text("\(items) \(items == 1 ? "item" : "items") from \(apps) \(apps == 1 ? "app" : "apps")\(hidden == 0 ? "" : ", \(hidden) not shown now"). It frees space once you empty the Trash.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            Button("Clear") {
                viewModel.clearSelection()
            }
            .buttonStyle(.bordered)
            .disabled(viewModel.isRemoving)

            Button(role: .destructive) {
                review = viewModel.selectionReview()
            } label: {
                Label("Move to Trash…", systemImage: "trash")
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .controlSize(.large)
            .disabled(viewModel.isRemoving)
        }
    }

    private var introCard: some View {
        ArchifyCard {
            VStack(alignment: .leading, spacing: 14) {
                Text("Archify looks in your apps and the standard Library folders, such as Application Support, Caches, Containers, and Preferences, and adds up what belongs to each app. Nothing is changed.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                ArchifyNotice(
                    title: "macOS may ask for permission",
                    message: "Apps' private data is protected. If macOS asks whether Archify may access data from other apps, allowing it lets Archify include that data. Otherwise it is shown as unavailable.",
                    kind: .info
                )

                Button {
                    viewModel.scan()
                } label: {
                    Label("Scan Applications", systemImage: "magnifyingglass")
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    private var summaryCard: some View {
        ArchifyCard {
            HStack(spacing: 18) {
                ArchifyMetric(title: "Apps", value: "\(viewModel.footprints.count)")
                ArchifyMetric(
                    title: "Total on disk",
                    value: FootprintFormat.size(viewModel.totalSize)
                )
                ArchifyMetric(
                    title: "App data",
                    value: FootprintFormat.size(viewModel.totalSize - viewModel.footprints.reduce(0) { $0 + $1.bundleSize })
                )
                ArchifyMetric(
                    title: "Unused apps",
                    value: FootprintFormat.size(
                        ApplicationsViewModel.totalSize(of: viewModel.footprints.filter { viewModel.isUnused($0) })
                    ),
                    emphasis: scheme == .dark ? .orange : Color(hex: 0x863600)
                )
            }
        }
    }

    @ViewBuilder
    private var notices: some View {
        if viewModel.isRemoving {
            ArchifyProgressCard(title: "Moving to the Trash…", detail: "")
        }

        if let summary = viewModel.lastSummary {
            ArchifyNotice(
                title: summary.title,
                message: summary.message,
                kind: summary.failed.isEmpty ? .success : .warning,
                canUndo: summary.isUndoable
            )
        }

        if viewModel.wasStopped {
            ArchifyNotice(
                title: "Scan canceled",
                message: "Only the apps measured before canceling are shown.",
                kind: .warning
            )
        }

        let intelOnly = viewModel.footprints.filter(\.isIntelOnly).count
        if intelOnly > 0, ProcessInfo.processInfo.machineArchitecture.hasPrefix("arm64") {
            ArchifyNotice(
                title: intelOnly == 1 ? "1 app runs only on Intel" : "\(intelOnly) apps run only on Intel",
                message: "These apps need Rosetta, which Apple plans to limit in future versions of macOS. Check whether their developers offer versions for Apple silicon.",
                kind: .warning
            )
        }

        if viewModel.footprints.contains(where: \.hasUnreadableItems) {
            HStack(alignment: .center, spacing: 12) {
                ArchifyNotice(
                    title: "Some app data could not be read",
                    message: "macOS protects some apps' data. To include it, turn on Archify in Full Disk Access, then refresh.",
                    kind: .info
                )
                Button("Open Full Disk Access") {
                    HelperToolManager.shared.openFullDiskAccessSettings()
                }
                .buttonStyle(.bordered)
            }
        }
    }

    private var filterCard: some View {
        ArchifyCard {
            // Two rows, as they don't all fit beside each other in a small window.
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    ArchifySearchField(placeholder: "Search apps", text: $viewModel.searchText)

                    if viewModel.filter == .duplicates, !viewModel.olderCopies.isEmpty {
                        Button("Select Older Copies") {
                            viewModel.selectOlderCopies()
                        }
                        .disabled(viewModel.isRemoving)
                        .help("Select every copy listed here that is an older version or build than another one. Only the apps are selected. Their data stays.")
                    }
                }

                HStack(spacing: 10) {
                    Picker("Show", selection: $viewModel.filter) {
                        ForEach(ApplicationsViewModel.Filter.allCases, id: \.self) { filter in
                            Text("\(filter.title) (\(viewModel.count(for: filter)))").tag(filter)
                        }
                    }
                    .frame(maxWidth: 210, alignment: .leading)

                    Picker("Developer", selection: $viewModel.vendor) {
                        Text("All Developers").tag(String?.none)
                        Divider()
                        ForEach(viewModel.vendors, id: \.name) { vendor in
                            Text("\(vendor.name) (\(vendor.count))").tag(String?.some(vendor.name))
                        }
                    }
                    .frame(maxWidth: 230, alignment: .leading)

                    Picker("Sort", selection: $viewModel.sortOrder) {
                        ForEach(ApplicationsViewModel.SortOrder.allCases, id: \.self) { order in
                            Text(order.title).tag(order)
                        }
                    }
                    .frame(maxWidth: 150, alignment: .leading)

                    Spacer(minLength: 0)
                }
            }
            .labelsHidden()
        }
    }

    private var appListCard: some View {
        let apps = viewModel.visibleFootprints
        return ArchifyCard(
            title: apps.count == 1 ? "1 App" : "\(apps.count) Apps",
            subtitle: "\(FootprintFormat.size(ApplicationsViewModel.totalSize(of: apps))) in total. Select apps, or open one to pick only some of its files.",
            systemImage: "square.grid.2x2"
        ) {
            if apps.isEmpty {
                ArchifyEmptyState(
                    title: "No matching apps",
                    message: "Try a different search or filter.",
                    systemImage: "magnifyingglass"
                )
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(apps) { footprint in
                        AppFootprintRow(
                            footprint: footprint,
                            isUnused: viewModel.isUnused(footprint),
                            isExpanded: expansion(for: footprint.id),
                            isBusy: viewModel.isRemoving,
                            selection: viewModel.selectionState(of: footprint),
                            isItemSelected: { viewModel.selectedItems.contains($0) },
                            toggleApp: { viewModel.toggleSelection(of: footprint) },
                            toggleItem: { viewModel.toggleItem($0) },
                            uninstall: { review = viewModel.uninstallReview(for: footprint) },
                            reset: { review = viewModel.resetReview(for: footprint) }
                        )

                        if footprint.id != apps.last?.id {
                            Divider()
                        }
                    }
                }
            }
        }
    }

    private func expansion(for id: String) -> Binding<Bool> {
        Binding(
            get: { expandedApps.contains(id) },
            set: { isExpanded in
                if isExpanded {
                    expandedApps.insert(id)
                } else {
                    expandedApps.remove(id)
                }
            }
        )
    }
}

private struct AppFootprintRow: View {
    @Environment(\.colorScheme) private var scheme
    let footprint: AppFootprint
    let isUnused: Bool
    @Binding var isExpanded: Bool
    let isBusy: Bool
    let selection: ApplicationsViewModel.SelectionState
    let isItemSelected: (String) -> Bool
    let toggleApp: () -> Void
    let toggleItem: (String) -> Void
    let uninstall: () -> Void
    let reset: () -> Void
    @ObservedObject private var exclusions = Exclusions.shared

    private var isExcluded: Bool {
        exclusions.isExcluded(bundleIdentifier: footprint.app.bundleIdentifier)
    }

    private var canRemove: Bool { footprint.app.source != .apple }

    private var hasData: Bool {
        footprint.items.contains { $0.category != .application }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Group {
                if canRemove {
                    Button(action: toggleApp) {
                        ArchifySelectionMark(isSelected: selection == .all, isMixed: selection == .some)
                    }
                    .buttonStyle(.plain)
                    .disabled(isBusy)
                    .accessibilityLabel("Select \(footprint.app.name)")
                    .accessibilityValue(selection == .none ? "Not selected" : selection == .all ? "Selected" : "Partly selected")
                } else {
                    ArchifySelectionMark(isSelected: false)
                        .hidden()
                }
            }
            .padding(.top, 17)

            disclosure
        }
    }

    private var disclosure: some View {
        ArchifyDisclosure(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 12) {
                Text(facts)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)

                if !footprint.duplicatePaths.isEmpty {
                    Label(
                        "Also installed at " + ListFormatter.localizedString(byJoining: footprint.duplicatePaths),
                        systemImage: "square.on.square"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                }

                ArchifyRowList(data: FootprintCategory.allCases.flatMap { footprint.items(in: $0) }) { item in
                    if canRemove {
                        FootprintItemRow(
                            item: item,
                            isSelected: isItemSelected(item.path),
                            toggle: isBusy ? nil : { toggleItem(item.path) }
                        )
                    } else {
                        FootprintItemRow(item: item)
                    }
                }

                actions
            }
            .padding(.leading, 18)
            .padding(.top, 4)
            .padding(.bottom, 14)
        } label: {
            summary
        }
        .contextMenu {
            if canRemove {
                Button("Uninstall…", action: uninstall).disabled(isBusy)
                if hasData {
                    Button("Reset…", action: reset).disabled(isBusy)
                }
                Divider()
            }
            Button("Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: footprint.app.path)])
            }
        }
    }

    private var summary: some View {
        HStack(spacing: 12) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: footprint.app.path))
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 38, height: 38)

            VStack(alignment: .leading, spacing: 3) {
                Text(footprint.app.name)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(isUnused ? (scheme == .dark ? Color.orange : Color(hex: 0x863600)) : Color.primary.opacity(0.78))
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if isExcluded {
                ArchifyStatusPill(text: "Excluded", systemImage: "hand.raised", color: .secondary)
            }
            if footprint.isIntelOnly {
                ArchifyStatusPill(text: "Intel only", systemImage: "desktopcomputer", color: .orange)
            }
            if footprint.isOptimized {
                ArchifyStatusPill(text: "Optimized", systemImage: "checkmark.seal", color: .green)
            }
            if footprint.isOlderCopy {
                ArchifyStatusPill(text: "Older copy", systemImage: "clock.arrow.circlepath", color: .orange)
            } else if !footprint.duplicatePaths.isEmpty {
                ArchifyStatusPill(text: "\(footprint.duplicatePaths.count + 1) copies", systemImage: "square.on.square", color: .purple)
            }

            VStack(alignment: .trailing, spacing: 3) {
                Text(FootprintFormat.size(footprint.totalSize))
                    .font(.subheadline.weight(.semibold))
                    .monospacedDigit()
                if footprint.dataSize > 0 {
                    Text("incl. \(FootprintFormat.size(footprint.dataSize)) of data")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                if footprint.sharedSize > 0 {
                    Text("+ \(FootprintFormat.size(footprint.sharedSize)) shared")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .monospacedDigit()
                }
            }
            .frame(minWidth: 110, alignment: .trailing)
        }
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
    }

    private var subtitle: String {
        var parts: [String] = []
        if let vendor = footprint.app.vendor {
            parts.append(vendor)
        }
        if footprint.app.source == .appStore {
            parts.append("App Store")
        }
        parts.append(FootprintFormat.lastUsed(footprint.app.lastUsed))
        return parts.joined(separator: " · ")
    }

    /// Version, the Macs it runs on, and its identifier, on one line.
    private var facts: String {
        var parts: [String] = []
        if let version = footprint.app.version {
            parts.append("Version \(version)")
        }
        if !footprint.architectures.isEmpty {
            parts.append("Runs on " + ListFormatter.localizedString(
                byJoining: footprint.architectures.map(UniversalApps.architectureName)
            ))
        }
        if let identifier = footprint.app.bundleIdentifier {
            parts.append(identifier)
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var actions: some View {
        if canRemove {
            HStack(spacing: 8) {
                Button(role: .destructive, action: uninstall) {
                    Label("Uninstall…", systemImage: "trash")
                }
                .help("Move this app and its data to the Trash. You choose what goes.")
                if hasData {
                    Button(action: reset) {
                        Label("Reset…", systemImage: "arrow.counterclockwise")
                    }
                    .help("Remove this app's caches, logs, and settings, and keep the app.")
                }

                Spacer(minLength: 12)

                if let identifier = footprint.app.bundleIdentifier {
                    Toggle("Exclude from optimizing", isOn: Binding(
                        get: { isExcluded },
                        set: { exclude in
                            if exclude {
                                exclusions.exclude(bundleIdentifier: identifier, name: footprint.app.name)
                            } else {
                                exclusions.include(bundleIdentifier: identifier)
                            }
                        }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .font(.caption)
                    .help("Optimize Apps and Languages leave this app, and any copy of it, as it is.")
                }
            }
            .buttonStyle(.bordered)
            .disabled(isBusy)
        } else {
            Label("Apps from Apple are part of macOS, so only the app itself is shown.", systemImage: "apple.logo")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

/// One file or folder an app uses, with its size and Show in Finder.
struct FootprintItemRow: View {
    let item: FootprintItem
    /// Replaces the folder it is in as the second line.
    var detail: String?
    var isSelected = false
    /// When set, the row shows a selection circle and clicking it calls this.
    var toggle: (() -> Void)?
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 10) {
            if let toggle {
                Button(action: toggle) {
                    ArchifySelectionMark(isSelected: isSelected)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Select \(item.name)")
                .accessibilityValue(isSelected ? "Selected" : "Not selected")
            }
            Image(nsImage: NSWorkspace.shared.icon(forFile: item.path))
                .resizable()
                .frame(width: 20, height: 20)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                Text(item.name)
                    .font(.subheadline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(detail ?? location)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .help(item.path)

            if let note = item.confidence.note {
                Image(systemName: item.confidence == .shared ? "person.2" : "questionmark.circle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .help(note)
                    .accessibilityLabel(note)
            }

            Spacer(minLength: 8)

            Text(sizeText)
                .font(.subheadline)
                .monospacedDigit()
                .foregroundStyle(item.size == nil ? .orange : .secondary)
                .help(item.size == nil
                      ? "macOS did not allow Archify to read this item."
                      : item.isComplete ? "" : "Part of this item could not be read.")

            Button {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
            } label: {
                Image(systemName: "magnifyingglass.circle.fill")
                    .font(.body)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .opacity(isHovered ? 1 : 0.35)
            .help("Show in Finder")
            .accessibilityLabel("Show \(item.name) in Finder")
        }
        .padding(.vertical, 7)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
    }

    /// The folder it is in, such as ~/Library/Caches.
    private var location: String {
        let parent = URL(fileURLWithPath: item.path).deletingLastPathComponent().path
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return parent.hasPrefix(home + "/") ? "~" + parent.dropFirst(home.count) : parent
    }

    private var sizeText: String {
        guard let size = item.size else { return "No access" }
        if size == 0 { return item.isComplete ? "Empty" : "No access" }
        return (item.isComplete ? "" : "≥ ") + FootprintFormat.size(size)
    }
}

enum FootprintFormat {
    static func size(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
    }

    static func lastUsed(_ date: Date?) -> String {
        guard let date else { return "No record of use" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return "Opened " + formatter.localizedString(for: date, relativeTo: Date())
    }
}

extension AppFootprint {
    var isIntelOnly: Bool { appType == "Intel" }
}

final class ApplicationsViewModel: ObservableObject {
    enum Filter: CaseIterable {
        case all
        case unused
        case intelOnly
        case appStore
        case other
        case duplicates

        var title: String {
            switch self {
            case .all: return "All Apps"
            case .unused: return "Unused"
            case .intelOnly: return "Intel Only"
            case .appStore: return "App Store"
            case .other: return "Other Sources"
            case .duplicates: return "Multiple Copies"
            }
        }
    }

    enum SortOrder: CaseIterable {
        case size
        case name
        case lastUsed

        var title: String {
            switch self {
            case .size: return "Largest First"
            case .name: return "Name"
            case .lastUsed: return "Least Recently Used"
            }
        }
    }

    /// Apps not opened for this long count as unused.
    static let unusedInterval: TimeInterval = 90 * 24 * 60 * 60

    @Published private(set) var footprints: [AppFootprint] = []
    @Published private(set) var isScanning = false
    @Published private(set) var hasScanned = false
    @Published private(set) var wasStopped = false
    @Published private(set) var progress: Double = 0
    @Published private(set) var currentApp = ""
    @Published var searchText = ""
    @Published var filter: Filter = .all
    @Published var vendor: String?
    @Published var sortOrder: SortOrder = .size

    @Published private(set) var isRemoving = false
    @Published private(set) var lastSummary: TrashSummary?
    /// Paths of the apps and items picked for the Trash.
    @Published private(set) var selectedItems: Set<String> = []

    enum SelectionState {
        case none
        case some
        case all
    }

    let control = RunControl()
    /// What each item was when it was measured.
    private var measured: [String: ReviewedItem] = [:]
    /// Copies outside the folders listed here that use an item too.
    private var otherUsers: [String: [String]] = [:]
    /// Folders the scanned apps are in. Only apps directly inside one of
    /// them may be moved to the Trash.
    private var applicationDirectories: [String] = []
    /// Spotlight records when apps are opened. When it has no record for
    /// most apps, it is probably turned off, so a missing date means nothing.
    private var hasUsageRecords = true

    func scan() {
        guard !isScanning, !isRemoving else { return }
        isScanning = true
        wasStopped = false
        progress = 0
        currentApp = ""
        control.begin()

        DispatchQueue.global(qos: .userInitiated).async {
            let (footprints, otherUsers, appStamps) = self.measureApplications()
            let directories = Set(footprints.map {
                URL(fileURLWithPath: $0.app.path).deletingLastPathComponent().path
            })
            let data = footprints.flatMap { $0.items.filter { $0.category != .application }.map(\.path) }
            let measured = appStamps.merging(ReviewedItem.all(data), uniquingKeysWith: { app, _ in app })
            DispatchQueue.main.async {
                self.footprints = footprints
                self.measured = measured
                self.otherUsers = otherUsers
                // What an item belongs to may have changed, so nothing
                // stays selected from before.
                self.selectedItems = []
                self.applicationDirectories = directories.sorted()
                self.lastSummary = nil
                let recorded = footprints.filter { $0.app.lastUsed != nil }.count
                self.hasUsageRecords = recorded * 2 >= footprints.count
                self.wasStopped = self.control.isCanceled
                self.control.finish()
                self.hasScanned = true
                self.isScanning = false
                if let vendor = self.vendor, !self.vendors.contains(where: { $0.name == vendor }) {
                    self.vendor = nil
                }
            }
        }
    }

    /// The apps, and for each item the copies elsewhere that use it too.
    private func measureApplications() -> ([AppFootprint], [String: [String]], [String: ReviewedItem]) {
        let scanner = AppFootprintScanner()
        let appPaths = ApplicationDiscovery()
            .discoverApplicationPaths(in: ApplicationDiscovery.defaultRoots())
        // An updater may replace an older copy while the scan measures its files.
        let appStamps = ReviewedItem.all(appPaths)
        let apps = appPaths.map { scanner.application(atPath: $0) }
        let others = OtherCopies.find(of: apps).map { scanner.application(atPath: $0) }
        let claims = scanner.relatedItems(for: apps + others)
        let listed = Set(apps.map(\.path))
        let related = claims.filter { listed.contains($0.key) }
        var otherUsers: [String: [String]] = [:]
        for app in others {
            for item in claims[app.path] ?? [] { otherUsers[item.path, default: []].append(app.path) }
        }

        // Measure every app and item once, even when several apps share it.
        var paths = apps.map { (path: $0.path, category: FootprintCategory.application) }
        var seen = Set(apps.map(\.path))
        for item in related.values.joined() where seen.insert(item.path).inserted {
            paths.append((item.path, item.category))
        }
        var inspected: [String: AppFootprintScanner.Inspection] = [:]
        let lock = NSLock()
        var finished = 0
        let queue = OperationQueue()
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = max(1, min(4, ProcessInfo.processInfo.activeProcessorCount))

        for (path, category) in paths {
            queue.addOperation {
                // Pausing waits here; canceling keeps what was measured so far.
                guard self.control.checkpoint() else { return }
                let found = scanner.inspect(path: path, category: category)
                lock.lock()
                inspected[path] = found
                finished += 1
                let fraction = Double(finished) / Double(max(paths.count, 1))
                lock.unlock()
                DispatchQueue.main.async {
                    self.progress = fraction
                    self.currentApp = URL(fileURLWithPath: path).lastPathComponent
                }
            }
        }
        queue.waitUntilAllOperationsAreFinished()

        let architectures = UniversalApps()
        let footprints = apps.compactMap { app -> AppFootprint? in
            // A canceled scan lists only the apps that were measured.
            guard inspected[app.path] != nil else { return nil }
            let architecture = architectures.appTypeAndArchitectures(appPath: app.path)
            return AppFootprint(
                app: app,
                appType: architecture.type,
                architectures: architecture.architectures,
                items: scanner.footprintItems(
                    for: app,
                    related: (related[app.path] ?? []).filter { inspected[$0.path] != nil },
                    inspected: inspected
                )
            )
        }

        let optimized = Set(OptimizationHistory().optimizedApps())
        return (Self.markingCopies(footprints).map { footprint in
            var footprint = footprint
            footprint.isOptimized = optimized.contains(footprint.app.path)
            return footprint
        }, otherUsers, appStamps)
    }

    /// Which apps are there more than once, and which of those are older.
    private static func markingCopies(_ footprints: [AppFootprint]) -> [AppFootprint] {
        let copies = Dictionary(grouping: footprints.compactMap { footprint in
            footprint.app.bundleIdentifier.map { ($0.lowercased(), footprint.app) }
        }, by: { $0.0 })
        return footprints.map { footprint in
            var footprint = footprint
            footprint.duplicatePaths = []
            footprint.isOlderCopy = false
            if let id = footprint.app.bundleIdentifier?.lowercased(),
               let apps = copies[id]?.map(\.1), apps.count > 1 {
                footprint.duplicatePaths = apps.map(\.path).filter { $0 != footprint.app.path }.sorted()
                footprint.isOlderCopy = footprint.app.isOlder(than: apps)
            }
            return footprint
        }
    }


    // MARK: - Removal

    private var trashPolicy: TrashPolicy {
        TrashPolicy(
            allowedDirectories: AppFootprintScanner().locations.map(\.directory.path),
            applicationDirectories: applicationDirectories
        )
    }

    // MARK: - Selection

    /// Selecting an app picks the app and the data that surely belongs
    /// to it, the same items Uninstall starts with.
    private func defaultSelection(of footprint: AppFootprint) -> [String] {
        footprint.items.filter(\.isSafeToPick).map(\.path)
    }

    /// Every app that uses the item.
    private func owners(of path: String) -> [String] {
        footprints.filter { $0.items.contains { $0.path == path } }.map(\.app.path) + (otherUsers[path] ?? [])
    }

    func selectionState(of footprint: AppFootprint) -> SelectionState {
        let paths = footprint.items.map(\.path)
        let selected = paths.filter(selectedItems.contains)
        if selected.isEmpty { return .none }
        let wanted = defaultSelection(of: footprint)
        return !wanted.isEmpty && wanted.allSatisfy(selectedItems.contains) ? .all : .some
    }

    func toggleSelection(of footprint: AppFootprint) {
        guard footprint.app.source != .apple else { return }
        if selectionState(of: footprint) == .all {
            selectedItems.subtract(footprint.items.map(\.path))
        } else {
            selectedItems.formUnion(defaultSelection(of: footprint))
        }
    }

    func toggleItem(_ path: String) {
        if selectedItems.contains(path) {
            selectedItems.remove(path)
        } else {
            selectedItems.insert(path)
        }
    }

    func clearSelection() {
        selectedItems = []
    }

    /// Of the apps the search and filters show.
    var olderCopies: [AppFootprint] {
        visibleFootprints.filter { $0.isOlderCopy && $0.app.source != .apple }
    }

    /// Selected apps the search and filters hide.
    var hiddenSelectionCount: Int {
        let visible = Set(visibleFootprints.map(\.id))
        return footprintsWithSelection.filter { !visible.contains($0.id) }.count
    }

    /// Selects every older copy shown, and nothing else that belongs to it.
    func selectOlderCopies() {
        selectedItems.formUnion(olderCopies.map(\.app.path))
    }

    private var footprintsWithSelection: [AppFootprint] {
        footprints.filter { footprint in
            footprint.items.contains { selectedItems.contains($0.path) }
        }
    }

    var selectedAppCount: Int { footprintsWithSelection.count }

    /// Space the selected items use, counting an item shared by apps once.
    var selectedSize: UInt64 {
        var seen = Set<String>()
        return footprints
            .flatMap(\.items)
            .filter { selectedItems.contains($0.path) && seen.insert($0.path).inserted }
            .reduce(0) { $0 + ($1.size ?? 0) }
    }

    /// Everything selected, across apps, for one review before it moves.
    func selectionReview() -> TrashReview {
        let policy = trashPolicy
        let apps = footprintsWithSelection
        var seen = Set<String>()
        let items = apps.flatMap { footprint -> [TrashReviewItem] in
            let chosen = footprint.items.filter { selectedItems.contains($0.path) && seen.insert($0.path).inserted }
            let stays = Self.appStays(among: chosen, policy)
            return chosen.map { reviewItem($0, appName: footprint.app.name, policy: policy, isPreselected: !stays) }
        }
        let count = items.count
        return TrashReview(
            title: count == 1 ? "Move 1 item to the Trash?" : "Move \(count) items to the Trash?",
            message: "The selected apps and files move to the Trash. Open apps are asked to quit first. You can put everything back from the Trash until you empty it.",
            actionTitle: "Move to Trash",
            items: items,
            appPaths: Array(Set(items.flatMap(\.appPaths))).sorted(),
            policy: policy,
            reviewed: current(items.map(\.path))
        )
    }

    /// Folders have to be those that were measured. Settings files change
    /// whenever an app runs, so for those it is what they are now.
    private func current(_ paths: [String]) -> [String: ReviewedItem] {
        Dictionary(paths.compactMap { path in measured[path]?.updated(path).map { (path, $0) } }, uniquingKeysWith: { first, _ in first })
    }

    /// The app is one of the items, and can't be moved.
    private static func appStays(among items: [FootprintItem], _ policy: TrashPolicy) -> Bool {
        items.contains { $0.category == .application && policy.refusal(for: $0.path) != nil && !policy.canMoveWithHelper($0.path) }
    }

    func uninstallReview(for footprint: AppFootprint) -> TrashReview {
        review(
            for: footprint,
            title: "Uninstall \(footprint.app.name)?",
            message: "The app and the data that belongs only to it move to the Trash. Items that other apps may use, or that may hold your documents, are not selected.",
            actionTitle: "Move to Trash",
            items: footprint.items,
            preselect: \.isSafeToPick
        )
    }

    func resetReview(for footprint: AppFootprint) -> TrashReview {
        let resettable: Set<FootprintCategory> = [.caches, .logs, .preferences]
        return review(
            for: footprint,
            title: "Reset \(footprint.app.name)?",
            message: "Archify moves the files you select to the Trash. The app itself stays. It may still remember some settings.",
            actionTitle: "Move to Trash",
            items: footprint.items.filter { $0.category != .application },
            preselect: { $0.isSafeToPick && resettable.contains($0.category) }
        )
    }

    private func review(
        for footprint: AppFootprint,
        title: String,
        message: String,
        actionTitle: String,
        items: [FootprintItem],
        preselect: (FootprintItem) -> Bool
    ) -> TrashReview {
        let policy = trashPolicy
        // Without the app, its data isn't left over.
        let stays = Self.appStays(among: items, policy)
        let reviewItems = items.map { reviewItem($0, policy: policy, isPreselected: !stays && preselect($0)) }
        return TrashReview(
            title: title,
            message: message,
            actionTitle: actionTitle,
            items: reviewItems,
            appPaths: Array(Set(reviewItems.flatMap(\.appPaths))).sorted(),
            policy: policy,
            reviewed: current(items.map(\.path))
        )
    }

    /// A copy that isn't in Applications has the same name, so where it is.
    private func name(_ app: String) -> String {
        footprints.contains { $0.app.path == app } ? FileManager.default.displayName(atPath: app) : app.abbreviatedPath
    }

    private func reviewItem(
        _ item: FootprintItem,
        appName: String? = nil,
        policy: TrashPolicy,
        isPreselected: Bool
    ) -> TrashReviewItem {
        let detail = [appName, item.category.title, item.displayLocation].compactMap { $0 }
        let owners = owners(of: item.path)
        var reviewed = TrashReviewItem.make(
            path: item.path,
            title: item.name,
            detail: detail.joined(separator: " · "),
            size: item.size,
            note: item.confidence == .shared && owners.count > 1
                ? "Also used by other apps you have: \(ListFormatter.localizedString(byJoining: owners.map(name)))."
                : item.confidence.note.map { $0 + "." },
            policy: policy,
            isPreselected: isPreselected
        )
        reviewed.appPaths = owners
        if item.mayHoldDocuments {
            reviewed.warning = item.isComplete
                ? "It holds files besides caches and settings. Some may be documents you made with the app, and this may be the only copy."
                : "Archify couldn't read all of it. It may hold documents you made with the app."
        }
        return reviewed
    }

    func moveToTrash(_ paths: [String], review: TrashReview) {
        guard !isRemoving, !paths.isEmpty else { return }
        isRemoving = true
        lastSummary = nil
        let sizes = Dictionary(
            review.items.map { ($0.path, $0.size ?? 0) },
            uniquingKeysWith: { first, _ in first }
        )
        // Data stays with an app that was to go too and couldn't.
        let chosen = Set(paths)
        let owners = Dictionary(
            review.items.map { ($0.path, $0.appPaths.filter(chosen.contains)) },
            uniquingKeysWith: { first, _ in first }
        )
        TrashAction.run(
            paths, reviewed: review.reviewed, sizes: sizes, policy: review.policy,
            quitting: review.appPaths(for: chosen), owners: owners,
            users: Dictionary(review.items.map { ($0.path, $0.appPaths) }, uniquingKeysWith: { first, _ in first }), check: check(chosen)
        ) { summary in
            let moved = Set(summary.moved.map(\.path))
            self.footprints = Self.markingCopies(self.footprints
                .filter { !moved.contains($0.app.path) }
                .map { footprint in
                    var footprint = footprint
                    footprint.items.removeAll { moved.contains($0.path) }
                    return footprint
                })
            // Data left behind after its app moved no longer has a row to select.
            self.selectedItems.formIntersection(self.footprints.flatMap { $0.items.map(\.path) })
            self.lastSummary = summary
            self.isRemoving = false
            if let vendor = self.vendor, !self.vendors.contains(where: { $0.name == vendor }) {
                self.vendor = nil
            }
        }
    }

    /// Looks again at what is in each item, once its app has quit.
    private func check(_ chosen: Set<String>) -> ([String]) -> [String: String] {
        let items = Dictionary(
            footprints.flatMap(\.items).filter { chosen.contains($0.path) && $0.category != .application }.map { ($0.path, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        // Another copy may have been opened since.
        var apps: [String: [InstalledApplication]] = [:]
        for footprint in footprints {
            for item in footprint.items where items[item.path] != nil { apps[item.path, default: []].append(footprint.app) }
        }
        let known = Set(footprints.map(\.app.path) + otherUsers.values.joined())
        let bundles = Dictionary(footprints.map { ($0.app.path, $0.app) }, uniquingKeysWith: { first, _ in first })
        return { paths in
            let scanner = AppFootprintScanner()
            var refused: [String: String] = [:]
            // Some updaters replace the contents of the same bundle.
            for path in paths {
                guard let app = bundles[path] else { continue }
                let info = ApplicationBundleInfo.infoDictionary(ofApplication: path)
                if (info?["CFBundleIdentifier"] as? String ?? "") != (app.bundleIdentifier ?? "")
                    || (info?["CFBundleShortVersionString"] as? String) != app.version
                    || (info?["CFBundleVersion"] as? String) != app.build {
                    refused[path] = ReviewedItem.changedMessage
                }
            }
            let paths = paths.filter { items[$0] != nil }
            let using = Dictionary(paths.flatMap { apps[$0] ?? [] }.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first }).values
            let found = Set(OtherCopies.find(of: Array(using), besides: known).compactMap {
                ApplicationBundleInfo.infoDictionary(ofApplication: $0)?["CFBundleIdentifier"] as? String
            }.map { $0.lowercased() })
            for path in paths {
                guard let item = items[path] else { continue }
                if let app = apps[path]?.first(where: { found.contains($0.bundleIdentifier?.lowercased() ?? "") }) {
                    refused[path] = "Another copy of \(app.name) uses it. Scan again to see it."
                } else {
                    refused[path] = item.concern(scanner.inspect(path: path, category: item.category))
                }
            }
            return refused
        }
    }

    func isUnused(_ footprint: AppFootprint) -> Bool {
        guard footprint.app.source != .apple else { return false }
        guard let lastUsed = footprint.app.lastUsed else { return hasUsageRecords }
        return Date().timeIntervalSince(lastUsed) > Self.unusedInterval
    }

    func matches(_ footprint: AppFootprint, filter: Filter) -> Bool {
        switch filter {
        case .all: return true
        case .unused: return isUnused(footprint)
        case .intelOnly: return footprint.isIntelOnly
        case .appStore: return footprint.app.source == .appStore
        case .other: return footprint.app.source == .other
        case .duplicates: return !footprint.duplicatePaths.isEmpty
        }
    }

    func count(for filter: Filter) -> Int {
        footprints.filter { matches($0, filter: filter) }.count
    }

    /// Space used by all apps together, counting shared items once.
    var totalSize: UInt64 { Self.totalSize(of: footprints) }

    static func totalSize(of footprints: [AppFootprint]) -> UInt64 {
        var seen = Set<String>()
        return footprints
            .flatMap(\.items)
            .filter { seen.insert($0.path).inserted }
            .reduce(0) { $0 + ($1.size ?? 0) }
    }

    var vendors: [(name: String, count: Int)] {
        Dictionary(grouping: footprints.compactMap(\.app.vendor), by: { $0 })
            .map { (name: $0.key, count: $0.value.count) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    var visibleFootprints: [AppFootprint] {
        footprints
            .filter { footprint in
                matches(footprint, filter: filter)
                    && (vendor == nil || footprint.app.vendor == vendor)
                    && (searchText.isEmpty
                        || footprint.app.name.localizedCaseInsensitiveContains(searchText)
                        || footprint.app.vendor?.localizedCaseInsensitiveContains(searchText) == true)
            }
            .sorted { lhs, rhs in
                switch sortOrder {
                case .size:
                    return lhs.totalSize > rhs.totalSize
                case .name:
                    return lhs.app.name.localizedCaseInsensitiveCompare(rhs.app.name) == .orderedAscending
                case .lastUsed:
                    return (lhs.app.lastUsed ?? .distantPast) < (rhs.app.lastUsed ?? .distantPast)
                }
            }
    }
}

/// Copies of apps outside the folders Archify lists, such as one in Downloads
/// or on another disk. They use the same data.
enum OtherCopies {
    static func find(of apps: [InstalledApplication], besides known: Set<String>? = nil) -> [String] {
        let known = Set((known ?? Set(apps.map(\.path))).map(realPath))
        let identifiers = Set(apps.filter { $0.source != .apple }.compactMap { $0.bundleIdentifier?.lowercased() })
        let running = NSWorkspace.shared.runningApplications.filter { app in
            app.bundleIdentifier.map { identifiers.contains($0.lowercased()) } == true && !app.isTerminated
        }.compactMap { $0.bundleURL.map { realPath($0.path) } }
        let registered = identifiers.flatMap { NSWorkspace.shared.urlsForApplications(withBundleIdentifier: $0) }.map { realPath($0.path) }
        return Set(running + registered.filter(isInstalled)).filter { path in
            // A part of an app isn't a copy of it.
            let lower = path.lowercased()
            return lower.hasSuffix(".app") && !lower.contains(".app/") && !known.contains(path)
        }.sorted()
    }

    /// Not in the Trash, in a backup, on a disk image, or one of Archify's
    /// unfinished copies. One of those counts only while it is open.
    static func isInstalled(_ path: String) -> Bool {
        let skipped = ["/.Trash", "/.archify-", "/Backups.backupdb/", "/.timemachine/", "/private/var/folders/"]
        guard !skipped.contains(where: path.contains), FileManager.default.fileExists(atPath: path) else { return false }
        var system = statfs()
        return statfs(path, &system) == 0 && system.f_flags & UInt32(MNT_RDONLY) == 0
    }

    private static func realPath(_ path: String) -> String { TrashPolicy.realPath(path) ?? path }
}
