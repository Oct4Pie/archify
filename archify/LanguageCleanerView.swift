//
//  LanguageCleanerView.swift
//  archify
//
//  Created by oct4pie on 6/20/24.
//

import SwiftUI

struct LanguageCleanerView: View {
    @EnvironmentObject var viewModel: LanguageCleaner
    @State private var languageSearch = ""
    @State private var appSearch = ""
    @State private var showApps = false
    @State private var showActivity = false
    @State private var showRemovalConfirmation = false
    /// Affected apps that were open when Remove was clicked.
    @State private var openApps: [NSRunningApplication] = []

    var body: some View {
        let listed = isBusy ? [] : summaries
        ArchifyPage {
            header

            if viewModel.isScanning {
                ArchifyProgressCard(
                    title: "Scanning installed apps…",
                    detail: viewModel.currentlyScanningApp,
                    progress: viewModel.progress,
                    control: viewModel.control
                )
            } else if viewModel.isQuittingApps {
                ArchifyProgressCard(
                    title: "Waiting for open apps to quit…",
                    detail: "Apps that stay open, for example to save your work, are skipped and left unchanged."
                )
            } else if viewModel.isRemoving {
                ArchifyProgressCard(
                    title: "Removing languages…",
                    detail: viewModel.currentlyRemovingFile,
                    progress: viewModel.progress,
                    control: viewModel.control
                )
            } else {
                resultNotices

                if viewModel.apps.isEmpty && (viewModel.progress < 1 || viewModel.scanWasStopped) {
                    introCard
                } else if listed.isEmpty {
                    ArchifyNotice(
                        title: "Nothing to remove",
                        message: "Archify found no language folders to remove in the apps it checked.",
                        kind: .success
                    )
                } else {
                    languagesCard(listed)
                    if !viewModel.selectedLanguages.isEmpty {
                        appsCard
                    }
                }
            }

            if !viewModel.removedFilesLog.isEmpty, !isBusy {
                ArchifyDisclosure("Technical details", isExpanded: $showActivity) {
                    ArchifyLogView(
                        text: viewModel.removedFilesLog,
                        emptyMessage: "No language files have been removed."
                    )
                    .padding(.top, 8)
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }
        }
        .archifyActionBar(isShown: !listed.isEmpty) {
            actionBar
        }
        .confirmationDialog(
            openApps.isEmpty ? confirmationTitle : "Quit open apps before removing languages?",
            isPresented: $showRemovalConfirmation,
            titleVisibility: .visible
        ) {
            if openApps.isEmpty {
                Button("Remove", role: .destructive) {
                    viewModel.removeSelected()
                }
            } else {
                Button("Quit and Remove", role: .destructive) {
                    viewModel.quitAppsThenRemove(openApps)
                }
                if viewModel.openAffectedAppCount < viewModel.selectedAppCount {
                    Button("Skip Open Apps") {
                        viewModel.removeSkippingOpenApps()
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                openAppsMessage
                    + "Languages: \(Self.list(selectedLanguageNames)).\nApps: \(Self.list(viewModel.selectedAppNames)).\n\n"
                    + "This frees about \(formatSize(viewModel.selectedSize)). "
                    + "Your languages and each app's main language are kept, but not a language you chose for a single app. "
                    + "Apps in /Applications require an administrator password. "
                    + "To get a language back, reinstall the app."
            )
        }
    }

    private var isBusy: Bool {
        viewModel.isScanning || viewModel.isQuittingApps || viewModel.isRemoving
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            ArchifyPageHeader(
                title: "Remove Languages",
                subtitle: "Free up space by removing translations you don't need. Archify keeps your preferred languages.",
                tone: UtilityType.langCleaner.tone
            )

            if !viewModel.apps.isEmpty || (viewModel.progress == 1 && !viewModel.scanWasStopped) {
                Button {
                    viewModel.scanForAppsAndLanguages()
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
                Image(systemName: "character.book.closed")
                    .font(.system(size: 34))
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                Text("Find languages you don't use")
                    .font(.headline)
                Text("Archify lists the languages your apps include and how much space each one uses. Nothing changes until you choose languages and click Remove.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 460)
                Button {
                    viewModel.scanForAppsAndLanguages()
                } label: {
                    Label("Scan Apps", systemImage: "magnifyingglass")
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

    @ViewBuilder
    private var resultNotices: some View {
        if viewModel.scanWasStopped {
            ArchifyNotice(
                title: "Scan canceled",
                message: "The list shows only the apps scanned before you canceled. Scan Again to check every app.",
                kind: .info
            )
        }

        if viewModel.notStartedCount > 0 {
            ArchifyNotice(
                title: "Removal canceled",
                message: "\(viewModel.notStartedCount) language \(viewModel.notStartedCount == 1 ? "folder was" : "folders were") not started and \(viewModel.notStartedCount == 1 ? "is" : "are") unchanged. They're still selected, so Remove continues where it stopped.",
                kind: .info
            )
        }

        if let result = viewModel.lastRemoval, result.folders > 0 {
            ArchifyNotice(
                title: "Freed \(formatSize(result.bytes))",
                message: result.folders == 1
                    ? "Removed 1 language folder."
                    : "Removed \(result.folders) language folders.",
                kind: .success
            )
        }

        if !viewModel.removalFailures.isEmpty {
            let failures = viewModel.removalFailures
            let lines = failures.prefix(3).map {
                "\((($0.path as NSString).lastPathComponent as NSString).deletingPathExtension): \($0.reason)"
            }
            ArchifyNotice(
                title: failures.count == 1
                    ? "1 app kept its languages"
                    : "\(failures.count) apps kept their languages",
                message: lines.joined(separator: "\n") + (failures.count > 3 ? "\n…and \(failures.count - 3) more." : ""),
                kind: .destructive
            )
        }
    }

    // MARK: - Languages

    private func languagesCard(_ summaries: [LanguageSummary]) -> some View {
        let shown = filtered(summaries)
        let allSelected = !shown.isEmpty && shown.allSatisfy { viewModel.selectedLanguages.contains($0.key) }
        return ArchifyCard(
            title: summaries.count == 1
                ? "1 language you can remove"
                : "\(summaries.count) languages you can remove",
            subtitle: "Up to \(formatSize(summaries.reduce(0) { $0 + $1.removableSize })) across \(viewModel.apps.count) \(viewModel.apps.count == 1 ? "app" : "apps"). Select the languages to remove.",
            systemImage: "globe"
        ) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    ArchifySearchField(placeholder: "Search languages", text: $languageSearch)

                    Button(allSelected ? "Select None" : "Select All") {
                        let current = filtered(viewModel.languageSummaries)
                        viewModel.setSelected(current.map(\.key), !current.allSatisfy { viewModel.selectedLanguages.contains($0.key) })
                    }
                    .buttonStyle(.bordered)
                    .disabled(shown.isEmpty)
                    .frame(minWidth: 96)
                }

                if shown.isEmpty {
                    ArchifyEmptyState(
                        title: "No matching languages",
                        message: "Try a different search.",
                        systemImage: "magnifyingglass"
                    )
                    .frame(minHeight: 160)
                } else {
                    ArchifyRowList(data: shown, maxHeight: 360) { summary in
                        LanguageRow(
                            summary: summary,
                            isSelected: viewModel.selectedLanguages.contains(summary.key),
                            sizeText: formatSize(summary.removableSize)
                        ) {
                            viewModel.toggleLanguage(summary.key)
                        }
                    }
                }

                if !viewModel.keptLanguageNames.isEmpty {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Label {
                            Text(
                                "Always kept: \(ListFormatter.localizedString(byJoining: viewModel.keptLanguageNames)) "
                                    + "(your languages), plus each app's main language."
                            )
                            .fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: "lock.fill")
                        }
                        ArchifyInfoButton(
                            title: "Removing languages",
                            message: "Archify keeps your preferred languages and each app's main language. "
                                + "It doesn't know about a language you chose for a single app, so check for those. An update may bring back languages you remove. "
                                + "To get a language back sooner, reinstall the app."
                        )
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - Apps

    private var appsCard: some View {
        ArchifyCard(
            title: "Apps that will change",
            subtitle: "Optional. Uncheck any app you want to leave unchanged.",
            systemImage: "square.grid.2x2"
        ) {
            ArchifyDisclosure(
                isExpanded: $showApps,
                content: {
                    let shown = filteredAffectedApps
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            ArchifySearchField(placeholder: "Search apps", text: $appSearch)

                            Button("Check All") {
                                viewModel.setIncluded(filteredAffectedApps.map(\.id), true)
                            }
                            .buttonStyle(.bordered)
                            .disabled(!shown.contains { viewModel.excludedApps.contains($0.id) })

                            Button("Uncheck All") {
                                viewModel.setIncluded(filteredAffectedApps.map(\.id), false)
                            }
                            .buttonStyle(.bordered)
                            .disabled(shown.allSatisfy { viewModel.excludedApps.contains($0.id) })
                        }
                        ArchifyRowList(data: shown, maxHeight: 320, isFixed: true) { app in
                            AppRemovalRow(
                                app: app,
                                isIncluded: !viewModel.excludedApps.contains(app.id),
                                detail: appDetail(app)
                            ) {
                                viewModel.toggleApp(app.id)
                            }
                            .contextMenu {
                                Button("Always Skip This App") {
                                    viewModel.alwaysSkip(app)
                                }
                                .disabled(viewModel.isRemoving)
                            }
                        }

                        ExcludedAppsHint()
                    }
                    .padding(.top, 10)
                },
                label: {
                    Text(appsDisclosureTitle)
                        .font(.subheadline.weight(.medium))
                }
            )
        }
    }

    // MARK: - Action

    private var actionBar: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(actionTitle)
                    .font(.headline)
                Text(actionSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            Button(role: .destructive) {
                openApps = viewModel.runningAffectedApps()
                showRemovalConfirmation = true
            } label: {
                Label("Remove…", systemImage: "trash")
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .controlSize(.large)
            .disabled(viewModel.selectedFolderCount == 0)
        }
    }

    // MARK: - Derived text

    private var openAppsMessage: String {
        guard !openApps.isEmpty else { return "" }
        let names = ListFormatter.localizedString(
            byJoining: RunningApplications.names(of: openApps)
        )
        return "\(names) \(openApps.count == 1 ? "is" : "are") open. "
            + "Changing an app while it runs can make it misbehave until it's reopened. "
            + "Archify asks each app to quit, as the Quit menu item would, so you can still save your work.\n\n"
    }

    private var summaries: [LanguageSummary] { viewModel.languageSummaries }

    private func filtered(_ summaries: [LanguageSummary]) -> [LanguageSummary] {
        guard !languageSearch.isEmpty else { return summaries }
        return summaries.filter {
            $0.displayName.localizedCaseInsensitiveContains(languageSearch)
                || $0.key.localizedCaseInsensitiveContains(languageSearch)
        }
    }

    private var filteredAffectedApps: [AppLanguage] {
        let apps = viewModel.affectedApps
        guard !appSearch.isEmpty else { return apps }
        return apps.filter { $0.appName.localizedCaseInsensitiveContains(appSearch) }
    }

    private var selectedLanguageNames: [String] {
        summaries
            .filter { viewModel.selectedLanguages.contains($0.key) }
            .map(\.displayName)
    }

    private var actionTitle: String {
        let names = selectedLanguageNames
        let count = names.count
        switch count {
        case 0: return "Select languages to remove"
        case 1: return "Remove \(names[0])"
        default: return "Remove \(count) languages"
        }
    }

    private var actionSummary: String {
        guard !viewModel.selectedLanguages.isEmpty else {
            return "Click languages in the list to select them."
        }
        let appCount = viewModel.selectedAppCount
        guard appCount > 0 else {
            return "Every app that has these languages is unchecked."
        }
        let shown = Set(filtered(summaries).map(\.key))
        let hidden = viewModel.selectedLanguages.filter { !shown.contains($0) }.count
        return "From \(appCount) \(appCount == 1 ? "app" : "apps") · frees \(formatSize(viewModel.selectedSize))"
            + (hidden == 0 ? "" : " · \(hidden) selected \(hidden == 1 ? "language isn't" : "languages aren't") shown by your search")
    }

    /// The rest is on the page behind the question.
    private static func list(_ names: [String]) -> String {
        guard names.count > 12 else { return ListFormatter.localizedString(byJoining: names) }
        return names.prefix(12).joined(separator: ", ") + ", and \(names.count - 12) more"
    }

    private var confirmationTitle: String {
        let appCount = viewModel.selectedAppCount
        let apps = "\(appCount) \(appCount == 1 ? "app" : "apps")"
        let names = selectedLanguageNames
        if names.count == 1 {
            return "Remove \(names[0]) from \(apps)?"
        }
        return "Remove \(names.count) languages from \(apps)?"
    }

    private var appsDisclosureTitle: String {
        let apps = viewModel.affectedApps
        let total = apps.count
        let excluded = apps.filter { viewModel.excludedApps.contains($0.id) }.count
        let base = "Show \(total) \(total == 1 ? "app" : "apps") with the selected languages"
        return excluded == 0 ? base : base + " (\(excluded) unchecked)"
    }

    private func appDetail(_ app: AppLanguage) -> String {
        let names = app.languages
            .filter { viewModel.selectedLanguages.contains($0) && !viewModel.isProtected($0, in: app) }
            .map { LanguageProtection.displayName(forKey: $0) }
        let shown = names.prefix(3).joined(separator: ", ")
        let more = names.count > 3 ? " +\(names.count - 3) more" : ""
        return "\(shown)\(more) · \(formatSize(viewModel.removableSize(in: app, ignoringExclusion: true)))"
    }
}

/// Language folders are often only a few kilobytes, so sizes include KB.
private func formatSize(_ bytes: UInt64) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
}

private struct LanguageRow: View {
    @Environment(\.colorScheme) private var scheme
    let summary: LanguageSummary
    let isSelected: Bool
    let sizeText: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                    .font(.title3)
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)

                VStack(alignment: .leading, spacing: 2) {
                    Text(summary.displayName)
                        .font(.subheadline.weight(.medium))
                    Text("\(summary.key) · in \(summary.removableAppCount) \(summary.removableAppCount == 1 ? "app" : "apps")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Text(sizeText)
                    .font(.subheadline.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(isSelected ? (scheme == .dark ? Color.green : Color(hex: 0x006033)) : Color.primary.opacity(0.84))
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(
            "\(isSelected ? "Selected" : "Not selected"), \(summary.displayName), "
                + "\(summary.removableAppCount) \(summary.removableAppCount == 1 ? "app" : "apps"), \(sizeText)"
        )
    }
}

private struct AppRemovalRow: View {
    let app: AppLanguage
    let isIncluded: Bool
    let detail: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: isIncluded ? "checkmark.square.fill" : "square")
                    .font(.title3)
                    .foregroundStyle(isIncluded ? Color.accentColor : Color.secondary)

                VStack(alignment: .leading, spacing: 2) {
                    Text(URL(fileURLWithPath: app.appName).deletingPathExtension().lastPathComponent)
                        .font(.subheadline.weight(.medium))
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .opacity(isIncluded ? 1 : 0.5)

                Spacer()

                if !isIncluded {
                    Text("Left unchanged")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(app.appPath)
        .accessibilityLabel(
            "\(isIncluded ? "Included" : "Left unchanged"), \(app.appName), \(detail)"
        )
        .accessibilityHint(app.appPath)
    }
}
