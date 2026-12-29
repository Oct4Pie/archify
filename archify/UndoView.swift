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
    @Published private(set) var problem: String?
    /// Another page asked to see the Undo page.
    @Published var isRequested = false
    let control = RunControl()

    func load() {
        guard undoing == nil else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let store = UndoStore()
            store.removeEmptied()
            let records = store.records()
            DispatchQueue.main.async {
                self.records = records
                self.isLoaded = true
            }
        }
    }

    func undo(_ record: UndoRecord) {
        guard undoing == nil else { return }
        result = nil
        problem = nil
        // Merged and compressed files need the space they gave back.
        if record.kind != .trash, let free = OverviewModel.DiskSpace.current()?.free, free < record.size + 1_000_000_000 {
            problem = "This needs \(FootprintFormat.size(record.size)) again, and only \(FootprintFormat.size(free)) is free."
            return
        }
        undoing = record
        progress = 0
        control.begin()
        DispatchQueue.global(qos: .userInitiated).async { [control] in
            let store = UndoStore()
            let summary = store.undo(record, control: control) { fraction in
                DispatchQueue.main.async { self.progress = fraction }
            }
            let records = store.records()
            DispatchQueue.main.async {
                control.finish()
                let kind: SpaceSaved.Kind
                switch record.kind {
                case .trash: kind = .movedToTrash
                case .merge: kind = .mergedDuplicates
                case .compress: kind = .compressedFolders
                }
                SpaceSaved.shared.takeBack(summary.size, from: kind)
                self.records = records
                self.result = (record, summary)
                self.undoing = nil
            }
        }
    }

    func dismissResult() { result = nil }
    func dismissProblem() { problem = nil }
}

struct UndoView: View {
    @ObservedObject private var model = UndoViewModel.shared
    @State private var asked: UndoRecord?

    var body: some View {
        ArchifyPage {
            ArchifyPageHeader(title: "Undo", subtitle: "Take back what Archify moved, merged, or compressed.")
            if let problem = model.problem {
                ArchifyNotice(title: "Not enough space", message: problem, kind: .warning, onDismiss: model.dismissProblem)
            }
            if let result = model.result { notice(result.record, result.summary) }
            if let record = model.undoing {
                ArchifyProgressCard(title: progressTitle(record), detail: title(record), progress: model.progress, control: model.control)
            }
            if model.records.isEmpty {
                ArchifyCard {
                    ArchifyEmptyState(
                        title: model.isLoaded ? "Nothing to undo" : "One moment",
                        message: model.isLoaded ? "What you move to the Trash, merge, or compress with Archify shows up here." : "Reading what Archify did.",
                        systemImage: "arrow.uturn.backward"
                    )
                }
            } else {
                ArchifyCard {
                    ArchifyRowList(data: model.records) { row($0) }
                }
            }
            Text("Optimized apps and removed languages aren't listed. To get those back, reinstall the app.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .onAppear(perform: model.load)
        .confirmationDialog(
            asked.map(question) ?? "",
            isPresented: Binding(get: { asked != nil }, set: { if !$0 { asked = nil } }),
            titleVisibility: .visible,
            presenting: asked
        ) { record in
            Button(action(record)) { model.undo(record) }
            Button("Cancel", role: .cancel) {}
        } message: { record in
            Text("This uses up to \(FootprintFormat.size(record.size)) again. The files keep their contents either way.")
        }
    }

    private func files(_ record: UndoRecord) -> String {
        record.name.map { "“\($0)”" } ?? (record.kind == .trash ? "\(record.count.formatted()) items" : SpaceFormat.files(record.count))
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
            summary.problems.isEmpty ? nil : summary.problems.prefix(3).joined(separator: " ")
                + (summary.problems.count > 3 ? " And \((summary.problems.count - 3).formatted()) more." : "")
        ].compactMap { $0 }.joined(separator: " ")
        return ArchifyNotice(
            title: summary.restored == 0 ? "Nothing was undone" : "\(verb) \(noun)",
            message: message.isEmpty ? "Everything is as it was." : message,
            kind: summary.problems.isEmpty ? .success : .warning,
            onDismiss: model.dismissResult
        )
    }

    private func row(_ record: UndoRecord) -> some View {
        HStack(spacing: 12) {
            Image(systemName: record.kind == .trash ? "trash" : record.kind == .merge ? UtilityType.duplicates.icon : UtilityType.folders.icon)
                .foregroundStyle(.tint)
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title(record)).font(.subheadline.weight(.medium)).lineLimit(1).truncationMode(.middle)
                Text(record.date.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if record.size > 0 {
                Text(FootprintFormat.size(record.size))
                    .font(.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Button(action(record) + (record.kind == .trash ? "" : "…")) {
                if record.kind == .trash { model.undo(record) } else { asked = record }
            }
            .disabled(model.undoing != nil)
            .accessibilityLabel("\(action(record)): \(title(record))")
        }
        .padding(.vertical, 8)
    }
}
