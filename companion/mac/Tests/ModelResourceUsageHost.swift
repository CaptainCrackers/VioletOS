// Compile alongside VioletAgent/ModelResourceUsage.swift and VioletAgent/ModelInstaller.swift
// and run the resulting host executable.
import Darwin
import Foundation

private func check(_ condition: @autoclosure () -> Bool, _ message: String = "Assertion failed", line: UInt = #line) {
    if !condition() {
        fatalError("ModelResourceUsageHost.swift:\(line): \(message)")
    }
}

private final class StubDiskScanner: ModelDiskScanner, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var scanCount = 0
    private(set) var ranOffMainThread = true
    var results: [String: ModelDiskUsage] = [:]

    func scanVerifiedDiskUsage(context: ModelResourceContext, forceRefresh: Bool) -> [String: ModelDiskUsage] {
        lock.lock()
        scanCount += 1
        if Thread.isMainThread {
            ranOffMainThread = false
        }
        let out = results
        lock.unlock()
        return out
    }
}

private final class StubRAMSampler: ModelRAMSampler, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var sampleCount = 0
    var footprints: [pid_t: Int64] = [:]

    func physicalFootprintBytes(forProcessTreeRootedAt pid: pid_t) -> Int64? {
        lock.lock()
        sampleCount += 1
        let val = footprints[pid]
        lock.unlock()
        return val
    }
}

@main
enum ModelResourceUsageHost {
    static func main() throws {
        try testVerifiedDiskSizingAndNoDoubleCounting()
        try testDiskCachingAndInvalidationOnAssetChange()
        try testShieldCompiledAssetDiskAndInProcessRAM()
        testRAMAttributionAndDistinctions()
        try testDarwinProcessMemorySamplerSelf()
        testMonitorOffMainThreadAndVisibilityThrottling()
        testFormattingAndFixtures()
        print("ModelResourceUsageHost: all 7 test suites passed")
    }

    private static func testVerifiedDiskSizingAndNoDoubleCounting() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("violet-disk-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let inklingAssets = root.appendingPathComponent("Inkling", isDirectory: true)
        let hfHub = root.appendingPathComponent("hf-hub", isDirectory: true)
        let locomoDir = root.appendingPathComponent("locomo", isDirectory: true)
        let sharedVenv = root.appendingPathComponent("voice-env", isDirectory: true)
        try fm.createDirectory(at: inklingAssets, withIntermediateDirectories: true)
        try fm.createDirectory(at: hfHub, withIntermediateDirectories: true)
        try fm.createDirectory(at: locomoDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: sharedVenv, withIntermediateDirectories: true)

        // Create unverified partial staging + shared venv + unrelated HF cache file: MUST NOT be counted!
        let partialStage = inklingAssets.appendingPathComponent(".checkpoint-download", isDirectory: true)
        try fm.createDirectory(at: partialStage, withIntermediateDirectories: true)
        try Data(repeating: 0xAA, count: 500_000).write(to: partialStage.appendingPathComponent("partial.safetensors"))
        try Data(repeating: 0xBB, count: 900_000).write(to: sharedVenv.appendingPathComponent("shared-lib.so"))
        try Data(repeating: 0xCC, count: 700_000).write(to: hfHub.appendingPathComponent("unrelated.bin"))

        let context = ModelResourceContext(
            inklingAssetsDirectory: inklingAssets,
            huggingFaceHubCache: hfHub,
            locomoRuntimeDirectory: locomoDir,
            environment: [:]
        )
        let scanner = FileSystemModelDiskScanner()

        // Before verified assets exist -> all absent
        let emptyScan = scanner.scanVerifiedDiskUsage(context: context, forceRefresh: true)
        check(emptyScan["inkling-llm"] == .absent, "Partial staging must not count as verified Inkling disk usage")
        check(emptyScan["voice-vad"] == .absent)
        check(emptyScan["locomo-music"] == .absent)

        // Install verified Inkling checkpoint (1000 + 4000 bytes) + hardlink to same blob (must NOT double count!)
        let ckpt = inklingAssets.appendingPathComponent("checkpoint", isDirectory: true)
        try fm.createDirectory(at: ckpt, withIntermediateDirectories: true)
        let cfg = ckpt.appendingPathComponent("config.json")
        let weights = ckpt.appendingPathComponent("model.safetensors")
        let weightsHardlink = ckpt.appendingPathComponent("model-hardlink.safetensors")
        try Data(repeating: 0x01, count: 1000).write(to: cfg)
        try Data(repeating: 0x02, count: 4000).write(to: weights)
        try fm.linkItem(at: weights, to: weightsHardlink)

        // Install verified HF speech repo (silero-vad) with blobs/ + snapshots/ symlink to blob (must NOT double count!)
        let vadRepo = ModelResourceContext.huggingFaceRepoCacheDirectory(repo: "mlx-community/silero-vad", hubCache: hfHub)
        let vadBlobs = vadRepo.appendingPathComponent("blobs", isDirectory: true)
        let vadSnap = vadRepo.appendingPathComponent("snapshots/rev1", isDirectory: true)
        try fm.createDirectory(at: vadBlobs, withIntermediateDirectories: true)
        try fm.createDirectory(at: vadSnap, withIntermediateDirectories: true)
        let blobFile = vadBlobs.appendingPathComponent("abc123")
        try Data(repeating: 0x03, count: 25_000).write(to: blobFile)
        try fm.createSymbolicLink(at: vadSnap.appendingPathComponent("model.safetensors"), withDestinationURL: blobFile)

        // Hardlink the same blob into a second speech repo to verify cross-model inode dedup as well
        let turnRepo = ModelResourceContext.huggingFaceRepoCacheDirectory(repo: "mlx-community/smart-turn-v3", hubCache: hfHub)
        let turnBlobs = turnRepo.appendingPathComponent("blobs", isDirectory: true)
        try fm.createDirectory(at: turnBlobs, withIntermediateDirectories: true)
        try fm.linkItem(at: blobFile, to: turnBlobs.appendingPathComponent("shared-blob"))
        try Data(repeating: 0x04, count: 8_000).write(to: turnBlobs.appendingPathComponent("unique-turn-blob"))

        let scan = scanner.scanVerifiedDiskUsage(context: context, forceRefresh: true)
        check(scan["inkling-llm"] == .measured(5000), "Expected 5000 bytes (hardlink deduped), got \(String(describing: scan["inkling-llm"]))")
        check(scan["voice-vad"] == .measured(25_000), "Expected 25000 bytes (HF symlink deduped), got \(String(describing: scan["voice-vad"]))")
        check(scan["voice-turn"] == .measured(8_000), "Expected 8000 bytes (shared inode not double-counted), got \(String(describing: scan["voice-turn"]))")
        check(scan["voice-tts"] == .absent, "Uninstalled speech models must remain .absent")
        check(scan["locomo-music"] == .absent)

        // What Disk counts for Speech is the app's download list: the one Remove Speech deletes by.
        var listed = context
        listed.speechDownloads = [SpeechModelDownload(id: "voice-turn", repo: "mlx-community/silero-vad")]
        let byList = scanner.scanVerifiedDiskUsage(context: listed, forceRefresh: true)
        check(byList["voice-turn"] == .measured(25_000), "the list decides which repository a model's Disk figure counts")
        check(byList["voice-vad"] == .absent, "a model the list names no repository for counts nothing")
        // Both voice repositories count for the voice model, and VIOLET_TTS replaces only the model itself.
        listed.speechDownloads = SpeechModelDownloads.standard
        listed.ttsRepo = "someone/another-voice"
        let otherVoice = ModelResourceContext.huggingFaceRepoCacheDirectory(repo: listed.ttsRepo, hubCache: hfHub)
        try fm.createDirectory(at: otherVoice.appendingPathComponent("snapshots/rev1"), withIntermediateDirectories: true)
        try fm.createDirectory(at: otherVoice.appendingPathComponent("blobs"), withIntermediateDirectories: true)
        try Data(repeating: 0x05, count: 3_000).write(to: otherVoice.appendingPathComponent("blobs/voice"))
        try fm.createSymbolicLink(at: otherVoice.appendingPathComponent("snapshots/rev1/model.safetensors"),
                                  withDestinationURL: otherVoice.appendingPathComponent("blobs/voice"))
        check(scanner.scanVerifiedDiskUsage(context: listed, forceRefresh: true)["voice-tts"] == .measured(3_000),
              "another voice model is counted in place of the default one")
    }

    private static func testDiskCachingAndInvalidationOnAssetChange() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("violet-disk-cache-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let inklingAssets = root.appendingPathComponent("Inkling", isDirectory: true)
        let ckpt = inklingAssets.appendingPathComponent("checkpoint", isDirectory: true)
        try fm.createDirectory(at: ckpt, withIntermediateDirectories: true)
        try Data(repeating: 0x01, count: 2000).write(to: ckpt.appendingPathComponent("config.json"))

        let context = ModelResourceContext(
            inklingAssetsDirectory: inklingAssets,
            huggingFaceHubCache: root.appendingPathComponent("hf-hub", isDirectory: true),
            locomoRuntimeDirectory: root.appendingPathComponent("locomo", isDirectory: true),
            environment: [:]
        )
        let scanner = FileSystemModelDiskScanner()

        // 1. Initial scan
        let first = scanner.scanVerifiedDiskUsage(context: context, forceRefresh: false)
        check(first["inkling-llm"] == .measured(2000))

        // 2. Add a new file (bumps directory mtime) -> cache invalidates automatically
        Thread.sleep(forTimeInterval: 0.02)
        try Data(repeating: 0x02, count: 3500).write(to: ckpt.appendingPathComponent("weights.safetensors"))
        let updated = scanner.scanVerifiedDiskUsage(context: context, forceRefresh: false)
        check(updated["inkling-llm"] == .measured(5500), "Expected 5500 after adding weights, got \(String(describing: updated["inkling-llm"]))")

        // 3. Remove checkpoint -> becomes .absent
        try fm.removeItem(at: ckpt)
        let removed = scanner.scanVerifiedDiskUsage(context: context, forceRefresh: false)
        check(removed["inkling-llm"] == .absent, "Removed asset must report .absent")
    }

    private static func testShieldCompiledAssetDiskAndInProcessRAM() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("violet-shield-res-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let resources = root.appendingPathComponent("Resources", isDirectory: true)
        try fm.createDirectory(at: resources, withIntermediateDirectories: true)

        let context = ModelResourceContext(
            inklingAssetsDirectory: root.appendingPathComponent("Inkling", isDirectory: true),
            huggingFaceHubCache: root.appendingPathComponent("hf-hub", isDirectory: true),
            locomoRuntimeDirectory: root.appendingPathComponent("locomo", isDirectory: true),
            shieldResourcesDirectory: resources,
            environment: [:]
        )
        let scanner = FileSystemModelDiskScanner()

        // 1. Missing assets -> .absent
        let empty = scanner.scanVerifiedDiskUsage(context: context, forceRefresh: true)
        check(empty["violet-shield"] == .absent, "Missing Shield assets must report .absent")

        // 2. Partial assets (missing ShieldTokenizer) -> still .absent
        let embDir = resources.appendingPathComponent("VioletShieldEmbedder.mlmodelc", isDirectory: true)
        let headDir = resources.appendingPathComponent("VioletShieldHead.mlmodelc", isDirectory: true)
        try fm.createDirectory(at: embDir.appendingPathComponent("weights", isDirectory: true), withIntermediateDirectories: true)
        try fm.createDirectory(at: headDir.appendingPathComponent("weights", isDirectory: true), withIntermediateDirectories: true)
        let embWeight = embDir.appendingPathComponent("weights/weight.bin")
        let headWeight = headDir.appendingPathComponent("weights/weight.bin")
        try Data(repeating: 0x11, count: 120_000).write(to: embWeight)
        try Data(repeating: 0x22, count: 12_000).write(to: headWeight)
        let partial = scanner.scanVerifiedDiskUsage(context: context, forceRefresh: true)
        check(partial["violet-shield"] == .absent, "Partial Shield assets without tokenizer must report .absent")

        // 3. Complete compiled assets + shared hardlink/symlink -> counted once
        let tokDir = resources.appendingPathComponent("ShieldTokenizer", isDirectory: true)
        try fm.createDirectory(at: tokDir, withIntermediateDirectories: true)
        try Data(repeating: 0x33, count: 30_000).write(to: tokDir.appendingPathComponent("tokenizer.json"))
        try Data(repeating: 0x44, count: 1_500).write(to: tokDir.appendingPathComponent("tokenizer_config.json"))
        try fm.linkItem(at: headWeight, to: embDir.appendingPathComponent("weights/shared-hardlink.bin"))
        try fm.createSymbolicLink(at: tokDir.appendingPathComponent("shared-symlink.bin"), withDestinationURL: embWeight)
        // Unrelated app resource in same directory must NOT be counted as Shield
        try Data(repeating: 0x99, count: 999_999).write(to: resources.appendingPathComponent("AppIcon.icns"))

        let full = scanner.scanVerifiedDiskUsage(context: context, forceRefresh: true)
        let expected: Int64 = 120_000 + 12_000 + 30_000 + 1_500
        check(full["violet-shield"] == .measured(expected),
              "Expected Shield disk \(expected) (shared files counted once), got \(String(describing: full["violet-shield"]))")

        // 4. RAM attribution: unloaded -> .unloaded, loaded -> .unknown (never samples host app PID)
        let sampler = StubRAMSampler()
        sampler.footprints[getpid()] = 500_000_000
        var unloadedCtx = context
        unloadedCtx.shieldLoaded = false
        let unloadedRAM = ModelResourceMonitor.sampleRAM(context: unloadedCtx, sampler: sampler)
        check(unloadedRAM["violet-shield"] == .unloaded)
        check(sampler.sampleCount == 0, "Unloaded Shield must not sample any process footprint")

        var loadedCtx = context
        loadedCtx.shieldLoaded = true
        let loadedRAM = ModelResourceMonitor.sampleRAM(context: loadedCtx, sampler: sampler)
        check(loadedRAM["violet-shield"] == .unknown,
              "In-process Shield must report .unknown rather than attributing full Mac app RAM")
        check(sampler.sampleCount == 0, "In-process Shield must not sample the Mac app PID")
    }

    private static func testRAMAttributionAndDistinctions() {
        let sampler = StubRAMSampler()
        sampler.footprints[4242] = 21_000_000_000
        sampler.footprints[9999] = 6_400_000_000

        let base = URL(fileURLWithPath: "/tmp")

        // 1. Stopped / unloaded -> .unloaded everywhere
        let stoppedCtx = ModelResourceContext(
            inklingAssetsDirectory: base,
            huggingFaceHubCache: base,
            locomoRuntimeDirectory: base,
            inklingInstalled: true,
            inklingRunning: false,
            inklingPID: nil,
            speechInstalled: true,
            speechLoaded: false,
            speechRunning: false,
            locomoInstalled: true,
            locomoRunning: false,
            locomoPID: nil
        )
        let stoppedRAM = ModelResourceMonitor.sampleRAM(context: stoppedCtx, sampler: sampler)
        check(stoppedRAM["inkling-llm"] == .unloaded)
        for id in ModelInstallUnit.speechStack.modelIDs {
            check(stoppedRAM[id] == .unloaded)
        }
        check(stoppedRAM["locomo-music"] == .unloaded)

        // 2. Running with Inkling PID + shared MLX speech daemon + Locomo PID
        let runningCtx = ModelResourceContext(
            inklingAssetsDirectory: base,
            huggingFaceHubCache: base,
            locomoRuntimeDirectory: base,
            inklingInstalled: true,
            inklingRunning: true,
            inklingPID: 4242,
            speechInstalled: true,
            speechLoaded: true,
            speechRunning: true,
            locomoInstalled: true,
            locomoRunning: true,
            locomoPID: 9999
        )
        let runningRAM = ModelResourceMonitor.sampleRAM(context: runningCtx, sampler: sampler)
        check(runningRAM["inkling-llm"] == .measured(21_000_000_000))
        for id in ModelInstallUnit.speechStack.modelIDs {
            check(runningRAM[id] == .shared, "Speech model \(id) in shared MLX daemon must report .shared")
        }
        check(runningRAM["locomo-music"] == .measured(6_400_000_000))

        // 3. Running but PID/footprint unavailable -> .unknown (never confused with .unloaded)
        let unknownCtx = ModelResourceContext(
            inklingAssetsDirectory: base,
            huggingFaceHubCache: base,
            locomoRuntimeDirectory: base,
            inklingInstalled: true,
            inklingRunning: true,
            inklingPID: nil,
            speechInstalled: false,
            speechLoaded: false,
            speechRunning: false,
            locomoInstalled: true,
            locomoRunning: true,
            locomoPID: 7777 // not in sampler map -> nil footprint
        )
        let unknownRAM = ModelResourceMonitor.sampleRAM(context: unknownCtx, sampler: sampler)
        check(unknownRAM["inkling-llm"] == .unknown, "Running Inkling with nil PID must report .unknown")
        check(unknownRAM["locomo-music"] == .unknown, "Running Locomo with nil footprint must report .unknown")
    }

    private static func testDarwinProcessMemorySamplerSelf() throws {
        let sampler = DarwinProcessMemorySampler()
        let selfFootprint = sampler.physicalFootprintBytes(forProcessTreeRootedAt: getpid())
        check((selfFootprint ?? 0) > 0, "Expected positive ri_phys_footprint for current process, got \(String(describing: selfFootprint))")
        check(sampler.physicalFootprintBytes(forProcessTreeRootedAt: -1) == nil)

        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        try child.run()
        defer {
            child.terminate()
            child.waitUntilExit()
        }
        check(sampler.collectProcessTree(root: getpid()).contains(child.processIdentifier),
              "The process tree must include the native worker even when it is the only child.")
    }

    private static func testMonitorOffMainThreadAndVisibilityThrottling() {
        let disk = StubDiskScanner()
        disk.results = ["inkling-llm": .measured(16_400_000_000)]
        let ram = StubRAMSampler()
        ram.footprints[100] = 20_000_000_000

        let base = URL(fileURLWithPath: "/tmp")
        var ctx = ModelResourceContext(
            inklingAssetsDirectory: base,
            huggingFaceHubCache: base,
            locomoRuntimeDirectory: base,
            inklingInstalled: true,
            inklingRunning: true,
            inklingPID: 100
        )

        let queue = DispatchQueue(label: "test.model.resources.scan", qos: .utility)
        let lock = NSLock()
        var snapshots: [ModelResourceSnapshot] = []

        let monitor = ModelResourceMonitor(
            context: ctx,
            diskScanner: disk,
            ramSampler: ram,
            sampleInterval: 0.08,
            scanQueue: queue,
            dispatchToMain: { block in block() }
        )
        monitor.onChange = { snap in
            lock.lock()
            snapshots.append(snap)
            lock.unlock()
        }

        // Hidden by default -> no background polling
        Thread.sleep(forTimeInterval: 0.18)
        check(disk.scanCount == 0 && ram.sampleCount == 0, "Monitor must not poll while Models is hidden")

        // Become visible -> immediate refresh + throttled periodic sampling
        monitor.setVisible(true)
        Thread.sleep(forTimeInterval: 0.25)
        let visibleScans = disk.scanCount
        let visibleSamples = ram.sampleCount
        check(visibleScans >= 2, "Expected immediate + periodic samples while visible, got \(visibleScans)")
        check(visibleSamples >= 2, "Expected RAM samples while visible, got \(visibleSamples)")
        check(disk.ranOffMainThread, "Disk scan MUST run off the main thread")
        check(monitor.snapshot.entry(for: "inkling-llm")?.disk == .measured(16_400_000_000))
        check(monitor.snapshot.entry(for: "inkling-llm")?.ram == .measured(20_000_000_000))

        // Hide Models -> polling stops immediately
        monitor.setVisible(false)
        Thread.sleep(forTimeInterval: 0.05)
        let countAfterHide = disk.scanCount
        Thread.sleep(forTimeInterval: 0.22)
        check(disk.scanCount == countAfterHide, "Polling must pause immediately when leaving Models")

        // Lifecycle change while hidden -> triggers immediate refresh
        ctx.inklingRunning = false
        ctx.inklingPID = nil
        monitor.updateContext(ctx)
        Thread.sleep(forTimeInterval: 0.08)
        check(disk.scanCount == countAfterHide + 1, "Lifecycle change must refresh even while hidden")
        check(monitor.snapshot.entry(for: "inkling-llm")?.ram == .unloaded)
    }

    private static func testFormattingAndFixtures() {
        check(ModelDiskUsage.absent.compactLabel == nil)
        check(ModelDiskUsage.measured(16_400_000_000).compactLabel == "Disk 16 GB")
        check(ModelDiskUsage.measured(1_400_000_000).compactLabel == "Disk 1.4 GB")
        check(ModelDiskUsage.measured(420_000_000).compactLabel == "Disk 420 MB")

        check(ModelRAMUsage.measured(21_000_000_000).compactLabel == "RAM 21 GB")
        check(ModelRAMUsage.shared.compactLabel == "RAM shared")
        check(ModelRAMUsage.unloaded.compactLabel == "RAM off")
        check(ModelRAMUsage.unknown.compactLabel == "RAM —")

        check(ModelRAMUsage.unloaded.accessibilityLabel == "RAM unloaded")
        check(ModelRAMUsage.unknown.accessibilityLabel == "RAM unavailable")

        let ready = ModelResourceSnapshot.fixture(.ready)
        check(ready.entry(for: "inkling-llm")?.disk == .measured(16_400_000_000))
        check(ready.entry(for: "inkling-llm")?.ram == .measured(21_000_000_000))
        check(ready.entry(for: "voice-vad")?.ram == .shared)
        check(ready.entry(for: "violet-shield")?.disk == .measured(307_000_000))
        check(ready.entry(for: "violet-shield")?.ram == .unknown)

        let stopped = ModelResourceSnapshot.fixture(.stopped)
        check(stopped.entry(for: "inkling-llm")?.disk == .measured(16_400_000_000))
        check(stopped.entry(for: "inkling-llm")?.ram == .unloaded)
        check(stopped.entry(for: "violet-shield")?.disk == .measured(307_000_000))
        check(stopped.entry(for: "violet-shield")?.ram == .unloaded)
    }
}
