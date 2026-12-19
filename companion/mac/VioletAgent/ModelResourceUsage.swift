// Pure-Foundation per-model SSD (Disk) and Apple silicon unified-memory (RAM)
// telemetry for Settings -> Models.
//
// Disk: measures verified on-disk model assets off the main thread, deduplicating
// by (st_dev, st_ino) so HF snapshot symlinks and shared blobs are never
// double-counted, and caching measurements until asset paths/mtimes change.
//
// RAM: samples Apple silicon unified memory (ri_phys_footprint via
// proc_pid_rusage RUSAGE_INFO_V4) on a throttled timer only while Models is
// visible, attributing standalone worker footprints directly, reporting
// `.shared` for models inside the shared MLX speech daemon, and reporting
// `.unknown` (unavailable) for in-process Core ML models such as Violet Shield
// whose unified memory cannot be isolated from the Mac app footprint.
import Darwin
import Foundation

// MARK: - Public Contract Types

enum ModelDiskUsage: Equatable, Codable, Sendable {
    case absent
    case measured(Int64)

    var bytes: Int64? {
        if case .measured(let value) = self, value > 0 { return value }
        return nil
    }

    var compactLabel: String? {
        guard let bytes else { return nil }
        return "Disk \(ModelByteFormat.compact(bytes))"
    }

    var accessibilityLabel: String? {
        compactLabel
    }
}

enum ModelRAMUsage: Equatable, Codable, Sendable {
    case unloaded
    case measured(Int64)
    case shared
    case unknown

    var bytes: Int64? {
        if case .measured(let value) = self, value > 0 { return value }
        return nil
    }

    var compactLabel: String {
        switch self {
        case .measured(let value):
            return "RAM \(ModelByteFormat.compact(value))"
        case .shared:
            return "RAM shared"
        case .unloaded:
            return "RAM off"
        case .unknown:
            return "RAM —"
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .measured(let value):
            return "RAM \(ModelByteFormat.compact(value))"
        case .shared:
            return "RAM shared"
        case .unloaded:
            return "RAM unloaded"
        case .unknown:
            return "RAM unavailable"
        }
    }
}

struct ModelResourceEntry: Equatable, Codable, Sendable {
    let modelID: String
    var disk: ModelDiskUsage
    var ram: ModelRAMUsage

    init(modelID: String, disk: ModelDiskUsage = .absent, ram: ModelRAMUsage = .unloaded) {
        self.modelID = modelID
        self.disk = disk
        self.ram = ram
    }
}

struct ModelResourceSnapshot: Equatable, Sendable {
    var byModelID: [String: ModelResourceEntry] = [:]
    var sampledAt: Date? = nil
    var sharedSpeechRAM: Int64? = nil

    func entry(for modelID: String) -> ModelResourceEntry? {
        byModelID[modelID]
    }
}

enum ModelByteFormat {
    /// Quiet, compact decimal byte string matching macOS Finder / Activity Monitor
    /// (e.g. "16 GB", "1.4 GB", "420 MB", "512 KB").
    static func compact(_ bytes: Int64) -> String {
        let clamped = max(0, bytes)
        let gb = Double(clamped) / 1_000_000_000.0
        if gb >= 10.0 {
            return "\(Int(gb.rounded())) GB"
        }
        if gb >= 1.0 {
            let rounded = (gb * 10.0).rounded() / 10.0
            if rounded.truncatingRemainder(dividingBy: 1.0) == 0 {
                return "\(Int(rounded)) GB"
            }
            return String(format: "%.1f GB", rounded)
        }
        let mb = Double(clamped) / 1_000_000.0
        if mb >= 1.0 {
            return "\(Int(mb.rounded())) MB"
        }
        let kb = max(1, Int((Double(clamped) / 1_000.0).rounded()))
        return "\(kb) KB"
    }
}

// MARK: - Sampling Context & Asset Roots

struct ModelResourceContext: Equatable, Sendable {
    var inklingAssetsDirectory: URL
    var huggingFaceHubCache: URL
    var locomoRuntimeDirectory: URL
    var shieldResourcesDirectory: URL?
    var environment: [String: String]
    var ttsRepo: String
    /// The speech repositories the app downloads (speech_models.json): what Disk counts for the speech
    /// models is what Remove Speech removes.
    var speechDownloads: [SpeechModelDownload] = SpeechModelDownloads.standard

    // Runtime & process state for RAM attribution
    var inklingInstalled: Bool = false
    var inklingRunning: Bool = false
    var inklingPID: pid_t? = nil
    var speechInstalled: Bool = false
    var speechLoaded: Bool = false
    var speechRunning: Bool = false
    var speechPID: pid_t? = nil
    var locomoInstalled: Bool = false
    var locomoRunning: Bool = false
    var locomoPID: pid_t? = nil
    var shieldLoaded: Bool = false

    init(
        inklingAssetsDirectory: URL,
        huggingFaceHubCache: URL,
        locomoRuntimeDirectory: URL,
        shieldResourcesDirectory: URL? = Bundle.main.resourceURL,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        ttsRepo: String = "gradium/phonon-31m-en",
        inklingInstalled: Bool = false,
        inklingRunning: Bool = false,
        inklingPID: pid_t? = nil,
        speechInstalled: Bool = false,
        speechLoaded: Bool = false,
        speechRunning: Bool = false,
        speechPID: pid_t? = nil,
        locomoInstalled: Bool = false,
        locomoRunning: Bool = false,
        locomoPID: pid_t? = nil,
        shieldLoaded: Bool = false
    ) {
        self.inklingAssetsDirectory = inklingAssetsDirectory
        self.huggingFaceHubCache = huggingFaceHubCache
        self.locomoRuntimeDirectory = locomoRuntimeDirectory
        self.shieldResourcesDirectory = shieldResourcesDirectory
        self.environment = environment
        self.ttsRepo = ttsRepo
        self.inklingInstalled = inklingInstalled
        self.inklingRunning = inklingRunning
        self.inklingPID = inklingPID
        self.speechInstalled = speechInstalled
        self.speechLoaded = speechLoaded
        self.speechRunning = speechRunning
        self.speechPID = speechPID
        self.locomoInstalled = locomoInstalled
        self.locomoRunning = locomoRunning
        self.locomoPID = locomoPID
        self.shieldLoaded = shieldLoaded
    }

    static func defaultHuggingFaceHubCache(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        if let hub = environment["HF_HUB_CACHE"], !hub.isEmpty {
            return URL(fileURLWithPath: hub, isDirectory: true)
        }
        if let hfHome = environment["HF_HOME"], !hfHome.isEmpty {
            return URL(fileURLWithPath: hfHome, isDirectory: true).appendingPathComponent("hub", isDirectory: true)
        }
        return homeDirectory.appendingPathComponent(".cache/huggingface/hub", isDirectory: true)
    }

    static func huggingFaceRepoCacheDirectory(repo: String, hubCache: URL) -> URL {
        let normalized = repo.replacingOccurrences(of: "/", with: "--")
        return hubCache.appendingPathComponent("models--\(normalized)", isDirectory: true)
    }
}

// MARK: - Injectable Protocols

protocol ModelDiskScanner: Sendable {
    func scanVerifiedDiskUsage(context: ModelResourceContext, forceRefresh: Bool) -> [String: ModelDiskUsage]
}

protocol ModelRAMSampler: Sendable {
    /// Returns Apple silicon unified-memory physical footprint (bytes) for `pid`
    /// and its descendant worker processes, or `nil` if unavailable.
    func physicalFootprintBytes(forProcessTreeRootedAt pid: pid_t) -> Int64?
}

// MARK: - File System Disk Scanner (Inode-Deduplicated & Cached)

final class FileSystemModelDiskScanner: ModelDiskScanner, @unchecked Sendable {
    struct InodeKey: Hashable, Sendable {
        let dev: dev_t
        let ino: ino_t
    }

    private struct CacheKey: Equatable {
        let paths: [String]
        let mtimes: [TimeInterval]
    }

    private let lock = NSLock()
    private var cache: [String: (key: CacheKey, usage: ModelDiskUsage)] = [:]

    func invalidateCache() {
        lock.lock()
        cache.removeAll()
        lock.unlock()
    }

    func scanVerifiedDiskUsage(context: ModelResourceContext, forceRefresh: Bool) -> [String: ModelDiskUsage] {
        let modelRoots = verifiedAssetRoots(for: context)
        var results: [String: ModelDiskUsage] = [:]
        // Track seen inodes across the entire scan so any hardlinked or symlinked
        // shared files between models are never double-counted.
        var scanSeenInodes = Set<InodeKey>()

        for (modelID, roots) in modelRoots {
            guard !roots.isEmpty else {
                results[modelID] = .absent
                lock.lock()
                cache.removeValue(forKey: modelID)
                lock.unlock()
                continue
            }

            let key = makeCacheKey(for: roots)
            if !forceRefresh {
                lock.lock()
                let cached = cache[modelID]
                lock.unlock()
                if let cached, cached.key == key {
                    // Still record inodes only if we didn't skip; for disjoint verified roots
                    // cached entries are already deduplicated per model.
                    results[modelID] = cached.usage
                    continue
                }
            }

            let bytes = measureUniqueBytes(in: roots, seenInodes: &scanSeenInodes)
            let usage: ModelDiskUsage = bytes > 0 ? .measured(bytes) : .absent
            lock.lock()
            cache[modelID] = (key, usage)
            lock.unlock()
            results[modelID] = usage
        }
        return results
    }

    /// Computes the verified on-disk asset directories for each model.
    /// Never includes partial download staging folders (`.checkpoint-download`),
    /// shared Python virtualenvs, or the top-level HuggingFace cache root.
    func verifiedAssetRoots(for context: ModelResourceContext) -> [(String, [URL])] {
        let fm = FileManager.default
        var list: [(String, [URL])] = []

        // 1. Inkling 2 Mini: verified checkpoint + nanoattention runtime + optional draft
        var inklingRoots: [URL] = []
        let assets = context.inklingAssetsDirectory
        let checkpointPath = context.environment["VIOLET_INKLING_SNAPSHOT"]
            ?? assets.appendingPathComponent("checkpoint").path
        let checkpointURL = URL(fileURLWithPath: checkpointPath, isDirectory: true)
        if fm.isReadableFile(atPath: checkpointURL.appendingPathComponent("config.json").path) {
            inklingRoots.append(checkpointURL)
        }
        let runtimeURL = assets.appendingPathComponent(InklingAssetProbe.runtimeDirectoryName, isDirectory: true)
        if fm.isExecutableFile(atPath: runtimeURL.appendingPathComponent("nano").path),
           fm.isReadableFile(atPath: runtimeURL.appendingPathComponent("tools/inkling_adapter.py").path) {
            inklingRoots.append(runtimeURL)
        }
        let draftURL = context.environment["VIOLET_DFLASH_SNAPSHOT"].flatMap {
            $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true)
        } ?? assets.appendingPathComponent("draft", isDirectory: true)
        if fm.isReadableFile(atPath: draftURL.appendingPathComponent("model.safetensors").path) {
            inklingRoots.append(draftURL)
        }
        list.append(("inkling-llm", inklingRoots))

        // 2. The 5 speech models: each attributed strictly to its own HuggingFace repo cache directory
        let speechRepos: [(String, [String])] = ["voice-vad", "voice-asr-stream", "voice-asr-final", "voice-turn", "voice-tts"].map { id in
            // VIOLET_TTS names another voice model: Disk counts the one in use.
            (id, context.speechDownloads.filter { $0.id == id }.map { $0.repo == LocalModelInventory.defaultTTSRepo ? context.ttsRepo : $0.repo })
        }
        for (modelID, repos) in speechRepos {
            let existing = repos
                .map { ModelResourceContext.huggingFaceRepoCacheDirectory(repo: $0, hubCache: context.huggingFaceHubCache) }
                .filter { hasVerifiedRepoFiles(at: $0) }
            list.append((modelID, existing))
        }

        // 3. Optional Locomo Music: verified GGUF runtime directory if present
        let locomoDir = context.locomoRuntimeDirectory
        if fm.fileExists(atPath: locomoDir.appendingPathComponent("runtime-manifest.json").path) {
            list.append(("locomo-music", [locomoDir]))
        } else {
            list.append(("locomo-music", []))
        }

        // 4. Violet Shield: compiled Core ML models and tokenizer inside the app bundle.
        // Only count when all assets required by ShieldModel.load() are installed.
        if let shieldResources = context.shieldResourcesDirectory {
            let embedder = shieldResources.appendingPathComponent("VioletShieldEmbedder.mlmodelc", isDirectory: true)
            let head = shieldResources.appendingPathComponent("VioletShieldHead.mlmodelc", isDirectory: true)
            let tokenizer = shieldResources.appendingPathComponent("ShieldTokenizer", isDirectory: true)
            var embIsDir: ObjCBool = false
            var headIsDir: ObjCBool = false
            var tokIsDir: ObjCBool = false
            if fm.fileExists(atPath: embedder.path, isDirectory: &embIsDir), embIsDir.boolValue,
               fm.fileExists(atPath: head.path, isDirectory: &headIsDir), headIsDir.boolValue,
               fm.fileExists(atPath: tokenizer.path, isDirectory: &tokIsDir), tokIsDir.boolValue,
               fm.isReadableFile(atPath: tokenizer.appendingPathComponent("tokenizer.json").path),
               fm.isReadableFile(atPath: tokenizer.appendingPathComponent("tokenizer_config.json").path) {
                list.append(("violet-shield", [embedder, head, tokenizer]))
            } else {
                list.append(("violet-shield", []))
            }
        } else {
            list.append(("violet-shield", []))
        }

        return list
    }

    private func hasVerifiedRepoFiles(at repoDir: URL) -> Bool {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: repoDir.path, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        let snapshots = repoDir.appendingPathComponent("snapshots", isDirectory: true)
        if let revDirs = try? fm.contentsOfDirectory(atPath: snapshots.path), !revDirs.isEmpty {
            return true
        }
        let blobs = repoDir.appendingPathComponent("blobs", isDirectory: true)
        if let blobFiles = try? fm.contentsOfDirectory(atPath: blobs.path), !blobFiles.isEmpty {
            return true
        }
        return false
    }

    private func makeCacheKey(for roots: [URL]) -> CacheKey {
        let fm = FileManager.default
        let paths = roots.map(\.path).sorted()
        let mtimes: [TimeInterval] = paths.map { path in
            var st = stat()
            guard stat(path, &st) == 0 else { return -1 }
            // Also include blobs/, snapshots/, or weights/ mtime if present so updates invalidate the cache.
            var latest = TimeInterval(st.st_mtimespec.tv_sec) + TimeInterval(st.st_mtimespec.tv_nsec) / 1e9
            for sub in ["blobs", "snapshots", "weights"] {
                let subPath = (path as NSString).appendingPathComponent(sub)
                if fm.fileExists(atPath: subPath), stat(subPath, &st) == 0 {
                    let subTime = TimeInterval(st.st_mtimespec.tv_sec) + TimeInterval(st.st_mtimespec.tv_nsec) / 1e9
                    if subTime > latest { latest = subTime }
                }
            }
            return latest
        }
        return CacheKey(paths: paths, mtimes: mtimes)
    }

    /// Recursively sums regular file sizes under `roots`, deduplicating by resolved
    /// `(st_dev, st_ino)` so symlinks and hardlinks are counted at most once.
    func measureUniqueBytes(in roots: [URL], seenInodes: inout Set<InodeKey>) -> Int64 {
        let fm = FileManager.default
        var total: Int64 = 0
        for root in roots {
            var st = stat()
            if stat(root.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG {
                let key = InodeKey(dev: st.st_dev, ino: st.st_ino)
                if seenInodes.insert(key).inserted {
                    total += Int64(st.st_size)
                }
                continue
            }
            guard let enumerator = fm.enumerator(
                at: root,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }
            for case let fileURL as URL in enumerator {
                // Use stat() (follows symlinks) so a snapshot symlink resolves to its
                // target blob's (st_dev, st_ino) and is deduplicated against blobs/.
                var fst = stat()
                guard stat(fileURL.path, &fst) == 0 else { continue }
                guard (fst.st_mode & S_IFMT) == S_IFREG else { continue }
                let key = InodeKey(dev: fst.st_dev, ino: fst.st_ino)
                if seenInodes.insert(key).inserted {
                    total += Int64(fst.st_size)
                }
            }
        }
        return total
    }
}

// MARK: - Darwin Apple Silicon Unified Memory Sampler

final class DarwinProcessMemorySampler: ModelRAMSampler, @unchecked Sendable {
    func physicalFootprintBytes(forProcessTreeRootedAt pid: pid_t) -> Int64? {
        guard pid > 0 else { return nil }
        let pids = collectProcessTree(root: pid)
        guard !pids.isEmpty else { return nil }
        var total: Int64 = 0
        var measuredAny = false
        for p in pids {
            if let footprint = singleProcessFootprint(pid: p) {
                total += footprint
                measuredAny = true
            }
        }
        return measuredAny ? total : nil
    }

    private func singleProcessFootprint(pid: pid_t) -> Int64? {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) { ptr -> Int32 in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rusagePtr in
                proc_pid_rusage(pid, RUSAGE_INFO_V4, rusagePtr)
            }
        }
        guard result == 0 else { return nil }
        let footprint = Int64(bitPattern: info.ri_phys_footprint)
        return footprint >= 0 ? footprint : nil
    }

    func collectProcessTree(root: pid_t) -> [pid_t] {
        var visited = Set<pid_t>()
        var queue: [pid_t] = [root]
        var result: [pid_t] = []
        while let current = queue.first {
            queue.removeFirst()
            guard current > 0, visited.insert(current).inserted else { continue }
            result.append(current)
            for child in childPIDs(of: current) where !visited.contains(child) {
                queue.append(child)
            }
        }
        return result
    }

    private func childPIDs(of pid: pid_t) -> [pid_t] {
        let initialCount = proc_listchildpids(pid, nil, 0)
        guard initialCount > 0 else { return [] }
        let capacity = Int(initialCount) + 16
        var buffer = [pid_t](repeating: 0, count: capacity)
        let bytes = Int32(capacity * MemoryLayout<pid_t>.stride)
        let written = proc_listchildpids(pid, &buffer, bytes)
        guard written > 0 else { return [] }
        // The buffer size is in bytes, but proc_listchildpids returns a PID count.
        let count = min(capacity, Int(written))
        return Array(buffer.prefix(count)).filter { $0 > 0 }
    }
}

// MARK: - Model Resource Monitor (Throttled Visible-Only RAM + Off-Main Disk)

final class ModelResourceMonitor {
    private let diskScanner: any ModelDiskScanner
    private let ramSampler: any ModelRAMSampler
    private let sampleInterval: TimeInterval
    private let scanQueue: DispatchQueue
    private let dispatchToMain: (@escaping () -> Void) -> Void

    private var context: ModelResourceContext
    private var isVisible = false
    private var timer: DispatchSourceTimer?
    private var cachedDisk: [String: ModelDiskUsage] = [:]
    private var scanInFlight = false
    private var pendingForceDiskRescan = false

    private(set) var snapshot = ModelResourceSnapshot()
    var onChange: ((ModelResourceSnapshot) -> Void)?

    init(
        context: ModelResourceContext,
        diskScanner: any ModelDiskScanner = FileSystemModelDiskScanner(),
        ramSampler: any ModelRAMSampler = DarwinProcessMemorySampler(),
        sampleInterval: TimeInterval = 2.5,
        scanQueue: DispatchQueue = DispatchQueue(label: "com.immortal.violet.model-resources", qos: .utility),
        dispatchToMain: @escaping (@escaping () -> Void) -> Void = { block in
            if Thread.isMainThread { block() }
            else { DispatchQueue.main.async(execute: block) }
        }
    ) {
        self.context = context
        self.diskScanner = diskScanner
        self.ramSampler = ramSampler
        self.sampleInterval = sampleInterval
        self.scanQueue = scanQueue
        self.dispatchToMain = dispatchToMain
    }

    deinit {
        stopTimer()
    }

    func setVisible(_ visible: Bool) {
        guard visible != isVisible else { return }
        isVisible = visible
        if visible {
            startTimer()
            refresh(forceDiskRescan: false)
        } else {
            stopTimer()
        }
    }

    func updateContext(_ newContext: ModelResourceContext, forceDiskRescan: Bool = false) {
        let lifecycleChanged = newContext.inklingInstalled != context.inklingInstalled
            || newContext.inklingRunning != context.inklingRunning
            || newContext.inklingPID != context.inklingPID
            || newContext.speechInstalled != context.speechInstalled
            || newContext.speechLoaded != context.speechLoaded
            || newContext.speechRunning != context.speechRunning
            || newContext.speechPID != context.speechPID
            || newContext.locomoInstalled != context.locomoInstalled
            || newContext.locomoRunning != context.locomoRunning
            || newContext.locomoPID != context.locomoPID
            || newContext.shieldResourcesDirectory != context.shieldResourcesDirectory
            || newContext.shieldLoaded != context.shieldLoaded
        context = newContext
        if forceDiskRescan || lifecycleChanged || isVisible {
            refresh(forceDiskRescan: forceDiskRescan)
        }
    }

    func refresh(forceDiskRescan: Bool = false) {
        if scanInFlight {
            if forceDiskRescan { pendingForceDiskRescan = true }
            return
        }
        scanInFlight = true
        let currentContext = context
        let diskScanner = self.diskScanner
        let ramSampler = self.ramSampler

        scanQueue.async { [weak self] in
            guard let self else { return }
            let diskMap = diskScanner.scanVerifiedDiskUsage(context: currentContext, forceRefresh: forceDiskRescan)
            let ramMap = Self.sampleRAM(context: currentContext, sampler: ramSampler)
            let now = Date()

            let allIDs = Set(diskMap.keys).union(ramMap.keys)
            var entries: [String: ModelResourceEntry] = [:]
            for id in allIDs {
                entries[id] = ModelResourceEntry(
                    modelID: id,
                    disk: diskMap[id] ?? .absent,
                    ram: ramMap[id] ?? .unloaded
                )
            }
            let sharedSpeechRAM = currentContext.speechPID.flatMap {
                ramSampler.physicalFootprintBytes(forProcessTreeRootedAt: $0)
            }
            let next = ModelResourceSnapshot(byModelID: entries, sampledAt: now, sharedSpeechRAM: sharedSpeechRAM)

            self.dispatchToMain { [weak self] in
                guard let self else { return }
                self.cachedDisk = diskMap
                self.scanInFlight = false
                if next.byModelID != self.snapshot.byModelID
                    || next.sharedSpeechRAM != self.snapshot.sharedSpeechRAM
                    || self.snapshot.sampledAt == nil {
                    self.snapshot = next
                    self.onChange?(next)
                }
                if self.pendingForceDiskRescan {
                    self.pendingForceDiskRescan = false
                    self.refresh(forceDiskRescan: true)
                }
            }
        }
    }

    static func sampleRAM(context: ModelResourceContext, sampler: any ModelRAMSampler) -> [String: ModelRAMUsage] {
        var ram: [String: ModelRAMUsage] = [:]

        // 1. Inkling 2 Mini runs in its own standalone worker process.
        if context.inklingRunning {
            if let pid = context.inklingPID, let bytes = sampler.physicalFootprintBytes(forProcessTreeRootedAt: pid), bytes > 0 {
                ram["inkling-llm"] = .measured(bytes)
            } else {
                ram["inkling-llm"] = .unknown
            }
        } else {
            ram["inkling-llm"] = .unloaded
        }

        // 2. The 5 speech models share a single MLX speech daemon without defensible
        // per-model RAM attribution -> report `.shared` when loaded/running, `.unloaded` otherwise.
        let speechActive = context.speechLoaded || context.speechRunning
        for id in ModelInstallUnit.speechStack.modelIDs {
            ram[id] = speechActive ? .shared : .unloaded
        }

        // 3. Optional Locomo Music
        if context.locomoRunning {
            if let pid = context.locomoPID, let bytes = sampler.physicalFootprintBytes(forProcessTreeRootedAt: pid), bytes > 0 {
                ram["locomo-music"] = .measured(bytes)
            } else {
                ram["locomo-music"] = .unknown
            }
        } else {
            ram["locomo-music"] = .unloaded
        }

        // 4. Violet Shield runs in-process inside Violet Agent via Core ML.
        // Core ML exposes no per-model unified-memory query and shares the Mac app
        // process (UI, Metal layers, PhoneMirrorView), so never attribute the full
        // Mac app footprint to Shield: report `.unknown` ("RAM —" / unavailable)
        // when loaded and `.unloaded` ("RAM off") when inactive.
        ram["violet-shield"] = context.shieldLoaded ? .unknown : .unloaded

        return ram
    }

    private func startTimer() {
        stopTimer()
        let t = DispatchSource.makeTimerSource(queue: scanQueue)
        t.schedule(deadline: .now() + sampleInterval, repeating: sampleInterval, leeway: .milliseconds(250))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            self.dispatchToMain { [weak self] in
                guard let self, self.isVisible else { return }
                self.refresh(forceDiskRescan: false)
            }
        }
        timer = t
        t.resume()
    }

    private func stopTimer() {
        timer?.cancel()
        timer = nil
    }
}

// MARK: - Fixture Snapshots (Dev Preview & Tests)

extension ModelResourceSnapshot {
    static func fixture(_ mode: ModelInstallFixtureMode) -> ModelResourceSnapshot {
        let now = Date()
        switch mode {
        case .idle, .downloading:
            return ModelResourceSnapshot(
                byModelID: [
                    "inkling-llm": ModelResourceEntry(modelID: "inkling-llm", disk: .absent, ram: .unloaded),
                    "voice-vad": ModelResourceEntry(modelID: "voice-vad", disk: .absent, ram: .unloaded),
                    "voice-asr-stream": ModelResourceEntry(modelID: "voice-asr-stream", disk: .absent, ram: .unloaded),
                    "voice-asr-final": ModelResourceEntry(modelID: "voice-asr-final", disk: .absent, ram: .unloaded),
                    "voice-turn": ModelResourceEntry(modelID: "voice-turn", disk: .absent, ram: .unloaded),
                    "voice-tts": ModelResourceEntry(modelID: "voice-tts", disk: .absent, ram: .unloaded),
                    "locomo-music": ModelResourceEntry(modelID: "locomo-music", disk: .absent, ram: .unloaded),
                    "violet-shield": ModelResourceEntry(modelID: "violet-shield", disk: .absent, ram: .unloaded),
                ],
                sampledAt: now
            )
        case .failed, .resumable, .cancelled:
            // Speech stack installed (stopped), Inkling not yet verified on disk.
            return ModelResourceSnapshot(
                byModelID: [
                    "inkling-llm": ModelResourceEntry(modelID: "inkling-llm", disk: .absent, ram: .unloaded),
                    "voice-vad": ModelResourceEntry(modelID: "voice-vad", disk: .measured(2_400_000), ram: .unloaded),
                    "voice-asr-stream": ModelResourceEntry(modelID: "voice-asr-stream", disk: .measured(620_000_000), ram: .unloaded),
                    "voice-asr-final": ModelResourceEntry(modelID: "voice-asr-final", disk: .measured(640_000_000), ram: .unloaded),
                    "voice-turn": ModelResourceEntry(modelID: "voice-turn", disk: .measured(48_000_000), ram: .unloaded),
                    "voice-tts": ModelResourceEntry(modelID: "voice-tts", disk: .measured(135_000_000), ram: .unloaded),
                    "locomo-music": ModelResourceEntry(modelID: "locomo-music", disk: .absent, ram: .unloaded),
                    "violet-shield": ModelResourceEntry(modelID: "violet-shield", disk: .measured(307_000_000), ram: .unloaded),
                ],
                sampledAt: now
            )
        case .stopped:
            // All required models installed on disk, not running -> Disk measured + RAM off.
            return ModelResourceSnapshot(
                byModelID: [
                    "inkling-llm": ModelResourceEntry(modelID: "inkling-llm", disk: .measured(16_400_000_000), ram: .unloaded),
                    "voice-vad": ModelResourceEntry(modelID: "voice-vad", disk: .measured(2_400_000), ram: .unloaded),
                    "voice-asr-stream": ModelResourceEntry(modelID: "voice-asr-stream", disk: .measured(620_000_000), ram: .unloaded),
                    "voice-asr-final": ModelResourceEntry(modelID: "voice-asr-final", disk: .measured(640_000_000), ram: .unloaded),
                    "voice-turn": ModelResourceEntry(modelID: "voice-turn", disk: .measured(48_000_000), ram: .unloaded),
                    "voice-tts": ModelResourceEntry(modelID: "voice-tts", disk: .measured(135_000_000), ram: .unloaded),
                    "locomo-music": ModelResourceEntry(modelID: "locomo-music", disk: .absent, ram: .unloaded),
                    "violet-shield": ModelResourceEntry(modelID: "violet-shield", disk: .measured(307_000_000), ram: .unloaded),
                ],
                sampledAt: now
            )
        case .ready:
            // Running: Inkling standalone worker measured (21 GB), 5 speech models shared MLX daemon,
            // Violet Shield in-process Core ML (RAM unavailable rather than counting full Mac app).
            return ModelResourceSnapshot(
                byModelID: [
                    "inkling-llm": ModelResourceEntry(modelID: "inkling-llm", disk: .measured(16_400_000_000), ram: .measured(21_000_000_000)),
                    "voice-vad": ModelResourceEntry(modelID: "voice-vad", disk: .measured(2_400_000), ram: .shared),
                    "voice-asr-stream": ModelResourceEntry(modelID: "voice-asr-stream", disk: .measured(620_000_000), ram: .shared),
                    "voice-asr-final": ModelResourceEntry(modelID: "voice-asr-final", disk: .measured(640_000_000), ram: .shared),
                    "voice-turn": ModelResourceEntry(modelID: "voice-turn", disk: .measured(48_000_000), ram: .shared),
                    "voice-tts": ModelResourceEntry(modelID: "voice-tts", disk: .measured(135_000_000), ram: .shared),
                    "locomo-music": ModelResourceEntry(modelID: "locomo-music", disk: .absent, ram: .unloaded),
                    "violet-shield": ModelResourceEntry(modelID: "violet-shield", disk: .measured(307_000_000), ram: .unknown),
                ],
                sampledAt: now
            )
        }
    }
}
