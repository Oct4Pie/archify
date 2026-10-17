//
//  ApplicationsView.swift
//  archify
//

import AppKit
import SwiftUI

struct ApplicationsView: View {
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
                systemImage: "square.grid.2x2.fill"
            )

            if viewModel.hasScanned {
                Button {
                    viewModel.scan()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .disabled(viewModel.isScanning)
            }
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
                    emphasis: .orange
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
                kind: summary.failed.isEmpty ? .success : .warning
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
            HStack(spacing: 10) {
                ArchifySearchField(placeholder: "Search apps", text: $viewModel.searchText)
                    .frame(maxWidth: 260)

                Picker("Show", selection: $viewModel.filter) {
                    ForEach(ApplicationsViewModel.Filter.allCases, id: \.self) { filter in
                        Text("\(filter.title) (\(viewModel.count(for: filter)))").tag(filter)
                    }
                }
                .frame(width: 210)

                Picker("Developer", selection: $viewModel.vendor) {
                    Text("All Developers").tag(String?.none)
                    Divider()
                    ForEach(viewModel.vendors, id: \.name) { vendor in
                        Text("\(vendor.name) (\(vendor.count))").tag(String?.some(vendor.name))
                    }
                }
                .frame(width: 230)

                Picker("Sort", selection: $viewModel.sortOrder) {
                    ForEach(ApplicationsViewModel.SortOrder.allCases, id: \.self) { order in
                        Text(order.title).tag(order)
                    }
                }
                .frame(width: 150)

                Spacer(minLength: 0)
            }
            .labelsHidden()
        }
    }

    private var appListCard: some View {
        let apps = viewModel.visibleFootprints
        return ArchifyCard(
            title: "\(apps.count) Apps",
            subtitle: "\(FootprintFormat.size(ApplicationsViewModel.totalSize(of: apps))) in total. Open an app to see where its space goes.",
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
    let footprint: AppFootprint
    let isUnused: Bool
    @Binding var isExpanded: Bool
    let isBusy: Bool
    let uninstall: () -> Void
    let reset: () -> Void
    @ObservedObject private var exclusions = Exclusions.shared

    private var isExcluded: Bool {
        exclusions.isExcluded(bundleIdentifier: footprint.app.bundleIdentifier)
    }

    var body: some View {
        ArchifyDisclosure(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 12) {
                details
                ForEach(FootprintCategory.allCases, id: \.self) { category in
                    let items = footprint.items(in: category)
                    if !items.isEmpty {
                        FootprintCategorySection(
                            category: category,
                            items: items,
                            size: footprint.size(of: category)
                        )
                    }
                }
            }
            .padding(.leading, 70)
            .padding(.bottom, 12)
        } label: {
            summary
        }
    }

    private var summary: some View {
        HStack(spacing: 12) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: footprint.app.path))
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 38, height: 38)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(footprint.app.name)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if let version = footprint.app.version {
                        Text(version)
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if isExcluded {
                ArchifyStatusPill(text: "Excluded", systemImage: "hand.raised", color: .secondary)
            }
            if footprint.isIntelOnly {
                ArchifyStatusPill(text: "Intel only", systemImage: "desktopcomputer", color: .orange)
            }
            if !footprint.duplicatePaths.isEmpty {
                ArchifyStatusPill(text: "\(footprint.duplicatePaths.count + 1) copies", systemImage: "square.on.square", color: .purple)
            }

            VStack(alignment: .trailing, spacing: 3) {
                Text(FootprintFormat.size(footprint.totalSize))
                    .font(.subheadline.weight(.semibold))
                    .monospacedDigit()
                if footprint.dataSize > 0 {
                    Text("\(FootprintFormat.size(footprint.dataSize)) data")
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
            .frame(minWidth: 80, alignment: .trailing)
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

    private var details: some View {
        VStack(alignment: .leading, spacing: 6) {
            ArchifyLabeledValue(
                title: "Architectures",
                value: footprint.architectures.isEmpty
                    ? "Unknown"
                    : footprint.architectures.map(UniversalApps.architectureName).joined(separator: ", ")
            )
            if let identifier = footprint.app.bundleIdentifier {
                ArchifyLabeledValue(title: "Identifier", value: identifier)
            }
            if !footprint.duplicatePaths.isEmpty {
                ArchifyLabeledValue(
                    title: "Other copies",
                    value: footprint.duplicatePaths.joined(separator: "\n")
                )
            }
            if footprint.app.source == .apple {
                Text("Apps from Apple are part of macOS, so only the app itself is shown.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                HStack(spacing: 8) {
                    Button("Uninstall…", action: uninstall)
                    if footprint.items.contains(where: { $0.category != .application }) {
                        Button("Reset…", action: reset)
                            .help("Remove this app's caches, logs, and settings, and keep the app.")
                    }
                }
                .buttonStyle(.bordered)
                .disabled(isBusy)
                .padding(.top, 4)
            }
            if footprint.app.source != .apple, let identifier = footprint.app.bundleIdentifier {
                Toggle("Exclude from Optimize Apps and Languages", isOn: Binding(
                    get: { isExcluded },
                    set: { exclude in
                        if exclude {
                            exclusions.exclude(bundleIdentifier: identifier, name: footprint.app.name)
                        } else {
                            exclusions.include(bundleIdentifier: identifier)
                        }
                    }
                ))
                .font(.caption)
                .help("Archify won't remove code for other Macs or languages from this app, or any copy of it.")
            }
        }
    }
}

private struct FootprintCategorySection: View {
    let category: FootprintCategory
    let items: [FootprintItem]
    let size: UInt64

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: category.systemImage)
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
                    .accessibilityHidden(true)
                Text(category.title)
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(FootprintFormat.size(size))
                    .font(.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            ForEach(items) { item in
                FootprintItemRow(item: item)
            }
        }
    }
}

private struct FootprintItemRow: View {
    let item: FootprintItem

    var body: some View {
        HStack(spacing: 8) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: item.path))
                .resizable()
                .frame(width: 18, height: 18)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                Text(item.name)
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(location)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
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
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(item.size == nil ? .orange : .secondary)
                .help(item.size == nil
                      ? "macOS did not allow Archify to read this item."
                      : item.isComplete ? "" : "Part of this item could not be read.")

            Button {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
            } label: {
                Image(systemName: "arrow.right.circle")
            }
            .buttonStyle(.borderless)
            .help("Show in Finder")
            .accessibilityLabel("Show \(item.name) in Finder")
        }
        .padding(.leading, 26)
    }

    private var location: String {
        let parent = URL(fileURLWithPath: item.path).deletingLastPathComponent().path
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return parent.hasPrefix(home + "/") ? "~" + parent.dropFirst(home.count) : parent
    }

    private var sizeText: String {
        guard let size = item.size else { return "No access" }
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

    let control = RunControl()
    /// Folders the scanned apps are in. Only apps directly inside one of
    /// them may be moved to the Trash.
    private var applicationDirectories: [String] = []
    /// Spotlight records when apps are opened. When it has no record for
    /// most apps, it is probably turned off, so a missing date means nothing.
    private var hasUsageRecords = true

    func scan() {
        guard !isScanning else { return }
        isScanning = true
        wasStopped = false
        progress = 0
        currentApp = ""
        control.begin()

        DispatchQueue.global(qos: .userInitiated).async {
            let footprints = self.measureApplications()
            let directories = Set(footprints.map {
                URL(fileURLWithPath: $0.app.path).deletingLastPathComponent().path
            })
            DispatchQueue.main.async {
                self.footprints = footprints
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

    private func measureApplications() -> [AppFootprint] {
        let scanner = AppFootprintScanner()
        let apps = ApplicationDiscovery()
            .discoverApplicationPaths(in: ApplicationDiscovery.defaultRoots())
            .map { scanner.application(atPath: $0) }
        let related = scanner.relatedItems(for: apps)

        // Measure every app and item once, even when several apps share it.
        var paths = apps.map(\.path)
        var seen = Set(paths)
        for item in related.values.joined() where seen.insert(item.path).inserted {
            paths.append(item.path)
        }
        var sizes: [String: (size: UInt64?, isComplete: Bool)] = [:]
        let lock = NSLock()
        var finished = 0
        let queue = OperationQueue()
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = max(1, min(4, ProcessInfo.processInfo.activeProcessorCount))

        for path in paths {
            queue.addOperation {
                // Pausing waits here; canceling keeps what was measured so far.
                guard self.control.checkpoint() else { return }
                let measured = scanner.measure(path: path)
                lock.lock()
                sizes[path] = measured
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
            guard sizes[app.path] != nil else { return nil }
            let architecture = architectures.appTypeAndArchitectures(appPath: app.path)
            return AppFootprint(
                app: app,
                appType: architecture.type,
                architectures: architecture.architectures,
                items: scanner.footprintItems(
                    for: app,
                    related: (related[app.path] ?? []).filter { sizes[$0.path] != nil },
                    sizes: sizes
                )
            )
        }

        let copies = Dictionary(grouping: footprints.compactMap { footprint in
            footprint.app.bundleIdentifier.map { ($0.lowercased(), footprint.app.path) }
        }, by: { $0.0 })
        return footprints.map { footprint in
            var footprint = footprint
            if let id = footprint.app.bundleIdentifier?.lowercased(),
               let paths = copies[id], paths.count > 1 {
                footprint.duplicatePaths = paths.map(\.1).filter { $0 != footprint.app.path }.sorted()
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

    func uninstallReview(for footprint: AppFootprint) -> TrashReview {
        review(
            for: footprint,
            title: "Uninstall \(footprint.app.name)?",
            message: "The app and the data that belongs only to it move to the Trash. Items shared with other apps or matched by name only are not selected.",
            actionTitle: "Move to Trash",
            items: footprint.items,
            preselect: { $0.confidence == .exact }
        )
    }

    func resetReview(for footprint: AppFootprint) -> TrashReview {
        let resettable: Set<FootprintCategory> = [.caches, .logs, .preferences]
        return review(
            for: footprint,
            title: "Reset \(footprint.app.name)?",
            message: "The app's caches, logs, and settings move to the Trash, so it starts fresh the next time you open it. The app itself is kept.",
            actionTitle: "Move to Trash",
            items: footprint.items.filter { $0.category != .application },
            preselect: { $0.confidence == .exact && resettable.contains($0.category) }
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
        let reviewItems = items.map { item in
            let note: String?
            if item.category == .containers || item.category == .applicationSupport {
                note = [item.confidence.note, "May contain your documents."].compactMap { $0 }.joined(separator: " ")
            } else {
                note = item.confidence.note
            }
            return TrashReviewItem.make(
                path: item.path,
                title: item.name,
                detail: "\(item.category.title) · \(item.displayLocation)",
                size: item.size,
                note: note,
                policy: policy,
                isPreselected: preselect(item)
            )
        }
        return TrashReview(
            title: title,
            message: message,
            actionTitle: actionTitle,
            items: reviewItems,
            appPaths: [footprint.app.path],
            policy: policy
        )
    }

    func moveToTrash(_ paths: [String], review: TrashReview) {
        guard !isRemoving, !paths.isEmpty else { return }
        isRemoving = true
        lastSummary = nil
        let sizes = Dictionary(
            review.items.map { ($0.path, $0.size ?? 0) },
            uniquingKeysWith: { first, _ in first }
        )
        TrashAction.run(paths, sizes: sizes, policy: review.policy, quitting: review.appPaths) { summary in
            let moved = Set(summary.moved.map(\.path))
            self.footprints = self.footprints
                .filter { !moved.contains($0.app.path) }
                .map { footprint in
                    var footprint = footprint
                    footprint.items.removeAll { moved.contains($0.path) }
                    return footprint
                }
            self.lastSummary = summary
            self.isRemoving = false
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
