//
//  SpaceMapView.swift
//  archify
//

import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension SpaceKind {
    /// Three hues that stay apart for people with color blindness, and gray
    /// for what is not the user's to change.
    var tone: ArchifyTone {
        switch self {
        case .yours: return .amber
        case .apps: return .blue
        case .appData: return .teal
        case .system: return .slate
        }
    }

    /// Dark enough to read on the light part of its tone.
    var ink: Color {
        switch self {
        case .yours: return Color(hex: 0x3A1B02)
        case .apps: return Color(hex: 0x04193F)
        case .appData: return Color(hex: 0x02302A)
        case .system: return Color(hex: 0x141C2C)
        }
    }
}

private extension SpaceNode {
    var isApp: Bool { isDirectory && name.lowercased().hasSuffix(".app") }

    /// Without ".app", as Finder shows apps.
    var shortName: String {
        isApp ? String(finderName.dropLast(4)) : finderName
    }

    /// Nothing is in it but one folder.
    var holdsOneFolder: Bool { children.count == 1 && smallerSize == 0 && children[0].canOpen }

    /// A picture of what it is, for everything that has no icon of its own.
    var symbol: String {
        if isDirectory {
            switch name {
            case "Movies": return "film"
            case "Pictures", "Photos": return "photo.on.rectangle"
            case "Music": return "music.note"
            case "Downloads": return "arrow.down.circle"
            case "Documents": return "doc.on.doc"
            case "Desktop": return "menubar.dock.rectangle"
            case "Applications": return "square.grid.2x2"
            case "Library": return "books.vertical"
            case "Users": return "person.2"
            case "System": return "gearshape"
            default: return "folder"
            }
        }
        guard let type = UTType(filenameExtension: (name as NSString).pathExtension) else { return "doc" }
        if type.conforms(to: .diskImage) { return "externaldrive" }
        if type.conforms(to: .archive) { return "archivebox" }
        if type.conforms(to: .movie) { return "film" }
        if type.conforms(to: .audio) { return "music.note" }
        if type.conforms(to: .image) { return "photo" }
        return "doc"
    }
}

enum SpaceFormat {
    static func share(_ share: Double) -> String {
        let percent = share * 100
        if percent > 0, percent < 1 { return "<1%" }
        return String(format: "%.0f%%", percent)
    }

    static func files(_ count: Int) -> String {
        count == 1 ? "1 file" : "\(count.formatted()) files"
    }

    private static let relative: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter
    }()

    static func ago(_ date: Date?) -> String {
        guard let date else { return "–" }
        // A camera or another Mac with a wrong clock can leave such a date.
        if date.timeIntervalSinceNow > 60 { return date.formatted(date: .abbreviated, time: .omitted) }
        return Date().timeIntervalSince(date) < 86_400
            ? "Today"
            : relative.localizedString(for: date, relativeTo: Date())
    }

    /// For use inside a sentence.
    static func agoInSentence(_ date: Date?) -> String {
        let ago = ago(date)
        return ago == "Today" ? "today" : ago
    }

    static func full(_ date: Date?) -> String {
        date.map { $0.formatted(date: .long, time: .shortened) } ?? "macOS has no date for this"
    }

    static func location(_ path: String) -> String {
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent().path
        let home = SpaceKind.home
        if parent == home { return "Home" }
        return parent.hasPrefix(home + "/") ? "~" + parent.dropFirst(home.count) : parent
    }
}

struct SpaceMapView: View {
    @EnvironmentObject var viewModel: SpaceMapViewModel

    var body: some View {
        Group {
            if viewModel.isScanning {
                ArchifyPage {
                    header
                    scanningCard
                }
            } else if let folder = viewModel.folder, let root = viewModel.root {
                // Laid out at the window's size. Otherwise the page's smallest
                // height would be that of a notice in the narrowest column,
                // which is taller than the window.
                GeometryReader { geometry in
                    results(folder: folder, root: root)
                        .frame(width: geometry.size.width, height: geometry.size.height)
                }
            } else {
                ArchifyPage {
                    header
                    if let problem = viewModel.problem {
                        ArchifyNotice(title: "Couldn't scan that folder", message: problem, kind: .warning)
                    }
                    sources
                }
            }
        }
        .archifyReview(item: $viewModel.review) { review in
            TrashReviewScreen(review: review, back: { viewModel.review = nil }) { viewModel.moveToTrash($0, review: review) }
        }
        .onDisappear { viewModel.forgetReview() }
    }

    private var header: some View {
        ArchifyPageHeader(
            title: "Storage",
            subtitle: "See what fills your disk, down to the file, and find big files you forgot about.",
            tone: UtilityType.storage.tone
        )
    }

    // MARK: Choosing what to scan

    private var sources: some View {
        VStack(alignment: .leading, spacing: ArchifyUI.sectionSpacing) {
            ArchifyCard(
                title: "Choose what to scan",
                subtitle: "Scanning reads names, sizes, and dates. They stay on your Mac, and nothing is changed. Archify notes the sizes of large folders to show what grew."
            ) {
                VStack(spacing: 0) {
                    ForEach(viewModel.sources) { source in
                        SpaceSourceRow(source: source, isSuggested: source.id == viewModel.sources.first?.id) {
                            viewModel.scan(source.path)
                        }
                        Divider()
                    }
                    HStack(spacing: 12) {
                        Image(systemName: "folder.badge.plus")
                            .font(.system(size: 20))
                            .foregroundStyle(.secondary)
                            .frame(width: 32)
                            .accessibilityHidden(true)
                        Text("Another folder")
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        Button("Choose…") { viewModel.chooseFolder() }
                    }
                    .padding(.vertical, 10)
                }
            }

            if !viewModel.hasFullDiskAccess {
                HStack(spacing: 12) {
                    ArchifyNotice(
                        title: "macOS may ask before Archify looks in some folders",
                        message: "To let Archify read more folders, turn it on in Full Disk Access, then reopen it.",
                        kind: .info
                    )
                    Button("Open Full Disk Access") {
                        HelperToolManager.shared.openFullDiskAccessSettings()
                    }
                }
            }
        }
        .onAppear { viewModel.refreshSources() }
    }

    private var scanningCard: some View {
        ArchifyCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Adding up \(viewModel.scanTitle)…")
                        .font(.headline)
                    Spacer()
                    Button("Cancel", role: .cancel) { viewModel.cancelScan() }
                        .keyboardShortcut(.cancelAction)
                        .controlSize(.small)
                }
                if let fraction = viewModel.scanFraction {
                    ProgressView(value: fraction).progressViewStyle(.linear)
                }
                Text("\(FootprintFormat.size(viewModel.progress.bytes)) in \(SpaceFormat.files(viewModel.progress.files))")
                    .font(.title2.weight(.semibold))
                    .monospacedDigit()
                Text(viewModel.progress.folder)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }

    // MARK: Results

    private func results(folder: SpaceNode, root: SpaceNode) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Picker("Storage view", selection: $viewModel.view) {
                    ForEach(SpaceMapViewModel.ViewKind.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                Spacer(minLength: 0)
                Button {
                    viewModel.scan(root.path, returningTo: folder)
                } label: {
                    Label("Scan Again", systemImage: "arrow.clockwise")
                }
                .fixedSize()
                Button("Change Location") { viewModel.close() }
                    .fixedSize()
            }
            .controlSize(.small)

            if let summary = viewModel.lastSummary {
                TrashNotice(summary: summary, onDismiss: viewModel.dismissSummary)
            }

            switch viewModel.view {
            case .map:
                breadcrumbs(folder)
                if folder.size == 0 {
                    emptyFolder(folder)
                } else {
                    HStack(alignment: .top, spacing: 12) {
                        SpaceBubbleMap(folder: folder, viewModel: viewModel)
                        SpaceSideList(folder: folder, viewModel: viewModel)
                            .frame(width: 250)
                    }
                    legend(root)
                    Divider()
                    SpaceDetailBar(node: viewModel.selected ?? folder, folder: folder, viewModel: viewModel)
                }
            case .list:
                breadcrumbs(folder)
                if folder.size == 0 {
                    emptyFolder(folder)
                } else {
                    SpaceTable(folder: folder, viewModel: viewModel)
                    legend(root)
                    Divider()
                    SpaceDetailBar(node: viewModel.selected ?? folder, folder: folder, viewModel: viewModel)
                }
            case .forgotten:
                ForgottenFilesView(viewModel: viewModel)
            case .grew:
                WhatGrewView(viewModel: viewModel)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 28)
        .padding(.bottom, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .disabled(viewModel.isBusy)
        .overlay {
            if let activity = viewModel.activity {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text(activity)
                    }
                    if let moving = viewModel.moving {
                        Text(moving.title).lineLimit(1).truncationMode(.middle)
                        if let fraction = moving.fraction { ProgressView(value: fraction).progressViewStyle(.linear) }
                        ArchifyWorkStatus(work: moving).font(.caption)
                    }
                }
                .font(.subheadline)
                .frame(maxWidth: viewModel.moving == nil ? nil : 320)
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(nsColor: .windowBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Color.primary.opacity(0.18), lineWidth: 1))
                .shadow(color: .black.opacity(0.25), radius: 8, y: 3)
            }
        }
    }

    private func emptyFolder(_ folder: SpaceNode) -> some View {
        ArchifyEmptyState(
            title: folder.isIncomplete ? "Couldn’t read everything here" : "Nothing here takes up space",
            message: folder.isIncomplete
                ? "macOS doesn't let Archify read this folder. Turning on Archify in Full Disk Access may help."
                : folder.fileCount > 0 || folder.cloudFolderCount > 0
                    ? "What is in this folder is empty, or only in iCloud."
                    : "This folder has no files in it.",
            systemImage: "folder"
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func breadcrumbs(_ folder: SpaceNode) -> some View {
        HStack(spacing: 8) {
            Button { viewModel.goUp() } label: {
                Image(systemName: "chevron.left")
            }
            .disabled(folder.parent == nil)
            .keyboardShortcut(.upArrow, modifiers: .command)
            .help("Go to the enclosing folder (⌘↑)")
            .accessibilityLabel("Enclosing folder")

            // The open folder is always in view. In a deep one, the folders
            // in the middle are in a menu.
            let trail = folder.trail
            let hidden = trail.count > 4 ? Array(trail[1..<(trail.count - 2)]) : []
            HStack(spacing: 4) {
                crumb(trail[0], isOpen: trail.count == 1)
                if !hidden.isEmpty {
                    crumbSeparator
                    Menu("…") {
                        ForEach(hidden) { step in Button(step.displayName) { viewModel.open(step) } }
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Folders in between")
                    .accessibilityLabel("Folders in between")
                }
                ForEach(trail.dropFirst(1 + hidden.count)) { step in
                    crumbSeparator
                    crumb(step, isOpen: step === folder)
                }
            }
            Spacer(minLength: 8)

            ArchifyBigSize(folder.size, size: 22)
                .fixedSize()
            Text(SpaceFormat.files(folder.fileCount))
                .font(.subheadline)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .fixedSize()
        }
    }

    private var crumbSeparator: some View {
        Image(systemName: "chevron.right")
            .font(.caption2)
            .foregroundStyle(.tertiary)
            .accessibilityHidden(true)
    }

    private func crumb(_ step: SpaceNode, isOpen: Bool) -> some View {
        Button { viewModel.open(step) } label: {
            Text(step.displayName).lineLimit(1).truncationMode(.middle)
        }
        .buttonStyle(.plain)
        .font(.subheadline.weight(isOpen ? .semibold : .regular))
        .foregroundStyle(isOpen ? .primary : .secondary)
        .layoutPriority(isOpen ? 1 : 0)
        .help(step.displayName)
    }

    private func legend(_ root: SpaceNode) -> some View {
        HStack(spacing: 14) {
            ForEach(SpaceKind.allCases, id: \.self) { kind in
                HStack(spacing: 5) {
                    SpaceSwatch(kind: kind)
                    Text(kind.title)
                }
            }
            Spacer(minLength: 0)
            let notes = notes(root)
            if let first = notes.first {
                let title = notes.count == 1 ? first.title : "About these sizes"
                Text(title)
                ArchifyInfoButton(title: title, message: notes.map(\.message).joined(separator: "\n\n"))
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }

    /// What the sizes leave out.
    private func notes(_ root: SpaceNode) -> [(title: String, message: String)] {
        var notes: [(title: String, message: String)] = []
        if let hidden = viewModel.hiddenSpace {
            let size = FootprintFormat.size(hidden)
            notes.append((
                "\(size) not shown",
                "The disk uses \(size) more than the files Archify could add up. That includes local Time Machine "
                    + "snapshots, virtual memory, parts of macOS, and folders macOS doesn't let Archify read."
            ))
        } else if root.isIncomplete {
            notes.append((
                "Some folders can't be read",
                "Folders macOS doesn't let Archify read are missing here. Turning on Archify in Full Disk Access shows most of them."
            ))
        }
        if root.cloudFolderCount > 0 {
            notes.append((
                "Some folders are only in iCloud",
                "Folders that are only in iCloud or another cloud service use no space on this Mac, so they aren't listed."
            ))
        }
        if root.copyCount > 0 {
            notes.append((
                "Copies are counted once",
                "Some copies of a file use the same storage as the original, so only one of them is counted and listed."
            ))
        }
        return notes
    }
}

private struct SpaceSwatch: View {
    let kind: SpaceKind

    var body: some View {
        Circle()
            .fill(LinearGradient(colors: [kind.tone.top, kind.tone.left], startPoint: .topLeading, endPoint: .bottomTrailing))
            .frame(width: 10, height: 10)
            .accessibilityHidden(true)
    }
}

private struct SpaceSourceRow: View {
    let source: SpaceMapViewModel.Source
    /// The one to try first, so its button stands out.
    let isSuggested: Bool
    let scan: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: source.path))
                .resizable()
                .frame(width: 32, height: 32)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(source.title)
                    .font(.subheadline.weight(.medium))
                if let used = source.used, let total = source.total, total > 0 {
                    GeometryReader { geometry in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.primary.opacity(0.1))
                            Capsule().fill(Color.accentColor)
                                .frame(width: geometry.size.width * min(CGFloat(used) / CGFloat(total), 1))
                        }
                    }
                    .frame(maxWidth: 320)
                    .frame(height: 5)
                    Text("\(FootprintFormat.size(used)) used of \(FootprintFormat.size(total))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text(source.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if isSuggested {
                scanButton.buttonStyle(.borderedProminent)
            } else {
                scanButton
            }
        }
        .padding(.vertical, 10)
    }

    private var scanButton: some View {
        Button("Scan", action: scan).accessibilityLabel("Scan \(source.title)")
    }
}

// MARK: - Map

private struct SpaceBubbleMap: View {
    let folder: SpaceNode
    @ObservedObject var viewModel: SpaceMapViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var zoomAnchor: UnitPoint = .center

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                SpaceBubbles(
                    folder: folder,
                    size: geometry.size,
                    bubbles: viewModel.bubbles(of: folder, in: geometry.size),
                    viewModel: viewModel
                ) { zoomAnchor = $0 }
                .id(folder.id)
                .transition(reduceMotion ? .opacity : .asymmetric(
                    insertion: .scale(scale: viewModel.isGoingIn ? 0.3 : 1.15, anchor: viewModel.isGoingIn ? zoomAnchor : .center)
                        .combined(with: .opacity),
                    removal: .opacity
                ))
            }
            .animation(.easeOut(duration: reduceMotion ? 0.12 : 0.28), value: folder.id)
        }
        .frame(minHeight: 220)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Map of \(folder.displayName). The list beside it has the same items.")
    }
}

/// One folder's bubbles.
private struct SpaceBubbles: View {
    let folder: SpaceNode
    let size: CGSize
    let bubbles: [BubbleLayout.Bubble]
    @ObservedObject var viewModel: SpaceMapViewModel
    let onZoom: (UnitPoint) -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var pointer: CGPoint?

    var body: some View {
        let hit = pointer.flatMap { BubbleLayout.hit($0, in: bubbles) }

        ZStack(alignment: .topLeading) {
            Canvas { context, _ in bubbles.forEach { draw($0, in: context) } }
                .overlay {
                    // A right-click need not be preceded by a mouse move.
                    ForEach(bubbles, id: \.node?.id) { bubble in
                        if let node = bubble.node {
                            Color.clear
                                .frame(width: bubble.radius * 2, height: bubble.radius * 2)
                                .contentShape(Circle())
                                .contextMenu { SpaceItemMenu(node: node, viewModel: viewModel) }
                                .position(bubble.center)
                        }
                    }
                }
            PointerTracker { point in
                pointer = point
                viewModel.hover(point.flatMap { BubbleLayout.hit($0, in: bubbles) }?.node)
            }
            if let pointer, let hit {
                tooltip(for: hit)
                    .offset(tooltipOffset(at: pointer))
                    .allowsHitTesting(false)
            }
        }
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0).onEnded { value in
            guard abs(value.translation.width) < 4, abs(value.translation.height) < 4 else { return }
            guard let bubble = BubbleLayout.hit(value.location, in: bubbles) else {
                viewModel.select(nil)
                return
            }
            guard let node = bubble.node else {
                // The list has the smaller items the map has no room for.
                viewModel.view = .list
                return
            }
            onZoom(UnitPoint(x: bubble.center.x / max(size.width, 1), y: bubble.center.y / max(size.height, 1)))
            viewModel.choose(node)
        })
        .onChange(of: size) { _ in
            if pointer != nil {
                pointer = nil
                viewModel.hover(nil)
            }
        }
    }

    private func draw(_ bubble: BubbleLayout.Bubble, in context: GraphicsContext) {
        let isSelected = bubble.node != nil && viewModel.selected === bubble.node
        let isActive = isSelected || bubble.node != nil && viewModel.hovered === bubble.node
        let center = bubble.center, radius = bubble.radius
        let rect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
        let circle = Path(ellipseIn: rect)

        if let node = bubble.node {
            let tone = node.kind.tone
            var shadow = context
            shadow.addFilter(.blur(radius: min(radius * 0.1, 7)))
            shadow.fill(
                Path(ellipseIn: rect.insetBy(dx: radius * 0.06, dy: radius * 0.06).offsetBy(dx: 0, dy: min(radius * 0.1, 8) + radius * 0.04)),
                with: .color(Color(hex: 0x04102A, opacity: scheme == .dark ? 0.5 : 0.24))
            )
            // Lit from the top left, like the pyramid.
            context.fill(circle, with: .radialGradient(
                Gradient(stops: [
                    .init(color: tone.top, location: 0),
                    .init(color: tone.left, location: 0.68),
                    .init(color: tone.right, location: 1)
                ]),
                center: CGPoint(x: center.x - radius * 0.38, y: center.y - radius * 0.46),
                startRadius: 0,
                endRadius: radius * 1.62
            ))
            context.stroke(
                Path(ellipseIn: rect.insetBy(dx: 0.75, dy: 0.75)),
                with: .linearGradient(
                    Gradient(colors: [.white.opacity(0.8), .white.opacity(0.05)]),
                    startPoint: rect.origin,
                    endPoint: CGPoint(x: rect.maxX, y: rect.maxY)
                ),
                lineWidth: 1.5
            )
        } else {
            // Clear glass: everything too small for a bubble of its own.
            context.fill(circle, with: .color(.primary.opacity(0.07)))
            context.stroke(Path(ellipseIn: rect.insetBy(dx: 0.75, dy: 0.75)), with: .color(.primary.opacity(0.22)), lineWidth: 1.5)
        }
        if isActive {
            context.fill(circle, with: .color(.white.opacity(0.16)))
            context.stroke(Path(ellipseIn: rect.insetBy(dx: -2.5, dy: -2.5)), with: .color(.primary.opacity(isSelected ? 0.95 : 0.55)), lineWidth: 2)
        }
        label(bubble, in: context)
    }

    private func label(_ bubble: BubbleLayout.Bubble, in context: GraphicsContext) {
        let center = bubble.center, radius = bubble.radius
        let ink = bubble.node?.kind.ink ?? .primary
        let icon = bubble.node.flatMap(viewModel.icon)
        let nameSize = min(max(radius * 0.17, 11), 20), amountSize = min(max(radius * 0.145, 10.5), 17)

        // What fits: a picture, then a size, then a name. An app's icon says
        // more than the start of its name.
        let hasAmount = radius >= 36
        let hasName = hasAmount && (icon == nil || radius >= 50)
        let hasPicture = bubble.node != nil && (!hasName || radius >= 50)
        let pictureSize = !hasAmount ? radius * 0.95 : icon == nil ? min(radius * 0.46, 54) : min(radius * 0.62, 88)
        let textHeight = ((hasName ? nameSize : 0) + (hasAmount ? amountSize : 0)) * 1.25
        let spacing = hasAmount && hasPicture ? radius * 0.07 : 0
        var y = center.y - (textHeight + spacing + (hasPicture ? pictureSize : 0)) / 2

        if hasPicture, let node = bubble.node {
            let middle = CGPoint(x: center.x, y: y + pictureSize / 2)
            if let icon {
                let side = pictureSize * 1.12
                context.draw(Image(nsImage: icon), in: CGRect(x: middle.x - side / 2, y: middle.y - side / 2, width: side, height: side))
            } else {
                context.draw(
                    Text(Image(systemName: node.symbol)).font(.system(size: pictureSize * 0.74, weight: .medium)).foregroundColor(ink.opacity(0.85)),
                    at: middle
                )
            }
            y += pictureSize + spacing
        } else if !hasAmount {
            context.draw(Text(Image(systemName: "ellipsis")).font(.system(size: 13, weight: .bold)).foregroundColor(ink), at: center)
        }

        func line(_ text: String, _ size: CGFloat, _ weight: Font.Weight) {
            let height = size * 1.25
            // As wide as the circle is at the line's far edge.
            let far = max(abs(y - center.y), abs(y + height - center.y))
            let width = 2 * max(radius * radius - far * far, 0).squareRoot() - radius * 0.14
            let text = context.resolve(Text(text).font(.system(size: size, weight: weight)).foregroundColor(ink))
            let fitted = min(text.measure(in: CGSize(width: 2000, height: height)).width, width)
            context.draw(text, in: CGRect(x: center.x - fitted / 2, y: y, width: fitted + 0.5, height: height))
            y += height
        }
        if hasName { line(bubble.node?.shortName ?? "The rest", nameSize, .semibold) }
        if hasAmount { line(FootprintFormat.size(bubble.size), amountSize, hasName ? .regular : .medium) }
    }

    private static let tooltipSize = CGSize(width: 220, height: 60)

    private func tooltipOffset(at point: CGPoint) -> CGSize {
        let box = Self.tooltipSize
        let x = point.x + 16 + box.width > size.width ? point.x - 12 - box.width : point.x + 16
        let y = point.y + 18 + box.height > size.height ? point.y - 10 - box.height : point.y + 18
        return CGSize(width: max(x, 0), height: max(y, 0))
    }

    private func tooltip(for bubble: BubbleLayout.Bubble) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(bubble.node?.shortName ?? "\(SpaceFormat.files(bubble.count)) in smaller items")
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .truncationMode(.middle)
            Text(
                bubble.node == nil
                    ? "\(FootprintFormat.size(bubble.size)). Click to see the list."
                    : "\(FootprintFormat.size(bubble.size)), \(SpaceFormat.share(folder.size > 0 ? Double(bubble.size) / Double(folder.size) : 0)) of \(folder.displayName)"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        .padding(10)
        .frame(width: Self.tooltipSize.width, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(nsColor: .windowBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.primary.opacity(0.18), lineWidth: 1))
        .shadow(color: .black.opacity(0.25), radius: 8, y: 3)
    }
}

/// Reports where the pointer is, and lets every click through.
private struct PointerTracker: NSViewRepresentable {
    let onMove: (CGPoint?) -> Void

    final class TrackingView: NSView {
        var onMove: ((CGPoint?) -> Void)?
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(
                rect: .zero,
                options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                owner: self
            ))
        }

        override func mouseMoved(with event: NSEvent) { onMove?(convert(event.locationInWindow, from: nil)) }
        override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
        override func mouseExited(with event: NSEvent) { onMove?(nil) }
    }

    func makeNSView(context: Context) -> TrackingView {
        let view = TrackingView()
        view.onMove = onMove
        return view
    }

    func updateNSView(_ view: TrackingView, context: Context) { view.onMove = onMove }
}

private struct SpaceItemMenu: View {
    let node: SpaceNode
    let viewModel: SpaceMapViewModel

    var body: some View {
        if node.canOpen {
            Button("Open “\(node.finderName)”") { viewModel.open(node) }
        }
        Button("Show in Finder") { viewModel.showInFinder(node) }
        Divider()
        Button("Move to Trash…") { viewModel.reviewTrash([node]) }
            .disabled(viewModel.trashRefusal(node) != nil)
    }
}

private struct SpaceSideList: View {
    let folder: SpaceNode
    @ObservedObject var viewModel: SpaceMapViewModel

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(folder.children.filter { $0.size > 0 }) { node in row(node) }
                if folder.smallerSize > 0 {
                    HStack {
                        Text("\(SpaceFormat.files(folder.smallerCount)) under 1 MB")
                        Spacer()
                        Text(FootprintFormat.size(folder.smallerSize)).monospacedDigit()
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(8)
                }
            }
            .padding(6)
        }
        .id(folder.id)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.primary.opacity(0.05))
        )
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func row(_ node: SpaceNode) -> some View {
        let isActive = viewModel.hovered === node || viewModel.selected === node
        return Button { viewModel.choose(node) } label: {
            HStack(spacing: 10) {
                SpaceBadge(node: node, icon: viewModel.icon(for: node))
                VStack(alignment: .leading, spacing: 1) {
                    Text(node.shortName)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(FootprintFormat.size(node.size))
                        .font(.subheadline)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .opacity(node.canOpen ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(isActive ? 0.09 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { viewModel.hover($0 ? node : nil) }
        .contextMenu { SpaceItemMenu(node: node, viewModel: viewModel) }
        .accessibilityAction(named: "Show in Finder") { viewModel.showInFinder(node) }
        .modifier(SpaceTrashAction(refusal: viewModel.trashRefusal(node), opens: node.canOpen) { viewModel.reviewTrash([node]) })
        .accessibilityAddTraits(viewModel.selected === node ? .isSelected : [])
        .accessibilityLabel("\(node.finderName), \(FootprintFormat.size(node.size)), \(SpaceFormat.share(node.share(of: folder))), \(node.kind.title)")
    }
}

/// Offers what the menu does to VoiceOver, or says why it can't.
private struct SpaceTrashAction: ViewModifier {
    let refusal: String?
    let opens: Bool
    let move: () -> Void

    func body(content: Content) -> some View {
        let hint = opens ? "Shows what is in it." : ""
        if let refusal {
            content.accessibilityHint("\(hint) It can't be moved to the Trash. \(refusal)")
        } else {
            content.accessibilityHint(hint).accessibilityAction(named: "Move to Trash", move)
        }
    }
}

/// The item's bubble, small enough for a list.
private struct SpaceBadge: View {
    let node: SpaceNode
    let icon: NSImage?

    var body: some View {
        ZStack {
            if let icon {
                Image(nsImage: icon).resizable()
            } else {
                Circle().fill(LinearGradient(colors: [node.kind.tone.top, node.kind.tone.left], startPoint: .topLeading, endPoint: .bottomTrailing))
                Image(systemName: node.symbol)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(node.kind.ink.opacity(0.85))
            }
        }
        .frame(width: 30, height: 30)
        .accessibilityHidden(true)
    }
}

private struct SpaceShareBar: View {
    let share: Double
    let kind: SpaceKind

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.07))
                Capsule().fill(kind.tone.left).frame(width: max(geometry.size.width * share, 2))
            }
        }
        .frame(height: 4)
        .accessibilityHidden(true)
    }
}

/// The selected item, or the open folder, and what can be done with it.
private struct SpaceDetailBar: View {
    let node: SpaceNode
    let folder: SpaceNode
    @ObservedObject var viewModel: SpaceMapViewModel

    var body: some View {
        HStack(spacing: 12) {
            if node === folder {
                Text(hint)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button("Show Folder in Finder") { viewModel.showInFinder(folder) }
            } else {
                selection
            }
        }
        // The same height either way, so the map keeps its size.
        .frame(height: 64)
    }

    /// The header already describes the open folder, so with nothing
    /// selected the bar says what to do instead.
    private var hint: String {
        if viewModel.view == .map { return "Click a bubble to look inside. Right-click it for more, such as Move to Trash." }
        if #available(macOS 13.0, *) { return "Select an item to see its details. Double-click a folder to open it." }
        return "Select an item to see its details or open it."
    }

    @ViewBuilder
    private var selection: some View {
        let path = node.path
        let refusal = viewModel.trashRefusal(node)
        Image(nsImage: NSWorkspace.shared.icon(forFile: path))
            .resizable()
            .frame(width: 32, height: 32)
            .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 2) {
            Text(node.displayName)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .truncationMode(.middle)
            Text(details)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if let refusal {
                Text(refusal)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .help(path)
        Spacer(minLength: 8)
        if node.canOpen {
            Button("Open") { viewModel.open(node) }
                .keyboardShortcut(.downArrow, modifiers: .command)
                .help("Open this folder (⌘↓)")
        }
        Button("Show in Finder") { viewModel.showInFinder(node) }
        Button("Move to Trash…") { viewModel.reviewTrash([node]) }
            .keyboardShortcut(.delete, modifiers: .command)
            .disabled(refusal != nil)
            .help(refusal ?? "Asks you to confirm first (⌘⌫)")
    }

    private var details: String {
        var parts = [
            FootprintFormat.size(node.size),
            "\(SpaceFormat.share(node.share(of: folder))) of \(folder.displayName)"
        ]
        if node.isDirectory { parts.append(SpaceFormat.files(node.fileCount)) }
        if let modified = node.modified { parts.append("Changed \(SpaceFormat.agoInSentence(modified))") }
        if let opened = viewModel.lastOpened(node) { parts.append("Opened \(SpaceFormat.agoInSentence(opened))") }
        return parts.joined(separator: " · ")
    }
}

// MARK: - List

struct SpaceRow: Identifiable {
    let node: SpaceNode
    let changed: Date
    let opened: Date
    var id: ObjectIdentifier { node.id }
    var name: String { node.name }
    var size: UInt64 { node.size }
}

private struct SpaceTable: View {
    let folder: SpaceNode
    @ObservedObject var viewModel: SpaceMapViewModel

    typealias Row = SpaceRow

    var body: some View {
        let rows = viewModel.rows(of: folder)
        VStack(alignment: .leading, spacing: 8) {
            table(rows)
                // So the arrow keys work right away, in every folder.
                .tableStyle(.inset(alternatesRowBackgrounds: false))
                .archifyClearList()
                .background(Color.primary.opacity(0.03))
                .background(TableFocus())
                .id(tableID(rows.count))
            if folder.smallerSize > 0 {
                Text("Not listed: \(SpaceFormat.files(folder.smallerCount)) under 1 MB, \(FootprintFormat.size(folder.smallerSize)) in total")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxHeight: .infinity)
    }

    /// Moving thousands of rows into a new order takes a table far longer
    /// than starting over with them in that order.
    private func tableID(_ count: Int) -> String {
        let folder = "\(folder.id)"
        return count > 1_000 ? "\(folder) \(viewModel.sort) \(viewModel.isAscending)" : folder
    }

    @ViewBuilder
    private func table(_ rows: [Row]) -> some View {
        let table = Table(rows, selection: selection, sortOrder: sortOrder) {
            TableColumn("Name", value: \.name) { row in name(row.node) }
                .width(min: 130, ideal: 180)
            TableColumn("Size", value: \.size) { row in
                Text(FootprintFormat.size(row.size))
                    .monospacedDigit()
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: 62, ideal: 68)
            TableColumn("Share") { row in SpaceShareCell(share: row.node.share(of: folder), kind: row.node.kind) }
                .width(min: 76, ideal: 90)
            TableColumn("Changed", value: \.changed) { row in date(row.node.modified) }
                .width(min: 80, ideal: 92)
            TableColumn("Last Opened", value: \.opened) { row in
                // macOS keeps this for files and apps, so a dash on every
                // folder would only look like "never".
                let opened = viewModel.lastOpened(row.node)
                if opened != nil || !row.node.canOpen {
                    if viewModel.knowsLastOpened(row.node) {
                        date(opened)
                    } else {
                        Text("…")
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Checking")
                            .onAppear { viewModel.loadOpenedDate(of: row.node) }
                    }
                }
            }
                .width(min: 80, ideal: 92)
        }
        if #available(macOS 13.0, *) {
            table.contextMenu(forSelectionType: ObjectIdentifier.self) { ids in
                if let node = node(ids.first) { SpaceItemMenu(node: node, viewModel: viewModel) }
            } primaryAction: { ids in
                if let node = node(ids.first) { viewModel.choose(node) }
            }
        } else {
            table
        }
    }

    private func name(_ node: SpaceNode) -> some View {
        HStack(spacing: 6) {
            Image(nsImage: viewModel.listIcon(for: node))
                .resizable()
                .frame(width: 16, height: 16)
                .accessibilityHidden(true)
            Text(node.shortName).lineLimit(1).truncationMode(.middle)
        }
        .help(node.finderName)
    }

    private func date(_ date: Date?) -> some View {
        Text(SpaceFormat.ago(date))
            .foregroundStyle(.secondary)
            .help(SpaceFormat.full(date))
    }

    private func node(_ id: ObjectIdentifier?) -> SpaceNode? {
        folder.children.first { $0.id == id }
    }

    private var selection: Binding<ObjectIdentifier?> {
        Binding(get: { viewModel.selected?.id }, set: { viewModel.select(node($0)) })
    }

    /// The table shows and changes the order. The view model sorts, since
    /// items without a date come last either way.
    private var sortOrder: Binding<[KeyPathComparator<Row>]> {
        Binding(
            get: {
                let order: SortOrder = viewModel.isAscending ? .forward : .reverse
                switch viewModel.sort {
                case .name: return [KeyPathComparator(\Row.name, order: order)]
                case .size: return [KeyPathComparator(\Row.size, order: order)]
                case .changed: return [KeyPathComparator(\Row.changed, order: order)]
                case .opened: return [KeyPathComparator(\Row.opened, order: order)]
                }
            },
            set: { order in
                switch order.first?.keyPath {
                case \Row.name: viewModel.toggleSort(.name)
                case \Row.size: viewModel.toggleSort(.size)
                case \Row.changed: viewModel.toggleSort(.changed)
                case \Row.opened: viewModel.toggleSort(.opened)
                default: break
                }
            }
        )
    }
}

/// Gives the keyboard to the table it is behind when the table appears.
/// SwiftUI's own focus does nothing for a table on macOS.
private struct TableFocus: NSViewRepresentable {
    final class Finder: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window else { return }
                var parent = self.superview
                while let view = parent {
                    if let table = Self.table(in: view, near: self) {
                        window.makeFirstResponder(table)
                        return
                    }
                    parent = view.superview
                }
            }
        }

        /// The sidebar is a table too, so only one that overlaps this view counts.
        private static func table(in view: NSView, near finder: NSView) -> NSTableView? {
            if let table = view as? NSTableView,
               table.convert(table.visibleRect, to: nil).intersects(finder.convert(finder.bounds, to: nil)) {
                return table
            }
            return view.subviews.lazy.compactMap { Self.table(in: $0, near: finder) }.first
        }
    }

    func makeNSView(context: Context) -> Finder { Finder() }
    func updateNSView(_ view: Finder, context: Context) {}
}

private struct SpaceShareCell: View {
    let share: Double
    let kind: SpaceKind

    var body: some View {
        HStack(spacing: 6) {
            SpaceShareBar(share: share, kind: kind)
            Text(SpaceFormat.share(share))
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 32, alignment: .trailing)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(SpaceFormat.share(share)), \(kind.title)")
    }
}

// MARK: - Forgotten files

private struct ForgottenFilesView: View {
    @ObservedObject var viewModel: SpaceMapViewModel

    var body: some View {
        let files = viewModel.forgottenFiles
        let chosen = files.filter { viewModel.picked.contains($0.id) }

        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(viewModel.isFindingForgotten ? "Looking for big files…" : title(files))
                    .font(.headline)
                Text("Files of 50 MB or more with no recorded use, edits or additions in \(viewModel.age.title).")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Picker("No recorded use in", selection: $viewModel.age) {
                ForEach(SpaceMapViewModel.Age.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .fixedSize()
        }

        if files.isEmpty {
            VStack(spacing: 0) {
                if viewModel.isFindingForgotten {
                    ArchifyEmptyState(
                        title: "One moment",
                        message: "Checking when each big file was last opened.",
                        systemImage: "clock"
                    )
                } else {
                    ArchifyEmptyState(
                        title: "No forgotten files",
                        message: viewModel.hasBigFiles
                            ? "No large files matched these dates. Archify skips files without dates."
                            : "None of your own files here are 50 MB or more.",
                        systemImage: "checkmark.circle"
                    )
                    if let shorter = viewModel.shorterAge {
                        Button("Show \(SpaceFormat.files(shorter.count)) with no recorded use in \(shorter.age.title)") {
                            viewModel.age = shorter.age
                        }
                    }
                }
            }
            .frame(maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(files) { file in
                        row(file)
                        Divider().padding(.leading, 44)
                    }
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.05))
            )
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .frame(maxHeight: .infinity)

            Divider()
            HStack {
                Text(chosen.isEmpty
                    ? "Select the files you no longer need."
                    : "\(chosen.count) selected · \(FootprintFormat.size(chosen.reduce(0) { $0 + $1.node.size }))")
                    .font(.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Move to Trash…") { viewModel.reviewTrash(chosen.map(\.node)) }
                    .buttonStyle(.borderedProminent)
                    .disabled(chosen.isEmpty)
            }
        }
    }

    private func title(_ files: [ForgottenFile]) -> String {
        guard !files.isEmpty else { return "Forgotten files" }
        return "\(SpaceFormat.files(files.count)) you may have forgotten · "
            + FootprintFormat.size(files.reduce(0) { $0 + $1.node.size })
    }

    private func row(_ file: ForgottenFile) -> some View {
        let isPicked = viewModel.picked.contains(file.id)
        return Button { viewModel.togglePicked(file.id) } label: {
            HStack(spacing: 10) {
                ArchifySelectionMark(isSelected: isPicked)
                Image(nsImage: NSWorkspace.shared.icon(forFile: file.path))
                    .resizable()
                    .frame(width: 26, height: 26)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(file.node.finderName).font(.subheadline.weight(.medium)).lineLimit(1).truncationMode(.middle)
                    Text(SpaceFormat.location(file.path))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 2) {
                    Text(file.lastOpened.map { "Opened \(SpaceFormat.agoInSentence($0))" } ?? "No record of being opened")
                    Text("Changed \(SpaceFormat.agoInSentence(file.node.modified))")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                Text(FootprintFormat.size(file.node.size))
                    .font(.subheadline.weight(.semibold))
                    .monospacedDigit()
                    .frame(width: 80, alignment: .trailing)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(file.path)
        .accessibilityValue(isPicked ? "Selected" : "Not selected")
        .contextMenu {
            Button("Show in Finder") { viewModel.showInFinder(file.node) }
            Button("Show on the Map") { viewModel.showOnMap(file.node) }
        }
    }
}

// MARK: - View model

final class SpaceMapViewModel: ObservableObject {
    enum ViewKind: CaseIterable {
        case map, list, forgotten, grew

        var title: String {
            switch self {
            case .map: return "Map"
            case .list: return "List"
            case .forgotten: return "Forgotten Files"
            case .grew: return "What Grew"
            }
        }
    }

    enum Sort {
        case name, size, changed, opened

        var title: String {
            switch self {
            case .name: return "Name"
            case .size: return "Size"
            case .changed: return "Changed"
            case .opened: return "Last Opened"
            }
        }
    }

    enum Age: Int, CaseIterable {
        case sixMonths = 6, year = 12, twoYears = 24

        var title: String {
            switch self {
            case .sixMonths: return "6 months"
            case .year: return "1 year"
            case .twoYears: return "2 years"
            }
        }

        var date: Date { Calendar.current.date(byAdding: .month, value: -rawValue, to: Date()) ?? .distantPast }
    }

    struct Source: Identifiable {
        var id: String { path }
        let path: String
        let title: String
        var detail = ""
        var used: UInt64?
        var total: UInt64?
    }

    @Published private(set) var sources: [Source] = []
    @Published private(set) var hasFullDiskAccess = true
    @Published private(set) var isScanning = false
    @Published private(set) var progress = SpaceScanner.Progress()
    @Published private(set) var problem: String?
    @Published private(set) var root: SpaceNode?
    @Published private(set) var folder: SpaceNode?
    @Published private(set) var selected: SpaceNode?
    @Published private(set) var hovered: SpaceNode?
    /// Changes when items leave the map, so it is laid out again.
    @Published private(set) var revision = 0
    @Published var view: ViewKind = .map
    @Published private(set) var sort: Sort = .size
    @Published private(set) var isAscending = false
    @Published private var openedDates: [ObjectIdentifier: Date?] = [:] { didSet { cachedRows = nil } }
    private var rowsWithoutDate: [SpaceNode] = []
    @Published var age: Age = .year { didSet { picked = [] } }
    @Published private(set) var picked: Set<ObjectIdentifier> = []
    @Published private var bigFiles: [ForgottenFile] = []
    @Published private(set) var isFindingForgotten = false
    @Published var review: TrashReview?
    @Published private(set) var isRemoving = false
    /// Reading what is in the chosen items before asking to confirm.
    @Published private(set) var isChecking = false
    /// What to show when either takes longer than a moment.
    @Published private(set) var activity: String?
    @Published private(set) var moving: TrashWork?
    @Published private(set) var lastSummary: TrashSummary?
    /// What the disk uses beyond the files that were added up.
    @Published private(set) var hiddenSpace: UInt64?

    private(set) var isGoingIn = true
    private var scanPath = ""
    private var placeToRestore: [String] = []
    private var typeIcons: [String: NSImage] = [:]
    private var icons: [ObjectIdentifier: NSImage] = [:]
    private var cachedRows: (folder: ObjectIdentifier, revision: Int, sort: Sort, isAscending: Bool, rows: [SpaceRow])?
    private var cachedBubbles: (folder: SpaceNode, revision: Int, size: CGSize, bubbles: [BubbleLayout.Bubble])?
    private var scanner: SpaceScanner?
    private var timer: Timer?

    // MARK: Scanning

    func refreshSources() {
        let home = SpaceKind.home
        var sources = [Source(path: home, title: "Your home folder", detail: "Documents, downloads, media, and app data")]
        let keys: [URLResourceKey] = [.volumeLocalizedNameKey, .volumeIsBrowsableKey, .volumeIsLocalKey]
        let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: .skipHiddenVolumes) ?? []
        for volume in volumes where volume.path == "/" || SpaceKind.isVolume(volume.path) {
            let values = try? volume.resourceValues(forKeys: Set(keys))
            guard values?.volumeIsLocal != false else { continue }
            let space = Self.space(of: volume.path)
            sources.append(Source(
                path: volume.path,
                title: values?.volumeLocalizedName ?? volume.lastPathComponent,
                used: space?.used,
                total: space?.total
            ))
        }
        self.sources = sources
        hasFullDiskAccess = Self.checkFullDiskAccess()
    }

    private static func space(of path: String) -> (used: UInt64, total: UInt64)? {
        var info = statfs()
        guard statfs(path, &info) == 0 else { return nil }
        let block = UInt64(info.f_bsize)
        return ((info.f_blocks - min(info.f_bfree, info.f_blocks)) * block, info.f_blocks * block)
    }

    /// Only an app with Full Disk Access can read this file, and trying
    /// never makes macOS ask.
    static func checkFullDiskAccess() -> Bool {
        // A new account may not have its own yet, but every Mac has one.
        for library in [SpaceKind.home + "/Library", "/Library"] {
            let descriptor = Darwin.open(library + "/Application Support/com.apple.TCC/TCC.db", O_RDONLY | O_CLOEXEC)
            if descriptor >= 0 {
                Darwin.close(descriptor)
                return true
            }
            if errno != ENOENT { return false }
        }
        return false
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Scan"
        panel.begin { [weak self] response in
            guard response == .OK, let path = panel.url?.path else { return }
            self?.scan(TrashPolicy.realPath(path) ?? path)
        }
    }

    var scanTitle: String {
        sources.first { $0.path == scanPath }?.title ?? FileManager.default.displayName(atPath: scanPath)
    }

    var scanFraction: Double? {
        guard scanPath == "/" || SpaceKind.isVolume(scanPath),
              let used = Self.space(of: scanPath)?.used, used > 0
        else { return nil }
        return min(Double(progress.bytes) / Double(used), 1)
    }

    /// - Parameter place: The open folder, to come back to after scanning again.
    func scan(_ path: String, returningTo place: SpaceNode? = nil) {
        guard !isScanning, !isBusy else { return }
        placeToRestore = place?.trail.dropFirst().map(\.name) ?? []
        close()
        problem = nil
        scanPath = path
        isScanning = true
        progress = SpaceScanner.Progress()
        let scanner = SpaceScanner()
        self.scanner = scanner
        timer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
            self?.progress = scanner.progress
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let root = scanner.scan(path)
            DispatchQueue.main.async { self.finish(scanner, root: root) }
        }
    }

    private func finish(_ scanner: SpaceScanner, root: SpaceNode?) {
        guard self.scanner === scanner else { return }
        endScan()
        guard let root else {
            problem = "It may have been moved, or macOS doesn't let Archify read it."
            return
        }
        self.root = root
        if scanPath == "/", let used = Self.space(of: "/")?.used, used > root.size { hiddenSpace = used - root.size }
        var place = root
        for name in placeToRestore {
            guard let next = place.children.first(where: { $0.name == name && $0.canOpen }) else { break }
            place = next
        }
        open(place)
        findForgottenFiles(in: root)
        remember(root, unread: scanner.unread)
    }

    // MARK: What grew

    /// Earlier scans of the same folder that saw as much, newest first.
    @Published private(set) var earlier: [SpaceRecord] = []
    @Published private(set) var comparedDate: Date?
    @Published private(set) var changes: [GrownFolder] = []
    @Published private(set) var isComparing = false
    private var latest: SpaceRecord?

    private func remember(_ root: SpaceNode, unread: [String]) {
        let record = SpaceRecord(root, hasFullDiskAccess: Self.checkFullDiskAccess(), unread: unread)
        latest = record
        isComparing = true
        DispatchQueue.global(qos: .utility).async {
            let history = SpaceHistory()
            let earlier = history.records(of: record.root).filter(record.isComparable)
            history.add(record)
            DispatchQueue.main.async {
                guard self.latest == record else { return }
                self.isComparing = false
                self.earlier = earlier
                // A scan from a moment ago has little to compare with.
                let old = earlier.first { record.date.timeIntervalSince($0.date) > 12 * 60 * 60 } ?? earlier.first
                if let old { self.compare(with: old.date) }
            }
        }
    }

    func compare(with date: Date) {
        guard let latest, let old = earlier.first(where: { $0.date == date }) else { return }
        comparedDate = date
        changes = []
        isComparing = true
        DispatchQueue.global(qos: .userInitiated).async {
            let changes = SpaceChange.between(old, latest).map { GrownFolder($0, root: latest.root) }
            DispatchQueue.main.async {
                guard self.latest == latest, self.comparedDate == date else { return }
                self.changes = changes
                self.isComparing = false
            }
        }
    }

    /// The folder on the map, unless it is gone by now.
    func node(for change: GrownFolder) -> SpaceNode? {
        root.flatMap { SystemDataScanner.node(change.change.path, in: $0) }
    }

    /// Of the whole folder, as a change that is listed can hold another one.
    var totalGrown: Int64? {
        guard !leavesOutFolders, let latest, let old = earlier.first(where: { $0.date == comparedDate }) else { return nil }
        return Int64(latest.size) - Int64(old.size)
    }

    /// Whether some folders are left out because only one scan read them.
    var leavesOutFolders: Bool {
        guard let latest, let old = earlier.first(where: { $0.date == comparedDate }) else { return false }
        return !latest.readDifferently(from: old).isEmpty
    }

    func forgetHistory(ofEverything: Bool = false) {
        SpaceHistory().removeAll(of: ofEverything ? nil : latest?.root)
        earlier = []
        changes = []
        comparedDate = nil
        isComparing = false
        if let latest { SpaceHistory().add(latest) }
    }

    private func endScan() {
        timer?.invalidate()
        timer = nil
        scanner = nil
        isScanning = false
    }

    func cancelScan() {
        scanner?.cancel()
        endScan()
    }

    func close() {
        root = nil
        folder = nil
        selected = nil
        hovered = nil
        hiddenSpace = nil
        lastSummary = nil
        openedDates = [:]
        cachedRows = nil
        cachedBubbles = nil
        icons = [:]
        bigFiles = []
        isFindingForgotten = false
        picked = []
        latest = nil
        earlier = []
        changes = []
        comparedDate = nil
        isComparing = false
    }

    // MARK: Moving around

    func hover(_ node: SpaceNode?) {
        if hovered !== node { hovered = node }
    }

    func select(_ node: SpaceNode?) {
        if selected !== node { selected = node }
    }

    func dismissSummary() { lastSummary = nil }

    /// Opens a folder, or selects a file in the folder it is in.
    func choose(_ node: SpaceNode) {
        if node.canOpen {
            // A lone folder, such as Contents in every app, would only show
            // one bubble.
            var folder = node
            while folder.holdsOneFolder { folder = folder.children[0] }
            open(folder)
        } else {
            if let parent = node.parent, parent !== folder { open(parent) }
            selected = node
            loadOpenedDates(for: [node])
        }
    }

    func open(_ node: SpaceNode) {
        isGoingIn = !(folder?.trail.contains { $0 === node } ?? false)
        selected = nil
        hovered = nil
        folder = node
        loadOpenedDates(for: sort == .opened ? node.children : Array(node.children.prefix(300)))
    }

    func goUp() {
        guard var folder = folder?.parent else { return }
        while folder.holdsOneFolder, let parent = folder.parent { folder = parent }
        open(folder)
    }

    /// An app's icon, kept so the map can draw it on every change.
    func icon(for node: SpaceNode) -> NSImage? {
        guard node.isApp else { return nil }
        if let icon = icons[node.id] { return icon }
        let icon = NSWorkspace.shared.icon(forFile: node.path)
        icons[node.id] = icon
        return icon
    }

    /// The icon for the item's kind, which needs nothing from the disk, so
    /// long lists scroll smoothly.
    func listIcon(for node: SpaceNode) -> NSImage {
        if let icon = icon(for: node) { return icon }
        let name = (node.name as NSString).pathExtension.lowercased()
        let key = node.isDirectory ? "/" + name : name
        if let icon = typeIcons[key] { return icon }
        var type = UTType(filenameExtension: name, conformingTo: node.isDirectory ? .package : .data)
        // Any other folder, such as "Backup 2.0".
        if node.isDirectory, type?.isDynamic != false { type = .folder }
        let icon = NSWorkspace.shared.icon(for: type ?? .data)
        typeIcons[key] = icon
        return icon
    }

    /// The folder's bubbles, kept because the pointer redraws them often.
    func bubbles(of folder: SpaceNode, in size: CGSize) -> [BubbleLayout.Bubble] {
        if let kept = cachedBubbles, kept.folder === folder, kept.revision == revision, kept.size == size { return kept.bubbles }
        // Room for the ring and the shadow of a bubble at the edge.
        let area = CGRect(origin: .zero, size: size).insetBy(dx: 6, dy: 14)
        let bubbles = BubbleLayout.bubbles(for: folder, in: area.size, at: area.origin)
        cachedBubbles = (folder, revision, size, bubbles)
        return bubbles
    }

    func showInFinder(_ node: SpaceNode) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: node.path)])
    }

    func showOnMap(_ node: SpaceNode) {
        view = .map
        choose(node)
    }

    // MARK: Dates and sorting

    func lastOpened(_ node: SpaceNode) -> Date? { openedDates[node.id] ?? nil }

    /// Whether macOS was asked, also if it had no date.
    func knowsLastOpened(_ node: SpaceNode) -> Bool { openedDates[node.id] != nil }

    /// For a row that comes into view. Those that do so together are asked
    /// about at once.
    func loadOpenedDate(of node: SpaceNode) {
        if rowsWithoutDate.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                let nodes = self.rowsWithoutDate
                self.rowsWithoutDate = []
                self.loadOpenedDates(for: nodes)
            }
        }
        rowsWithoutDate.append(node)
    }

    private func loadOpenedDates(for nodes: [SpaceNode]) {
        let wanted = nodes.filter { openedDates[$0.id] == nil }.map { ($0, $0.path) }
        guard !wanted.isEmpty, let root else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let dates = wanted.map { ($0.0.id, LastOpened.date(of: $0.1)) }
            DispatchQueue.main.async {
                guard self.root === root else { return }
                self.openedDates.merge(dates) { $1 }
            }
        }
    }

    func toggleSort(_ sort: Sort) {
        if self.sort == sort {
            isAscending.toggle()
        } else {
            self.sort = sort
            // Oldest first is what someone looking for old files wants.
            isAscending = sort != .size
        }
        // The first 300 are enough to show, but not to sort by.
        if sort == .opened, let folder { loadOpenedDates(for: folder.children) }
    }

    /// Kept until something changes them, as sorting a folder of thousands
    /// on every click would make the list lag.
    func rows(of folder: SpaceNode) -> [SpaceRow] {
        if let cachedRows, cachedRows.folder == folder.id, cachedRows.revision == revision,
           cachedRows.sort == sort, cachedRows.isAscending == isAscending {
            return cachedRows.rows
        }
        let rows = sortedChildren(of: folder).map {
            SpaceRow(node: $0, changed: $0.modified ?? .distantPast, opened: lastOpened($0) ?? .distantPast)
        }
        cachedRows = (folder.id, revision, sort, isAscending, rows)
        return rows
    }

    func sortedChildren(of folder: SpaceNode) -> [SpaceNode] {
        let children = folder.children
        switch sort {
        case .size:
            return isAscending ? children.reversed() : children
        case .name:
            let order: ComparisonResult = isAscending ? .orderedAscending : .orderedDescending
            return children.map { ($0, $0.name as NSString) }
                .sorted { $0.1.localizedStandardCompare($1.1 as String) == order }
                .map(\.0)
        case .changed:
            return sorted(children, by: \.modified)
        case .opened:
            return sorted(children, by: lastOpened)
        }
    }

    /// Items without a date come last either way.
    private func sorted(_ nodes: [SpaceNode], by date: (SpaceNode) -> Date?) -> [SpaceNode] {
        let dated = nodes.compactMap { node in date(node).map { (node, $0) } }
            .sorted { isAscending ? $0.1 < $1.1 : $0.1 > $1.1 }
            .map(\.0)
        return dated + nodes.filter { date($0) == nil }
    }

    // MARK: Forgotten files

    var forgottenFiles: [ForgottenFile] {
        let date = age.date
        return bigFiles.filter { $0.isUntouched(since: date) }
    }

    var hasBigFiles: Bool { !bigFiles.isEmpty }

    /// The longest shorter time that has files, for when this one has none.
    var shorterAge: (age: Age, count: Int)? {
        for age in Age.allCases.reversed() where age.rawValue < self.age.rawValue {
            let date = age.date
            let count = bigFiles.filter { $0.isUntouched(since: date) }.count
            if count > 0 { return (age, count) }
        }
        return nil
    }

    private func findForgottenFiles(in root: SpaceNode) {
        isFindingForgotten = true
        let candidates = ForgottenFile.candidates(in: root)
        DispatchQueue.global(qos: .userInitiated).async {
            let files = ForgottenFile.find(candidates)
            DispatchQueue.main.async {
                guard self.root === root else { return }
                // Some may have moved to the Trash meanwhile.
                self.bigFiles = files.filter { $0.node.trail[0] === root }
                self.isFindingForgotten = false
            }
        }
    }

    func togglePicked(_ id: ObjectIdentifier) {
        if picked.contains(id) { picked.remove(id) } else { picked.insert(id) }
    }

    // MARK: Trash

    func trashRefusal(_ node: SpaceNode) -> String? {
        // The map has nothing left to show without the scanned folder.
        if node === root, node.kind == .yours { return "This is the folder you scanned." }
        return SpaceTrashRules.refusal(path: node.path, kind: node.kind)
    }

    var isBusy: Bool { isRemoving || isChecking }

    private var reviewRequest: UUID?

    /// The page was left, so a question it was still preparing isn't asked
    /// when the person comes back.
    func forgetReview() { reviewRequest = nil }

    /// Reads what is in the items as they are now, then asks to confirm.
    func reviewTrash(_ nodes: [SpaceNode]) {
        guard !isBusy, let root else { return }
        let entries = nodes.filter { trashRefusal($0) == nil }.map { (node: $0, path: $0.path) }
        guard !entries.isEmpty else { return }
        lastSummary = nil
        isChecking = true
        let request = UUID()
        reviewRequest = request
        show("Checking what will be moved…") { $0.isChecking }
        DispatchQueue.global(qos: .userInitiated).async {
            var markers: [String: Bool] = [:]
            let read = entries.map { entry -> SpaceContents? in
                guard entry.node.reviewed?.matches(entry.path) == true else { return nil }
                return SpaceContents.read(entry.path, markers: &markers)
            }
            DispatchQueue.main.async {
                self.isChecking = false
                self.activity = nil
                guard self.root === root, self.reviewRequest == request else { return }
                self.present(zip(entries, read).map { ($0.node, $0.path, $1) })
            }
        }
    }

    private func present(_ entries: [(node: SpaceNode, path: String, contents: SpaceContents?)]) {
        let policy = TrashPolicy(allowedDirectories: Array(Set(
            entries.map { URL(fileURLWithPath: $0.path).deletingLastPathComponent().path }
        )))
        let items = entries.map { entry in
            TrashReviewItem(
                path: entry.path,
                title: entry.node.finderName,
                detail: SpaceFormat.location(entry.path)
                    + (entry.node.isDirectory ? " · \(SpaceFormat.files(entry.contents?.files ?? 0))" : ""),
                size: entry.contents?.size,
                note: entry.contents.flatMap { SpaceTrashRules.note(for: $0, format: FootprintFormat.size) },
                refusal: policy.refusal(for: entry.path)
                    ?? entry.contents.flatMap { SpaceTrashRules.refusal(for: $0) }.map(TrashPolicy.Refusal.contents)
                    ?? (entry.contents == nil ? .contents(ReviewedItem.changedMessage) : nil),
                isPreselected: true,
                appPaths: (entry.contents?.applications ?? []).sorted(),
                warning: entry.contents.flatMap {
                    SpaceTrashRules.warning(
                        path: entry.path, isDirectory: entry.node.isDirectory, contents: $0, isInCloud: $0.isInCloud, isSynced: $0.isSynced
                    )
                }
            )
        }
        let isOne = items.count == 1
        let name = isOne ? "“\(items[0].title)”" : "\(items.count) items"
        let canMove = items.contains { $0.refusal == nil }
        review = TrashReview(
            title: canMove ? "Move \(name) to the Trash?" : "\(isOne ? name : "These items") can't go to the Trash",
            message: canMove
                ? "You can put \(isOne ? "it" : "them") back from the Trash in Finder. Shared files may free less space when you empty it."
                : "Nothing was moved.",
            actionTitle: "Move to Trash",
            items: items,
            appPaths: Array(Set(items.flatMap(\.appPaths))).sorted(),
            policy: policy,
            reviewed: Dictionary(entries.compactMap { entry in
                entry.node.reviewed.map { (entry.path, $0) }
            }, uniquingKeysWith: { first, _ in first })
        )
        reviewed = [:]
        for entry in entries { if let contents = entry.contents { reviewed[entry.path] = (entry.node, contents) } }
    }

    /// Says what is happening if it is still going on after a moment.
    private func show(_ text: String, while isGoingOn: @escaping (SpaceMapViewModel) -> Bool) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            if let self, isGoingOn(self) { self.activity = text }
        }
    }

    private var reviewed: [String: (node: SpaceNode, contents: SpaceContents)] = [:]

    func moveToTrash(_ paths: [String], review: TrashReview) {
        guard !isBusy else { return }
        let reviewed = reviewed
        self.reviewed = [:]
        isRemoving = true
        show("Moving to the Trash…") { $0.isRemoving }
        DispatchQueue.global(qos: .userInitiated).async {
            // Only what the review listed may move.
            var markers: [String: Bool] = [:]
            let changed = paths.filter { path in
                guard let expected = reviewed[path]?.contents else { return true }
                return SpaceContents.read(path, markers: &markers) != expected
            }
            DispatchQueue.main.async {
                self.move(paths.filter { !changed.contains($0) }, changed: changed, reviewed: reviewed, review: review)
            }
        }
    }

    private func move(
        _ paths: [String],
        changed: [String],
        reviewed: [String: (node: SpaceNode, contents: SpaceContents)],
        review: TrashReview
    ) {
        TrashAction.run(
            paths, reviewed: review.reviewed, sizes: reviewed.mapValues(\.contents.freed), policy: review.policy,
            quitting: review.appPaths(for: Set(paths)),
            users: Dictionary(review.items.map { ($0.path, $0.appPaths) }, uniquingKeysWith: { first, _ in first }),
            // Also one without a window, or a tool that isn't in an app.
            check: { paths in
                var refused: [String: String] = [:]
                for path in paths {
                    if OpenFiles.isRunning(in: path, patience: 1) {
                        refused[path] = "A program in it is running. Quit it and try again."
                    } else if let item = reviewed[path], item.node.isDirectory,
                              SpaceContents.read(path) != item.contents {
                        // An app can save a document while quitting.
                        refused[path] = ReviewedItem.changedMessage
                    }
                }
                return refused
            },
            progress: { self.moving = $0 }
        ) { summary in
            let moved = summary.moved.compactMap { reviewed[$0.path]?.node }
            for node in moved {
                if let folder = self.folder, folder.trail.contains(where: { $0 === node }), let parent = node.parent {
                    self.open(parent)
                }
                if self.selected === node { self.selected = nil }
                self.bigFiles.removeAll { $0.node.trail.contains { $0 === node } }
                node.removeFromParent()
            }
            // An emptied folder has nothing left to show.
            while let folder = self.folder, folder.size == 0, let parent = folder.parent { self.open(parent) }
            self.picked = []
            self.revision += 1
            self.lastSummary = TrashSummary(
                moved: summary.moved,
                failed: summary.failed + changed.map {
                    TrashOutcome(path: $0, trashedPath: nil, error: "It changed after you confirmed, so it was left alone. Try again to see what is in it now.")
                },
                freed: summary.freed,
                copies: summary.copies,
                isUndoable: summary.isUndoable,
                isMissingFromUndo: summary.isMissingFromUndo,
                wasCanceled: summary.wasCanceled,
                note: summary.moved.contains { (reviewed[$0.path]?.contents.shared ?? 0) > 0 }
                    ? "A copy elsewhere still uses some of this storage. Scan again to see where it counts now." : nil
            )
            self.isRemoving = false
            self.activity = nil
        }
    }
}

/// A folder that changed, with the app it belongs to.
struct GrownFolder: Identifiable {
    var id: String { change.path }
    let change: SpaceChange
    let path: String
    let owner: String?

    init(_ change: SpaceChange, root: String) {
        self.change = change
        path = (root == "/" ? "" : root) + "/" + change.path
        let home = SpaceKind.home + "/"
        owner = path.hasPrefix(home) ? FolderOwner.name(of: String(path.dropFirst(home.count)), appName: Self.appName) : nil
    }

    private static func appName(_ identifier: String) -> String? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier).map { $0.deletingPathExtension().lastPathComponent }
    }
}

/// The folders behind the difference between two scans.
struct WhatGrewView: View {
    @ObservedObject var viewModel: SpaceMapViewModel
    @State private var isForgetting = false

    var body: some View {
        if viewModel.earlier.isEmpty {
            empty(
                viewModel.isComparing ? "One moment" : "No earlier scan to compare",
                viewModel.isComparing
                    ? "Reading earlier scans."
                    : "Archify compares folders of 10 MB or more on the same disk with the same access. Try scanning here again in a few days.",
                "clock"
            )
        } else {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    Text("Folders that changed by 50 MB or more. Click one to see it on the map."
                        + (viewModel.leavesOutFolders ? " Folders only one of the scans could read are left out." : ""))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Picker("Since", selection: Binding(get: { viewModel.comparedDate ?? .distantPast }, set: viewModel.compare)) {
                    ForEach(viewModel.earlier) { Text($0.date.formatted(date: .abbreviated, time: .shortened)).tag($0.date) }
                }
                .fixedSize()
                Menu {
                    Button("Forget Earlier Scans of This Folder") { viewModel.forgetHistory() }
                    Button("Forget Earlier Scans of Every Folder…") { isForgetting = true }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("More")
                .confirmationDialog("Forget earlier scans of every folder and disk?", isPresented: $isForgetting, titleVisibility: .visible) {
                    Button("Forget", role: .destructive) { viewModel.forgetHistory(ofEverything: true) }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("What Grew then has nothing to compare with until you scan each of them again. No files are deleted. You can't undo this.")
                }
            }
            if viewModel.changes.isEmpty {
                empty(
                    viewModel.isComparing ? "One moment" : "No large changes in subfolders",
                    viewModel.isComparing ? "Comparing the two scans." : "No comparable subfolder grew or shrank by 50 MB or more.",
                    viewModel.isComparing ? "clock" : "checkmark.circle"
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(viewModel.changes) { folder in
                            row(folder)
                            Divider().padding(.leading, 48)
                        }
                    }
                }
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.05)))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .frame(maxHeight: .infinity)
            }
        }
    }

    private var title: String {
        guard !viewModel.isComparing, let total = viewModel.totalGrown else { return "What grew" }
        if total == 0 { return "Same total size as before" }
        return total >= 0
            ? "\(FootprintFormat.size(UInt64(total))) more than before"
            : "\(FootprintFormat.size(UInt64(-total))) less than before"
    }

    private func empty(_ title: String, _ message: String, _ image: String) -> some View {
        ArchifyEmptyState(title: title, message: message, systemImage: image)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func row(_ folder: GrownFolder) -> some View {
        let change = folder.change
        let node = viewModel.node(for: folder)
        return Button {
            guard let node else { return }
            viewModel.view = .map
            viewModel.choose(node)
        } label: {
            HStack(spacing: 10) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: folder.path))
                    .resizable()
                    .frame(width: 26, height: 26)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(node?.finderName ?? (folder.path as NSString).lastPathComponent)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if let owner = folder.owner {
                            Text("from \(owner)").font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Text(SpaceFormat.location(folder.path))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 8)
                Text(node == nil ? "Gone" : change.isNew ? "New, or under 10 MB before" : "\(FootprintFormat.size(change.before)) before")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Text((change.grown > 0 ? "+" : "−") + FootprintFormat.size(change.grown.magnitude))
                    .font(.subheadline.weight(.semibold))
                    .monospacedDigit()
                    .frame(width: 88, alignment: .trailing)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(folder.path)
        .contextMenu {
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: folder.path)]) }
        }
    }
}
