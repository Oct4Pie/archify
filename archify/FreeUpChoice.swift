//
//  FreeUpChoice.swift
//  archify
//

import Foundation

/// What the person leaves out of Free Up: whole parts, and single things.
struct FreeUpChoice<Part: Hashable> {
    private(set) var skipped: Set<Part> = []
    private(set) var left: [Part: Set<String>] = [:]

    var isEverything: Bool { skipped.isEmpty && left.values.allSatisfy(\.isEmpty) }

    func includes(_ id: String, in part: Part) -> Bool {
        !skipped.contains(part) && left[part]?.contains(id) != true
    }

    mutating func set(_ part: Part, _ isOn: Bool) {
        left[part] = nil
        if isOn { skipped.remove(part) } else { skipped.insert(part) }
    }

    /// - Parameters:
    ///   - shown: What the part lists now.
    ///   - all: Everything the part could list. What another part already
    ///     moves isn't shown, and must not come back picked.
    mutating func set(_ id: String, _ isOn: Bool, in part: Part, shown: [String], all: [String]) {
        if isOn, skipped.contains(part) {
            skipped.remove(part)
            left[part] = Set(all).subtracting([id])
        } else if isOn {
            left[part]?.remove(id)
        } else {
            left[part, default: []].insert(id)
            if !shown.contains(where: { includes($0, in: part) }) { set(part, false) }
        }
    }
}

/// Files and folders that stay where they are.
struct KeptPaths {
    private let paths: Set<String>
    /// The folders they are in. Moving one of those would move them too.
    private let parents: Set<String>

    init(_ paths: [String]) {
        self.paths = Set(paths)
        parents = Set(paths.flatMap(Self.folders))
    }

    /// Whether changing the path would change one of these.
    func touches(_ path: String) -> Bool {
        paths.contains(path) || parents.contains(path) || Self.folders(path).contains(where: paths.contains)
    }

    private static func folders(_ path: String) -> [String] {
        var folders: [String] = [], path = (path as NSString).deletingLastPathComponent as NSString
        while path.length > 1 {
            folders.append(path as String)
            path = path.deletingLastPathComponent as NSString
        }
        return folders
    }
}
