//
//  SpaceSavedView.swift
//  archify
//

import SwiftUI

/// The running total at the foot of the sidebar. Clicking it shows the
/// breakdown and a way to start counting again.
struct SpaceSavedFooter: View {
    @ObservedObject private var spaceSaved = SpaceSaved.shared
    @State private var isShowingDetails = false

    var body: some View {
        Button {
            isShowingDetails = true
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "chart.bar.fill")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.green)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Space saved")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(FootprintFormat.size(spaceSaved.saved))
                        .font(.subheadline.weight(.semibold))
                        .monospacedDigit()
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Space Archify has saved on this Mac")
        .popover(isPresented: $isShowingDetails, arrowEdge: .trailing) {
            SpaceSavedDetails(spaceSaved: spaceSaved)
        }
    }
}

private struct SpaceSavedDetails: View {
    @Environment(\.colorScheme) private var scheme
    @ObservedObject var spaceSaved: SpaceSaved
    @State private var isConfirmingReset = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Space saved")
                    .font(.headline)
                Text(sinceText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(spacing: 6) {
                row("Code for other Macs", spaceSaved.total(.optimizedApps))
                row("Languages", spaceSaved.total(.languages))
                row("Compressed apps", spaceSaved.total(.compressedApps))
                row("Merged duplicates", spaceSaved.total(.mergedDuplicates))
                row("Compressed folders", spaceSaved.total(.compressedFolders))
                Divider()
                row("Saved", spaceSaved.saved, emphasized: true)
            }

            VStack(alignment: .leading, spacing: 4) {
                row("Moved to the Trash", spaceSaved.total(.movedToTrash))
                Text("Apps, leftovers, and installers still use space until you empty the Trash, so they aren't counted as saved.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Text("Kept only on this Mac.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Reset…") { isConfirmingReset = true }
                    .disabled(spaceSaved.since == nil)
            }
        }
        .padding(16)
        .frame(width: 300)
        .confirmationDialog(
            "Reset the space saved?",
            isPresented: $isConfirmingReset
        ) {
            Button("Reset", role: .destructive) { spaceSaved.reset() }
        } message: {
            Text("Archify starts counting again from zero. Your apps and files aren't changed.")
        }
    }

    private var sinceText: String {
        guard let since = spaceSaved.since else { return "Nothing counted yet." }
        return "Since \(since.formatted(date: .abbreviated, time: .omitted))"
    }

    private func row(_ title: String, _ bytes: UInt64, emphasized: Bool = false) -> some View {
        HStack {
            Text(title)
                .font(emphasized ? .subheadline.weight(.semibold) : .subheadline)
            Spacer()
            Text(FootprintFormat.size(bytes))
                .font(emphasized ? .subheadline.weight(.semibold) : .subheadline)
                .monospacedDigit()
                .foregroundStyle(emphasized ? (scheme == .dark ? Color.green : Color(hex: 0x006033)) : Color.primary)
        }
    }
}
