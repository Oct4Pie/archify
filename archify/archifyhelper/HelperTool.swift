//
//  HelperTool.swift
//  archifyhelper
//
//  Created by oct4pie on 6/19/24.
//

import Foundation
import Security


class HelperTool: NSObject, NSXPCListenerDelegate, HelperToolProtocol {
    static let version = Version.current
    private static let clientCodeSigningRequirement: String? = {
        guard let clients = Bundle.main.object(
            forInfoDictionaryKey: "SMAuthorizedClients"
        ) as? [String],
        let requirement = clients.first,
        !requirement.isEmpty
        else {
            return nil
        }
        return requirement
    }()
    private let listener: NSXPCListener
    // Staged in a root-only directory: the folder beside an app in
    // /Applications can be renamed by any administrator's processes.
    private static let stagingDirectory = URL(
        fileURLWithPath: "/Library/Application Support/com.oct4pie.archifyhelper",
        isDirectory: true
    )
    private let applicationThinner = ApplicationThinner(stagingDirectory: HelperTool.stagingDirectory)
    private let pathValidator = HelperPathValidator(allowedDirectories: ["/Applications"])
    private let secureDirectoryRemover = SecureDirectoryRemover(staging: HelperTool.stagingDirectory)
    private let supportedArchitectures: Set<String> = ["arm64", "arm64e", "x86_64"]
    /// SMJobBless copies the helper to /Library/PrivilegedHelperTools; the
    /// SMAppService helper runs from inside archify.app.
    private static let isLegacyInstallation =
        Bundle.main.executablePath == HelperService.legacyExecutablePath
    private static let notAuthorizedMessage =
        "Administrator authorization is required to change apps in /Applications."
    /// launchd starts the helper on demand, so it exits once idle. That
    /// keeps a root process from lingering, and the next request after an
    /// app update runs the updated helper rather than the old one.
    private static let idleExitDelay: TimeInterval = 30
    private let activityQueue = DispatchQueue(label: "com.oct4pie.archify.helper.activity")
    private var openConnections = 0
    private var runningOperations = 0
    private var idleExit: DispatchWorkItem?
    
    override init() {
        self.listener = NSXPCListener(
            machServiceName: HelperService.machServiceName(
                isLegacyInstallation: Self.isLegacyInstallation
            )
        )
        super.init()
        if #available(macOS 13.0, *) {
            if let requirement = Self.clientCodeSigningRequirement {
                // Foundation asks XPC to enforce this on incoming peers before
                // the listener delegate is consulted.
                self.listener.setConnectionCodeSigningRequirement(requirement)
            } else {
                NSLog("Missing SMAuthorizedClients signing requirement; helper will reject all clients.")
            }
        }
        self.listener.delegate = self
    }
    
    func run() {
        NSLog("Helper tool started.")
        // The Archify 1.4 helper accepts requests without an administrator
        // password, so it goes as soon as this helper runs, before any
        // request. Its paths are fixed, so this needs nothing from a client.
        if !Self.isLegacyInstallation, Self.legacyHelperIsPresent {
            let failures = Self.removeLegacyHelper()
            NSLog(failures.isEmpty
                  ? "Removed the legacy Archify Helper."
                  : "Legacy Archify Helper removal incomplete: \(failures.joined(separator: "; "))")
        }
        // A change cut short when the helper last stopped, for example by a
        // crash or a power loss, is put back before any new request.
        applicationThinner.recoverStagedTransactions()
        if ApplicationThinner.prepareTrustedDirectory(Self.stagingDirectory) {
            secureDirectoryRemover.recoverLeftovers()
        }
        self.listener.resume()
        activityQueue.async { self.scheduleIdleExitIfIdle() }
        RunLoop.current.run()
    }

    private func beginActivity(connection: Bool) {
        activityQueue.sync {
            if connection {
                openConnections += 1
            } else {
                runningOperations += 1
            }
            idleExit?.cancel()
            idleExit = nil
        }
    }

    private func endActivity(connection: Bool) {
        activityQueue.async {
            if connection {
                self.openConnections -= 1
            } else {
                self.runningOperations -= 1
            }
            self.scheduleIdleExitIfIdle()
        }
    }

    /// Runs on `activityQueue`. An operation keeps the helper alive even
    /// if its client disconnects, so a commit is never cut short.
    private func scheduleIdleExitIfIdle() {
        guard openConnections == 0, runningOperations == 0 else { return }
        idleExit?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self,
                  self.openConnections == 0,
                  self.runningOperations == 0
            else {
                return
            }
            NSLog("Helper tool idle; exiting.")
            exit(0)
        }
        idleExit = workItem
        activityQueue.asyncAfter(
            deadline: .now() + Self.idleExitDelay,
            execute: workItem
        )
    }
    
    
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
        guard Self.clientCodeSigningRequirement != nil else {
            return false
        }
        if #unavailable(macOS 13.0) {
            guard validateLegacyClient(connection: newConnection) else {
                return false
            }
        }
        newConnection.exportedInterface = NSXPCInterface(with: HelperToolProtocol.self)
        newConnection.exportedObject = self
        beginActivity(connection: true)
        newConnection.invalidationHandler = { [weak self] in
            self?.endActivity(connection: true)
        }
        newConnection.resume()
        return true
    }
    
    
    
    private func validateLegacyClient(connection: NSXPCConnection) -> Bool {
        // macOS 12 predates NSXPCListener's code-signing requirement API.
        // Identify the peer by its audit token, never its PID: a process can
        // queue messages and then exec a validly signed binary under the
        // same PID, but exec changes the audit token. There is no public
        // accessor on macOS 12, so fail closed if it is unavailable.
        guard let auditToken = Self.auditToken(of: connection) else {
            NSLog("Rejected XPC client: audit token unavailable.")
            return false
        }
        var codeRef: SecCode?
        let attributes: [CFString: CFTypeRef] = [
            kSecGuestAttributeAudit: auditToken as CFData
        ]
        let codeStatus = SecCodeCopyGuestWithAttributes(
            nil,
            attributes as CFDictionary,
            SecCSFlags(),
            &codeRef
        )
        guard codeStatus == errSecSuccess, let codeRef else {
#if DEBUG
            NSLog("Unable to resolve connecting process code: \(codeStatus)")
#endif
            return false
        }

        guard let requirementString = Self.clientCodeSigningRequirement else {
            return false
        }

        var requirement: SecRequirement?
        let requirementStatus = SecRequirementCreateWithString(
            requirementString as CFString,
            SecCSFlags(),
            &requirement
        )
        guard requirementStatus == errSecSuccess, let requirement else {
#if DEBUG
            NSLog("Unable to create client code requirement: \(requirementStatus)")
#endif
            return false
        }

        // SecCodeCopyGuestWithAttributes returns the running code object, not a
        // path-derived SecStaticCode, so the check applies to this live process
        // image rather than whatever now occupies its PID.
        let validityStatus = SecCodeCheckValidity(codeRef, SecCSFlags(), requirement)
        guard validityStatus == errSecSuccess else {
#if DEBUG
            let message = SecCopyErrorMessageString(validityStatus, nil) as String? ?? "unknown error"
            NSLog("Rejected XPC client PID \(connection.processIdentifier): \(message)")
#endif
            return false
        }

#if DEBUG
        NSLog("Validated XPC client PID \(connection.processIdentifier)")
#endif
        return true
    }

    private static func auditToken(of connection: NSXPCConnection) -> Data? {
        let selector = Selector(("auditToken"))
        guard connection.responds(to: selector),
              let value = connection.value(forKey: "auditToken") as? NSValue
        else {
            return nil
        }
        var token = audit_token_t()
        let size = MemoryLayout<audit_token_t>.size
        value.getValue(&token, size: size)
        return withUnsafeBytes(of: &token) { Data($0) }
    }

    /// Accepts only an authorization in which an administrator has
    /// authenticated for `HelperAuthorization.rightName`. The helper never
    /// shows UI, so the check fails rather than prompting.
    private func isAuthorized(_ externalForm: Data) -> Bool {
        var helperAuthorization: AuthorizationRef?
        guard AuthorizationCreate(
            nil,
            nil,
            [],
            &helperAuthorization
        ) == errAuthorizationSuccess,
        let helperAuthorization
        else {
            NSLog("Unable to create the helper authorization.")
            return false
        }
        defer { AuthorizationFree(helperAuthorization, []) }

        guard HelperAuthorization.defineRight(using: helperAuthorization) else {
            NSLog("Unable to define the Archify authorization right.")
            return false
        }

        guard externalForm.count == MemoryLayout<AuthorizationExternalForm>.size else {
            return false
        }
        var external = AuthorizationExternalForm()
        _ = withUnsafeMutableBytes(of: &external) { externalForm.copyBytes(to: $0) }

        var clientAuthorization: AuthorizationRef?
        guard AuthorizationCreateFromExternalForm(
            &external,
            &clientAuthorization
        ) == errAuthorizationSuccess,
        let clientAuthorization
        else {
            return false
        }
        defer { AuthorizationFree(clientAuthorization, []) }

        return HelperAuthorization.copyRight(
            clientAuthorization,
            flags: [.extendRights]
        ) == errAuthorizationSuccess
    }

#if DEBUG
    func healthCheck(withReply reply: @escaping (Bool, String?) -> Void) {
        reply(true, "Archify Helper \(Self.version)")
    }
#endif

    func ping(withReply reply: @escaping (String) -> Void) {
        reply(HelperService.answer(version: Self.version))
    }

    func interruptedApplications(withReply reply: @escaping ([String]?) -> Void) {
        guard activityQueue.sync(execute: { runningOperations == 0 }) else { return reply(nil) }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: Self.stagingDirectory.path) else {
            return reply([InterruptedWork.unknown])
        }
        reply(names.compactMap { name in
            InterruptedWork.application(at: Self.stagingDirectory.appendingPathComponent(name, isDirectory: true))
        })
    }

    func removeLanguageResources(
        atPaths paths: [String],
        inApplication application: String,
        revision: String,
        authorization: Data,
        withReply reply: @escaping (Bool, String?) -> Void
    ) {
        guard isAuthorized(authorization) else {
            reply(false, Self.notAuthorizedMessage)
            NSLog("Rejected unauthorized language-resource removal request.")
            return
        }

        let targets = paths.compactMap(pathValidator.languageResourceTarget)
        guard let app = pathValidator.applicationTarget(application),
              !paths.isEmpty, targets.count == paths.count,
              targets.allSatisfy({ $0.path.hasPrefix(app.path + "/") })
        else {
            reply(false, "Only language folders of an app in the Applications folder may be removed.")
            NSLog("Rejected a language-resource removal request.")
            return
        }

        beginActivity(connection: false)
        defer { endActivity(connection: false) }
        guard ApplicationThinner.prepareTrustedDirectory(Self.stagingDirectory) else {
            reply(false, "Archify Helper couldn't prepare its folder.")
            return
        }
        let identities = targets.map(\.identity)
        guard AppRevision(path: app.path)?.includingLanguages(identities) == revision else {
            return reply(false, SecureDirectoryRemover.appChangedMessage)
        }
        let error = secureDirectoryRemover.remove(targets, fromApplication: app.path) {
            AppRevision(path: app.path)?.includingLanguages(identities) == revision
        }
        reply(error == nil, error)
        NSLog("Removing %ld language folders of an app: %@", targets.count, error ?? "done")
    }

    func thinApplication(
        atPath path: String,
        targetArchitecture: String,
        compress: Bool,
        parallelFiles: Int,
        revision: String,
        authorization: Data,
        withReply reply: @escaping (Bool, String?) -> Void
    ) {
        guard isAuthorized(authorization) else {
            reply(false, Self.notAuthorizedMessage)
            NSLog("Rejected unauthorized application-thinning request.")
            return
        }

        guard supportedArchitectures.contains(targetArchitecture) else {
            reply(false, "Unsupported target architecture.")
            NSLog("Rejected unsupported target architecture: %@", targetArchitecture)
            return
        }

        guard let target = pathValidator.applicationTarget(path) else {
            reply(false, "Only application bundles under /Applications may be thinned.")
            NSLog("Rejected application-thinning request: %@", path)
            return
        }

        beginActivity(connection: false)
        applicationThinner.thinApplication(
            atPath: target.path,
            targetArchitecture: targetArchitecture,
            compress: compress,
            parallelFiles: parallelFiles,
            revision: revision
        ) { success, error in
            defer { self.endActivity(connection: false) }
            reply(success, error)
            if success {
                NSLog("Successfully thinned application: %@", target.path)
            } else {
                NSLog("Failed to thin application %@: %@", target.path, error ?? "unknown error")
            }
        }
    }

    func compressApplication(
        atPath path: String,
        parallelFiles: Int,
        revision: String,
        authorization: Data,
        withReply reply: @escaping (Bool, String?) -> Void
    ) {
        guard isAuthorized(authorization) else {
            reply(false, Self.notAuthorizedMessage)
            NSLog("Rejected unauthorized application-compression request.")
            return
        }

        guard let target = pathValidator.applicationTarget(path) else {
            reply(false, "Only application bundles under /Applications may be compressed.")
            NSLog("Rejected an application-compression request.")
            return
        }

        beginActivity(connection: false)
        applicationThinner.compressApplication(
            atPath: target.path,
            parallelFiles: parallelFiles,
            revision: revision
        ) { success, error in
            defer { self.endActivity(connection: false) }
            reply(success, error)
            NSLog(success ? "Compressed an application." : "Failed to compress an application.")
        }
    }

    func moveItemToTrash(
        atPath path: String,
        token: String,
        authorization: Data,
        withReply reply: @escaping (Bool, String?) -> Void
    ) {
        guard isAuthorized(authorization) else {
            reply(false, Self.notAuthorizedMessage)
            NSLog("Rejected unauthorized move-to-Trash request.")
            return
        }

        // The item goes to the Trash of the user who asked, never root's.
        guard let uid = NSXPCConnection.current()?.effectiveUserIdentifier,
              uid != 0,
              let account = getpwuid(uid),
              let home = account.pointee.pw_dir.map({ String(cString: $0) })
        else {
            reply(false, "Archify could not find your Trash.")
            NSLog("Rejected move-to-Trash request without a user.")
            return
        }

        let ownApplication = Bundle.main.executablePath.flatMap(PrivilegedTrashRules.enclosingApplication)
        guard let (target, kind) = PrivilegedTrashRules.target(
            for: path,
            excludedApplication: ownApplication
        ) else {
            reply(false, "Archify can only remove apps, and files they installed in /Library.")
            NSLog("Rejected a move-to-Trash request.")
            return
        }

        // It may have been replaced while the person typed their password.
        guard ItemToken.of(target.path) == token else {
            reply(false, "It changed after it was listed, so it was left alone. Scan again to see it as it is now.")
            return
        }

        beginActivity(connection: false)
        defer { endActivity(connection: false) }

        // A launchd job is stopped by its label once its property list has
        // moved, so a failed move never leaves it stopped but installed.
        // The label is read before the move, from the folder only root can
        // change, never from the copy in the user's Trash.
        var jobTarget: String?
        if case .launchdJob(let isDaemon) = kind,
           let job = NSDictionary(contentsOfFile: target.path),
           let label = job["Label"] as? String, !label.isEmpty, !label.contains("/"),
           !label.lowercased().hasPrefix("com.apple.") {
            jobTarget = (isDaemon ? "system/" : "gui/\(uid)/") + label
        }
        if case .application = kind, OpenFiles.isRunning(in: target.path, patience: 0) {
            reply(false, ApplicationThinner.runningMessage)
            return
        }
        let outcome = SecureTrashMover().move(target, toTrashOfUser: uid, homeDirectory: home)
        switch outcome {
        case .moved(let trashedPath):
            if let jobTarget {
                _ = Self.runLaunchctl(["bootout", jobTarget])
            }
            NSLog("Moved an item to the Trash.")
            reply(true, trashedPath)
        case .failed(let message):
            NSLog("Failed to move an item to the Trash: %@", message)
            reply(false, message)
        }
    }

    func retireLegacyHelper(
        authorization: Data,
        withReply reply: @escaping (Bool, String?) -> Void
    ) {
        guard !Self.isLegacyInstallation else {
            reply(false, "The legacy helper cannot remove itself.")
            return
        }
        guard isAuthorized(authorization) else {
            reply(false, Self.notAuthorizedMessage)
            NSLog("Rejected unauthorized legacy-helper removal request.")
            return
        }

        beginActivity(connection: false)
        defer { endActivity(connection: false) }
        let failures = Self.removeLegacyHelper()

        if failures.isEmpty {
            NSLog("Removed the legacy Archify Helper.")
            reply(true, nil)
        } else {
            let detail = failures.joined(separator: "; ")
            NSLog("Legacy Archify Helper removal incomplete: %@", detail)
            reply(false, detail)
        }
    }

    private static var legacyHelperIsPresent: Bool {
        [HelperService.legacyLaunchDaemonPath, HelperService.legacyExecutablePath].contains {
            var info = stat()
            return lstat($0, &info) == 0
        } || runLaunchctl(["print", "system/\(HelperService.legacyLabel)"]) == 0
    }

    /// Stops and deletes the legacy helper. Returns what failed.
    private static func removeLegacyHelper() -> [String] {
        var failures: [String] = []

        // Stop the job first so launchd cannot relaunch it mid-removal.
        // Every path here is fixed; nothing comes from the client.
        _ = runLaunchctl(["bootout", "system/\(HelperService.legacyLabel)"])
        if runLaunchctl(["print", "system/\(HelperService.legacyLabel)"]) == 0 {
            failures.append("The legacy helper job is still loaded.")
        }

        for path in [
            HelperService.legacyLaunchDaemonPath,
            HelperService.legacyExecutablePath
        ] where unlink(path) != 0 && errno != ENOENT {
            failures.append("\(path): \(String(cString: strerror(errno)))")
        }
        return failures
    }

    private static func runLaunchctl(_ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        } catch {
            return -1
        }
    }
}
