import Combine
import Darwin
import Foundation

struct FileSystemIdentity: Hashable {
    let device: UInt64
    let inode: UInt64
}

enum FileSystemUtilities {
    static func identity(
        atPath path: String,
        requireRegularFile: Bool = false,
        requireDirectory: Bool = false
    ) -> FileSystemIdentity? {
        var info = stat()
        let status = path.withCString { pointer in
            lstat(pointer, &info)
        }
        guard status == 0 else { return nil }

        let type = info.st_mode & mode_t(S_IFMT)
        if requireRegularFile, type != mode_t(S_IFREG) {
            return nil
        }
        if requireDirectory, type != mode_t(S_IFDIR) {
            return nil
        }

        return FileSystemIdentity(
            device: UInt64(info.st_dev),
            inode: UInt64(info.st_ino)
        )
    }

    static func identity(
        ofFileDescriptor fileDescriptor: Int32,
        requireRegularFile: Bool = false,
        requireDirectory: Bool = false
    ) -> FileSystemIdentity? {
        var info = stat()
        guard fstat(fileDescriptor, &info) == 0 else {
            return nil
        }

        let type = info.st_mode & mode_t(S_IFMT)
        if requireRegularFile, type != mode_t(S_IFREG) {
            return nil
        }
        if requireDirectory, type != mode_t(S_IFDIR) {
            return nil
        }

        return FileSystemIdentity(
            device: UInt64(info.st_dev),
            inode: UInt64(info.st_ino)
        )
    }

    static func identity(
        atDirectoryFD directoryFD: Int32,
        name: String,
        requireRegularFile: Bool = false,
        requireDirectory: Bool = false
    ) -> FileSystemIdentity? {
        var info = stat()
        let status = name.withCString { pointer in
            fstatat(
                directoryFD,
                pointer,
                &info,
                AT_SYMLINK_NOFOLLOW
            )
        }
        guard status == 0 else { return nil }

        let type = info.st_mode & mode_t(S_IFMT)
        if requireRegularFile, type != mode_t(S_IFREG) {
            return nil
        }
        if requireDirectory, type != mode_t(S_IFDIR) {
            return nil
        }

        return FileSystemIdentity(
            device: UInt64(info.st_dev),
            inode: UInt64(info.st_ino)
        )
    }
}

extension ProcessInfo {
    var machineArchitecture: String {
        // Prefer the physical Mac architecture over the current process
        // architecture. Under Rosetta, uname reports x86_64 even though the
        // user is on an Apple Silicon Mac.
        var arm64Supported: Int32 = 0
        var arm64SupportedSize = MemoryLayout<Int32>.size
        if sysctlbyname(
            "hw.optional.arm64",
            &arm64Supported,
            &arm64SupportedSize,
            nil,
            0
        ) == 0,
        arm64Supported == 1 {
            return "arm64"
        }

        var systemInfo = utsname()
        uname(&systemInfo)
        let machineMirror = Mirror(reflecting: systemInfo.machine)
        return machineMirror.children.reduce("") { identifier, element in
            guard let value = element.value as? Int8, value != 0 else {
                return identifier
            }
            return identifier + String(UnicodeScalar(UInt8(value)))
        }
    }
}

enum MachOUtilities {
    static let magicNumbers: Set<UInt32> = [
        0xFEEDFACE, 0xCEFAEDFE,
        0xFEEDFACF, 0xCFFAEDFE,
        0xCAFEBABE, 0xBEBAFECA,
        0xCAFEBABF, 0xBFBAFECA
    ]

    static func isMachOMagic(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        let bytes = [UInt8](data.prefix(4))
        let magic = (UInt32(bytes[0]) << 24)
            | (UInt32(bytes[1]) << 16)
            | (UInt32(bytes[2]) << 8)
            | UInt32(bytes[3])
        return magicNumbers.contains(magic)
    }
}

struct MachOSliceInfo: Equatable {
    let architecture: String
    let size: UInt64
    /// Where the slice starts in a universal binary; 0 in any other.
    var offset: UInt64 = 0
}

enum MachOInspector {
    private enum ByteOrder {
        case big
        case little
    }

    private enum HeaderKind {
        case thin(ByteOrder)
        case fat32(ByteOrder)
        case fat64(ByteOrder)
    }

    static func slices(
        atPath path: String,
        fileSize knownFileSize: UInt64? = nil
    ) -> [MachOSliceInfo]? {
        // Inspect the file that was actually opened. O_NONBLOCK keeps a FIFO
        // swapped in for the path from stalling the open.
        let fd = path.withCString { pointer in
            Darwin.open(
                pointer,
                O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
            )
        }
        guard fd >= 0 else {
            return nil
        }
        defer { close(fd) }
        return slices(ofFileDescriptor: fd, fileSize: knownFileSize)
    }

    /// Reads from the start of the file, whatever the descriptor's position,
    /// and leaves the position alone.
    static func slices(
        ofFileDescriptor fd: Int32,
        fileSize knownFileSize: UInt64? = nil
    ) -> [MachOSliceInfo]? {
        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG)
        else {
            return nil
        }

        let prefix = readStart(of: fd, length: 12)
        guard let kind = headerKind(in: prefix) else {
            return nil
        }

        switch kind {
        case .thin(let order):
            guard prefix.count >= 12,
                  let cpuType = readUInt32(prefix, offset: 4, order: order),
                  let cpuSubtype = readUInt32(prefix, offset: 8, order: order)
            else {
                return nil
            }

            let size = knownFileSize ?? UInt64(info.st_size)

            return [
                MachOSliceInfo(
                    architecture: architectureName(
                        cpuType: cpuType,
                        cpuSubtype: cpuSubtype
                    ),
                    size: size
                )
            ]

        case .fat32(let order), .fat64(let order):
            guard prefix.count >= 8,
                  let count = readUInt32(prefix, offset: 4, order: order),
                  count > 0,
                  count <= 64
            else {
                return nil
            }

            let is64Bit: Bool
            if case .fat64 = kind {
                is64Bit = true
            } else {
                is64Bit = false
            }
            let entrySize = is64Bit ? 32 : 20
            let headerSize = 8 + Int(count) * entrySize

            let header = readStart(of: fd, length: headerSize)
            guard header.count >= headerSize else {
                return nil
            }

            var slices: [MachOSliceInfo] = []
            slices.reserveCapacity(Int(count))

            for index in 0..<Int(count) {
                let base = 8 + index * entrySize
                guard let cpuType = readUInt32(
                    header,
                    offset: base,
                    order: order
                ),
                let cpuSubtype = readUInt32(
                    header,
                    offset: base + 4,
                    order: order
                )
                else {
                    return nil
                }

                let offset: UInt64?
                let size: UInt64?
                if is64Bit {
                    offset = readUInt64(
                        header,
                        offset: base + 8,
                        order: order
                    )
                    size = readUInt64(
                        header,
                        offset: base + 16,
                        order: order
                    )
                } else {
                    offset = readUInt32(
                        header,
                        offset: base + 8,
                        order: order
                    ).map(UInt64.init)
                    size = readUInt32(
                        header,
                        offset: base + 12,
                        order: order
                    ).map(UInt64.init)
                }

                guard let offset, let size else {
                    return nil
                }

                slices.append(
                    MachOSliceInfo(
                        architecture: architectureName(
                            cpuType: cpuType,
                            cpuSubtype: cpuSubtype
                        ),
                        size: size,
                        offset: offset
                    )
                )
            }

            return slices
        }
    }

    static func architectures(
        atPath path: String,
        fileSize: UInt64? = nil
    ) -> [String]? {
        guard let slices = slices(atPath: path, fileSize: fileSize) else {
            return nil
        }
        let architectures = slices.map(\.architecture)
        return architectures.isEmpty ? nil : architectures
    }

    static func architectureSizes(
        atPath path: String,
        fileSize: UInt64? = nil
    ) -> [String: UInt64]? {
        guard let slices = slices(atPath: path, fileSize: fileSize) else {
            return nil
        }

        var result: [String: UInt64] = [:]
        for slice in slices {
            result[slice.architecture, default: 0] += slice.size
        }
        return result.isEmpty ? nil : result
    }

    /// Code macOS starts, or loads into a program.
    struct Image {
        let isProgram: Bool
        let architectures: [String]
    }

    /// Nil for object files, debug symbols, static libraries and anything
    /// else that never runs.
    static func image(atPath path: String) -> Image? {
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        guard let slices = slices(ofFileDescriptor: fd), let first = slices.first,
              first.offset <= UInt64(off_t.max)
        else { return nil }
        let header = readStart(of: fd, length: 16, offset: off_t(first.offset))
        guard case .thin(let order) = headerKind(in: header),
              let type = readUInt32(header, offset: 12, order: order),
              [UInt32(MH_EXECUTE), UInt32(MH_DYLIB), UInt32(MH_BUNDLE)].contains(type)
        else { return nil }
        return Image(isProgram: type == UInt32(MH_EXECUTE), architectures: slices.map(\.architecture))
    }

    /// Whether every architecture in a universal file is code. Those in a
    /// universal static library are archives, which stay as they are.
    static func holdsOnlyCode(atPath path: String) -> Bool {
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard let slices = slices(ofFileDescriptor: fd) else { return false }
        return slices.allSatisfy { slice in
            guard slice.offset <= UInt64(off_t.max),
                  case .thin = headerKind(in: readStart(of: fd, length: 4, offset: off_t(slice.offset)))
            else { return false }
            return true
        }
    }

    enum ExtractionResult: Equatable {
        case extracted
        /// The slice isn't a Mach-O file, such as one of a universal static
        /// library, so nothing was written.
        case notMachO
        case failed
    }

    /// Writes one architecture of a universal binary to `destinationFD`: the
    /// slice's own bytes, exactly as `lipo -thin` would. The system's `lipo`
    /// isn't used because it only forwards to Xcode or the Command Line
    /// Tools, which most Macs don't have, and Archify Helper must never run
    /// a tool from a folder that others may be able to change.
    static func extractSlice(
        _ architecture: String,
        from sourceFD: Int32,
        to destinationFD: Int32
    ) -> ExtractionResult {
        var info = stat()
        guard fstat(sourceFD, &info) == 0,
              let slices = slices(ofFileDescriptor: sourceFD),
              slices.count > 1,
              let slice = slices.first(where: { $0.architecture == architecture })
        else {
            return .failed
        }
        // Never trust the header: the slice must lie inside the file.
        let fileSize = UInt64(info.st_size)
        guard slice.size >= 4,
              slice.offset > 0,
              slice.offset <= fileSize,
              slice.size <= fileSize - slice.offset
        else {
            return .failed
        }

        let bufferSize = 1024 * 1024
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 16)
        defer { buffer.deallocate() }
        var copied: UInt64 = 0
        while copied < slice.size {
            let wanted = Int(min(UInt64(bufferSize), slice.size - copied))
            var filled = 0
            while filled < wanted {
                let count = pread(
                    sourceFD,
                    buffer + filled,
                    wanted - filled,
                    off_t(slice.offset + copied) + off_t(filled)
                )
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return .failed }
                filled += count
            }
            if copied == 0 {
                switch headerKind(in: Data(bytes: buffer, count: 4)) {
                case .thin: break
                default: return .notMachO
                }
            }
            var written = 0
            while written < wanted {
                let count = pwrite(
                    destinationFD,
                    buffer + written,
                    wanted - written,
                    off_t(copied) + off_t(written)
                )
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return .failed }
                written += count
            }
            copied += UInt64(wanted)
        }
        return .extracted
    }

    /// Up to `length` bytes from the start of the file, or from `offset`.
    private static func readStart(of fd: Int32, length: Int, offset: off_t = 0) -> Data {
        var bytes = [UInt8](repeating: 0, count: length)
        var filled = 0
        while filled < length {
            let count = bytes.withUnsafeMutableBytes {
                pread(fd, $0.baseAddress! + filled, length - filled, offset + off_t(filled))
            }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { break }
            filled += count
        }
        return Data(bytes.prefix(filled))
    }

    private static func headerKind(in data: Data) -> HeaderKind? {
        guard data.count >= 4 else { return nil }
        let bytes = [UInt8](data.prefix(4))

        switch bytes {
        case [0xFE, 0xED, 0xFA, 0xCE],
             [0xFE, 0xED, 0xFA, 0xCF]:
            return .thin(.big)
        case [0xCE, 0xFA, 0xED, 0xFE],
             [0xCF, 0xFA, 0xED, 0xFE]:
            return .thin(.little)
        case [0xCA, 0xFE, 0xBA, 0xBE]:
            return .fat32(.big)
        case [0xBE, 0xBA, 0xFE, 0xCA]:
            return .fat32(.little)
        case [0xCA, 0xFE, 0xBA, 0xBF]:
            return .fat64(.big)
        case [0xBF, 0xBA, 0xFE, 0xCA]:
            return .fat64(.little)
        default:
            return nil
        }
    }

    private static func architectureName(
        cpuType: UInt32,
        cpuSubtype: UInt32
    ) -> String {
        let subtype = cpuSubtype & 0x00FF_FFFF

        switch cpuType {
        case 7:
            return "i386"
        case 0x0100_0007:
            switch subtype {
            case 3:
                return "x86_64"
            case 8:
                return "x86_64h"
            default:
                return "x86_64_subtype_\(subtype)"
            }
        case 12:
            return "arm"
        case 0x0100_000C:
            switch subtype {
            case 0, 1:
                return "arm64"
            case 2:
                return "arm64e"
            case 12:
                return "arm64e.x1"
            default:
                return "arm64_subtype_\(subtype)"
            }
        case 0x0200_000C:
            return "arm64_32"
        case 18:
            return "ppc"
        case 0x0100_0012:
            return "ppc64"
        default:
            return "cpu_\(cpuType)_subtype_\(subtype)"
        }
    }

    private static func readUInt32(
        _ data: Data,
        offset: Int,
        order: ByteOrder
    ) -> UInt32? {
        guard offset >= 0, offset + 4 <= data.count else {
            return nil
        }
        let bytes = [UInt8](data[offset..<(offset + 4)])
        switch order {
        case .big:
            return (UInt32(bytes[0]) << 24)
                | (UInt32(bytes[1]) << 16)
                | (UInt32(bytes[2]) << 8)
                | UInt32(bytes[3])
        case .little:
            return UInt32(bytes[0])
                | (UInt32(bytes[1]) << 8)
                | (UInt32(bytes[2]) << 16)
                | (UInt32(bytes[3]) << 24)
        }
    }

    private static func readUInt64(
        _ data: Data,
        offset: Int,
        order: ByteOrder
    ) -> UInt64? {
        guard offset >= 0, offset + 8 <= data.count else {
            return nil
        }
        let bytes = [UInt8](data[offset..<(offset + 8)])

        switch order {
        case .big:
            return bytes.reduce(UInt64(0)) {
                ($0 << 8) | UInt64($1)
            }
        case .little:
            return bytes.reversed().reduce(UInt64(0)) {
                ($0 << 8) | UInt64($1)
            }
        }
    }
}

enum ArchitectureUtilities {
    static func appType(for architectures: [String], hostArchitecture: String) -> String {
        guard !architectures.isEmpty else { return "Unknown" }
        guard architectures.count == 1, let architecture = architectures.first else {
            return "Universal"
        }

        if architecture == hostArchitecture {
            return "Native"
        }

        switch architecture {
        case "x86_64", "x86_64h", "i386":
            return "Intel"
        case "arm64", "arm64e", "arm64e.x1":
            return "Apple Silicon"
        default:
            return "Other"
        }
    }

    static func preferredSlice(from architectures: [String], targetArchitecture: String) -> String? {
        guard architectures.count > 1 else { return nil }

        if architectures.contains(targetArchitecture) {
            return targetArchitecture
        }

        if targetArchitecture == "arm64", architectures.contains("arm64e") {
            return "arm64e"
        }

        if targetArchitecture == "arm64",
           architectures.contains("arm64e.x1") {
            return "arm64e.x1"
        }

        if targetArchitecture == "arm64e", architectures.contains("arm64") {
            return "arm64"
        }

        if targetArchitecture == "arm64e",
           architectures.contains("arm64e.x1") {
            return "arm64e.x1"
        }

        if targetArchitecture == "x86_64",
           architectures.contains("x86_64h") {
            return "x86_64h"
        }

        return nil
    }

    /// The code to keep in a whole app, or nil when nothing can be removed:
    /// a program, library or plug-in in it lacks the kind the others would
    /// keep. A program and what it loads need the same kind, so the choice
    /// is made once for the app, never file by file.
    static func keptArchitecture(for images: [MachOInspector.Image], target: String) -> String? {
        func isApple(_ image: MachOInspector.Image) -> Bool {
            image.architectures.contains { $0.hasPrefix("arm64") && $0 != "arm64_32" }
        }
        func isIntel(_ image: MachOInspector.Image) -> Bool {
            image.architectures.contains { $0 == "x86_64" || $0 == "x86_64h" }
        }
        // macOS can't run i386 or PowerPC code, so it doesn't count.
        let images = images.filter { isApple($0) || isIntel($0) }
        let programs = images.filter(\.isProgram)
        let wantsApple = target.hasPrefix("arm64")
        let has = wantsApple ? isApple : isIntel
        // An app only for the other kind of Mac keeps that kind throughout.
        let isForOther = !images.isEmpty && !(programs.isEmpty ? images : programs).contains(where: has)
        guard images.allSatisfy(isForOther ? (wantsApple ? isIntel : isApple) : has) else { return nil }
        let target = !isForOther ? target : wantsApple ? "x86_64" : "arm64"
        // Which of the kind each program would keep. A program can't load a
        // library that lacks it, and nothing shows who loads what, so all of
        // the app has to have the same one.
        let kept = Set((programs.isEmpty ? images : programs).compactMap {
            preferredSlice(from: $0.architectures + ["none"], targetArchitecture: target)
        })
        guard kept.count < 2 else { return nil }
        let choice = kept.first ?? target
        // Intel code for newer processors also loads the general kind.
        return images.allSatisfy { image in
            image.architectures.contains(choice) || choice == "x86_64h" && image.architectures.contains("x86_64")
        } ? choice : nil
    }

    /// `keptArchitecture` for the files of an app.
    static func keptArchitecture(forFiles paths: [String], target: String) -> String? {
        let lock = NSLock()
        var images: [MachOInspector.Image] = []
        // A few hundred at a time, so each step is worth a thread.
        let step = 256
        DispatchQueue.concurrentPerform(iterations: (paths.count + step - 1) / step) { index in
            let found = paths[(index * step)..<min((index + 1) * step, paths.count)]
                .compactMap(MachOInspector.image)
            guard !found.isEmpty else { return }
            lock.lock()
            images += found
            lock.unlock()
        }
        return keptArchitecture(for: images, target: target)
    }

    static func executableSupportsHost(
        architectures: [String],
        hostArchitecture: String
    ) -> Bool {
        architectures.contains(hostArchitecture)
    }

    static func removableSize(
        architectureSizes: [String: UInt64],
        targetArchitecture: String
    ) -> UInt64 {
        guard let keptArchitecture = preferredSlice(
            from: Array(architectureSizes.keys),
            targetArchitecture: targetArchitecture
        ) else {
            return 0
        }

        return architectureSizes
            .filter { $0.key != keptArchitecture }
            .reduce(0) { $0 + $1.value }
    }
}

enum HelperVersionUtilities {
    static func isNumericBundleVersion(_ version: String) -> Bool {
        let components = version.split(separator: ".", omittingEmptySubsequences: false)
        return !components.isEmpty
            && components.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
    }

    static func needsRefresh(installedVersion: String?, bundledVersion: String?) -> Bool {
        guard let bundledVersion,
              isNumericBundleVersion(bundledVersion),
              let installedVersion,
              isNumericBundleVersion(installedVersion)
        else {
            return true
        }

        return installedVersion.compare(bundledVersion, options: .numeric) == .orderedAscending
    }
}

enum StorageUtilities {
    static func savedSpace(originalSize: UInt64, newSize: UInt64) -> UInt64 {
        originalSize > newSize ? originalSize - newSize : 0
    }

    static func savedPercentage(
        originalSize: UInt64,
        newSize: UInt64
    ) -> Double {
        guard originalSize > 0, originalSize > newSize else {
            return 0
        }
        return Double(originalSize - newSize)
            / Double(originalSize)
            * 100
    }
}

/// Apps that Optimize Apps changed in place, so that an app that has since
/// updated itself, and with that put back the code for other Macs, can be
/// pointed out. Stored only on this Mac, in Archify's preferences.
struct OptimizationHistory {
    struct Update: Equatable {
        let path: String
        let previousVersion: String?
        let currentVersion: String?
    }

    private static let key = "OptimizedApps"
    /// Records are read, changed and stored as one step, so a check that was
    /// under way never brings back what someone had forgotten.
    private static let lock = NSRecursiveLock()
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func record(_ appPath: String) {
        guard let bundleID = Self.bundleID(of: appPath) else { return }
        change {
            $0[appPath] = [
                "bundleID": bundleID,
                "version": Self.version(of: appPath) ?? "",
                "build": Self.build(of: appPath) ?? ""
            ]
        }
    }

    private func change(_ update: (inout [String: [String: String]]) -> Void) {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        var records = storedRecords()
        update(&records)
        defaults.set(records, forKey: Self.key)
    }

    /// Paths of optimized apps that are still there, sorted. An app
    /// replaced by a different one at the same path is not included.
    func optimizedApps() -> [String] {
        currentRecords()
            .filter { path, record in
                guard let identifier = Self.bundleID(of: path) else { return false }
                return record["bundleID"] == identifier
            }
            .keys
            .sorted()
    }

    /// Optimized apps whose version changed since, sorted: only an update
    /// brings back what optimizing removed. An app that kept code because
    /// removing it would break its signature, or whose files didn't
    /// compress, is not reported again and again.
    func updatedApps() -> [String] {
        updates(among: optimizedApps()).map(\.path)
    }

    /// Previously optimized apps among `scannedPaths` whose version changed
    /// since, from the apps that have removable code again. An app replaced
    /// by a different one at the same path is not included. Records of apps
    /// that are gone are dropped.
    func updates(among scannedPaths: [String]) -> [Update] {
        let records = currentRecords()
        return scannedPaths.compactMap { path in
            guard let record = records[path], let identifier = Self.bundleID(of: path),
                  record["bundleID"] == identifier
            else {
                return nil
            }
            let previous = record["version"].flatMap { $0.isEmpty ? nil : $0 }
            let current = Self.version(of: path)
            // Archify 1.7 didn't write down the build.
            let build = Self.build(of: path)
            let isNewBuild = record["build"].map { $0 != build ?? "" } ?? false
            // It may have been forgotten since.
            guard previous != current || isNewBuild, storedRecords()[path] != nil else { return nil }
            guard previous == current, let version = current, let old = record["build"], let build else {
                return Update(path: path, previousVersion: previous, currentVersion: current)
            }
            return Update(path: path, previousVersion: "\(version) (\(old))", currentVersion: "\(version) (\(build))")
        }
    }

    var isEmpty: Bool {
        storedRecords().isEmpty
    }

    static let wasForgotten = Notification.Name("ArchifyOptimizedAppsWereForgotten")

    /// Call on the main thread.
    func forgetAll() {
        Self.lock.lock()
        defaults.removeObject(forKey: Self.key)
        Self.lock.unlock()
        NotificationCenter.default.post(name: Self.wasForgotten, object: nil)
    }

    /// Stored records, after dropping those of apps that are gone.
    private func currentRecords() -> [String: [String: String]] {
        let records = storedRecords()
        let missing = Set(records.keys.filter {
            !FileManager.default.fileExists(atPath: $0)
        })
        // Only what is still stored: some of it may have been forgotten.
        if !missing.isEmpty { change { $0 = $0.filter { !missing.contains($0.key) } } }
        return records.filter { !missing.contains($0.key) }
    }

    private func storedRecords() -> [String: [String: String]] {
        defaults.dictionary(forKey: Self.key) as? [String: [String: String]] ?? [:]
    }

    private static func infoValue(_ key: String, of appPath: String) -> String? {
        let path = (appPath as NSString)
            .appendingPathComponent("Contents/Info.plist")
        // Apps can be changed by others: read only a regular file of
        // reasonable size, and never wait on a FIFO in its place.
        let fd = path.withCString {
            Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              info.st_size <= 4 * 1024 * 1024
        else {
            return nil
        }
        guard let data = try? handle.readToEnd(),
              let plist = try? PropertyListSerialization.propertyList(
                from: data,
                format: nil
              ) as? [String: Any]
        else {
            return nil
        }
        return plist[key] as? String
    }

    private static func bundleID(of appPath: String) -> String? {
        guard let identifier = infoValue("CFBundleIdentifier", of: appPath),
              !identifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return identifier
    }

    private static func build(of appPath: String) -> String? { infoValue("CFBundleVersion", of: appPath) }

    private static func version(of appPath: String) -> String? {
        infoValue("CFBundleShortVersionString", of: appPath)
            ?? infoValue("CFBundleVersion", of: appPath)
    }
}

/// Pause, resume, and cancel for long-running work. Every change Archify
/// makes to an app is all-or-nothing, so pausing and canceling take effect
/// between items: the item in progress always finishes.
///
/// Background loops call `checkpoint()`, which blocks while paused.
/// Main-thread step chains call `proceed(_:orStop:)`, which holds the next
/// step until `resume()`. Control methods are called on the main thread.
final class RunControl: ObservableObject {
    enum State: Equatable {
        case idle
        case running
        case paused
        /// Canceled; the item in progress is finishing.
        case stopping
    }

    @Published private(set) var state: State = .idle

    /// A control that never runs, for views that show no controls.
    static let inactive = RunControl()

    private let condition = NSCondition()
    private var paused = false
    private var canceled = false
    private var heldStep: (() -> Void)?

    var isCanceled: Bool {
        condition.lock()
        defer { condition.unlock() }
        return canceled
    }

    func begin() {
        condition.lock()
        paused = false
        canceled = false
        condition.unlock()
        heldStep = nil
        state = .running
    }

    func finish() {
        condition.lock()
        paused = false
        condition.broadcast()
        condition.unlock()
        heldStep = nil
        state = .idle
    }

    func pause() {
        guard state == .running else { return }
        condition.lock()
        paused = true
        condition.unlock()
        state = .paused
    }

    func resume() {
        guard state == .paused else { return }
        condition.lock()
        paused = false
        condition.broadcast()
        condition.unlock()
        state = .running
        releaseHeldStep()
    }

    func cancel() {
        guard state == .running || state == .paused else { return }
        condition.lock()
        canceled = true
        paused = false
        condition.broadcast()
        condition.unlock()
        state = .stopping
        releaseHeldStep()
    }

    /// For background loops: waits while paused. Returns false once
    /// canceled, meaning the loop should stop before its next item.
    func checkpoint() -> Bool {
        condition.lock()
        defer { condition.unlock() }
        while paused && !canceled {
            condition.wait()
        }
        return !canceled
    }

    /// For main-thread step chains: runs `next` now, holds it until
    /// `resume()` while paused, or runs `stop` instead once canceled.
    func proceed(_ next: @escaping () -> Void, orStop stop: @escaping () -> Void) {
        condition.lock()
        let isCanceled = canceled
        let isPaused = paused
        condition.unlock()

        if isCanceled {
            stop()
        } else if isPaused {
            heldStep = { [weak self] in self?.proceed(next, orStop: stop) }
        } else {
            next()
        }
    }

    private func releaseHeldStep() {
        let step = heldStep
        heldStep = nil
        step?()
    }
}

/// Which items of a list are selected, for the box that selects all of them.
struct ListSelection: Equatable {
    /// What can be selected.
    let all: Set<String>
    /// What Select All leaves out until the person asks for it too.
    let careful: Set<String>
    let selected: Set<String>

    enum State { case none, some, all }

    var state: State { selected.isEmpty ? .none : selected.isSuperset(of: all) ? .all : .some }
    private var usual: Set<String> { all.subtracting(careful) }
    /// Left out by Select All, with the rest selected.
    var leftOut: Set<String> { selected.isSuperset(of: usual) ? all.intersection(careful).subtracting(selected) : [] }

    /// What the box for all of them selects next. What was left out doesn't
    /// keep it from clearing the list.
    var toggled: Set<String> { !selected.isEmpty && selected.isSuperset(of: usual) ? [] : selected.union(usual) }
}

/// Work that shows for how long it has been going on.
protocol TimedWork {
    var started: Date { get }
    func status(at date: Date) -> String
}

extension TimedWork {
    func elapsed(at date: Date) -> String {
        let seconds = max(0, Int(date.timeIntervalSince(started)))
        return seconds < 60 ? "\(seconds) s" : "\(seconds / 60) min \(seconds % 60) s"
    }
}

/// A search that can't tell how much is left.
struct SearchWork: TimedWork, Equatable {
    let started: Date
    func status(at date: Date) -> String { "\(elapsed(at: date)) so far." }
}

/// How far moving to the Trash, or deleting from it, is.
struct TrashWork: TimedWork, Equatable {
    enum Step: Equatable { case quitting, checking, moving, deleting }

    var step: Step
    var name = ""
    /// The items that are done, whether or not they could be moved.
    var finished = 0
    var count: Int
    /// What has moved so far.
    var size: UInt64 = 0
    /// What is deleted of the item it is on, which can have many files.
    var files = 0
    var fileCount = 0
    var started: Date

    var title: String {
        switch step {
        case .quitting: return "Waiting for open apps to quit…"
        case .checking: return "Checking that nothing changed…"
        case .moving, .deleting: return count > 1 ? "\(name) (\(min(finished + 1, count).formatted()) of \(count.formatted()))" : name
        }
    }

    /// Nil while there is nothing to measure.
    var fraction: Double? {
        let part = fileCount > 0 ? min(1, Double(files) / Double(fileCount)) : 0
        let done = Double(finished) + part
        // One item moves in one go.
        guard count > 0, done > 0 || (step == .moving && count > 1) || fileCount > 0 else { return nil }
        return min(1, done / Double(count))
    }

    func status(at date: Date) -> String {
        (fileCount > 1 ? "\(min(files, fileCount).formatted()) of \(fileCount.formatted()) files and folders, " : "") + "\(elapsed(at: date)) so far."
    }

    /// As a part of more moves, one after another.
    func following(_ finished: Int, size: UInt64, of count: Int, since started: Date) -> TrashWork {
        var work = self
        work.finished += finished
        work.size += size
        work.count = count
        work.started = started
        return work
    }
}

/// Brings updates from a background queue to the main thread, a few a second
/// as each one draws the page again. The newest one always arrives.
final class LatestUpdate<Value> {
    private let interval: TimeInterval
    private let deliver: (Value) -> Void
    private let lock = NSLock()
    private var newest: Value?
    private var isWaiting = false
    private var isOver = false
    private var last = Date.distantPast

    init(every interval: TimeInterval = 0.2, deliver: @escaping (Value) -> Void) {
        self.interval = interval
        self.deliver = deliver
    }

    func post(_ value: Value) {
        lock.lock()
        defer { lock.unlock() }
        newest = value
        guard !isWaiting, !isOver else { return }
        isWaiting = true
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, interval - Date().timeIntervalSince(last)), execute: send)
    }

    /// Nothing arrives after this. Called on the main thread.
    func end() {
        lock.lock()
        isOver = true
        lock.unlock()
    }

    private func send() {
        lock.lock()
        let value = isOver ? nil : newest
        newest = nil
        isWaiting = false
        last = Date()
        lock.unlock()
        if let value { deliver(value) }
    }
}

/// Where a run of Optimize Apps is, for the pages that show it.
struct OptimizeWork: TimedWork, Equatable {
    enum Step: Equatable {
        case removingCode
        case compressing
    }

    let app: String
    let number: Int
    let count: Int
    var step: Step
    let started: Date

    var title: String { count > 1 ? "\(app) (\(number) of \(count))" : app }

    /// What is happening and for how long. One large app can take minutes, and
    /// nothing else on the page changes until it is done.
    func status(at date: Date) -> String {
        let seconds = date.timeIntervalSince(started), time = elapsed(at: date)
        let doing = step == .removingCode ? "Removing code your Mac doesn't need" : "Compressing"
        return "\(doing), \(time) so far." + (seconds >= 20 ? " Large apps can take a few minutes." : "")
    }

    /// How much of the run is done. Apps count by their size, as large ones
    /// take longer. `halfway` adds half of the next one, for an app that is
    /// done with the first of its two steps.
    static func fraction(of sizes: [UInt64], finished: Int, halfway: Bool = false) -> Double {
        let sizes = sizes.map { Double(max($0, 1)) }
        let total = sizes.reduce(0, +)
        guard total > 0 else { return 0 }
        var done = sizes.prefix(finished).reduce(0, +)
        if halfway, finished < sizes.count { done += sizes[finished] / 2 }
        return min(1, done / total)
    }
}
