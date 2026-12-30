//
//  AppProcessingView.swift
//  archify
//
//  Created by oct4pie on 6/20/24.
//

import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct AppProcessingView: View {
    @EnvironmentObject var appState: AppState

    @State private var showAlert = false
    @State private var alertMessage = ""
    @State private var showAdvanced = false
    @State private var showActivity = false
    /// The item the Replace dialog is about, and what it was when it opened.
    @State private var replacing: (url: URL, item: ReviewedItem)?

    private enum SigningMode: String, CaseIterable, Identifiable {
        case preserve = "Preserve signature"
        case adHoc = "Re-sign locally"
        case ldid = "Use LDID"

        var id: String { rawValue }
    }

    var body: some View {
        ArchifyPage {
            ArchifyPageHeader(
                title: "Optimize a Copy",
                subtitle: "Create a smaller copy. The original stays untouched.",
                tone: UtilityType.appProcessor.tone
            )

            Group {
                sourceCard
                architectureCard
                advancedCard
            }
            .disabled(appState.isProcessing)
            actionCard

            if appState.isProcessing {
                ArchifyProgressCard(
                    title: "Optimizing app…",
                    detail: "The copy appears in its folder once it is finished and checked. The original isn't changed.",
                    progress: nil
                )
            }

            if let failure = appState.failure {
                ArchifyNotice(title: "The copy couldn't be finished", message: failure, kind: .warning)
            }

            if let result = appState.result {
                resultsCard(result)
            }

            if !appState.logMessages.isEmpty {
                ArchifyCard(
                    title: "Activity",
                    subtitle: "Technical details from the current run.",
                    systemImage: "text.alignleft"
                ) {
                    ArchifyDisclosure(
                        "Show technical details",
                        isExpanded: $showActivity
                    ) {
                        ArchifyLogView(text: appState.logMessages)
                            .padding(.top, 8)
                    }
                }
            }
        }
        .onChange(of: appState.inputDir) { _ in appState.clearResult() }
        .onChange(of: appState.outputDir) { _ in appState.clearResult() }
        .onChange(of: appState.outputName) { _ in appState.clearResult() }
        .alert("Can't Start Processing", isPresented: $showAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(alertMessage)
        }
        .onAppear {
            if appState.selectedArch.isEmpty {
                appState.selectedArch = ProcessInfo.processInfo.machineArchitecture
            }
        }
    }

    private var sourceCard: some View {
        ArchifyCard(
            title: "1. Choose app & destination",
            systemImage: "doc.on.doc"
        ) {
            VStack(spacing: 14) {
                ArchifyPathSelector(
                    title: "Application",
                    help: "Choose the .app you want to optimize.",
                    systemImage: "app",
                    path: $appState.inputDir
                ) {
                    if let url = openPanel(
                        canChooseFiles: true,
                        canChooseDirectories: false
                    ) {
                        appState.inputDir = url.path
                        appState.outputName = nil
                        appState.lastCopyPath = nil
                        appState.replaces = nil
                    }
                }

                Divider()

                ArchifyPathSelector(
                    title: "Save optimized copy to",
                    help: "Choose a folder for the new copy.",
                    systemImage: "folder",
                    path: $appState.outputDir
                ) {
                    if let url = openPanel(
                        canChooseFiles: false,
                        canChooseDirectories: true
                    ) {
                        appState.outputDir = url.path
                        appState.outputName = nil
                        appState.lastCopyPath = nil
                        appState.replaces = nil
                    }
                }

                if destinationConflict, destinationIsLatestCopy {
                    savedCopyNotice
                } else if destinationConflict {
                    destinationConflictNotice
                } else if appState.replaces != nil {
                    ArchifyNotice(
                        title: "The new copy will replace “\(destinationURL?.lastPathComponent ?? "")”",
                        message: "The old app moves to the Trash just before Archify saves the new one. If saving fails, check the Trash for the old app.",
                        kind: .info
                    )
                } else if let outputName = appState.outputName {
                    ArchifyNotice(
                        title: "The copy will be saved as “\(outputName)”",
                        message: "The existing app with the same name is kept.",
                        kind: .info
                    )
                }
            }
        }
    }

    private var architectureCard: some View {
        ArchifyCard(
            title: "2. Target Mac",
            systemImage: "cpu"
        ) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(architectureDisplayName(appState.selectedArch))
                        .font(.headline)
                    Text(targetsThisMac ? "Recommended for this Mac" : "For a different Mac")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Menu("Change…") {
                    Button("Apple Silicon") {
                        appState.selectedArch = "arm64"
                    }
                    Button("Intel") {
                        appState.selectedArch = "x86_64"
                    }
                }
            }

            if !targetsThisMac {
                ArchifyNotice(
                    title: "Different from this Mac",
                    message: "The optimized copy may not run here.",
                    kind: .warning
                )
            }

            Divider()

            ArchifyOptionToggle(
                title: "Compress app files",
                info: "Stores the copy's files compressed, the same way macOS stores its own apps. "
                    + "macOS reads them the same way. "
                    + "If you move the copy to another drive, zip it, or back it up, it's full size there.",
                isOn: $appState.compressCopy
            )
            .disabled(appState.isProcessing)

            ArchifySpeedControl()
        }
    }

    private var advancedCard: some View {
        ArchifyCard(
            title: "Advanced",
            subtitle: "Leave these off unless an app needs special handling.",
            systemImage: "slider.horizontal.3"
        ) {
            ArchifyDisclosure(isExpanded: $showAdvanced) {
                VStack(alignment: .leading, spacing: 16) {
                    if appState.selectedArch != "x86_64" {
                        Toggle("Use arm64e target", isOn: arm64eBinding)
                            .help("Use only when the app contains an arm64e slice.")

                        Divider()
                    }

                    signingControls

                    Divider()

                    Toggle(
                        "Open the copied app once before optimizing",
                        isOn: $appState.launchSign
                    )
                    .help("Runs the copied app once for normal first-launch setup.")
                }
                .padding(.top, 12)
            } label: {
                HStack {
                    Text(showAdvanced ? "Hide" : "Show")
                    Spacer()
                    if advancedOptionCount > 0 {
                        ArchifyStatusPill(
                            text: "\(advancedOptionCount) enabled",
                            systemImage: "checkmark",
                            color: .accentColor
                        )
                    }
                }
            }
        }
    }

    private var signingControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Signature handling")
                .font(.subheadline.weight(.semibold))

            Picker("Signature handling", selection: signingModeBinding) {
                ForEach(SigningMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.menu)
            .frame(maxWidth: 380, alignment: .leading)

            if signingModeBinding.wrappedValue != .preserve {
                Text(signingModeDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if signingModeBinding.wrappedValue == .ldid {
                ArchifyPathSelector(
                    title: "External LDID executable",
                    help: "Choose a compatible LDID executable.",
                    systemImage: "terminal",
                    path: $appState.ldidPath
                ) {
                    if let url = openExecutablePanel() {
                        appState.ldidPath = url.path
                    }
                }

                Toggle("Keep each program's entitlements", isOn: $appState.entitlements)
                    .padding(.leading, 2)
                    .help("Entitlements that need the developer's signature are left out.")
            } else if signingModeBinding.wrappedValue == .adHoc {
                Toggle("Keep each program's entitlements", isOn: $appState.entitlements)
                    .padding(.leading, 2)
                    .help("Entitlements that need the developer's signature are left out.")
            }
        }
    }

    private var actionCard: some View {
        ArchifyCard {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Ready to create the optimized copy?")
                        .font(.headline)
                    Text(actionHint)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    startProcessing()
                } label: {
                    Label(
                        appState.isProcessing ? "Processing…" : "Optimize Copy",
                        systemImage: "arrow.triangle.2.circlepath"
                    )
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!canProcess)
            }
        }
    }

    private func resultsCard(_ result: CopyResult) -> some View {
        ArchifyCard(
            title: "The copy is ready",
            subtitle: "It uses its own space, so you save space once you no longer need the original.",
            systemImage: "checkmark.circle"
        ) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 24) {
                    ArchifyMetric(title: "Original", value: result.before.humanReadableSize())
                    ArchifyMetric(title: "Copy", value: result.after.humanReadableSize())
                    let saved = StorageUtilities.savedSpace(originalSize: result.before, newSize: result.after)
                    let percent = StorageUtilities.savedPercentage(originalSize: result.before, newSize: result.after)
                    ArchifyMetric(
                        title: "Smaller by",
                        value: "\(saved.humanReadableSize()) · \(String(format: "%.1f%%", percent))",
                        emphasis: .green
                    )
                }
                ForEach(result.notes, id: \.self) { note in
                    Label(note, systemImage: "exclamationmark.circle")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var signingModeBinding: Binding<SigningMode> {
        Binding(
            get: {
                if appState.useLDID { return .ldid }
                if appState.useCodesign { return .adHoc }
                return .preserve
            },
            set: { mode in
                appState.useLDID = mode == .ldid
                appState.useCodesign = mode == .adHoc
                if mode == .preserve {
                    appState.entitlements = false
                }
            }
        )
    }

    private var signingModeDescription: String {
        switch signingModeBinding.wrappedValue {
        case .preserve:
            return ""
        case .adHoc:
            return "Signs the copy on this Mac. Features that need the developer's own signature, such as iCloud, may stop working in it."
        case .ldid:
            return "Uses an LDID program you have. Archify can't check the result."
        }
    }

    private var targetsThisMac: Bool {
        let host = ProcessInfo.processInfo.machineArchitecture
        if host == "arm64" || host == "arm64e" {
            return appState.selectedArch == "arm64"
                || appState.selectedArch == "arm64e"
        }
        return appState.selectedArch == host
    }

    private var arm64eBinding: Binding<Bool> {
        Binding(
            get: { appState.selectedArch == "arm64e" },
            set: { enabled in
                appState.selectedArch = enabled ? "arm64e" : "arm64"
            }
        )
    }

    private func architectureDisplayName(_ architecture: String) -> String {
        switch architecture {
        case "arm64": return "Apple Silicon"
        case "arm64e": return "Apple Silicon (arm64e)"
        case "x86_64": return "Intel"
        default: return architecture
        }
    }

    private var advancedOptionCount: Int {
        var count = 0
        if appState.selectedArch == "arm64e" { count += 1 }
        if appState.useLDID || appState.useCodesign { count += 1 }
        if appState.launchSign { count += 1 }
        return count
    }

    private var canProcess: Bool {
        !appState.inputDir.isEmpty
            && !appState.outputDir.isEmpty
            && !appState.selectedArch.isEmpty
            && !destinationConflict
            && !appState.isProcessing
    }

    private var actionHint: String {
        if appState.inputDir.isEmpty {
            return "Choose an app to continue."
        }
        if appState.outputDir.isEmpty {
            return "Choose where the optimized copy should be saved."
        }
        if destinationConflict, destinationIsLatestCopy, !appState.isProcessing {
            return "Done. Choose Keep Both to make another copy."
        }
        if destinationConflict, !destinationIsLatestCopy {
            return destinationHoldsOriginal ? "Choose Keep Both or another folder." : "Choose Keep Both or Replace above."
        }
        if appState.isProcessing {
            return "Archify is processing the copied app."
        }
        return "Your original app stays untouched."
    }

    /// Where the copy will be saved, or nil until both paths are chosen.
    private var destinationURL: URL? {
        guard !appState.inputDir.isEmpty, !appState.outputDir.isEmpty else {
            return nil
        }
        return URL(fileURLWithPath: appState.outputDir, isDirectory: true)
            .appendingPathComponent(
                appState.outputName
                    ?? URL(fileURLWithPath: appState.inputDir).lastPathComponent,
                isDirectory: true
            )
    }

    private var destinationConflict: Bool {
        guard let destinationURL else { return false }
        if let replaces = appState.replaces, replaces.matches(destinationURL.path) { return false }
        return FileManager.default.fileExists(atPath: destinationURL.path)
    }

    /// The app being copied is the item at the destination or is inside it.
    private var destinationHoldsOriginal: Bool {
        guard let destinationURL else { return false }
        return ApplicationCopier.contains(destinationURL.path, appState.inputDir)
    }

    /// The existing item at the destination is the app being copied, for
    /// example when saving to the app's own folder. It must never be
    /// replaced.
    private var destinationIsOriginal: Bool {
        guard let destinationURL else { return false }
        return canonicalPath(destinationURL.path) == canonicalPath(appState.inputDir)
    }

    /// The item at the destination is the copy the latest run just made.
    private var destinationIsLatestCopy: Bool {
        guard let destinationURL, let lastCopy = appState.lastCopyPath else {
            return false
        }
        return canonicalPath(destinationURL.path) == canonicalPath(lastCopy)
    }

    private var savedCopyNotice: some View {
        VStack(alignment: .leading, spacing: 10) {
            ArchifyNotice(
                title: "Optimized copy saved as “\(destinationURL?.lastPathComponent ?? "")”",
                message: "Your original app is unchanged. To make another copy here, choose Keep Both.",
                kind: .success
            )
            HStack(spacing: 8) {
                Button("Show in Finder") {
                    if let destinationURL {
                        NSWorkspace.shared.activateFileViewerSelecting([destinationURL])
                    }
                }
                .buttonStyle(.bordered)

                Button("Keep Both") {
                    appState.outputName = nextAvailableName()
                }
                .buttonStyle(.bordered)
                .disabled(appState.isProcessing)

                Spacer()
            }
        }
    }

    private var destinationConflictNotice: some View {
        VStack(alignment: .leading, spacing: 10) {
            ArchifyNotice(
                title: destinationIsOriginal
                    ? "This folder already contains the original app"
                    : "“\(destinationURL?.lastPathComponent ?? "")” already exists here",
                message: destinationHoldsOriginal
                    ? "Keep both to save the optimized copy under a new name, or choose another folder."
                    : "Keep both to save under a new name, or replace it. It moves to the Trash once the new copy is finished.",
                kind: .warning
            )
            HStack(spacing: 8) {
                Button("Keep Both") {
                    appState.outputName = nextAvailableName()
                }
                .buttonStyle(.borderedProminent)

                if !destinationHoldsOriginal {
                    Button("Replace…") {
                        replacing = destinationURL.flatMap { url in ReviewedItem(path: url.path).map { (url, $0) } }
                    }
                    .buttonStyle(.bordered)
                }

                Button("Show in Finder") {
                    if let destinationURL {
                        NSWorkspace.shared.activateFileViewerSelecting([destinationURL])
                    }
                }
                .buttonStyle(.bordered)

                Spacer()
            }
        }
        .confirmationDialog(
            "Replace “\(replacing?.url.lastPathComponent ?? "")”?",
            isPresented: Binding(get: { replacing != nil }, set: { if !$0 { replacing = nil } }),
            titleVisibility: .visible
        ) {
            // Both as they were when the dialog opened. If either is
            // different by now, the notice comes back to ask again.
            Button("Replace", role: .destructive) { [replacing] in
                guard let replacing, replacing.url == destinationURL, replacing.item.matches(replacing.url.path) else { return }
                appState.replaces = replacing.item
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Nothing moves yet. When you optimize the copy and it is finished, the app at \(appState.outputDir) goes to the Trash. To get it back, move or rename the new copy, then use the Undo page before you empty the Trash.")
        }
    }

    /// "Example 2.app", "Example 3.app", … — the first name not taken.
    private func nextAvailableName() -> String {
        let base = URL(fileURLWithPath: appState.inputDir)
            .deletingPathExtension()
            .lastPathComponent
        let folder = URL(fileURLWithPath: appState.outputDir, isDirectory: true)
        for number in 2...999 {
            let candidate = "\(base) \(number).app"
            if !FileManager.default.fileExists(
                atPath: folder.appendingPathComponent(candidate).path
            ) {
                return candidate
            }
        }
        return "\(base) \(UUID().uuidString.prefix(8)).app"
    }

    private func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardized.resolvingSymlinksInPath().path
    }

    private func startProcessing() {
        guard canProcess else { return }

        if appState.useLDID {
            guard let ldidPath = appState.findLdid() else {
                alertMessage =
                    "Archify could not find a compatible LDID executable. "
                    + "Choose one in Advanced options, use ad hoc codesign, "
                    + "or preserve the existing signature."
                showAlert = true
                return
            }
            appState.ldidPath = ldidPath
        }

        if appState.replaces != nil, let destinationURL, RunningApplications.isRunning(destinationURL.path) {
            alertMessage = "“\(destinationURL.lastPathComponent)” is open. Quit it before you replace it."
            showAlert = true
            return
        }
        appState.lastCopyPath = nil
        appState.processApp()
    }

    private func openPanel(
        canChooseFiles: Bool,
        canChooseDirectories: Bool
    ) -> URL? {
        let dialog = NSOpenPanel()
        dialog.title = canChooseFiles ? "Choose an Application" : "Choose a Destination Folder"
        dialog.canChooseDirectories = canChooseDirectories
        dialog.canChooseFiles = canChooseFiles
        dialog.allowsMultipleSelection = false
        if canChooseFiles && !canChooseDirectories {
            dialog.allowedContentTypes = [.application]
        }

        return dialog.runModal() == .OK ? dialog.url : nil
    }

    private func openExecutablePanel() -> URL? {
        let dialog = NSOpenPanel()
        dialog.title = "Choose an LDID Executable"
        dialog.canChooseDirectories = false
        dialog.canChooseFiles = true
        dialog.allowsMultipleSelection = false
        dialog.treatsFilePackagesAsDirectories = false

        return dialog.runModal() == .OK ? dialog.url : nil
    }
}

struct AppProcessingView_Previews: PreviewProvider {
    static var previews: some View {
        AppProcessingView()
            .environmentObject(AppState())
    }
}
