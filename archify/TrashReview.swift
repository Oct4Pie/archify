//
//  TrashReview.swift
//  archify
//

import AppKit
import SwiftUI

/// One item offered for removal, with why it is or isn't selected.
struct TrashReviewItem: Identifiable {
    var id: String { path }
    let path: String
    let title: String
    let detail: String
    let size: UInt64?
    let note: String?
    let refusal: TrashPolicy.Refusal?
    let isPreselected: Bool
}

/// Everything a removal will touch, shown to the user before anything moves.
struct TrashReview: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let actionTitle: String
    let items: [TrashReviewItem]
    /// Apps that must not be running while their files move.
    let appPaths: [String]
    let policy: TrashPolicy
}

/// What happened, shown on the page after a removal.
struct TrashSummary {
    let moved: [TrashOutcome]
    let failed: [TrashOutcome]
    let freed: UInt64

    var title: String {
        if moved.isEmpty { return "Nothing was moved to the Trash" }
        let items = moved.count == 1 ? "1 item" : "\(moved.count) items"
        return "Moved \(items) (\(FootprintFormat.size(freed))) to the Trash"
    }

    var message: String {
        guard !failed.isEmpty else {
            return "You can put them back from the Trash in Finder until you empty it."
        }
        let lines = failed.prefix(4).map { "\(URL(fileURLWithPath: $0.path).lastPathComponent): \($0.error ?? "Failed")" }
        let more = failed.count > 4 ? "\n…and \(failed.count - 4) more." : ""
        return lines.joined(separator: "\n") + more
    }
}

enum TrashAction {
    /// Quits the apps if needed, then moves the paths to the Trash on a
    /// background queue. Nothing moves while one of the apps is still open.
    static func run(
        _ paths: [String],
        sizes: [String: UInt64],
        policy: TrashPolicy,
        quitting appPaths: [String],
        completion: @escaping (TrashSummary) -> Void
    ) {
        let move = {
            DispatchQueue.global(qos: .userInitiated).async {
                let stillOpen = RunningApplications.running(in: appPaths)
                let outcomes: [TrashOutcome]
                if stillOpen.isEmpty {
                    outcomes = Trasher(policy: policy).moveToTrash(paths)
                } else {
                    let names = RunningApplications.names(of: stillOpen).joined(separator: ", ")
                    outcomes = paths.map {
                        TrashOutcome(path: $0, trashedPath: nil, error: "\(names) is still open.")
                    }
                }
                let moved = outcomes.filter(\.succeeded)
                let summary = TrashSummary(
                    moved: moved,
                    failed: outcomes.filter { !$0.succeeded },
                    freed: moved.reduce(0) { $0 + (sizes[$1.path] ?? 0) }
                )
                DispatchQueue.main.async { completion(summary) }
            }
        }

        let running = RunningApplications.running(in: appPaths)
        if running.isEmpty {
            move()
        } else {
            RunningApplications.quit(running, completion: move)
        }
    }
}

struct TrashReviewSheet: View {
    let review: TrashReview
    let onConfirm: ([String]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selection: Set<String>

    init(review: TrashReview, onConfirm: @escaping ([String]) -> Void) {
        self.review = review
        self.onConfirm = onConfirm
        _selection = State(initialValue: Set(
            review.items.filter { $0.isPreselected && $0.refusal == nil }.map(\.path)
        ))
    }

    private var openApps: [NSRunningApplication] {
        RunningApplications.running(in: review.appPaths)
    }

    private var selectedSize: UInt64 {
        review.items.filter { selection.contains($0.path) }.reduce(0) { $0 + ($1.size ?? 0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(review.title)
                    .font(.title3.weight(.semibold))
                Text(review.message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !openApps.isEmpty {
                ArchifyNotice(
                    title: "\(RunningApplications.names(of: openApps).joined(separator: ", ")) is open",
                    message: "Archify will ask it to quit first. If it doesn't quit, nothing is moved.",
                    kind: .warning
                )
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(review.items) { item in
                        row(for: item)
                        Divider()
                    }
                }
            }
            .frame(minHeight: 160, maxHeight: 340)

            HStack {
                Text("\(selection.count) selected · \(FootprintFormat.size(selectedSize))")
                    .font(.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel", role: .cancel) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button(openApps.isEmpty ? review.actionTitle : "Quit and \(review.actionTitle)") {
                    let paths = review.items.map(\.path).filter(selection.contains)
                    dismiss()
                    onConfirm(paths)
                }
                .buttonStyle(.borderedProminent)
                .disabled(selection.isEmpty)
            }
        }
        .padding(22)
        .frame(width: 600)
    }

    private func row(for item: TrashReviewItem) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Toggle("", isOn: Binding(
                get: { selection.contains(item.path) },
                set: { isOn in
                    if isOn { selection.insert(item.path) } else { selection.remove(item.path) }
                }
            ))
            .labelsHidden()
            .disabled(item.refusal != nil)
            .accessibilityLabel(item.title)

            Image(nsImage: NSWorkspace.shared.icon(forFile: item.path))
                .resizable()
                .frame(width: 20, height: 20)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.subheadline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(item.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let message = item.refusal?.message ?? item.note {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(item.refusal == nil ? Color.secondary : Color.orange)
                }
            }
            .help(item.path)

            Spacer(minLength: 8)

            Text(item.size.map(FootprintFormat.size) ?? "No access")
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)

            Button {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
            } label: {
                Image(systemName: "arrow.right.circle")
            }
            .buttonStyle(.borderless)
            .help("Show in Finder")
        }
        .padding(.vertical, 7)
        .opacity(item.refusal == nil ? 1 : 0.6)
    }
}

extension FootprintItem {
    /// "~/Library/Caches" for an item in the user's Caches folder.
    var displayLocation: String {
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent().path
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return parent.hasPrefix(home + "/") ? "~" + parent.dropFirst(home.count) : parent
    }
}
