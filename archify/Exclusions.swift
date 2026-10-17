//
//  Exclusions.swift
//  archify
//

import Foundation

/// Apps that Archify leaves unchanged, and leftovers it no longer lists.
/// Apps are remembered by bundle identifier, so every copy of an app is
/// excluded and moving it keeps it excluded. Stored only on this Mac, in
/// Archify's preferences.
final class Exclusions: ObservableObject {
    struct ExcludedApp: Identifiable, Equatable {
        /// Lowercased bundle identifier.
        let id: String
        let name: String
    }

    static let shared = Exclusions()

    private static let appsKey = "ExcludedApps"
    private static let leftoversKey = "IgnoredLeftovers"

    @Published private(set) var apps: [ExcludedApp] = []
    @Published private(set) var ignoredLeftovers: [String] = []

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        load()
    }

    /// Lowercased bundle identifiers of excluded apps. Scans take this on
    /// the main thread and use it in the background.
    var appIdentifiers: Set<String> {
        Set(apps.map(\.id))
    }

    var ignoredLeftoverIdentifiers: Set<String> {
        Set(ignoredLeftovers)
    }

    func isExcluded(bundleIdentifier: String?) -> Bool {
        guard let bundleIdentifier else { return false }
        return appIdentifiers.contains(bundleIdentifier.lowercased())
    }

    func exclude(bundleIdentifier: String, name: String) {
        var stored = storedApps()
        stored[bundleIdentifier.lowercased()] = name
        defaults.set(stored, forKey: Self.appsKey)
        load()
    }

    /// Excludes the app at `path`. Returns false for an app without a
    /// bundle identifier, which can't be remembered.
    @discardableResult
    func exclude(applicationAt path: String) -> Bool {
        guard let identifier = Self.bundleIdentifier(ofApplication: path) else { return false }
        let name = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        exclude(bundleIdentifier: identifier, name: name)
        return true
    }

    func include(bundleIdentifier: String) {
        var stored = storedApps()
        stored.removeValue(forKey: bundleIdentifier.lowercased())
        defaults.set(stored, forKey: Self.appsKey)
        load()
    }

    func ignoreLeftover(_ identifier: String) {
        var stored = Set(defaults.stringArray(forKey: Self.leftoversKey) ?? [])
        stored.insert(identifier.lowercased())
        defaults.set(stored.sorted(), forKey: Self.leftoversKey)
        load()
    }

    func restoreLeftover(_ identifier: String) {
        let stored = (defaults.stringArray(forKey: Self.leftoversKey) ?? [])
            .filter { $0 != identifier.lowercased() }
        defaults.set(stored, forKey: Self.leftoversKey)
        load()
    }

    /// Whether the app at `path` is among `identifiers`. Safe to call off
    /// the main thread.
    static func isExcluded(applicationAt path: String, in identifiers: Set<String>) -> Bool {
        guard !identifiers.isEmpty,
              let identifier = bundleIdentifier(ofApplication: path)
        else {
            return false
        }
        return identifiers.contains(identifier.lowercased())
    }

    static func bundleIdentifier(ofApplication path: String) -> String? {
        ApplicationBundleInfo.infoDictionary(ofApplication: path)?["CFBundleIdentifier"] as? String
    }

    private func storedApps() -> [String: String] {
        defaults.dictionary(forKey: Self.appsKey) as? [String: String] ?? [:]
    }

    private func load() {
        apps = storedApps()
            .map { ExcludedApp(id: $0.key, name: $0.value) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        ignoredLeftovers = (defaults.stringArray(forKey: Self.leftoversKey) ?? []).sorted()
    }
}
