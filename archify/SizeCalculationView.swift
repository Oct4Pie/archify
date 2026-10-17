//
//  SizeCalculationView.swift
//  archify
//
//  Created by oct4pie on 6/20/24.
//

import SwiftUI

struct SizeCalculationView: View {
    @EnvironmentObject var sizeCalculation: SizeCalculation
    @State private var showPerformanceOptions = false

    var body: some View {
        ScrollViewReader { proxy in
            ArchifyPage {
                ArchifyPageHeader(
                    title: "Estimate Space Savings",
                    subtitle: "See exactly how much optimizing would save. Nothing is changed.",
                    systemImage: "chart.bar.xaxis"
                )

                selectionCard
                actionCard

                if sizeCalculation.isCalculating {
                    ArchifyProgressCard(
                        title: "Analyzing apps…",
                        detail: sizeCalculation.currentApp,
                        progress: sizeCalculation.progress,
                        control: sizeCalculation.control
                    )
                } else if sizeCalculation.wasStopped {
                    ArchifyNotice(
                        title: "Calculation canceled",
                        message: "Results cover only the apps measured before you canceled.",
                        kind: .info
                    )
                }

                if sizeCalculation.showCalculationResult {
                    resultsCard
                        .id("resultsSection")
                }
            }
            .onChange(of: sizeCalculation.showCalculationResult) { show in
                guard show else { return }
                withAnimation {
                    proxy.scrollTo("resultsSection", anchor: .top)
                }
            }
        }
    }

    private var selectionCard: some View {
        ArchifyCard(
            title: "Choose applications",
            subtitle: "Select one or more apps to measure. Your Mac is \(architectureName(sizeCalculation.systemArch)).",
            systemImage: "app.badge.checkmark"
        ) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Button {
                        selectApps()
                    } label: {
                        Label(
                            sizeCalculation.selectedAppPaths.isEmpty
                                ? "Choose Apps…"
                                : "Add Apps…",
                            systemImage: "plus"
                        )
                    }
                    .buttonStyle(.borderedProminent)

                    if !sizeCalculation.selectedAppPaths.isEmpty {
                        Text("\(sizeCalculation.selectedAppPaths.count) selected")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }

                if sizeCalculation.selectedAppPaths.isEmpty {
                    ArchifyEmptyState(
                        title: "No apps selected",
                        message: "Choose apps to measure what removing code for other Macs and compressing their files would save.",
                        systemImage: "app.dashed"
                    )
                } else {
                    VStack(spacing: 0) {
                        ForEach(sizeCalculation.selectedAppPaths, id: \.self) { path in
                            HStack(spacing: 10) {
                                Image(systemName: "app")
                                    .foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text((path as NSString).lastPathComponent)
                                        .font(.subheadline.weight(.medium))
                                    Text(path)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Spacer()
                                Button {
                                    removeApp(path)
                                } label: {
                                    Image(systemName: "xmark")
                                }
                                .buttonStyle(.borderless)
                                .help("Remove from this calculation")
                                .accessibilityLabel(
                                    "Remove \((path as NSString).lastPathComponent)"
                                )
                            }
                            .padding(.vertical, 9)

                            if path != sizeCalculation.selectedAppPaths.last {
                                Divider()
                            }
                        }
                    }
                }
            }
        }
    }

    private var actionCard: some View {
        ArchifyCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Estimate savings")
                            .font(.headline)
                        if sizeCalculation.selectedAppPaths.isEmpty {
                            Text("Choose at least one app.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Spacer()

                    Button {
                        sizeCalculation.calculateUnneededArchSizes()
                    } label: {
                        Label(
                            sizeCalculation.isCalculating
                                ? "Calculating…"
                                : "Calculate",
                            systemImage: "calculator"
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(
                        sizeCalculation.isCalculating
                            || sizeCalculation.selectedAppPaths.isEmpty
                    )
                }

                ArchifyDisclosure(
                    "Advanced",
                    isExpanded: $showPerformanceOptions
                ) {
                    HStack {
                        Text("Analysis threads")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Slider(
                            value: Binding(
                                get: {
                                    Double(sizeCalculation.maxConcurrentProcesses)
                                },
                                set: {
                                    sizeCalculation.maxConcurrentProcesses = Int($0)
                                }
                            ),
                            in: 1...16,
                            step: 1
                        )
                        Text("\(sizeCalculation.maxConcurrentProcesses)")
                            .font(.caption.monospacedDigit())
                            .frame(width: 24)
                    }
                    .padding(.top, 8)
                }
                .font(.subheadline)
            }
        }
    }

    private var resultsCard: some View {
        ArchifyCard(
            title: "Potential savings",
            subtitle: "Measured for this Mac. Compression is worked out in memory, the way Optimize Apps would do it.",
            systemImage: "chart.bar.fill"
        ) {
            if sizeCalculation.results.allSatisfy({ $0.thinSize + $0.compressSize == 0 }) {
                ArchifyEmptyState(
                    title: "Nothing to save",
                    message: "The selected apps have no code for other Macs and are already stored compressed, or wouldn't get smaller.",
                    systemImage: "checkmark.circle"
                )
            } else {
                HStack(spacing: 24) {
                    ArchifyMetric(title: "Code for other Macs", value: sizeCalculation.humanReadableSize(totalThin))
                    ArchifyMetric(title: "Compression", value: sizeCalculation.humanReadableSize(totalCompress))
                    ArchifyMetric(
                        title: "Total",
                        value: sizeCalculation.humanReadableSize(totalThin + totalCompress),
                        emphasis: .green
                    )
                }

                Divider()

                VStack(spacing: 0) {
                    ForEach(sizeCalculation.results, id: \.path) { app in
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text((app.path as NSString).lastPathComponent)
                                    .font(.subheadline.weight(.medium))
                                Text(app.path)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer()
                            VStack(alignment: .trailing, spacing: 2) {
                                Text(sizeCalculation.humanReadableSize(app.thinSize + app.compressSize))
                                    .font(.body.weight(.semibold))
                                    .monospacedDigit()
                                Text("\(sizeCalculation.humanReadableSize(app.thinSize)) other Macs' code · \(sizeCalculation.humanReadableSize(app.compressSize)) compressing")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 10)

                        if app.path != sizeCalculation.results.last?.path {
                            Divider()
                        }
                    }
                }
            }
        }
    }

    private var totalThin: UInt64 {
        sizeCalculation.results.reduce(0) { $0 + $1.thinSize }
    }

    private var totalCompress: UInt64 {
        sizeCalculation.results.reduce(0) { $0 + $1.compressSize }
    }

    private func architectureName(_ architecture: String) -> String {
        switch architecture {
        case "arm64", "arm64e": return "Apple Silicon"
        case "x86_64": return "Intel"
        default: return architecture
        }
    }

    private func selectApps() {
        if let urls = sizeCalculation.openPanel(
            canChooseFiles: true,
            canChooseDirectories: false,
            allowsMultipleSelection: true
        ) {
            let newPaths = urls.map(\.path)
            sizeCalculation.selectedAppPaths = Array(
                Set(sizeCalculation.selectedAppPaths + newPaths)
            ).sorted()
        }
    }

    private func removeApp(_ app: String) {
        sizeCalculation.selectedAppPaths.removeAll { $0 == app }
    }
}

struct SizeCalculationView_Previews: PreviewProvider {
    static var previews: some View {
        SizeCalculationView()
            .environmentObject(SizeCalculation())
    }
}
