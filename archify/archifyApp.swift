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
        }
        .windowStyle(HiddenTitleBarWindowStyle())
        .commands {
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
