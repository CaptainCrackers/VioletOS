// Standalone host unit tests for EmulatorAudioEngine & FrameDoorbell audio wakeups.
// Compiled via `tools/run_unit_tests.py --swift-only` with `-import-objc-header FrameAtomics.h`.

import AudioToolbox
import Darwin
import Dispatch
import Foundation

private func connectUnix(_ path: String) -> Int32 {
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    precondition(fd >= 0, "client socket failed")
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
    precondition(bytes.count < maxLen)
    withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
        ptr.withMemoryRebound(to: UInt8.self, capacity: maxLen) { buf in
            for i in 0..<bytes.count { buf[i] = bytes[i] }
            buf[bytes.count] = 0
        }
    }
    let rc = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    precondition(rc == 0, "connect(\(path)) failed: errno=\(errno)")
    return fd
}

private func openFDCount() -> Int {
    guard let dir = opendir("/dev/fd") else { return -1 }
    defer { closedir(dir) }
    var count = 0
    while readdir(dir) != nil { count += 1 }
    return count
}

private final class SimulatedClock {
    private var lock = os_unfair_lock()
    private var ns: UInt64 = 1_000_000_000

    func nowNs() -> UInt64 {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return ns
    }

    func advanceMs(_ ms: UInt64) {
        os_unfair_lock_lock(&lock)
        ns &+= ms &* 1_000_000
        os_unfair_lock_unlock(&lock)
    }
}

private final class MockAudioOutputSink: AudioOutputSink {
    let sampleRate: UInt32 = 48_000
    let channels: UInt32 = 2
    let framesPerBuffer: Int = 256
    let bufferCount: Int = 6

    var onNeedBuffers: (() -> Void)?

    private(set) var isRunning: Bool = false
    private(set) var hasAllocatedQueue: Bool = false
    private(set) var inFlightBuffers: [[Int16]] = []
    var inFlightBufferCount: Int { inFlightBuffers.count }

    private(set) var startCalls: Int = 0
    private(set) var pauseCalls: Int = 0
    private(set) var disposeCalls: Int = 0
    private(set) var lastHardwareVolume: Float = 1.0
    private(set) var renderedSamples: [(Int16, Int16)] = []

    var onStartReturnFailure = false

    @discardableResult
    func start(fillBuffer: AudioFillCallback) -> Bool {
        if onStartReturnFailure { return false }
        hasAllocatedQueue = true
        isRunning = true
        startCalls += 1
        _ = enqueueAvailableBuffers(minInFlight: 2, fillBuffer: fillBuffer)
        return true
    }

    @discardableResult
    func enqueueAvailableBuffers(minInFlight: Int, fillBuffer: AudioFillCallback) -> Int {
        guard hasAllocatedQueue else { return 0 }
        var enqueued = 0
        while inFlightBuffers.count < bufferCount {
            var buf = [Int16](repeating: 0, count: framesPerBuffer * Int(channels))
            let filled = buf.withUnsafeMutableBufferPointer { ptr in
                fillBuffer(ptr.baseAddress!, framesPerBuffer)
            }
            if filled <= 0 {
                if inFlightBuffers.count < minInFlight {
                    inFlightBuffers.append(buf)
                    enqueued += 1
                } else {
                    break
                }
            } else {
                buf.removeSubrange((filled * 2)..<buf.count)
                inFlightBuffers.append(buf)
                enqueued += 1
            }
        }
        return enqueued
    }

    func setHardwareVolume(_ volume: Float) {
        lastHardwareVolume = volume
    }

    func pauseAndFlush() {
        if isRunning {
            pauseCalls += 1
        }
        isRunning = false
        inFlightBuffers.removeAll(keepingCapacity: true)
    }

    func dispose() {
        isRunning = false
        inFlightBuffers.removeAll(keepingCapacity: false)
        if hasAllocatedQueue {
            hasAllocatedQueue = false
            disposeCalls += 1
        }
    }

    /// Simulates CoreAudio playing one enqueued buffer and firing its callback.
    func drainOneBuffer(engine: EmulatorAudioEngine) {
        drainBuffers(1, engine: engine)
    }

    /// Returns up to `count` buffers with a single wake, as the live sink's coalescing
    /// dispatch source does.
    func drainBuffers(_ count: Int, engine: EmulatorAudioEngine) {
        guard !inFlightBuffers.isEmpty else { return }
        for _ in 0..<min(count, inFlightBuffers.count) {
            let buf = inFlightBuffers.removeFirst()
            let frameCount = buf.count / Int(channels)
            for f in 0..<frameCount {
                renderedSamples.append((buf[f * 2], buf[f * 2 + 1]))
            }
        }
        engine.workQueue.sync {
            onNeedBuffers?()
        }
    }

    func clearRenderedSamples() {
        renderedSamples.removeAll(keepingCapacity: true)
    }
}

private final class GuestVaudHarness {
    let url: URL
    let offset: Int
    private let fd: Int32
    private let rawBase: UnsafeMutableRawPointer

    var hostPtr: UnsafeMutableRawPointer { rawBase.advanced(by: VaudABI.hostHeaderOffset) }
    var guestPtr: UnsafeMutableRawPointer { rawBase.advanced(by: VaudABI.guestHeaderOffset) }
    var ringPtr: UnsafeMutablePointer<Int16> {
        rawBase.advanced(by: VaudABI.ringDataOffset).assumingMemoryBound(to: Int16.self)
    }

    init(fileSize: Int, offset: Int) {
        self.offset = offset
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("vaud-test-\(UUID().uuidString).ram")
        self.url = tmp
        let openFD = Darwin.open(tmp.path, O_RDWR | O_CREAT | O_EXCL, 0o600)
        precondition(openFD >= 0, "failed to create temp ram file")
        precondition(ftruncate(openFD, off_t(fileSize)) == 0, "ftruncate failed")
        let mapped = Darwin.mmap(nil, VaudABI.regionSize, PROT_READ | PROT_WRITE, MAP_SHARED, openFD, off_t(offset))
        precondition(mapped != MAP_FAILED && mapped != nil, "mmap failed")
        self.fd = openFD
        self.rawBase = mapped!
    }

    deinit {
        Darwin.munmap(rawBase, VaudABI.regionSize)
        Darwin.close(fd)
        try? FileManager.default.removeItem(at: url)
    }

    func hostMagic() -> UInt32 {
        violet_atomic_load_acquire_u32(hostPtr.advanced(by: 0x00).assumingMemoryBound(to: UInt32.self))
    }

    func hostVersion() -> UInt32 {
        violet_atomic_load_acquire_u32(hostPtr.advanced(by: 0x04).assumingMemoryBound(to: UInt32.self))
    }

    func hostSessionID() -> UInt64 {
        violet_atomic_load_acquire_u64(hostPtr.advanced(by: 0x08).assumingMemoryBound(to: UInt64.self))
    }

    func hostReadFrame() -> UInt64 {
        violet_atomic_load_acquire_u64(hostPtr.advanced(by: 0x10).assumingMemoryBound(to: UInt64.self))
    }

    func hostGuestSessionAck() -> UInt64 {
        violet_atomic_load_acquire_u64(hostPtr.advanced(by: 0x18).assumingMemoryBound(to: UInt64.self))
    }

    func hostFlags() -> UInt32 {
        violet_atomic_load_acquire_u32(hostPtr.advanced(by: 0x20).assumingMemoryBound(to: UInt32.self))
    }

    func hostVolumeQ15() -> UInt32 {
        violet_atomic_load_acquire_u32(hostPtr.advanced(by: 0x24).assumingMemoryBound(to: UInt32.self))
    }

    func hostUnderruns() -> UInt32 {
        violet_atomic_load_acquire_u32(hostPtr.advanced(by: 0x28).assumingMemoryBound(to: UInt32.self))
    }

    func hostOverruns() -> UInt32 {
        violet_atomic_load_acquire_u32(hostPtr.advanced(by: 0x2C).assumingMemoryBound(to: UInt32.self))
    }

    func guestMagicRaw() -> UInt32 {
        violet_atomic_load_acquire_u32(guestPtr.advanced(by: 0x00).assumingMemoryBound(to: UInt32.self))
    }

    func initGuestSession(
        id: UInt64,
        flags: UInt32 = VaudABI.guestFlagOutputOn | VaudABI.guestFlagStreamActive,
        volume: UInt32 = 12,
        targetLeadFrames: UInt32 = 1440
    ) {
        memset(guestPtr, 0, 128)
        violet_atomic_store_release_u64(guestPtr.advanced(by: 0x10).assumingMemoryBound(to: UInt64.self), 0)
        violet_atomic_store_release_u64(guestPtr.advanced(by: 0x18).assumingMemoryBound(to: UInt64.self), 0)
        violet_atomic_store_relaxed_u32(guestPtr.advanced(by: 0x20).assumingMemoryBound(to: UInt32.self), VaudABI.sampleRate)
        violet_atomic_store_relaxed_u32(guestPtr.advanced(by: 0x24).assumingMemoryBound(to: UInt32.self), VaudABI.channels)
        violet_atomic_store_relaxed_u32(guestPtr.advanced(by: 0x28).assumingMemoryBound(to: UInt32.self), VaudABI.pcmFormatS16LE)
        violet_atomic_store_relaxed_u32(guestPtr.advanced(by: 0x2C).assumingMemoryBound(to: UInt32.self), UInt32(VaudABI.ringFrames))
        violet_atomic_store_release_u32(guestPtr.advanced(by: 0x30).assumingMemoryBound(to: UInt32.self), flags)
        violet_atomic_store_relaxed_u32(guestPtr.advanced(by: 0x34).assumingMemoryBound(to: UInt32.self), volume)
        violet_atomic_store_relaxed_u32(guestPtr.advanced(by: 0x44).assumingMemoryBound(to: UInt32.self), targetLeadFrames)
        violet_atomic_store_release_u32(guestPtr.advanced(by: 0x04).assumingMemoryBound(to: UInt32.self), VaudABI.abiVersion)
        violet_atomic_store_release_u64(guestPtr.advanced(by: 0x08).assumingMemoryBound(to: UInt64.self), id)
        violet_atomic_fence_seq_cst()
        violet_atomic_store_release_u32(guestPtr.advanced(by: 0x00).assumingMemoryBound(to: UInt32.self), VaudABI.guestMagic)
    }

    func setGuestVolume(_ level: UInt32) {
        violet_atomic_store_relaxed_u32(guestPtr.advanced(by: 0x34).assumingMemoryBound(to: UInt32.self), level)
    }

    func setGuestFlags(_ flags: UInt32, activeSound: UInt32 = 0) {
        violet_atomic_store_release_u32(guestPtr.advanced(by: 0x38).assumingMemoryBound(to: UInt32.self), activeSound)
        violet_atomic_store_release_u32(guestPtr.advanced(by: 0x30).assumingMemoryBound(to: UInt32.self), flags)
    }

    @discardableResult
    func pushFrames(count: Int, startWriteFrame: UInt64? = nil, generator: (Int, UInt64) -> (Int16, Int16)) -> UInt64 {
        let baseFrame = startWriteFrame ?? violet_atomic_load_acquire_u64(guestPtr.advanced(by: 0x10).assumingMemoryBound(to: UInt64.self))
        var maxNonzero = violet_atomic_load_acquire_u64(guestPtr.advanced(by: 0x18).assumingMemoryBound(to: UInt64.self))
        for i in 0..<count {
            let absFrame = baseFrame &+ UInt64(i)
            let slot = Int(absFrame & VaudABI.ringMask) * 2
            let (l, r) = generator(i, absFrame)
            ringPtr[slot] = l
            ringPtr[slot + 1] = r
            if l != 0 || r != 0 {
                // 1-based exclusive end frame index.
                maxNonzero = max(maxNonzero, absFrame &+ 1)
            }
        }
        violet_atomic_store_release_u64(guestPtr.advanced(by: 0x18).assumingMemoryBound(to: UInt64.self), maxNonzero)
        let newWrite = baseFrame &+ UInt64(count)
        violet_atomic_store_release_u64(guestPtr.advanced(by: 0x10).assumingMemoryBound(to: UInt64.self), newWrite)
        violet_atomic_fence_seq_cst()
        return newWrite
    }
}

@main
struct EmulatorAudioHost {
    static func main() throws {
        try testPreLaunchAndSparseGuestRamOffset()
        try testIdleZeroStreamSuppression()
        try testStartOnActiveAudioPrefillAndAgedShortClick()
        try testFadeInVolumeSlewAndRingWraparound()
        try testUnderrunDecayAndSilenceAutoPauseDekker()
        try testFrameDoorbellWakeupIntegration()
        try testMutedFadeOutAnd48kHzDrain()
        try testPauseResumeSnapshotFastForwardOverrunAndReset()
        try testUnmuteWhilePlayingFadesBackIn()
        try testMuteReachesDrainWhenWakesCoalesce()
        try testDetachClearsVMPauseAndHostReady()
        try testMuteCyclesDoNotAddLatency()
        try testLiveAudioQueueSinkCreationAndFDLeaks()
        print("EmulatorAudioHost: ALL TESTS PASSED")
    }

    // 1. Pre-launch init at exact guest.ram offset 0x091A_0000 and session handshake
    private static func testPreLaunchAndSparseGuestRamOffset() throws {
        let fullSize = VaudABI.guestRAMOffset + VaudABI.regionSize
        let harness = GuestVaudHarness(fileSize: fullSize, offset: VaudABI.guestRAMOffset)

        // Leave stale garbage in VAUD slot to prove prepareGuestRAMBeforeLaunch wipes it cleanly.
        violet_atomic_store_release_u32(harness.guestPtr.assumingMemoryBound(to: UInt32.self), VaudABI.guestMagic)

        let preparedSID = EmulatorAudioEngine.prepareGuestRAMBeforeLaunch(
            ramURL: harness.url,
            muted: false,
            volume: 0.75,
            offset: VaudABI.guestRAMOffset
        )
        precondition(preparedSID != nil && preparedSID! != 0, "expected valid host session ID")
        precondition(harness.hostMagic() == VaudABI.hostMagic, "VAUH magic mismatch")
        precondition(harness.hostVersion() == 1, "version mismatch")
        precondition(harness.hostSessionID() == preparedSID!, "host session ID mismatch")
        precondition(harness.guestMagicRaw() == 0, "stale guest magic should be cleared on cold prep")
        precondition(harness.hostVolumeQ15() == 24_576, "expected 0.75 * 32768 == 24576")

        let sink = MockAudioOutputSink()
        let clock = SimulatedClock()
        let engine = EmulatorAudioEngine(
            regionOffset: VaudABI.guestRAMOffset,
            sink: sink,
            clockNowNs: { clock.nowNs() },
            useWallClockTimers: false
        )
        engine.setVolume(0.75)
        engine.attach(ramURL: harness.url, resetStaleToWrite: false)

        let snapWaiting = engine.telemetrySnapshotSync()
        precondition(snapWaiting.attached && snapWaiting.state == .waitingForGuest, "expected waitingForGuest")
        precondition(snapWaiting.hostSessionID == preparedSID!, "attach must adopt pre-launch host session")

        harness.initGuestSession(id: 0xCAFE_BABE_0001)
        engine.stepEvaluationSync()

        let snapIdle = engine.telemetrySnapshotSync()
        precondition(snapIdle.guestSessionValid, "guest header must validate")
        precondition(snapIdle.state == .idlePaused, "silent guest session must stay idlePaused")
        precondition(harness.hostGuestSessionAck() == 0xCAFE_BABE_0001, "host must ack guest session ID")
        precondition((harness.hostFlags() & VaudABI.hostFlagSleeping) != 0, "HOST_SLEEPING must be set when empty")
        precondition(sink.startCalls == 0, "sink must not start on empty ring")

        // No frames, clock tick or explicit evaluation between a volume
        // change and the control server asking for the current level.
        harness.setGuestVolume(8)
        let status = try JSONSerialization.jsonObject(with: engine.statsJSONData()!) as? [String: Any]
        precondition(status?["guest_volume"] as? Int == 8, "stale volume in idle guest status")
        precondition(sink.startCalls == 0, "volume feedback must not wake playback")

        engine.detachSync()
    }

    // 2. Idle zero-stream suppression (`last_nonzero_frame <= read_frame`)
    private static func testIdleZeroStreamSuppression() throws {
        let harness = GuestVaudHarness(fileSize: VaudABI.regionSize, offset: 0)
        let sink = MockAudioOutputSink()
        let clock = SimulatedClock()
        let engine = EmulatorAudioEngine(
            regionOffset: 0,
            sink: sink,
            clockNowNs: { clock.nowNs() },
            useWallClockTimers: false
        )
        harness.initGuestSession(id: 0x1001)
        engine.attach(ramURL: harness.url)
        engine.stepEvaluationSync()

        harness.pushFrames(count: 4096) { _, _ in (0, 0) }
        engine.stepEvaluationSync()

        let t = engine.telemetrySnapshotSync()
        precondition(t.state == .idlePaused, "zero-only ring must stay idlePaused")
        precondition(t.readFrame == 4096, "zero frames should be skipped without waking AudioQueue")
        precondition(harness.hostReadFrame() == 4096, "host read_frame should advance past zeros")
        precondition(t.zeroSkips >= 1, "zeroSkips counter should increment")
        precondition(sink.startCalls == 0, "AudioQueue must stay paused on zeros")
        precondition((harness.hostFlags() & VaudABI.hostFlagSleeping) != 0, "HOST_SLEEPING expected")

        engine.detachSync()
    }

    // 3. Start-on-active-audio (`last_nonzero_frame = 1` at frame 0, 256-frame prefill vs >4ms aged short click)
    private static func testStartOnActiveAudioPrefillAndAgedShortClick() throws {
        let harness = GuestVaudHarness(fileSize: VaudABI.regionSize, offset: 0)
        let sink = MockAudioOutputSink()
        let clock = SimulatedClock()
        let engine = EmulatorAudioEngine(
            regionOffset: 0,
            sink: sink,
            clockNowNs: { clock.nowNs() },
            useWallClockTimers: false
        )
        harness.initGuestSession(id: 0x1002)
        engine.attach(ramURL: harness.url)
        engine.stepEvaluationSync()

        // Non-zero at frame 0 -> last_nonzero_frame must be 1 (> read_frame == 0).
        harness.pushFrames(count: 64) { i, _ in
            return i == 0 ? (12_000, -12_000) : (0, 0)
        }
        engine.stepEvaluationSync()
        var t = engine.telemetrySnapshotSync()
        precondition(t.lastNonzeroFrame == 1, "frame 0 non-zero must yield 1-based exclusive end = 1")
        precondition(sink.startCalls == 0, "64 frames (<512) at t=0ms should wait for prefill or age")
        precondition(t.state == .idlePaused)

        // Age the short click past 8 ms -> should start playback cleanly!
        clock.advanceMs(9)
        engine.stepEvaluationSync()
        t = engine.telemetrySnapshotSync()
        precondition(t.state == .playing && sink.startCalls == 1, "aged short click >8ms must start sink")
        precondition(sink.renderedSamples.isEmpty && sink.inFlightBufferCount == 2, "2 buffers primed (64 exact + 256 zero)")
        precondition(harness.hostReadFrame() == 64)

        // Drain 1 buffer -> exact 64 frames rendered without fake mid-buffer zero padding!
        sink.drainOneBuffer(engine: engine)
        precondition(sink.renderedSamples.count == 64, "partial buffer must return exact 64 frames, got \(sink.renderedSamples.count)")
        engine.detachSync()

        // Now verify >= 512 frames (2 x 256 Synth prime) starts IMMEDIATELY with 0 ms age delay and 0 underruns.
        let sink2 = MockAudioOutputSink()
        let harness2 = GuestVaudHarness(fileSize: VaudABI.regionSize, offset: 0)
        let engine2 = EmulatorAudioEngine(regionOffset: 0, sink: sink2, clockNowNs: { clock.nowNs() }, useWallClockTimers: false)
        harness2.initGuestSession(id: 0x1003)
        engine2.attach(ramURL: harness2.url)
        harness2.pushFrames(count: 512) { _, _ in (10_000, 10_000) }
        engine2.stepEvaluationSync()
        let snap2 = engine2.telemetrySnapshotSync()
        precondition(snap2.state == .playing && sink2.startCalls == 1, "512 prefill frames start immediately")
        precondition(snap2.underruns == 0 && harness2.hostUnderruns() == 0, "512-frame startup must produce 0 underruns")
        engine2.detachSync()
    }

    // 4. 128-frame Fade-In, Volume Slew & Ring Wraparound across 32,768 boundary
    private static func testFadeInVolumeSlewAndRingWraparound() throws {
        let harness = GuestVaudHarness(fileSize: VaudABI.regionSize, offset: 0)
        let sink = MockAudioOutputSink()
        let clock = SimulatedClock()
        let engine = EmulatorAudioEngine(regionOffset: 0, sink: sink, clockNowNs: { clock.nowNs() }, useWallClockTimers: false)
        harness.initGuestSession(id: 0x1004)
        engine.attach(ramURL: harness.url)
        engine.stepEvaluationSync()

        // First push 31,000 zero frames (skipped while idle so ring cursor approaches wraparound at 32,768).
        harness.pushFrames(count: 31_000) { _, _ in (0, 0) }
        engine.stepEvaluationSync()
        precondition(harness.hostReadFrame() == 31_000 && sink.startCalls == 0)

        // Push 6,144 constant frames (24 buffers of 256), crossing wraparound at 32,768 -> 37,144.
        harness.pushFrames(count: 6_144) { _, _ in (16_000, -16_000) }
        engine.stepEvaluationSync()
        precondition(sink.startCalls == 1 && engine.telemetrySnapshotSync().state == .playing)

        // Drain 8 buffers = 2,048 frames (passes ring indices 31,000..33,048, crossing wraparound at 32,768).
        for _ in 0..<8 {
            sink.drainOneBuffer(engine: engine)
        }
        precondition(sink.renderedSamples.count == 2_048)

        // Verify 128-frame linear fade-in at indices 0..<128: sample[0] = 16000 * (1/128) = 125.
        let s0 = sink.renderedSamples[0]
        let s63 = sink.renderedSamples[63]
        let s127 = sink.renderedSamples[127]
        let s500 = sink.renderedSamples[500]
        let s2000 = sink.renderedSamples[2_000]
        precondition(s0.0 > 0 && s0.0 <= 200, "first sample must fade in smoothly from ~0, got \(s0.0)")
        precondition(s63.0 > s0.0 && s63.0 < s127.0, "fade-in must ramp monotonically")
        precondition(s127.0 == 16_000 && s127.1 == -16_000, "sample 127 should reach full 1.0 volume")
        precondition(s500 == (16_000, -16_000) && s2000 == (16_000, -16_000), "wraparound around 32,768 must be exact")

        // Change volume to 0.5 while playing (6 pre-change buffers queued in sink).
        // Verify hardware volume stays 1.0 (no volume^2 squaring!).
        // First drain pulls buffer #14 with the 128-frame slew; 6 more drains render buffers #9..#14.
        engine.setVolume(0.5)
        precondition(sink.lastHardwareVolume == 1.0, "hardware volume must remain 1.0 to avoid volume^2 squaring")
        for _ in 0..<7 {
            sink.drainOneBuffer(engine: engine)
        }
        let slewBufStart = sink.renderedSamples.count - 256
        let slewFirst = sink.renderedSamples[slewBufStart]
        let slewMid = sink.renderedSamples[slewBufStart + 63]
        let postSlewEnd = sink.renderedSamples.last!
        precondition(slewFirst.0 < 16_000 && slewMid.0 < slewFirst.0 && slewMid.0 > postSlewEnd.0,
                     "volume slew must ramp monotonically downward")
        precondition(abs(Int(postSlewEnd.0) - 8_000) <= 4 && abs(Int(postSlewEnd.1) + 8_000) <= 4,
                     "volume slew to 0.5 expected ~(8000,-8000), got \(postSlewEnd)")
        precondition(engine.telemetrySnapshotSync().overruns == 0 && engine.telemetrySnapshotSync().underruns == 0)

        engine.detachSync()
    }

    // 5. 64-frame Underrun Decay, Clean-Silence Tail Zero-Underrun & 250 ms Sustained Silence Auto-Pause
    private static func testUnderrunDecayAndSilenceAutoPauseDekker() throws {
        let harness = GuestVaudHarness(fileSize: VaudABI.regionSize, offset: 0)
        let sink = MockAudioOutputSink()
        let clock = SimulatedClock()
        let engine = EmulatorAudioEngine(regionOffset: 0, sink: sink, clockNowNs: { clock.nowNs() }, useWallClockTimers: false)
        harness.initGuestSession(id: 0x1005, flags: VaudABI.guestFlagOutputOn | VaudABI.guestFlagStreamActive)
        engine.attach(ramURL: harness.url)
        engine.stepEvaluationSync()

        // Push 512 frames of constant (+20_000, -20_000) (`2 x 256`, 0 underruns at startup).
        harness.pushFrames(count: 512) { _, _ in (20_000, -20_000) }
        engine.stepEvaluationSync()
        precondition(engine.telemetrySnapshotSync().underruns == 0, "startup 512 prime must start with 0 underruns")

        // Drain Buffer 0 (256 frames) -> triggers Buffer 2 fill where unread == 0 and inFlight < 2 (underrun!).
        sink.drainOneBuffer(engine: engine)
        let tAfterUR = engine.telemetrySnapshotSync()
        precondition(tAfterUR.underruns == 1 && harness.hostUnderruns() == 1, "expected 1 recorded underrun")

        // Drain Buffer 1 (256..511) and Buffer 2 (512..767: 64-frame decay + zeros).
        sink.drainOneBuffer(engine: engine)
        sink.drainOneBuffer(engine: engine)
        let uStart = sink.renderedSamples[512]
        let uMid = sink.renderedSamples[544]
        let uLast = sink.renderedSamples[575]
        let uPost = sink.renderedSamples[576]
        precondition(uStart.0 > 18_000 && uMid.0 < uStart.0 && uMid.0 > uLast.0, "64-frame underrun decay must slope down")
        precondition(uLast.0 == 0 && uPost == (0, 0), "underrun decay must reach 0 cleanly by frame 64")

        // Drain silent buffers until 250 ms (`>= 12,000` zero frames) elapses.
        var drained = 0
        while engine.telemetrySnapshotSync().state == .playing && drained < 80 {
            sink.drainOneBuffer(engine: engine)
            drained += 1
        }
        let tPaused = engine.telemetrySnapshotSync()
        precondition(tPaused.state == .idlePaused, "250 ms sustained silence must auto-pause to idlePaused (drained=\(drained))")
        precondition(sink.pauseCalls == 1 && !sink.isRunning, "sink must pause after silence")
        precondition((harness.hostFlags() & VaudABI.hostFlagSleeping) != 0, "HOST_SLEEPING must be re-armed")
        precondition((harness.hostFlags() & VaudABI.hostFlagPlaying) == 0, "HOST_PLAYING must be cleared")
        engine.detachSync()

        // Part B: Clean release silence tail with GUEST_STREAM_ACTIVE=1 held (like STREAM_IDLE_MS=750ms)
        // must produce 0 false underruns!
        let harnessB = GuestVaudHarness(fileSize: VaudABI.regionSize, offset: 0)
        let sinkB = MockAudioOutputSink()
        let engineB = EmulatorAudioEngine(regionOffset: 0, sink: sinkB, clockNowNs: { clock.nowNs() }, useWallClockTimers: false)
        harnessB.initGuestSession(id: 0x1008, flags: VaudABI.guestFlagOutputOn | VaudABI.guestFlagStreamActive)
        engineB.attach(ramURL: harnessB.url)
        harnessB.pushFrames(count: 768) { i, _ in
            if i < 512 { return (14_000, -14_000) }
            if i < 640 {
                let scale = Float(640 - i) / 128.0
                let v = Int16((14_000.0 * scale).rounded())
                return (v, -v)
            }
            return (0, 0)
        }
        engineB.stepEvaluationSync()
        // Guest signals silence while holding GUEST_STREAM_ACTIVE=1 for 750ms idle window.
        harnessB.setGuestFlags(VaudABI.guestFlagOutputOn | VaudABI.guestFlagStreamActive | VaudABI.guestFlagSilent)
        var guardB = 0
        while engineB.telemetrySnapshotSync().state == .playing && guardB < 80 {
            sinkB.drainOneBuffer(engine: engineB)
            guardB += 1
        }
        let snapB = engineB.telemetrySnapshotSync()
        precondition(snapB.state == .idlePaused, "clean release tail must auto-pause after 250ms silence")
        precondition(snapB.underruns == 0 && harnessB.hostUnderruns() == 0,
                     "clean release silence tail with GUEST_STREAM_ACTIVE=1 must have 0 underruns (got \(snapB.underruns))")
        engineB.detachSync()
    }

    // 6. FrameDoorbellSession AF_UNIX wakeup -> wakeFromDoorbell()
    private static func testFrameDoorbellWakeupIntegration() throws {
        let harness = GuestVaudHarness(fileSize: VaudABI.regionSize, offset: 0)
        let sink = MockAudioOutputSink()
        let clock = SimulatedClock()
        let engine = EmulatorAudioEngine(regionOffset: 0, sink: sink, clockNowNs: { clock.nowNs() }, useWallClockTimers: false)
        harness.initGuestSession(id: 0x1006)
        engine.attach(ramURL: harness.url)
        engine.stepEvaluationSync()
        precondition(engine.telemetrySnapshotSync().state == .idlePaused)

        let sockURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("vb-audio-\(UUID().uuidString.prefix(8)).sock")
        defer { try? FileManager.default.removeItem(at: sockURL) }

        let listener = try DoorbellSocketListener(socketURL: sockURL)
        let bellQ = DispatchQueue(label: "test.vaud.doorbell")
        let session = FrameDoorbellSession(queue: bellQ)
        let connectedSem = DispatchSemaphore(value: 0)
        let wokenSem = DispatchSemaphore(value: 0)

        engine.onTelemetryChanged = { snap in
            if snap.state == .playing {
                wokenSem.signal()
            }
        }

        bellQ.async {
            session.onConnected = { connectedSem.signal() }
            session.onAudioWakeCheck = { engine.wakeFromDoorbell() }
            session.start(listener: listener, expectedPeerPID: getpid())
        }

        let clientFD = connectUnix(sockURL.path)
        defer { Darwin.close(clientFD) }
        precondition(connectedSem.wait(timeout: .now() + 2) == .success, "doorbell connect timeout")

        // Guest pushes 512 non-zero frames and rings AF_UNIX doorbell byte 'F'.
        harness.pushFrames(count: 512) { _, _ in (8_000, -8_000) }
        if (harness.hostFlags() & VaudABI.hostFlagSleeping) != 0 {
            var byte: UInt8 = 0x46
            precondition(Darwin.write(clientFD, &byte, 1) == 1)
        }

        precondition(wokenSem.wait(timeout: .now() + 2) == .success, "BEL1 doorbell must wake idlePaused audio engine")
        let snap = engine.telemetrySnapshotSync()
        precondition(snap.state == .playing && snap.doorbellWakeups >= 1 && sink.startCalls == 1)

        bellQ.sync { session.stop() }
        engine.detachSync()
    }

    // 7. Muted fade-out + 48 kHz real-time drain without starting AudioQueue
    private static func testMutedFadeOutAnd48kHzDrain() throws {
        let harness = GuestVaudHarness(fileSize: VaudABI.regionSize, offset: 0)
        let sink = MockAudioOutputSink()
        let clock = SimulatedClock()
        let engine = EmulatorAudioEngine(regionOffset: 0, sink: sink, clockNowNs: { clock.nowNs() }, useWallClockTimers: false)
        harness.initGuestSession(id: 0x1007)
        engine.attach(ramURL: harness.url)
        harness.pushFrames(count: 6_000) { _, _ in (12_000, 12_000) }
        engine.stepEvaluationSync()
        precondition(engine.telemetrySnapshotSync().state == .playing)

        // Drain 4 startup buffers (`1024` frames) so fade-in is finished cleanly at steady 12,000.
        for _ in 0..<4 {
            sink.drainOneBuffer(engine: engine)
        }
        sink.clearRenderedSamples()

        // Mute while playing: drain queued pre-mute buffers and the 128-frame fade-out buffer.
        engine.setMuted(true)
        var guardTicks = 0
        while engine.telemetrySnapshotSync().state == .playing && guardTicks < 12 {
            sink.drainOneBuffer(engine: engine)
            guardTicks += 1
        }
        let mutedSnap = engine.telemetrySnapshotSync()
        precondition(mutedSnap.state == .mutedDrain && mutedSnap.muted && !sink.isRunning, "must enter mutedDrain after fade-out")
        precondition((harness.hostFlags() & VaudABI.hostFlagMuted) != 0, "HOST_MUTED bit expected")
        precondition(mutedSnap.rmsLevel == 0.0, "RMS meter must drop to 0 while muted")

        // Verify the rendered fade-out tail monotonically attenuated to (0, 0) in the final buffer.
        let lastBufStart = sink.renderedSamples.count - 256
        let fadeStart = sink.renderedSamples[lastBufStart]
        let fadeMid = sink.renderedSamples[lastBufStart + 63]
        let lastSample = sink.renderedSamples.last!
        precondition(fadeStart.0 > fadeMid.0 && fadeMid.0 > 0 && lastSample == (0, 0),
                     "fade-out tail must attenuate smoothly from ~12000 to (0, 0)")

        // Skip any remaining unread pre-mute frames at 48 kHz first, then test deterministic drain.
        clock.advanceMs(100)
        engine.stepMuteDrainSync()

        // Now push 2,400 loud frames (`50 ms`) and advance simulated clock in `10 ms` steps.
        let readBefore = harness.hostReadFrame()
        harness.pushFrames(count: 2_400) { _, _ in (15_000, -15_000) }
        engine.stepEvaluationSync()
        clock.advanceMs(10)
        engine.stepMuteDrainSync()
        let after10ms = harness.hostReadFrame()
        precondition(after10ms - readBefore == 480, "10 ms at 48 kHz must drain 480 frames, got \(after10ms - readBefore)")

        clock.advanceMs(40)
        engine.stepMuteDrainSync()
        let after50ms = harness.hostReadFrame()
        precondition(after50ms - readBefore == 2_400, "50 ms total must finish all 2,400 frames")
        precondition((harness.hostFlags() & VaudABI.hostFlagSleeping) != 0, "HOST_SLEEPING expected once muted ring empties")
        precondition(sink.startCalls == 1, "AudioQueue must stay stopped while muted")

        engine.detachSync()
    }

    // 8. Pause/Resume, Snapshot Restore (`RSM1` resetStaleToWrite), Overrun recovery & System Reset
    private static func testPauseResumeSnapshotFastForwardOverrunAndReset() throws {
        // Test A: Snapshot restore attach (`resetStaleToWrite: true`) skips snapshotted audio
        let harness = GuestVaudHarness(fileSize: VaudABI.regionSize, offset: 0)
        harness.initGuestSession(id: 0x2001)
        harness.pushFrames(count: 16_384) { _, _ in (9_000, 9_000) }

        let sink = MockAudioOutputSink()
        let clock = SimulatedClock()
        let engine = EmulatorAudioEngine(regionOffset: 0, sink: sink, clockNowNs: { clock.nowNs() }, useWallClockTimers: false)
        engine.attach(ramURL: harness.url, resetStaleToWrite: true)

        let snapRestored = engine.telemetrySnapshotSync()
        precondition(snapRestored.state == .idlePaused, "snapshot restore must stay idlePaused")
        precondition(snapRestored.readFrame == 16_384 && snapRestored.unreadFrames == 0, "snapshot restore must fast-forward stale frames")
        precondition(sink.startCalls == 0, "must NOT replay stale snapshot PCM")

        // Test B: QMP stop -> pauseForVMStop -> resumeAfterVMCont(fastForward: true)
        harness.pushFrames(count: 512) { _, _ in (11_000, 11_000) }
        engine.stepEvaluationSync()
        precondition(engine.telemetrySnapshotSync().state == .playing)

        engine.pauseForVMStop()
        let pausedSnap = engine.telemetrySnapshotSync()
        precondition(pausedSnap.state == .vmPaused && !sink.isRunning)
        precondition((harness.hostFlags() & VaudABI.hostFlagPaused) != 0)

        // While paused, guest (or snapshot cont) advances write_frame past old cursor.
        harness.pushFrames(count: 1024) { _, _ in (7_000, -7_000) }
        engine.stepEvaluationSync()
        precondition(engine.telemetrySnapshotSync().state == .vmPaused, "must stay vmPaused until resumeAfterVMCont")

        engine.resumeAfterVMCont(fastForward: true)
        let resumedSnap = engine.telemetrySnapshotSync()
        precondition(resumedSnap.state == .idlePaused && resumedSnap.unreadFrames == 0, "fastForward resume must skip stale pause backlog")
        precondition((harness.hostFlags() & VaudABI.hostFlagPaused) == 0)

        // Test C: Ring overrun (> 32,768 frames queued while sleeping) recovers safely
        harness.pushFrames(count: 45_000) { _, _ in (6_000, 6_000) }
        engine.stepEvaluationSync()
        let overrunSnap = engine.telemetrySnapshotSync()
        precondition(overrunSnap.overruns == 1 && harness.hostOverruns() == 1, "expected 1 overrun recorded")
        precondition(overrunSnap.state == .playing && overrunSnap.unreadFrames <= UInt64(VaudABI.ringFrames), "read cursor must clamp inside ring")

        // Test D: System Reset session rotation clears VAUD and mints new host session ID
        let oldHostSID = overrunSnap.hostSessionID
        engine.rotateSessionBeforeReset(ramURL: harness.url)
        let resetSnap = engine.telemetrySnapshotSync()
        precondition(resetSnap.state == .waitingForGuest)
        precondition(resetSnap.hostSessionID != 0 && resetSnap.hostSessionID != oldHostSID, "host_session_id must rotate on reset")
        precondition(harness.guestMagicRaw() == 0, "VAUD magic must be wiped on system_reset")
        precondition(harness.hostReadFrame() == 0)
        precondition(!sink.isRunning)

        engine.detachSync()
    }

    // 9. Unmute before the fade-out has parked the queue must fade back in
    private static func testUnmuteWhilePlayingFadesBackIn() throws {
        let harness = GuestVaudHarness(fileSize: VaudABI.regionSize, offset: 0)
        let sink = MockAudioOutputSink()
        let clock = SimulatedClock()
        let engine = EmulatorAudioEngine(regionOffset: 0, sink: sink, clockNowNs: { clock.nowNs() }, useWallClockTimers: false)
        harness.initGuestSession(id: 0x1009)
        engine.attach(ramURL: harness.url)
        harness.pushFrames(count: 12_000) { _, _ in (12_000, 12_000) }
        engine.stepEvaluationSync()
        for _ in 0..<4 {
            sink.drainOneBuffer(engine: engine)
        }

        // Mute, let the fade-out buffer be filled, then unmute while buffers are still queued.
        engine.setMuted(true)
        sink.drainOneBuffer(engine: engine)
        engine.setMuted(false)
        precondition(engine.telemetrySnapshotSync().state == .playing, "queue must still be playing")

        for _ in 0..<12 {
            sink.drainOneBuffer(engine: engine)
        }
        precondition(engine.telemetrySnapshotSync().state == .playing)
        precondition(sink.renderedSamples.last! == (12_000, 12_000),
                     "unmute while playing must ramp back to full volume, got \(sink.renderedSamples.last!)")
        engine.detachSync()
    }

    // 10. Mute while playing reaches mutedDrain when one wake returns two buffers (as CoreAudio does)
    private static func testMuteReachesDrainWhenWakesCoalesce() throws {
        let harness = GuestVaudHarness(fileSize: VaudABI.regionSize, offset: 0)
        let sink = MockAudioOutputSink()
        let clock = SimulatedClock()
        let engine = EmulatorAudioEngine(regionOffset: 0, sink: sink, clockNowNs: { clock.nowNs() }, useWallClockTimers: false)
        harness.initGuestSession(id: 0x100A)
        engine.attach(ramURL: harness.url)
        harness.pushFrames(count: 6_000) { _, _ in (12_000, 12_000) }
        engine.stepEvaluationSync()
        for _ in 0..<4 {
            sink.drainOneBuffer(engine: engine)
        }

        engine.setMuted(true)
        var wakes = 0
        while sink.inFlightBufferCount > 0 && wakes < 12 {
            sink.drainBuffers(2, engine: engine)
            wakes += 1
        }
        let snap = engine.telemetrySnapshotSync()
        precondition(snap.state == .mutedDrain && !sink.isRunning,
                     "mute must reach mutedDrain once the queue is empty, got \(snap.state)")
        precondition(sink.renderedSamples.last! == (0, 0), "fade-out must finish at silence")
        engine.detachSync()
    }

    // 11. Detach clears the VM pause and tells the guest nobody is reading
    private static func testDetachClearsVMPauseAndHostReady() throws {
        let harness = GuestVaudHarness(fileSize: VaudABI.regionSize, offset: 0)
        let sink = MockAudioOutputSink()
        let clock = SimulatedClock()
        let engine = EmulatorAudioEngine(regionOffset: 0, sink: sink, clockNowNs: { clock.nowNs() }, useWallClockTimers: false)
        harness.initGuestSession(id: 0x100B)

        // Snapshot restore pauses before it attaches: that attach stays paused.
        engine.pauseForVMStop()
        engine.attach(ramURL: harness.url)
        precondition(engine.telemetrySnapshotSync().state == .vmPaused)
        precondition((harness.hostFlags() & VaudABI.hostFlagReady) != 0)

        // The resume fails and the emulator stops, then boots cold.
        engine.detachSync()
        precondition((harness.hostFlags() & VaudABI.hostFlagReady) == 0,
                     "detach must clear HOST_READY so the guest's writer does not block")
        engine.attach(ramURL: harness.url)
        let snap = engine.telemetrySnapshotSync()
        precondition(snap.state == .idlePaused, "attach after detach must not stay vmPaused, got \(snap.state)")
        precondition((harness.hostFlags() & VaudABI.hostFlagReady) != 0)
        engine.detachSync()
    }

    // 12. Mute/unmute cycles leave no latency behind
    private static func testMuteCyclesDoNotAddLatency() throws {
        let harness = GuestVaudHarness(fileSize: VaudABI.regionSize, offset: 0)
        let sink = MockAudioOutputSink()
        let clock = SimulatedClock()
        let engine = EmulatorAudioEngine(regionOffset: 0, sink: sink, clockNowNs: { clock.nowNs() }, useWallClockTimers: false)
        harness.initGuestSession(id: 0x100C)
        engine.attach(ramURL: harness.url)
        harness.pushFrames(count: 1_440) { _, _ in (12_000, 12_000) }
        engine.stepEvaluationSync()
        precondition(engine.telemetrySnapshotSync().state == .playing)

        for cycle in 1...4 {
            engine.setMuted(true)
            var wakes = 0
            while engine.telemetrySnapshotSync().state == .playing && wakes < 12 {
                sink.drainOneBuffer(engine: engine)
                wakes += 1
            }
            precondition(engine.telemetrySnapshotSync().state == .mutedDrain)

            // Nothing reads the ring for 75 ms while the queue is parked; after that the
            // drain only keeps pace with the guest.
            harness.pushFrames(count: 3_600) { _, _ in (12_000, 12_000) }
            for _ in 0..<20 {
                harness.pushFrames(count: 480) { _, _ in (12_000, 12_000) }
                clock.advanceMs(10)
                engine.stepMuteDrainSync()
            }

            engine.setMuted(false)
            let snap = engine.telemetrySnapshotSync()
            let behind = Int(snap.unreadFrames) + sink.inFlightBuffers.reduce(0) { $0 + $1.count / 2 }
            precondition(snap.state == .playing, "unmute must resume playback")
            precondition(behind <= 1_440, "unmute \(cycle) must resume at the target lead, got \(behind) frames behind")
            precondition(snap.overruns == 0, "the skip on unmute is not an overrun")
        }
        engine.detachSync()
    }

    // 13. LiveAudioQueueSink smoke check + FD leak check across repeated start/stop cycles.
    // Only zeros reach CoreAudio, so the test is silent.
    private static func testLiveAudioQueueSinkCreationAndFDLeaks() throws {
        let baseFDs = openFDCount()
        precondition(baseFDs > 0)

        let harness = GuestVaudHarness(fileSize: VaudABI.regionSize, offset: 0)
        harness.initGuestSession(id: 0x3001)

        for _ in 0..<3 {
            let liveEngine = EmulatorAudioEngine(regionOffset: 0, sink: nil, useWallClockTimers: true)
            liveEngine.attach(ramURL: harness.url)
            let st = liveEngine.telemetrySnapshotSync().state
            precondition(st == .idlePaused, "unexpected state on live sink: \(st)")
            liveEngine.detachSync()
            precondition(!liveEngine.telemetrySnapshotSync().sinkQueueAlive, "sink must dispose on detach")

            // Do not assert AudioQueueStart == true strictly in case headless CI has no output device,
            // only that a queue that was created is disposed.
            let queue = DispatchQueue(label: "test.vaud.live-sink")
            let liveSink = LiveAudioQueueSink(workQueue: queue)
            queue.sync {
                liveSink.start { dst, maxFrames in
                    memset(dst, 0, maxFrames * VaudABI.bytesPerFrame)
                    return maxFrames
                }
                liveSink.dispose()
            }
            precondition(!liveSink.hasAllocatedQueue && !liveSink.isRunning, "sink must dispose")
        }

        let endFDs = openFDCount()
        precondition(abs(endFDs - baseFDs) <= 4, "FD leak suspected across attach/detach cycles: start=\(baseFDs) end=\(endFDs)")
    }
}
