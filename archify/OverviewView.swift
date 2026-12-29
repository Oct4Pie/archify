//
//  OverviewView.swift
//  archify
//

import Combine
import SwiftUI

/// One scan of everything Archify can free, and one button to free it. The
/// work is done by the pages' own models, so what is picked on a page is
/// what Overview frees.
final class OverviewModel: ObservableObject {
    enum Part: CaseIterable {
        case apps, duplicates, files, developer, leftovers

        var title: String {
            switch self {
            case .apps: return "Apps that can be smaller"
            case .duplicates: return "Identical files"
            case .files: return "Large files you don't open"
            case .developer: return "Caches and developer files"
            case .leftovers: return "Leftovers and installers"
            }
        }

        var tone: ArchifyTone {
            switch self {
            case .apps: return .blue
            case .duplicates: return .teal
            case .files: return .amber
            case .developer: return .violet
            case .leftovers: return .rose
            }
        }
    }

    enum Phase { case idle, scanning, found, freeing, done }

    @Published private(set) var phase = Phase.idle
    /// The parts the scan has finished.
    @Published private(set) var known: Set<Part> = []
    /// Old large files, without those another part already counts.
    @Published private(set) var fileCount = 0
    @Published private(set) var fileSize: UInt64 = 0
    /// Copies among the installers, which another part counts.
    @Published private var countedTwice: UInt64 = 0
    /// Without Full Disk Access, macOS would ask about each folder.
    @Published private(set) var skippedFiles = false
    @Published private(set) var trash: [TrashSummary] = []
    @Published private(set) var merged: ShrinkSummary?
    /// The apps were left alone because Archify Helper isn't ready.
    @Published private(set) var isHelperMissing = false
    @Published private(set) var space = DiskSpace.current()
    /// What the scan found, to compare with what is left.
    private(set) var foundSize: UInt64 = 0

    private var cancellables: Set<AnyCancellable> = []

    struct DiskSpace {
        let name: String
        let free: UInt64
        let total: UInt64

        static func current() -> DiskSpace? {
            let keys: Set<URLResourceKey> = [.volumeLocalizedNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey]
            guard let values = try? FileManager.default.homeDirectoryForCurrentUser.resourceValues(forKeys: keys),
                  let total = values.volumeTotalCapacity, total > 0,
                  let free = values.volumeAvailableCapacityForImportantUsage
            else { return nil }
            // The home folder is on a hidden part of the startup disk.
            let name = (try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeLocalizedNameKey]))?.volumeLocalizedName
            return DiskSpace(name: name ?? "This Mac", free: UInt64(max(free, 0)), total: UInt64(total))
        }
    }

    func scan(_ batch: BatchProcessing, _ leftovers: LeftoversViewModel, _ storage: SpaceMapViewModel, _ duplicates: DuplicatesViewModel) {
        guard phase != .scanning, phase != .freeing,
              !batch.isScanning, !batch.isProcessing, !batch.isQuittingApps, !leftovers.isBusy, !storage.isBusy, !duplicates.isBusy
        else { return }
        cancellables = []
        known = []
        trash = []
        foundSize = 0
        fileCount = 0
        fileSize = 0
        countedTwice = 0
        phase = .scanning
        space = .current()

        batch.dismissRunOutcome()
        batch.startCalculatingSizes()
        batch.$isScanning
            .receive(on: DispatchQueue.main)
            .first { !$0 }
            .sink { [weak self] _ in
                batch.selectAllApps()
                self?.finish(.apps, batch, leftovers, duplicates)
            }
            .store(in: &cancellables)

        leftovers.scan([.leftovers, .installers, .developer, .caches]) { [weak self] in
            guard let self, self.phase == .scanning else { return }
            self.finish(.leftovers, batch, leftovers, duplicates)
            self.finish(.developer, batch, leftovers, duplicates)
            self.scanFiles(batch, leftovers, storage, duplicates)
        }
    }

    private func scanFiles(_ batch: BatchProcessing, _ leftovers: LeftoversViewModel, _ storage: SpaceMapViewModel, _ duplicates: DuplicatesViewModel) {
        storage.refreshSources()
        skippedFiles = !storage.hasFullDiskAccess
        guard !skippedFiles else {
            finish(.files, batch, leftovers, duplicates)
            finish(.duplicates, batch, leftovers, duplicates)
            return
        }
        storage.age = .year
        storage.scan(SpaceKind.home)
        storage.$isScanning.combineLatest(storage.$isFindingForgotten)
            .debounce(for: .milliseconds(50), scheduler: RunLoop.main)
            .first { !$0 && !$1 }
            .sink { [weak self] _ in
                guard let self else { return }
                self.countFiles(leftovers, storage, duplicates)
                self.finish(.files, batch, leftovers, duplicates)
                guard self.phase == .scanning else { return }
                duplicates.scan(SpaceKind.home) { [weak self] in
                    self?.countFiles(leftovers, storage, duplicates)
                    self?.finish(.duplicates, batch, leftovers, duplicates)
                }
            }
            .store(in: &cancellables)
    }

    /// An old installer is also an old large file, and either can have
    /// copies. Each counts once.
    func countFiles(_ leftovers: LeftoversViewModel, _ storage: SpaceMapViewModel, _ duplicates: DuplicatesViewModel) {
        let listed = leftovers.listedPaths
        func isListed(_ path: String) -> Bool { listed.contains { path == $0 || path.hasPrefix($0 + "/") } }
        let copies = known.contains(.duplicates) || duplicates.phase == .found ? duplicates.groups.flatMap(\.copies) : []
        countedTwice = copies.filter { isListed($0.path) }.reduce(0) { $0 + $1.own }
        let merged = Set(copies.map(\.path))
        let files = storage.forgottenFiles.filter { !isListed($0.path) && !merged.contains($0.path) }
        fileCount = files.count
        fileSize = files.reduce(0) { $0 + $1.node.size }
    }

    private func finish(_ part: Part, _ batch: BatchProcessing, _ leftovers: LeftoversViewModel, _ duplicates: DuplicatesViewModel) {
        guard phase == .scanning else { return }
        known.insert(part)
        guard known.count == Part.allCases.count else { return }
        phase = .found
        foundSize = Part.allCases.reduce(0) { $0 + size($1, batch, leftovers, duplicates) }
    }

    /// Keeps what was found so far.
    func cancelScan(_ batch: BatchProcessing, _ leftovers: LeftoversViewModel, _ storage: SpaceMapViewModel, _ duplicates: DuplicatesViewModel) {
        guard phase == .scanning else { return }
        cancellables = []
        if batch.isScanning { batch.control.cancel() }
        if storage.isScanning { storage.cancelScan() }
        if duplicates.phase == .scanning { duplicates.control.cancel() }
        phase = known.isEmpty ? .idle : .found
        foundSize = known.reduce(0) { $0 + size($1, batch, leftovers, duplicates) }
    }

    func size(_ part: Part, _ batch: BatchProcessing, _ leftovers: LeftoversViewModel, _ duplicates: DuplicatesViewModel) -> UInt64 {
        switch part {
        case .apps: return batch.appSizes.reduce(0) { $0 + $1.2 }
        case .duplicates: return duplicates.savings - min(countedTwice, duplicates.savings)
        case .files: return fileSize
        case .developer: return leftovers.size(of: .developer) + leftovers.size(of: .caches)
        case .leftovers: return leftovers.size(of: .leftovers) + leftovers.size(of: .installers)
        }
    }

    /// Merges the picked duplicates, moves the picked files to the Trash,
    /// then optimizes the picked apps that aren't open. Large files are
    /// never part of it.
    func free(_ parts: Set<Part>, _ batch: BatchProcessing, _ leftovers: LeftoversViewModel, _ duplicates: DuplicatesViewModel) {
        guard phase == .found, !batch.isScanning, !batch.isProcessing, !leftovers.isBusy, !duplicates.isBusy else { return }
        phase = .freeing
        trash = []
        merged = nil
        isHelperMissing = false
        batch.dismissRunOutcome()
        // Before any of them is in the Trash.
        guard parts.contains(.duplicates), !duplicates.selected.isEmpty else {
            freeRest(parts, batch, leftovers)
            return
        }
        duplicates.merge { [weak self] in
            self?.merged = duplicates.summary
            if duplicates.summary?.wasCanceled == true { self?.finishFreeing() } else { self?.freeRest(parts, batch, leftovers) }
        }
    }

    private func freeRest(_ parts: Set<Part>, _ batch: BatchProcessing, _ leftovers: LeftoversViewModel) {
        var kinds: [LeftoversViewModel.Kind] = []
        if parts.contains(.leftovers) { kinds += [.leftovers, .installers] }
        if parts.contains(.developer) { kinds += [.developer, .caches] }
        leftovers.moveSelectionsToTrash(kinds) { [weak self] summaries in
            guard let self else { return }
            self.trash = summaries
            guard parts.contains(.apps) else {
                self.finishFreeing()
                return
            }
            batch.selectedApps.subtract(RunningApplications.runningAppPaths(in: Array(batch.selectedApps)))
            guard !batch.selectedApps.isEmpty else {
                self.finishFreeing()
                return
            }
            // While Archify Helper still needs approval this ends at once.
            // The same run starts again, and ends here again, once it has it.
            batch.startProcessingSelectedApps { [weak self] in
                self?.isHelperMissing = HelperAccess.shared.issue != nil && batch.processedAppSizes.isEmpty && batch.failedApps.isEmpty
                self?.finishFreeing()
            }
        }
    }

    private func finishFreeing() {
        space = .current()
        phase = .done
    }

    func showWhatIsLeft() {
        phase = .found
        space = .current()
    }
}

struct OverviewView: View {
    @EnvironmentObject private var batch: BatchProcessing
    @EnvironmentObject private var leftovers: LeftoversViewModel
    @EnvironmentObject private var storage: SpaceMapViewModel
    @EnvironmentObject private var duplicates: DuplicatesViewModel
    @EnvironmentObject private var model: OverviewModel
    @Environment(\.accessibilityReduceMotion) private var reducesMotion
    @State private var focus: OverviewModel.Part?
    @State private var isConfirming = false
    let open: (UtilityType) -> Void

    private typealias Part = OverviewModel.Part

    /// Approving Archify Helper starts the run again after it ended.
    private var phase: OverviewModel.Phase {
        model.phase == .done && batch.isProcessing ? .freeing : model.phase
    }

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 24) {
                pyramid
                    .frame(minWidth: 240, maxWidth: .infinity, maxHeight: .infinity)
                VStack(alignment: .leading, spacing: 0) {
                    Spacer(minLength: 0)
                    switch phase {
                    case .idle: idle
                    case .scanning, .found: results
                    case .freeing: freeing
                    case .done: done
                    }
                    Spacer(minLength: 0)
                }
                .frame(minWidth: 340, idealWidth: 400, maxWidth: 400, alignment: .leading)
            }
            .frame(maxHeight: .infinity)
            if let space = model.space { DiskSpaceBar(space: space, parts: barParts) }
        }
        .frame(maxWidth: 1080)
        .padding(.horizontal, 32)
        .padding(.top, 36)
        .padding(.bottom, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: storage.revision) { _ in recountFiles() }
        .onChange(of: storage.age) { _ in recountFiles() }
        .onChange(of: duplicates.savings) { _ in recountFiles() }
        .sheet(isPresented: $isConfirming) {
            FreeUpSheet(options: options) { model.free($0, batch, leftovers, duplicates) }
        }
    }

    private func recountFiles() {
        guard model.known.contains(.files), !model.skippedFiles, !storage.isScanning, storage.root != nil else { return }
        model.countFiles(leftovers, storage, duplicates)
    }

    // MARK: Pyramid

    private func size(_ part: Part) -> UInt64 { model.size(part, batch, leftovers, duplicates) }
    private var total: UInt64 { model.known.reduce(0) { $0 + size($1) } }

    private var pyramid: some View {
        let isWhole = phase == .idle || phase == .scanning || total == 0
        let layers = Part.allCases.map { part in
            ArchifyPyramid.Layer(
                tone: part.tone,
                share: isWhole ? 1 : model.known.contains(part) ? Double(size(part)) : 0,
                color: phase != .idle && total > 0 && model.known.contains(part) ? 1 : 0
            )
        }
        // Its volume follows what is left of what was found.
        let left = model.foundSize > 0 ? min(Double(total) / Double(model.foundSize), 1) : 1
        return ArchifyPyramid(
            layers,
            spread: phase == .idle || total == 0 && phase != .scanning ? 0 : 1,
            scale: total == 0 ? 1 : max(cbrt(left), 0.4),
            focus: focus.flatMap { Part.allCases.firstIndex(of: $0) }
        )
        .animation(reducesMotion ? nil : .spring(response: 0.7, dampingFraction: 0.86), value: layers)
        .animation(reducesMotion ? nil : .easeOut(duration: 0.15), value: focus)
    }

    private var barParts: [(ArchifyTone, UInt64)] {
        phase == .idle || phase == .scanning ? [] : Part.allCases.map { ($0.tone, size($0)) }
    }

    // MARK: States

    private var idle: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Let’s find\nyour space.")
                .font(.system(size: 40, weight: .bold))
                .archifyWide()
                .fixedSize()
            text("One scan checks your apps, identical files, caches, leftovers and large files. Nothing changes until you say so.")
                .padding(.top, 14)
            Button("Scan This Mac") { model.scan(batch, leftovers, storage, duplicates) }
                .buttonStyle(ArchifyMainButtonStyle())
                .keyboardShortcut(.defaultAction)
                .disabled(isBusyElsewhere)
                .padding(.top, 26)
            if isBusyElsewhere {
                Text("Another page is still working.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.top, 8)
            }
        }
    }

    private var isBusyElsewhere: Bool {
        batch.isScanning || batch.isProcessing || batch.isQuittingApps || leftovers.isBusy || storage.isBusy || duplicates.isBusy
    }

    private var results: some View {
        let isScanning = phase == .scanning
        let kept = size(.apps) + (model.known.contains(.duplicates) ? size(.duplicates) : 0)
        return VStack(alignment: .leading, spacing: 0) {
            if !isScanning && total == 0 {
                Text("Nothing to clear.")
                    .font(.system(size: 34, weight: .bold))
                    .archifyWide()
                text("Your apps are as small as they can be, and nothing is left over.")
                    .padding(.top, 10)
            } else {
                Text(isScanning ? "Found so far" : "You can free up to")
                    .font(.system(size: 17))
                    .foregroundStyle(.secondary)
                ArchifyBigSize(total)
                    .animation(reducesMotion ? nil : .easeOut(duration: 0.5), value: total)
                Text(kept > 0 ? "\(FootprintFormat.size(kept)) of it without deleting anything." : " ")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(kept == 0)
            }
            VStack(spacing: 2) {
                ForEach(Part.allCases, id: \.self) { part in
                    OverviewRow(
                        part: part,
                        detail: detail(part),
                        size: model.known.contains(part) && !((part == .files || part == .duplicates) && model.skippedFiles) ? size(part) : nil,
                        isScanning: isScanning && !model.known.contains(part)
                    ) { show(part) }
                    .onHover { isInside in
                        if isInside { focus = part } else if focus == part { focus = nil }
                    }
                }
            }
            .padding(.horizontal, -10)
            .padding(.top, 14)
            HStack(spacing: 12) {
                if isScanning {
                    ProgressView().controlSize(.small)
                    Text(progressText)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 8)
                    Button("Cancel") { model.cancelScan(batch, leftovers, storage, duplicates) }
                        .keyboardShortcut(.cancelAction)
                } else {
                    if pickedSize > 0 {
                        Button("Free Up \(FootprintFormat.size(pickedSize))…") { isConfirming = true }
                            .buttonStyle(ArchifyMainButtonStyle())
                            .keyboardShortcut(.defaultAction)
                    }
                    Button { model.scan(batch, leftovers, storage, duplicates) } label: {
                        Label("Scan Again", systemImage: "arrow.clockwise")
                    }
                    .controlSize(.large)
                    .disabled(isBusyElsewhere)
                }
            }
            .frame(height: 42)
            .padding(.top, 18)
        }
        .onDisappear { focus = nil }
    }

    private var progressText: String {
        if storage.isScanning { return "Adding up your files: \(FootprintFormat.size(storage.progress.bytes))" }
        if duplicates.phase == .scanning { return "Comparing files of the same size" }
        return batch.currentApp.isEmpty ? "Looking through your Mac…" : "Checking \(batch.currentApp)"
    }

    private var freeing: some View {
        VStack(alignment: .leading, spacing: 0) {
            let isMerging = duplicates.phase == .merging
            let freed = isMerging ? duplicates.running.freed : batch.isProcessing ? batch.totalSavedSpace : 0
            Text(isMerging ? "Merging identical files" : batch.isProcessing ? "Making your apps smaller" : "Moving files to the Trash")
                .font(.system(size: 17))
                .foregroundStyle(.secondary)
            // Until the apps start, the total is still the last run's.
            ArchifyBigSize(freed)
                .animation(reducesMotion ? nil : .easeOut(duration: 0.4), value: freed)
            ProgressView(value: isMerging ? duplicates.progress : batch.isProcessing ? batch.processingProgress : 0)
                .progressViewStyle(.linear)
                .padding(.top, 14)
            HStack {
                Text(isMerging ? SpaceFormat.files(duplicates.running.done) : batch.currentApp.isEmpty ? " " : batch.currentApp)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if isMerging {
                    RunControlButtons(control: duplicates.control)
                } else if batch.isProcessing {
                    RunControlButtons(control: batch.control)
                }
            }
            .padding(.top, 10)
        }
    }

    private var done: some View {
        let moved = model.trash.reduce(0) { $0 + $1.freed }
        let failed = batch.failedApps.count + model.trash.reduce(0) { $0 + $1.failed.count } + (model.merged?.failed ?? 0)
        let smaller = batch.processedAppSizes.isEmpty ? 0 : batch.totalSavedSpace
        let shared = model.merged?.freed ?? 0
        return VStack(alignment: .leading, spacing: 0) {
            if smaller + shared > 0 {
                Text("You got back")
                    .font(.system(size: 17))
                    .foregroundStyle(.secondary)
                ArchifyBigSize(smaller + shared)
                if smaller > 0 {
                    text(batch.processedAppSizes.count == 1 ? "1 app is smaller and works the way it did." : "\(batch.processedAppSizes.count) apps are smaller and work the way they did.")
                        .padding(.top, 8)
                }
                if shared > 0, let merged = model.merged {
                    text("\(SpaceFormat.files(merged.done)) now share\(merged.done == 1 ? "s" : "") storage with an identical one. All are still where they were.")
                        .padding(.top, 8)
                }
            } else {
                Text(moved > 0 ? "Moved to the Trash" : "Nothing changed")
                    .font(.system(size: 17))
                    .foregroundStyle(.secondary)
                if moved > 0 { ArchifyBigSize(moved) }
            }
            if moved > 0 {
                text("\(FootprintFormat.size(moved)) is in the Trash. It still uses space until you empty the Trash.")
                    .padding(.top, 8)
            }
            if model.isHelperMissing {
                text("Your apps weren’t changed, because Archify Helper isn’t ready yet.")
                    .padding(.top, 8)
            }
            if failed > 0 {
                text(failed == 1 ? "1 item couldn’t be changed and was left as it was." : "\(failed) items couldn’t be changed and were left as they were.")
                    .padding(.top, 8)
            }
            HStack(spacing: 10) {
                Button(total > 0 ? "See What’s Left" : "Done") { model.showWhatIsLeft() }
                    .buttonStyle(ArchifyMainButtonStyle())
                    .keyboardShortcut(.defaultAction)
                if !batch.failedApps.isEmpty {
                    Button("Show Details") { open(.batchProcessor) }.controlSize(.large)
                } else if moved > 0 {
                    Button("Open Trash") { NSWorkspace.shared.open(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash")) }
                        .controlSize(.large)
                }
            }
            .padding(.top, 24)
        }
    }

    private func text(_ string: String) -> some View {
        Text(string)
            .font(.system(size: 15))
            .foregroundStyle(.secondary)
            .lineSpacing(3)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Parts

    private func detail(_ part: Part) -> String {
        guard model.known.contains(part) else { return phase == .scanning ? "Checking…" : "Not checked" }
        func count(_ number: Int, _ one: String, _ many: String) -> String { number == 1 ? "1 \(one)" : "\(number) \(many)" }
        switch part {
        case .duplicates:
            if model.skippedFiles { return "Needs Full Disk Access" }
            return duplicates.groups.isEmpty ? "None over 1 MB" : count(duplicates.groups.count, "file has copies", "files have copies")
        case .apps: return batch.appSizes.isEmpty ? "All as small as they can be" : count(batch.appSizes.count, "app", "apps")
        case .files:
            if model.skippedFiles { return "Needs Full Disk Access" }
            return model.fileCount == 0 ? "None untouched for \(storage.age.title)" : count(model.fileCount, "file", "files") + ", untouched for \(storage.age.title)"
        case .developer:
            let number = leftovers.developerFiles.count + leftovers.caches.count
            return number == 0 ? "None" : "From \(count(number, "app or tool", "apps and tools")), made again when needed"
        case .leftovers:
            let parts = [
                leftovers.leftovers.isEmpty ? nil : count(leftovers.leftovers.count, "removed app", "removed apps"),
                leftovers.installers.isEmpty ? nil : count(leftovers.installers.count, "installer", "installers")
            ].compactMap { $0 }
            return parts.isEmpty ? "None" : parts.joined(separator: ", ")
        }
    }

    private func show(_ part: Part) {
        switch part {
        case .apps: open(.batchProcessor)
        case .duplicates: open(.duplicates)
        case .files:
            storage.view = .forgotten
            open(.storage)
        case .developer:
            leftovers.kind = leftovers.size(of: .caches) > leftovers.size(of: .developer) ? .caches : .developer
            open(.leftovers)
        case .leftovers:
            leftovers.kind = leftovers.leftovers.isEmpty ? .installers : .leftovers
            open(.leftovers)
        }
    }

    private var pickedApps: UInt64 {
        batch.appSizes.filter { batch.selectedApps.contains($0.0) }.reduce(0) { $0 + $1.2 }
    }

    private var pickedSize: UInt64 {
        pickedApps + duplicates.selected.reduce(0) { $0 + $1.savings } + LeftoversViewModel.Kind.allCases.reduce(0) { $0 + leftovers.selectedSize(of: $1) }
    }

    private var options: [FreeUpSheet.Option] {
        let open = RunningApplications.runningAppPaths(in: Array(batch.selectedApps))
        let apps = batch.appSizes.filter { batch.selectedApps.contains($0.0) && !open.contains($0.0) }
        let other = leftovers.selectedSize(of: .leftovers) + leftovers.selectedSize(of: .installers)
        return [
            .init(
                part: .apps,
                title: apps.count == 1 ? "Make 1 app smaller" : "Make \(apps.count) apps smaller",
                detail: "They work as before. To undo this, you reinstall the app."
                    + (open.isEmpty ? "" : open.count == 1 ? " 1 more is open and will be skipped." : " \(open.count) more are open and will be skipped."),
                size: apps.reduce(0) { $0 + $1.2 }
            ),
            .init(
                part: .duplicates,
                title: "Merge identical files",
                detail: "Every file stays where it is and opens as before. Only the storage behind them is shared.",
                size: duplicates.selected.reduce(0) { $0 + $1.savings }
            ),
            .init(
                part: .developer,
                title: "Move caches and developer files to the Trash",
                detail: "Your apps and tools make or download them again when they need them.",
                size: leftovers.selectedSize(of: .developer) + leftovers.selectedSize(of: .caches)
            ),
            .init(part: .leftovers, title: "Move leftovers and installers to the Trash", detail: "From apps you removed, and installers for apps you already have.", size: other)
        ].filter { $0.size > 0 }
    }
}

private struct OverviewRow: View {
    let part: OverviewModel.Part
    let detail: String
    /// Unknown until it has been checked.
    let size: UInt64?
    let isScanning: Bool
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(LinearGradient(colors: [part.tone.top, part.tone.left], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 14, height: 14)
                VStack(alignment: .leading, spacing: 1) {
                    Text(part.title)
                        .font(.system(size: 14, weight: .medium))
                    Text(detail)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)
                Spacer(minLength: 8)
                if let size {
                    Text(FootprintFormat.size(size))
                        .font(.system(size: 14, weight: .semibold))
                        .monospacedDigit()
                        .fixedSize()
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .frame(height: 46)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(isHovered ? 0.08 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isScanning)
        .opacity(isScanning ? 0.55 : 1)
        .onHover { isHovered = $0 }
    }
}

/// Says what is about to happen, part by part, before anything does.
private struct FreeUpSheet: View {
    struct Option {
        let part: OverviewModel.Part
        let title: String
        let detail: String
        let size: UInt64
    }

    let options: [Option]
    let start: (Set<OverviewModel.Part>) -> Void
    @State private var skipped: Set<OverviewModel.Part> = []
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let chosen = options.filter { !skipped.contains($0.part) }
        VStack(alignment: .leading, spacing: 18) {
            Text("Free up \(FootprintFormat.size(chosen.reduce(0) { $0 + $1.size }))?")
                .font(.title2.weight(.bold))
                .archifyWide()
            ForEach(options, id: \.part) { option in
                Toggle(isOn: Binding(
                    get: { !skipped.contains(option.part) },
                    set: { if $0 { skipped.remove(option.part) } else { skipped.insert(option.part) } }
                )) {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(option.title).font(.body.weight(.medium))
                            Text(option.detail)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                        Text(FootprintFormat.size(option.size))
                            .monospacedDigit()
                            .fixedSize()
                    }
                    .padding(.leading, 6)
                }
            }
            Text("None of your own files are deleted. You can put items back from the Trash until you empty it, and they use space until then.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Free Up Space") {
                    dismiss()
                    start(Set(chosen.map(\.part)))
                }
                .keyboardShortcut(.defaultAction)
                .disabled(chosen.isEmpty)
            }
            .controlSize(.large)
        }
        .padding(24)
        .frame(width: 480)
        .background(ArchifyBarBackground())
    }
}

/// How full the disk is, with what can go in its colors.
private struct DiskSpaceBar: View {
    let space: OverviewModel.DiskSpace
    let parts: [(ArchifyTone, UInt64)]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(space.name).fontWeight(.medium)
                Spacer()
                Text("\(FootprintFormat.size(space.free)) free of \(FootprintFormat.size(space.total))")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .font(.system(size: 13))
            GeometryReader { geometry in
                let scale = geometry.size.width / Double(space.total)
                let shown = parts.filter { $0.1 > 0 }
                let used = Double(space.total - min(space.free, space.total))
                let found = min(Double(shown.reduce(0) { $0 + $1.1 }), used)
                ZStack(alignment: .leading) {
                    Rectangle().fill(Color.primary.opacity(0.1))
                    HStack(spacing: 2) {
                        Rectangle()
                            .fill(Color.primary.opacity(0.34))
                            .frame(width: max((used - found) * scale, 0))
                        ForEach(shown.indices, id: \.self) { index in
                            Rectangle()
                                .fill(shown[index].0.left)
                                .frame(width: max(Double(shown[index].1) * scale - 2, 3))
                        }
                    }
                }
                .clipShape(Capsule())
            }
            .frame(height: 10)
            .accessibilityHidden(true)
        }
        .accessibilityElement(children: .combine)
    }
}
