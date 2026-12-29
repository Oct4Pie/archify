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
    /// Moved by Archify Helper after an administrator password.
    var needsPassword = false
    /// Apps that use the item, which must quit before it moves.
    var appPaths: [String] = []
    /// Why to think twice. Archify asks again before moving the item.
    var warning: String?

    /// A review row for `path`, offering items that need an administrator
    /// when Archify Helper may move them.
    static func make(
        path: String,
        title: String,
        detail: String,
        size: UInt64?,
        note: String?,
        policy: TrashPolicy,
        isPreselected: Bool
    ) -> TrashReviewItem {
        let refusal = policy.refusal(for: path)
        let viaHelper = refusal == .needsAdministrator && policy.canMoveWithHelper(path)
        return TrashReviewItem(
            path: path,
            title: title,
            detail: detail,
            size: size,
            note: viaHelper
                ? [note, "Needs your administrator password."].compactMap { $0 }.joined(separator: " ")
                : note,
            refusal: viaHelper ? nil : refusal,
            isPreselected: isPreselected,
            needsPassword: viaHelper
        )
    }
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

    /// The apps to quit for these items: those that use one of them.
    func appPaths(for paths: Set<String>) -> [String] {
        let using = Set(items.filter { paths.contains($0.path) }.flatMap(\.appPaths))
        return appPaths.filter(using.contains)
    }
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
            return "You can put \(moved.count == 1 ? "it" : "them") back from the Trash in Finder until you empty it."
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
        // Launch jobs go first so nothing they run is still starting while
        // its files move; apps go last.
        let privileged = paths
            .filter(policy.canMoveWithHelper)
            .sorted { Self.privilegedOrder($0) < Self.privilegedOrder($1) }
        let direct = paths.filter { !privileged.contains($0) }

        let move = {
            // Archify Helper may need setting up or approval first.
            let helperReady = privileged.isEmpty || HelperAccess.shared.ensureReady(retry: {})
            DispatchQueue.global(qos: .userInitiated).async {
                let stillOpen = RunningApplications.running(in: appPaths)
                var outcomes: [TrashOutcome]
                if stillOpen.isEmpty {
                    outcomes = Trasher(policy: policy).moveToTrash(direct)
                    outcomes += helperReady
                        ? Self.moveWithHelper(privileged)
                        : privileged.map {
                            TrashOutcome(path: $0, trashedPath: nil, error: "Archify Helper isn't ready. Try again once it is set up.")
                        }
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
                let items = moved.compactMap { outcome in outcome.trashedPath.flatMap { TrashedItem(original: outcome.path, trashed: $0) } }
                let name = moved.count == 1 ? URL(fileURLWithPath: moved[0].path).lastPathComponent : nil
                UndoStore().add(UndoRecord(kind: .trash, name: name, count: moved.count, size: summary.freed), items: items)
                DispatchQueue.main.async {
                    SpaceSaved.shared.record(summary.freed, as: .movedToTrash)
                    completion(summary)
                }
            }
        }

        let running = RunningApplications.running(in: appPaths)
        if running.isEmpty {
            move()
        } else {
            RunningApplications.quit(running, completion: move)
        }
    }

    private static func privilegedOrder(_ path: String) -> Int {
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent().lastPathComponent
        switch parent {
        case "LaunchDaemons", "LaunchAgents": return 0
        case "PrivilegedHelperTools": return 1
        default: return path.lowercased().hasSuffix(".app") ? 3 : 2
        }
    }

    /// Asks Archify Helper to move each item, one at a time. The
    /// administrator password is asked once and reused for five minutes.
    /// Runs off the main thread.
    private static func moveWithHelper(_ paths: [String]) -> [TrashOutcome] {
        var outcomes: [TrashOutcome] = []
        for path in paths {
            let done = DispatchSemaphore(value: 0)
            var outcome = TrashOutcome(path: path, trashedPath: nil, error: "Archify Helper did not respond.")
            HelperToolManager.shared.interactWithHelperTool(command: .moveItemToTrash(path: path)) { success, message in
                outcome = success
                    ? TrashOutcome(path: path, trashedPath: message ?? path, error: nil)
                    : TrashOutcome(path: path, trashedPath: nil, error: message)
                done.signal()
            }
            done.wait()
            outcomes.append(outcome)
            if HelperToolManager.isProtectedAppRefusal(outcome.error) {
                DispatchQueue.main.async {
                    HelperAccess.shared.present(.fullDiskAccessNeeded, retry: nil)
                }
            }
            // A canceled password prompt means the user said no to the rest.
            if outcome.error == HelperToolManager.authorizationCanceledMessage {
                outcomes += paths.dropFirst(outcomes.count).map {
                    TrashOutcome(path: $0, trashedPath: nil, error: outcome.error)
                }
                break
            }
        }
        return outcomes
    }
}

struct TrashReviewSheet: View {
    let review: TrashReview
    let onConfirm: ([String]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selection: Set<String>
    @State private var isAskingAgain = false

    init(review: TrashReview, onConfirm: @escaping ([String]) -> Void) {
        self.review = review
        self.onConfirm = onConfirm
        _selection = State(initialValue: Set(
            review.items.filter { $0.isPreselected && $0.refusal == nil }.map(\.path)
        ))
    }

    private var openApps: [NSRunningApplication] {
        RunningApplications.running(in: review.appPaths(for: selection))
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
                    if risky.isEmpty { confirm() } else { isAskingAgain = true }
                }
                .buttonStyle(.borderedProminent)
                .disabled(selection.isEmpty)
            }
        }
        .padding(22)
        .frame(width: 600)
        .alert(
            risky.count == 1 ? "Are you sure you want to move “\(risky[0].title)” to the Trash?" : "Are you sure you want to move these to the Trash?",
            isPresented: $isAskingAgain
        ) {
            Button("Move to Trash", role: .destructive, action: confirm)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(reasons)
        }
    }

    /// The chosen items to ask about again.
    private var risky: [TrashReviewItem] {
        review.items.filter { selection.contains($0.path) && $0.warning != nil }
    }

    private var reasons: String {
        if risky.count == 1 { return risky[0].warning ?? "" }
        var lines = risky.prefix(5).map { "“\($0.title)”: \($0.warning ?? "")" }
        if risky.count > 5 { lines.append("And \(risky.count - 5) more, marked in the list.") }
        return lines.joined(separator: "\n\n")
    }

    private func confirm() {
        let paths = review.items.map(\.path).filter(selection.contains)
        dismiss()
        onConfirm(paths)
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
                if let message = item.refusal?.message ?? item.warning {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(Color.orange)
                }
                if item.refusal == nil, let note = item.note {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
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
