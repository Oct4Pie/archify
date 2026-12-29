//
//  SafetyCheckView.swift
//  archify
//

import AppKit
import SwiftUI

final class SafetyCheckViewModel: ObservableObject {
    @Published private(set) var items: [SafetyItem] = []
    @Published private(set) var protections: [MacProtection] = []
    @Published private(set) var checked: Date?
    @Published private(set) var isChecking = false
    @Published private(set) var isRemoving = false
    @Published private(set) var lastSummary: TrashSummary?
    @Published var review: TrashReview?

    func items(_ level: SafetyItem.Level) -> [SafetyItem] { items.filter { $0.level == level } }

    func check() {
        guard !isChecking, !isRemoving else { return }
        isChecking = true
        lastSummary = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let items = SafetyScanner().items()
            let protections = MacProtection.all()
            DispatchQueue.main.async {
                self.items = items
                self.protections = protections
                self.checked = Date()
                self.isChecking = false
            }
        }
    }

    /// Only the file that starts it moves. The program stays, so putting
    /// the file back undoes it.
    func reviewTrash(_ item: SafetyItem) {
        guard let file = item.file else { return }
        let policy = TrashPolicy(allowedDirectories: SafetyScanner.jobFolders(home: SpaceKind.home).map(\.path))
        let row = TrashReviewItem.make(
            path: file, title: (file as NSString).lastPathComponent, detail: SpaceFormat.location(file),
            size: FileStorage(path: file)?.allocated, note: item.reason, policy: policy, isPreselected: true
        )
        review = TrashReview(
            title: "Stop “\(item.name)” from starting by itself?",
            message: item.isLeftover
                ? "The app it belongs to is gone. The file goes to the Trash, and you can put it back from there."
                : "The file that starts it goes to the Trash. The app itself stays, and may stop updating or working in the background. You can put the file back from the Trash.",
            actionTitle: "Move to Trash",
            items: [row],
            appPaths: [],
            policy: policy
        )
    }

    func moveToTrash(_ paths: [String], policy: TrashPolicy) {
        guard !isRemoving, !paths.isEmpty else { return }
        isRemoving = true
        TrashAction.run(paths, sizes: [:], policy: policy, quitting: []) { summary in
            let moved = Set(summary.moved.map(\.path))
            self.items.removeAll { $0.file.map(moved.contains) == true }
            self.lastSummary = summary
            self.isRemoving = false
        }
    }

    func dismissSummary() { lastSummary = nil }
}

struct SafetyCheckView: View {
    @EnvironmentObject private var model: SafetyCheckViewModel
    @State private var showsFine = false

    var body: some View {
        ArchifyPage {
            HStack(alignment: .top, spacing: 14) {
                ArchifyPageHeader(
                    title: "Safety Check",
                    subtitle: "See what starts by itself or is running now, and who made it.",
                    tone: UtilityType.safetyCheck.tone
                )
                if model.checked != nil {
                    Button { model.check() } label: { Label("Check Again", systemImage: "arrow.clockwise") }
                        .disabled(model.isChecking || model.isRemoving)
                }
            }
            if let summary = model.lastSummary {
                ArchifyNotice(
                    title: summary.moved.isEmpty ? summary.title : "It won't start by itself anymore",
                    message: summary.moved.isEmpty ? summary.message : "If it is running now, it stops when you restart your Mac. " + summary.message,
                    kind: summary.failed.isEmpty ? .success : .warning,
                    onDismiss: model.dismissSummary,
                    canUndo: !summary.moved.isEmpty
                )
            }
            if model.isChecking {
                ArchifyProgressCard(title: "Checking who made what is running…", detail: "Nothing changes.")
            } else if model.checked == nil {
                intro
            } else {
                results
            }
        }
        .sheet(item: $model.review) { review in
            TrashReviewSheet(review: review) { model.moveToTrash($0, policy: review.policy) }
        }
    }

    private var intro: some View {
        ShrinkIntro(
            tone: .blue,
            title: "Unwanted software has to start somewhere",
            points: [
                ("power", "What starts by itself", "Every item that starts when you log in or turn on your Mac, including those System Settings names only by developer."),
                ("signature", "Who made it", "Archify checks each signature and points out what is unsigned, changed, or withdrawn by Apple. For the last one, macOS asks Apple about the certificate."),
                ("info.circle", "This isn't an antivirus", "It doesn't look for known malware. macOS does that itself, and this page shows whether that is on.")
            ],
            action: "Check This Mac",
            start: model.check
        )
    }

    @ViewBuilder private var results: some View {
        let warnings = model.items(.warning), notices = model.items(.notice), fine = model.items(.fine)
        if warnings.isEmpty {
            ArchifyNotice(
                title: "Nothing stands out",
                message: "Archify checked \(model.items.count) items. This isn't an antivirus, so it can't rule out malware.",
                kind: .success
            )
        } else {
            section(
                warnings.count == 1 ? "1 item to look at" : "\(warnings.count) items to look at",
                "If you know it and trust where it came from, you can leave it.",
                warnings
            )
        }
        if !notices.isEmpty {
            section(
                notices.count == 1 ? "1 item without a known maker" : "\(notices.count) items without a known maker",
                "Mostly normal for developer tools and scripts. Check the ones you don't recognize.",
                notices
            )
        }
        ArchifyCard(title: "Protection built into macOS") {
            ArchifyRowList(data: model.protections) { protection($0) }
        }
        ArchifyCard {
            ArchifyDisclosure(isExpanded: $showsFine) {
                ArchifyRowList(data: fine) { row($0) }.padding(.top, 10)
            } label: {
                HStack {
                    Text(fine.count == 1 ? "1 item with a valid signature" : "\(fine.count) items with a valid signature").font(.headline)
                    Spacer()
                }
            }
        }
        HStack {
            Text("To turn login items off without removing anything, use System Settings.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer()
            Button("Open Login Items") {
                URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension").map { _ = NSWorkspace.shared.open($0) }
            }
        }
    }

    private func section(_ title: String, _ subtitle: String, _ items: [SafetyItem]) -> some View {
        ArchifyCard(title: title, subtitle: subtitle) {
            ArchifyRowList(data: items) { row($0) }
        }
    }

    private func icon(_ level: SafetyItem.Level) -> (name: String, color: Color, label: String) {
        switch level {
        case .warning: return ("exclamationmark.triangle.fill", .orange, "Look at this")
        case .notice: return ("questionmark.circle", .secondary, "Unknown maker")
        case .fine: return ("checkmark.circle", .green, "Valid signature")
        }
    }

    private func row(_ item: SafetyItem) -> some View {
        let icon = icon(item.level)
        return HStack(spacing: 12) {
            Image(systemName: icon.name)
                .foregroundStyle(icon.color)
                .frame(width: 20)
                .accessibilityLabel(icon.label)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name).font(.subheadline.weight(.medium)).lineLimit(1).truncationMode(.middle)
                Text(item.reason).font(.caption).fixedSize(horizontal: false, vertical: true)
                Text([item.origin.title, item.program].compactMap { $0 }.joined(separator: ": "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(item.program ?? "")
            }
            Spacer(minLength: 8)
            Menu {
                if let program = item.program, FileManager.default.fileExists(atPath: program) {
                    Button("Show Program in Finder") { show(program) }
                }
                if let file = item.file { Button("Show Startup File in Finder") { show(file) } }
                if item.file != nil {
                    Divider()
                    Button("Stop It from Starting…") { model.reviewTrash(item) }
                }
            } label: {
                Label("Actions for \(item.name)", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(model.isRemoving)
            .accessibilityLabel("Actions for \(item.name)")
        }
        .padding(.vertical, 8)
    }

    private func show(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    private func protection(_ item: MacProtection) -> some View {
        let isProblem = item.state == .off && !item.isOptional
        return HStack(spacing: 12) {
            Image(systemName: item.state == .on ? "checkmark.circle" : isProblem ? "exclamationmark.triangle.fill" : "minus.circle")
                .foregroundStyle(item.state == .on ? Color.green : isProblem ? .orange : .secondary)
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).font(.subheadline.weight(.medium))
                Text(item.explanation + (item.updated.map { " Updated \(SpaceFormat.agoInSentence($0))." } ?? ""))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Text(item.state == .on ? "On" : item.state == .off ? "Off" : "Can't tell")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if item.state == .off, let settings = item.settings {
                Button("Open Settings") { URL(string: settings).map { _ = NSWorkspace.shared.open($0) } }
                    .accessibilityLabel("Open settings for \(item.title)")
            }
        }
        .padding(.vertical, 8)
    }
}
