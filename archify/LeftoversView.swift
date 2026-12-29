//
//  LeftoversView.swift
//  archify
//

import AppKit
import SwiftUI

struct LeftoversView: View {
    @EnvironmentObject var viewModel: LeftoversViewModel
    @State private var showConfirmation = false
    @State private var expanded: Set<String> = []

    var body: some View {
        ArchifyPage(fillsHeight: showsActionBar) {
            header

            Picker("", selection: $viewModel.kind) {
                ForEach(LeftoversViewModel.Kind.allCases, id: \.self) { kind in
                    Text(kind.title).tag(kind)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .disabled(viewModel.isBusy)

            if let summary = viewModel.lastSummary {
                ArchifyNotice(
                    title: summary.title,
                    message: summary.message,
                    kind: summary.failed.isEmpty ? .success : .warning,
                    canUndo: !summary.moved.isEmpty
                )
            }

            if viewModel.isBusy {
                ArchifyProgressCard(
                    title: viewModel.isRemoving ? "Moving to the Trash…" : viewModel.kind.searchingTitle,
                    detail: ""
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
                            title: "Spotlight is off",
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
            Button(viewModel.appsToQuit.isEmpty ? "Move to Trash" : "Quit and Move to Trash", role: .destructive) {
                viewModel.moveSelectionToTrash()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "They take \(FootprintFormat.size(viewModel.selectedSize)). "
                    + (viewModel.appsToQuit.isEmpty ? "" : "\(ListFormatter.localizedString(byJoining: viewModel.appsToQuit)) will quit first. ")
                    + "You can put them back on the Undo page until you empty the Trash."
            )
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
                subtitle: "Remove files you don't need: data from apps you removed, old installers, and files your apps and tools can make again.",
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
                     : "Frees \(FootprintFormat.size(viewModel.selectedSize))")
                    .font(.headline)
                    .monospacedDigit()
                Text(viewModel.selectedCount == 0
                     ? "Click items in the list to select them."
                     : "\(viewModel.selectedCount) selected. You can put them back from the Trash until you empty it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            Menu("Select") {
                Button("Recommended") { viewModel.selectRecommended() }
                Button("All") { viewModel.selectAll() }
                Button("None") { viewModel.selectNone() }
            }
            .fixedSize()

            Button(role: .destructive) {
                showConfirmation = true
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
            title: count == 1 ? "1 removed app left files behind" : "\(count) removed apps left files behind",
            subtitle: "\(FootprintFormat.size(viewModel.leftovers.reduce(0) { $0 + $1.size })) in total. Open one to see its files.",
            systemImage: "puzzlepiece.extension"
        ) {
            if viewModel.leftovers.isEmpty {
                ArchifyEmptyState(title: "No leftovers found", message: "Every app's data belongs to an app on this Mac.", systemImage: "checkmark.circle")
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Label("Only files that clearly came from a removed app are selected.", systemImage: "checkmark.shield")
                        ArchifyInfoButton(
                            title: "What's selected",
                            message: "Archify asks Spotlight for every app on this Mac and lists data in your Library that none of them uses. "
                                + "Files are selected only when they clearly came from an app that's gone. "
                                + "Files marked with a caution may still be used, for example by a command-line tool or another app from the same developer, so check them before you remove them. "
                                + "Right-click a row and choose Ignore to stop listing it."
                        )
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)

                    ArchifyRowList(data: viewModel.leftovers, fills: true) { group in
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
                        Text(group.items.count == 1 ? "1 item" : "\(group.items.count) items")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    if let caution = group.caution {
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
            subtitle: "\(FootprintFormat.size(viewModel.installers.reduce(0) { $0 + $1.size })) in Downloads and on the Desktop. Those for apps you already have are selected.",
            systemImage: "externaldrive"
        ) {
            if viewModel.installers.isEmpty {
                ArchifyEmptyState(title: "No installers found", message: "Downloads and the Desktop have no disk images or installer packages.", systemImage: "checkmark.circle")
            } else {
                ArchifyRowList(data: viewModel.installers, fills: true) { installer in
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
                ArchifyStatusPill(text: "\(app) is installed", systemImage: "checkmark.circle", color: .green)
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
            subtitle: "\(FootprintFormat.size(viewModel.developerFiles.reduce(0) { $0 + ($1.size ?? 0) })) in total. Tools download or build these again when they need them.",
            systemImage: "hammer"
        ) {
            if viewModel.developerFiles.isEmpty {
                ArchifyEmptyState(title: "No developer files found", message: "None of the developer tools Archify knows about has files to remove.", systemImage: "checkmark.circle")
            } else {
                ArchifyRowList(data: viewModel.developerFiles, fills: true) { file in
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
            title: count == 1 ? "1 app keeps files it can make again" : "\(count) apps keep files they can make again",
            subtitle: "\(FootprintFormat.size(viewModel.size(of: .caches))) in total. Your settings, documents, and sign-ins aren't part of it.",
            systemImage: LeftoversViewModel.Kind.caches.systemImage
        ) {
            if viewModel.caches.isEmpty {
                ArchifyEmptyState(title: "No caches found", message: "No app keeps 1 MB or more of files it can make again.", systemImage: "checkmark.circle")
            } else {
                ArchifyRowList(data: viewModel.caches, fills: true) { cacheRow($0) }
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
                Text(parts.count == 1 ? parts[0].0 : parts.map { "\($0.0) \(FootprintFormat.size($0.1))" }.joined(separator: ", "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .help(cache.paths.joined(separator: "\n"))
            Spacer(minLength: 8)
            if let caution = cache.caution {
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
        return "\(location) · Downloaded \(formatter.localizedString(for: modified, relativeTo: Date()))"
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
            case .developer: return "Find files developer tools can make again"
            case .caches: return "Find files your apps can make again"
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
                return "When you remove an app by dragging it to the Trash, its settings, caches, and data stay behind. Archify asks Spotlight for every app on this Mac and lists data in your Library that none of them uses. Nothing is changed until you choose."
            case .installers:
                return "Archify looks in Downloads and on the Desktop for disk images and installer packages. macOS may ask whether Archify can access these folders."
            case .developer:
                return "Xcode, the simulator, and package managers such as Homebrew, npm, and pip keep build files and downloads they can make again. Archify lists the ones in your home folder. Nothing is changed until you choose."
            case .caches:
                return "Apps keep copies of what they downloaded or worked out, and notes about what they did. They make them again when needed, so an app may open a little slower once. Archify leaves out macOS and apps that are open."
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
    @Published private(set) var problem: Problem?
    @Published private(set) var lastSummary: TrashSummary?
    /// The last search for leftovers ran without Spotlight.
    @Published private(set) var spotlightIsOff = false
    private var scanned: Set<Kind> = []
    /// What to do when the scan that is running ends.
    private var next: (() -> Void)?
    private var installerDirectories: [String] = []

    var isBusy: Bool { isScanning || isRemoving }

    func hasScanned(_ kind: Kind) -> Bool { scanned.contains(kind) }

    func scan() { scan([kind]) }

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
                DispatchQueue.main.async {
                    self.leftovers = groups
                    self.spotlightIsOff = !known.includesSpotlight
                    self.finishScan(.leftovers)
                }
            case .installers:
                let names = ApplicationDiscovery()
                    .discoverApplicationPaths(in: ApplicationDiscovery.defaultRoots())
                    .map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent }
                let scanner = InstallerScanner()
                let directories = scanner.directories().map(\.path)
                let files = scanner.installers(installedAppNames: names)
                DispatchQueue.main.async {
                    self.installers = files
                    self.installerDirectories = directories
                    self.finishScan(.installers)
                }
            case .developer:
                let files = DeveloperFileScanner().files(isRunning: { identifier in
                    identifier == "com.apple.dt.Xcode"
                        ? DeveloperFileScanner.isXcodeOrBuildRunning()
                        : !NSRunningApplication.runningApplications(withBundleIdentifier: identifier).isEmpty
                })
                DispatchQueue.main.async {
                    self.developerFiles = files
                    self.finishScan(.developer)
                }
            case .caches:
                let caches = Self.cacheScanner().caches()
                DispatchQueue.main.async {
                    self.caches = caches
                    self.finishScan(.caches)
                }
            }
        }
    }

    private static func cacheScanner() -> AppCacheScanner {
        AppCacheScanner(
            includesContainers: SpaceMapViewModel.checkFullDiskAccess(),
            appPath: { name in
                if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: name) { return app.path }
                let path = "/Applications/\(name).app"
                return !name.contains("/") && FileManager.default.fileExists(atPath: path) ? path : nil
            },
            isRunning: RunningApplications.isRunning
        )
    }

    private func finishScan(_ kind: Kind) {
        scanned.insert(kind)
        selections[kind] = recommended(for: kind)
        isScanning = false
        next?()
    }

    private func recommended(for kind: Kind) -> Set<String> {
        switch kind {
        case .leftovers:
            // Without Spotlight, an app outside the searched folders may
            // still use what is listed, so nothing is picked for the person.
            return spotlightIsOff ? [] : Set(leftovers.filter(\.isRecommended).map(\.id))
        case .installers:
            return Set(installers.filter { $0.installedApp != nil }.map(\.id))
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

    /// Selected apps that have to quit before their files move.
    var appsToQuit: [String] {
        kind == .caches ? caches.filter { selection.contains($0.id) && $0.state == .open }.map(\.name) : []
    }

    func selectAll() { selection = Set(allIDs) }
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

    var selectedSize: UInt64 { selectedSize(of: kind) }

    func selectedSize(of kind: Kind) -> UInt64 {
        let selection = selections[kind] ?? []
        return sizes(of: kind).filter { selection.contains($0.id) }.reduce(0) { $0 + $1.size }
    }

    func size(of kind: Kind) -> UInt64 { sizes(of: kind).reduce(0) { $0 + $1.size } }

    private func sizes(of kind: Kind) -> [(id: String, size: UInt64)] {
        switch kind {
        case .leftovers: return leftovers.map { ($0.id, $0.size) }
        case .installers: return installers.map { ($0.id, $0.size) }
        case .developer: return developerFiles.map { ($0.id, $0.size ?? 0) }
        case .caches: return caches.map { ($0.id, $0.size) }
        }
    }

    /// Everything listed, whether selected or not.
    var listedPaths: [String] {
        leftovers.flatMap { $0.items.map(\.path) } + installers.map(\.path) + developerFiles.map(\.path) + caches.flatMap(\.paths)
    }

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

    /// Moves what is selected in each kind to the Trash, one kind after
    /// another, and leaves the open tab as it was.
    func moveSelectionsToTrash(_ kinds: [Kind], completion: @escaping ([TrashSummary]) -> Void) {
        let open = kind
        func move(_ rest: ArraySlice<Kind>, _ summaries: [TrashSummary]) {
            guard let first = rest.first else {
                kind = open
                completion(summaries)
                return
            }
            kind = first
            moveSelectionToTrash { move(rest.dropFirst(), summaries + ($0.map { [$0] } ?? [])) }
        }
        move(kinds[...], [])
    }

    /// `completion` gets nothing when there was nothing to move.
    func moveSelectionToTrash(completion: ((TrashSummary?) -> Void)? = nil) {
        guard !isBusy, !selection.isEmpty else {
            completion?(nil)
            return
        }
        let kind = self.kind
        let paths: [String]
        var sizes: [String: UInt64] = [:]
        let policy: TrashPolicy
        var quitting: [String] = []
        switch kind {
        case .leftovers:
            // An app may have been installed or opened since the search.
            let reinstalled = leftovers.filter { selection.contains($0.id) && Self.isInUse($0) }
            if !reinstalled.isEmpty {
                let ids = Set(reinstalled.map(\.id))
                leftovers.removeAll { ids.contains($0.id) }
                selection.subtract(ids)
                guard !selection.isEmpty else {
                    completion?(nil)
                    return
                }
            }
            let items = leftovers.filter { selection.contains($0.id) }.flatMap(\.items)
            paths = items.map(\.path)
            items.forEach { sizes[$0.path] = $0.size ?? 0 }
            let scanner = LeftoverScanner()
            policy = TrashPolicy(
                allowedDirectories: scanner.locations.map(\.directory.path) + [scanner.launchAgentsDirectory.path]
            )
        case .installers:
            let files = installers.filter { selection.contains($0.id) }
            paths = files.map(\.path)
            files.forEach { sizes[$0.path] = $0.size }
            policy = TrashPolicy(allowedDirectories: installerDirectories)
        case .developer:
            let files = developerFiles.filter { selection.contains($0.id) }
            paths = files.map(\.path)
            files.forEach { sizes[$0.path] = $0.size ?? 0 }
            policy = TrashPolicy(allowedDirectories: DeveloperFileScanner().allowedDirectories)
        case .caches:
            // An app may have been opened since the search.
            for index in caches.indices where caches[index].isRecommended && selection.contains(caches[index].id) {
                guard let app = caches[index].appPath, RunningApplications.isRunning(app) else { continue }
                caches[index].state = .open
                selection.remove(caches[index].id)
            }
            let chosen = caches.filter { selection.contains($0.id) }
            guard !chosen.isEmpty else {
                completion?(nil)
                return
            }
            paths = chosen.flatMap(\.paths)
            chosen.flatMap(\.items).forEach { sizes[$0.path] = $0.size }
            quitting = chosen.filter { $0.state == .open }.compactMap(\.appPath)
            policy = TrashPolicy(allowedDirectories: Self.cacheScanner().allowedDirectories(for: chosen))
        }

        isRemoving = true
        lastSummary = nil
        TrashAction.run(paths, sizes: sizes, policy: policy, quitting: quitting) { summary in
            let moved = Set(summary.moved.map(\.path))
            switch kind {
            case .leftovers:
                self.leftovers = self.leftovers.compactMap { group in
                    let remaining = group.items.filter { !moved.contains($0.path) }
                    return remaining.isEmpty
                        ? nil
                        : LeftoverGroup(
                            identifier: group.identifier,
                            items: remaining,
                            isRecentlyModified: group.isRecentlyModified,
                            sharesDeveloper: group.sharesDeveloper,
                            hasAppEvidence: group.hasAppEvidence
                        )
                }
                self.selections[kind] = (self.selections[kind] ?? []).intersection(self.leftovers.map(\.id))
            case .installers:
                self.installers.removeAll { moved.contains($0.path) }
                self.selections[kind] = (self.selections[kind] ?? []).intersection(self.installers.map(\.id))
            case .developer:
                self.developerFiles.removeAll { moved.contains($0.path) }
                self.selections[kind] = (self.selections[kind] ?? []).intersection(self.developerFiles.map(\.id))
            case .caches:
                self.caches.removeAll { $0.paths.allSatisfy(moved.contains) }
                self.selections[kind] = (self.selections[kind] ?? []).intersection(self.caches.map(\.id))
            }
            self.lastSummary = summary
            self.isRemoving = false
            completion?(summary)
        }
    }
}
