//
//  SpaceSaved.swift
//  archify
//

import Foundation

/// A running total of the space Archify has freed on this Mac. Only what
/// Archify removes itself counts as saved; items moved to the Trash are
/// kept apart, because they use space until the Trash is emptied. Stored
/// only on this Mac, in Archify's preferences.
final class SpaceSaved: ObservableObject {
    enum Kind: String, CaseIterable {
        /// Code for other Macs removed by Optimize Apps.
        case optimizedApps
        /// Language folders removed by Languages.
        case languages
        /// Space freed by compressing apps.
        case compressedApps
        /// Identical files that now share their storage.
        case mergedDuplicates
        /// Files compressed by Compress Folders.
        case compressedFolders
        /// Apps, leftovers, and installers moved to the Trash.
        case movedToTrash
    }

    static let shared = SpaceSaved()

    private static let totalsKey = "SpaceSaved"
    private static let sinceKey = "SpaceSavedSince"
    private static let resetKey = "SpaceSavedReset"

    @Published private(set) var totals: [Kind: UInt64] = [:]
    /// When counting started, or nil before anything was counted.
    @Published private(set) var since: Date?

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        load()
    }

    /// Space freed by Archify itself, not counting the Trash.
    var saved: UInt64 {
        [Kind.optimizedApps, .languages, .compressedApps, .mergedDuplicates, .compressedFolders].reduce(0) { sum, kind in
            let (next, overflow) = sum.addingReportingOverflow(total(kind))
            return overflow ? .max : next
        }
    }

    func total(_ kind: Kind) -> UInt64 {
        totals[kind] ?? 0
    }

    func record(_ bytes: UInt64, as kind: Kind) {
        guard bytes > 0 else { return }
        var stored = storedTotals()
        let (sum, overflow) = (stored[kind.rawValue] ?? 0).addingReportingOverflow(bytes)
        stored[kind.rawValue] = overflow ? .max : sum
        // Property lists can't hold UInt64, so totals are stored as strings.
        defaults.set(stored.mapValues(String.init), forKey: Self.totalsKey)
        if defaults.object(forKey: Self.sinceKey) == nil {
            defaults.set(Date(), forKey: Self.sinceKey)
        }
        load()
    }

    /// Takes back what an undo of a change made on `date` used again. What
    /// was changed before a reset isn't in the totals anymore.
    func takeBack(_ bytes: UInt64, from kind: Kind, changedOn date: Date) {
        if let reset = defaults.object(forKey: Self.resetKey) as? Date, date < reset { return }
        var stored = storedTotals()
        guard bytes > 0, let total = stored[kind.rawValue] else { return }
        stored[kind.rawValue] = total - min(bytes, total)
        defaults.set(stored.mapValues(String.init), forKey: Self.totalsKey)
        load()
    }

    func reset() {
        defaults.removeObject(forKey: Self.totalsKey)
        defaults.removeObject(forKey: Self.sinceKey)
        defaults.set(Date(), forKey: Self.resetKey)
        load()
    }

    private func storedTotals() -> [String: UInt64] {
        let stored = defaults.dictionary(forKey: Self.totalsKey) as? [String: String] ?? [:]
        return stored.compactMapValues(UInt64.init)
    }

    private func load() {
        var totals: [Kind: UInt64] = [:]
        for (key, value) in storedTotals() {
            if let kind = Kind(rawValue: key) { totals[kind] = value }
        }
        self.totals = totals
        since = defaults.object(forKey: Self.sinceKey) as? Date
    }
}
