//
//  CompressAppsView.swift
//  archify
//

import AppKit
import SwiftUI

struct CompressAppsView: View {
    @EnvironmentObject var compression: AppCompression
    @State private var searchText = ""
    @State private var showConfirmation = false
    @State private var openApps: [NSRunningApplication] = []

    var body: some View {
        ArchifyPage {
            ArchifyPageHeader(
                title: "Compress Apps",
                subtitle: "Store apps' files compressed. Apps open and work as before.",
                systemImage: "arrow.down.right.and.arrow.up.left"
            )

            scanCard

            if compression.isScanning {
                ArchifyProgressCard(
                    title: "Measuring apps…",
                    detail: compression.currentApp,
                    progress: compression.progress,
                    control: compression.control
                )
            } else if compression.isQuittingApps {
                ArchifyProgressCard(
                    title: "Waiting for open apps to quit…",
                    detail: "Apps that stay open, for example to save your work, are skipped and left unchanged."
                )
            } else if compression.isCompressing {
                ArchifyProgressCard(
                    title: "Compressing selected apps…",
                    detail: compression.currentApp,
                    progress: compression.progress,
                    control: compression.control
                )
            }

            if !compression.savedSpaces.isEmpty || !compression.failures.isEmpty,
               !compression.isCompressing {
                resultsCard
            }

            if !compression.apps.isEmpty {
                appsCard
                compressCard
            } else if !compression.isScanning {
                ArchifyCard {
                    ArchifyEmptyState(
                        title: compression.hasScanned ? "Nothing left to compress" : "No scan results yet",
                        message: compression.hasScanned
                            ? "Every app is already stored compressed, or has less than 5 MB that could be."
                            : "Scan to find apps with files that aren't stored compressed yet.",
                        systemImage: "magnifyingglass"
                    )
                }
            }

            ArchifyNotice(
                title: "Updates undo compression",
                message: "When an app updates, its new files arrive uncompressed. Compress it again to get the space back. Copies made to other drives or zipped are full size.",
                kind: .info
            )
        }
        .confirmationDialog(
            openApps.isEmpty ? "Compress selected apps?" : "Quit open apps before compressing?",
            isPresented: $showConfirmation,
            titleVisibility: .visible
        ) {
            if openApps.isEmpty {
                Button(compression.selectedApps.count == 1
                       ? "Compress 1 App"
                       : "Compress \(compression.selectedApps.count) Apps") {
                    compression.compressSelected()
                }
            } else {
                Button("Quit and Compress") {
                    compression.quitAppsThenCompress(openApps)
                }
                if RunningApplications.runningAppPaths(in: Array(compression.selectedApps)).count
                    < compression.selectedApps.count {
                    Button("Skip Open Apps") {
                        compression.compressSkippingOpenApps()
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(confirmationMessage)
        }
    }

    private var isBusy: Bool {
        compression.isScanning || compression.isCompressing || compression.isQuittingApps
    }

    private var scanCard: some View {
        ArchifyCard(
            title: "1. Scan apps",
            subtitle: "Measure how much of each app isn't compressed yet. No changes are made.",
            systemImage: "magnifyingglass"
        ) {
            HStack(spacing: 18) {
                Button {
                    compression.scan()
                } label: {
                    Label(compression.hasScanned ? "Scan Again" : "Scan Apps", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.borderedProminent)
                .disabled(isBusy)

                if !compression.apps.isEmpty {
                    ArchifyMetric(title: "Apps", value: "\(compression.apps.count)")
                    ArchifyMetric(
                        title: "Not compressed",
                        value: compression.apps.reduce(0) { $0 + $1.uncompressedSize }.humanReadableSize()
                    )
                }
                Spacer()
            }
        }
    }

    private var appsCard: some View {
        ArchifyCard(
            title: "2. Choose apps",
            subtitle: "How much each app shrinks depends on its files. Code and text often halve; images and videos barely change.",
            systemImage: "checklist"
        ) {
            VStack(spacing: 12) {
                HStack(spacing: 8) {
                    ArchifySearchField(placeholder: "Search apps", text: $searchText)
                    Button("Select All") {
                        compression.selectedApps = Set(filteredApps.map(\.path))
                    }
                    Button("Clear") { compression.selectedApps = [] }
                        .disabled(compression.selectedApps.isEmpty)
                }
                .disabled(isBusy)

                LazyVStack(spacing: 0) {
                    ForEach(filteredApps) { app in
                        row(app)
                        Divider()
                    }
                }

                ExcludedAppsHint()
            }
        }
    }

    private func row(_ app: AppCompression.App) -> some View {
        let isSelected = compression.selectedApps.contains(app.path)
        return Button {
            if isSelected {
                compression.selectedApps.remove(app.path)
            } else {
                compression.selectedApps.insert(app.path)
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    .font(.title3)
                VStack(alignment: .leading, spacing: 2) {
                    Text(URL(fileURLWithPath: app.path).lastPathComponent)
                        .font(.subheadline.weight(.medium))
                    Text(app.path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text(app.uncompressedSize.humanReadableSize())
                        .font(.subheadline.weight(.semibold))
                        .monospacedDigit()
                    Text("not compressed, of \(app.size.humanReadableSize())")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
            .padding(.vertical, 5)
        }
        .buttonStyle(.plain)
        .disabled(isBusy)
        .contextMenu {
            Button("Always Skip This App") {
                if Exclusions.shared.exclude(applicationAt: app.path) {
                    compression.selectedApps.remove(app.path)
                    compression.scan()
                }
            }
            .disabled(isBusy)
        }
        .accessibilityLabel(
            "\(isSelected ? "Selected" : "Not selected"), \(URL(fileURLWithPath: app.path).lastPathComponent)"
        )
    }

    private var compressCard: some View {
        ArchifyCard {
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Compress selected")
                        .font(.headline)
                    Text(compression.selectedApps.isEmpty
                         ? "Choose one or more apps."
                         : "\(compression.selectedApps.count) selected. Every file is checked, and an app's signature must still verify or it's put back as it was.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    openApps = compression.runningSelectedApps()
                    showConfirmation = true
                } label: {
                    Label("Compress", systemImage: "arrow.down.right.and.arrow.up.left")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(compression.selectedApps.isEmpty || isBusy)
            }
        }
    }

    private var resultsCard: some View {
        ArchifyCard(
            title: "Latest run",
            subtitle: "Measured on disk before and after.",
            systemImage: "checkmark.circle"
        ) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 24) {
                    ArchifyMetric(title: "Compressed", value: "\(compression.savedSpaces.count)")
                    ArchifyMetric(
                        title: "Saved",
                        value: compression.lastRunSaved.humanReadableSize(),
                        emphasis: .green
                    )
                    if !compression.failures.isEmpty {
                        ArchifyMetric(title: "Not changed", value: "\(compression.failures.count)")
                    }
                }
                if !compression.failures.isEmpty {
                    ArchifyNotice(
                        title: "Some apps were left unchanged",
                        message: compression.failures.prefix(5).map {
                            "\(URL(fileURLWithPath: $0.path).deletingPathExtension().lastPathComponent): \($0.reason)"
                        }.joined(separator: "\n"),
                        kind: .warning
                    )
                }
            }
        }
    }

    private var filteredApps: [AppCompression.App] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return compression.apps }
        return compression.apps.filter {
            URL(fileURLWithPath: $0.path).lastPathComponent.localizedCaseInsensitiveContains(query)
        }
    }

    private var confirmationMessage: String {
        var message = openApps.isEmpty
            ? "Archify compresses each app's files in place. Apps open and work as before."
            : "\(RunningApplications.names(of: openApps).joined(separator: ", ")) must quit first. Apps that stay open are skipped."
        if compression.selectedApps.contains(where: {
            ApplicationDiscovery().isWithinRoot($0, rootPath: "/Applications")
        }) {
            message += " Changes to apps in /Applications require an administrator password."
        }
        return message
    }
}
