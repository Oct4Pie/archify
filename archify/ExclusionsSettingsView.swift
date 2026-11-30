//
//  ExclusionsSettingsView.swift
//  archify
//

import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ExclusionsSettingsView: View {
    @ObservedObject private var exclusions = Exclusions.shared
    @State private var unsupportedApp: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ArchifyPageHeader(
                    title: "Exclusions",
                    subtitle: "Apps Archify leaves unchanged, and leftovers it no longer lists.",
                    systemImage: "hand.raised"
                )

                ArchifyCard(
                    title: "Excluded apps",
                    subtitle: "Optimize Apps and Languages skip these apps and every copy of them. Uninstall and Reset still work.",
                    systemImage: "app.badge"
                ) {
                    VStack(alignment: .leading, spacing: 10) {
                        if exclusions.apps.isEmpty {
                            Text("No apps are excluded. Add one here, or right-click an app in Optimize Apps or Languages.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            ForEach(exclusions.apps) { app in
                                row(title: app.name, detail: app.id) {
                                    exclusions.include(bundleIdentifier: app.id)
                                }
                            }
                        }
                        if let unsupportedApp {
                            Text("\(unsupportedApp) has no bundle identifier, so it can't be excluded.")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                        HStack {
                            Button("Add App…", action: addApp)
                                .buttonStyle(.bordered)
                            Spacer()
                        }
                    }
                }

                ArchifyCard(
                    title: "Ignored leftovers",
                    subtitle: "Cleanup doesn't list leftover files for these identifiers.",
                    systemImage: "eye.slash"
                ) {
                    if exclusions.ignoredLeftovers.isEmpty {
                        Text("Nothing is ignored.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(exclusions.ignoredLeftovers, id: \.self) { identifier in
                                row(title: identifier, detail: nil) {
                                    exclusions.restoreLeftover(identifier)
                                }
                            }
                        }
                    }
                }
            }
            .padding(24)
        }
    }

    private func row(title: String, detail: String?, remove: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.subheadline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 8)
            Button("Remove", action: remove)
                .buttonStyle(.borderless)
                .accessibilityLabel("Remove \(title)")
        }
    }

    private func addApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = true
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "Exclude"
        guard panel.runModal() == .OK else { return }
        unsupportedApp = nil
        for url in panel.urls where !exclusions.exclude(applicationAt: url.path) {
            unsupportedApp = url.lastPathComponent
        }
    }
}

/// Says that excluded apps are left out of a list, so a missing app isn't
/// a mystery.
struct ExcludedAppsHint: View {
    @ObservedObject private var exclusions = Exclusions.shared

    var body: some View {
        if !exclusions.apps.isEmpty {
            let count = exclusions.apps.count
            Label(
                "\(count) excluded \(count == 1 ? "app is" : "apps are") not listed. You can change this in Exclusions settings.",
                systemImage: "hand.raised"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
