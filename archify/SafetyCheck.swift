//
//  SafetyCheck.swift
//  archify
//

import Foundation
import Security

/// Who made a program, and whether it is still as they made it.
struct ProgramSignature: Equatable {
    enum State: Equatable {
        case apple
        /// By a developer Apple knows.
        case developer(String)
        /// Sealed on this Mac or by a tool, so it doesn't say who made it.
        case noDeveloper
        case unsigned
        /// Not what its developer signed.
        case changed
        /// Apple withdrew the developer's certificate or the program.
        case revoked(String?)
        case unreadable
    }

    /// - Parameter asksApple: Also asks Apple whether the certificate was
    ///   withdrawn, as macOS does. Without a connection this is skipped.
    static func read(_ path: String, asksApple: Bool = true) -> State {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess, let code else { return .unreadable }
        // The files next to a program are checked by macOS when it opens.
        let flags = SecCSFlags(rawValue: kSecCSDoNotValidateResources)
        let status = SecStaticCodeCheckValidity(code, flags, nil)
        let info = signingInformation(code)
        let developer = info.flatMap(Self.developer)
        if isRevoked(status) { return .revoked(developer) }
        if status == errSecCSUnsigned { return .unsigned }
        guard status == errSecSuccess else {
            return [errSecCSStaticCodeNotFound, errSecCSUnsupportedGuestAttributes, errSecCSObjectRequired].contains(status) ? .unreadable : .changed
        }
        var apple: SecRequirement?
        if SecRequirementCreateWithString("anchor apple" as CFString, [], &apple) == errSecSuccess,
           SecStaticCodeCheckValidity(code, flags, apple) == errSecSuccess { return .apple }
        guard let developer else { return .noDeveloper }
        if asksApple {
            // kSecCSEnforceRevocationChecks, which Swift doesn't import.
            let asking = SecCSFlags(rawValue: kSecCSDoNotValidateResources | 1 << 30)
            if isRevoked(SecStaticCodeCheckValidity(code, asking, nil)) { return .revoked(developer) }
        }
        return .developer(developer)
    }

    private static func isRevoked(_ status: OSStatus) -> Bool {
        // CSSMERR_TP_CERT_REVOKED, and errSecCSRevokedNotarization.
        status == -2_147_409_652 || status == -66_992
    }

    private static func signingInformation(_ code: SecStaticCode) -> [String: Any]? {
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess else { return nil }
        return info as? [String: Any]
    }

    /// Such as "Example Inc.", from "Developer ID Application: Example Inc. (TEAMID)".
    private static func developer(_ info: [String: Any]) -> String? {
        guard let certificate = (info[kSecCodeInfoCertificates as String] as? [SecCertificate])?.first,
              let summary = SecCertificateCopySubjectSummary(certificate) as String?
        else { return nil }
        return developerName(summary)
    }

    static func developerName(_ certificate: String) -> String {
        if certificate == "Apple Mac OS Application Signing" { return "Mac App Store" }
        var name = certificate
        if let colon = name.range(of: ": ") { name = String(name[colon.upperBound...]) }
        if name.hasSuffix(")"), let team = name.range(of: " (", options: .backwards) { name = String(name[..<team.lowerBound]) }
        return name
    }
}

/// Something that starts by itself, or is running now.
struct SafetyItem: Identifiable, Equatable {
    enum Origin: Equatable {
        /// Starts when this person logs in.
        case login
        /// Starts when anyone logs in.
        case everyLogin
        /// Starts with the Mac and may do anything on it.
        case startup
        /// Starts with the Mac as an account with fewer rights.
        case limitedStartup
        case running

        var title: String {
            switch self {
            case .login: return "Starts when you log in"
            case .everyLogin: return "Starts when anyone logs in"
            case .startup: return "Starts with your Mac, with full access"
            case .limitedStartup: return "Starts with your Mac"
            case .running: return "Running now"
            }
        }
    }

    enum Level: Int, Comparable {
        case fine, notice, warning

        static func < (lhs: Level, rhs: Level) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    var id: String { file ?? program ?? name }
    let name: String
    let origin: Origin
    /// The launch file that starts it.
    let file: String?
    /// The program, or the script it runs.
    let program: String?
    let signature: ProgramSignature.State?
    let level: Level
    /// Why it is listed, in one sentence.
    let reason: String
    /// The program is gone, so the launch file is left over.
    var isLeftover = false
    /// Archify couldn't look at it, so it may or may not be fine.
    var isUnread = false
    var reviewed: ReviewedItem?
}

/// Looks at what starts by itself and what is running, and points out what
/// has no valid signature. It doesn't search for known malware.
struct SafetyScanner {
    struct Job: Equatable {
        let file: String
        let origin: SafetyItem.Origin
        let label: String
        let program: String?
        /// A script that `program`, such as a shell, runs.
        let script: String?
        /// Commands written in the launch file itself.
        let commands: String?
        /// Archify couldn't read the launch file.
        var isUnread = false
        var reviewed: ReviewedItem?
    }

    var home = SpaceKind.home
    var signature: (String) -> ProgramSignature.State = { ProgramSignature.read($0) }
    var exists: (String) -> Bool = SafetyScanner.mayExist

    static func jobFolders(home: String) -> [(path: String, origin: SafetyItem.Origin)] {
        [(home + "/Library/LaunchAgents", .login), ("/Library/LaunchAgents", .everyLogin), ("/Library/LaunchDaemons", .startup)]
    }

    /// Worst first. Blocks until done.
    func items(jobs: [Job]? = nil, running: [String]? = nil) -> [SafetyItem] {
        let jobs = jobs ?? Self.jobFolders(home: home).flatMap { Self.jobs(in: $0.path, origin: $0.origin) }
        let running = (running ?? Self.runningPrograms()).filter { !Self.isPartOfMacOS($0) }
        let programs = Array(Set(jobs.compactMap { $0.script == nil ? $0.program : nil } + running)).filter(exists)
        var signatures: [String: ProgramSignature.State] = [:]
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: programs.count) { index in
            let state = signature(programs[index])
            lock.lock()
            signatures[programs[index]] = state
            lock.unlock()
        }
        let started = jobs.map { item(for: $0, signature: $0.program.flatMap { signatures[$0] }) }
        let listed = Set(jobs.compactMap(\.program))
        let others = running.filter { !listed.contains($0) }.map { item(running: $0, signature: signatures[$0] ?? .unreadable) }
        return (started + others).sorted { ($1.level, $0.name.lowercased()) < ($0.level, $1.name.lowercased()) }
    }

    /// False only when the file is certainly gone, not when macOS doesn't
    /// let Archify look in its folder.
    static func mayExist(_ path: String) -> Bool {
        var info = stat()
        return stat(path, &info) == 0 || ![ENOENT, ENOTDIR].contains(errno)
    }

    // MARK: Judging

    private func item(for job: Job, signature: ProgramSignature.State?) -> SafetyItem {
        func make(_ level: SafetyItem.Level, _ reason: String, isLeftover: Bool = false, isUnread: Bool = false) -> SafetyItem {
            SafetyItem(
                name: Self.name(of: job), origin: job.origin, file: job.file, program: job.script ?? job.program,
                signature: job.script == nil && job.commands == nil ? signature : nil, level: level, reason: reason,
                isLeftover: isLeftover, isUnread: isUnread, reviewed: job.reviewed
            )
        }
        if job.isUnread { return make(.notice, "Archify can't read the file that starts it, so it couldn't be checked.", isUnread: true) }
        if let commands = job.commands {
            return Self.downloads(commands)
                ? make(.warning, "It gets something from the internet and may run it each time it starts.")
                : make(.notice, "It runs commands instead of an app, so there is no developer to check.")
        }
        if let script = job.script {
            guard exists(script) else { return make(.notice, "Archify couldn't find the script it starts.", isLeftover: true) }
            if Self.isUnusualPlace(script) { return make(.warning, "It runs a script from a folder where apps don't keep theirs.") }
            return make(.notice, "It runs a script, which can't show who made it.")
        }
        // Such as a name macOS looks up when it starts.
        guard let program = job.program, program.hasPrefix("/") else { return make(.notice, "It doesn't say where the app it starts is.") }
        guard exists(program) else { return make(.notice, "Archify couldn't find the program it starts.", isLeftover: true) }
        let (level, reason) = Self.judge(program, signature ?? .unreadable)
        return make(level, reason, isUnread: (signature ?? .unreadable) == .unreadable)
    }

    private func item(running program: String, signature: ProgramSignature.State) -> SafetyItem {
        var (level, reason) = Self.judge(program, signature)
        // Developers run what they just built from such folders all day.
        if signature == .noDeveloper, level == .warning { level = .notice }
        return SafetyItem(name: Self.name(ofProgram: program), origin: .running, file: nil, program: program, signature: signature, level: level, reason: reason, isUnread: signature == .unreadable)
    }

    static func judge(_ program: String, _ signature: ProgramSignature.State) -> (SafetyItem.Level, String) {
        let isOdd = isUnusualPlace(program)
        switch signature {
        case .apple: return (.fine, "Made by Apple.")
        case .developer(let name): return (.fine, name == "Mac App Store" ? "From the Mac App Store." : "Made by \(name).")
        case .revoked(let name):
            return (.warning, "Apple withdrew its approval\(name.map { " of \($0)" } ?? ""), which it does for harmful software and stolen certificates.")
        case .changed: return (.warning, "It isn't what its developer signed. Something changed it, or it is damaged.")
        case .noDeveloper:
            return isOdd
                ? (.warning, "It doesn't say who made it, and it is in a folder where apps don't belong.")
                : (.notice, "It doesn't say who made it. Common for developer tools and apps built on this Mac.")
        case .unsigned:
            return isOdd
                ? (.warning, "It isn't signed, and it is in a folder where apps don't belong.")
                : (.notice, "It isn't signed, so there is no way to tell who made it.")
        case .unreadable: return (.notice, "Archify can't read it, so it couldn't be checked.")
        }
    }

    /// Hidden and temporary folders, where harmful software likes to be.
    static func isUnusualPlace(_ path: String) -> Bool {
        let temporary = ["/tmp/", "/private/tmp/", "/private/var/tmp/", "/var/tmp/", "/Users/Shared/"]
        if temporary.contains(where: path.hasPrefix) { return true }
        // Such as ~/.name/program. Tools developers install are there too.
        let known: Set<String> = [
            ".bun", ".cargo", ".claude", ".codex", ".conda", ".cursor", ".deno", ".gem", ".local", ".npm", ".nvm", ".orbstack", ".pyenv",
            ".rbenv", ".rustup", ".sdkman", ".swiftpm", ".venv", ".vscode", ".vscode-insiders", ".vscode-server", ".volta", ".docker", ".build",
            ".bin", ".dotnet", ".m2", ".gradle", ".asdf", ".nix-profile", ".cache", ".pnpm", ".pnpm-store", ".yarn"
        ]
        return path.split(separator: "/").dropLast().contains { $0.hasPrefix(".") && !known.contains(String($0)) }
    }

    static func downloads(_ commands: String) -> Bool {
        let text = commands.lowercased()
        return ["curl ", "wget ", "http://", "https://", "base64", "/dev/tcp/"].contains(where: text.contains)
    }

    // MARK: Reading

    /// Folders with launch files that can't be listed.
    static func unreadFolders(home: String) -> [String] {
        jobFolders(home: home).map(\.path).filter {
            mayExist($0) && (try? FileManager.default.contentsOfDirectory(atPath: $0)) == nil
        }
    }

    static func jobs(in folder: String, origin: SafetyItem.Origin) -> [Job] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        return names.filter { $0.hasSuffix(".plist") }.map { name in
            let reviewed = ReviewedItem(path: folder + "/" + name)
            var result = job(at: folder + "/" + name, origin: origin) ?? Job(
                file: folder + "/" + name, origin: origin, label: (name as NSString).deletingPathExtension,
                program: nil, script: nil, commands: nil, isUnread: true
            )
            result.reviewed = reviewed
            return result
        }
    }

    static func job(at file: String, origin: SafetyItem.Origin) -> Job? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: file)),
              let list = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        return job(list, file: file, origin: origin)
    }

    static func job(_ list: [String: Any], file: String, origin: SafetyItem.Origin) -> Job {
        let arguments = list["ProgramArguments"] as? [String] ?? []
        let program = list["Program"] as? String ?? list["BundleProgram"] as? String ?? arguments.first
        var script: String?
        var commands: String?
        let interpreters = ["sh", "bash", "zsh", "dash", "ksh", "csh", "tcsh", "fish", "osascript", "perl", "ruby", "node", "env", "python"]
        if let program, let name = program.split(separator: "/").last.map(String.init),
           interpreters.contains(name) || name.hasPrefix("python") {
            let rest = arguments.dropFirst()
            if let flag = rest.firstIndex(where: { $0.hasPrefix("-") && !$0.hasPrefix("--") && ($0.hasSuffix("c") || $0 == "-e") }), flag + 1 < arguments.count {
                commands = arguments[flag + 1]
            } else {
                script = rest.first { $0.hasPrefix("/") }
                if script == nil, !rest.isEmpty { commands = rest.joined(separator: " ") }
            }
        }
        // Without an account of its own, macOS runs it as the administrator.
        let account = list["UserName"] as? String ?? "root"
        return Job(
            file: file, origin: origin == .startup && account != "root" ? .limitedStartup : origin,
            label: list["Label"] as? String ?? ((file as NSString).lastPathComponent as NSString).deletingPathExtension,
            program: program, script: script, commands: commands
        )
    }

    /// The app's name, or else the end of the label: "updater" for
    /// "com.example.updater".
    static func name(of job: Job) -> String {
        if job.script == nil, job.commands == nil, let program = job.program, program.contains(".app/") { return name(ofProgram: program) }
        return job.label
    }

    static func name(ofProgram path: String) -> String {
        guard let app = path.range(of: ".app/") else { return (path as NSString).lastPathComponent }
        return (String(path[..<app.lowerBound]) as NSString).lastPathComponent
    }

    /// Only Apple can write there.
    static func isPartOfMacOS(_ path: String) -> Bool {
        ["/System/", "/usr/bin/", "/usr/sbin/", "/usr/libexec/", "/sbin/", "/bin/", "/Library/Apple/"].contains(where: path.hasPrefix)
    }

    static func runningPrograms() -> [String] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let filled = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        var paths = Set<String>()
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        for pid in pids.prefix(Int(max(filled, 0))) where pid > 0 {
            if proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 { paths.insert(String(cString: buffer)) }
        }
        return paths.sorted()
    }
}

/// A protection that comes with macOS, and whether it is on.
struct MacProtection: Identifiable, Equatable {
    enum State: Equatable {
        case on, off
        /// macOS didn't say.
        case unknown
    }

    let id: String
    let title: String
    let explanation: String
    let state: State
    /// When it was last updated, where that matters.
    var updated: Date?
    /// The page of System Settings that has it.
    var settings: String?
    /// Off is a choice many make, not a problem.
    var isOptional = false

    /// Blocks until done. Only reads.
    static func all(run: SystemDataScanner.Run = SystemDataScanner.output) -> [MacProtection] {
        func text(_ tool: String, _ arguments: [String]) -> String {
            run(tool, arguments).map { String(decoding: $0, as: UTF8.self) } ?? ""
        }
        let privacy = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension"
        return [
            MacProtection(
                id: "xprotect", title: "Malware protection",
                explanation: "Checks for known malware.",
                state: malwareProtection(text("/usr/bin/xprotect", ["status"])),
                updated: installedDate(text("/usr/bin/xprotect", ["version"]))
            ),
            MacProtection(
                id: "gatekeeper", title: "Checks on new apps",
                explanation: "Checks downloaded apps before you open them.",
                state: state(text("/usr/sbin/spctl", ["--status"]), on: "assessments enabled", off: "assessments disabled"), settings: privacy
            ),
            MacProtection(
                id: "integrity", title: "Locked system files",
                explanation: "Restricts changes to system files.",
                state: state(text("/usr/bin/csrutil", ["status"]), on: "status: enabled", off: "status: disabled")
            ),
            MacProtection(
                id: "filevault", title: "Disk encryption",
                explanation: "Helps protect your files if your Mac is lost or stolen.",
                state: state(text("/usr/bin/fdesetup", ["status"]), on: "FileVault is On", off: "FileVault is Off"), settings: privacy + "?FileVault"
            ),
            MacProtection(
                id: "firewall", title: "Firewall",
                explanation: "Limits incoming connections from other computers.",
                state: state(text("/usr/libexec/ApplicationFirewall/socketfilterfw", ["--getglobalstate"]), on: "State = 1", off: "State = 0", alsoOn: "State = 2"),
                settings: "x-apple.systempreferences:com.apple.Network-Settings.extension?Firewall", isOptional: true
            )
        ]
    }

    /// It looks at apps as they open, and at the Mac now and then. Both have
    /// to be on.
    static func malwareProtection(_ text: String) -> State {
        let parts = ["launch", "background"].map { state(text, on: "\($0) scans: enabled", off: "\($0) scans: disabled") }
        if parts.contains(.off) { return .off }
        return parts.contains(.unknown) ? .unknown : .on
    }

    static func state(_ text: String, on: String, off: String, alsoOn: String? = nil) -> State {
        if text.contains(on) || alsoOn.map(text.contains) == true { return .on }
        return text.contains(off) ? .off : .unknown
    }

    /// From "Version: 5380 Installed: 2026-12-19 08:56:36 +0000".
    static func installedDate(_ text: String) -> Date? {
        guard let start = text.range(of: "Installed: ") else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        return formatter.date(from: text[start.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
