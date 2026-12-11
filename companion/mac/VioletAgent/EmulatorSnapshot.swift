// Deterministic VM snapshot management for Violet Agent's bundled QEMU emulator:
// - Concurrent bundle-key hashing (cached per process)
// - Same-volume `emulator/sessions/<id>/guest.ram` APFS CoW `clonefile(2)` + `copyfile` fallback
// - Guaranteed <100-byte QMP Unix socket path (macOS sun_path limit)
// - Strict diskSHA256 + packagesSHA256 + vmstateSHA256 consistency verification
// - Atomic directory publish via `rename()` / `renamex_np(..., RENAME_SWAP)`
// - >=1 GiB free-space guard, Time Machine/iCloud exclusion, and `purgeAll(in:)`
// - `RSM1` shared-RAM resume control block writer (fresh 256-bit host entropy + CLOCK_REALTIME)
// Foundation + CryptoKit + Darwin only so Tests/BundledEmulatorHost.swift compiles it directly.
import CryptoKit
import Darwin
import Foundation

enum EmulatorSnapshot {
    static let schemaVersion = 1
    static let minimumFreeDiskBytes: Int64 = 1_073_741_824 // 1 GiB
    static let rsm1Magic: UInt32 = 0x314D_5352 // "RSM1" LE
    static let rsm1PageOffset: off_t = 0x4910_0000 - 0x4000_0000
    static let rsm1InPageOffset: Int = 0x0F00
    static let rsm1Size: Int = 64

    struct Metadata: Codable, Equatable {
        let schemaVersion: Int
        let snapshotKey: String
        let accel: String
        let diskSHA256: String
        let diskBytes: UInt64
        let packagesSHA256: String
        let packagesBytes: UInt64
        let vmstateSHA256: String
        let vmstateBytes: UInt64
        let ramSize: UInt64
        let createdAtUnix: Int64
    }

    enum ValidationResult: Equatable {
        case valid(snapshotDir: URL, meta: Metadata, ramURL: URL, vmstateURL: URL)
        case missing
        case invalid(reason: String)
    }

    struct BundleDigests: Equatable {
        let qemuBinarySHA256: String
        let imageBinarySHA256: String
        let initfsSHA256: String
        let manifestSHA256: String
    }

    // Process-lifetime cache for bundle file digests (~9 ms cold -> 0 ms subsequent).
    private static let digestCacheLock = NSLock()
    private static var digestCache: [String: BundleDigests] = [:]

    // MARK: Directories & Paths

    static func snapshotsDirectory(in emulatorDirectory: URL) -> URL {
        emulatorDirectory.appendingPathComponent("snapshots", isDirectory: true)
    }

    static func sessionsDirectory(in emulatorDirectory: URL) -> URL {
        emulatorDirectory.appendingPathComponent("sessions", isDirectory: true)
    }

    static func snapshotDirectory(in emulatorDirectory: URL, key: String) -> URL {
        snapshotsDirectory(in: emulatorDirectory).appendingPathComponent(key, isDirectory: true)
    }

    /// Ensure `snapshots/` and `sessions/` exist with `0o700` permissions and
    /// `isExcludedFromBackup = true` so RAM snapshots (which contain secrets)
    /// are never uploaded to Time Machine or iCloud.
    static func ensureDirectories(in emulatorDirectory: URL) throws {
        let fm = FileManager.default
        for dir in [snapshotsDirectory(in: emulatorDirectory), sessionsDirectory(in: emulatorDirectory)] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            var mutable = dir
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? mutable.setResourceValues(values)
        }
    }

    /// Create a same-volume session directory (`emulator/sessions/<8-char-id>/`) for `guest.ram`
    /// so APFS `clonefile(2)` between `snapshots/` and `sessions/` never fails with `EXDEV`.
    static func makeSessionDirectory(in emulatorDirectory: URL) throws -> (id: String, dir: URL, ramURL: URL) {
        try ensureDirectories(in: emulatorDirectory)
        let id = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        let dir = sessionsDirectory(in: emulatorDirectory).appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return (id, dir, dir.appendingPathComponent("guest.ram"))
    }

    /// Build a QMP Unix socket path guaranteed to be <100 UTF-8 bytes (macOS `sun_path` limit is 104 bytes).
    static func makeShortQMPSocketURL(sessionID: String, temporaryDirectory: URL = FileManager.default.temporaryDirectory) -> URL {
        let shortID = String(sessionID.prefix(12))
        let candidate = temporaryDirectory.appendingPathComponent("vq-\(shortID).sock")
        if candidate.path.utf8.count < 100 {
            return candidate
        }
        return URL(fileURLWithPath: "/tmp/vq-\(shortID).sock")
    }

    static func unlinkQMPSocket(_ url: URL) {
        _ = Darwin.unlink(url.path)
    }

    static func pruneOrphanedSessions(in emulatorDirectory: URL, keeping activeSessionDir: URL? = nil) {
        let fm = FileManager.default
        let root = sessionsDirectory(in: emulatorDirectory)
        guard let items = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        let keepPath = activeSessionDir?.standardizedFileURL.path
        for item in items {
            if item.standardizedFileURL.path == keepPath { continue }
            try? fm.removeItem(at: item)
        }
    }

    /// Delete all snapshots and temporary staging dirs (e.g. on emulator reset or rootKey rotation).
    static func purgeAll(in emulatorDirectory: URL) {
        let fm = FileManager.default
        let snaps = snapshotsDirectory(in: emulatorDirectory)
        if let items = try? fm.contentsOfDirectory(at: snaps, includingPropertiesForKeys: nil) {
            for item in items {
                try? fm.removeItem(at: item)
            }
        }
    }

    static func deleteSnapshot(in emulatorDirectory: URL, key: String) {
        try? FileManager.default.removeItem(at: snapshotDirectory(in: emulatorDirectory, key: key))
    }

    static func pruneStaleSnapshots(in emulatorDirectory: URL, keepingKey: String) {
        let fm = FileManager.default
        let snaps = snapshotsDirectory(in: emulatorDirectory)
        guard let items = try? fm.contentsOfDirectory(at: snaps, includingPropertiesForKeys: nil) else { return }
        for item in items {
            if item.lastPathComponent == keepingKey { continue }
            try? fm.removeItem(at: item)
        }
    }

    // MARK: Disk Space, Fsync, CoW Clone, Atomic Publish

    static func hasSufficientDiskSpace(at directory: URL, minimumBytes: Int64 = minimumFreeDiskBytes) -> Bool {
        guard let values = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]) else {
            return true // don't falsely block if volume query is unavailable
        }
        if let important = values.volumeAvailableCapacityForImportantUsage {
            return important >= minimumBytes
        }
        if let avail = values.volumeAvailableCapacity {
            return Int64(avail) >= minimumBytes
        }
        return true
    }

    @discardableResult
    static func fsyncFile(at url: URL) -> Bool {
        let fd = Darwin.open(url.path, O_RDONLY)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        return Darwin.fsync(fd) == 0
    }

    @discardableResult
    static func fsyncDirectory(at url: URL) -> Bool {
        let fd = Darwin.open(url.path, O_RDONLY | O_DIRECTORY)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        return Darwin.fsync(fd) == 0
    }

    /// APFS zero-copy CoW clone (`clonefile(2)`) with `copyfile(COPYFILE_CLONE | COPYFILE_DATA)`
    /// fallback for non-APFS volumes.
    static func cloneRAMFile(from srcURL: URL, to dstURL: URL) throws {
        _ = Darwin.unlink(dstURL.path)
        if Darwin.clonefile(srcURL.path, dstURL.path, UInt32(CLONE_NOFOLLOW)) == 0 {
            _ = Darwin.chmod(dstURL.path, 0o600)
            return
        }
        let cloneErr = errno
        if cloneErr == ENOTSUP || cloneErr == EXDEV || cloneErr == ENOSYS {
            let rc = Darwin.copyfile(
                srcURL.path,
                dstURL.path,
                nil,
                copyfile_flags_t(COPYFILE_CLONE | COPYFILE_DATA)
            )
            guard rc == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            _ = Darwin.chmod(dstURL.path, 0o600)
            return
        }
        throw POSIXError(POSIXErrorCode(rawValue: cloneErr) ?? .EIO)
    }

    /// Atomically publish `stagingDir` (`.tmp-<uuid>`) to `targetDir` (`<snapshotKey>`).
    /// On macOS, `rename(2)` fails with `ENOTEMPTY` when `targetDir` is an existing non-empty
    /// directory, so we use `renamex_np(..., RENAME_SWAP)` for zero-window atomic replacement
    /// and then delete the swapped previous directory.
    static func publishAtomically(stagingDir: URL, to targetDir: URL) throws {
        _ = fsyncDirectory(at: stagingDir)
        let fm = FileManager.default
        if fm.fileExists(atPath: targetDir.path) {
            if Darwin.renamex_np(stagingDir.path, targetDir.path, UInt32(RENAME_SWAP)) != 0 {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            // stagingDir now holds the previous snapshot; delete it.
            try? fm.removeItem(at: stagingDir)
        } else {
            if Darwin.rename(stagingDir.path, targetDir.path) != 0 {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        _ = fsyncDirectory(at: targetDir.deletingLastPathComponent())
    }

    // MARK: Hashing & Snapshot Key

    static func sha256Hex(of fileURL: URL) throws -> String {
        let fd = Darwin.open(fileURL.path, O_RDONLY)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT)
        }
        defer { Darwin.close(fd) }
        var hasher = SHA256()
        let chunkSize = 1024 * 1024
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: chunkSize, alignment: 64)
        defer { buffer.deallocate() }
        while true {
            let n = Darwin.read(fd, buffer, chunkSize)
            if n > 0 {
                hasher.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: n))
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Hash `qemuBinary`, `imageBinary`, and `initfs` concurrently across 3 threads (~9 ms on M3 Ultra),
    /// caching the result in memory for the lifetime of the app process.
    static func bundleDigests(for source: BundledEmulatorSource, useCache: Bool = true) throws -> BundleDigests {
        let cacheKey = "\(source.root.path)|\(source.qemuBinary.path)|\(source.imageBinary.path)|\(source.initfs.path)"
        if useCache {
            digestCacheLock.lock()
            let cached = digestCache[cacheKey]
            digestCacheLock.unlock()
            if let cached { return cached }
        }

        let urls = [source.qemuBinary, source.imageBinary, source.initfs]
        var results = [String?](repeating: nil, count: 3)
        var firstError: Error?
        let lock = NSLock()

        DispatchQueue.concurrentPerform(iterations: 3) { idx in
            do {
                let digest = try sha256Hex(of: urls[idx])
                lock.lock()
                results[idx] = digest
                lock.unlock()
            } catch {
                lock.lock()
                if firstError == nil { firstError = error }
                lock.unlock()
            }
        }
        if let firstError { throw firstError }

        var manifestHasher = SHA256()
        let manifestURL = source.root.appendingPathComponent("manifest.json")
        if let mData = try? Data(contentsOf: manifestURL) {
            manifestHasher.update(data: mData)
        }
        let planURL = source.root.appendingPathComponent(source.manifest.imagePlan)
        if let pData = try? Data(contentsOf: planURL) {
            manifestHasher.update(data: pData)
        }
        let manifestHex = manifestHasher.finalize().map { String(format: "%02x", $0) }.joined()

        let digests = BundleDigests(
            qemuBinarySHA256: results[0] ?? "",
            imageBinarySHA256: results[1] ?? "",
            initfsSHA256: results[2] ?? "",
            manifestSHA256: manifestHex
        )
        if useCache {
            digestCacheLock.lock()
            digestCache[cacheKey] = digests
            digestCacheLock.unlock()
        }
        return digests
    }

    static func hostCPUFingerprint() -> String {
        func sysctlUInt32(_ name: String) -> UInt32 {
            var val: UInt32 = 0
            var size = MemoryLayout<UInt32>.size
            _ = sysctlbyname(name, &val, &size, nil, 0)
            return val
        }
        let family = sysctlUInt32("hw.cpufamily")
        let cputype = sysctlUInt32("hw.cputype")
        let subtype = sysctlUInt32("hw.cpusubtype")
        let osVer = ProcessInfo.processInfo.operatingSystemVersion
        return "\(family)-\(cputype)-\(subtype)-\(osVer.majorVersion).\(osVer.minorVersion).\(osVer.patchVersion)"
    }

    /// Compute the deterministic snapshot cache key covering all guest/host/config inputs.
    static func computeSnapshotKey(
        source: BundledEmulatorSource,
        storage: EmulatorStorage.Prepared,
        accelerator: EmulatorAccelerator,
        networks: [BundledEmulatorCommand.VirtualNetwork] = BundledEmulatorCommand.defaultNetworks,
        useCache: Bool = true
    ) throws -> (key: String, digests: BundleDigests) {
        let digests = try bundleDigests(for: source, useCache: useCache)
        let rootKeySHA = try sha256Hex(of: storage.rootKeyURL)
        let cores = max(1, source.plan.cores ?? source.manifest.cores)
        let netStrings = networks.prefix(8).map { "\($0.name)|\($0.password ?? "")|\($0.stalls ? 1 : 0)" }

        let payload: [String: Any] = [
            "schemaVersion": schemaVersion,
            "accel": accelerator.rawValue,
            "hostCPU": accelerator == .hvf ? hostCPUFingerprint() : "tcg",
            "qemuBinarySHA256": digests.qemuBinarySHA256,
            "imageBinarySHA256": digests.imageBinarySHA256,
            "initfsSHA256": digests.initfsSHA256,
            "manifestSHA256": digests.manifestSHA256,
            "rollbackFloor": source.rollbackFloor ?? -1,
            "machine": source.manifest.machine,
            "cpu": accelerator == .hvf ? "host" : source.manifest.cpu,
            "cores": cores,
            "memory": source.manifest.memory,
            "networks": netStrings,
            "rootKeySHA256": rootKeySHA,
        ]
        let canonical = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        let keyHex = SHA256.hash(data: canonical).map { String(format: "%02x", $0) }.joined()
        return (String(keyHex.prefix(32)), digests)
    }

    // MARK: Validation

    /// Validate a candidate snapshot directory against `snapshotKey`, `vmstateSHA256`,
    /// `diskSHA256`, `packagesSHA256`, and `ramSize`.
    static func validate(
        in emulatorDirectory: URL,
        snapshotKey: String,
        storage: EmulatorStorage.Prepared,
        expectedRamSize: UInt64
    ) -> ValidationResult {
        let dir = snapshotDirectory(in: emulatorDirectory, key: snapshotKey)
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.path) else {
            return .missing
        }
        let metaURL = dir.appendingPathComponent("meta.json")
        let ramURL = dir.appendingPathComponent("ram.bin")
        let vmstateURL = dir.appendingPathComponent("state.vmstate")

        guard let metaData = try? Data(contentsOf: metaURL),
              let meta = try? JSONDecoder().decode(Metadata.self, from: metaData) else {
            return .invalid(reason: "meta.json missing or corrupt")
        }
        guard meta.schemaVersion == schemaVersion else {
            return .invalid(reason: "schemaVersion mismatch (\(meta.schemaVersion))")
        }
        guard meta.snapshotKey == snapshotKey else {
            return .invalid(reason: "snapshotKey mismatch")
        }
        guard meta.ramSize == expectedRamSize else {
            return .invalid(reason: "ramSize mismatch")
        }
        guard let ramAttrs = try? fm.attributesOfItem(atPath: ramURL.path),
              let ramActualSize = (ramAttrs[.size] as? NSNumber)?.uint64Value,
              ramActualSize == expectedRamSize else {
            return .invalid(reason: "ram.bin missing or wrong size")
        }
        guard let vmstateAttrs = try? fm.attributesOfItem(atPath: vmstateURL.path),
              let vmstateActualSize = (vmstateAttrs[.size] as? NSNumber)?.uint64Value,
              vmstateActualSize == meta.vmstateBytes,
              let vmstateHash = try? sha256Hex(of: vmstateURL),
              vmstateHash == meta.vmstateSHA256 else {
            return .invalid(reason: "state.vmstate missing or checksum mismatch")
        }
        guard let diskHash = try? sha256Hex(of: storage.diskURL),
              diskHash == meta.diskSHA256 else {
            return .invalid(reason: "diskSHA256 mismatch (dirty disk)")
        }
        guard let pkgHash = try? sha256Hex(of: storage.packagesURL),
              pkgHash == meta.packagesSHA256 else {
            return .invalid(reason: "packagesSHA256 mismatch (dirty packages)")
        }
        return .valid(snapshotDir: dir, meta: meta, ramURL: ramURL, vmstateURL: vmstateURL)
    }

    // MARK: RSM1 Shared-RAM Resume Control Block

    /// Write a fresh `RSM1` control block at PA `0x4910_0F00` (`offset 0x0910_0F00`)
    /// with monotonically increasing `generation = max(existingGen, ackGen) &+ 1` (never 0),
    /// current host `CLOCK_REALTIME` in ns, and 256 bits of fresh `SecRandomCopyBytes` entropy.
    /// Must be called BEFORE `QMP cont`.
    @discardableResult
    static func writeResumeInfo(
        ramURL: URL,
        pageOffset: off_t = rsm1PageOffset,
        inPageOffset: Int = rsm1InPageOffset,
        wallUnixNs: UInt64? = nil,
        entropyOverride: Data? = nil
    ) -> UInt32? {
        let fd = Darwin.open(ramURL.path, O_RDWR)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        let mapLength = inPageOffset + rsm1Size
        let mapped = mmap(nil, mapLength, PROT_READ | PROT_WRITE, MAP_SHARED, fd, pageOffset)
        guard let mapped, mapped != MAP_FAILED else { return nil }
        defer { munmap(mapped, mapLength) }

        let base = mapped.advanced(by: inPageOffset)
        let u32 = base.assumingMemoryBound(to: UInt32.self)
        let existingMagic = UInt32(littleEndian: u32[0])
        let existingGen = existingMagic == rsm1Magic ? UInt32(littleEndian: u32[1]) : 0
        let existingAck = existingMagic == rsm1Magic ? UInt32(littleEndian: u32[13]) : 0
        var nextGen = max(existingGen, existingAck) &+ 1
        if nextGen == 0 { nextGen = 1 }

        let wall: UInt64 = {
            if let wallUnixNs { return wallUnixNs }
            var ts = timespec()
            clock_gettime(CLOCK_REALTIME, &ts)
            return UInt64(max(0, ts.tv_sec)) &* 1_000_000_000 &+ UInt64(max(0, ts.tv_nsec))
        }()

        var entropy = [UInt8](repeating: 0, count: 32)
        if let entropyOverride, entropyOverride.count == 32 {
            entropyOverride.copyBytes(to: &entropy, count: 32)
        } else {
            guard SecRandomCopyBytes(kSecRandomDefault, entropy.count, &entropy) == errSecSuccess else {
                return nil
            }
        }

        // Build bytes 0..<48 to compute IEEE CRC32
        var header48 = [UInt8](repeating: 0, count: 48)
        func storeLE32(_ v: UInt32, at off: Int) {
            header48[off] = UInt8(truncatingIfNeeded: v)
            header48[off + 1] = UInt8(truncatingIfNeeded: v >> 8)
            header48[off + 2] = UInt8(truncatingIfNeeded: v >> 16)
            header48[off + 3] = UInt8(truncatingIfNeeded: v >> 24)
        }
        func storeLE64(_ v: UInt64, at off: Int) {
            for i in 0..<8 {
                header48[off + i] = UInt8(truncatingIfNeeded: v >> (i * 8))
            }
        }
        storeLE32(rsm1Magic, at: 0)
        storeLE32(nextGen, at: 4)
        storeLE64(wall, at: 8)
        for i in 0..<32 {
            header48[16 + i] = entropy[i]
        }
        let crc = BundledEmulatorCommand.crc32(header48)

        // Write wall_unix_ns (8..16), entropy (16..48), crc32 (48..52) FIRST,
        // then barrier, then magic (0..4) and generation (4..8) so guest never sees partial payload.
        header48.withUnsafeBytes { raw in
            if let src = raw.baseAddress {
                memcpy(base.advanced(by: 8), src.advanced(by: 8), 40)
            }
        }
        u32[12] = crc.littleEndian
        OSMemoryBarrier()
        u32[0] = rsm1Magic.littleEndian
        u32[1] = nextGen.littleEndian
        OSMemoryBarrier()
        _ = msync(mapped, mapLength, MS_SYNC)
        return nextGen
    }
}
