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
    /// How long the files counted here were left alone.
    @Published private(set) var fileAge = SpaceMapViewModel.Age.year
    @Published private(set) var trash: [TrashSummary] = []
    @Published private(set) var merged: ShrinkSummary?
    /// Why the apps were left alone after all.
    @Published private(set) var skippedApps: String?
    /// The apps' results are from this run.
    /// How this run made the apps smaller. Nil when it didn’t get to them.
    @Published private(set) var optimized: BatchProcessing.RunResult?
    /// The parts the scan couldn't check.
    @Published private(set) var missed: Set<Part> = []
    /// What the person left out of Free Up. It is kept until the next scan.
    @Published var choice = FreeUpChoice<Part>()
    /// Tells this scan's answers from an earlier one's.
    private var run = UUID()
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
            // The home folder is on a hidden part of the startup disk, unless
            // someone moved it to another one.
            let named = SystemDataScanner.isHomeOnStartupDisk ? URL(fileURLWithPath: "/") : FileManager.default.homeDirectoryForCurrentUser
            let name = (try? named.resourceValues(forKeys: [.volumeLocalizedNameKey]))?.volumeLocalizedName
            return DiskSpace(name: name ?? "This Mac", free: UInt64(max(free, 0)), total: UInt64(total))
        }
    }

    private var isScanningOrFreeing: Bool { phase == .scanning || phase == .freeing }

    func scan(_ batch: BatchProcessing, _ leftovers: LeftoversViewModel, _ storage: SpaceMapViewModel, _ duplicates: DuplicatesViewModel) {
        guard !isScanningOrFreeing,
              !batch.isScanning, !batch.isProcessing, !batch.isQuittingApps, !leftovers.isBusy, !storage.isBusy, !storage.isScanning, !duplicates.isBusy
        else { return }
        cancellables = []
        run = UUID()
        let run = run
        choice = .init()
        known = []
        missed = []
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
                guard let self, self.run == run, self.phase == .scanning else { return }
                batch.select(true, apps: batch.appSizes.map(\.0))
                self.finish(.apps, batch, leftovers, duplicates)
            }
            .store(in: &cancellables)

        leftovers.scan([.leftovers, .installers, .developer, .caches]) { [weak self] in
            guard let self, self.run == run, self.phase == .scanning else { return }
            self.finish(.leftovers, batch, leftovers, duplicates)
            self.finish(.developer, batch, leftovers, duplicates)
            self.scanFiles(run, batch, leftovers, storage, duplicates)
        }
    }

    private func scanFiles(
        _ run: UUID, _ batch: BatchProcessing, _ leftovers: LeftoversViewModel, _ storage: SpaceMapViewModel, _ duplicates: DuplicatesViewModel
    ) {
        storage.refreshSources()
        skippedFiles = !storage.hasFullDiskAccess
        func compare() {
            duplicates.scan(SpaceKind.home) { [weak self] isDone in
                guard let self, self.run == run else { return }
                self.countFiles(leftovers, storage, duplicates)
                self.finish(.duplicates, batch, leftovers, duplicates, checked: isDone)
            }
        }
        guard !skippedFiles else {
            finish(.files, batch, leftovers, duplicates, checked: false)
            finish(.duplicates, batch, leftovers, duplicates, checked: false)
            return
        }
        storage.age = .year
        storage.scan(SpaceKind.home)
        guard storage.isScanning else {
            // Another page is using it.
            finish(.files, batch, leftovers, duplicates, checked: false)
            compare()
            return
        }
        storage.$isScanning.combineLatest(storage.$isFindingForgotten)
            .debounce(for: .milliseconds(50), scheduler: RunLoop.main)
            .first { !$0 && !$1 }
            .sink { [weak self] _ in
                guard let self, self.run == run, self.phase == .scanning else { return }
                self.countFiles(leftovers, storage, duplicates)
                self.finish(.files, batch, leftovers, duplicates, checked: storage.root?.path == SpaceKind.home)
                compare()
            }
            .store(in: &cancellables)
    }

    /// Whether one of the folders is, or holds, the path.
    static func holds(_ folders: Set<String>, _ path: String) -> Bool {
        pathOrFolder(of: path, meets: folders.contains)
    }

    /// The groups without files that go to the Trash anyway.
    private static func groups(_ groups: [DuplicateGroup], without folders: Set<String>) -> [DuplicateGroup] {
        guard !folders.isEmpty else { return groups }
        return groups.compactMap { group in
            // The others could share the storage of one that stays instead,
            // which the next scan finds.
            guard !holds(folders, group.source.path) else { return nil }
            let copies = group.copies.filter { !holds(folders, $0.path) }
            return copies.isEmpty ? nil : DuplicateGroup(source: group.source, copies: copies, id: group.id)
        }
    }

    /// How much of the duplicates is in files another part counts.
    func countCopies(_ leftovers: LeftoversViewModel, _ duplicates: DuplicatesViewModel) {
        let groups = isComplete(duplicates) ? duplicates.groups : []
        let counted = groups.reduce(0) { $0 + $1.savings }
            - Self.groups(groups, without: Set(leftovers.listedPaths)).reduce(0) { $0 + $1.savings }
        if countedTwice != counted { countedTwice = counted }
    }

    /// An old installer is also an old large file, and either can have
    /// copies. Each counts once.
    func countFiles(_ leftovers: LeftoversViewModel, _ storage: SpaceMapViewModel, _ duplicates: DuplicatesViewModel) {
        guard storage.root?.path == SpaceKind.home, !storage.isFindingForgotten else {
            fileCount = 0
            fileSize = 0
            return
        }
        let listed = Set(leftovers.listedPaths)
        let groups = isComplete(duplicates) ? duplicates.groups : []
        countCopies(leftovers, duplicates)
        let merged = Set(groups.flatMap { $0.copies.map(\.path) })
        // Another page may have moved or changed some since the scan.
        let files = storage.forgottenFiles.filter {
            !merged.contains($0.path) && !Self.holds(listed, $0.path) && $0.node.reviewed?.matches($0.path) != false
        }
        fileAge = storage.age
        fileCount = files.count
        fileSize = files.reduce(0) { $0 + $1.node.size }
    }

    fileprivate var changeCheck: AnyCancellable?

    /// Takes off the lists what another page moved or changed since the scan.
    func dropChanged(_ batch: BatchProcessing, _ leftovers: LeftoversViewModel, _ duplicates: DuplicatesViewModel) {
        guard phase == .found else { return }
        let run = run
        let paths = batch.appSizes.map(\.0) + leftovers.listedPaths
        let groups = isComplete(duplicates) ? duplicates.groups : []
        // A page can finish another scan or change its selection before
        // these answers arrive. They only belong to the lists we checked.
        let changes = Publishers.Merge3(batch.objectWillChange, leftovers.objectWillChange, duplicates.objectWillChange)
        changeCheck = Just(paths)
            .receive(on: DispatchQueue.global(qos: .userInitiated))
            .map { paths in
                let gone = Set(paths.filter {
                    var info = stat()
                    return lstat($0, &info) != 0 && (errno == ENOENT || errno == ENOTDIR)
                })
                return (gone, DuplicateGroup.changedFiles(in: groups))
            }
            .receive(on: DispatchQueue.main)
            .prefix(untilOutputFrom: changes)
            .sink { [weak self] gone, changed in
                guard let self, self.run == run, self.phase == .found, !gone.isEmpty || !changed.isEmpty else { return }
                batch.drop(gone)
                leftovers.drop(gone)
                duplicates.drop(changed)
            }
    }

    /// What the page lists is from the home folder, not another one that
    /// was scanned there.
    fileprivate func isComplete(_ duplicates: DuplicatesViewModel) -> Bool {
        duplicates.root == SpaceKind.home && [.found, .merging, .removing].contains(duplicates.phase)
    }

    private func finish(
        _ part: Part, _ batch: BatchProcessing, _ leftovers: LeftoversViewModel, _ duplicates: DuplicatesViewModel, checked: Bool = true
    ) {
        guard phase == .scanning else { return }
        if checked { known.insert(part) } else { missed.insert(part) }
        guard known.count + missed.count == Part.allCases.count else { return }
        phase = .found
        foundSize = known.reduce(0) { $0 + size($1, batch, leftovers, duplicates) }
    }

    /// Keeps what was found so far.
    func cancelScan(_ batch: BatchProcessing, _ leftovers: LeftoversViewModel, _ storage: SpaceMapViewModel, _ duplicates: DuplicatesViewModel) {
        guard phase == .scanning else { return }
        cancellables = []
        run = UUID()
        if batch.isScanning { batch.control.cancel() }
        leftovers.cancelScan()
        if storage.isScanning { storage.cancelScan() }
        if duplicates.phase == .scanning { duplicates.control.cancel() }
        phase = known.isEmpty ? .idle : .found
        foundSize = known.reduce(0) { $0 + size($1, batch, leftovers, duplicates) }
    }

    /// Nothing for a part this scan didn't check.
    func size(_ part: Part, _ batch: BatchProcessing, _ leftovers: LeftoversViewModel, _ duplicates: DuplicatesViewModel) -> UInt64 {
        guard known.contains(part) else { return 0 }
        switch part {
        case .apps: return batch.appSizes.reduce(0) { $0 + $1.2 }
        case .duplicates: return isComplete(duplicates) ? duplicates.savings - min(countedTwice, duplicates.savings) : 0
        case .files: return fileSize
        case .developer:
            let caches = leftovers.size(of: .caches) + leftovers.size(of: .developer)
            // Those of a removed app count among the leftovers.
            return caches - (known.contains(.leftovers) ? min(leftovers.cachesAmongLeftovers, caches) : 0)
        case .leftovers: return leftovers.size(of: .leftovers) + leftovers.size(of: .installers)
        }
    }

    // MARK: Freeing

    /// Exactly what Free Up does, fixed when the person is asked about it.
    /// Picking something else on a page in the meantime doesn't change it.
    struct Plan: Identifiable {
        let id = UUID()
        fileprivate let run: UUID
        let apps: [(path: String, savings: UInt64)]
        /// The same apps, with what they were when they were scanned.
        fileprivate let optimizing: BatchProcessing.Run?
        /// Left out, as an open app can't be changed.
        let openApps: Int
        fileprivate let groups: [DuplicateGroup]
        let cleanups: [CleanupPlan]
        /// Picked on the Cleanup page, but in need of a closer look there.
        let leftOut: Int

        static func kinds(of part: Part) -> [LeftoversViewModel.Kind] {
            switch part {
            case .leftovers: return [.leftovers, .installers]
            case .developer: return [.developer, .caches]
            case .apps, .duplicates, .files: return []
            }
        }

        func cleanups(in parts: Set<Part>) -> [CleanupPlan] {
            let kinds = parts.flatMap(Self.kinds)
            let plans = cleanups.filter { kinds.contains($0.kind) }
            let listed = Set(plans.filter { $0.kind == .leftovers }.flatMap(\.paths))
            guard !listed.isEmpty else { return plans }
            // A cache that goes with a leftover must not move a second time.
            return plans.compactMap { plan in
                guard plan.kind == .developer || plan.kind == .caches else { return plan }
                return plan.with(plan.entries.compactMap { $0.keeping { !OverviewModel.holds(listed, $0) } })
            }
        }

        /// The plan without the things the person left out. The files of a
        /// leftover or cache that stays don't go with another part either.
        func without(_ left: [Part: Set<String>]) -> Plan {
            guard left.contains(where: { !$0.value.isEmpty }) else { return self }
            func isLeft(_ id: String, _ part: Part) -> Bool { left[part]?.contains(id) == true }
            func paths(left part: Part) -> [String] {
                cleanups.filter { Self.kinds(of: part).contains($0.kind) }.flatMap { plan in
                    plan.entries.filter { isLeft(Self.id($0, plan.kind), part) }.flatMap { $0.sizes.map(\.path) }
                }
            }
            let leftovers = KeptPaths(paths(left: .leftovers))
            let kept = KeptPaths(paths(left: .leftovers) + paths(left: .developer))
            let apps = apps.filter { !isLeft($0.path, .apps) }
            return Plan(
                run: run,
                apps: apps,
                optimizing: apps.isEmpty ? nil : optimizing?.without(left[.apps] ?? []),
                openApps: openApps,
                groups: groups.filter { group in !isLeft(group.id, .duplicates) && !group.files.contains { kept.touches($0.path) } },
                cleanups: cleanups.compactMap { plan in
                    let isLeftover = Self.kinds(of: .leftovers).contains(plan.kind)
                    let entries = plan.entries.filter { !isLeft(Self.id($0, plan.kind), isLeftover ? .leftovers : .developer) }
                    return plan.with(isLeftover ? entries : entries.compactMap { $0.keeping { !leftovers.touches($0) } })
                },
                leftOut: leftOut
            )
        }

        /// Files that go to the Trash in the same run aren't merged first.
        func duplicates(in parts: Set<Part>) -> [DuplicateGroup] {
            guard parts.contains(.duplicates) else { return [] }
            return OverviewModel.groups(groups, without: Set(cleanups(in: parts).flatMap(\.paths)))
        }

        /// One thing the person can leave out.
        struct Item: Identifiable {
            let id: String
            let name: String
            /// Where it is, or how many files it stands for.
            let detail: String
            let paths: [String]
            /// What Show in Finder selects.
            let shown: [String]
            let size: UInt64
        }

        /// Two kinds share a part, so the kind is in the name.
        private static func id(_ entry: CleanupPlan.Entry, _ kind: LeftoversViewModel.Kind) -> String { "\(kind) \(entry.id)" }

        private static func folder(_ path: String) -> String {
            ((path as NSString).deletingLastPathComponent as NSString).abbreviatingWithTildeInPath
        }

        /// The things in a part.
        func contents(_ part: Part, in parts: Set<Part>) -> [Item] {
            switch part {
            case .apps:
                return apps.map {
                    Item(id: $0.path, name: FileManager.default.displayName(atPath: $0.path), detail: Self.folder($0.path),
                         paths: [$0.path], shown: [$0.path], size: $0.savings)
                }
            case .duplicates:
                return duplicates(in: parts).map {
                    Item(id: $0.id, name: $0.name, detail: "\($0.files.count.formatted()) identical files, one in \(Self.folder($0.source.path))",
                         paths: $0.files.map(\.path), shown: [$0.source.path], size: $0.savings)
                }
            case .files: return []
            case .developer, .leftovers:
                let kinds = Self.kinds(of: part)
                return cleanups(in: parts).filter { kinds.contains($0.kind) }.flatMap { plan in
                    plan.entries.map { entry in
                        let paths = entry.sizes.map(\.path)
                        let folder = paths.first.map(Self.folder) ?? ""
                        return Item(id: Self.id(entry, plan.kind), name: entry.title,
                                    detail: paths.count == 1 ? folder : "\(paths.count) items, one in \(folder)",
                                    paths: paths, shown: paths, size: entry.size)
                    }
                }.sorted { $0.size > $1.size }
            }
        }

        /// The parts Free Up works through.
        static let parts: [Part] = [.apps, .duplicates, .developer, .leftovers]

        /// One part of the review, as it is with everything else that is picked.
        struct Section: Identifiable {
            let part: Part
            let items: [Item]
            let picked: [Item]

            var id: Part { part }
            /// Whether it goes to the Trash, and frees space once that is empty.
            var isTrashed: Bool { !Plan.kinds(of: part).isEmpty }
            var size: UInt64 { picked.reduce(0) { $0 + $1.size } }
        }

        func sections(_ choice: FreeUpChoice<Part>) -> [Section] {
            let offered = Set(Self.parts).subtracting(choice.skipped)
            return Self.parts.compactMap { part in
                // Leaving something out can add it to another part, so each is
                // listed with what is picked in the others.
                let others = without(choice.left.filter { $0.key != part })
                let items = others.contents(part, in: offered.union([part]))
                guard items.contains(where: { $0.size > 0 }) else { return nil }
                return Section(part: part, items: items, picked: items.filter { choice.includes($0.id, in: part) })
            }
        }

        /// Everything a part could list, whatever else is picked.
        func allIDs(_ part: Part) -> [String] { contents(part, in: [part]).map(\.id) }

        func size(_ part: Part, in parts: Set<Part>) -> UInt64 {
            contents(part, in: parts).reduce(0) { $0 + $1.size }
        }
    }

    func plan(_ batch: BatchProcessing, _ leftovers: LeftoversViewModel, _ duplicates: DuplicatesViewModel) -> Plan {
        let picked = known.contains(.apps) ? batch.appSizes.filter { batch.selectedApps.contains($0.0) } : []
        let open = RunningApplications.runningAppPaths(in: picked.map(\.0))
        let kinds = [Part.leftovers, .developer].filter(known.contains).flatMap(Plan.kinds)
        let closed = picked.filter { !open.contains($0.0) }
        let optimizing = closed.isEmpty ? nil : batch.plannedRun(only: Set(closed.map(\.0)))
        let planned = Set(optimizing?.paths ?? [])
        return Plan(
            run: run,
            apps: closed.filter { planned.contains($0.0) }.map { ($0.0, $0.2) },
            optimizing: optimizing,
            openApps: open.count,
            groups: known.contains(.duplicates) && isComplete(duplicates) ? duplicates.selected : [],
            cleanups: kinds.compactMap { leftovers.plan(for: $0, onlyRecommended: true) },
            leftOut: leftovers.selectedCautions(kinds)
        )
    }

    /// Merges the duplicates, moves the files to the Trash, then optimizes
    /// the apps. Large files are never part of it. Each step looks at its
    /// items again right before it changes them.
    func free(
        _ plan: Plan, _ parts: Set<Part>, _ batch: BatchProcessing, _ leftovers: LeftoversViewModel, _ duplicates: DuplicatesViewModel
    ) {
        guard phase == .found, plan.run == run,
              !batch.isScanning, !batch.isProcessing, !batch.isQuittingApps, !leftovers.isBusy, !duplicates.isBusy
        else { return }
        let optimizing = parts.contains(.apps) ? plan.optimizing : nil
        // Before anything changes. Once it is set up, the same plan starts.
        guard !batch.needsHelper(for: optimizing?.paths ?? []) || HelperAccess.shared.ensureReady(retry: { [weak self] in
            self?.free(plan, parts, batch, leftovers, duplicates)
        }) else { return }
        phase = .freeing
        trash = []
        merged = nil
        skippedApps = nil
        optimized = nil
        batch.dismissRunOutcome()

        func optimize() {
            guard let optimizing else { return finishFreeing() }
            // An app that was opened meanwhile is left out by the run itself.
            batch.start(optimizing) { [weak self] result in
                guard let self else { return }
                self.optimized = result
                if result == nil { self.skippedApps = "Your apps weren’t changed. Open Optimize Apps to try again." }
                self.finishFreeing()
            }
        }
        func clean() {
            leftovers.moveToTrash(plan.cleanups(in: parts)) { [weak self] summaries in
                guard let self else { return }
                self.trash = summaries
                if summaries.last?.wasCanceled == true { self.finishFreeing() } else { optimize() }
            }
        }
        // Before any of them is in the Trash.
        let groups = plan.duplicates(in: parts)
        guard !groups.isEmpty else { return clean() }
        duplicates.merge(only: groups) { [weak self] in
            self?.merged = duplicates.summary
            if duplicates.summary?.wasCanceled == true { self?.finishFreeing() } else { clean() }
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
    @State private var plan: OverviewModel.Plan?
    let open: (UtilityType) -> Void

    private typealias Part = OverviewModel.Part

    private var phase: OverviewModel.Phase { model.phase }

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 24) {
                pyramid
                    .frame(minWidth: 240, maxWidth: .infinity, maxHeight: .infinity)
                VStack(alignment: .leading, spacing: 0) {
                    Spacer(minLength: 0)
                    switch phase {
                    case .idle: idle
                    case .scanning: results
                    // Not worked out again for each click while the review covers it.
                    case .found: if plan == nil { results }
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
        // The other pages may have changed something meanwhile.
        .onAppear {
            model.dropChanged(batch, leftovers, duplicates)
            recountFiles()
        }
        .onDisappear { model.changeCheck = nil }
        .onChange(of: storage.revision) { _ in recountFiles() }
        .onChange(of: storage.age) { _ in recountFiles() }
        .onChange(of: storage.isFindingForgotten) { _ in recountFiles() }
        .onChange(of: duplicates.phase) { _ in recountFiles() }
        .onChange(of: duplicates.savings) { _ in recountFiles() }
        // What Cleanup lists decides what of the rest counts twice.
        .onChange(of: leftovers.size(of: .installers) + leftovers.size(of: .leftovers)) { _ in recountFiles() }
        .archifyReview(item: $plan) { shown in
            FreeUpReview(plan: shown, choice: $model.choice, back: { plan = nil }) {
                plan = nil
                model.free($0, $1, batch, leftovers, duplicates)
            }
        }
    }

    private func recountFiles() {
        model.countCopies(leftovers, duplicates)
        guard model.known.contains(.files), !model.skippedFiles else { return }
        model.countFiles(leftovers, storage, duplicates)
    }

    // MARK: Pyramid

    /// Another page may have replaced the home results with a different folder.
    private func needsHomeScan(_ part: Part) -> Bool {
        guard model.known.contains(part) else { return false }
        switch part {
        case .files: return storage.root?.path != SpaceKind.home || storage.isFindingForgotten
        case .duplicates: return !model.isComplete(duplicates)
        default: return false
        }
    }

    private func size(_ part: Part) -> UInt64 { needsHomeScan(part) ? 0 : model.size(part, batch, leftovers, duplicates) }
    private var total: UInt64 { model.known.reduce(0) { $0 + size($1) } }

    private var pyramid: some View {
        let total = self.total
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
            text("Scan apps, caches and possible leftovers. With Full Disk Access, Archify also looks for duplicates and large files. The scan leaves your files alone.")
                .padding(.top, 14)
            Button("Scan This Mac") { model.scan(batch, leftovers, storage, duplicates) }
                .buttonStyle(ArchifyMainButtonStyle())
                .keyboardShortcut(.defaultAction)
                .disabled(isBusyElsewhere)
                .padding(.top, 26)
            if isBusyElsewhere {
                Text("Another page is still working.")
                    .font(.caption)
                    .foregroundStyle(Color.primary.opacity(0.78))
                    .padding(.top, 8)
            }
        }
    }

    private var isBusyElsewhere: Bool {
        batch.isBusy || leftovers.isBusy || storage.isBusy || storage.isScanning || duplicates.isBusy
    }

    private var results: some View {
        let total = self.total
        let isScanning = phase == .scanning
        let current = isScanning ? nil : model.plan(batch, leftovers, duplicates)
        let sections = current?.sections(model.choice) ?? []
        // Sizes of what Free Up changes at once, and of what waits in the Trash.
        let now = sum(sections.filter { !$0.isTrashed })
        let later = sum(sections.filter(\.isTrashed))
        let picked = now + later
        let all = model.choice.isEverything ? picked : sum(current?.sections(.init()) ?? [])
        return VStack(alignment: .leading, spacing: 0) {
            if !isScanning && total == 0 {
                Text("Nothing to clear.")
                    .font(.system(size: 34, weight: .bold))
                    .archifyWide()
                text("Archify found no space to free in the places it could check.")
                    .padding(.top, 10)
            } else {
                Text(isScanning ? "Found so far" : picked > 0 ? "You can free about" : "Archify found")
                    .font(.system(size: 17))
                    .foregroundStyle(Color.primary.opacity(0.78))
                ArchifyBigSize(picked > 0 ? picked : total)
                    .animation(reducesMotion ? nil : .easeOut(duration: 0.5), value: picked > 0 ? picked : total)
                Text(isScanning ? " " : explanation(now: now, later: later, all: all, total: total))
                    .font(.system(size: 14))
                    .foregroundStyle(Color.primary.opacity(0.78))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityHidden(isScanning)
            }
            VStack(spacing: 2) {
                ForEach(Part.allCases, id: \.self) { part in
                    OverviewRow(
                        part: part,
                        detail: detail(part),
                        size: model.known.contains(part) && !needsHomeScan(part) ? size(part) : nil,
                        isScanning: isScanning && !model.known.contains(part) && !model.missed.contains(part)
                    ) { show(part) }
                    .disabled(needsHomeScan(part))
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
                        .foregroundStyle(Color.primary.opacity(0.78))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 8)
                    Button("Cancel") { model.cancelScan(batch, leftovers, storage, duplicates) }
                        .keyboardShortcut(.cancelAction)
                } else {
                    if !sections.isEmpty {
                        Button("Review and Free Up") {
                            model.changeCheck = nil
                            plan = model.plan(batch, leftovers, duplicates)
                        }
                            .buttonStyle(ArchifyMainButtonStyle())
                            .keyboardShortcut(.defaultAction)
                            .disabled(batch.isBusy || leftovers.isBusy || duplicates.isBusy)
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

    private func sum(_ sections: [OverviewModel.Plan.Section]) -> UInt64 { sections.reduce(0) { $0 + $1.size } }

    /// When the space is free, and how much was found besides. That is open
    /// apps, large files, and what needs a closer look.
    private func explanation(now: UInt64, later: UInt64, all: UInt64, total: UInt64) -> String {
        let picked = now + later
        guard picked > 0 else {
            return all > 0 ? "You left everything out. Review it to pick something." : "Open a part to see what you can free."
        }
        let when = later == 0 ? "This is an estimate. Files that share space free less."
            : now == 0 ? "You get this space once you empty the Trash. Files that share space free less."
            : "\(FootprintFormat.size(now)) now, \(FootprintFormat.size(later)) once you empty the Trash."
        if all > picked { return when + "\nYou left out \(FootprintFormat.size(all - picked))." }
        guard total > picked else { return when }
        return when + "\nArchify found \(FootprintFormat.size(total)) in all. Open a part for the rest."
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
                .foregroundStyle(Color.primary.opacity(0.78))
            // Until the apps start, the total is still the last run's.
            ArchifyBigSize(freed)
                .animation(reducesMotion ? nil : .easeOut(duration: 0.4), value: freed)
            // Moving to the Trash doesn't say how far it is.
            ProgressView(value: isMerging ? duplicates.progress : batch.isProcessing ? batch.processingProgress : nil)
                .progressViewStyle(.linear)
                .padding(.top, 14)
            HStack {
                FreeingDetail(
                    control: isMerging ? duplicates.control : batch.isProcessing ? batch.control : leftovers.control,
                    text: isMerging ? SpaceFormat.files(duplicates.running.done) : batch.work?.title ?? batch.currentApp,
                    isFinishing: !isMerging && batch.work != nil
                )
                Spacer(minLength: 8)
                if isMerging {
                    RunControlButtons(control: duplicates.control)
                } else if batch.isProcessing {
                    RunControlButtons(control: batch.control)
                } else {
                    RunControlButtons(control: leftovers.control)
                }
            }
            .padding(.top, 10)
            if !isMerging, let work = batch.work {
                ArchifyWorkStatus(work: work)
                    .font(.subheadline)
                    .padding(.top, 6)
            }
        }
    }

    private var done: some View {
        let total = self.total
        let moved = model.trash.reduce(0) { $0 + $1.freed }
        let trashed = model.trash.flatMap(\.moved)
        let stuck = model.trash.flatMap(\.failed)
        // This run's own numbers. Optimize Apps may do more meanwhile.
        let apps = model.optimized ?? .init()
        let failed = apps.failed + apps.partial + stuck.count + (model.merged?.failed ?? 0)
        let kept = model.merged?.kept ?? []
        let smaller = apps.saved
        let smallerApps = apps.changed
        let shared = model.merged?.freed ?? 0
        return VStack(alignment: .leading, spacing: 0) {
            if smaller + shared > 0 {
                Text("You got back about")
                    .font(.system(size: 17))
                    .foregroundStyle(Color.primary.opacity(0.78))
                ArchifyBigSize(smaller + shared)
                if smaller > 0 {
                    text(smallerApps == 1 ? "1 app is smaller." : "\(smallerApps) apps are smaller.")
                        .padding(.top, 8)
                }
                if shared > 0, let merged = model.merged {
                    text("\(SpaceFormat.files(merged.done)) now share\(merged.done == 1 ? "s" : "") storage with an identical one. All are still where they were.")
                        .padding(.top, 8)
                }
            } else {
                Text(!trashed.isEmpty ? "Moved to the Trash" : kept.isEmpty ? "Nothing changed" : "Both versions were kept")
                    .font(.system(size: 17))
                    .foregroundStyle(Color.primary.opacity(0.78))
                if moved > 0 { ArchifyBigSize(moved) }
            }
            if apps.stopped || model.merged?.wasCanceled == true || model.trash.contains(where: \.wasCanceled) {
                text("You stopped before the end. Some items were left out.").padding(.top, 8)
            }
            if moved > 0 {
                text("\(FootprintFormat.size(moved)) is in the Trash. It still uses space until you empty the Trash.")
                    .padding(.top, 8)
            } else if !trashed.isEmpty {
                text(trashed.count == 1 ? "1 item is in the Trash." : "\(trashed.count) items are in the Trash.")
                    .padding(.top, 8)
            }
            if trashed.contains(where: { $0.job == .stillLoaded || $0.job == .unknown }) {
                text("A background item may still be running. Restart your Mac if needed.").padding(.top, 8)
            }
            if !kept.isEmpty { text(kept.joined(separator: " ")).padding(.top, 8) }
            if model.trash.contains(where: \.isMissingFromUndo) {
                text("The Undo page doesn’t list all of this. Use Put Back in Finder’s Trash for the files it leaves out.")
                    .padding(.top, 8)
            }
            if let reason = model.skippedApps { text(reason).padding(.top, 8) }
            if failed > 0 {
                text((failed == 1 ? "1 item needs a look." : "\(failed) items need a look.")
                    + (stuck.first.map { " “\(($0.path as NSString).lastPathComponent)”: \($0.error ?? "It couldn’t be moved.")" } ?? ""))
                    .padding(.top, 8)
            }
            if total > 0 {
                text("\(FootprintFormat.size(total)) is left for you to look through.").padding(.top, 8)
            }
            HStack(spacing: 10) {
                Button(total > 0 ? "See What’s Left" : "Done") { model.showWhatIsLeft() }
                    .buttonStyle(ArchifyMainButtonStyle())
                    .keyboardShortcut(.defaultAction)
                if apps.failed + apps.partial > 0 {
                    Button("Show Details") { open(.batchProcessor) }.controlSize(.large)
                } else if !trashed.isEmpty {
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
            .foregroundStyle(Color.primary.opacity(0.78))
            .lineSpacing(3)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Parts

    private func detail(_ part: Part) -> String {
        if needsHomeScan(part) { return "Scan again to check your home folder." }
        guard model.known.contains(part) else {
            if model.missed.contains(part) { return model.skippedFiles ? "Needs Full Disk Access" : "Couldn’t be checked" }
            return phase == .scanning ? "Checking…" : "Not checked"
        }
        func count(_ number: Int, _ one: String, _ many: String) -> String { number == 1 ? "1 \(one)" : "\(number.formatted()) \(many)" }
        switch part {
        case .duplicates:
            let found = duplicates.groups.isEmpty ? "None to merge" : count(duplicates.groups.count, "file has copies", "files have copies")
            return duplicates.unread.isEmpty ? found : "Folders skipped. " + found
        case .apps:
            let found = batch.appSizes.isEmpty ? "None to optimize" : count(batch.appSizes.count, "app", "apps")
            return batch.scanWasStopped ? "Scan stopped. " + found : found
        case .files:
            return model.fileCount == 0 ? "None untouched for \(model.fileAge.title)" : count(model.fileCount, "file", "files") + ", untouched for \(model.fileAge.title)"
        case .developer:
            let number = leftovers.developerFiles.count + leftovers.caches.count
            return number == 0 ? "None found" : count(number, "item", "items")
        case .leftovers:
            let parts = [
                leftovers.leftovers.isEmpty ? nil : count(leftovers.leftovers.count, "possible leftover", "possible leftovers"),
                leftovers.installers.isEmpty ? nil : count(leftovers.installers.count, "installer", "installers")
            ].compactMap { $0 }
            guard leftovers.unreadFolders.isEmpty else {
                return "Folders skipped. " + (parts.isEmpty ? "None found" : parts.joined(separator: ", "))
            }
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
                        .foregroundStyle(Color.primary.opacity(0.78))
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
                    .foregroundStyle(Color.primary.opacity(0.78))
            }
            .padding(.horizontal, 10)
            .frame(height: 46)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(isHovered ? 0.08 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(detail)
        .disabled(isScanning)
        .opacity(isScanning ? 0.55 : 1)
        .onHover { isHovered = $0 }
    }
}

/// Says what is about to happen, part by part, before anything does. One
/// button frees what is picked in all of them.
private struct FreeUpReview: View {
    typealias Part = OverviewModel.Part
    typealias Section = OverviewModel.Plan.Section

    let plan: OverviewModel.Plan
    @Binding var choice: FreeUpChoice<Part>
    let back: () -> Void
    let start: (OverviewModel.Plan, Set<Part>) -> Void
    @State private var opened: Part?
    @State private var search = ""
    @State private var worked = Worked()

    /// The parts as they were last worked out. Opening another part or
    /// searching doesn't change them, and thousands of files take a moment.
    private final class Worked {
        var choice: FreeUpChoice<Part>?
        var sections: [Section] = []
    }

    private var sections: [Section] {
        if worked.choice != choice {
            worked.sections = plan.sections(choice)
            worked.choice = choice
        }
        return worked.sections
    }

    var body: some View {
        let sections = sections, chosen = sections.filter { !$0.picked.isEmpty }
        ArchifyReviewScreen(
            title: "Choose what to free up",
            message: "Uncheck what you want to leave alone. Archify remembers your choices until the next scan.",
            back: back
        ) {
            HStack(alignment: .top, spacing: 20) {
                let open = sections.first { $0.part == opened } ?? sections.first
                VStack(spacing: 4) {
                    ForEach(sections) { partRow($0, isOpen: $0.part == open?.part) }
                }
                .frame(minWidth: 224, idealWidth: 270, maxWidth: 270)
                if let open { contents(open) }
            }
        } bar: {
            bar(chosen)
        }
    }

    // MARK: Parts

    private func partRow(_ section: Section, isOpen: Bool) -> some View {
        let part = section.part, count = section.items.count, picked = section.picked.count
        return HStack(spacing: 8) {
            partToggle(section)
                .labelsHidden()
                .accessibilityValue(picked == count ? "Picked" : picked == 0 ? "Left out" : "\(picked) of \(count) picked")
            Button {
                opened = part
                search = ""
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(part.title)
                        .font(.body.weight(.medium))
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Text(picked == 0 ? "Left out" : picked < count ? "\(picked.formatted()) of \(count.formatted()) items"
                             : count == 1 ? "1 item" : "All \(count.formatted()) items")
                            .foregroundStyle(Color.primary.opacity(0.78))
                        Spacer(minLength: 0)
                        // A part that is left out shows what it would free.
                        Text(FootprintFormat.size((picked == 0 ? section.items : section.picked).reduce(0) { $0 + $1.size }))
                            .monospacedDigit()
                            .foregroundStyle(Color.primary.opacity(picked == 0 ? 0.6 : 1))
                    }
                    .font(.subheadline)
                    .lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isOpen ? .isSelected : [])
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(isOpen ? 0.1 : 0)))
    }

    @ViewBuilder
    private func partToggle(_ section: Section) -> some View {
        let isAll = section.picked.count == section.items.count
        if #available(macOS 13, *) {
            // Differing sources draw a dash.
            Toggle(sources: [isAll, !section.picked.isEmpty].map { isOn in
                Binding(get: { isOn }, set: { choice.set(section.part, $0) })
            }, isOn: \.self) { Text(section.part.title) }
        } else {
            Toggle(section.part.title, isOn: Binding(get: { !section.picked.isEmpty }, set: { choice.set(section.part, $0) }))
        }
    }

    // MARK: The part that is open

    private func contents(_ section: Section) -> some View {
        let query = search
        let shown = query.isEmpty ? section.items : section.items.filter { item in
            item.name.localizedCaseInsensitiveContains(query) || item.paths.contains { $0.localizedCaseInsensitiveContains(query) }
        }
        return VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title(section)).font(.headline)
                Text(detail(section.part))
                    .font(.subheadline)
                    .foregroundStyle(Color.primary.opacity(0.78))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if section.items.count > 8 {
                ArchifySearchField(placeholder: "Search these items", text: $search)
            }
            if shown.isEmpty {
                Text("Nothing here matches “\(search)”.")
                    .font(.subheadline)
                    .foregroundStyle(Color.primary.opacity(0.78))
            } else {
                ArchifyRowList(data: shown, fills: true, isFixed: true) { itemRow($0, in: section) }
                    // A short list ends below its last row.
                    .frame(maxHeight: max(CGFloat(shown.count) * 52 + 8, 120))
                    // Another part starts at its top.
                    .id(section.part)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func itemRow(_ item: OverviewModel.Plan.Item, in section: Section) -> some View {
        HStack(spacing: 10) {
            Toggle("\(item.name), \(FootprintFormat.size(item.size))", isOn: Binding(
                get: { choice.includes(item.id, in: section.part) },
                set: { choice.set(item.id, $0, in: section.part, shown: section.items.map(\.id), all: plan.allIDs(section.part)) }
            ))
            .labelsHidden()
            .accessibilityHint(item.detail)
            Image(nsImage: NSWorkspace.shared.icon(forFile: item.shown.first ?? ""))
                .resizable()
                .frame(width: 24, height: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.name)
                Text(item.detail)
                    .font(.caption)
                    .foregroundStyle(Color.primary.opacity(0.78))
            }
            .lineLimit(1)
            .truncationMode(.middle)
            .help(item.paths.prefix(12).joined(separator: "\n") + (item.paths.count > 12 ? "\nand \(item.paths.count - 12) more" : ""))
            Spacer(minLength: 8)
            Text(FootprintFormat.size(item.size))
                .monospacedDigit()
                .fixedSize()
            Button {
                NSWorkspace.shared.activateFileViewerSelecting(item.shown.map { URL(fileURLWithPath: $0) })
            } label: {
                Image(systemName: "arrow.right.circle")
            }
            .buttonStyle(.borderless)
            .help("Show in Finder")
            .accessibilityLabel("Show \(item.name), \(item.detail) in Finder")
        }
        .frame(height: 52)
    }

    // MARK: The one button

    private func bar(_ chosen: [Section]) -> some View {
        let size = chosen.reduce(0) { $0 + $1.size }
        return HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(chosen.isEmpty ? "Nothing is picked"
                     : "\(FootprintFormat.size(size)) picked" + (chosen.count == 1 ? "" : " in \(chosen.count) parts"))
                    .font(.headline)
                    .monospacedDigit()
                Text(note(chosen))
                    .font(.caption)
                    .foregroundStyle(Color.primary.opacity(0.78))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            // Not the default button: Return in the search field would press it.
            Button(chosen.isEmpty ? "Free Up Space" : "Free Up \(FootprintFormat.size(size))") {
                let current = choice
                let parts = Set(plan.sections(current).filter { !$0.picked.isEmpty }.map(\.part))
                guard !parts.isEmpty else { return }
                start(plan.without(current.left), parts)
            }
            .buttonStyle(ArchifyMainButtonStyle())
            .fixedSize()
            .disabled(chosen.isEmpty)
        }
    }

    private func note(_ chosen: [Section]) -> String {
        guard !chosen.isEmpty else { return "Check a part or single items to free their space." }
        let later = chosen.filter(\.isTrashed).reduce(0) { $0 + $1.size }
        var parts: [String] = []
        parts.append("Files that share space free less.")
        if later > 0 {
            parts.append("\(FootprintFormat.size(later)) goes to the Trash and uses space until you empty it.")
        }
        if plan.leftOut > 0 {
            parts.append(plan.leftOut == 1
                ? "1 thing you picked on the Cleanup page isn't included, as it needs a closer look there."
                : "\(plan.leftOut) things you picked on the Cleanup page aren't included, as they need a closer look there.")
        }
        parts.append("Close apps that might use these files first.")
        return parts.joined(separator: " ")
    }

    private func title(_ section: OverviewModel.Plan.Section) -> String {
        let count = section.items.count, picked = section.picked.count
        switch section.part {
        case .apps:
            if picked == 0 { return "No apps selected" }
            guard picked == count else { return "Make \(picked) of \(count) apps smaller" }
            return count == 1 ? "Make 1 app smaller" : "Make \(count) apps smaller"
        case .duplicates: return "Merge identical files"
        case .developer: return "Move caches and developer files to the Trash"
        case .leftovers, .files: return "Move leftovers to the Trash"
        }
    }

    private func detail(_ part: Part) -> String {
        switch part {
        case .apps:
            let change: String
            switch (plan.optimizing?.thins, plan.optimizing?.compresses) {
            case (true, true): change = "Removes code for other Macs and compresses files."
            case (true, false): change = "Removes code for other Macs."
            default: change = "Compresses files."
            }
            let skipped = plan.openApps == 0 ? "" : plan.openApps == 1 ? " 1 more is open and is skipped." : " \(plan.openApps) more are open and are skipped."
            return change + " To undo this, reinstall the app." + skipped
        case .duplicates: return "Every file stays where it is. Only the storage behind them is shared."
        case .developer: return "Apps may need to rebuild caches. Old logs may be lost."
        case .leftovers, .files: return "Files that may belong to apps you removed. Check them first."
        }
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
                    .foregroundStyle(Color.primary.opacity(0.78))
                    .monospacedDigit()
            }
            .font(.system(size: 13))
            GeometryReader { geometry in
                let scale = geometry.size.width / Double(space.total)
                let shown = parts.filter { $0.1 > 0 }
                let used = Double(space.total - min(space.free, space.total))
                let estimate = shown.reduce(0.0) { $0 + Double($1.1) }
                let found = min(estimate, used)
                let partScale = scale * found / max(estimate, 1)
                ZStack(alignment: .leading) {
                    Rectangle().fill(Color.primary.opacity(0.1))
                    HStack(spacing: 2) {
                        Rectangle()
                            .fill(Color.primary.opacity(0.34))
                            .frame(width: max((used - found) * scale, 0))
                        ForEach(shown.indices, id: \.self) { index in
                            Rectangle()
                                .fill(shown[index].0.left)
                                .frame(width: max(Double(shown[index].1) * partScale - 2, 3))
                        }
                    }
                    .frame(width: used * scale, alignment: .leading)
                    .clipped()
                }
                .clipShape(Capsule())
            }
            .frame(height: 10)
            .accessibilityHidden(true)
        }
        .accessibilityElement(children: .combine)
    }
}

/// The item being worked on, with a spinner that stops while the run is paused.
private struct FreeingDetail: View {
    @ObservedObject var control: RunControl
    let text: String
    /// An app that was started is always finished first.
    let isFinishing: Bool

    private var title: String {
        switch control.state {
        case .paused: return isFinishing ? "Pausing after \(text)" : "Paused"
        case .stopping: return isFinishing ? "Stopping after \(text)" : "Stopping…"
        default: return text
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            if control.state == .paused, !isFinishing {
                Image(systemName: "pause.circle.fill").foregroundStyle(.orange)
            } else {
                ProgressView().controlSize(.small)
            }
            Text(title)
                .font(.subheadline)
                .foregroundStyle(Color.primary.opacity(0.84))
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}
