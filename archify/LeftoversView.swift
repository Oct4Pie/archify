//
//  LeftoversView.swift
//  archify
//

import AppKit
import SwiftUI

struct LeftoversView: View {
    @EnvironmentObject var viewModel: LeftoversViewModel
    @State private var showConfirmation = false
    /// What the person is asked about, which is what moves.
    @State private var plan: CleanupPlan?
    @State private var expanded: Set<String> = []

    var body: some View {
        ArchifyPage(fillsHeight: showsActionBar) {
            header

            Picker("Cleanup category", selection: $viewModel.kind) {
                ForEach(LeftoversViewModel.Kind.allCases, id: \.self) { kind in
                    Text(kind.title).tag(kind)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .disabled(viewModel.isBusy)

            if let summary = viewModel.lastSummary {
                TrashNotice(summary: summary)
            }

            if viewModel.isBusy {
                ArchifyProgressCard(
                    title: viewModel.isRemoving ? "Moving to the Trash…" : viewModel.kind.searchingTitle,
                    detail: viewModel.moving?.title ?? "",
                    progress: viewModel.moving?.fraction,
                    work: viewModel.isRemoving ? viewModel.moving : viewModel.searching,
                    control: viewModel.isRemoving ? viewModel.control : nil
                )
            } else if let problem = viewModel.problem {
                ArchifyNotice(title: problem.title, message: problem.message, kind: .warning)
            } else if !viewModel.hasScanned(viewModel.kind) {
                introCard
            } else {
                switch viewModel.kind {
                case .leftovers:
                    if viewModel.spotlightIsOff {
                        ArchifyNotice(
                            title: "Spotlight found no apps",
                            message: "Archify checked the apps in Applications and the apps macOS knows about, but may have missed apps stored elsewhere. Nothing is selected for you. Look closely before you move anything.",
                            kind: .warning
                        )
                    }
                    leftoversCard
                case .installers: installersCard
                case .developer: developerCard
                case .caches: cachesCard
                }
            }
        }
        .archifyActionBar(isShown: showsActionBar) {
            actionBar
        }
        .confirmationDialog(
            viewModel.selectedCount == 1
                ? "Move 1 item to the Trash?"
                : "Move \(viewModel.selectedCount) items to the Trash?",
            isPresented: $showConfirmation,
            titleVisibility: .visible
        ) {
            Button(plan?.quitting.isEmpty != false ? "Move to Trash" : "Quit and Move to Trash", role: .destructive) {
                if let plan { viewModel.moveToTrash(plan) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(plan?.explanation ?? "")
        }
    }

    private var showsActionBar: Bool {
        guard !viewModel.isBusy, viewModel.problem == nil, viewModel.hasScanned(viewModel.kind) else {
            return false
        }
        switch viewModel.kind {
        case .leftovers: return !viewModel.leftovers.isEmpty
        case .installers: return !viewModel.installers.isEmpty
        case .developer: return !viewModel.developerFiles.isEmpty
        case .caches: return !viewModel.caches.isEmpty
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            ArchifyPageHeader(
                title: "Cleanup",
                subtitle: "Review leftover files, installers, developer files, caches and logs.",
                tone: UtilityType.leftovers.tone
            )

            if viewModel.hasScanned(viewModel.kind) || viewModel.problem != nil {
                Button {
                    viewModel.scan()
                } label: {
                    Label("Search Again", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .disabled(viewModel.isBusy)
            }
        }
    }

    private var introCard: some View {
        ArchifyCard {
            VStack(spacing: 14) {
                Image(systemName: viewModel.kind.systemImage)
                    .font(.system(size: 34))
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                Text(viewModel.kind.introTitle)
                    .font(.headline)
                Text(viewModel.kind.explanation)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 480)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    viewModel.scan()
                } label: {
                    Label("Search", systemImage: "magnifyingglass")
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

    private var actionBar: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(viewModel.selectedCount == 0
                     ? "Nothing selected"
                     : "\(FootprintFormat.size(viewModel.selectedSize)) selected")
                    .font(.headline)
                    .monospacedDigit()
                Text(viewModel.selectedCount == 0
                     ? "Click items in the list to select them."
                     : "\(viewModel.selectedCount) \(viewModel.selectedCount == 1 ? "item" : "items"). Space may free up when you empty the Trash.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            Menu("Select") {
                Button("Recommended") { viewModel.selectRecommended() }
                Button(viewModel.hasPossibleDocuments ? "All Except Possible Documents" : "All") { viewModel.selectAll() }
                Button("None") { viewModel.selectNone() }
            }
            .fixedSize()

            Button(role: .destructive) {
                plan = viewModel.plan(for: viewModel.kind)
                showConfirmation = plan != nil
            } label: {
                Label("Move to Trash…", systemImage: "trash")
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .controlSize(.large)
            .disabled(viewModel.selectedCount == 0)
        }
    }

    private var leftoversCard: some View {
        let count = viewModel.leftovers.count
        return ArchifyCard(
            title: count == 1 ? "1 group of possible leftovers" : "\(count) groups of possible leftovers",
            subtitle: "\(FootprintFormat.size(viewModel.leftovers.reduce(0) { $0 + $1.size })) in total. Open one to see its files.",
            systemImage: "puzzlepiece.extension"
        ) {
            if viewModel.leftovers.isEmpty {
                ArchifyEmptyState(title: "No leftovers found", message: "Archify found no matches in the folders it could check.", systemImage: "checkmark.circle")
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Label("Check that you no longer need these files.", systemImage: "checkmark.shield")
                        ArchifyInfoButton(
                            title: "What's selected",
                            message: "Archify lists data in your Library that it couldn't match to an installed app. "
                                + "Only likely leftovers are selected for you. "
                                + "Files marked with a caution may still be used, for example by a command-line tool or another app from the same developer, so check them before you remove them. "
                                + "Right-click a row and choose Ignore to stop listing it."
                        )
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)

                    selectAllRow
                    ArchifyRowList(data: viewModel.leftovers, fills: true, isFixed: true) { group in
                        leftoverRow(group)
                    }
                }
            }
        }
    }

    private func leftoverRow(_ group: LeftoverGroup) -> some View {
        let isExpanded = Binding(
            get: { expanded.contains(group.id) },
            set: { if $0 { expanded.insert(group.id) } else { expanded.remove(group.id) } }
        )
        return HStack(alignment: .top, spacing: 10) {
            selectionButton(group.id, label: group.identifier)
                .padding(.top, 10)
            ArchifyDisclosure(isExpanded: isExpanded) {
                ArchifyRowList(data: group.items) { item in
                    FootprintItemRow(item: item, detail: "\(item.category.title) · \(item.displayLocation)")
                }
                .padding(.leading, 18)
                .padding(.bottom, 10)
            } label: {
                HStack(spacing: 10) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: group.items.first?.path ?? ""))
                        .resizable()
                        .frame(width: 28, height: 28)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(group.identifier)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                        Text(([group.items.count == 1 ? "1 item" : "\(group.items.count) items"] + group.cautions.dropFirst()).joined(separator: " · "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    if let caution = group.cautions.first {
                        ArchifyStatusPill(text: caution, systemImage: "exclamationmark.circle", color: .orange)
                    }
                    Text(FootprintFormat.size(group.size))
                        .font(.subheadline.weight(.semibold))
                        .monospacedDigit()
                }
                .padding(.vertical, 8)
            }
        }
        .contextMenu {
            Button("Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting(group.items.map { URL(fileURLWithPath: $0.path) })
            }
            Button("Ignore") {
                viewModel.ignore(group)
            }
            .help("Don't list these files again. You can list them again in Settings.")
        }
    }

    private var installersCard: some View {
        let count = viewModel.installers.count
        return ArchifyCard(
            title: count == 1 ? "1 installer" : "\(count) installers",
            subtitle: "\(FootprintFormat.size(viewModel.installers.reduce(0) { $0 + $1.size })) in Downloads and on the Desktop. Archify compares only their names with your apps, so nothing is selected for you.",
            systemImage: "externaldrive"
        ) {
            if !viewModel.unreadFolders.isEmpty {
                ArchifyNotice(
                    title: "Some folders couldn't be checked",
                    message: "Archify isn't allowed to look in \(ListFormatter.localizedString(byJoining: viewModel.unreadFolders.prefix(3).map(\.abbreviatedPath))). "
                        + "Allow it in System Settings > Privacy & Security > Files and Folders, then search again.",
                    kind: .warning
                )
            }
            if viewModel.installers.isEmpty, !viewModel.unreadFolders.isEmpty {
                ArchifyEmptyState(title: "No installers in the other folders", message: "The folders Archify could check have no disk images or installer packages.", systemImage: "externaldrive")
            } else if viewModel.installers.isEmpty {
                ArchifyEmptyState(title: "No installers found", message: "Downloads and the Desktop have no disk images or installer packages.", systemImage: "checkmark.circle")
            } else {
                selectAllRow
                ArchifyRowList(data: viewModel.installers, fills: true, isFixed: true) { installer in
                    installerRow(installer)
                }
            }
        }
    }

    private func installerRow(_ installer: InstallerFile) -> some View {
        HStack(spacing: 10) {
            selectionButton(installer.id, label: installer.name)
            Image(nsImage: NSWorkspace.shared.icon(forFile: installer.path))
                .resizable()
                .frame(width: 28, height: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(installer.name)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(installerDetail(installer))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .help(installer.path)
            Spacer(minLength: 8)
            if let app = installer.installedApp {
                ArchifyStatusPill(text: "Named like \(app), which you have", systemImage: "app", color: .secondary)
            }
            Text(FootprintFormat.size(installer.size))
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .onTapGesture {
            viewModel.setSelected(installer.id, !viewModel.selection.contains(installer.id))
        }
        .contextMenu {
            Button("Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: installer.path)])
            }
        }
    }

    private var developerCard: some View {
        let count = viewModel.developerFiles.count
        return ArchifyCard(
            title: count == 1 ? "1 developer folder" : "\(count) developer folders",
            subtitle: "\(FootprintFormat.size(viewModel.developerFiles.reduce(0) { $0 + ($1.size ?? 0) })) in total. Keep any archives you need. Tools can rebuild many of the other files.",
            systemImage: "hammer"
        ) {
            if viewModel.developerFiles.isEmpty {
                ArchifyEmptyState(title: "No developer files found", message: "Archify found no matches in the folders it could check.", systemImage: "checkmark.circle")
            } else {
                selectAllRow
                ArchifyRowList(data: viewModel.developerFiles, fills: true, isFixed: true) { file in
                    developerRow(file)
                }
            }
        }
    }

    private func developerRow(_ file: DeveloperFile) -> some View {
        HStack(spacing: 10) {
            selectionButton(file.id, label: file.title)
            Image(nsImage: NSWorkspace.shared.icon(forFile: file.path))
                .resizable()
                .frame(width: 28, height: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(file.title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(file.explanation)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .help(file.path)
            Spacer(minLength: 8)
            if let caution = file.caution {
                ArchifyStatusPill(text: caution, systemImage: "exclamationmark.circle", color: .orange)
            }
            Text(file.size.map { (file.isComplete ? "" : "≥ ") + FootprintFormat.size($0) } ?? "No access")
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .onTapGesture {
            viewModel.setSelected(file.id, !viewModel.selection.contains(file.id))
        }
        .contextMenu {
            Button("Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: file.path)])
            }
        }
    }

    private var cachesCard: some View {
        let count = viewModel.caches.count
        return ArchifyCard(
            title: count == 1 ? "1 group of caches and logs" : "\(count) groups of caches and logs",
            subtitle: "\(FootprintFormat.size(viewModel.size(of: .caches))) available to select. Check the marked items. Some files may be the only copy.",
            systemImage: LeftoversViewModel.Kind.caches.systemImage
        ) {
            if viewModel.caches.isEmpty {
                ArchifyEmptyState(title: "No caches found", message: "Archify found no matching groups of 1 MB or more.", systemImage: "checkmark.circle")
            } else {
                selectAllRow
                ArchifyRowList(data: viewModel.caches, fills: true, isFixed: true) { cacheRow($0) }
            }
        }
    }

    private func cacheRow(_ cache: AppCache) -> some View {
        let parts = [("Cache", cache.caches), ("Logs", cache.logs)].filter { $0.1 > 0 }
        return HStack(spacing: 10) {
            selectionButton(cache.id, label: cache.name)
                .disabled(!cache.canSelect)
                .opacity(cache.canSelect ? 1 : 0.35)
                .help(cache.canSelect ? "" : "Something that Archify can't quit is using these files.")
            Image(nsImage: NSWorkspace.shared.icon(forFile: cache.appPath ?? cache.paths[0]))
                .resizable()
                .frame(width: 28, height: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(cache.name)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text((parts.count == 1 ? parts[0].0 : parts.map { "\($0.0) \(FootprintFormat.size($0.1))" }.joined(separator: ", "))
                     + cache.cautions.dropFirst().map { " · " + $0 }.joined())
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .help(cache.paths.joined(separator: "\n"))
            Spacer(minLength: 8)
            if let caution = cache.cautions.first {
                ArchifyStatusPill(text: caution, systemImage: "exclamationmark.circle", color: .orange)
            }
            Text(FootprintFormat.size(cache.size))
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .onTapGesture { viewModel.setSelected(cache.id, !viewModel.selection.contains(cache.id)) }
        .contextMenu {
            Button("Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting(cache.paths.map { URL(fileURLWithPath: $0) })
            }
        }
    }

    private func installerDetail(_ installer: InstallerFile) -> String {
        let folder = URL(fileURLWithPath: installer.path).deletingLastPathComponent().path
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let location = folder.hasPrefix(home + "/") ? "~" + folder.dropFirst(home.count) : folder
        guard let modified = installer.modified else { return location }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return "\(location) · Modified \(formatter.localizedString(for: modified, relativeTo: Date()))"
    }

    /// Above each list, in line with the boxes of its rows.
    private var selectAllRow: some View {
        let list = viewModel.listSelection, leftOut = list.leftOut.count
        return HStack(spacing: 10) {
            Button { viewModel.toggleAll() } label: {
                HStack(spacing: 10) {
                    ArchifySelectionMark(isSelected: list.state == .all, isMixed: list.state == .some)
                    Text("Select All").font(.subheadline.weight(.medium))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(list.toggled == list.selected)
            .accessibilityValue(list.state == .all ? "Selected" : list.state == .some ? "\(list.selected.count) of \(list.all.count) selected" : "Not selected")
            Spacer(minLength: 8)
            if leftOut > 0 {
                Text(leftOut == 1 ? "1 that may hold documents isn't selected." : "\(leftOut) that may hold documents aren't selected.")
                    .font(.caption)
                    .foregroundStyle(Color.primary.opacity(0.78))
                Button(leftOut == 1 ? "Select It Too" : "Select Them Too") { viewModel.selectEverything() }
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 14)
    }

    private func selectionButton(_ id: String, label: String) -> some View {
        let isSelected = viewModel.selection.contains(id)
        return Button {
            viewModel.setSelected(id, !isSelected)
        } label: {
            ArchifySelectionMark(isSelected: isSelected)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityValue(isSelected ? "Selected" : "Not selected")
    }
}

final class LeftoversViewModel: ObservableObject {
    enum Kind: CaseIterable {
        case leftovers
        case installers
        case developer
        case caches

        var title: String {
            switch self {
            case .leftovers: return "Leftover Files"
            case .installers: return "Installers"
            case .developer: return "Developer Files"
            case .caches: return "Caches and Logs"
            }
        }

        var introTitle: String {
            switch self {
            case .leftovers: return "Find files from apps you removed"
            case .installers: return "Find installers you no longer need"
            case .developer: return "Find developer files"
            case .caches: return "Find caches and logs"
            }
        }

        var searchingTitle: String {
            switch self {
            case .leftovers: return "Looking for leftover files…"
            case .installers: return "Looking for installers…"
            case .developer: return "Looking for developer files…"
            case .caches: return "Looking for caches and logs…"
            }
        }

        var systemImage: String {
            switch self {
            case .leftovers: return "puzzlepiece.extension"
            case .installers: return "externaldrive"
            case .developer: return "hammer"
            case .caches: return "arrow.triangle.2.circlepath"
            }
        }

        var explanation: String {
            switch self {
            case .leftovers:
                return "Apps can leave settings, caches and data behind when you move them to the Trash. Archify lists data in your Library that it couldn't match to an installed app. Nothing is changed until you choose."
            case .installers:
                return "Archify looks in Downloads and on the Desktop for disk images and installer packages. macOS may ask whether Archify can access these folders."
            case .developer:
                return "Review build files, downloads and archives in your home folder. Tools can rebuild many files, but archives may be your only copies."
            case .caches:
                return "Apps can rebuild most caches. Logs and saved website data may be your only copies. Open apps must quit before their files can move."
            }
        }
    }

    struct Problem {
        let title: String
        let message: String
    }

    @Published var kind: Kind = .leftovers {
        didSet { if kind != oldValue { problem = nil } }
    }
    @Published private(set) var leftovers: [LeftoverGroup] = []
    @Published private(set) var installers: [InstallerFile] = []
    /// Where the last search for installers wasn't allowed to look.
    @Published private(set) var unreadFolders: [String] = []
    @Published private(set) var developerFiles: [DeveloperFile] = []
    @Published private(set) var caches: [AppCache] = []
    /// Each tab keeps its own selection, so switching tabs never changes
    /// what the person picked.
    @Published private var selections: [Kind: Set<String>] = [:]
    private(set) var selection: Set<String> {
        get { selections[kind] ?? [] }
        set { selections[kind] = newValue }
    }
    @Published private(set) var isScanning = false
    @Published private(set) var isRemoving = false
    /// How far the move is, over all the plans it has.
    @Published private(set) var moving: TrashWork?
    @Published private(set) var searching: SearchWork?
    private var before: (finished: Int, size: UInt64, count: Int, started: Date)?
    @Published private(set) var problem: Problem?
    @Published private(set) var lastSummary: TrashSummary?
    /// The last search for leftovers ran without Spotlight.
    @Published private(set) var spotlightIsOff = false
    private var scanned: Set<Kind> = []
    /// What to do when the scan that is running ends.
    private var next: (() -> Void)?
    private var installerDirectories: [String] = []
    /// What each scan listed, and when it started.
    private var reviewed: [Kind: [String: ReviewedItem]] = [:]
    private var scanDates: [Kind: Date] = [:]
    let control = RunControl()

    var isBusy: Bool { isScanning || isRemoving }

    func hasScanned(_ kind: Kind) -> Bool { scanned.contains(kind) }

    func scan() { scan([kind]) }

    /// Lets the kind being scanned finish, and skips the rest.
    func cancelScan() { next = nil }

    /// Scans one kind after another, then calls `completion`.
    func scan(_ kinds: [Kind], completion: (() -> Void)? = nil) {
        guard !isBusy, let kind = kinds.first else {
            completion?()
            return
        }
        next = { [weak self] in
            self?.next = nil
            self?.scan(Array(kinds.dropFirst()), completion: completion)
        }
        isScanning = true
        problem = nil
        lastSummary = nil
        let ignored = Exclusions.shared.ignoredLeftoverIdentifiers
        let started = Date()
        searching = SearchWork(started: started)

        DispatchQueue.global(qos: .userInitiated).async {
            switch kind {
            case .leftovers:
                let discovered = ApplicationDiscovery()
                    .discoverApplicationPaths(in: ApplicationDiscovery.defaultRoots())
                let known = KnownApplications.find(including: discovered)
                var identifiers = known.identifiers
                for app in NSWorkspace.shared.runningApplications {
                    if let id = app.bundleIdentifier { identifiers.insert(id.lowercased()) }
                }
                let groups = LeftoverScanner().leftovers(
                    knownIdentifiers: identifiers,
                    isInstalled: { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil }
                ).filter { !ignored.contains($0.identifier.lowercased()) }
                let reviewed = ReviewedItem.all(groups.flatMap { $0.items.map(\.path) })
                DispatchQueue.main.async {
                    self.leftovers = groups
                    self.spotlightIsOff = !known.includesSpotlight
                    self.finishScan(.leftovers, reviewed: reviewed, started: started)
                }
            case .installers:
                let names = ApplicationDiscovery()
                    .discoverApplicationPaths(in: ApplicationDiscovery.defaultRoots())
                    .map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent }
                let scanner = InstallerScanner()
                let directories = scanner.directories().map(\.path)
                let files = scanner.installers(installedAppNames: names)
                let unread = scanner.unreadDirectories().map(\.path)
                let reviewed = ReviewedItem.all(files.map(\.path))
                DispatchQueue.main.async {
                    self.installers = files
                    self.unreadFolders = unread
                    self.installerDirectories = directories
                    self.finishScan(.installers, reviewed: reviewed, started: started)
                }
            case .developer:
                let files = DeveloperFileScanner().files(isRunning: { identifier in
                    identifier == "com.apple.dt.Xcode"
                        ? DeveloperFileScanner.isXcodeOrBuildRunning()
                        : !NSRunningApplication.runningApplications(withBundleIdentifier: identifier).isEmpty
                })
                let reviewed = ReviewedItem.all(files.map(\.path))
                DispatchQueue.main.async {
                    self.developerFiles = files
                    self.finishScan(.developer, reviewed: reviewed, started: started)
                }
            case .caches:
                let caches = Self.cacheScanner().caches()
                let reviewed = ReviewedItem.all(caches.flatMap(\.paths))
                DispatchQueue.main.async {
                    self.caches = caches
                    self.finishScan(.caches, reviewed: reviewed, started: started)
                }
            }
        }
    }

    private static func cacheScanner() -> AppCacheScanner {
        // The copy macOS would open may not be the one using these files.
        var running: [String: String] = [:]
        for app in NSWorkspace.shared.runningApplications where !app.isTerminated {
            if let id = app.bundleIdentifier, let path = app.bundleURL?.path { running[id.lowercased()] = path }
        }
        return AppCacheScanner(
            includesContainers: SpaceMapViewModel.checkFullDiskAccess(),
            appPath: { name in
                if let path = running[name.lowercased()] { return path }
                if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: name) { return app.path }
                let path = "/Applications/\(name).app"
                return !name.contains("/") && FileManager.default.fileExists(atPath: path) ? path : nil
            },
            isRunning: RunningApplications.isRunning
        )
    }

    private func finishScan(_ kind: Kind, reviewed: [String: ReviewedItem], started: Date) {
        self.reviewed[kind] = reviewed
        scanDates[kind] = started
        scanned.insert(kind)
        selections[kind] = recommended(for: kind)
        isScanning = false
        searching = nil
        next?()
    }

    private func recommended(for kind: Kind) -> Set<String> {
        switch kind {
        case .leftovers:
            // Without Spotlight, an app outside the searched folders may
            // still use what is listed, so nothing is picked for the person.
            return spotlightIsOff ? [] : Set(leftovers.filter(\.isRecommended).map(\.id))
        case .installers:
            return []
        case .developer:
            return Set(developerFiles.filter(\.isRecommended).map(\.id))
        case .caches:
            return Set(caches.filter(\.isRecommended).map(\.id))
        }
    }

    private var allIDs: [String] {
        switch kind {
        case .leftovers: return leftovers.map(\.id)
        case .installers: return installers.map(\.id)
        case .developer: return developerFiles.map(\.id)
        case .caches: return caches.filter(\.canSelect).map(\.id)
        }
    }

    func setSelected(_ id: String, _ isSelected: Bool) {
        if isSelected, allIDs.contains(id) { selection.insert(id) } else { selection.remove(id) }
    }

    /// Listed with a warning that it may hold documents. Selecting all of
    /// the list leaves them out, until the person selects them as well.
    private var possibleDocuments: Set<String> {
        switch kind {
        case .leftovers: return Set(leftovers.filter(\.mayHoldDocuments).map(\.id))
        case .caches: return Set(caches.filter(\.mayHoldDocuments).map(\.id))
        case .installers, .developer: return []
        }
    }

    var hasPossibleDocuments: Bool { !possibleDocuments.isEmpty }

    var listSelection: ListSelection { ListSelection(all: Set(allIDs), careful: possibleDocuments, selected: selection) }
    func toggleAll() { selection = listSelection.toggled }
    func selectEverything() { selection = Set(allIDs) }
    func selectAll() { selection = Set(allIDs).subtracting(possibleDocuments) }
    func selectRecommended() { selection = recommended(for: kind) }
    func selectNone() { selection = [] }

    /// Stops listing the group, in this and future searches.
    func ignore(_ group: LeftoverGroup) {
        guard !isBusy else { return }
        Exclusions.shared.ignoreLeftover(group.identifier)
        leftovers.removeAll { $0.id == group.id }
        selection.remove(group.id)
    }

    var selectedCount: Int { selection.count }

    var selectedSize: UInt64 {
        let selection = selections[kind] ?? []
        return sizes(of: kind).filter { selection.contains($0.id) }.reduce(0) { $0 + $1.size }
    }

    /// What can be selected.
    func size(of kind: Kind) -> UInt64 { sizes(of: kind).reduce(0) { $0 + $1.size } }

    private func sizes(of kind: Kind) -> [(id: String, size: UInt64)] {
        switch kind {
        case .leftovers: return leftovers.map { ($0.id, $0.size) }
        case .installers: return installers.map { ($0.id, $0.size) }
        case .developer: return developerFiles.map { ($0.id, $0.size ?? 0) }
        case .caches: return caches.filter(\.canSelect).map { ($0.id, $0.size) }
        }
    }

    /// App and developer caches listed among the leftovers as well.
    var cachesAmongLeftovers: UInt64 {
        let listed = Set(leftovers.flatMap { $0.items.map(\.path) })
        let apps = caches.filter(\.canSelect).flatMap(\.items).filter { OverviewModel.holds(listed, $0.path) }
        let tools = developerFiles.filter { OverviewModel.holds(listed, $0.path) }
        return apps.reduce(0) { $0 + $1.size } + tools.reduce(0) { $0 + ($1.size ?? 0) }
    }

    /// Everything listed, whether selected or not.
    var listedPaths: [String] {
        leftovers.flatMap { $0.items.map(\.path) } + installers.map(\.path) + developerFiles.map(\.path) + caches.flatMap(\.paths)
    }

    // MARK: Moving

    /// What moving the selection means right now.
    ///
    /// - Parameter onlyRecommended: Leaves out what needs a closer look.
    func plan(for kind: Kind, onlyRecommended: Bool = false) -> CleanupPlan? {
        let chosen = onlyRecommended ? (selections[kind] ?? []).intersection(recommended(for: kind)) : selections[kind] ?? []
        guard scanned.contains(kind), let started = scanDates[kind], !chosen.isEmpty else { return nil }
        var entries: [CleanupPlan.Entry] = []
        var documents = Set<String>()
        let policy: TrashPolicy
        switch kind {
        case .leftovers:
            let groups = leftovers.filter { chosen.contains($0.id) }
            entries = groups.map { group in
                .init(id: group.id, title: group.identifier, size: group.size, cautions: Array(group.cautions.dropFirst(group.mayHoldDocuments ? 1 : 0)),
                      mayHoldDocuments: group.mayHoldDocuments, sizes: group.items.map { ($0.path, $0.size ?? 0) })
            }
            documents = Set(groups.flatMap(\.items).filter(\.mayHoldDocuments).map(\.path))
            let scanner = LeftoverScanner()
            policy = TrashPolicy(
                allowedDirectories: scanner.locations.map(\.directory.path) + [scanner.launchAgentsDirectory.path]
            )
        case .installers:
            entries = installers.filter { chosen.contains($0.id) }.map {
                .init(id: $0.id, title: $0.name, size: $0.size, sizes: [($0.path, $0.size)])
            }
            policy = TrashPolicy(allowedDirectories: installerDirectories)
        case .developer:
            entries = developerFiles.filter { chosen.contains($0.id) }.map {
                .init(id: $0.id, title: $0.title, size: $0.size ?? 0, cautions: [$0.caution].compactMap { $0 }, sizes: [($0.path, $0.size ?? 0)])
            }
            policy = TrashPolicy(allowedDirectories: DeveloperFileScanner().allowedDirectories)
        case .caches:
            let caches = caches.filter { chosen.contains($0.id) && $0.canSelect }
            entries = caches.map { cache in
                // The question says that open apps quit.
                .init(id: cache.id, title: cache.name, size: cache.size, cautions: cache.state == .open ? [] : Array(cache.cautions.dropFirst(cache.mayHoldDocuments ? 1 : 0)),
                      mayHoldDocuments: cache.mayHoldDocuments, sizes: cache.items.map { ($0.path, $0.size) }, appToQuit: cache.state == .open ? cache.appPath : nil)
            }
            documents = Set(caches.flatMap(\.items).filter(\.mayHoldDocuments).map(\.path))
            policy = TrashPolicy(allowedDirectories: Self.cacheScanner().allowedDirectories(for: caches))
        }
        return entries.isEmpty ? nil : CleanupPlan(kind: kind, scannedAt: started, entries: entries, policy: policy, reviewed: reviewed[kind] ?? [:], knownDocuments: documents)
    }

    /// How many of the selected things need a closer look first.
    func selectedCautions(_ kinds: [Kind]) -> Int {
        kinds.reduce(0) { $0 + (selections[$1] ?? []).subtracting(recommended(for: $1)).count }
    }

    /// Why things in the plan have to stay, now that they are about to move.
    private func check(_ plan: CleanupPlan) -> ([String]) -> [String: String] {
        // Free Up can wait for a merge while Cleanup runs a new search.
        // The new list may no longer say which app owns an old selection.
        let started = plan.scannedAt
        guard scanDates[plan.kind] == started else {
            return { paths in Dictionary(paths.map { ($0, ReviewedItem.changedMessage) }, uniquingKeysWith: { first, _ in first }) }
        }
        let groups = leftovers, caches = caches
        let builds = Set(developerFiles.filter { $0.belongsToXcode && $0.isRecommended }.map(\.path))
        return { paths in
            var refused: [String: String] = [:]
            func refuse(_ paths: [String], _ reason: String) { paths.forEach { refused[$0] = reason } }
            let found = AppCacheScanner.look(at: paths)
            refuse(Array(found.inUse), "Something is using it right now.")
            // The person agreed to what was there when it was listed.
            refuse(Array(found.mayHoldDocuments.subtracting(plan.knownDocuments)), Self.newDocumentsMessage)
            switch plan.kind {
            case .leftovers:
                // An app may have been installed or opened since the search.
                for group in groups where group.items.contains(where: { paths.contains($0.path) }) && Self.isInUse(group) {
                    refuse(group.items.map(\.path), "An app that uses it is installed or open now.")
                }
                let date = Date()
                for path in paths where refused[path] == nil {
                    guard let item = groups.lazy.flatMap(\.items).first(where: { $0.path == path }) else {
                        refuse([path], ReviewedItem.changedMessage)
                        continue
                    }
                    let now = AppFootprintScanner().inspect(path: path, category: item.category)
                    if let modified = now.modified, modified > started, modified <= date { refuse([path], ReviewedItem.changedMessage) }
                    if let reason = item.concern(now) { refuse([path], reason) }
                }
            case .developer:
                if !builds.isDisjoint(with: paths), DeveloperFileScanner.isXcodeOrBuildRunning() {
                    refuse(Array(builds), "Xcode or a build is running now.")
                }
            case .caches:
                let running = Set(NSWorkspace.shared.runningApplications.filter { !$0.isTerminated }.compactMap { $0.bundleIdentifier?.lowercased() })
                for cache in caches where !Set(cache.paths).isDisjoint(with: paths) {
                    let id = cache.appPath.flatMap { ApplicationBundleInfo.infoDictionary(ofApplication: $0)?["CFBundleIdentifier"] as? String }
                    if running.contains(cache.id.lowercased()) || id.map({ running.contains($0.lowercased()) }) == true
                        || cache.appPath.map(RunningApplications.isRunning) == true {
                        refuse(cache.paths, "\(cache.name) is open now.")
                    }
                }
            case .installers: break
            }
            return refused.filter { paths.contains($0.key) }
        }
    }

    static let newDocumentsMessage =
        "It may hold documents or website data by now, so it was left alone. Scan again to see what is in it."

    /// An app with the group's identifier is installed or open now.
    private static func isInUse(_ group: LeftoverGroup) -> Bool {
        if LeftoverScanner.isRegistered(group.identifier, isInstalled: {
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil
        }) {
            return true
        }
        let running = Set(NSWorkspace.shared.runningApplications.compactMap { $0.bundleIdentifier?.lowercased() })
        return LeftoverScanner.isKnown(group.identifier, known: running)
    }

    /// Moves what is in the plans, one after another.
    func moveToTrash(_ plans: [CleanupPlan], completion: @escaping ([TrashSummary]) -> Void) {
        let started = Date()
        func move(_ rest: ArraySlice<CleanupPlan>, _ summaries: [TrashSummary]) {
            guard let first = rest.first, summaries.last?.wasCanceled != true else {
                before = nil
                completion(summaries)
                return
            }
            before = (plans.prefix(rest.startIndex).reduce(0) { $0 + $1.paths.count }, summaries.reduce(0) { $0 + $1.freed }, plans.reduce(0) { $0 + $1.paths.count }, started)
            moveToTrash(first) { move(rest.dropFirst(), summaries + ($0.map { [$0] } ?? [])) }
        }
        move(plans[...], [])
    }

    /// `completion` gets nothing when Archify was busy.
    func moveToTrash(_ plan: CleanupPlan, completion: ((TrashSummary?) -> Void)? = nil) {
        guard !isBusy else {
            completion?(nil)
            return
        }
        isRemoving = true
        lastSummary = nil
        control.begin()
        TrashAction.run(
            plan.paths, reviewed: plan.reviewed, sizes: plan.sizes, policy: plan.policy,
            quitting: plan.quitting, control: control, check: check(plan),
            progress: { work in
                self.moving = self.before.map { work?.following($0.finished, size: $0.size, of: $0.count, since: $0.started) } ?? work
            }
        ) { summary in
            self.remove(Set(summary.moved.map(\.path)))
            self.lastSummary = summary
            self.control.finish()
            self.isRemoving = false
            completion?(summary)
        }
    }

    /// What another page moved since the scan.
    func drop(_ gone: Set<String>) {
        guard !isBusy, !gone.isEmpty else { return }
        remove(gone)
    }

    /// What is left of a group is what didn't move.
    private func remove(_ moved: Set<String>) {
        leftovers = leftovers.compactMap { $0.without(moved) }
        installers.removeAll { moved.contains($0.path) }
        developerFiles.removeAll { moved.contains($0.path) }
        caches = caches.compactMap { $0.without(moved) }
        // An app can have the same ID in Leftover Files and Caches and Logs.
        for kind in Kind.allCases {
            let left = sizes(of: kind).map(\.id)
            selections[kind]?.formIntersection(left)
        }
    }
}

/// What one move to the Trash covers, fixed when the person is asked about
/// it. Choosing something else in the meantime doesn't change it.
struct CleanupPlan {
    struct Entry {
        let id: String
        let title: String
        let size: UInt64
        var cautions: [String] = []
        /// Said on its own, whatever else there is to say.
        var mayHoldDocuments = false
        let sizes: [(path: String, size: UInt64)]
        var appToQuit: String?

        /// With only some of its files. Nil when none are left.
        func keeping(_ isKept: (String) -> Bool) -> Entry? {
            let sizes = sizes.filter { isKept($0.path) }
            guard sizes.count < self.sizes.count else { return self }
            return sizes.isEmpty ? nil : Entry(
                id: id, title: title, size: sizes.reduce(0) { $0 + $1.size }, cautions: cautions,
                mayHoldDocuments: mayHoldDocuments, sizes: sizes, appToQuit: appToQuit
            )
        }
    }

    let kind: LeftoversViewModel.Kind
    let scannedAt: Date
    let entries: [Entry]
    let policy: TrashPolicy
    let reviewed: [String: ReviewedItem]
    /// Listed with a warning that they may hold documents.
    let knownDocuments: Set<String>

    /// Nil when nothing is left.
    func with(_ entries: [Entry]) -> CleanupPlan? {
        entries.isEmpty ? nil : CleanupPlan(kind: kind, scannedAt: scannedAt, entries: entries, policy: policy, reviewed: reviewed, knownDocuments: knownDocuments)
    }

    var paths: [String] { entries.flatMap { $0.sizes.map(\.path) } }
    var sizes: [String: UInt64] {
        Dictionary(entries.flatMap { $0.sizes.map { ($0.path, $0.size) } }, uniquingKeysWith: { first, _ in first })
    }
    var size: UInt64 { entries.reduce(0) { $0 + $1.size } }
    var quitting: [String] { entries.compactMap(\.appToQuit) }

    var explanation: String {
        var parts = ["\(entries.count == 1 ? "It takes" : "They take") \(FootprintFormat.size(size))."]
        let documents = entries.filter(\.mayHoldDocuments).map(\.title)
        if !documents.isEmpty {
            let names = documents.count > 8 ? documents.prefix(7) + ["\(documents.count - 7) more marked in the list"] : documents[...]
            parts.append("\(ListFormatter.localizedString(byJoining: Array(names))) may hold documents or what websites saved, and this may be the only copy.")
        }
        let open = entries.filter { $0.appToQuit != nil }.map(\.title)
        if !open.isEmpty { parts.append("\(ListFormatter.localizedString(byJoining: open)) will quit first.") }
        let careful = entries.filter { !$0.cautions.isEmpty }
        parts += careful.prefix(4).map { entry in
            "\(entry.title): " + entry.cautions.map { $0.prefix(1).lowercased() + $0.dropFirst() }.joined(separator: ", ") + "."
        }
        if careful.count > 4 { parts.append("\(careful.count - 4) more are marked in the list.") }
        parts.append("You can put files back from the Trash until you empty it.")
        return parts.joined(separator: " ")
    }
}
