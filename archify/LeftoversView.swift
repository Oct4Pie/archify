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
        ArchifyPage {
            ArchifyPageHeader(
                title: "Leftovers",
                subtitle: "Find files left behind by apps you removed, and installers you no longer need.",
                systemImage: "trash.circle"
            )

            HStack {
                Picker("", selection: $viewModel.kind) {
                    ForEach(LeftoversViewModel.Kind.allCases, id: \.self) { kind in
                        Text(kind.title).tag(kind)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .disabled(viewModel.isBusy)
                Spacer()
            }

            if let summary = viewModel.lastSummary {
                ArchifyNotice(
                    title: summary.title,
                    message: summary.message,
                    kind: summary.failed.isEmpty ? .success : .warning
                )
            }

            if viewModel.isBusy {
                ArchifyProgressCard(
                    title: viewModel.isRemoving ? "Moving to the Trash…" : "Searching…",
                    detail: ""
                )
            } else if let problem = viewModel.problem {
                ArchifyNotice(title: problem.title, message: problem.message, kind: .warning)
                scanButton
            } else if !viewModel.hasScanned(viewModel.kind) {
                introCard
            } else {
                switch viewModel.kind {
                case .leftovers: leftoversCard
                case .installers: installersCard
                }
            }
        }
        .confirmationDialog(
            "Move \(viewModel.selectedCount) items to the Trash?",
            isPresented: $showConfirmation,
            titleVisibility: .visible
        ) {
            Button("Move to Trash", role: .destructive) {
                viewModel.moveSelectionToTrash()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("They take \(FootprintFormat.size(viewModel.selectedSize)). You can put them back from the Trash in Finder until you empty it.")
        }
    }

    private var introCard: some View {
        ArchifyCard {
            VStack(alignment: .leading, spacing: 14) {
                Text(viewModel.kind.explanation)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                scanButton
            }
        }
    }

    private var scanButton: some View {
        Button {
            viewModel.scan()
        } label: {
            Label(viewModel.hasScanned(viewModel.kind) ? "Search Again" : "Search", systemImage: "magnifyingglass")
        }
        .buttonStyle(.borderedProminent)
        .keyboardShortcut(.defaultAction)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Menu("Select") {
                Button("All") { viewModel.selectAll() }
                Button("Recommended") { viewModel.selectRecommended() }
                Button("None") { viewModel.selectNone() }
            }
            .fixedSize()

            Text("\(viewModel.selectedCount) selected · \(FootprintFormat.size(viewModel.selectedSize))")
                .font(.subheadline)
                .monospacedDigit()
                .foregroundStyle(.secondary)

            Spacer()

            Button("Search Again") { viewModel.scan() }
                .buttonStyle(.bordered)

            Button("Move to Trash…") { showConfirmation = true }
                .buttonStyle(.borderedProminent)
                .disabled(viewModel.selectedCount == 0)
        }
    }

    private var leftoversCard: some View {
        ArchifyCard(
            title: "Leftover Files",
            subtitle: "Settings, caches, and data of apps that are no longer on this Mac. Only items that clearly came from a removed app are selected. Check the others before you remove them.",
            systemImage: "puzzlepiece.extension"
        ) {
            if viewModel.leftovers.isEmpty {
                ArchifyEmptyState(title: "No leftovers found", message: "Every app's data belongs to an app on this Mac.", systemImage: "checkmark.circle")
            } else {
                VStack(spacing: 12) {
                    footer
                    Divider()
                    LazyVStack(spacing: 0) {
                        ForEach(viewModel.leftovers) { group in
                            leftoverRow(group)
                            Divider()
                        }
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
            selectionToggle(group.id, label: group.identifier)
                .padding(.top, 9)
            ArchifyDisclosure(isExpanded: isExpanded) {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(group.items) { item in
                        pathRow(path: item.path, detail: "\(item.category.title) · \(item.displayLocation)", size: item.size)
                    }
                }
                .padding(.leading, 18)
                .padding(.bottom, 8)
            } label: {
                HStack(spacing: 8) {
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
                        .font(.subheadline)
                        .monospacedDigit()
                    Button {
                        viewModel.ignore(group)
                    } label: {
                        Image(systemName: "eye.slash")
                    }
                    .buttonStyle(.borderless)
                    .help("Don't list these files again. You can list them again in Settings.")
                    .accessibilityLabel("Ignore \(group.identifier)")
                }
                .padding(.vertical, 6)
            }
        }
    }

    private var installersCard: some View {
        ArchifyCard(
            title: "Installers",
            subtitle: "Disk images and installer packages in Downloads and on the Desktop. Those for apps that are already installed are selected.",
            systemImage: "externaldrive"
        ) {
            if viewModel.installers.isEmpty {
                ArchifyEmptyState(title: "No installers found", message: "Downloads and the Desktop have no disk images or installer packages.", systemImage: "checkmark.circle")
            } else {
                VStack(spacing: 12) {
                    footer
                    Divider()
                    LazyVStack(spacing: 0) {
                        ForEach(viewModel.installers) { installer in
                            HStack(spacing: 10) {
                                selectionToggle(installer.id, label: installer.name)
                                pathRow(
                                    path: installer.path,
                                    detail: installerDetail(installer),
                                    size: installer.size,
                                    badge: installer.installedApp.map { "\($0) is installed" }
                                )
                            }
                            .padding(.vertical, 4)
                            Divider()
                        }
                    }
                }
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

    private func selectionToggle(_ id: String, label: String) -> some View {
        Toggle("", isOn: Binding(
            get: { viewModel.selection.contains(id) },
            set: { viewModel.setSelected(id, $0) }
        ))
        .labelsHidden()
        .accessibilityLabel(label)
    }

    private func pathRow(path: String, detail: String, size: UInt64?, badge: String? = nil) -> some View {
        HStack(spacing: 8) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: path))
                .resizable()
                .frame(width: 22, height: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(URL(fileURLWithPath: path).lastPathComponent)
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .help(path)
            Spacer(minLength: 8)
            if let badge {
                ArchifyStatusPill(text: badge, systemImage: "checkmark.circle", color: .green)
            }
            Text(size.map(FootprintFormat.size) ?? "No access")
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
            } label: {
                Image(systemName: "arrow.right.circle")
            }
            .buttonStyle(.borderless)
            .help("Show in Finder")
        }
    }
}

final class LeftoversViewModel: ObservableObject {
    enum Kind: CaseIterable {
        case leftovers
        case installers

        var title: String {
            switch self {
            case .leftovers: return "Leftover Files"
            case .installers: return "Installers"
            }
        }

        var explanation: String {
            switch self {
            case .leftovers:
                return "When you remove an app by dragging it to the Trash, its settings, caches, and data stay behind. Archify asks Spotlight for every app on this Mac and lists data in your Library that none of them uses. Nothing is changed until you choose."
            case .installers:
                return "Archify looks in Downloads and on the Desktop for disk images and installer packages. macOS may ask whether Archify can access these folders."
            }
        }
    }

    struct Problem {
        let title: String
        let message: String
    }

    @Published var kind: Kind = .leftovers {
        didSet { if kind != oldValue { selection = recommended(for: kind); problem = nil } }
    }
    @Published private(set) var leftovers: [LeftoverGroup] = []
    @Published private(set) var installers: [InstallerFile] = []
    @Published private(set) var selection: Set<String> = []
    @Published private(set) var isScanning = false
    @Published private(set) var isRemoving = false
    @Published private(set) var problem: Problem?
    @Published private(set) var lastSummary: TrashSummary?
    private var scanned: Set<Kind> = []
    private var installerDirectories: [String] = []

    var isBusy: Bool { isScanning || isRemoving }

    func hasScanned(_ kind: Kind) -> Bool { scanned.contains(kind) }

    func scan() {
        guard !isBusy else { return }
        let kind = self.kind
        isScanning = true
        problem = nil
        lastSummary = nil
        let ignored = Exclusions.shared.ignoredLeftoverIdentifiers

        DispatchQueue.global(qos: .userInitiated).async {
            switch kind {
            case .leftovers:
                let discovered = ApplicationDiscovery()
                    .discoverApplicationPaths(in: ApplicationDiscovery.defaultRoots())
                guard let known = KnownApplications.find(including: discovered) else {
                    DispatchQueue.main.async {
                        self.problem = Problem(
                            title: "Spotlight can't list every app",
                            message: "Archify uses Spotlight to make sure no installed app still uses what it lists. Turn on Spotlight for your startup disk, wait for it to finish indexing, and search again."
                        )
                        self.isScanning = false
                    }
                    return
                }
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
            }
        }
    }

    private func finishScan(_ kind: Kind) {
        scanned.insert(kind)
        if self.kind == kind {
            selection = recommended(for: kind)
        }
        isScanning = false
    }

    private func recommended(for kind: Kind) -> Set<String> {
        switch kind {
        case .leftovers:
            return Set(leftovers.filter(\.isRecommended).map(\.id))
        case .installers:
            return Set(installers.filter { $0.installedApp != nil }.map(\.id))
        }
    }

    private var allIDs: [String] {
        switch kind {
        case .leftovers: return leftovers.map(\.id)
        case .installers: return installers.map(\.id)
        }
    }

    func setSelected(_ id: String, _ isSelected: Bool) {
        if isSelected { selection.insert(id) } else { selection.remove(id) }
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

    var selectedSize: UInt64 {
        switch kind {
        case .leftovers:
            return leftovers.filter { selection.contains($0.id) }.reduce(0) { $0 + $1.size }
        case .installers:
            return installers.filter { selection.contains($0.id) }.reduce(0) { $0 + $1.size }
        }
    }

    func moveSelectionToTrash() {
        guard !isBusy, !selection.isEmpty else { return }
        let kind = self.kind
        let paths: [String]
        var sizes: [String: UInt64] = [:]
        let policy: TrashPolicy
        switch kind {
        case .leftovers:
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
        }

        isRemoving = true
        lastSummary = nil
        TrashAction.run(paths, sizes: sizes, policy: policy, quitting: []) { summary in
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
                self.selection = self.selection.intersection(self.leftovers.map(\.id))
            case .installers:
                self.installers.removeAll { moved.contains($0.path) }
                self.selection = self.selection.intersection(self.installers.map(\.id))
            }
            self.lastSummary = summary
            self.isRemoving = false
        }
    }
}
