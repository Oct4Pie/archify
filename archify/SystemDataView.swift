//
//  SystemDataView.swift
//  archify
//

import AppKit
import SwiftUI

final class SystemDataViewModel: ObservableObject {
    @Published private(set) var report: SystemDataReport?
    @Published private(set) var isScanning = false

    func scan() {
        guard !isScanning else { return }
        isScanning = true
        DispatchQueue.global(qos: .userInitiated).async {
            let report = SystemDataScanner().report()
            DispatchQueue.main.async {
                self.report = report
                self.isScanning = false
            }
        }
    }
}

struct SystemDataView: View {
    @EnvironmentObject private var model: SystemDataViewModel
    @EnvironmentObject private var storage: SpaceMapViewModel
    @EnvironmentObject private var leftovers: LeftoversViewModel
    let open: (UtilityType) -> Void

    var body: some View {
        ArchifyPage {
            HStack(alignment: .top, spacing: 14) {
                ArchifyPageHeader(
                    title: "System Data",
                    subtitle: "What macOS counts as “System Data” and “macOS” in its storage settings, in plain words.",
                    tone: .amber
                )
                if model.report != nil {
                    Button { model.scan() } label: { Label("Scan Again", systemImage: "arrow.clockwise") }
                        .disabled(model.isScanning)
                }
            }
            if model.isScanning {
                ArchifyProgressCard(title: "Adding up what macOS keeps…", detail: "This only reads sizes. Nothing changes.")
            } else if let report = model.report {
                results(report)
            } else {
                ShrinkIntro(
                    tone: .amber,
                    title: "See what is behind the largest number in your storage settings",
                    points: [
                        ("list.bullet", "Every part has a name", "Startup files, memory kept on disk, app data, caches, backups, and more."),
                        ("hand.raised", "You learn what to leave alone", "Most of it belongs to macOS and shrinks by itself. Archify says so, and only points to what you can clear.")
                    ],
                    action: "Scan System Data",
                    start: model.scan
                )
            }
        }
    }

    @ViewBuilder private func results(_ report: SystemDataReport) -> some View {
        if report.isIncomplete {
            ArchifyNotice(
                title: "Some folders couldn't be read",
                message: "Full Disk Access may let Archify read more folders. Reopen Archify after you turn it on.",
                kind: .info
            )
        }
        if !report.hasVolumes {
            ArchifyNotice(
                title: "Some of macOS is missing here",
                message: "macOS didn't say how much all of its own parts use, so the total is too low.",
                kind: .info
            )
        }
        if !SystemDataScanner.isHomeOnStartupDisk {
            ArchifyNotice(
                title: "Your home folder is on another disk",
                message: "What is in your Library is listed too, but it uses space on that disk.",
                kind: .info
            )
        }
        if let purgeable = report.purgeable, purgeable > 100_000_000 {
            ArchifyNotice(
                title: "macOS can free \(FootprintFormat.size(purgeable)) by itself",
                message: "On the startup disk, it removes caches and files that are also in iCloud when space runs low. Finder already counts this as available."
                    + snapshots(report),
                kind: .info
            )
        } else if !snapshots(report).isEmpty {
            ArchifyNotice(title: "Time Machine keeps snapshots", message: snapshots(report).trimmingCharacters(in: .whitespaces), kind: .info)
        }
        ArchifyCard(
            title: (report.isIncomplete || !report.hasVolumes ? "At least " : "") + "\(FootprintFormat.size(report.parts.reduce(0) { $0 + $1.size })) in \(report.parts.count) parts",
            subtitle: "System Settings groups some of this under Applications, Developer, or Mail, so its numbers differ."
        ) {
            ArchifyRowList(data: report.parts) { row($0, largest: report.parts.first?.size ?? 1) }
        }
    }

    /// macOS doesn't say how much of the space they use.
    private func snapshots(_ report: SystemDataReport) -> String {
        guard let count = report.snapshotCount, count > 0 else { return "" }
        let snapshots = count == 1 ? "is 1 Time Machine snapshot" : "are \(count) Time Machine snapshots"
        return " There \(snapshots) on the startup disk. macOS removes each after a day, or sooner when space runs low."
    }

    private func row(_ part: SystemDataPart, largest: UInt64) -> some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text(part.title).font(.body.weight(.medium))
                    Spacer(minLength: 8)
                    Text((part.isIncomplete ? "≥ " : "") + FootprintFormat.size(part.size))
                        .font(.subheadline.weight(.semibold))
                        .monospacedDigit()
                }
                GeometryReader { geometry in
                    Capsule()
                        .fill(isYours(part) ? ArchifyTone.amber.left : Color.primary.opacity(0.28))
                        .frame(width: max(geometry.size.width * Double(part.size) / Double(max(largest, 1)), 4))
                }
                .frame(height: 5)
                .accessibilityHidden(true)
                Text(part.explanation)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            action(part)
                .frame(width: 128, alignment: .trailing)
        }
        .padding(.vertical, 10)
    }

    private func isYours(_ part: SystemDataPart) -> Bool { part.advice != .leave }

    @ViewBuilder private func action(_ part: SystemDataPart) -> some View {
        switch part.advice {
        case .leave:
            Text("Leave as is").font(.subheadline).foregroundStyle(.secondary)
        case .look(let path):
            Button("Look Inside") {
                storage.view = .map
                storage.scan(path)
                open(.storage)
            }
            .disabled(storage.isScanning || storage.isBusy)
            .accessibilityLabel("Look inside \(part.title)")
        case .cleanup:
            Button("Open Cleanup") {
                leftovers.kind = .developer
                open(.leftovers)
            }
            .accessibilityLabel("Open Cleanup for \(part.title)")
        case .caches:
            Button("Open Cleanup") {
                leftovers.kind = .caches
                open(.leftovers)
            }
            .accessibilityLabel("Open Cleanup for \(part.title)")
        case .settings(let address):
            Button("Open Settings") { URL(string: address).map { _ = NSWorkspace.shared.open($0) } }
        case .trash:
            Button("Open Trash") {
                NSWorkspace.shared.open(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash"))
            }
        }
    }
}
