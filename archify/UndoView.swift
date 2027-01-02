//
//  UndoView.swift
//  archify
//

import AppKit
import SwiftUI

final class UndoViewModel: ObservableObject {
    static let shared = UndoViewModel()

    @Published private(set) var records: [UndoRecord] = []
    @Published private(set) var isLoaded = false
    @Published private(set) var undoing: UndoRecord?
    @Published private(set) var progress = 0.0
    @Published private(set) var result: (record: UndoRecord, summary: UndoSummary)?
    @Published private(set) var problem: (title: String, message: String)?
    /// A record to confirm, with the space undoing it uses, and what has to
    /// be free for that.
    @Published var asked: (record: UndoRecord, used: UInt64, free: UInt64)?
    @Published private(set) var isAsking = false
    /// Another page asked to see the Undo page.
    @Published var isRequested = false
    let control = RunControl()
    private var loading: UUID?
    private var questionRequest: UUID?

    func forgetQuestion() {
        questionRequest = nil
        asked = nil
        isAsking = false
    }

    func load() {
        guard undoing == nil else { return }
        let request = UUID()
        loading = request
        DispatchQueue.global(qos: .userInitiated).async {
            let store = UndoStore()
            store.recoverMoves()
            store.removeEmptied()
            let records = store.records()
            DispatchQueue.main.async {
                guard self.loading == request else { return }
                self.loading = nil
                self.records = records
                self.isLoaded = true
            }
        }
    }

    func ask(_ record: UndoRecord) {
        guard undoing == nil, !isAsking else { return }
        let request = UUID()
        questionRequest = request
        isAsking = true
        DispatchQueue.global(qos: .userInitiated).async {
            let space = UndoStore().neededSpace(for: record)
            DispatchQueue.main.async {
                guard self.questionRequest == request else { return }
                self.questionRequest = nil
                self.isAsking = false
                if self.records.contains(record) { self.asked = (record, space.used, space.free) }
            }
        }
    }

    func undo(_ record: UndoRecord) {
        guard undoing == nil, TrashCleaner.shared.deleting == nil else { return }
        loading = nil
        result = nil
        problem = nil
        undoing = record
        progress = 0
        control.begin()
        DispatchQueue.global(qos: .userInitiated).async { [control] in
            let store = UndoStore()
            if let space = store.missingSpace(for: record) {
                let problem = "This needs \(FootprintFormat.size(space.needed)) of free space while it works, and only \(FootprintFormat.size(space.free)) is free."
                DispatchQueue.main.async {
                    control.finish()
                    self.problem = ("Not enough space", problem)
                    self.undoing = nil
                }
                return
            }
            let summary = store.undo(record, control: control, progress: { fraction in
                DispatchQueue.main.async { self.progress = fraction }
            })
            let records = store.records()
            DispatchQueue.main.async {
                control.finish()
                let kind: SpaceSaved.Kind
                switch record.kind {
                case .trash: kind = .movedToTrash
                case .merge: kind = .mergedDuplicates
                case .compress: kind = .compressedFolders
                }
                SpaceSaved.shared.takeBack(summary.size, from: kind, changedOn: record.date)
                self.records = records
                self.result = (record, summary)
                self.undoing = nil
            }
        }
    }

    /// Leaves the files and the Trash as they are.
    func forget(_ forgotten: [UndoRecord]) {
        guard undoing == nil else { return }
        loading = nil
        let store = UndoStore()
        let removed = Set(forgotten.filter { store.remove($0.id) }.map(\.id))
        records.removeAll { removed.contains($0.id) }
        problem = removed.count == forgotten.count ? nil
            : ("Couldn't clear Undo", "Archify couldn't remove every entry you chose. The rest are still listed.")
    }

    func dismissResult() { result = nil }
    func dismissProblem() { problem = nil }
}

struct UndoView: View {
    @ObservedObject private var model = UndoViewModel.shared
    @ObservedObject private var cleaner = TrashCleaner.shared
    @State private var isClearing = false

    var body: some View {
        ArchifyPage {
            ArchifyPageHeader(title: "Undo", subtitle: "Take back what Archify moved, merged, or compressed.")
            if let problem = model.problem {
                ArchifyNotice(title: problem.title, message: problem.message, kind: .warning, onDismiss: model.dismissProblem)
            }
            if let result = model.result { notice(result.record, result.summary) }
            if let record = model.undoing {
                ArchifyProgressCard(title: progressTitle(record), detail: title(record), progress: model.progress, control: model.control)
            }
            if model.records.isEmpty {
                ArchifyCard {
                    ArchifyEmptyState(
                        title: model.isLoaded ? "Nothing to undo" : "One moment",
                        message: model.isLoaded ? "Archify lists saved Trash moves, merges and compressions here." : "Reading what Archify did.",
                        systemImage: "arrow.uturn.backward"
                    )
                }
            } else {
                ArchifyCard {
                    ArchifyRowList(data: model.records) { row($0) }
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: 16) {
                Text("Archify keeps up to \(UndoStore.maximumCount) entries on this Mac, including file names. If a move is missing, check the Trash in Finder. Items in the Trash use space until you empty it. To restore an optimized app or a language, reinstall the app.")
                    .font(.subheadline)
                    .foregroundStyle(Color.primary.opacity(0.84))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if model.records.contains(where: { $0.kind == .trash }) {
                    Button("Open Trash", action: TrashCleaner.openTrash)
                }
                if !model.records.isEmpty {
                    Button("Clear List…") { isClearing = true }.disabled(model.undoing != nil)
                }
            }
        }
        .confirmationDialog("Clear the list?", isPresented: $isClearing, titleVisibility: .visible) {
            Button("Clear List", role: .destructive) { model.forget(model.records) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Archify can no longer undo these. Your files stay as they are, and items in the Trash stay there.")
        }
        .onAppear(perform: model.load)
        .onDisappear(perform: model.forgetQuestion)
        .onReceive(NotificationCenter.default.publisher(for: .archifyUndoRecovered).receive(on: DispatchQueue.main)) { _ in
            model.load()
        }
        .confirmationDialog(
            model.asked.map { question($0.record) } ?? "",
            isPresented: Binding(get: { model.asked != nil }, set: { if !$0 { model.asked = nil } }),
            titleVisibility: .visible,
            presenting: model.asked
        ) { asked in
            Button(action(asked.record)) { model.undo(asked.record) }
            Button("Cancel", role: .cancel) {}
        } message: { asked in
            Text("This uses \(FootprintFormat.size(asked.used)) again, and needs \(FootprintFormat.size(asked.free)) of free space while it works. The files keep their contents either way.")
        }
    }

    private func files(_ record: UndoRecord) -> String {
        record.name.map { "“\($0)”" } ?? (record.kind == .trash ? (record.count == 1 ? "1 item" : "\(record.count.formatted()) items") : SpaceFormat.files(record.count))
    }

    private func title(_ record: UndoRecord) -> String {
        switch record.kind {
        case .trash: return "Moved \(files(record)) to the Trash"
        case .merge: return "Merged \(files(record))"
        case .compress: return "Compressed \(files(record))"
        }
    }

    private func action(_ record: UndoRecord) -> String {
        switch record.kind {
        case .trash: return "Put Back"
        case .merge: return "Separate"
        case .compress: return "Decompress"
        }
    }

    private func question(_ record: UndoRecord) -> String { "\(action(record)) \(files(record))?" }

    private func progressTitle(_ record: UndoRecord) -> String {
        switch record.kind {
        case .trash: return "Putting back…"
        case .merge: return "Giving each file its own storage…"
        case .compress: return "Decompressing…"
        }
    }

    private func notice(_ record: UndoRecord, _ summary: UndoSummary) -> some View {
        let noun = record.kind == .trash ? (summary.restored == 1 ? "1 item" : "\(summary.restored.formatted()) items") : SpaceFormat.files(summary.restored)
        let verb = record.kind == .trash ? "Put back" : record.kind == .merge ? "Separated" : "Decompressed"
        let message = [
            summary.wasCanceled ? "You stopped before the end. The rest is still listed." : nil,
            summary.skipped > 0 ? "\(SpaceFormat.files(summary.skipped)) changed or went away since, so there was nothing to undo." : nil,
            problems(summary)
        ].compactMap { $0 }.joined(separator: " ")
        return ArchifyNotice(
            title: summary.restored == 0 ? "Nothing was undone" : "\(verb) \(noun)",
            message: message.isEmpty ? "Archify finished undoing this change." : message,
            kind: summary.problems.isEmpty ? .success : .warning,
            onDismiss: model.dismissResult
        )
    }

    /// All that say where a second version is, and a few of the others.
    private func problems(_ summary: UndoSummary) -> String? {
        guard !summary.problems.isEmpty else { return nil }
        let shown = max(summary.kept, 3), left = summary.problems.count - shown
        return summary.problems.prefix(shown).joined(separator: " ") + (left > 0 ? " And \(left.formatted()) more." : "")
    }

    private func row(_ record: UndoRecord) -> some View {
        HStack(spacing: 12) {
            Image(systemName: record.kind == .trash ? "trash" : record.kind == .merge ? UtilityType.duplicates.icon : UtilityType.folders.icon)
                .foregroundStyle(.tint)
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title(record)).font(.subheadline.weight(.medium)).lineLimit(1).truncationMode(.middle)
                Text(record.date.formatted(date: .abbreviated, time: .shortened)
                    + (record.wasInterrupted ? ". Archify stopped before it was done, so the last items may be missing." : ""))
                    .font(.caption)
                    .foregroundStyle(Color.primary.opacity(0.84))
            }
            Spacer(minLength: 8)
            if record.size > 0 {
                Text(FootprintFormat.size(record.size))
                    .font(.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(Color.primary.opacity(0.84))
            }
            Button(action(record) + (record.kind == .trash ? "" : "…")) {
                if record.kind == .trash { model.undo(record) } else { model.ask(record) }
            }
            .disabled(model.undoing != nil || model.isAsking || cleaner.deleting != nil)
            .accessibilityLabel("\(action(record)): \(title(record))")
        }
        .padding(.vertical, 8)
        .contextMenu { Button("Remove From List") { model.forget([record]) }.disabled(model.undoing != nil) }
    }
}
