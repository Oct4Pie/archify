//
//  FreeUpChoice.swift
//  archify
//

import Foundation

/// What the person leaves out of Free Up: whole parts, and single things.
struct FreeUpChoice<Part: Hashable>: Equatable {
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
    mutating func set(_ id: String, _ isOn: Bool, in part: Part, shown: @autoclosure () -> [String], all: @autoclosure () -> [String]) {
        if isOn, skipped.contains(part) {
            skipped.remove(part)
            left[part] = Set(all()).subtracting([id])
        } else if isOn {
            left[part]?.remove(id)
        } else {
            left[part, default: []].insert(id)
            // Remember explicit exclusions even when the last row goes off.
            // Another part may also contain these paths.
            if !shown().contains(where: { includes($0, in: part) }) { skipped.insert(part) }
        }
    }
}

/// Whether the path, or a folder it is in, meets the test. It runs for every
/// file of thousands of duplicates each time the person picks something, so
/// it cuts the path itself rather than asking Foundation for each folder.
func pathOrFolder(of path: String, meets test: (String) -> Bool) -> Bool {
    var path = path
    path.makeContiguousUTF8()
    guard path.utf8.count > 1 else { return false }
    if test(path) { return true }
    var end = path.utf8.endIndex
    while let slash = path.utf8[..<end].lastIndex(of: UInt8(ascii: "/")), slash > path.utf8.startIndex {
        if test(String(path[..<slash])) { return true }
        end = slash
    }
    return false
}

/// Files and folders that stay where they are.
struct KeptPaths {
    private let paths: Set<String>
    /// The folders they are in. Moving one of those would move them too.
    private let parents: Set<String>

    init(_ paths: [String]) {
        self.paths = Set(paths)
        var parents: Set<String> = []
        for path in paths {
            _ = pathOrFolder(of: path) { folder in
                if folder != path { parents.insert(folder) }
                return false
            }
        }
        self.parents = parents
    }

    /// Whether changing the path would change one of these.
    func touches(_ path: String) -> Bool {
        guard !paths.isEmpty else { return false }
        return parents.contains(path) || pathOrFolder(of: path, meets: paths.contains)
    }
}
