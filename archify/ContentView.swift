import AppKit
import SwiftUI

enum UtilityType: String, CaseIterable {
    case overview = "Overview"
    case appProcessor = "Optimize a Copy"
    case sizeCalculation = "Space Savings"
    case langCleaner = "Languages"
    case batchProcessor = "Optimize Apps"
    case applications = "Applications"
    case leftovers = "Cleanup"
    case storage = "Storage"
    case systemData = "System Data"
    case duplicates = "Merge Duplicates"
    case folders = "Compress Folders"
    case safetyCheck = "Safety Check"
    case undo = "Undo"

    var icon: String {
        switch self {
        case .overview: return "pyramid"
        case .appProcessor: return "doc.on.doc"
        case .sizeCalculation: return "ruler"
        case .langCleaner: return "globe"
        case .batchProcessor: return "square.stack.3d.up"
        case .applications: return "square.grid.2x2"
        case .leftovers: return "trash"
        case .storage: return "chart.pie"
        case .systemData: return "gearshape.2"
        case .duplicates: return "square.on.square"
        case .folders: return "arrow.down.right.and.arrow.up.left"
        case .safetyCheck: return "checkmark.shield"
        case .undo: return "arrow.uturn.backward"
        }
    }

    var summary: String {
        switch self {
        case .overview:
            return "Check for ways to free space"
        case .appProcessor:
            return "Create a smaller copy of one app"
        case .sizeCalculation:
            return "Estimate how much optimizing could save"
        case .langCleaner:
            return "Remove unused localization files"
        case .batchProcessor:
            return "Make installed apps smaller in place"
        case .applications:
            return "Uninstall or reset apps, and see the files Archify could match to them"
        case .leftovers:
            return "Remove leftovers, old installers, caches, and logs"
        case .storage:
            return "See what fills your disk, what grew, and files you forgot about"
        case .systemData:
            return "Explore files that can count as System Data"
        case .duplicates:
            return "Free the space identical files take without deleting any"
        case .folders:
            return "Make files you rarely change take less space"
        case .safetyCheck:
            return "See what starts by itself and who made it"
        case .undo:
            return "Take back what Archify moved, merged, or compressed"
        }
    }

    /// The color of what the page is about.
    var tone: ArchifyTone {
        switch self {
        case .storage, .systemData: return .amber
        case .duplicates, .folders: return .teal
        case .leftovers: return .rose
        default: return .blue
        }
    }

    static let cleanTools: [UtilityType] = [.storage, .leftovers, .systemData]

    static let shrinkTools: [UtilityType] = [.duplicates, .folders]

    static let appTools: [UtilityType] = [
        .applications,
        .batchProcessor,
        .appProcessor,
        .langCleaner
    ]
}

struct ContentView: View {
    @EnvironmentObject var appState: AppState
    @EnvironmentObject var batchProcessing: BatchProcessing
    @ObservedObject private var helperAccess = HelperAccess.shared
    @State private var selectedUtility = UtilityType.overview

    var body: some View {
        NavigationView {
            sidebar
            mainContent
        }
        .navigationViewStyle(DoubleColumnNavigationViewStyle())
        .frame(minWidth: 900, idealWidth: 1080, minHeight: 640, idealHeight: 760)
        .onAppear(perform: configureWindow)
        .sheet(item: helperAccessIssue) { issue in
            HelperAccessSheet(issue: issue, access: helperAccess)
        }
    }

    private var helperAccessIssue: Binding<HelperAccessIssue?> {
        Binding(
            get: { helperAccess.issue },
            set: { if $0 == nil { helperAccess.dismiss() } }
        )
    }

    private func configureWindow() {
        guard let window = NSApplication.shared.windows.first else { return }

        window.minSize = NSSize(width: 900, height: 640)

        // SwiftUI sizes the window after onAppear, so position it on the
        // next turn of the run loop. Archify saves the frame itself: SwiftUI
        // names its saved state after the app's view types and does not
        // reliably restore it.
        DispatchQueue.main.async {
            let defaults = UserDefaults.standard
            if let frame = defaults.string(forKey: WindowFrame.defaultsKey)
                ?? WindowFrame.legacyFrame(in: defaults) {
                window.setFrame(from: frame)
            } else {
                window.setContentSize(NSSize(width: 1080, height: 760))
                window.center()
            }
            WindowFrame.removeLegacyState(from: defaults)
            WindowFrame.track(window, in: defaults)
        }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable()
                    .frame(width: 32, height: 32)
                    .accessibilityHidden(true)
                Text("Archify")
                    .font(.headline)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .padding(.top, 16)
            .padding(.bottom, 10)

            List(selection: sidebarSelection) {
                sidebarRow(.overview)
                sidebarSection("Clean", UtilityType.cleanTools)
                sidebarSection("Shrink", UtilityType.shrinkTools)
                sidebarSection("Apps", UtilityType.appTools)
                sidebarSection("Safety", [.safetyCheck])
            }
            .listStyle(.sidebar)
            .archifyClearList()

            Divider()

            undoRow
            SpaceSavedFooter()
        }
        .frame(minWidth: 205, idealWidth: 220, maxWidth: 250)
        .background(Color.primary.opacity(0.04).background(ArchifyBackdrop()).ignoresSafeArea())
    }

    /// Clicking below the last row clears a list's selection. The page
    /// that is open stays open.
    private var sidebarSelection: Binding<UtilityType?> {
        Binding(
            // Space Savings belongs to Optimize Apps and has no row.
            get: { selectedUtility == .sizeCalculation ? .batchProcessor : selectedUtility },
            set: { if let utility = $0 { selectedUtility = utility } }
        )
    }

    private func sidebarSection(_ title: String, _ utilities: [UtilityType]) -> some View {
        Section(title) {
            ForEach(utilities, id: \.self) { sidebarRow($0) }
        }
    }

    /// Below the list, where it stays in view whatever page is open.
    private var undoRow: some View {
        let isOpen = selectedUtility == .undo
        return Button { selectedUtility = .undo } label: {
            HStack(spacing: 10) {
                Image(systemName: UtilityType.undo.icon)
                    .foregroundStyle(.tint)
                    .frame(width: 20)
                    .accessibilityHidden(true)
                Text(UtilityType.undo.rawValue)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(isOpen ? 0.12 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 6)
        .padding(.top, 8)
        .help(UtilityType.undo.summary)
        .accessibilityAddTraits(isOpen ? .isSelected : [])
    }

    private func sidebarRow(_ utility: UtilityType) -> some View {
        // Not a Label: macOS makes the open row's label bold, and leaves
        // the first one bold after another row is opened.
        HStack(spacing: 8) {
            Image(systemName: utility.icon)
                .foregroundStyle(.tint)
                .frame(width: 20)
                .accessibilityHidden(true)
            Text(utility.rawValue)
                .font(.body.weight(.regular))
        }
        .padding(.vertical, 2)
        .help(utility.summary)
        .tag(utility)
    }

    private var mainContent: some View {
        Group {
            destinationView(for: selectedUtility)
                .id(selectedUtility)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ArchifyBackdrop())
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                KeptVersionsBanner()
                if selectedUtility != .batchProcessor {
                    UpdatedAppsBanner {
                        selectedUtility = .batchProcessor
                        batchProcessing.startCalculatingSizes()
                    }
                }
            }
        }
        .onAppear { UpdatedAppsCheck.shared.runOnce() }
        .onReceive(UndoViewModel.shared.$isRequested.receive(on: DispatchQueue.main)) { isRequested in
            guard isRequested else { return }
            selectedUtility = .undo
            UndoViewModel.shared.isRequested = false
        }
        // A published value is stored only after its subscribers get it.
        .onReceive(FinderService.shared.$pendingApps.receive(on: DispatchQueue.main)) { _ in takeFinderApps() }
        .onReceive(UpdatedAppsCheck.shared.$paths.receive(on: DispatchQueue.main)) { _ in optimizeUpdatedAppsIfWanted() }
        .onChange(of: batchProcessing.isScanning) { isScanning in
            // A scan lists the updated apps in Optimize Apps.
            if isScanning { UpdatedAppsCheck.shared.dismiss() }
            whenOptimizeAppsIsFree()
        }
        .onChange(of: batchProcessing.isProcessing) { _ in whenOptimizeAppsIsFree() }
        // Quitting can end without anything starting.
        .onChange(of: batchProcessing.isQuittingApps) { _ in whenOptimizeAppsIsFree() }
    }

    /// Apps from Finder wait while Optimize Apps is busy, rather than being
    /// turned away.
    private func takeFinderApps() {
        guard !batchProcessing.isBusy,
              FinderService.shared.pendingApps != nil,
              let apps = FinderService.shared.takePendingApps()
        else { return }
        batchProcessing.addFromFinder(apps)
        selectedUtility = .batchProcessor
    }

    private func optimizeUpdatedAppsIfWanted() {
        guard !batchProcessing.isBusy,
              let paths = UpdatedAppsCheck.shared.takeForAutomaticOptimizing()
        else { return }
        UpdatedAppsCheck.shared.dismiss()
        selectedUtility = .batchProcessor
        batchProcessing.optimizeUpdatedApps(paths)
    }

    private func whenOptimizeAppsIsFree() {
        DispatchQueue.main.async {
            takeFinderApps()
            optimizeUpdatedAppsIfWanted()
        }
    }

    @ViewBuilder
    private func destinationView(for utility: UtilityType) -> some View {
        switch utility {
        case .overview:
            OverviewView { selectedUtility = $0 }
        case .appProcessor:
            AppProcessingView()
        case .sizeCalculation:
            SizeCalculationView { selectedUtility = .batchProcessor }
        case .langCleaner:
            LanguageCleanerView()
        case .batchProcessor:
            BatchProcessingView { selectedUtility = .sizeCalculation }
        case .applications:
            ApplicationsView()
        case .leftovers:
            LeftoversView()
        case .storage:
            SpaceMapView()
        case .systemData:
            SystemDataView { selectedUtility = $0 }
        case .duplicates:
            DuplicatesView()
        case .folders:
            FoldersView()
        case .safetyCheck:
            SafetyCheckView()
        case .undo:
            UndoView()
        }
    }
}

/// Saves and restores the main window's frame.
enum WindowFrame {
    static let defaultsKey = "MainWindowFrame"
    private static var observers: [NSObjectProtocol] = []

    static func track(_ window: NSWindow, in defaults: UserDefaults) {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = [
            NSWindow.didMoveNotification,
            NSWindow.didResizeNotification,
            NSWindow.willCloseNotification
        ].map { name in
            NotificationCenter.default.addObserver(
                forName: name,
                object: window,
                queue: .main
            ) { _ in
                guard !window.styleMask.contains(.fullScreen) else { return }
                defaults.set(window.frameDescriptor, forKey: defaultsKey)
            }
        }
    }

    /// Archify 1.5.1 and earlier left saving the window to SwiftUI, which
    /// named the saved state after the app's view types.
    private static func isLegacyKey(_ key: String) -> Bool {
        (key.hasPrefix("NSWindow Frame SwiftUI.WindowGroup<")
            || key.hasPrefix("NSSplitView Subview Frames SwiftUI.WindowGroup<"))
            && key.contains("archify.ContentView")
    }

    static func legacyFrame(in defaults: UserDefaults) -> String? {
        defaults.dictionaryRepresentation()
            .filter { $0.key.hasPrefix("NSWindow Frame ") && isLegacyKey($0.key) }
            .sorted { $0.key < $1.key }
            .compactMap { $0.value as? String }
            .first
    }

    static func removeLegacyState(from defaults: UserDefaults) {
        for key in defaults.dictionaryRepresentation().keys where isLegacyKey(key) {
            defaults.removeObject(forKey: key)
        }
    }
}

struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        ContentView()
            .environmentObject(AppState())
            .environmentObject(LanguageCleaner())
            .environmentObject(BatchProcessing())
            .environmentObject(SizeCalculation())
            .environmentObject(ApplicationsViewModel())
            .environmentObject(LeftoversViewModel())
            .environmentObject(SpaceMapViewModel())
            .environmentObject(OverviewModel())
            .environmentObject(DuplicatesViewModel())
            .environmentObject(FoldersViewModel())
            .environmentObject(SystemDataViewModel())
            .environmentObject(SafetyCheckViewModel())
    }
}
