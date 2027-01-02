//
//  FileOperations.swift
//  archify
//
//  Created by oct4pie on 6/12/24.
//

import Foundation

/// Everything Optimize a Copy was asked for, fixed when it starts.
struct CopyOptions {
    enum Signing: Equatable {
        case preserve
        case adHoc(keepsEntitlements: Bool)
        case ldid(path: String, keepsEntitlements: Bool)
    }

    let app: String
    let folder: String
    /// Nil uses the app's own name.
    var name: String?
    let architecture: String
    var compresses = true
    var signing = Signing.preserve
    var parallelFiles = ApplicationThinner.defaultParallelFiles
    /// The item that has the copy's name, to move to the Trash once the new
    /// copy is finished.
    var replaces: ReviewedItem?
}

struct CopyResult {
    let path: String
    let before: UInt64
    let after: UInt64
    /// What the person should know about the copy.
    let notes: [String]
}

/// Makes a smaller copy of an app. All the work happens in a hidden folder
/// next to where the copy goes, so an unfinished copy never has its name.
struct CopyOptimizer {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    var registry: TransactionRegistry? = .shared
    var undo = UndoStore()
    let measure: (String) -> UInt64
    let log: (String) -> Void
    /// Opens the copy, and returns once it has quit.
    var openOnce: ((String) throws -> Void)?

    /// Blocks until done.
    func run(_ options: CopyOptions) throws -> CopyResult {
        var notes: [String] = []
        let before = measure(options.app)
        // An app that was damaged before would look like Archify did it.
        let signature = ApplicationThinner.signatureStrength(ofApplication: options.app)
        if options.signing == .preserve, signature == nil {
            switch ApplicationThinner.signatureState(ofApplication: options.app) {
            case .valid: break
            case .unsigned: notes.append("The original app isn't signed, so the copy isn't either. macOS may not open it. To sign the copy, choose ad hoc in Advanced options.")
            case .invalid: notes.append("The original app's signature is damaged, so the copy's is too. macOS may not open it. Installing the app again usually fixes that.")
            }
        }
        let revision = AppRevision(path: options.app)
        log("The app uses \(before) bytes. Copying it…")
        let folder = TrashPolicy.realPath(options.folder) ?? options.folder
        let path = try ApplicationCopier(registry: registry).copyApplication(
            from: options.app,
            toDirectory: options.folder,
            named: options.name,
            replacing: options.replaces.map { reviewed in
                { path in try moveAway(path, in: folder, reviewed: reviewed) }
            }
        ) { copy in
            // An app that updates itself during the copy leaves parts of two
            // versions in it.
            guard AppRevision(path: options.app) == revision,
                  ApplicationThinner.keepsSignature(ofApplication: copy, strength: signature)
            else {
                throw Failure(message: "The app changed while Archify copied it. Wait until it has finished updating, then try again.")
            }
            if let openOnce {
                log("Opening the copy once…")
                try openOnce(copy)
                if !ApplicationThinner.keepsSignature(ofApplication: copy, strength: signature) {
                    throw Failure(message: "The app changed itself when it was opened, so the copy's signature isn't valid anymore. Try again without opening it first.")
                }
            }
            notes += try optimize(copy, options)
            // Before it takes its place, or that of another app.
            if options.signing == .preserve, !ApplicationThinner.keepsSignature(ofApplication: copy, strength: signature) {
                throw Failure(message: "The finished copy's signature isn't valid, so Archify didn't keep it.")
            }
        }
        let after = measure(path)
        log("Saved the copy at \(path). It uses \(after) bytes.")
        return CopyResult(path: path, before: before, after: after, notes: notes)
    }

    /// Returns how to put the old item back if the new one can't take its
    /// place.
    private func moveAway(_ path: String, in folder: String, reviewed: ReviewedItem) throws -> () -> String? {
        let policy = TrashPolicy(allowedDirectories: [folder], applicationDirectories: [folder])
        let size = measure(path)
        // Measuring a large bundle can take a while.
        guard !OpenFiles.isRunning(in: path, patience: 0) else {
            throw Failure(message: ApplicationCopier.destinationOpenMessage)
        }
        let pending = PendingMove(path, size: size, store: undo)
        let original = pending?.original ?? TrashPolicy.location(of: path) ?? path
        let outcome = Trasher(policy: policy, reviewed: [path: reviewed]).moveToTrash([path], originals: [path: original])[0]
        guard let trashed = outcome.trashedPath else {
            pending?.finish()
            throw Failure(message: "Archify didn't replace the app that is there now. \(outcome.error ?? "")")
        }
        let record = UndoRecord(kind: .trash, name: (path as NSString).lastPathComponent, count: 1, size: size)
        // Replace doesn't add to the Trash counter, so Undo mustn't subtract from it.
        let item = TrashedItem(original: original, trashed: trashed, resolved: true)
        if let item, undo.add(record, items: [item]) {
            pending?.finish()
            log("Moved the app that was there to the Trash.")
        } else {
            log("Moved the app that was there to the Trash. The Undo page doesn't list it, so use Put Back in Finder to get it back.")
        }
        return {
            guard renamex_np(trashed, original, UInt32(RENAME_EXCL)) == 0 else { return trashed }
            undo.remove(record.id)
            return nil
        }
    }

    private func optimize(_ copy: String, _ options: CopyOptions) throws -> [String] {
        var notes: [String] = []
        let thinner = ApplicationThinner(registry: registry)
        thinner.compressesSharedFiles = true
        // An ad hoc signature covers the whole copy afterwards, so files
        // sealed as resources may change too. LDID only signs programs.
        var policy = ApplicationThinner.SignaturePolicy.preserve
        if case .adHoc = options.signing { policy = .willResign }

        let done = DispatchSemaphore(value: 0)
        var changed: [String]?
        var problem: String?
        log("Removing code for other Macs…")
        // Files are compressed last, as signing stores them in full again.
        thinner.thinApplicationReportingChanges(
            atPath: copy, targetArchitecture: options.architecture, compress: false,
            signaturePolicy: policy, parallelFiles: options.parallelFiles
        ) {
            (changed, problem) = ($0, $1)
            done.signal()
        }
        done.wait()
        if changed == nil {
            guard ApplicationThinner.allowsCompressingAnyway(problem) else {
                throw Failure(message: problem ?? "The code for other Macs couldn't be removed.")
            }
            notes.append((problem ?? "") + " The copy keeps all of it.")
        }

        let signer = CopySigner(log: log)
        switch options.signing {
        case .preserve: break
        case .adHoc(let keepsEntitlements):
            log("Signing the copy…")
            notes += try signer.signAdHoc(copy, keepsEntitlements: keepsEntitlements)
        case .ldid(let ldid, let keepsEntitlements):
            for path in changed ?? [] {
                notes += try signer.sign(path, withLdid: ldid, keepsEntitlements: keepsEntitlements)
            }
            if changed?.isEmpty == false {
                notes.append("Archify can't check signatures made by LDID. Open the copy before you rely on it.")
            }
        }

        if options.compresses {
            log("Compressing files…")
            var isCompressed = false
            thinner.compressApplication(atPath: copy, parallelFiles: options.parallelFiles) {
                (isCompressed, problem) = ($0, $1)
                done.signal()
            }
            done.wait()
            if !isCompressed { notes.append("Its files aren't compressed. \(problem ?? "")") }
        }
        if case .adHoc = options.signing { try signer.verify(copy) }
        return notes
    }
}
