import AppKit
import SwiftUI

enum UtilityType: String, CaseIterable {
    case appProcessor = "Optimize a Copy"
    case sizeCalculation = "Space Savings"
    case langCleaner = "Languages"
    case batchProcessor = "Optimize Apps"
    case applications = "Applications"
    case leftovers = "Cleanup"
    case storage = "Storage"

    var icon: String {
        switch self {
        case .appProcessor: return "doc.on.doc"
        case .sizeCalculation: return "ruler"
        case .langCleaner: return "globe"
        case .batchProcessor: return "square.stack.3d.up"
        case .applications: return "square.grid.2x2"
        case .leftovers: return "trash"
        case .storage: return "chart.pie"
        }
    }

    var summary: String {
        switch self {
        case .appProcessor:
            return "Create a smaller copy of one app"
        case .sizeCalculation:
            return "See exactly how much optimizing would save"
        case .langCleaner:
            return "Remove unused localization files"
        case .batchProcessor:
            return "Make installed apps smaller in place"
        case .applications:
            return "See everything each app stores on your Mac"
        case .leftovers:
            return "Remove leftovers, old installers, and developer caches"
        case .storage:
            return "See what fills your disk and find files you forgot about"
        }
    }

    static let optimizeTools: [UtilityType] = [
        .batchProcessor,
        .appProcessor
    ]

    static let manageTools: [UtilityType] = [
        .storage,
        .applications,
        .leftovers
    ]

    static let utilityTools: [UtilityType] = [
        .sizeCalculation,
        .langCleaner
    ]
}

struct ContentView: View {
    @EnvironmentObject var appState: AppState
    @EnvironmentObject var batchProcessing: BatchProcessing
    @ObservedObject private var helperAccess = HelperAccess.shared
    @State private var selectedUtility: UtilityType? = .batchProcessor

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
                sidebarSection("Optimize", UtilityType.optimizeTools)
                sidebarSection("Manage", UtilityType.manageTools)
                sidebarSection("Tools", UtilityType.utilityTools)
            }
            .listStyle(.sidebar)

            Divider()

            SpaceSavedFooter()
        }
        .frame(minWidth: 205, idealWidth: 220, maxWidth: 250)
    }

    /// Clicking below the last row clears a list's selection. The page
    /// that is open stays open.
    private var sidebarSelection: Binding<UtilityType?> {
        Binding(
            get: { selectedUtility },
            set: { if let utility = $0 { selectedUtility = utility } }
        )
    }

    private func sidebarSection(_ title: String, _ utilities: [UtilityType]) -> some View {
        Section(title) {
            ForEach(utilities, id: \.self) { utility in
                // Not a Label: macOS makes the open row's label bold, and
                // leaves the first one bold after another row is opened.
                HStack(spacing: 8) {
                    Image(systemName: utility.icon)
                        .foregroundStyle(.tint)
                        .frame(width: 20)
                        .accessibilityHidden(true)
                    Text(utility.rawValue)
                        .font(.body.weight(.regular))
                }
                .help(utility.summary)
            }
        }
    }

    private var mainContent: some View {
        Group {
            if let selectedUtility {
                destinationView(for: selectedUtility)
                    .id(selectedUtility)
            } else {
                welcomeView
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .safeAreaInset(edge: .top, spacing: 0) {
            if selectedUtility != .batchProcessor {
                UpdatedAppsBanner {
                    selectedUtility = .batchProcessor
                    batchProcessing.startCalculatingSizes()
                }
            }
        }
        .onAppear { UpdatedAppsCheck.shared.runOnce() }
        .onReceive(FinderService.shared.$pendingApps) { _ in takeFinderApps() }
        .onReceive(UpdatedAppsCheck.shared.$paths) { _ in optimizeUpdatedAppsIfWanted() }
        .onChange(of: batchProcessing.isScanning) { isScanning in
            // A scan lists the updated apps in Optimize Apps.
            if isScanning { UpdatedAppsCheck.shared.dismiss() }
            whenOptimizeAppsIsFree()
        }
        .onChange(of: batchProcessing.isProcessing) { _ in whenOptimizeAppsIsFree() }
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

    private var welcomeView: some View {
        ArchifyPage {
            ArchifyPageHeader(
                title: "Welcome to Archify",
                subtitle: "Choose a tool from the sidebar to inspect or optimize your macOS applications.",
                systemImage: "shippingbox"
            )

            ArchifyNotice(
                title: "Built around safe defaults",
                message: "Archify previews what it can save, preserves signatures when possible, and uses Archify Helper only for protected changes inside /Applications.",
                kind: .info
            )
        }
    }

    @ViewBuilder
    private func destinationView(for utility: UtilityType) -> some View {
        switch utility {
        case .appProcessor:
            AppProcessingView()
        case .sizeCalculation:
            SizeCalculationView()
        case .langCleaner:
            LanguageCleanerView()
        case .batchProcessor:
            BatchProcessingView()
        case .applications:
            ApplicationsView()
        case .leftovers:
            LeftoversView()
        case .storage:
            SpaceMapView()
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
    }
}
