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
    /// What the items were when they were listed.
    var reviewed: [String: ReviewedItem] = [:]

    /// The apps to quit for these items: those that use one of them.
    func appPaths(for paths: Set<String>) -> [String] {
        let using = Set(items.filter { paths.contains($0.path) }.flatMap(\.appPaths))
        return appPaths.filter(using.contains)
    }
}

/// What happened, shown on the page after a removal.
struct TrashSummary {
    var id = UUID()
    let moved: [TrashOutcome]
    let failed: [TrashOutcome]
    let freed: UInt64
    /// Those Archify can find again in the Trash.
    var copies: [TrashedCopy] = []
    /// Undo has what moved on its list.
    var isUndoable = false
    /// Undo doesn't have all of it.
    var isMissingFromUndo = false
    var wasCanceled = false
    var note: String?

    /// Not when something may be in the Trash that shouldn't be.
    var canDelete: Bool { !copies.isEmpty && !needsRecovery }

    /// What several moves put in the Trash, as one. Nil when that's nothing.
    static func inTrash(_ summaries: [TrashSummary]) -> TrashSummary? {
        let moved = summaries.flatMap(\.moved), lost = summaries.flatMap(\.failed).filter(\.needsRecovery)
        guard let first = summaries.first, !moved.isEmpty || !lost.isEmpty else { return nil }
        return TrashSummary(
            id: first.id, moved: moved, failed: lost, freed: summaries.reduce(0) { $0 + $1.freed },
            copies: summaries.flatMap(\.copies), isUndoable: summaries.contains(where: \.isUndoable),
            isMissingFromUndo: summaries.contains(where: \.isMissingFromUndo)
        )
    }

    var needsRecovery: Bool { moved.contains(where: \.needsRecovery) || failed.contains(where: \.needsRecovery) }

    var title: String {
        if needsRecovery { return "Check the Trash before you empty it" }
        if moved.isEmpty { return failed.isEmpty ? "Nothing was moved to the Trash" : "Couldn't complete the move to the Trash" }
        let items = moved.count == 1 ? "1 item" : "\(moved.count) items"
        return "Moved \(items) (\(FootprintFormat.size(freed))) to the Trash"
    }

    var message: String {
        let missing = (isMissingFromUndo ? "\nThe Undo page doesn't list all of it. Use Put Back in Finder's Trash for the rest." : "")
            + stillRunning + (note.map { "\n" + $0 } ?? "")
        if needsRecovery {
            let warnings = (moved + failed).filter(\.needsRecovery).compactMap(\.error)
            let others = failed.filter { !$0.needsRecovery }.count
            return warnings.joined(separator: "\n") + (others > 0 ? "\nOther items left in place: \(others)." : "") + missing
        }
        let it = moved.count == 1 ? "It still uses" : "They still use"
        let inTrash = moved.isEmpty ? "No items to put back."
            : "\(it) space there until you \(canDelete ? "delete \(moved.count == 1 ? "it" : "them") or " : "")empty the Trash. Until then, you can put \(moved.count == 1 ? "it" : "them") back."
        guard !failed.isEmpty else { return inTrash + missing }
        return (moved.isEmpty ? "" : inTrash + "\n") + failures + missing
    }

    /// Why the others stayed where they were.
    var failures: String {
        let lines = failed.prefix(4).map { "\(URL(fileURLWithPath: $0.path).lastPathComponent): \($0.error ?? "Failed")" }
        let more = failed.count > 4 ? "\n…and \(failed.count - 4) more." : ""
        return lines.joined(separator: "\n") + more
    }
}

extension TrashSummary {
    /// Moving the file that starts a job and ending the job are two things.
    private var stillRunning: String {
        let names = moved.filter { $0.job == .stillLoaded || $0.job == .unknown }.map { (($0.path as NSString).lastPathComponent as NSString).deletingPathExtension }
        guard !names.isEmpty else { return "" }
        return "\n\(ListFormatter.localizedString(byJoining: names)) may still be running in the background. Restart your Mac if needed."
    }
}

enum TrashAction {
    /// Quits the apps if needed, then moves the paths to the Trash on a
    /// background queue. Nothing moves while one of the apps is still open,
    /// or when the person cancels the password prompt, which comes first.
    ///
    /// - Parameters:
    ///   - reviewed: What each item was when it was listed. Anything that
    ///     isn't that item anymore stays.
    ///   - owners: The app an item belongs to. When that app was to move too
    ///     and couldn't, its data stays with it.
    ///   - users: The apps that use an item, if not all of `appPaths` do.
    ///   - control: Lets the person stop before the next item.
    ///   - check: Why items have to stay after all, asked once the apps have
    ///     quit, and again right before each move.
    ///   - progress: Gets how far it is, on the main thread, and nil at the end.
    static func run(
        _ paths: [String],
        reviewed: [String: ReviewedItem],
        sizes: [String: UInt64],
        policy: TrashPolicy,
        quitting appPaths: [String],
        owners: [String: [String]] = [:],
        users: [String: [String]] = [:],
        control: RunControl? = nil,
        keeping: KeepOnlyOne? = nil,
        check: (([String]) -> [String: String])? = nil,
        progress: @escaping (TrashWork?) -> Void = { _ in },
        completion: @escaping (TrashSummary) -> Void
    ) {
        // An app goes before everything that belongs to it, whoever moves
        // it. If it can't go, its jobs, tools and data stay too.
        let ordered = paths.enumerated().sorted { (order($0.element), $0.offset) < (order($1.element), $1.offset) }.map(\.element)
        let privileged = Set(paths.filter(policy.canMoveWithHelper))
        var work = TrashWork(step: .quitting, count: paths.count, started: Date())

        let move = {
            // Archify Helper may need setting up or approval first.
            let helperReady = privileged.isEmpty || HelperAccess.shared.ensureReady(retry: nil)
            work.step = .checking
            work.started = Date()
            progress(work)
            var moving = work
            moving.step = .moving
            let updates = LatestUpdate<TrashWork>(deliver: progress)
            DispatchQueue.global(qos: .userInitiated).async {
                let stillOpen = RunningApplications.running(in: appPaths)
                var outcomes: [TrashOutcome] = []
                var freed: UInt64 = 0
                var copies: [TrashedCopy] = []
                // Each move is on the Undo list as soon as it is done.
                let journal = UndoJournal(.trash)
                func leave(_ paths: [String], _ reason: String) {
                    outcomes += paths.map { TrashOutcome(path: $0, trashedPath: nil, error: reason) }
                }
                if !stillOpen.isEmpty {
                    leave(paths, "Quit \(ListFormatter.localizedString(byJoining: RunningApplications.names(of: stillOpen))) and try again.")
                } else if !helperReady {
                    leave(paths, "Nothing was moved, because Archify Helper isn't ready. Try again once it is set up.")
                } else if let reason = privileged.isEmpty ? nil : HelperToolManager.shared.prepareForChanges() {
                    leave(paths, reason)
                } else {
                    let refused = check?(ordered) ?? [:]
                    // Approval, a long review or a pause can make even
                    // the first answer stale.
                    func reasonNow(_ path: String) -> String? {
                        let open = RunningApplications.running(in: users[path] ?? appPaths)
                        guard open.isEmpty else { return "Quit \(ListFormatter.localizedString(byJoining: RunningApplications.names(of: open))) and try again." }
                        return check?([path])[path]
                    }
                    let trasher = Trasher(policy: policy, reviewed: reviewed, keeping: keeping)
                    var stuckApps = Set<String>()
                    // The helper stopped answering, or the password expired
                    // and wasn't given again.
                    var stopped: String?
                    for (index, path) in ordered.enumerated() {
                        guard control?.checkpoint() != false else { break }
                        moving.name = (path as NSString).lastPathComponent
                        moving.finished = index
                        moving.size = freed
                        updates.post(moving)
                        if let reason = refused[path] ?? reasonNow(path) {
                            leave([path], reason)
                            stuckApps.insert(path)
                        } else if let stopped {
                            leave([path], stopped)
                        } else if let app = owners[path]?.first(where: stuckApps.contains), app != path {
                            leave([path], "Left alone, because \((app as NSString).lastPathComponent) couldn't be moved.")
                        } else {
                            let pending = PendingMove(path, size: sizes[path] ?? 0)
                            let original = pending?.original ?? TrashPolicy.location(of: path) ?? path
                            let outcome = privileged.contains(path)
                                ? moveWithHelper(path, reviewed[path], pending)
                                : trasher.moveToTrash([path], originals: [path: original])[0]
                            outcomes.append(outcome)
                            if !outcome.succeeded {
                                stuckApps.insert(path)
                                // Without an answer, it may still move.
                                if outcome.error != HelperToolManager.moveNotAnsweredMessage { pending?.finish() }
                                if let error = outcome.error,
                                   [HelperToolManager.authorizationCanceledMessage, HelperToolManager.moveNotAnsweredMessage].contains(error) {
                                    stopped = error
                                }
                            } else if let place = outcome.trashedPath {
                                freed += sizes[path] ?? 0
                                if var item = TrashedItem(original: original, trashed: place, size: sizes[path] ?? 0, resolved: true) {
                                    if !privileged.contains(path) { item.wasLoaded = outcome.job.map { $0 == .stopped || $0 == .stillLoaded } }
                                    TrashedCopy(item).map { copies.append($0) }
                                    if journal.add([item], size: freed, name: (path as NSString).lastPathComponent) { pending?.finish() }
                                } else {
                                    journal.noteMissing()
                                }
                            }
                        }
                    }
                }
                journal.finish()
                let summary = TrashSummary(
                    moved: outcomes.filter(\.succeeded), failed: outcomes.filter { !$0.succeeded }, freed: freed, copies: copies,
                    isUndoable: journal.hasItems, isMissingFromUndo: journal.isMissingItems,
                    wasCanceled: control?.isCanceled == true
                )
                DispatchQueue.main.async {
                    SpaceSaved.shared.record(summary.freed, as: .movedToTrash)
                    updates.end()
                    progress(nil)
                    completion(summary)
                }
            }
        }

        let running = RunningApplications.running(in: appPaths)
        if running.isEmpty {
            move()
        } else {
            progress(work)
            RunningApplications.quit(running, completion: move)
        }
    }

    private static func order(_ path: String) -> Int {
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent().lastPathComponent
        switch parent {
        case "LaunchDaemons", "LaunchAgents": return 1
        case "PrivilegedHelperTools": return 2
        default: return path.lowercased().hasSuffix(".app") ? 0 : 3
        }
    }

    /// Asks Archify Helper to move the item. The administrator password is
    /// asked once and reused for five minutes. Runs off the main thread.
    private static func moveWithHelper(_ path: String, _ reviewed: ReviewedItem?, _ pending: PendingMove?) -> TrashOutcome {
        guard let reviewed, reviewed.matches(path) else {
            return TrashOutcome(path: path, trashedPath: nil, error: ReviewedItem.changedMessage)
        }
        if reviewed.protectsFolder(path) {
            return TrashOutcome(path: path, trashedPath: nil, error: TrashPolicy.Refusal.importantFolder.message)
        }
        let reply = TrashMoveReply(findMove: {
            guard let place = reviewed.currentPath, place != path, UndoStore.isTrashItem(place) else { return nil }
            return place
        }, lateMove: { trashed in
            guard let item = TrashedItem(original: pending?.original ?? path, trashed: trashed, resolved: true) else { return }
            let record = UndoRecord(kind: .trash, name: (path as NSString).lastPathComponent, count: 1, size: 0)
            if UndoStore().add(record, items: [item]) { pending?.finish() }
        })
        // The helper ends a job once its file has moved.
        let folder = (path as NSString).deletingLastPathComponent
        let isDaemon = folder == "/Library/LaunchDaemons"
        let label = isDaemon || folder == "/Library/LaunchAgents" ? NSDictionary(contentsOfFile: path)?["Label"] as? String : nil
        let wasLoaded = label.flatMap { LaunchControl.isLoaded($0, isDaemon: isDaemon) }
        let done = DispatchSemaphore(value: 0)
        var outcome = TrashOutcome(path: path, trashedPath: nil, error: nil)
        HelperToolManager.shared.interactWithHelperTool(command: .moveItemToTrash(path: path, token: reviewed.token, reply: reply)) { success, message in
            outcome = success
                ? TrashOutcome(path: path, trashedPath: message ?? path, error: nil)
                : TrashOutcome(path: path, trashedPath: nil, error: message ?? "Archify Helper couldn't move it.",
                               needsRecovery: message?.hasPrefix(SecureTrashMover.recoveryWarning) == true)
            done.signal()
        }
        // The helper has a deadline of its own, once the password is in.
        done.wait()
        if outcome.succeeded, let label {
            if let wasLoaded {
                outcome.job = !wasLoaded ? .wasNotLoaded : LaunchControl.isGone(label, isDaemon: isDaemon) ? .stopped : .stillLoaded
            } else {
                outcome.job = .unknown
            }
        }
        if HelperToolManager.isProtectedAppRefusal(outcome.error) {
            DispatchQueue.main.async {
                HelperAccess.shared.present(.fullDiskAccessNeeded, retry: nil)
            }
        }
        return outcome
    }
}

/// Lists what would move to the Trash, to pick from.
struct TrashReviewScreen: View {
    @Environment(\.colorScheme) private var scheme
    let review: TrashReview
    let back: () -> Void
    let onConfirm: ([String]) -> Void
    @State private var selection: Set<String>
    @State private var isAskingAgain = false

    init(review: TrashReview, back: @escaping () -> Void, onConfirm: @escaping ([String]) -> Void) {
        self.review = review
        self.back = back
        self.onConfirm = onConfirm
        _selection = State(initialValue: Set(
            review.items.filter { $0.isPreselected && $0.refusal == nil }.map(\.path)
        ))
    }

    private var openApps: [NSRunningApplication] {
        RunningApplications.running(in: review.appPaths(for: selection))
    }

    /// An app on the list that stays while something it uses goes.
    private var keptApp: TrashReviewItem? {
        let using = Set(review.items.filter { selection.contains($0.path) }.flatMap(\.appPaths))
        return review.items.first { $0.path.lowercased().hasSuffix(".app") && using.contains($0.path) && !selection.contains($0.path) }
    }

    /// Roughly how tall all the rows are. Notes take a line of their own.
    private var listHeight: CGFloat {
        review.items.reduce(12) { height, item in
            let lines = (item.refusal != nil || item.warning != nil ? 1 : 0) + (item.refusal == nil && item.note != nil ? 1 : 0)
            return height + 54 + CGFloat(lines) * 18
        }
    }

    private var movable: [String] { review.items.filter { $0.refusal == nil }.map(\.path) }

    private var selectedSize: UInt64 {
        review.items.filter { selection.contains($0.path) }.reduce(0) { $0 + ($1.size ?? 0) }
    }

    var body: some View {
        ArchifyReviewScreen(title: review.title, message: review.message, back: back) {
            VStack(alignment: .leading, spacing: 14) {
                if !openApps.isEmpty {
                    ArchifyNotice(
                        title: "Archify will ask \(ListFormatter.localizedString(byJoining: RunningApplications.names(of: openApps))) to quit",
                        message: "If any apps stay open, nothing moves.",
                        kind: .warning
                    )
                }

                if let app = keptApp {
                    ArchifyNotice(
                        title: "“\(app.title)” stays",
                        message: app.refusal == nil
                            ? "You didn't select the app, only its data. It may lose settings or documents, or stop working."
                            : "Archify can't move the app, so only the data you select goes. The app may lose settings or documents, or stop working.",
                        kind: .warning
                    )
                }

                // A short list ends below its last row.
                ArchifyRowList(data: review.items, fills: true, isFixed: true) { row(for: $0) }
                    .frame(maxHeight: max(listHeight, 120))
            }
        } bar: {
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(selection.isEmpty ? "Nothing is selected" : "\(FootprintFormat.size(selectedSize)) selected")
                        .font(.headline)
                    Text("\(selection.count.formatted()) of \(review.items.count.formatted()) items")
                        .font(.caption)
                        .foregroundStyle(Color.primary.opacity(0.78))
                }
                .monospacedDigit()
                if selection.count < movable.count {
                    Button("Select All") { selection = Set(movable) }
                }
                Spacer(minLength: 0)
                Button(openApps.isEmpty ? review.actionTitle : "Quit and \(review.actionTitle)") {
                    if risky.isEmpty { confirm() } else { isAskingAgain = true }
                }
                .buttonStyle(ArchifyMainButtonStyle())
                .disabled(selection.isEmpty)
            }
        }
        .alert(
            selection.count == 1 && risky.count == 1
                ? "Move “\(risky[0].title)” to the Trash?"
                : "Move all \(selection.count.formatted()) selected items to the Trash?",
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
        var lines = risky.prefix(5).map { "“\($0.title)” in \(SpaceFormat.location($0.path))\n\($0.warning ?? "")" }
        if risky.count > 5 { lines.append("And \(risky.count - 5) more, marked in the list.") }
        return lines.joined(separator: "\n\n")
    }

    private func confirm() {
        let paths = review.items.map(\.path).filter(selection.contains)
        back()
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
            .accessibilityLabel("\(item.title), \(item.detail)")
            .accessibilityHint(item.path)

            Image(nsImage: NSWorkspace.shared.icon(forFile: item.path))
                .resizable()
                .frame(width: 24, height: 24)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(item.detail)
                    .font(.caption)
                    .foregroundStyle(Color.primary.opacity(0.78))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let message = item.refusal?.message ?? item.warning {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(scheme == .dark ? Color.orange : Color(hex: 0x863600))
                }
                if item.refusal == nil, let note = item.note {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(Color.primary.opacity(0.78))
                }
            }
            .help(item.path)

            Spacer(minLength: 8)

            Text(item.size.map(FootprintFormat.size) ?? "No access")
                .monospacedDigit()

            Button {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
            } label: {
                Image(systemName: "arrow.right.circle")
            }
            .buttonStyle(.borderless)
            .help("Show in Finder")
            .accessibilityLabel("Show \(item.title), \(item.detail) in Finder")
        }
        .padding(.vertical, 7)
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

// MARK: - After a move

/// Deletes what Archify moved to the Trash, when the person asks for it.
final class TrashCleaner: ObservableObject {
    static let shared = TrashCleaner()

    @Published private(set) var deleting: UUID?
    @Published private(set) var work: TrashWork?
    /// By the summary of the move.
    @Published private(set) var results: [UUID: TrashDeletion] = [:]

    func delete(_ summary: TrashSummary) {
        // Undo may be putting the same items back.
        guard deleting == nil, results[summary.id] == nil, summary.canDelete, UndoViewModel.shared.undoing == nil else { return }
        deleting = summary.id
        DispatchQueue.global(qos: .userInitiated).async {
            let updates = LatestUpdate<TrashWork> { self.work = $0 }
            let result = TrashDeletion.delete(summary.copies, progress: updates.post)
            DispatchQueue.main.async {
                updates.end()
                self.work = nil
                self.results[summary.id] = result
                self.deleting = nil
                // Undo no longer lists moves with nothing left to put back.
                UndoViewModel.shared.load()
            }
        }
    }

    static func openTrash() {
        NSWorkspace.shared.open(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash"))
    }
}

/// Says what is in the Trash now, that it still uses space, and what to do.
struct TrashNotice: View {
    let summary: TrashSummary
    /// In place of the summary's own.
    var title: String?
    /// Goes before the message.
    var note = ""
    var isWarning = false
    var onDismiss: (() -> Void)?

    @ObservedObject private var cleaner = TrashCleaner.shared
    @ObservedObject private var undo = UndoViewModel.shared
    @State private var isAsking = false

    private var result: TrashDeletion? { cleaner.results[summary.id] }

    private static func items(_ count: Int) -> String { count == 1 ? "1 item" : "\(count.formatted()) items" }

    var body: some View {
        ArchifyNotice(
            title: result.map { $0.deleted == 0 ? "Nothing was deleted" : "Deleted \(Self.items($0.deleted)) for good" }
                ?? (summary.needsRecovery ? summary.title : title ?? summary.title),
            message: result.map(message) ?? (summary.wasCanceled ? "You stopped before the end. " : "") + note + summary.message,
            kind: isWarning || !summary.failed.isEmpty || result?.problems.isEmpty == false ? .warning : .success,
            onDismiss: onDismiss,
            canUndo: summary.isUndoable && result.map { !$0.problems.isEmpty } ?? true,
            actions: showsActions ? AnyView(actions) : nil
        )
        .confirmationDialog(
            "Delete \(Self.items(summary.copies.count)) for good?", isPresented: $isAsking, titleVisibility: .visible
        ) {
            Button("Delete Now", role: .destructive) { cleaner.delete(summary) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This deletes \(names) from the Trash\(size > 0 ? " and frees about \(FootprintFormat.size(size))" : ""). You can't undo it or put them back. Anything else in your Trash stays.")
        }
    }

    private var size: UInt64 { summary.copies.reduce(0) { $0 + $1.item.size } }

    private var names: String {
        let shown = summary.copies.prefix(3).map { "“\($0.name)”" }, left = summary.copies.count - shown.count
        return ListFormatter.localizedString(byJoining: shown + (left > 0 ? ["\(left.formatted()) more"] : []))
    }

    /// Nothing is left in the Trash once all of it was deleted.
    private var showsActions: Bool {
        guard let result else { return !summary.moved.isEmpty || summary.needsRecovery }
        return !result.problems.isEmpty || summary.copies.count < summary.moved.count
    }

    @ViewBuilder
    private var actions: some View {
        if cleaner.deleting == summary.id {
            VStack(alignment: .leading, spacing: 6) {
                Text("Deleting \(cleaner.work?.title ?? "")…")
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                ProgressView(value: cleaner.work?.fraction).progressViewStyle(.linear)
                if let work = cleaner.work { ArchifyWorkStatus(work: work).font(.caption) }
            }
        } else {
            buttons
        }
    }

    private var buttons: some View {
        HStack(spacing: 8) {
            Button("Open Trash", action: TrashCleaner.openTrash)
            if result == nil, summary.canDelete {
                Button("Delete \(summary.copies.count == 1 ? "It" : "These") Now…") { isAsking = true }
                    .disabled(cleaner.deleting != nil || undo.undoing != nil)
            }
        }
    }

    private func message(_ result: TrashDeletion) -> String {
        let other = summary.moved.count - summary.copies.count
        return [
            result.size > 0 ? "About \(FootprintFormat.size(result.size)) is free now." : nil,
            result.missing > 0 ? "\(Self.items(result.missing)) \(result.missing == 1 ? "was" : "were") no longer in the Trash." : nil,
            other > 0 ? "\(Self.items(other)) \(other == 1 ? "is" : "are") still in the Trash, because Archify couldn't check \(other == 1 ? "it" : "them")." : nil,
            result.problems.isEmpty ? nil : result.problems.prefix(4).joined(separator: "\n")
                + (result.problems.count > 4 ? "\n…and \(result.problems.count - 4) more." : ""),
            summary.failed.isEmpty ? nil : summary.failures
        ].compactMap { $0 }.joined(separator: "\n")
    }
}
