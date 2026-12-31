//
//  ShrinkView.swift
//  archify
//

import AppKit
import SwiftUI

/// How a run over many files went.
struct ShrinkSummary: Equatable {
    var done = 0
    var freed: UInt64 = 0
    var unchanged: [FileSwap.Reason: Int] = [:]
    var failed = 0
    var firstError: String?
    /// For each file that has two versions now, where the other one is.
    var kept: [String] = []
    var wasCanceled = false

    mutating func add(_ outcome: FileSwap.Outcome) {
        switch outcome {
        case .replaced(let bytes):
            done += 1
            freed += bytes
        case .unchanged(let reason): unchanged[reason, default: 0] += 1
        case .failed(let message):
            failed += 1
            if firstError == nil { firstError = message }
        case .kept(let message): kept.append(message)
        }
    }

    /// Why some files are as they were, in one or two sentences.
    var leftAlone: String? {
        func files(_ count: Int) -> String { count == 1 ? "1 file" : "\(count.formatted()) files" }
        var parts: [String] = []
        if let count = unchanged[.open] { parts.append("\(files(count)) \(count == 1 ? "is" : "are") open in an app") }
        if let count = unchanged[.changed] { parts.append("\(files(count)) changed or moved since the scan") }
        if let count = unchanged[.unsupported] { parts.append("\(files(count)) can't be replaced safely") }
        var text = parts.isEmpty ? nil : "Left as they were: " + parts.joined(separator: ", ") + "."
        // What someone has to know comes first.
        if !kept.isEmpty { text = (kept + [text].compactMap { $0 }).joined(separator: " ") }
        if failed > 0 {
            let message = "\(files(failed)) couldn't be changed and \(failed == 1 ? "is" : "are") as before\(firstError.map { ": \($0)" } ?? ".")"
            text = [text, message].compactMap { $0 }.joined(separator: " ")
        }
        return text
    }
}

/// Runs `FileSwap` over many files and counts what happened, telling the
/// main thread a few times a second.
private final class ShrinkRun {
    private let lock = NSLock()
    private var summary = ShrinkSummary()
    private var finished: UInt64 = 0
    /// What the files in the journal freed.
    private var freed: UInt64 = 0
    private let journal: UndoJournal
    private var lastReport = Date.distantPast
    private let total: UInt64
    private let report: (Double, ShrinkSummary) -> Void

    init(_ kind: UndoRecord.Kind, total: UInt64, report: @escaping (Double, ShrinkSummary) -> Void) {
        journal = UndoJournal(kind)
        self.total = max(total, 1)
        self.report = report
    }

    /// So they can be undone, also if Archify or the Mac stops right after.
    /// If this isn't true, `FileSwap` puts the originals back.
    func remember(_ files: [FileSwap.Finished]) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let items = files.compactMap { ShrunkFile(path: $0.path, stamp: $0.new) }
        let size = files.reduce(freed) { $0 + $1.freed }
        guard items.count == files.count,
              journal.add(items, size: size, name: ((items.first?.path ?? "") as NSString).lastPathComponent, isRetried: true) else { return false }
        freed = size
        return true
    }

    func add(_ outcome: FileSwap.Outcome, size: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        summary.add(outcome)
        finished += size
        guard Date().timeIntervalSince(lastReport) > 0.15 else { return }
        lastReport = Date()
        let fraction = min(Double(finished) / Double(total), 1), current = summary
        DispatchQueue.main.async { self.report(fraction, current) }
    }

    /// Called once the run is over.
    func finish() {
        lock.lock()
        defer { lock.unlock() }
        journal.finish(size: freed)
    }

    var result: ShrinkSummary {
        lock.lock()
        defer { lock.unlock() }
        return summary
    }
}

private enum ShrinkDisk {
    /// Why the disk `path` is on can't do this, or nil.
    static func refusal(for path: String, sharing: Bool) -> String? {
        var info = statfs()
        guard statfs(path, &info) == 0 else { return "Archify can't read it." }
        let type = withUnsafeBytes(of: info.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        if type == "apfs" { return nil }
        return sharing
            ? "Files can share storage only on disks that use APFS, the format Macs use."
            : "Archify can compress files only on disks that use APFS, the format Macs use."
    }

    static func choose(_ prompt: String, sharing: Bool, rules: ShrinkRules, completion: @escaping (Result<String, Refusal>) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = prompt
        panel.begin { response in
            guard response == .OK, let chosen = panel.url?.path else { return }
            let path = TrashPolicy.realPath(chosen) ?? chosen
            if let reason = rules.refusal(for: path) ?? refusal(for: path, sharing: sharing) {
                completion(.failure(Refusal(name: (path as NSString).lastPathComponent, reason: reason)))
            } else {
                completion(.success(path))
            }
        }
    }

    struct Refusal: Error, Equatable {
        let name: String
        let reason: String
    }
}

// MARK: - Duplicates

final class DuplicatesViewModel: ObservableObject {
    enum Phase { case idle, scanning, found, merging, removing }

    /// Keep Only One, a page at a time: the file to keep, then the others.
    enum KeepStep: Identifiable {
        case choose(DuplicateGroup, chosen: String?)
        case review(TrashReview, of: DuplicateGroup, KeepOnlyOne)

        var id: String {
            switch self {
            case .choose(let group, _): return group.id
            case .review(let review, _, _): return review.id.uuidString
            }
        }
    }

    @Published private(set) var phase = Phase.idle
    @Published private(set) var groups: [DuplicateGroup] = []
    @Published var keepStep: KeepStep?
    @Published private(set) var isPreparing = false
    @Published private(set) var trashed: TrashSummary?
    private var keepRequest: UUID?
    /// Folders the scan couldn't read.
    @Published private(set) var unread: [String] = []
    @Published private(set) var selection: Set<String> = []
    @Published private(set) var step = DuplicateScanner.Step.listing(files: 0)
    @Published private(set) var progress = 0.0
    @Published private(set) var running = ShrinkSummary()
    @Published private(set) var summary: ShrinkSummary?
    @Published private(set) var problem: (title: String, message: String)?
    @Published private(set) var root = SpaceKind.home
    let control = RunControl()
    private let rules = ShrinkRules()

    var isBusy: Bool { phase == .scanning || phase == .merging || phase == .removing }
    var savings: UInt64 { groups.reduce(0) { $0 + $1.savings } }
    var selected: [DuplicateGroup] { groups.filter { selection.contains($0.id) } }

    func chooseFolder() {
        ShrinkDisk.choose("Scan", sharing: true, rules: rules) { [weak self] result in
            switch result {
            case .success(let path): self?.scan(path)
            case .failure(let refusal): self?.problem = ("“\(refusal.name)” can't be scanned", refusal.reason)
            }
        }
    }

    /// - Parameter completion: Gets whether the scan reached its end.
    func scan(_ path: String? = nil, completion: ((Bool) -> Void)? = nil) {
        guard !isBusy else {
            completion?(false)
            return
        }
        let previousRoot = root
        root = path ?? root
        let root = root
        let previous = phase
        problem = nil
        summary = nil
        trashed = nil
        step = .listing(files: 0)
        phase = .scanning
        control.begin()
        var lastReport = Date.distantPast
        DispatchQueue.global(qos: .userInitiated).async { [rules, control] in
            // The scanner reports one step at a time.
            var unread: [String] = []
            let groups = DuplicateScanner(rules: rules).groups(in: [root], control: control, unread: { unread = $0 }) { step in
                if case .comparing(let done, let total) = step, done < total, done > 0, Date().timeIntervalSince(lastReport) < 0.1 { return }
                lastReport = Date()
                DispatchQueue.main.async { self.step = step }
            }
            DispatchQueue.main.async {
                control.finish()
                if let groups {
                    self.groups = groups
                    self.unread = unread
                    self.selection = Set(groups.map(\.id))
                    self.phase = .found
                } else {
                    // What an earlier scan found is still listed.
                    self.root = previousRoot
                    self.phase = previous
                }
                completion?(groups != nil)
            }
        }
    }

    func setSelected(_ id: String, _ isSelected: Bool) {
        if isSelected { selection.insert(id) } else { selection.remove(id) }
    }

    func selectAll() { selection = Set(groups.map(\.id)) }
    func selectNone() { selection = [] }
    func dismissSummary() { summary = nil }
    func dismissTrashed() { trashed = nil }

    // MARK: Keep Only One

    func startKeeping(_ group: DuplicateGroup) {
        guard phase == .found else { return }
        keepStep = .choose(group, chosen: nil)
    }

    /// Lists the files other than `path`, with why each may be needed.
    func reviewOthers(of group: DuplicateGroup, keeping path: String) {
        guard phase == .found, !isPreparing, let keep = KeepOnlyOne(group, keeping: path) else { return }
        isPreparing = true
        let request = UUID()
        keepRequest = request
        DispatchQueue.global(qos: .userInitiated).async {
            let review = Self.review(keep, name: group.name)
            DispatchQueue.main.async {
                self.isPreparing = false
                // Back was pressed, or the page was left.
                guard self.keepRequest == request, self.phase == .found else { return }
                self.keepStep = .review(review, of: group, keep)
            }
        }
    }

    func forgetKeeping() {
        keepRequest = nil
        keepStep = nil
    }

    private static func review(_ keep: KeepOnlyOne, name: String) -> TrashReview {
        let policy = TrashPolicy(allowedDirectories: Array(Set(keep.others.map { ($0.path as NSString).deletingLastPathComponent })))
        var markers: [String: Bool] = [:], projects: [String: Bool] = [:]
        let items = keep.others.map { file -> TrashReviewItem in
            let contents = SpaceContents.read(file.path, markers: &markers)
            let warning = [
                KeepOnlyOne.project(of: file.path, known: &projects).map(KeepOnlyOne.projectWarning),
                contents.flatMap { SpaceTrashRules.warning(path: file.path, isDirectory: false, contents: $0, isInCloud: $0.isInCloud, isSynced: $0.isSynced) }
            ].compactMap { $0 }.joined(separator: " ")
            return TrashReviewItem(
                path: file.path,
                title: (file.path as NSString).lastPathComponent,
                detail: SpaceFormat.location(file.path),
                size: contents == nil ? nil : FileStorage(path: file.path)?.own,
                note: contents.flatMap { $0.shared > 0 ? "Another copy uses the same storage, so this frees little or no space." : nil },
                refusal: contents == nil ? .missing
                    : policy.refusal(for: file.path) ?? SpaceTrashRules.refusal(path: file.path, kind: .yours).map(TrashPolicy.Refusal.contents),
                isPreselected: warning.isEmpty,
                warning: warning.isEmpty ? nil : warning
            )
        }
        let kept = (keep.kept.path as NSString).lastPathComponent
        let isRisky = items.contains { $0.refusal == nil && $0.warning != nil }
        return TrashReview(
            title: "Move the other \(items.count == 1 ? "file" : "\(items.count.formatted()) files") to the Trash?",
            message: "“\(kept)” in \(SpaceFormat.location(keep.kept.path)) stays."
                + (isRisky ? " Files that something may still need aren't selected." : "")
                + " You can put files back until you empty the Trash. The space is free after that.",
            actionTitle: "Move to Trash",
            items: items,
            appPaths: [],
            policy: policy,
            reviewed: ReviewedItem.all(items.map(\.path))
        )
    }

    func moveOthers(_ paths: [String], review: TrashReview, of group: DuplicateGroup, _ keep: KeepOnlyOne) {
        forgetKeeping()
        guard phase == .found, !paths.isEmpty else { return }
        phase = .removing
        summary = nil
        trashed = nil
        control.begin()
        TrashAction.run(
            paths, reviewed: review.reviewed,
            sizes: Dictionary(review.items.map { ($0.path, $0.size ?? 0) }, uniquingKeysWith: { first, _ in first }),
            policy: review.policy, quitting: [], control: control,
            // Asked about all of them first, then about each right before it
            // moves. That is when it is compared, so Cancel works in between.
            check: { asked in
                guard asked.count == 1, let reason = keep.reasonToStay(asked[0]) else { return [:] }
                return [asked[0]: reason]
            }
        ) { result in
            self.control.finish()
            let left = group.removing(Set(result.moved.map(\.path)), keeping: keep.kept)
            self.groups = self.groups.compactMap { $0.id == group.id ? left : $0 }
            if left == nil { self.selection.remove(group.id) }
            self.trashed = result
            self.phase = .found
        }
    }

    // MARK: Merging

    /// - Parameter only: The files to merge instead of those selected now.
    func merge(only: [DuplicateGroup]? = nil, completion: (() -> Void)? = nil) {
        let chosen = only ?? selected
        guard phase == .found, !chosen.isEmpty else {
            completion?()
            return
        }
        phase = .merging
        summary = nil
        trashed = nil
        progress = 0
        running = ShrinkSummary()
        control.begin()
        DispatchQueue.global(qos: .userInitiated).async { [rules, control] in
            let run = ShrinkRun(.merge, total: chosen.reduce(0) { $0 + $1.length * UInt64($1.copies.count) }) { fraction, summary in
                guard self.phase == .merging else { return }
                self.progress = fraction
                self.running = summary
            }
            let recheck = ShrinkRecheck(rules)
            let swap = FileSwap(recheck: recheck)
            swap.remember = run.remember
            let lock = NSLock()
            var finished: Set<String> = []
            var partial: [String: DuplicateGroup] = [:]
            FileWalk.each(chosen, cores: 3, control: control) { group in
                for (index, copy) in group.copies.enumerated() {
                    guard control.checkpoint() else {
                        // Only the unprocessed copies can still save space.
                        if index > 0 {
                            let left = DuplicateGroup(source: group.source, copies: Array(group.copies[index...]), id: group.id)
                            lock.lock()
                            partial[group.id] = left
                            lock.unlock()
                        }
                        return
                    }
                    guard recheck.allows(copy.path), recheck.allows(group.source.path) else {
                        run.add(.unchanged(.changed), size: group.length)
                        continue
                    }
                    swap.beginMerge(copy.path, expecting: copy.stamp, with: group.source.path, expecting: group.source.stamp) { outcome, _ in
                        run.add(outcome, size: group.length)
                    }
                }
                lock.lock()
                finished.insert(group.id)
                lock.unlock()
            }
            swap.settle()
            run.finish()
            DispatchQueue.main.async {
                var result = run.result
                result.wasCanceled = control.isCanceled
                control.finish()
                self.groups.removeAll { finished.contains($0.id) }
                if !partial.isEmpty { self.groups = self.groups.map { partial[$0.id] ?? $0 } }
                self.selection.subtract(finished)
                self.summary = result
                SpaceSaved.shared.record(result.freed, as: .mergedDuplicates)
                self.phase = .found
                completion?()
            }
        }
    }
}

private struct UnreadNotice: View {
    let folders: [String]

    var body: some View {
        let more = folders.count - 3
        ArchifyNotice(
            title: folders.count == 1 ? "1 folder couldn't be read" : "\(folders.count.formatted()) folders couldn't be read",
            message: "Files in \(folders.count == 1 ? "it" : "them") aren't listed or counted here: "
                + folders.prefix(3).map(\.abbreviatedPath).joined(separator: ", ") + (more > 0 ? ", and \(more.formatted()) more." : "."),
            kind: .info
        )
    }
}

struct DuplicatesView: View {
    @EnvironmentObject private var model: DuplicatesViewModel
    @State private var expanded: Set<String> = []
    @State private var isConfirming = false

    private var showsActionBar: Bool { (model.phase == .found || model.phase == .removing) && !model.groups.isEmpty }

    var body: some View {
        ArchifyPage(fillsHeight: showsActionBar) {
            HStack(alignment: .top, spacing: 14) {
                ArchifyPageHeader(
                    title: "Merge Duplicates",
                    subtitle: "Free the space identical files take, without deleting any of them.",
                    tone: .teal
                )
                if model.phase == .found {
                    Button { model.scan() } label: { Label("Scan Again", systemImage: "arrow.clockwise") }
                    Button("Other Folder…") { model.chooseFolder() }
                }
            }
            if let problem = model.problem {
                ArchifyNotice(title: problem.title, message: problem.message, kind: .warning)
            }
            if let summary = model.summary { ShrinkResult(summary: summary, verb: "Merged", onDismiss: model.dismissSummary) }
            if let trashed = model.trashed {
                ArchifyNotice(
                    title: trashed.title,
                    message: (trashed.wasCanceled ? "You stopped before the end. " : "") + trashed.message,
                    kind: trashed.failed.isEmpty ? .success : .warning,
                    onDismiss: model.dismissTrashed,
                    canUndo: trashed.isUndoable
                )
            }
            switch model.phase {
            case .idle: intro
            case .scanning: scanning
            case .merging:
                ShrinkProgress(title: "Merging identical files", summary: model.running, fraction: model.progress, control: model.control)
            case .found, .removing:
                // The list stays, so it doesn't jump back to its top.
                if model.phase == .removing {
                    ArchifyProgressCard(title: "Moving to the Trash…", detail: "Archify compares each file with the one you keep first.", control: model.control)
                }
                if !model.unread.isEmpty { UnreadNotice(folders: model.unread) }
                found.disabled(model.phase == .removing)
            }
        }
        .archifyActionBar(isShown: showsActionBar) { actionBar.disabled(model.phase == .removing) }
        .confirmationDialog(
            "Merge \(copies.formatted()) \(copies == 1 ? "copy" : "copies")?",
            isPresented: $isConfirming,
            titleVisibility: .visible
        ) {
            Button("Merge") { model.merge() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Every file stays where it is and opens as before. Archify compares each pair byte by byte first. If you change one later, the others stay the same. You can undo this on the Undo page.")
        }
        .archifyReview(item: $model.keepStep) { step in
            switch step {
            case .choose(let group, let chosen):
                KeepOnlyOneScreen(group: group, chosen: chosen, isPreparing: model.isPreparing, back: model.forgetKeeping) {
                    model.reviewOthers(of: group, keeping: $0)
                }
            case .review(let review, let group, let keep):
                TrashReviewScreen(review: review, back: { model.keepStep = .choose(group, chosen: keep.kept.path) }) {
                    model.moveOthers($0, review: review, of: group, keep)
                }
            }
        }
        .onDisappear { model.forgetKeeping() }
    }

    private var copies: Int { model.selected.reduce(0) { $0 + $1.copies.count } }

    private var intro: some View {
        ShrinkIntro(
            tone: .teal,
            title: "Identical files can share one place on your disk",
            points: [
                ("doc.on.doc", "All files stay", "Each one keeps its name, folder, dates, and tags. Only the storage behind them is shared."),
                ("pencil", "Each one stays separate", "Change one file, and the others don't change. macOS does the same when you duplicate a file in Finder."),
                ("externaldrive", "Copies on other disks are full size", "Backups and files you send to someone take as much space as before.")
            ],
            action: "Scan Your Home Folder",
            start: { model.scan(SpaceKind.home) },
            other: "Choose a Folder…",
            startOther: model.chooseFolder
        )
    }

    private var scanning: some View {
        var title = "Listing files…", detail = "", fraction: Double?
        switch model.step {
        case .listing(let files): detail = files == 0 ? "" : "\(files.formatted()) files so far"
        case .comparing(let done, let total):
            title = "Comparing files of the same size…"
            detail = "\(FootprintFormat.size(done)) of \(FootprintFormat.size(total)) read"
            fraction = total == 0 ? 1 : Double(done) / Double(total)
        }
        return ArchifyProgressCard(title: title, detail: detail, progress: fraction, control: model.control)
    }

    @ViewBuilder private var found: some View {
        if model.groups.isEmpty {
            if model.summary == nil {
                ArchifyCard {
                    ArchifyEmptyState(
                        title: "No duplicates to merge",
                        message: "Archify found no files of 1 MB or more that it could merge in \(SpaceFormat.location(model.root + "/x")).",
                        systemImage: "checkmark.circle"
                    )
                }
            }
        } else {
            ArchifyCard(
                title: "\(FootprintFormat.size(model.savings)) in identical files",
                subtitle: "\(model.groups.count.formatted()) \(model.groups.count == 1 ? "file has" : "files have") copies. Your Library, apps, and folders Archify knows are synced aren't included."
            ) {
                ArchifyRowList(data: model.groups, fills: true, isFixed: true) { row($0) }
            }
        }
    }

    private func row(_ group: DuplicateGroup) -> some View {
        let isSelected = model.selection.contains(group.id)
        return HStack(alignment: .top, spacing: 10) {
            Button { model.setSelected(group.id, !isSelected) } label: { ArchifySelectionMark(isSelected: isSelected) }
                .buttonStyle(.plain)
                .accessibilityLabel("Merge \(group.copies.count.formatted()) \(group.copies.count == 1 ? "copy" : "copies") of \(group.name), frees \(FootprintFormat.size(group.savings))")
                .accessibilityValue(isSelected ? "Selected" : "Not selected")
                .padding(.top, 13)
            ArchifyDisclosure(isExpanded: Binding(
                get: { expanded.contains(group.id) },
                set: { if $0 { expanded.insert(group.id) } else { expanded.remove(group.id) } }
            )) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        Button("Keep Only One…") { model.startKeeping(group) }
                            .controlSize(.small)
                            .accessibilityLabel("Keep only one \(group.name)")
                        Text("Move the others to the Trash instead of merging.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.bottom, 4)
                    ForEach(group.files.prefix(50), id: \.path) { file in
                        HStack(spacing: 8) {
                            Text(SpaceFormat.location(file.path) + "/" + (file.path as NSString).lastPathComponent)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(file.path)
                            Spacer(minLength: 8)
                            Button("Show in Finder") {
                                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: file.path)])
                            }
                            .buttonStyle(.link)
                            .font(.caption)
                            .accessibilityLabel("Show \(file.path.abbreviatedPath) in Finder")
                        }
                    }
                    if group.files.count > 50 {
                        Text("And \((group.files.count - 50).formatted()) more.").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.leading, 18)
                .padding(.bottom, 10)
            } label: {
                HStack(spacing: 10) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: group.source.path))
                        .resizable()
                        .frame(width: 28, height: 28)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(group.name)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text("\(group.files.count.formatted()) files of \(FootprintFormat.size(group.length))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Text(FootprintFormat.size(group.savings))
                        .font(.subheadline.weight(.semibold))
                        .monospacedDigit()
                }
                .padding(.vertical, 8)
            }
        }
    }

    private var actionBar: some View {
        let selected = model.selected
        return HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(selected.isEmpty ? "Nothing selected" : "Frees \(FootprintFormat.size(selected.reduce(0) { $0 + $1.savings }))")
                    .font(.headline)
                    .monospacedDigit()
                Text(selected.isEmpty ? "Select the files you want to merge." : "No file is deleted.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Menu("Select") {
                Button("All") { model.selectAll() }
                Button("None") { model.selectNone() }
            }
            .fixedSize()
            Button("Merge…") { isConfirming = true }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(selected.isEmpty)
        }
    }
}

/// Where someone picks the file that stays. Nothing is picked for them.
private struct KeepOnlyOneScreen: View {
    private struct Choice: Identifiable {
        var id: String { file.path }
        let file: DuplicateGroup.File
        let name: String
        let detail: String
    }

    let group: DuplicateGroup
    let isPreparing: Bool
    let back: () -> Void
    let onContinue: (String) -> Void
    private let choices: [Choice]
    @State private var chosen: String?
    @State private var search = ""

    init(group: DuplicateGroup, chosen: String?, isPreparing: Bool, back: @escaping () -> Void, onContinue: @escaping (String) -> Void) {
        self.group = group
        self.isPreparing = isPreparing
        self.back = back
        self.onContinue = onContinue
        choices = group.files.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }.map { file in
            let changed = Date(timeIntervalSince1970: TimeInterval(file.stamp.modifiedSeconds)).formatted(date: .abbreviated, time: .omitted)
            return Choice(file: file, name: (file.path as NSString).lastPathComponent, detail: "\(SpaceFormat.location(file.path)) · Changed \(changed)")
        }
        _chosen = State(initialValue: chosen)
    }

    var body: some View {
        let shown = search.isEmpty ? choices : choices.filter { $0.id.abbreviatedPath.localizedCaseInsensitiveContains(search) }
        ArchifyReviewScreen(
            title: "Which “\(group.name)” do you want to keep?",
            message: "These \(choices.count.formatted()) files are identical. Next, you choose which of the others go to the Trash. If an app, project or website uses a file from its folder, merge them instead.",
            back: back
        ) {
            VStack(alignment: .leading, spacing: 12) {
                if choices.count > 8 { ArchifySearchField(placeholder: "Search names and folders", text: $search) }
                if shown.isEmpty {
                    ArchifyEmptyState(title: "No matching files", message: "Try a different search.", systemImage: "magnifyingglass")
                } else {
                    ArchifyRowList(data: shown, fills: true, isFixed: true) { row($0) }
                        .frame(maxHeight: max(CGFloat(shown.count) * 52 + 12, 120))
                }
            }
        } bar: {
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(chosen.map { "Keeps “\(($0 as NSString).lastPathComponent)”" } ?? "Nothing is chosen yet")
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(chosen.map { SpaceFormat.location($0) } ?? "Choose the file that stays where it is.")
                        .font(.caption)
                        .foregroundStyle(Color.primary.opacity(0.78))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
                Button(isPreparing ? "Checking…" : "Review the Others") { if let chosen { onContinue(chosen) } }
                    .buttonStyle(ArchifyMainButtonStyle())
                    .disabled(chosen == nil || isPreparing)
            }
        }
    }

    private func row(_ choice: Choice) -> some View {
        let isChosen = chosen == choice.id
        return HStack(spacing: 10) {
            Button { chosen = choice.id } label: {
                HStack(spacing: 10) {
                    Image(systemName: isChosen ? "largecircle.fill.circle" : "circle")
                        .foregroundStyle(isChosen ? Color.accentColor : Color.secondary)
                        .font(.title3)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(choice.name).lineLimit(1).truncationMode(.middle)
                        Text(choice.detail)
                            .font(.caption)
                            .foregroundStyle(Color.primary.opacity(0.78))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isPreparing)
            .help(choice.id)
            .accessibilityLabel("Keep \(choice.name), \(choice.detail)")
            .accessibilityValue(isChosen ? "Selected" : "Not selected")

            Button {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: choice.id)])
            } label: {
                Image(systemName: "arrow.right.circle")
            }
            .buttonStyle(.borderless)
            .help("Show in Finder")
            .accessibilityLabel("Show \(choice.name) in Finder")
        }
        .frame(height: 52)
    }
}

// MARK: - Folders

final class FoldersViewModel: ObservableObject {
    enum Phase { case idle, scanning, found, compressing }

    @Published private(set) var phase = Phase.idle
    @Published private(set) var folders: [CompressibleFolder] = []
    @Published private(set) var selection: Set<String> = []
    @Published private(set) var current = ""
    @Published private(set) var progress = 0.0
    @Published private(set) var running = ShrinkSummary()
    @Published private(set) var summary: ShrinkSummary?
    @Published private(set) var problem: (title: String, message: String)?
    let control = RunControl()
    /// Folders the scans couldn't read.
    @Published private(set) var unread: [String] = []
    private let rules = ShrinkRules(includesHidden: true)

    var isBusy: Bool { phase == .scanning || phase == .compressing }
    var savings: UInt64 { folders.reduce(0) { $0 + $1.savings } }
    var selected: [CompressibleFolder] { folders.filter { selection.contains($0.id) } }

    func scan() {
        scan(FolderCompressionScanner.suggestions(rules: rules)) {
            self.folders = $0
            self.selection = Set($0.map(\.id))
        }
    }

    func addFolder() {
        ShrinkDisk.choose("Check", sharing: false, rules: rules) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let refusal): self.problem = ("“\(refusal.name)” can't be compressed", refusal.reason)
            case .success(let path):
                self.scan([path]) { found in
                    guard let folder = found.first else {
                        self.problem = (
                            "Nothing to compress in “\((path as NSString).lastPathComponent)”",
                            self.unread.contains { $0 == path || $0.hasPrefix(path + "/") }
                                ? "Archify couldn’t read the whole folder. It found less than 1 MB to save in the files it could check."
                                : "Archify found less than 1 MB to save in this folder."
                        )
                        return
                    }
                    // A folder inside another one would count twice.
                    self.folders.removeAll { $0.path == path || $0.path.hasPrefix(path + "/") || path.hasPrefix($0.path + "/") }
                    self.folders = (self.folders + [folder]).sorted { $0.savings > $1.savings }
                    self.selection.formIntersection(self.folders.map(\.id))
                    self.selection.insert(folder.id)
                }
            }
        }
    }

    private func scan(_ paths: [String], add: @escaping ([CompressibleFolder]) -> Void) {
        guard !isBusy else { return }
        let previous = phase
        problem = nil
        summary = nil
        current = ""
        progress = 0
        phase = .scanning
        control.begin()
        DispatchQueue.global(qos: .userInitiated).async { [rules, control] in
            var started = 0
            var unread: [String] = []
            let found = FolderCompressionScanner(rules: rules).folders(paths, control: control, unread: { unread = $0 }) { path in
                let fraction = Double(started) / Double(paths.count)
                started += 1
                DispatchQueue.main.async {
                    self.current = (path as NSString).lastPathComponent
                    self.progress = fraction
                }
            }
            DispatchQueue.main.async {
                control.finish()
                guard let found else {
                    self.phase = previous
                    return
                }
                self.unread = (self.unread.filter { old in !paths.contains { old == $0 || old.hasPrefix($0 + "/") } } + unread).sorted()
                add(found)
                self.phase = previous == .idle && self.folders.isEmpty && self.problem != nil ? .idle : .found
            }
        }
    }

    func setSelected(_ id: String, _ isSelected: Bool) {
        if isSelected { selection.insert(id) } else { selection.remove(id) }
    }

    func dismissSummary() { summary = nil }

    func compress() {
        let chosen = selected
        guard phase == .found, !chosen.isEmpty else { return }
        phase = .compressing
        summary = nil
        progress = 0
        running = ShrinkSummary()
        control.begin()
        DispatchQueue.global(qos: .userInitiated).async { [rules, control] in
            let files = chosen.flatMap(\.files)
            let run = ShrinkRun(.compress, total: files.reduce(0) { $0 + UInt64($1.stamp.length) }) { fraction, summary in
                guard self.phase == .compressing else { return }
                self.progress = fraction
                self.running = summary
            }
            let recheck = ShrinkRecheck(rules)
            let swap = FileSwap(recheck: recheck)
            swap.remember = run.remember
            let lock = NSLock()
            var finished: Set<String> = []
            // The same share of the Mac that optimizing apps may use.
            FileWalk.each(files, cores: ApplicationThinner.defaultParallelFiles, control: control) { file in
                if recheck.allows(file.path) {
                    swap.beginCompressing(file.path, expecting: file.stamp) { outcome, _ in run.add(outcome, size: UInt64(file.stamp.length)) }
                } else {
                    run.add(.unchanged(.changed), size: UInt64(file.stamp.length))
                }
                lock.lock()
                finished.insert(file.path)
                lock.unlock()
            }
            swap.settle()
            // After a cancel, what is left can go on later.
            let left = chosen.compactMap { folder -> CompressibleFolder? in
                let files = folder.files.filter { !finished.contains($0.path) }
                return files.isEmpty ? nil : CompressibleFolder(path: folder.path, size: folder.size, files: files, savings: files.reduce(0) { $0 + $1.savings })
            }
            run.finish()
            DispatchQueue.main.async {
                var result = run.result
                result.wasCanceled = control.isCanceled
                control.finish()
                let ids = Set(chosen.map(\.id))
                self.folders = (self.folders.filter { !ids.contains($0.id) } + left).sorted { $0.savings > $1.savings }
                self.selection.formIntersection(self.folders.map(\.id))
                self.summary = result
                SpaceSaved.shared.record(result.freed, as: .compressedFolders)
                self.phase = .found
            }
        }
    }
}

struct FoldersView: View {
    @EnvironmentObject private var model: FoldersViewModel
    @State private var isConfirming = false

    private var showsActionBar: Bool { model.phase == .found && !model.folders.isEmpty }

    var body: some View {
        ArchifyPage(fillsHeight: showsActionBar) {
            HStack(alignment: .top, spacing: 14) {
                ArchifyPageHeader(
                    title: "Compress Folders",
                    subtitle: "Make files you rarely change take less space. They open as usual.",
                    tone: .teal
                )
                if model.phase == .found {
                    Button { model.scan() } label: { Label("Scan Again", systemImage: "arrow.clockwise") }
                    Button("Add Folder…") { model.addFolder() }
                }
            }
            if let problem = model.problem {
                ArchifyNotice(title: problem.title, message: problem.message, kind: .warning)
            }
            if let summary = model.summary { ShrinkResult(summary: summary, verb: "Compressed", onDismiss: model.dismissSummary) }
            switch model.phase {
            case .idle: intro
            case .scanning:
                ArchifyProgressCard(title: "Trying out what compresses…", detail: model.current, progress: model.progress, control: model.control)
            case .compressing:
                ShrinkProgress(title: "Compressing files", summary: model.running, fraction: model.progress, control: model.control)
            case .found:
                if !model.unread.isEmpty { UnreadNotice(folders: model.unread) }
                found
            }
        }
        .archifyActionBar(isShown: showsActionBar) { actionBar }
        .confirmationDialog(
            "Compress \(fileCount.formatted()) \(fileCount == 1 ? "file" : "files")?",
            isPresented: $isConfirming,
            titleVisibility: .visible
        ) {
            Button("Compress") { model.compress() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Every app opens them as before, though very large files open a little slower. Archify checks that each one reads the same before it replaces the original. A file you change goes back to full size. You can undo this on the Undo page.")
        }
    }

    private var fileCount: Int { model.selected.reduce(0) { $0 + $1.files.count } }

    private var intro: some View {
        ShrinkIntro(
            tone: .teal,
            title: "macOS can keep files compressed on the disk",
            points: [
                ("doc.text", "Files stay files", "This isn't a zip. macOS unpacks a file as an app reads it, the way it does for its own apps."),
                ("clock", "Only files you left alone", "Archify picks files unchanged for 30 days, because compressed files open a little slower. A file you change goes back to full size."),
                ("photo", "Common media formats are skipped", "Many photos, songs and videos are already compressed. Text and code tend to compress well.")
            ],
            action: "Scan Your Home Folder",
            start: { model.scan() },
            other: "Choose a Folder…",
            startOther: model.addFolder
        )
    }

    @ViewBuilder private var found: some View {
        if model.folders.isEmpty {
            if model.summary == nil {
                ArchifyCard {
                    ArchifyEmptyState(title: "Nothing to compress", message: "Archify found no folder likely to save at least 1 MB. It skips files changed in the last 30 days.", systemImage: "checkmark.circle")
                }
            }
        } else {
            ArchifyCard(
                title: "About \(FootprintFormat.size(model.savings)) to gain",
                subtitle: "Based on a sample of files. Actual savings may differ. Your Library, apps, and folders Archify knows are synced aren't included."
            ) {
                ArchifyRowList(data: model.folders, fills: true, isFixed: true) { row($0) }
            }
        }
    }

    private func row(_ folder: CompressibleFolder) -> some View {
        let isSelected = model.selection.contains(folder.id)
        let name = FileManager.default.displayName(atPath: folder.path)
        return Button { model.setSelected(folder.id, !isSelected) } label: {
            HStack(spacing: 10) {
                ArchifySelectionMark(isSelected: isSelected)
                Image(nsImage: NSWorkspace.shared.icon(forFile: folder.path))
                    .resizable()
                    .frame(width: 28, height: 28)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(.subheadline.weight(.medium)).lineLimit(1).truncationMode(.middle)
                    Text("\(SpaceFormat.files(folder.files.count)) to compress, of \(FootprintFormat.size(folder.size)) in the folder")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Text("about \(FootprintFormat.size(folder.savings))")
                    .font(.subheadline.weight(.semibold))
                    .monospacedDigit()
            }
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(folder.path)
        .accessibilityValue(isSelected ? "Selected" : "Not selected")
        .contextMenu {
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: folder.path)]) }
        }
    }

    private var actionBar: some View {
        let selected = model.selected
        return HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(selected.isEmpty ? "Nothing selected" : "Frees about \(FootprintFormat.size(selected.reduce(0) { $0 + $1.savings }))")
                    .font(.headline)
                    .monospacedDigit()
                Text(selected.isEmpty ? "Select the folders you want to compress." : "No file is deleted.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Compress…") { isConfirming = true }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(selected.isEmpty)
        }
    }
}

// MARK: - Shared

/// What a page does and the button that starts it, before the first scan.
struct ShrinkIntro: View {
    let tone: ArchifyTone
    let title: String
    let points: [(icon: String, title: String, text: String)]
    let action: String
    let start: () -> Void
    var other: String?
    var startOther: () -> Void = {}

    var body: some View {
        ArchifyCard {
            VStack(alignment: .leading, spacing: 18) {
                Text(title).font(.title3.weight(.semibold))
                ForEach(points, id: \.title) { point in
                    HStack(alignment: .firstTextBaseline, spacing: 14) {
                        Image(systemName: point.icon)
                            .font(.system(size: 17))
                            .foregroundStyle(tone.left)
                            .frame(width: 24)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(point.title).font(.body.weight(.medium))
                            Text(point.text)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
                HStack(spacing: 10) {
                    Button(action, action: start)
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                    if let other { Button(other, action: startOther) }
                }
                .controlSize(.large)
                .padding(.top, 4)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 6)
        }
    }
}

private struct ShrinkProgress: View {
    let title: String
    let summary: ShrinkSummary
    let fraction: Double
    let control: RunControl

    var body: some View {
        ArchifyProgressCard(
            title: title,
            detail: "\(FootprintFormat.size(summary.freed)) freed, \(SpaceFormat.files(summary.done)) done",
            progress: fraction,
            control: control
        )
    }
}

private struct ShrinkResult: View {
    let summary: ShrinkSummary
    let verb: String
    let onDismiss: () -> Void

    var body: some View {
        ArchifyNotice(
            title: summary.done == 0
                ? summary.kept.isEmpty ? "Nothing changed" : summary.kept.count == 1 ? "1 file has two versions now" : "\(summary.kept.count.formatted()) files have two versions now"
                : "\(verb) \(SpaceFormat.files(summary.done)) and freed \(FootprintFormat.size(summary.freed))",
            message: [
                summary.wasCanceled ? "You stopped before the end. The rest is still listed." : nil,
                summary.leftAlone,
                summary.done > 0 ? "If you use Time Machine, macOS can hold on to the space for up to a day." : nil
            ].compactMap { $0 }.joined(separator: " "),
            kind: summary.failed == 0 && summary.kept.isEmpty ? .success : .warning,
            onDismiss: onDismiss,
            canUndo: summary.done > 0
        )
    }
}
