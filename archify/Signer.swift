//
//  Signer.swift
//  archify
//
//  Created by oct4pie on 6/12/24.
//

import Foundation

/// Signs a copied app without a developer's certificate. Each program keeps
/// its own entitlements.
struct CopySigner {
    typealias Failure = CopyOptimizer.Failure

    let log: (String) -> Void
    private let codesign = "/usr/bin/codesign"

    init(log: @escaping (String) -> Void = { _ in }) {
        self.log = log
    }

    /// macOS stops a program as it starts if it claims any other entitlement
    /// without a developer's signature.
    static func worksWithoutDeveloper(_ entitlement: String) -> Bool {
        entitlement.hasPrefix("com.apple.security.") || entitlement == "com.apple.application-identifier"
    }

    /// Returns what the person should know about the result.
    func signAdHoc(_ app: String, keepsEntitlements: Bool) throws -> [String] {
        let app = TrashPolicy.realPath(app) ?? app
        var notes: [String] = []
        var programs: [String: [String: Any]] = [:]
        for path in Self.files(in: app) where MachOInspector.image(atPath: path)?.isProgram == true {
            guard let entitlements = try entitlements(of: path) else { continue }
            programs[path] = [:]
            if keepsEntitlements { programs[path] = reusable(entitlements, of: path, &notes) }
        }

        // --deep reaches all nested code, scripts included, but signs it
        // without entitlements. Together with --entitlements it would give
        // every helper the app's own.
        try sign(app, ["--deep"])

        // So the programs and bundles are signed again, each with its own,
        // from the inside out: a bundle's signature covers what is in it.
        let bundles = signedBundles(in: app)
        let bundled = Set(bundles.values)
        var parts = bundles
        for path in programs.keys where !bundled.contains(path) { parts[path] = path }
        func depth(_ path: String) -> Int { path.split(separator: "/").count }
        for path in parts.keys.sorted(by: { (depth($1), $0) < (depth($0), $1) }) {
            let entitlements = programs[parts[path]!] ?? [:]
            do {
                if entitlements.isEmpty {
                    try sign(path, [])
                } else {
                    try withFile(entitlements) { try sign(path, ["--entitlements", $0]) }
                }
            } catch {
                // Code kept as a resource can have an intact signature that
                // codesign can't replace.
                guard run(codesign, ["--verify", "--deep", path]).status == 0 else { throw error }
            }
        }
        for (path, expected) in programs {
            let actual = try entitlements(of: path) ?? [:]
            for (key, value) in expected where !(actual[key].map { ($0 as AnyObject).isEqual(value) } ?? false) {
                throw Failure(message: "Signing \((path as NSString).lastPathComponent) lost its entitlement \(key).")
            }
        }
        try verify(app)
        return notes
    }

    func verify(_ app: String) throws {
        let result = run(codesign, ["--verify", "--deep", "--strict", "--all-architectures", app])
        guard result.status == 0 else {
            throw Failure(message: "The copy's signature isn't valid. \(result.message)")
        }
    }

    func sign(_ path: String, withLdid ldid: String, keepsEntitlements: Bool) throws -> [String] {
        var notes: [String] = []
        var kept: [String: Any] = [:]
        if keepsEntitlements { kept = reusable(try entitlements(of: path) ?? [:], of: path, &notes) }
        // LDID writes a new file without what the old one had besides data.
        let attributes = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        let flags = copyfile_flags_t(COPYFILE_XATTR | COPYFILE_ACL)
        let isKept = FileManager.default.createFile(atPath: attributes, contents: nil) && copyfile(path, attributes, nil, flags) == 0
        defer {
            if !isKept || copyfile(attributes, path, nil, flags) != 0 {
                log("The extended attributes of \((path as NSString).lastPathComponent) couldn't be kept.")
            }
            unlink(attributes)
        }
        func sign(_ option: String) throws {
            let result = run(ldid, [option, path])
            guard result.status == 0 else {
                throw Failure(message: "LDID couldn't sign \((path as NSString).lastPathComponent). \(result.message)")
            }
        }
        if kept.isEmpty { try sign("-S") } else { try withFile(kept) { try sign("-S" + $0) } }
        // Some versions of LDID write entitlements in a form macOS ignores.
        let actual = (try? entitlements(of: path)) ?? [:]
        let ignored = kept.keys.filter { actual[$0] == nil }.sorted()
        if !ignored.isEmpty {
            notes.append("macOS ignores the entitlements LDID gave \((path as NSString).lastPathComponent). Use Re-sign locally to keep them.")
        }
        return notes
    }

    // MARK: Entitlements

    /// Nil when the file isn't signed.
    func entitlements(of path: String) throws -> [String: Any]? {
        let result = run(codesign, ["-d", "--entitlements", "-", "--xml", path])
        guard result.status == 0 else {
            if result.message.contains("not signed at all") { return nil }
            throw Failure(message: "The entitlements of \((path as NSString).lastPathComponent) couldn't be read. \(result.message)")
        }
        guard !result.output.isEmpty else { return [:] }
        guard let list = try? PropertyListSerialization.propertyList(from: result.output, format: nil) as? [String: Any] else {
            throw Failure(message: "The entitlements of \((path as NSString).lastPathComponent) couldn't be read.")
        }
        return list
    }

    private func reusable(_ entitlements: [String: Any], of path: String, _ notes: inout [String]) -> [String: Any] {
        let lost = entitlements.keys.filter { !Self.worksWithoutDeveloper($0) }.sorted()
        if !lost.isEmpty {
            let name = (path as NSString).lastPathComponent
            notes.append("\(name) loses permissions that need its developer's signature, so features that use them may stop working.")
            log("\(name) loses \(lost.joined(separator: ", ")).")
        }
        return entitlements.filter { Self.worksWithoutDeveloper($0.key) }
    }

    private func withFile(_ entitlements: [String: Any], _ body: (String) throws -> Void) throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".plist")
        try PropertyListSerialization.data(fromPropertyList: entitlements, format: .xml, options: 0).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        try body(file.path)
    }

    // MARK: Parts of the app

    private static func files(in app: String) -> [String] {
        guard let names = FileManager.default.enumerator(atPath: app) else { return [] }
        return names.compactMap { name in
            guard names.fileAttributes?[.type] as? FileAttributeType == .typeRegular else { return nil }
            return (name as? String).map { app + "/" + $0 }
        }
    }

    /// Every signed bundle, and the program each one runs.
    private func signedBundles(in app: String) -> [String: String] {
        var bundles: [String: String] = [:]
        for file in Self.files(in: app) where file.hasSuffix("/_CodeSignature/CodeResources") {
            var bundle = String(file.dropLast("/_CodeSignature/CodeResources".count))
            if bundle.hasSuffix("/Contents") { bundle = (bundle as NSString).deletingLastPathComponent }
            let result = run(codesign, ["-d", bundle])
            guard result.status == 0,
                  let line = result.message.split(separator: "\n").first(where: { $0.hasPrefix("Executable=") })
            else { continue }
            let program = String(line.dropFirst("Executable=".count))
            bundles[bundle] = TrashPolicy.realPath(program) ?? program
        }
        return bundles
    }

    // MARK: Tools

    private func sign(_ path: String, _ options: [String]) throws {
        let result = run(codesign, ["--force", "--sign", "-"] + options + [path])
        guard result.status == 0 else {
            throw Failure(message: "\((path as NSString).lastPathComponent) couldn't be signed. \(result.message)")
        }
    }

    private func run(_ tool: String, _ arguments: [String]) -> (status: Int32, output: Data, message: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let output = Pipe(), errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        do { try process.run() } catch { return (-1, Data(), error.localizedDescription) }
        // Both are read at once, so neither can fill up and stall the tool.
        var message = Data()
        let read = DispatchGroup()
        DispatchQueue.global(qos: .userInitiated).async(group: read) {
            message = errors.fileHandleForReading.readDataToEndOfFile()
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        read.wait()
        process.waitUntilExit()
        return (process.terminationStatus, data, String(decoding: message, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
