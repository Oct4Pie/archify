//
//  archifyApp.swift
//  archify
//
//  Created by Oct4Pie on 6/12/24.
//

import SwiftUI

@main
struct archifyApp: App {
    @NSApplicationDelegateAdaptor(ArchifyAppDelegate.self) var appDelegate
    @StateObject var appState = AppState()
    @StateObject var languageCleaner = LanguageCleaner()
    @StateObject var batchProcessing = BatchProcessing()
    @StateObject var sizeCalculation = SizeCalculation()
    @StateObject var applications = ApplicationsViewModel()
    @StateObject var leftovers = LeftoversViewModel()
    @StateObject var spaceMap = SpaceMapViewModel()
    @StateObject var overview = OverviewModel()
    @StateObject var duplicates = DuplicatesViewModel()
    @StateObject var folders = FoldersViewModel()
    @StateObject var systemData = SystemDataViewModel()
    @StateObject var safetyCheck = SafetyCheckViewModel()
    @StateObject var updateManager = UpdateManager()

    var body: some Scene {
        WindowGroup(id: "main") {
            ContentView()
                .environmentObject(appState)
                .environmentObject(languageCleaner)
                .environmentObject(batchProcessing)
                .environmentObject(sizeCalculation)
                .environmentObject(applications)
                .environmentObject(leftovers)
                .environmentObject(spaceMap)
                .environmentObject(overview)
                .environmentObject(duplicates)
                .environmentObject(folders)
                .environmentObject(systemData)
                .environmentObject(safetyCheck)
        }
        .windowStyle(HiddenTitleBarWindowStyle())
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About Archify") {
                    NSApp.orderFrontStandardAboutPanel(options: [
                        .credits: NSAttributedString(
                            string: "Finds space on your Mac, clears what you choose, and makes apps smaller. Free and open source. The licenses of Archify and the software in it are in the Help menu.",
                            attributes: [.font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize), .foregroundColor: NSColor.labelColor]
                        )
                    ])
                    NSApp.activate(ignoringOtherApps: true)
                }
            }
            CommandGroup(after: .undoRedo) {
                Button("Show Archify Undo") { UndoViewModel.shared.isRequested = true }
                    .keyboardShortcut("z", modifiers: [.command, .option])
            }
            CommandGroup(replacing: .help) {
                Button("Archify on GitHub") {
                    URL(string: "https://github.com/Oct4Pie/archify").map { _ = NSWorkspace.shared.open($0) }
                }
                Button("Show Licenses in Finder") {
                    let files = [("LICENSE", nil), ("THIRD_PARTY_NOTICES", "md")]
                    NSWorkspace.shared.activateFileViewerSelecting(files.compactMap { Bundle.main.url(forResource: $0.0, withExtension: $0.1) })
                }
            }
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") {
                    updateManager.checkForUpdates()
                }
                .disabled(!updateManager.canCheckForUpdates)
            }
        }

        Settings {
            SettingsRootView(updateManager: updateManager)
        }
    }
}
