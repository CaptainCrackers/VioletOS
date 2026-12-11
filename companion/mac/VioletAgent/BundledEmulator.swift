// Discovery, read-only manifest validation, per-profile Application Support disk storage,
// and QEMU command construction for the bundled VioletOS AArch64 emulator.
// Foundation + CryptoKit + CommonCrypto only so Tests/BundledEmulatorHost.swift runs it directly.
import CommonCrypto
import CryptoKit
import Darwin
import Foundation
import Security

enum EmulatorAccelerator: String, Codable, Equatable, CaseIterable {
    case hvf
    case tcg

    var displayName: String {
        switch self {
        case .hvf: return "HVF"
        case .tcg: return "TCG"
        }
    }

    var description: String {
        switch self {
        case .hvf: return "HVF (Apple Hypervisor)"
        case .tcg: return "TCG (Software Emulation)"
        }
    }
}

enum EmulatorAccelPolicy: String, Codable, Equatable, CaseIterable {
    case auto
    case hvf
    case tcg

    static let defaultsKey = "emulatorAccelerator"
    static let envKey = "VIOLET_EMULATOR_ACCEL"

    var displayName: String {
        switch self {
        case .auto: return "Auto (HVF)"
        case .hvf: return "Force HVF"
        case .tcg: return "Force TCG"
        }
    }

    static func parse(_ raw: String?) -> EmulatorAccelPolicy? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty else {
            return nil
        }
        return EmulatorAccelPolicy(rawValue: trimmed)
    }

    static func resolvePolicy(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        defaults: UserDefaults? = nil
    ) -> EmulatorAccelPolicy {
        if let envPolicy = parse(environment[envKey]) {
            return envPolicy
        }
        if let defPolicy = parse(defaults?.string(forKey: defaultsKey)) {
            return defPolicy
        }
        return .auto
    }
}

enum EmulatorHVFPreflight {
    struct Result: Equatable {
        let supported: Bool
        let reason: String?
    }

    static var isHostHypervisorSupported: Bool {
        #if arch(arm64)
        var val: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.hv_support", &val, &size, nil, 0) == 0 else {
            return false
        }
        return val == 1
        #else
        return false
        #endif
    }

    static func hasHypervisorEntitlement(binaryURL: URL) -> Result {
        var staticCode: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(binaryURL as CFURL, SecCSFlags(), &staticCode)
        guard createStatus == errSecSuccess, let code = staticCode else {
            return Result(
                supported: false,
                reason: "Unable to inspect QEMU code signature (OSStatus \(createStatus))."
            )
        }

        // Strict offline validation only (never trigger network OCSP/Gatekeeper checks).
        let localFlags = SecCSFlags(rawValue: kSecCSBasicValidateOnly)
        let validStatus = SecStaticCodeCheckValidity(code, localFlags, nil)
        guard validStatus == errSecSuccess else {
            return Result(
                supported: false,
                reason: "QEMU binary code signature check failed (OSStatus \(validStatus))."
            )
        }

        var infoCF: CFDictionary?
        let infoStatus = SecCodeCopySigningInformation(
            code,
            SecCSFlags(rawValue: kSecCSSigningInformation),
            &infoCF
        )
        guard infoStatus == errSecSuccess,
              let info = infoCF as? [String: Any] else {
            return Result(
                supported: false,
                reason: "Unable to read QEMU signing information (OSStatus \(infoStatus))."
            )
        }

        let ents = info[kSecCodeInfoEntitlementsDict as String] as? [String: Any]
        guard (ents?["com.apple.security.hypervisor"] as? Bool) == true else {
            return Result(
                supported: false,
                reason: "QEMU binary lacks com.apple.security.hypervisor entitlement."
            )
        }
        return Result(supported: true, reason: nil)
    }

    static func check(qemuBinary: URL) -> Result {
        #if !arch(arm64)
        return Result(supported: false, reason: "Apple Hypervisor (HVF) requires Apple Silicon (arm64).")
        #else
        guard isHostHypervisorSupported else {
            return Result(supported: false, reason: "Apple Hypervisor (kern.hv_support) is unavailable on this Mac.")
        }
        return hasHypervisorEntitlement(binaryURL: qemuBinary)
        #endif
    }
}

final class EmulatorHVFStore {
    struct Fingerprint: Codable, Equatable {
        let qemuBinarySha256: String
        let imageSha256: String
        let initfsSha256: String
        let macOSBuild: String
        let cores: Int
    }

    enum FailureKind: String, Codable, Equatable {
        case hypervisorExit = "hypervisor_exit"
        case bootRefusal = "boot_refusal"
        case watchdogTimeout = "watchdog_timeout"
        case bootFailure = "boot_failure"
    }

    struct State: Codable, Equatable {
        var schemaVersion: Int = 1
        var fingerprint: Fingerprint
        var healthyConfirmed: Bool = false
        var consecutiveFailures: Int = 0
        var disabledForFingerprint: Bool = false
        var lastFailureKind: FailureKind? = nil
        var lastFailureReason: String? = nil
        var lastFailureAt: Date? = nil
        var lastHealthyAt: Date? = nil
    }

    let supportDirectory: URL
    var emulatorDirectory: URL { supportDirectory.appendingPathComponent("emulator", isDirectory: true) }
    var stateURL: URL { emulatorDirectory.appendingPathComponent("hvf-state.json") }

    private let lock = NSLock()
    private static var digestMemo: [String: (size: UInt64, mtimeNs: Int64, sha256: String)] = [:]
    private static let digestMemoLock = NSLock()
    private static let decoder: JSONDecoder = {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return dec
    }()
    private static let encoder: JSONEncoder = {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        return enc
    }()

    init(supportDirectory: URL) {
        self.supportDirectory = supportDirectory.standardizedFileURL
    }

    static func currentMacOSBuild() -> String {
        var size = 0
        if sysctlbyname("kern.osversion", nil, &size, nil, 0) == 0, size > 1 {
            var buf = [CChar](repeating: 0, count: size)
            if sysctlbyname("kern.osversion", &buf, &size, nil, 0) == 0 {
                let s = String(cString: buf).trimmingCharacters(in: .whitespacesAndNewlines)
                if !s.isEmpty { return s }
            }
        }
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    static func sha256Memoized(at url: URL) -> String {
        let path = url.standardizedFileURL.path
        var st = stat()
        guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            return ""
        }
        let size = UInt64(max(0, st.st_size))
        let mtimeNs = Int64(st.st_mtimespec.tv_sec) &* 1_000_000_000 &+ Int64(st.st_mtimespec.tv_nsec)

        digestMemoLock.lock()
        if let cached = digestMemo[path], cached.size == size, cached.mtimeNs == mtimeNs {
            digestMemoLock.unlock()
            return cached.sha256
        }
        digestMemoLock.unlock()

        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return "" }
        let hex = Data(SHA256.hash(data: data)).map { String(format: "%02x", $0) }.joined()
        digestMemoLock.lock()
        digestMemo[path] = (size: size, mtimeNs: mtimeNs, sha256: hex)
        digestMemoLock.unlock()
        return hex
    }

    static func makeFingerprint(
        qemuBinary: URL,
        imageBinary: URL,
        initfs: URL,
        cores: Int,
        manifestDigests: [String: String]? = nil,
        usesStockImageDigests: Bool = false
    ) -> Fingerprint {
        let qemuSha = sha256Memoized(at: qemuBinary)
        let imgSha = (usesStockImageDigests ? manifestDigests?["image"] : nil) ?? sha256Memoized(at: imageBinary)
        let initSha = (usesStockImageDigests ? manifestDigests?["initfs"] : nil) ?? sha256Memoized(at: initfs)
        return Fingerprint(
            qemuBinarySha256: qemuSha,
            imageSha256: imgSha,
            initfsSha256: initSha,
            macOSBuild: currentMacOSBuild(),
            cores: max(1, cores)
        )
    }

    func loadState() -> State? {
        lock.lock()
        defer { lock.unlock() }
        return loadStateLocked()
    }

    func shouldSkipHVF(for fingerprint: Fingerprint) -> (skip: Bool, reason: String?) {
        lock.lock()
        defer { lock.unlock() }
        guard let st = loadStateLocked(),
              st.schemaVersion == 1,
              st.fingerprint == fingerprint else {
            return (false, nil)
        }
        if st.disabledForFingerprint && !st.healthyConfirmed {
            let reason = st.lastFailureReason ?? "Previous HVF boot failed for this configuration."
            return (true, reason)
        }
        return (false, nil)
    }

    func recordHealthy(fingerprint: Fingerprint) {
        lock.lock()
        defer { lock.unlock() }
        let next = State(
            schemaVersion: 1,
            fingerprint: fingerprint,
            healthyConfirmed: true,
            consecutiveFailures: 0,
            disabledForFingerprint: false,
            lastFailureKind: nil,
            lastFailureReason: nil,
            lastFailureAt: nil,
            lastHealthyAt: Date()
        )
        try? saveStateLocked(next)
    }

    func recordFailure(
        fingerprint: Fingerprint,
        kind: FailureKind,
        reason: String,
        isOverridePendingVerify: Bool
    ) {
        lock.lock()
        defer { lock.unlock() }
        let existing = loadStateLocked()
        var st: State
        if let existing, existing.schemaVersion == 1, existing.fingerprint == fingerprint {
            st = existing
        } else {
            st = State(schemaVersion: 1, fingerprint: fingerprint)
        }
        st.consecutiveFailures += 1
        st.lastFailureKind = kind
        st.lastFailureReason = reason
        st.lastFailureAt = Date()

        // Never permanently blacklist HVF for an unverified os/override failure (except hard hypervisor exit),
        // and require 2 consecutive failures for transient timeouts/runtime failures unless previously unconfirmed exit.
        if kind == .hypervisorExit {
            if !st.healthyConfirmed || st.consecutiveFailures >= 2 {
                st.disabledForFingerprint = true
            }
        } else if !isOverridePendingVerify && !st.healthyConfirmed && st.consecutiveFailures >= 2 {
            st.disabledForFingerprint = true
        }
        try? saveStateLocked(st)
    }

    func clearTransientFailure() {
        lock.lock()
        defer { lock.unlock() }
        guard var st = loadStateLocked() else { return }
        if !st.healthyConfirmed && st.lastFailureKind != .hypervisorExit {
            st.consecutiveFailures = 0
            st.disabledForFingerprint = false
            st.lastFailureKind = nil
            st.lastFailureReason = nil
            try? saveStateLocked(st)
        }
    }

    func clear() {
        lock.lock()
        defer { lock.unlock() }
        _ = Darwin.unlink(stateURL.path)
    }

    private func loadStateLocked() -> State? {
        var st = stat()
        guard lstat(stateURL.path, &st) == 0 else { return nil }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            // Reject symlinks or non-regular files at stateURL.
            return nil
        }
        let fd = Darwin.open(stateURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var fSt = stat()
        guard fstat(fd, &fSt) == 0,
              (fSt.st_mode & S_IFMT) == S_IFREG,
              fSt.st_size > 0,
              fSt.st_size <= 256 * 1024 else {
            return nil
        }
        var data = Data(count: Int(fSt.st_size))
        let n = data.withUnsafeMutableBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            var total = 0
            while total < raw.count {
                let got = Darwin.read(fd, base.advanced(by: total), raw.count - total)
                if got > 0 { total += got }
                else if got < 0 && errno == EINTR { continue }
                else { break }
            }
            return total
        }
        guard n == data.count else { return nil }
        return try? Self.decoder.decode(State.self, from: data)
    }

    private func saveStateLocked(_ state: State) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: emulatorDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var dirSt = stat()
        guard lstat(emulatorDirectory.path, &dirSt) == 0, (dirSt.st_mode & S_IFMT) == S_IFDIR else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let data = try Self.encoder.encode(state)
        let tmp = emulatorDirectory.appendingPathComponent(".hvf-state.\(UUID().uuidString).tmp")
        let fd = Darwin.open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var writtenOK = false
        defer {
            Darwin.close(fd)
            if !writtenOK {
                _ = Darwin.unlink(tmp.path)
            }
        }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var off = 0
            while off < raw.count {
                let n = Darwin.write(fd, base.advanced(by: off), raw.count - off)
                if n > 0 { off += n }
                else if n < 0 && errno == EINTR { continue }
                else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
        }
        if Darwin.rename(tmp.path, stateURL.path) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        writtenOK = true
    }
}

struct BundledEmulatorManifest: Codable, Equatable {
    var schemaVersion: Int
    var arch: String
    var qemuBinary: String
    var qemuShareDir: String?
    var imageDir: String
    var imagePlan: String
    var initfs: String
    var machine: String
    var cpu: String
    var accel: String?
    var cores: Int
    var memory: String
    var version: String?
    var sha256: [String: String]?
}

struct EmulatorImagePlan: Codable, Equatable {
    struct Verified: Codable, Equatable {
        var version: Int?
        var kernel: [UInt64]?
        var root: [UInt64]?
        var apps: [UInt64]?

        init(
            version: Int? = nil,
            kernel: [UInt64]? = nil,
            root: [UInt64]? = nil,
            apps: [UInt64]? = nil
        ) {
            self.version = version
            self.kernel = kernel
            self.root = root
            self.apps = apps
        }
    }

    var board: String?
    var image: String
    var load: UInt64
    var entry: UInt64
    var cores: Int?
    var verified: Verified?

    init(
        board: String? = nil,
        image: String,
        load: UInt64,
        entry: UInt64,
        cores: Int? = nil,
        verified: Verified? = nil
    ) {
        self.board = board
        self.image = image
        self.load = load
        self.entry = entry
        self.cores = cores
        self.verified = verified
    }

    var verifiedAppsBound: Bool {
        verified?.apps != nil
    }
}

struct BundledEmulatorSource: Equatable {
    let root: URL
    let manifest: BundledEmulatorManifest
    let plan: EmulatorImagePlan
    let qemuBinary: URL
    let qemuShareDir: URL?
    let imageBinary: URL
    let initfs: URL
    let rollbackFloor: Int?

    var supervisorBinary: URL? {
        Self.locateSupervisor(relativeToQemuBinary: qemuBinary)
    }

    static func locateSupervisor(
        relativeToQemuBinary qemuBinary: URL? = nil,
        bundleURL: URL = Bundle.main.bundleURL
    ) -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = []
        if let qemuBinary {
            candidates.append(
                qemuBinary.deletingLastPathComponent()
                    .deletingLastPathComponent()
                    .appendingPathComponent("emulator-supervisor")
            )
        }
        candidates.append(bundleURL.appendingPathComponent("Contents/Helpers/emulator-supervisor"))
        return candidates.first { fm.isExecutableFile(atPath: $0.path) }
    }

    private static let cachedDefault: BundledEmulatorSource? = discoverUncached(
        bundleResourceURL: Bundle.main.resourceURL,
        environment: ProcessInfo.processInfo.environment
    )

    /// Cached default discovery (avoids repeated disk reads / JSON decoding on every SwiftUI body pass).
    static func discover() -> BundledEmulatorSource? {
        cachedDefault
    }

    /// Discover a valid read-only bundled emulator with explicit bundle/environment overrides (uncached, for tests).
    /// 1. `VIOLET_BUNDLED_EMULATOR_DIR` environment override (for tests/debugging)
    /// 2. `<bundleResourceURL>/Emulator` (shipped inside `Violet Agent.app/Contents/Resources/Emulator`)
    static func discover(
        bundleResourceURL: URL? = Bundle.main.resourceURL,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> BundledEmulatorSource? {
        discoverUncached(bundleResourceURL: bundleResourceURL, environment: environment)
    }

    private static func discoverUncached(
        bundleResourceURL: URL?,
        environment: [String: String]
    ) -> BundledEmulatorSource? {
        var candidates: [URL] = []
        if let envDir = environment["VIOLET_BUNDLED_EMULATOR_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envDir.isEmpty {
            candidates.append(URL(fileURLWithPath: envDir, isDirectory: true))
        }
        if let res = bundleResourceURL {
            candidates.append(res.appendingPathComponent("Emulator", isDirectory: true))
        }
        for candidate in candidates {
            if let source = try? load(from: candidate) {
                return source
            }
        }
        return nil
    }

    /// Validate a read-only bundled emulator directory without writing anything into it.
    static func load(from directory: URL) throws -> BundledEmulatorSource {
        let fm = FileManager.default
        let root = directory.standardizedFileURL
        let manifestURL = root.appendingPathComponent("manifest.json")
        guard fm.fileExists(atPath: manifestURL.path) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        let manifestData = try Data(contentsOf: manifestURL)
        let manifest = try JSONDecoder().decode(BundledEmulatorManifest.self, from: manifestData)
        guard manifest.schemaVersion == 1, manifest.arch == "aarch64" else {
            throw CocoaError(.fileReadCorruptFile)
        }

        // Data paths must stay strictly inside `root` (`Contents/Resources/Emulator`).
        func resolveDataPath(_ relative: String) throws -> URL {
            guard !relative.isEmpty, !relative.hasPrefix("/") else {
                throw CocoaError(.fileReadInvalidFileName)
            }
            let url = root.appendingPathComponent(relative).standardizedFileURL
            guard Self.isInside(url, directory: root) else {
                throw CocoaError(.fileReadNoPermission)
            }
            return url
        }

        // `qemuBinary` may live in `../../Helpers/emulator/...` (macOS app bundle code directory)
        // or inside `root` (standalone directory / tests). Never outside the enclosing `Contents/` dir.
        func resolveQemuBinary(_ relative: String) throws -> URL {
            guard !relative.isEmpty, !relative.hasPrefix("/") else {
                throw CocoaError(.fileReadInvalidFileName)
            }
            let url = root.appendingPathComponent(relative).standardizedFileURL
            let allowedInsideRoot = Self.isInside(url, directory: root)
            let contentsDir = root.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL
            let helpersEmulatorDir = contentsDir
                .appendingPathComponent("Helpers", isDirectory: true)
                .appendingPathComponent("emulator", isDirectory: true)
                .standardizedFileURL
            let allowedInHelpers = root.lastPathComponent == "Emulator"
                && root.deletingLastPathComponent().lastPathComponent == "Resources"
                && Self.isInside(url, directory: helpersEmulatorDir)
            guard allowedInsideRoot || allowedInHelpers else {
                throw CocoaError(.fileReadNoPermission)
            }
            guard fm.isExecutableFile(atPath: url.path) else {
                throw CocoaError(.fileReadNoPermission)
            }
            return url
        }

        let qemuBinary = try resolveQemuBinary(manifest.qemuBinary)
        let imageDir = try resolveDataPath(manifest.imageDir)
        let planURL = try resolveDataPath(manifest.imagePlan)
        let initfsURL = try resolveDataPath(manifest.initfs)

        let planData = try Data(contentsOf: planURL)
        let plan = try JSONDecoder().decode(EmulatorImagePlan.self, from: planData)
        let imageBinary = imageDir.appendingPathComponent(plan.image).standardizedFileURL
        guard Self.isInside(imageBinary, directory: root),
              fm.fileExists(atPath: imageBinary.path),
              fm.fileExists(atPath: initfsURL.path) else {
            throw CocoaError(.fileReadNoSuchFile)
        }

        var shareDir: URL?
        if let rawShare = manifest.qemuShareDir?.trimmingCharacters(in: .whitespacesAndNewlines), !rawShare.isEmpty {
            let resolved = try resolveDataPath(rawShare)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: resolved.path, isDirectory: &isDir), isDir.boolValue {
                shareDir = resolved
            }
        }

        var rollbackFloor: Int?
        let floorURL = imageDir.appendingPathComponent("rollback-floor")
        if fm.fileExists(atPath: floorURL.path),
           let text = try? String(contentsOf: floorURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           let value = Int(text), value >= 0 {
            rollbackFloor = value
        }

        return BundledEmulatorSource(
            root: root,
            manifest: manifest,
            plan: plan,
            qemuBinary: qemuBinary,
            qemuShareDir: shareDir,
            imageBinary: imageBinary,
            initfs: initfsURL,
            rollbackFloor: rollbackFloor
        )
    }

    static func isInside(_ url: URL, directory: URL) -> Bool {
        let dirPath = directory.path.hasSuffix("/") ? directory.path : directory.path + "/"
        return url.path == directory.path || url.path.hasPrefix(dirPath)
    }
}

/// Manages writable per-profile emulator disk images and device root key in Application Support,
/// keeping the shipped app bundle strictly read-only.
struct EmulatorStorage {
    /// 1 GiB sparse disk (0 extra APFS blocks until written) so `services/storage/extent.rs`
    /// allocates the 512 MiB app store + 128 MiB `/data` layout for mirrored Phone Twin apps.
    static let defaultDiskBytes: UInt64 = 1024 * 1024 * 1024
    static let legacyMinDiskBytes: UInt64 = 16 * 1024 * 1024
    static let packagesDiskBytes: UInt64 = 4 * 1024 * 1024
    static let rootKeyAddress: UInt64 = 0x4900_3000
    static let rootKeyBlobLength = 64

    struct Prepared: Equatable {
        let directory: URL
        let diskURL: URL
        let packagesURL: URL
        let rootKeyURL: URL
    }

    let supportDirectory: URL

    var emulatorDirectory: URL {
        supportDirectory.appendingPathComponent("emulator", isDirectory: true)
    }

    /// Materialize or validate the writable disk, packages volume, and VRK1 root key blob.
    func prepare(diskBytes: UInt64 = Self.defaultDiskBytes) throws -> Prepared {
        let fm = FileManager.default
        let dir = emulatorDirectory
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        let diskURL = dir.appendingPathComponent("emulator.disk")
        let packagesURL = dir.appendingPathComponent("emulator.disk.packages")
        let rootKeyURL = dir.appendingPathComponent("emulator.disk.rootkey")

        try Self.ensureSparseFile(at: diskURL, minimumBytes: diskBytes, existingMinBytes: min(diskBytes, Self.legacyMinDiskBytes))
        try Self.ensureSparseFile(at: packagesURL, minimumBytes: Self.packagesDiskBytes, existingMinBytes: Self.packagesDiskBytes)
        try Self.ensureRootKey(at: rootKeyURL)

        return Prepared(
            directory: dir,
            diskURL: diskURL,
            packagesURL: packagesURL,
            rootKeyURL: rootKeyURL
        )
    }

    private static func ensureSparseFile(at url: URL, minimumBytes: UInt64, existingMinBytes: UInt64) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            if fd >= 0 {
                defer { close(fd) }
                guard ftruncate(fd, off_t(minimumBytes)) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                return
            }
            if errno != EEXIST {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        let attrs = try fm.attributesOfItem(atPath: url.path)
        let current = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        // Never grow an already-formatted 16 MiB disk to 1 GiB in place (extent.rs would see
        // LARGE_FIRST instead of QEMU_FIRST -> DATA PLACE GONE).
        if current < existingMinBytes {
            let fd = open(url.path, O_RDWR)
            guard fd >= 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            defer { close(fd) }
            guard ftruncate(fd, off_t(existingMinBytes)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    /// Build a 64-byte VRK1 provisioning blob matching `tools/root_key.py` byte-for-byte.
    static func makeRootKeyBlob(key: Data) throws -> Data {
        guard key.count == 32, key.contains(where: { $0 != 0 }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var head = Data([0x56, 0x52, 0x4B, 0x31, 0x01, 0x00, 0x00, 0x00]) // "VRK1" + LE uint32(1)
        head.append(key)
        let digest = Data(SHA256.hash(data: head)).prefix(24)
        return head + digest
    }

    /// Validate a 64-byte VRK1 provisioning blob, returning the 32-byte key if valid.
    static func parseRootKeyBlob(_ data: Data) -> Data? {
        guard data.count >= rootKeyBlobLength else { return nil }
        let magic = Data([0x56, 0x52, 0x4B, 0x31, 0x01, 0x00, 0x00, 0x00])
        guard data.prefix(8) == magic else { return nil }
        let key = data[8..<40]
        guard key.contains(where: { $0 != 0 }) else { return nil }
        let expected = Data(SHA256.hash(data: data.prefix(40))).prefix(24)
        guard data[40..<64] == expected else { return nil }
        return Data(key)
    }

    static func ensureRootKey(at url: URL) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        if fd >= 0 {
            defer { close(fd) }
            var keyBytes = [UInt8](repeating: 0, count: 32)
            repeat {
                guard SecRandomCopyBytes(kSecRandomDefault, keyBytes.count, &keyBytes) == errSecSuccess else {
                    throw CocoaError(.fileWriteUnknown)
                }
            } while !keyBytes.contains(where: { $0 != 0 })
            let blob = try makeRootKeyBlob(key: Data(keyBytes))
            let written = blob.withUnsafeBytes { ptr in
                write(fd, ptr.baseAddress, ptr.count)
            }
            guard written == blob.count else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return
        }
        if errno != EEXIST {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let existing = try Data(contentsOf: url)
        guard parseRootKeyBlob(existing) != nil else {
            throw CocoaError(.fileReadCorruptFile)
        }
    }
}

/// Builds the exact `qemu-system-aarch64` argument list matching `tools/run.py` for AArch64.
enum BundledEmulatorCommand {
    struct VirtualNetwork: Equatable {
        let name: String
        let password: String?
        let stalls: Bool

        init(name: String, password: String? = nil, stalls: Bool = false) {
            self.name = name
            self.password = password
            self.stalls = stalls
        }
    }

    static let defaultNetworks: [VirtualNetwork] = [
        VirtualNetwork(name: "VIOLET LAB"),
        VirtualNetwork(name: "GUEST WIFI"),
        VirtualNetwork(name: "VIOLET HOME", password: "violet-home"),
    ]

    static let doorbellParamAddress: UInt64 = 0x4900_5000
    static let doorbellMagic: UInt32 = 0x314C_4542 // "BEL1"

    static func arguments(
        source: BundledEmulatorSource,
        storage: EmulatorStorage.Prepared,
        ramURL: URL,
        qmpSocketURL: URL,
        doorbellSocketURL: URL? = nil,
        networks: [VirtualNetwork] = defaultNetworks,
        accelerator: EmulatorAccelerator = .tcg,
        incomingDefer: Bool = false
    ) -> [String] {
        arguments(
            resolved: ResolvedEmulatorSource(stock: source),
            storage: storage,
            ramURL: ramURL,
            qmpSocketURL: qmpSocketURL,
            doorbellSocketURL: doorbellSocketURL,
            networks: networks,
            accelerator: accelerator,
            incomingDefer: incomingDefer
        )
    }

    static func effectiveMachine(_ raw: String, accelerator: EmulatorAccelerator) -> String {
        guard accelerator == .hvf else { return raw }
        let parts = raw.split(separator: ",").map(String.init)
        var filtered: [String] = []
        var sawGic = false
        for part in parts {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            if trimmed.hasPrefix("virtualization=") || trimmed.hasPrefix("its=")
                || trimmed.hasPrefix("mte=") || trimmed.hasPrefix("secure=")
                || trimmed.hasPrefix("accel=") {
                continue
            }
            if trimmed.hasPrefix("gic-version=") {
                sawGic = true
                filtered.append(trimmed == "gic-version=2" ? "gic-version=3" : trimmed)
                continue
            }
            filtered.append(trimmed)
        }
        if filtered.isEmpty {
            filtered.append("virt")
        }
        if !sawGic {
            filtered.append("gic-version=3")
        }
        return filtered.joined(separator: ",")
    }

    static func effectiveCPU(_ raw: String, accelerator: EmulatorAccelerator) -> String {
        switch accelerator {
        case .hvf:
            return "host"
        case .tcg:
            return raw == "host" ? "cortex-a53" : raw
        }
    }

    static func arguments(
        resolved: ResolvedEmulatorSource,
        storage: EmulatorStorage.Prepared,
        ramURL: URL,
        qmpSocketURL: URL,
        doorbellSocketURL: URL? = nil,
        networks: [VirtualNetwork] = defaultNetworks,
        accelerator: EmulatorAccelerator = .tcg,
        incomingDefer: Bool = false
    ) -> [String] {
        func esc(_ url: URL) -> String {
            url.path.replacingOccurrences(of: ",", with: ",,")
        }

        let cores = max(1, resolved.plan.cores ?? resolved.manifest.cores)
        let machine = effectiveMachine(resolved.manifest.machine, accelerator: accelerator)
        let cpu = effectiveCPU(resolved.manifest.cpu, accelerator: accelerator)
        var args: [String] = []
        if let shareDir = resolved.qemuShareDir {
            args += ["-L", shareDir.path]
        }
        args += [
            "-machine", machine,
            "-cpu", cpu,
            "-accel", accelerator.rawValue,
            "-m", resolved.manifest.memory,
            "-smp", String(cores),
            "-display", "none",
            "-monitor", "none",
            "-global", "virtio-mmio.force-legacy=false",
            "-netdev", "user,id=wifi,restrict=on",
            "-device", "virtio-net-device,netdev=wifi,bus=virtio-mmio-bus.8,mac=52:54:00:56:00:01",
            "-no-reboot",
            "-object", "rng-random,id=entropy,filename=/dev/urandom",
            "-device", "virtio-rng-device,rng=entropy,bus=virtio-mmio-bus.16",
            "-drive", "if=none,id=violetdisk,format=raw,file=\(esc(storage.diskURL))",
            "-device", "virtio-blk-device,drive=violetdisk,bus=virtio-mmio-bus.0",
            "-drive", "if=none,id=packages,format=raw,file=\(esc(storage.packagesURL))",
            "-device", "virtio-blk-device,drive=packages,bus=virtio-mmio-bus.24",
        ]

        if !incomingDefer {
            args += [
                "-device", String(format: "loader,file=%@,addr=0x%llx,force-raw=on", esc(storage.rootKeyURL), EmulatorStorage.rootKeyAddress),
                "-device", String(format: "loader,file=%@,addr=0x%llx,force-raw=on", esc(resolved.imageBinary), resolved.plan.load),
                "-device", String(format: "loader,addr=0x%llx,cpu-num=0", resolved.plan.entry),
            ]

            if let floor = resolved.rollbackFloor {
                // Verified boot rollback floor (tools/boot_manifest.py: FLOOR_ADDRESS 0x47870000, FLOOR_MAGIC "VBFL")
                let floorMagic: UInt32 = 0x4C46_4256 // "VBFL"
                let clamped = UInt32(clamping: floor)
                let inverse = clamped ^ 0xFFFF_FFFF
                args += ["-device", "loader,addr=0x47870000,data=\(floorMagic),data-len=4"]
                args += ["-device", "loader,addr=0x47870004,data=\(clamped),data-len=4"]
                args += ["-device", "loader,addr=0x47870008,data=\(inverse),data-len=4"]
            }

            args += [
                "-device", "loader,file=\(esc(resolved.initfs)),addr=0x4a000000,force-raw=on",
            ]

            // Discoverable virtual Wi-Fi networks (matching tools/run.py)
            for (i, network) in networks.prefix(8).enumerated() {
                let nameBytes = Array(network.name.utf8.prefix(16))
                let rawCrc = crc32(nameBytes)
                let identity: UInt32 = rawCrc == 0 ? 2 : rawCrc
                var record = Data(count: 20)
                var leID = identity.littleEndian
                withUnsafeBytes(of: &leID) { record.replaceSubrange(0..<4, with: $0) }
                record.replaceSubrange(4..<(4 + nameBytes.count), with: nameBytes)

                if let password = network.password, password.count >= 8, password.count <= 63 {
                    let pmk = pbkdf2SHA1(password: password, salt: network.name, iterations: 4096, keyLength: 32)
                    let flags: UInt32 = 1 | (network.stalls ? 2 : 0)
                    var keyData = Data(count: 36)
                    var leFlags = flags.littleEndian
                    withUnsafeBytes(of: &leFlags) { keyData.replaceSubrange(0..<4, with: $0) }
                    keyData.replaceSubrange(4..<36, with: pmk)
                    for offset in stride(from: 0, to: 36, by: 4) {
                        let value = loadLE32(keyData, at: offset)
                        let addr = 0x4900_1200 + i * 36 + offset
                        args += ["-device", "loader,addr=\(addr),data=\(value),data-len=4"]
                    }
                }
                for offset in stride(from: 0, to: 20, by: 4) {
                    let value = loadLE32(record, at: offset)
                    let addr = 0x4900_1100 + i * 20 + offset
                    args += ["-device", "loader,addr=\(addr),data=\(value),data-len=4"]
                }
            }

            // Boot registers: Wi-Fi on, battery 85%, watchdog off, scenario 0, VSHM DBL1,
            // and the frame doorbell parameter word (BEL1 when the second PL011 is wired, 0 otherwise).
            let bellParam: UInt32 = doorbellSocketURL != nil ? doorbellMagic : 0
            for (addr, value) in [
                ("0x49001000", UInt32(1)),
                ("0x49002000", UInt32(85)),
                ("0x49000000", UInt32(0)),
                ("0x49000010", UInt32(0)),
                ("0x4900003c", EmulatorShmRing.dblMagic),
                ("0x49005000", bellParam),
            ] {
                args += ["-device", "loader,addr=\(addr),data=\(value),data-len=4"]
            }
        }

        args += [
            "-object", "memory-backend-file,id=ram,size=\(resolved.manifest.memory),mem-path=\(esc(ramURL)),share=on",
            "-machine", "memory-backend=ram",
            "-serial", "stdio",
        ]
        if let bellURL = doorbellSocketURL {
            args += [
                "-chardev", "socket,id=bell,path=\(esc(bellURL)),server=off,reconnect-ms=1000",
                "-serial", "chardev:bell",
            ]
        }
        args += [
            "-qmp", "unix:\(esc(qmpSocketURL)),server=on,wait=off",
        ]
        if incomingDefer {
            args += ["-incoming", "defer"]
        }
        return args
    }

    private static func loadLE32(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    static func crc32(_ bytes: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for b in bytes {
            crc ^= UInt32(b)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB8_8320 : (crc >> 1)
            }
        }
        return ~crc
    }

    private static func pbkdf2SHA1(password: String, salt: String, iterations: UInt32, keyLength: Int) -> Data {
        let pw = Array(password.utf8)
        let saltBytes = Array(salt.utf8)
        var derived = [UInt8](repeating: 0, count: keyLength)
        _ = derived.withUnsafeMutableBytes { derivedBuf in
            saltBytes.withUnsafeBytes { saltBuf in
                CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    password,
                    pw.count,
                    saltBuf.bindMemory(to: UInt8.self).baseAddress,
                    saltBytes.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1),
                    iterations,
                    derivedBuf.bindMemory(to: UInt8.self).baseAddress,
                    keyLength
                )
            }
        }
        return Data(derived)
    }
}

/// First-boot emulator-only provisioning via VioletOS's shared-RAM `data/` window (0x49100000,
/// matching tools/emulator_push.py and runtime/open/mod.rs `usb_installs`).
/// Provisions virtual Wi-Fi (`/data/networks` -> open `VIOLET LAB`) and local Mac pairing
/// (`/data/agent` -> `http://agent-relay.violet`) on the emulator disk only, with zero guest rebuild
/// and without touching any physical phone pairing.
enum EmulatorProvisioner {
    static let pushLock = NSLock()
    static let windowOffset: off_t = 0x4910_0000 - 0x4000_0000
    static let windowSize = 0x11000
    static let blockSize = 65536
    static let defaultSSID = "VIOLET LAB"
    static let localRelay = "http://agent-relay.violet"

    struct State: Codable, Equatable {
        let schemaVersion: Int
        let emulatorSeedHex: String
        let emulatorPublicKeyHex: String
        let macPublicKeyHex: String
        let pairingIDHex: String
        let wifiSSID: String
    }

    static func stateURL(in emulatorDirectory: URL) -> URL {
        emulatorDirectory.appendingPathComponent("provisioned.json")
    }

    static func loadState(in emulatorDirectory: URL) -> State? {
        guard let data = try? Data(contentsOf: stateURL(in: emulatorDirectory)),
              let state = try? JSONDecoder().decode(State.self, from: data),
              state.schemaVersion == 1,
              state.emulatorSeedHex.count == 64,
              state.emulatorPublicKeyHex.count == 64,
              state.macPublicKeyHex.count == 64 else {
            return nil
        }
        return state
    }

    static func saveState(_ state: State, in emulatorDirectory: URL) throws {
        let data = try JSONEncoder().encode(state)
        let fm = FileManager.default
        try fm.createDirectory(
            at: emulatorDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let url = stateURL(in: emulatorDirectory)
        let tmp = emulatorDirectory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        defer { try? fm.removeItem(at: tmp) }
        guard fm.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        if Darwin.rename(tmp.path, url.path) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// Generate or reuse an emulator Ed25519 identity bound to `macPublicKeyHex`.
    static func makeState(existing: State?, macPublicKeyHex: String, ssid: String = defaultSSID) -> State {
        let seedHex: String
        let pubHex: String
        if let existing, existing.emulatorSeedHex.count == 64, existing.emulatorPublicKeyHex.count == 64 {
            seedHex = existing.emulatorSeedHex
            pubHex = existing.emulatorPublicKeyHex
        } else {
            let key = Curve25519.Signing.PrivateKey()
            seedHex = key.rawRepresentation.map { String(format: "%02x", $0) }.joined()
            pubHex = key.publicKey.rawRepresentation.map { String(format: "%02x", $0) }.joined()
        }
        var pairingBytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, pairingBytes.count, &pairingBytes)
        let pairingIDHex = pairingBytes.map { String(format: "%02x", $0) }.joined()
        return State(
            schemaVersion: 1,
            emulatorSeedHex: seedHex,
            emulatorPublicKeyHex: pubHex,
            macPublicKeyHex: macPublicKeyHex,
            pairingIDHex: pairingIDHex,
            wifiSSID: ssid
        )
    }

    /// `/data/networks` entry matching `runtime/open/wifi.rs` (`<hex-ssid> open\n`).
    static func networksPayload(ssid: String = defaultSSID) -> Data {
        let hexSSID = ssid.utf8.map { String(format: "%02x", $0) }.joined()
        return Data("\(hexSSID) open\n".utf8)
    }

    /// `/data/agent` record matching `apps/open/agent/src/main.rs` (`Saved::load`/`save`).
    static func agentPayload(state: State, macName: String) -> Data {
        let cleanMacName = macName.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        let displayMac = cleanMacName.isEmpty ? "Mac" : cleanMacName
        let text = """
        seed \(state.emulatorSeedHex)
        name Violet
        peer \(state.macPublicKeyHex)
        peer_name \(displayMac)
        pairing \(state.pairingIDHex)
        relay \(localRelay)

        """
        return Data(text.utf8)
    }

    /// Push `data` to `/data/<rel>` or `"bundle/<app>[\\t<title>]"` through the guest's
    /// shared-RAM install window (`0x49100000`), followed by an EOF commit block.
    static func pushData(
        ramURL: URL,
        offset: off_t = windowOffset,
        name: String,
        data: Data,
        firstTimeoutSeconds: TimeInterval = 30,
        blockTimeoutSeconds: TimeInterval = 10,
        cancelled: () -> Bool = { false }
    ) -> Bool {
        pushLock.lock()
        defer { pushLock.unlock() }

        let encodedName = Array(name.utf8)
        guard !encodedName.isEmpty, encodedName.count < 192 else { return false }

        let fd = Darwin.open(ramURL.path, O_RDWR)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }

        let mapped = mmap(nil, windowSize, PROT_READ | PROT_WRITE, MAP_SHARED, fd, offset)
        guard let mapped, mapped != MAP_FAILED else { return false }
        defer { munmap(mapped, windowSize) }

        let ctrl = mapped.assumingMemoryBound(to: UInt32.self)
        var blocks: [Data] = []
        var cursor = 0
        while cursor < data.count {
            let end = min(cursor + blockSize, data.count)
            blocks.append(data.subdata(in: cursor..<end))
            cursor = end
        }
        blocks.append(Data()) // EOF commit block

        var fileOffset = 0
        for (idx, block) in blocks.enumerated() {
            if cancelled() { return false }

            // Red-Team #3: wait for ctrl[0] == ctrl[1] idle mailbox handshake before touching +0x1000.
            let idleDeadline = Date().addingTimeInterval(idx == 0 ? firstTimeoutSeconds : blockTimeoutSeconds)
            var mailboxIdle = false
            while true {
                if cancelled() { return false }
                OSMemoryBarrier()
                let reqSeq = UInt32(littleEndian: ctrl[0])
                let ackSeq = UInt32(littleEndian: ctrl[1])
                if reqSeq == ackSeq {
                    mailboxIdle = true
                    break
                }
                if Date() >= idleDeadline {
                    break
                }
                usleep(2000)
            }
            if !mailboxIdle { return false }

            if !block.isEmpty {
                block.withUnsafeBytes { raw in
                    if let base = raw.baseAddress {
                        memcpy(mapped.advanced(by: 0x1000), base, block.count)
                    }
                }
            }
            // Header bytes 16..216: LE uint32 offset, LE uint32 len, NUL-terminated name
            memset(mapped.advanced(by: 16), 0, 200)
            ctrl[4] = UInt32(fileOffset).littleEndian
            ctrl[5] = UInt32(block.count).littleEndian
            encodedName.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    memcpy(mapped.advanced(by: 24), base, encodedName.count)
                }
            }
            msync(mapped, windowSize, MS_SYNC)
            usleep(1000)
            let nextSerial = UInt32(littleEndian: ctrl[0]) &+ 1
            OSMemoryBarrier()
            ctrl[0] = nextSerial.littleEndian

            let deadline = Date().addingTimeInterval(idx == 0 ? firstTimeoutSeconds : blockTimeoutSeconds)
            var accepted = false
            while Date() < deadline {
                if cancelled() { return false }
                let done = UInt32(littleEndian: ctrl[1])
                if done == nextSerial {
                    let result = UInt32(littleEndian: ctrl[2])
                    accepted = (result == 0)
                    break
                }
                usleep(2000)
            }
            if !accepted { return false }
            fileOffset += block.count
        }
        return true
    }
}
