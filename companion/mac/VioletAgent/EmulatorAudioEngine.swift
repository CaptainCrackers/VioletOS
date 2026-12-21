// Shared-memory VAUD audio ring engine for the Mac VioletOS emulator host.
//
// Maps the 192 KiB VAUD window in QEMU's guest.ram backing file
// (PA 0x491A_0000..0x491C_FFFF, offset 0x091A_0000) and plays 48 kHz
// interleaved S16LE stereo audio via AudioToolbox AudioQueue with
// zero idle CPU burn, click-free fade-in/out & underrun decay ramps,
// 48 kHz mute drain, and snapshot/pause/reset lifecycle handling.
//
// Keep AppKit / SwiftUI out of this file so CLI host tests compile cleanly.

import AudioToolbox
import Darwin
import Foundation

// MARK: - VAUD ABI Constants

enum VaudABI {
    /// Physical address in QEMU virt RAM map: RAM_BASE_PA (0x4000_0000) + 0x091A_0000.
    static let guestBasePA: UInt64 = 0x491A_0000
    /// Byte offset inside QEMU's `guest.ram` backing file.
    static let guestRAMOffset: Int = 0x091A_0000
    /// Total VAUD region size: 192 KiB (12 x 16 KiB pages).
    static let regionSize: Int = 192 * 1024

    static let hostHeaderOffset: Int = 0x00000
    static let guestHeaderOffset: Int = 0x04000
    static let ringDataOffset: Int = 0x10000

    /// `"VAUH"` little-endian (`'V' | ('A' << 8) | ('U' << 16) | ('H' << 24)`).
    static let hostMagic: UInt32 = 0x4855_4156
    /// `"VAUD"` little-endian (`'V' | ('A' << 8) | ('U' << 16) | ('D' << 24)`).
    static let guestMagic: UInt32 = 0x4455_4156
    static let abiVersion: UInt32 = 1

    static let sampleRate: UInt32 = 48_000
    static let channels: UInt32 = 2
    static let pcmFormatS16LE: UInt32 = 1
    static let ringFrames: Int = 32_768
    static let ringMask: UInt64 = 32_767
    static let bytesPerFrame: Int = 4
    static let defaultTargetLeadFrames: Int = 1_440 // 30 ms at 48 kHz

    // Host flags (`VaudHostHeader.host_flags`, offset +0x20)
    static let hostFlagReady: UInt32 = 1 << 0
    static let hostFlagPlaying: UInt32 = 1 << 1
    static let hostFlagMuted: UInt32 = 1 << 2
    static let hostFlagSleeping: UInt32 = 1 << 3
    static let hostFlagPaused: UInt32 = 1 << 4

    // Guest flags (`VaudGuestHeader.guest_flags`, offset +0x30)
    static let guestFlagOutputOn: UInt32 = 1 << 0
    static let guestFlagStreamActive: UInt32 = 1 << 1
    static let guestFlagHeadphones: UInt32 = 1 << 2
    static let guestFlagSilent: UInt32 = 1 << 3
}

// MARK: - Telemetry & Snapshot Types

enum EmulatorAudioState: String, Codable, Sendable {
    case detached
    case waitingForGuest = "waiting_for_guest"
    case idlePaused = "idle_paused"
    case playing
    case mutedDrain = "muted_drain"
    case vmPaused = "vm_paused"
}

struct EmulatorAudioTelemetry: Codable, Equatable, Sendable {
    let attached: Bool
    let state: EmulatorAudioState
    let guestSessionValid: Bool
    let hostSessionID: UInt64
    let guestSessionID: UInt64
    let ackedGuestSessionID: UInt64
    let readFrame: UInt64
    let writeFrame: UInt64
    let lastNonzeroFrame: UInt64
    let unreadFrames: UInt64
    let sampleRate: UInt32
    let channels: UInt32
    let ringFrames: UInt32
    let targetLeadFrames: UInt32
    let hostFlags: UInt32
    let guestFlags: UInt32
    let hostVolume: Float
    let hostVolumeQ15: UInt32
    let muted: Bool
    let playing: Bool
    let sleeping: Bool
    let guestOutputOn: Bool
    let guestStreamActive: Bool
    let guestVolume: UInt32
    let activeSound: UInt32
    let guestSerial: UInt32
    let underruns: UInt64
    let overruns: UInt64
    let doorbellWakeups: UInt64
    let timerWakeups: UInt64
    let audioQueueStarts: UInt64
    let audioQueuePauses: UInt64
    let audioQueueDisposes: UInt64
    let zeroSkips: UInt64
    let sinkQueueAlive: Bool
    let rmsLevel: Float
    let peakLevel: Float

    static let empty = EmulatorAudioTelemetry(
        attached: false,
        state: .detached,
        guestSessionValid: false,
        hostSessionID: 0,
        guestSessionID: 0,
        ackedGuestSessionID: 0,
        readFrame: 0,
        writeFrame: 0,
        lastNonzeroFrame: 0,
        unreadFrames: 0,
        sampleRate: VaudABI.sampleRate,
        channels: VaudABI.channels,
        ringFrames: UInt32(VaudABI.ringFrames),
        targetLeadFrames: UInt32(VaudABI.defaultTargetLeadFrames),
        hostFlags: 0,
        guestFlags: 0,
        hostVolume: 1.0,
        hostVolumeQ15: 32_768,
        muted: false,
        playing: false,
        sleeping: false,
        guestOutputOn: false,
        guestStreamActive: false,
        guestVolume: 0,
        activeSound: 0,
        guestSerial: 0,
        underruns: 0,
        overruns: 0,
        doorbellWakeups: 0,
        timerWakeups: 0,
        audioQueueStarts: 0,
        audioQueuePauses: 0,
        audioQueueDisposes: 0,
        zeroSkips: 0,
        sinkQueueAlive: false,
        rmsLevel: 0.0,
        peakLevel: 0.0
    )

    func encodeJSONData() -> Data? {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(self)
    }
}

// MARK: - Output Sink Abstraction (AudioQueue + Headless Test Mock)

typealias AudioFillCallback = (_ dst: UnsafeMutablePointer<Int16>, _ maxFrames: Int) -> Int

protocol AudioOutputSink: AnyObject {
    var sampleRate: UInt32 { get }
    var channels: UInt32 { get }
    var framesPerBuffer: Int { get }
    var bufferCount: Int { get }
    var isRunning: Bool { get }
    var hasAllocatedQueue: Bool { get }
    var inFlightBufferCount: Int { get }
    var onNeedBuffers: (() -> Void)? { get set }

    @discardableResult
    func start(fillBuffer: AudioFillCallback) -> Bool
    @discardableResult
    func enqueueAvailableBuffers(minInFlight: Int, fillBuffer: AudioFillCallback) -> Int
    func setHardwareVolume(_ volume: Float)
    func pauseAndFlush()
    func dispose()
}

/// Live `AudioToolbox` `AudioQueue` sink targeting 48 kHz stereo signed 16-bit PCM
/// (`6 x 256` frames = `32.0 ms`, matching `violetos-synth` `BLOCK_FRAMES = 256`).
///
/// The CoreAudio `AudioQueueOutputCallback` is kept lock-minimal and allocation-free:
/// it puts the returned `AudioQueueBufferRef` into a small pool guarded only by an
/// `os_unfair_lock` and pokes a `DispatchSourceUserDataAdd` source targeting the engine's
/// `audioQueue`. The queue pointer itself is created, paused, reset, and disposed solely
/// from `audioQueue`, eliminating callback-vs-dispose deadlocks.
final class LiveAudioQueueSink: AudioOutputSink {
    let sampleRate: UInt32
    let channels: UInt32
    let framesPerBuffer: Int
    let bufferCount: Int

    var onNeedBuffers: (() -> Void)?

    private let workQueue: DispatchQueue
    private var wakeSource: DispatchSourceUserDataAdd?
    private var audioQueue: AudioQueueRef?
    private var buffers: [AudioQueueBufferRef] = []

    // Protected only across very short scalar array operations inside callback & workQueue.
    private var poolLock = os_unfair_lock()
    private var freeIndices: [Int] = []
    private var inFlightFlags: [Bool] = []
    private var callbackActive = false

    private(set) var isRunning: Bool = false
    private var hardwareVolume: Float = 1.0

    var hasAllocatedQueue: Bool {
        audioQueue != nil
    }

    var inFlightBufferCount: Int {
        os_unfair_lock_lock(&poolLock)
        let count = inFlightFlags.reduce(into: 0) { acc, flag in
            if flag { acc += 1 }
        }
        os_unfair_lock_unlock(&poolLock)
        return count
    }

    init(
        workQueue: DispatchQueue,
        sampleRate: UInt32 = VaudABI.sampleRate,
        channels: UInt32 = VaudABI.channels,
        framesPerBuffer: Int = 256,
        bufferCount: Int = 6
    ) {
        self.workQueue = workQueue
        self.sampleRate = sampleRate
        self.channels = channels
        self.framesPerBuffer = framesPerBuffer
        self.bufferCount = bufferCount
        self.freeIndices.reserveCapacity(bufferCount)
        self.inFlightFlags = Array(repeating: false, count: bufferCount)

        let source = DispatchSource.makeUserDataAddSource(queue: workQueue)
        source.setEventHandler { [weak self] in
            self?.onNeedBuffers?()
        }
        source.resume()
        self.wakeSource = source
    }

    deinit {
        dispose()
        wakeSource?.cancel()
        wakeSource = nil
    }

    @discardableResult
    func start(fillBuffer: AudioFillCallback) -> Bool {
        guard ensureQueueAllocated() else { return false }
        guard let aq = audioQueue else { return false }

        if !isRunning {
            AudioQueueSetParameter(aq, kAudioQueueParam_Volume, hardwareVolume)
            _ = enqueueAvailableBuffers(minInFlight: 2, fillBuffer: fillBuffer)
            let status = AudioQueueStart(aq, nil)
            if status != noErr {
                return false
            }
            isRunning = true
        } else {
            _ = enqueueAvailableBuffers(minInFlight: 2, fillBuffer: fillBuffer)
        }
        return true
    }

    @discardableResult
    func enqueueAvailableBuffers(minInFlight: Int, fillBuffer: AudioFillCallback) -> Int {
        guard let aq = audioQueue else { return 0 }
        var enqueued = 0

        while let idx = popFreeBufferIndex() {
            let bufRef = buffers[idx]
            let capacityFrames = Int(bufRef.pointee.mAudioDataBytesCapacity) / VaudABI.bytesPerFrame
            let targetFrames = min(framesPerBuffer, capacityFrames)
            let ptr = bufRef.pointee.mAudioData.assumingMemoryBound(to: Int16.self)

            let filledFrames = fillBuffer(ptr, targetFrames)
            if filledFrames <= 0 {
                // Nothing to play right now. Keep at least `minInFlight` buffers inside
                // CoreAudio so playback remains seamless; hold excess free buffers back so
                // new PCM frames can enter immediately without queuing extra zeros ahead.
                let currentlyInFlight = inFlightBufferCount
                if currentlyInFlight < minInFlight {
                    let zeroBytes = targetFrames * VaudABI.bytesPerFrame
                    memset(ptr, 0, zeroBytes)
                    bufRef.pointee.mAudioDataByteSize = UInt32(zeroBytes)
                } else {
                    pushFreeBufferIndex(idx)
                    break
                }
            } else {
                bufRef.pointee.mAudioDataByteSize = UInt32(filledFrames * VaudABI.bytesPerFrame)
            }

            markInFlight(idx, true)
            let status = AudioQueueEnqueueBuffer(aq, bufRef, 0, nil)
            if status != noErr {
                markInFlight(idx, false)
                pushFreeBufferIndex(idx)
                break
            }
            enqueued += 1
        }
        return enqueued
    }

    func setHardwareVolume(_ volume: Float) {
        hardwareVolume = max(0.0, min(1.0, volume))
        if let aq = audioQueue {
            AudioQueueSetParameter(aq, kAudioQueueParam_Volume, hardwareVolume)
        }
    }

    func pauseAndFlush() {
        guard let aq = audioQueue else {
            isRunning = false
            return
        }
        if isRunning {
            _ = AudioQueuePause(aq)
            isRunning = false
        }
        _ = AudioQueueReset(aq)
        reclaimAllBuffers()
    }

    func dispose() {
        guard let aq = audioQueue else {
            isRunning = false
            return
        }
        os_unfair_lock_lock(&poolLock)
        callbackActive = false
        os_unfair_lock_unlock(&poolLock)

        isRunning = false
        _ = AudioQueueStop(aq, true)
        _ = AudioQueueDispose(aq, true)
        audioQueue = nil
        buffers.removeAll(keepingCapacity: false)

        os_unfair_lock_lock(&poolLock)
        freeIndices.removeAll(keepingCapacity: true)
        for i in inFlightFlags.indices { inFlightFlags[i] = false }
        os_unfair_lock_unlock(&poolLock)
    }

    private func ensureQueueAllocated() -> Bool {
        if audioQueue != nil { return true }

        var asbd = AudioStreamBasicDescription(
            mSampleRate: Float64(sampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: UInt32(VaudABI.bytesPerFrame),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(VaudABI.bytesPerFrame),
            mChannelsPerFrame: channels,
            mBitsPerChannel: 16,
            mReserved: 0
        )

        var newQueue: AudioQueueRef?
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let callback: AudioQueueOutputCallback = { inUserData, _, inBuffer in
            guard let inUserData else { return }
            let sink = Unmanaged<LiveAudioQueueSink>.fromOpaque(inUserData).takeUnretainedValue()
            sink.handleCallbackReturned(buffer: inBuffer)
        }

        let createStatus = AudioQueueNewOutput(&asbd, callback, selfPtr, nil, nil, 0, &newQueue)
        guard createStatus == noErr, let aq = newQueue else {
            return false
        }

        let byteSize = UInt32(framesPerBuffer * VaudABI.bytesPerFrame)
        var allocated: [AudioQueueBufferRef] = []
        allocated.reserveCapacity(bufferCount)
        for _ in 0..<bufferCount {
            var buf: AudioQueueBufferRef?
            let allocStatus = AudioQueueAllocateBuffer(aq, byteSize, &buf)
            guard allocStatus == noErr, let validBuf = buf else {
                _ = AudioQueueDispose(aq, true)
                return false
            }
            allocated.append(validBuf)
        }

        self.audioQueue = aq
        self.buffers = allocated
        os_unfair_lock_lock(&poolLock)
        self.callbackActive = true
        self.freeIndices = Array(0..<allocated.count)
        for i in self.inFlightFlags.indices { self.inFlightFlags[i] = false }
        os_unfair_lock_unlock(&poolLock)

        AudioQueueSetParameter(aq, kAudioQueueParam_Volume, hardwareVolume)
        return true
    }

    private func handleCallbackReturned(buffer: AudioQueueBufferRef) {
        var shouldWake = false
        os_unfair_lock_lock(&poolLock)
        if callbackActive {
            if let idx = buffers.firstIndex(where: { $0 == buffer }) {
                if inFlightFlags[idx] {
                    inFlightFlags[idx] = false
                }
                if !freeIndices.contains(idx) {
                    freeIndices.append(idx)
                }
                shouldWake = true
            }
        }
        os_unfair_lock_unlock(&poolLock)
        if shouldWake {
            wakeSource?.add(data: 1)
        }
    }

    private func popFreeBufferIndex() -> Int? {
        os_unfair_lock_lock(&poolLock)
        defer { os_unfair_lock_unlock(&poolLock) }
        guard !freeIndices.isEmpty else { return nil }
        return freeIndices.removeFirst()
    }

    private func pushFreeBufferIndex(_ idx: Int) {
        os_unfair_lock_lock(&poolLock)
        if !freeIndices.contains(idx) {
            freeIndices.append(idx)
        }
        os_unfair_lock_unlock(&poolLock)
    }

    private func markInFlight(_ idx: Int, _ flag: Bool) {
        os_unfair_lock_lock(&poolLock)
        if idx < inFlightFlags.count {
            inFlightFlags[idx] = flag
        }
        os_unfair_lock_unlock(&poolLock)
    }

    private func reclaimAllBuffers() {
        os_unfair_lock_lock(&poolLock)
        freeIndices = Array(0..<buffers.count)
        for i in inFlightFlags.indices { inFlightFlags[i] = false }
        os_unfair_lock_unlock(&poolLock)
    }
}

// MARK: - Mapped VAUD Shared Memory Accessors

private struct VaudMapping {
    let base: UnsafeMutableRawPointer
    let length: Int
    let regionOffset: Int

    var hostPtr: UnsafeMutableRawPointer { base.advanced(by: VaudABI.hostHeaderOffset) }
    var guestPtr: UnsafeMutableRawPointer { base.advanced(by: VaudABI.guestHeaderOffset) }
    var ringPtr: UnsafeMutableRawPointer { base.advanced(by: VaudABI.ringDataOffset) }

    // Host header accessors (`VaudHostHeader` @ +0x00000)
    func writeHostMagicAndVersion() {
        violet_atomic_store_relaxed_u32(hostPtr.advanced(by: 0x04).assumingMemoryBound(to: UInt32.self), VaudABI.abiVersion)
        violet_atomic_store_release_u32(hostPtr.advanced(by: 0x00).assumingMemoryBound(to: UInt32.self), VaudABI.hostMagic)
    }

    func hostMagic() -> UInt32 {
        violet_atomic_load_acquire_u32(hostPtr.advanced(by: 0x00).assumingMemoryBound(to: UInt32.self))
    }

    func hostSessionID() -> UInt64 {
        violet_atomic_load_acquire_u64(hostPtr.advanced(by: 0x08).assumingMemoryBound(to: UInt64.self))
    }

    func setHostSessionID(_ v: UInt64) {
        violet_atomic_store_release_u64(hostPtr.advanced(by: 0x08).assumingMemoryBound(to: UInt64.self), v)
    }

    func hostReadFrame() -> UInt64 {
        violet_atomic_load_acquire_u64(hostPtr.advanced(by: 0x10).assumingMemoryBound(to: UInt64.self))
    }

    func setHostReadFrame(_ v: UInt64) {
        violet_atomic_store_release_u64(hostPtr.advanced(by: 0x10).assumingMemoryBound(to: UInt64.self), v)
    }

    func guestSessionAck() -> UInt64 {
        violet_atomic_load_acquire_u64(hostPtr.advanced(by: 0x18).assumingMemoryBound(to: UInt64.self))
    }

    func setGuestSessionAck(_ v: UInt64) {
        violet_atomic_store_release_u64(hostPtr.advanced(by: 0x18).assumingMemoryBound(to: UInt64.self), v)
    }

    func hostFlags() -> UInt32 {
        violet_atomic_load_acquire_u32(hostPtr.advanced(by: 0x20).assumingMemoryBound(to: UInt32.self))
    }

    func setHostFlags(_ v: UInt32) {
        violet_atomic_store_release_u32(hostPtr.advanced(by: 0x20).assumingMemoryBound(to: UInt32.self), v)
    }

    func setHostVolumeQ15(_ v: UInt32) {
        violet_atomic_store_release_u32(hostPtr.advanced(by: 0x24).assumingMemoryBound(to: UInt32.self), v)
    }

    func setHostUnderruns(_ v: UInt32) {
        violet_atomic_store_release_u32(hostPtr.advanced(by: 0x28).assumingMemoryBound(to: UInt32.self), v)
    }

    func setHostOverruns(_ v: UInt32) {
        violet_atomic_store_release_u32(hostPtr.advanced(by: 0x2C).assumingMemoryBound(to: UInt32.self), v)
    }

    func clearGuestHeader() {
        memset(guestPtr, 0, 128)
    }

    func zeroFullRegionForCleanReset() {
        memset(base, 0, length)
    }

    // Guest header accessors (`VaudGuestHeader` @ +0x04000)
    func guestMagic() -> UInt32 {
        violet_atomic_load_acquire_u32(guestPtr.advanced(by: 0x00).assumingMemoryBound(to: UInt32.self))
    }

    func guestVersion() -> UInt32 {
        violet_atomic_load_acquire_u32(guestPtr.advanced(by: 0x04).assumingMemoryBound(to: UInt32.self))
    }

    func guestSessionID() -> UInt64 {
        violet_atomic_load_acquire_u64(guestPtr.advanced(by: 0x08).assumingMemoryBound(to: UInt64.self))
    }

    func guestWriteFrame() -> UInt64 {
        violet_atomic_load_acquire_u64(guestPtr.advanced(by: 0x10).assumingMemoryBound(to: UInt64.self))
    }

    func guestLastNonzeroFrame() -> UInt64 {
        violet_atomic_load_acquire_u64(guestPtr.advanced(by: 0x18).assumingMemoryBound(to: UInt64.self))
    }

    func guestSampleRate() -> UInt32 {
        violet_atomic_load_relaxed_u32(guestPtr.advanced(by: 0x20).assumingMemoryBound(to: UInt32.self))
    }

    func guestChannels() -> UInt32 {
        violet_atomic_load_relaxed_u32(guestPtr.advanced(by: 0x24).assumingMemoryBound(to: UInt32.self))
    }

    func guestFormat() -> UInt32 {
        violet_atomic_load_relaxed_u32(guestPtr.advanced(by: 0x28).assumingMemoryBound(to: UInt32.self))
    }

    func guestRingFrames() -> UInt32 {
        violet_atomic_load_relaxed_u32(guestPtr.advanced(by: 0x2C).assumingMemoryBound(to: UInt32.self))
    }

    func guestFlags() -> UInt32 {
        violet_atomic_load_acquire_u32(guestPtr.advanced(by: 0x30).assumingMemoryBound(to: UInt32.self))
    }

    func guestVolume() -> UInt32 {
        violet_atomic_load_relaxed_u32(guestPtr.advanced(by: 0x34).assumingMemoryBound(to: UInt32.self))
    }

    func guestActiveSound() -> UInt32 {
        violet_atomic_load_acquire_u32(guestPtr.advanced(by: 0x38).assumingMemoryBound(to: UInt32.self))
    }

    func guestSerial() -> UInt32 {
        violet_atomic_load_relaxed_u32(guestPtr.advanced(by: 0x3C).assumingMemoryBound(to: UInt32.self))
    }

    func guestTargetLeadFrames() -> UInt32 {
        violet_atomic_load_relaxed_u32(guestPtr.advanced(by: 0x44).assumingMemoryBound(to: UInt32.self))
    }

    func isGuestHeaderValid() -> Bool {
        guestMagic() == VaudABI.guestMagic
            && guestVersion() == VaudABI.abiVersion
            && guestSessionID() != 0
            && guestSampleRate() == VaudABI.sampleRate
            && guestChannels() == VaudABI.channels
            && guestFormat() == VaudABI.pcmFormatS16LE
            && guestRingFrames() == UInt32(VaudABI.ringFrames)
    }

    func ringSamplesPtr() -> UnsafePointer<Int16> {
        UnsafePointer(ringPtr.assumingMemoryBound(to: Int16.self))
    }

    static func map(ramURL: URL, offset: Int) -> VaudMapping? {
        let fd = Darwin.open(ramURL.path, O_RDWR)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else { return nil }
        let requiredEnd = Int64(offset) + Int64(VaudABI.regionSize)
        guard st.st_size >= requiredEnd else { return nil }

        let mapped = Darwin.mmap(
            nil,
            VaudABI.regionSize,
            PROT_READ | PROT_WRITE,
            MAP_SHARED,
            fd,
            off_t(offset)
        )
        guard mapped != MAP_FAILED, let base = mapped else { return nil }
        return VaudMapping(base: base, length: VaudABI.regionSize, regionOffset: offset)
    }

    func unmap() {
        Darwin.munmap(base, length)
    }
}

// MARK: - Monotonic Session Generator

private enum HostSessionCounter {
    private static var lock = os_unfair_lock()
    private static var counter: UInt64 = {
        let now = DispatchTime.now().uptimeNanoseconds
        let pid = UInt64(getpid())
        let seed = (now ^ (pid << 20)) & 0x0FFF_FFFF_FFFF_FFFF
        return max(1, seed)
    }()

    static func next() -> UInt64 {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        counter &+= 1
        if counter == 0 { counter = 1 }
        return counter
    }
}

// MARK: - EmulatorAudioEngine

/// Host-side VAUD shared-memory audio consumer and playback engine.
final class EmulatorAudioEngine {
    static let startPrefillFrames = 512           // 2 x 256 frames (10.67 ms, matches Synth prime)
    static let shortBurstAgeThresholdNs: UInt64 = 8_000_000 // 8 ms max age for short non-zero click < 512
    static let fadeFrames = 128                   // 2.67 ms click-free gain ramp
    static let underrunDecayFrames = 64           // 1.33 ms mid-stream underrun decay to zero
    static let silenceAutoPauseFrames = 12_000    // 250 ms continuous drained silence -> pause
    static let disposeAfterIdleSeconds: Double = 3.0
    static let activeIdlePollNs: UInt64 = 20_000_000   // 20 ms when GUEST_STREAM_ACTIVE || active_sound
    static let activeIdleLeewayNs: UInt64 = 5_000_000
    static let deepIdlePollNs: UInt64 = 100_000_000    // 100 ms when fully silent/idle
    static let deepIdleLeewayNs: UInt64 = 50_000_000
    static let muteDrainIntervalNs: UInt64 = 10_000_000 // 10 ms 48 kHz drain cadence while muted
    static let muteDrainLeewayNs: UInt64 = 1_000_000

    let workQueue: DispatchQueue
    private let sink: AudioOutputSink
    private let regionOffset: Int
    private let clockNowNs: () -> UInt64
    private let useWallClockTimers: Bool

    private var mapping: VaudMapping?
    private var attachedURL: URL?
    private var state: EmulatorAudioState = .detached

    // Session & ring tracking (mutated solely on `workQueue`)
    private var hostSessionID: UInt64 = 0
    private var ackedGuestSessionID: UInt64 = 0
    private var localReadFrame: UInt64 = 0
    private var lastObservedWriteFrame: UInt64 = 0
    private var pendingFastForwardOnValidGuest = false
    private var vmPaused = false
    private var muted = false
    private var volume: Float = 1.0

    // Startup burst aging & silence / dispose timers
    private var shortBurstFirstSeenNs: UInt64?
    private var consecutiveZeroFramesPlaying: Int = 0
    private var inUnderrunEpisode = false
    private var idleEnteredNs: UInt64 = 0
    private var pendingMuteAfterFade = false
    private var lastBufferEndedSilent = false

    // DSP envelope & metering state (mutated solely on `workQueue`)
    private var currentGain: Float = 0.0
    private var rampStartGain: Float = 0.0
    private var rampTargetGain: Float = 1.0
    private var rampSamplesDone: Int = 0
    private var rampTotalSamples: Int = 0

    private var lastOutputLeft: Int16 = 0
    private var lastOutputRight: Int16 = 0
    private var underrunDecayRemaining: Int = 0
    private var underrunStartLeft: Int16 = 0
    private var underrunStartRight: Int16 = 0

    private var smoothedRMS: Float = 0.0
    private var smoothedPeak: Float = 0.0

    // Mute drain pacing clock
    private var muteDrainLastNs: UInt64 = 0
    private var muteDrainRemainderNs: UInt64 = 0

    // Counters
    private var underruns: UInt64 = 0
    private var overruns: UInt64 = 0
    private var doorbellWakeups: UInt64 = 0
    private var timerWakeups: UInt64 = 0
    private var audioQueueStarts: UInt64 = 0
    private var audioQueuePauses: UInt64 = 0
    private var audioQueueDisposes: UInt64 = 0
    private var zeroSkips: UInt64 = 0

    // Coalesced GCD timers (only created when needed on `workQueue`)
    private var idleCheckTimer: DispatchSourceTimer?
    private var idleTimerIntervalNs: UInt64 = 0
    private var muteDrainTimer: DispatchSourceTimer?
    private var disposeTimer: DispatchSourceTimer?

    // Atomic/locked snapshot cache for lock-free UI/HTTP status reads
    private var telemetryLock = os_unfair_lock()
    private var cachedTelemetry: EmulatorAudioTelemetry = .empty

    /// Optional callback invoked on `workQueue` whenever significant state transitions occur
    /// or metering updates cleanly (e.g. for SwiftUI publishing).
    var onTelemetryChanged: ((EmulatorAudioTelemetry) -> Void)?

    init(
        regionOffset: Int = VaudABI.guestRAMOffset,
        sink: AudioOutputSink? = nil,
        clockNowNs: (() -> UInt64)? = nil,
        useWallClockTimers: Bool = true
    ) {
        let queue = DispatchQueue(label: "com.violetos.agent.emulator-audio", qos: .userInteractive)
        self.workQueue = queue
        self.regionOffset = regionOffset
        self.sink = sink ?? LiveAudioQueueSink(workQueue: queue)
        self.clockNowNs = clockNowNs ?? { DispatchTime.now().uptimeNanoseconds }
        self.useWallClockTimers = useWallClockTimers

        self.sink.onNeedBuffers = { [weak self] in
            self?.handleSinkNeedBuffers()
        }
    }

    deinit {
        workQueue.sync {
            cancelAllTimersLocked()
            sink.dispose()
            mapping?.unmap()
            mapping = nil
            attachedURL = nil
        }
    }

    // MARK: - Pre-Launch Static Helper

    /// Pre-initializes the VAUD host header in `guest.ram` before launching a cold VM
    /// (and clears any stale guest header bytes from an earlier run). Does NOT reset
    /// existing RAM when restoring a snapshot (`RSM1`).
    @discardableResult
    static func prepareGuestRAMBeforeLaunch(
        ramURL: URL,
        muted: Bool = false,
        volume: Float = 1.0,
        offset: Int = VaudABI.guestRAMOffset
    ) -> UInt64? {
        guard let map = VaudMapping.map(ramURL: ramURL, offset: offset) else { return nil }
        defer { map.unmap() }

        let sessionID = HostSessionCounter.next()
        map.zeroFullRegionForCleanReset()
        initializeHostHeader(
            in: map,
            hostSessionID: sessionID,
            muted: muted,
            volume: volume,
            sleeping: true,
            paused: false
        )
        return sessionID
    }

    private static func initializeHostHeader(
        in map: VaudMapping,
        hostSessionID: UInt64,
        muted: Bool,
        volume: Float,
        sleeping: Bool,
        paused: Bool
    ) {
        let clampedVol = max(0.0, min(1.0, volume))
        let q15 = UInt32((clampedVol * 32_768.0).rounded())
        var flags = VaudABI.hostFlagReady
        if muted { flags |= VaudABI.hostFlagMuted }
        if sleeping { flags |= VaudABI.hostFlagSleeping }
        if paused { flags |= VaudABI.hostFlagPaused }

        map.setHostSessionID(hostSessionID)
        map.setHostReadFrame(0)
        map.setGuestSessionAck(0)
        map.setHostFlags(flags)
        map.setHostVolumeQ15(q15)
        map.setHostUnderruns(0)
        map.setHostOverruns(0)
        violet_atomic_fence_seq_cst()
        map.writeHostMagicAndVersion()
    }

    // MARK: - Public Lifecycle API

    /// Maps `guest.ram` and begins monitoring `VAUD`.
    /// Pass `resetStaleToWrite: true` on `RSM1` snapshot restore so stale snapshot-era
    /// frames in the ring are skipped immediately instead of replaying clicks or overruns.
    func attach(ramURL: URL, resetStaleToWrite: Bool = false) {
        workQueue.async { [weak self] in
            self?.performAttach(ramURL: ramURL, resetStaleToWrite: resetStaleToWrite)
        }
    }

    /// Unmaps `guest.ram`, pauses/disposes the output sink, and cancels timers cleanly.
    func detach() {
        workQueue.async { [weak self] in
            self?.performDetach()
        }
    }

    /// Synchronous variant used before teardown or in deterministic tests.
    func detachSync() {
        workQueue.sync {
            performDetach()
        }
    }

    /// Called immediately before QMP `system_reset` so stale pre-reset guest headers and
    /// buffered playback cannot bleed across reboots.
    func rotateSessionBeforeReset(ramURL: URL? = nil) {
        workQueue.sync {
            let previousPlaying = sink.isRunning
            if previousPlaying {
                sink.pauseAndFlush()
                audioQueuePauses &+= 1
            }
            cancelAllTimersLocked()
            resetDSPStateLocked(keepUserControls: true)

            let nextSession = HostSessionCounter.next()
            self.hostSessionID = nextSession
            self.ackedGuestSessionID = 0
            self.localReadFrame = 0
            self.lastObservedWriteFrame = 0
            self.pendingFastForwardOnValidGuest = false
            self.shortBurstFirstSeenNs = nil
            self.consecutiveZeroFramesPlaying = 0
            self.inUnderrunEpisode = false
            self.pendingMuteAfterFade = false

            let targetMap: VaudMapping?
            let tempOwned: Bool
            if let existing = mapping {
                targetMap = existing
                tempOwned = false
            } else if let url = ramURL ?? attachedURL, let opened = VaudMapping.map(ramURL: url, offset: regionOffset) {
                targetMap = opened
                tempOwned = true
            } else {
                targetMap = nil
                tempOwned = false
            }

            if let map = targetMap {
                map.zeroFullRegionForCleanReset()
                Self.initializeHostHeader(
                    in: map,
                    hostSessionID: nextSession,
                    muted: muted,
                    volume: volume,
                    sleeping: true,
                    paused: vmPaused
                )
                if tempOwned { map.unmap() }
            }

            if mapping != nil {
                state = vmPaused ? .vmPaused : .waitingForGuest
                if !vmPaused { scheduleIdleCheckTimerIfNeeded() }
            } else {
                state = .detached
            }
            publishTelemetryLocked()
        }
    }

    /// Pauses output & cancels timers when QEMU VM is paused (`qmp.stop` / snapshot capture).
    func pauseForVMStop() {
        workQueue.async { [weak self] in
            self?.performPauseForVMStop()
        }
    }

    /// Resumes checking `VAUD` after QEMU VM resumes (`qmp.cont` / snapshot restore).
    func resumeAfterVMCont(fastForward: Bool = false) {
        workQueue.async { [weak self] in
            self?.performResumeAfterVMCont(fastForward: fastForward)
        }
    }

    /// Called from `FrameDoorbellSession.onAudioWakeCheck` on `doorbellQueue`.
    /// When `.playing`, immediately feeds waiting buffers; when `.idlePaused`, inspects `VAUD`
    /// once with zero timer dependency.
    func wakeFromDoorbell() {
        workQueue.async { [weak self] in
            guard let self else { return }
            guard self.mapping != nil, !self.vmPaused else { return }
            self.doorbellWakeups &+= 1
            self.evaluateVAUDState()
        }
    }

    /// Updates user mute state (`HOST_MUTED`) cleanly.
    func setMuted(_ newMuted: Bool) {
        workQueue.async { [weak self] in
            self?.performSetMuted(newMuted)
        }
    }

    /// Updates user volume (`0.0 ... 1.0` -> `host_volume_q15` `0 ... 32768`).
    func setVolume(_ newVolume: Float) {
        workQueue.async { [weak self] in
            self?.performSetVolume(newVolume)
        }
    }

    /// Returns the most recent lock-free telemetry snapshot.
    func telemetrySnapshot() -> EmulatorAudioTelemetry {
        os_unfair_lock_lock(&telemetryLock)
        let snap = cachedTelemetry
        os_unfair_lock_unlock(&telemetryLock)
        return snap
    }

    /// Synchronizes all pending queue operations and returns up-to-date telemetry.
    func telemetrySnapshotSync() -> EmulatorAudioTelemetry {
        workQueue.sync {
            publishTelemetryLocked()
            return telemetrySnapshot()
        }
    }

    /// Encodes the live telemetry dictionary as JSON `Data` for `/v1/status` & `/v1/shm/stats`.
    func statsJSONData() -> Data? {
        // A rocker press updates VAUD even while playback is idle. There may
        // be no audio callback to refresh the cached snapshot before this RPC.
        telemetrySnapshotSync().encodeJSONData()
    }

    // MARK: - Deterministic Test / Stepping Entry Points (Internal)

    /// Evaluates VAUD state synchronously on `workQueue` (used by unit tests with simulated clocks).
    func stepEvaluationSync() {
        workQueue.sync {
            guard mapping != nil, !vmPaused else { return }
            evaluateVAUDState()
        }
    }

    /// Advances mute drain synchronously for deterministic unit tests using a custom clock.
    func stepMuteDrainSync() {
        workQueue.sync {
            guard mapping != nil, !vmPaused, muted else { return }
            runMuteDrainTick()
        }
    }

    // MARK: - Core State Machine (runs strictly on `workQueue`)

    private func performAttach(ramURL: URL, resetStaleToWrite: Bool) {
        if attachedURL == ramURL, mapping != nil {
            if resetStaleToWrite {
                pendingFastForwardOnValidGuest = true
            }
            evaluateVAUDState()
            return
        }

        performDetachLocked(disposeSink: false)

        guard let map = VaudMapping.map(ramURL: ramURL, offset: regionOffset) else {
            state = .detached
            publishTelemetryLocked()
            return
        }

        self.mapping = map
        self.attachedURL = ramURL
        self.pendingFastForwardOnValidGuest = resetStaleToWrite
        self.ackedGuestSessionID = 0
        self.localReadFrame = 0
        self.lastObservedWriteFrame = 0
        self.shortBurstFirstSeenNs = nil
        self.consecutiveZeroFramesPlaying = 0
        self.inUnderrunEpisode = false
        self.pendingMuteAfterFade = false

        // Preserve existing valid VAUH session prepared before launch, or mint one now.
        if map.hostMagic() == VaudABI.hostMagic, map.hostSessionID() != 0 {
            self.hostSessionID = map.hostSessionID()
            syncHostHeaderFlagsAndVolume(in: map, playing: false, sleeping: !muted)
        } else {
            let sid = HostSessionCounter.next()
            self.hostSessionID = sid
            Self.initializeHostHeader(
                in: map,
                hostSessionID: sid,
                muted: muted,
                volume: volume,
                sleeping: !muted,
                paused: vmPaused
            )
        }

        if vmPaused {
            state = .vmPaused
        } else {
            state = .waitingForGuest
            evaluateVAUDState()
        }
        publishTelemetryLocked()
    }

    private func performDetach() {
        performDetachLocked(disposeSink: true)
        // A stop after a failed resume must not leave the next boot's attach in `.vmPaused`.
        vmPaused = false
        publishTelemetryLocked()
    }

    private func performDetachLocked(disposeSink: Bool) {
        cancelAllTimersLocked()
        if sink.isRunning {
            sink.pauseAndFlush()
            audioQueuePauses &+= 1
        }
        if disposeSink, sink.hasAllocatedQueue {
            sink.dispose()
            audioQueueDisposes &+= 1
        }
        // Without HOST_READY the guest drops frames instead of blocking on a full ring.
        mapping?.setHostFlags(0)
        mapping?.unmap()
        mapping = nil
        attachedURL = nil
        hostSessionID = 0
        ackedGuestSessionID = 0
        localReadFrame = 0
        lastObservedWriteFrame = 0
        pendingFastForwardOnValidGuest = false
        shortBurstFirstSeenNs = nil
        consecutiveZeroFramesPlaying = 0
        inUnderrunEpisode = false
        pendingMuteAfterFade = false
        resetDSPStateLocked(keepUserControls: true)
        state = .detached
    }

    private func performPauseForVMStop() {
        vmPaused = true
        cancelAllTimersLocked()
        if sink.isRunning {
            sink.pauseAndFlush()
            audioQueuePauses &+= 1
        }
        resetDSPStateLocked(keepUserControls: true)
        shortBurstFirstSeenNs = nil
        consecutiveZeroFramesPlaying = 0
        pendingMuteAfterFade = false
        if let map = mapping {
            syncHostHeaderFlagsAndVolume(in: map, playing: false, sleeping: true)
        }
        if mapping != nil {
            state = .vmPaused
        }
        publishTelemetryLocked()
    }

    private func performResumeAfterVMCont(fastForward: Bool) {
        vmPaused = false
        guard mapping != nil else { return }
        if fastForward {
            pendingFastForwardOnValidGuest = true
        }
        resetDSPStateLocked(keepUserControls: true)
        state = .waitingForGuest
        evaluateVAUDState()
        publishTelemetryLocked()
    }

    private func performSetMuted(_ newMuted: Bool) {
        guard muted != newMuted else { return }
        muted = newMuted
        if let map = mapping {
            syncHostHeaderFlagsAndVolume(in: map, playing: sink.isRunning, sleeping: false)
        }

        if newMuted {
            if sink.isRunning && state == .playing {
                // Smooth 128-frame fade-out before parking hardware and entering mute drain.
                startGainRampLocked(target: 0.0, frames: Self.fadeFrames)
                pendingMuteAfterFade = true
            } else {
                transitionIntoMutedDrainLocked()
            }
        } else {
            pendingMuteAfterFade = false
            cancelMuteDrainTimerLocked()
            sink.setHardwareVolume(1.0)
            if state == .playing {
                // Unmuted before the fade-out parked the queue: fade back in.
                startGainRampLocked(target: volume, frames: Self.fadeFrames)
            }
            if mapping != nil, !vmPaused {
                if state == .mutedDrain {
                    if let map = mapping { skipMutedBacklogLocked(map: map) }
                    state = .idlePaused
                    idleEnteredNs = clockNowNs()
                }
                evaluateVAUDState()
            }
        }
        publishTelemetryLocked()
    }

    private func performSetVolume(_ newVolume: Float) {
        let clamped = max(0.0, min(1.0, newVolume))
        volume = clamped
        if let map = mapping {
            let q15 = UInt32((clamped * 32_768.0).rounded())
            map.setHostVolumeQ15(q15)
        }
        if !muted {
            sink.setHardwareVolume(1.0)
            if state == .playing && !pendingMuteAfterFade {
                startGainRampLocked(target: clamped, frames: Self.fadeFrames)
            } else {
                rampTargetGain = clamped
            }
        }
        publishTelemetryLocked()
    }

    /// Evaluates guest header state, handles session negotiation, overruns, zero-skip,
    /// start-on-active-audio, and adaptive idle sleep scheduling.
    private func evaluateVAUDState() {
        guard let map = mapping, !vmPaused else { return }

        guard map.isGuestHeaderValid() else {
            if sink.isRunning {
                sink.pauseAndFlush()
                audioQueuePauses &+= 1
            }
            if state != .waitingForGuest {
                state = .waitingForGuest
                ackedGuestSessionID = 0
                syncHostHeaderFlagsAndVolume(in: map, playing: false, sleeping: true)
            }
            scheduleIdleCheckTimerIfNeeded()
            publishTelemetryLocked()
            return
        }

        let guestSID = map.guestSessionID()
        let writeFrame = map.guestWriteFrame()
        let targetLead = max(256, min(VaudABI.ringFrames / 2, Int(map.guestTargetLeadFrames() == 0 ? UInt32(VaudABI.defaultTargetLeadFrames) : map.guestTargetLeadFrames())))

        // Detect new or rotated guest session (e.g. cold boot AUDIO::init or guest driver restart).
        if guestSID != ackedGuestSessionID {
            if sink.isRunning {
                sink.pauseAndFlush()
                audioQueuePauses &+= 1
            }
            ackedGuestSessionID = guestSID
            resetDSPStateLocked(keepUserControls: true)
            shortBurstFirstSeenNs = nil
            consecutiveZeroFramesPlaying = 0
            inUnderrunEpisode = false
            pendingMuteAfterFade = false

            if pendingFastForwardOnValidGuest {
                localReadFrame = writeFrame
                pendingFastForwardOnValidGuest = false
            } else if writeFrame > UInt64(VaudABI.ringFrames) {
                localReadFrame = writeFrame &- UInt64(targetLead)
                overruns &+= 1
                map.setHostOverruns(UInt32(truncatingIfNeeded: overruns))
            } else {
                localReadFrame = 0
            }

            map.setHostReadFrame(localReadFrame)
            map.setGuestSessionAck(guestSID)
            violet_atomic_fence_seq_cst()

            if muted {
                transitionIntoMutedDrainLocked()
            } else {
                state = .idlePaused
                idleEnteredNs = clockNowNs()
                scheduleDisposeTimerIfNeeded()
            }
        } else if pendingFastForwardOnValidGuest {
            pendingFastForwardOnValidGuest = false
            if writeFrame > localReadFrame {
                localReadFrame = writeFrame
                map.setHostReadFrame(localReadFrame)
            }
        }

        lastObservedWriteFrame = writeFrame

        // Protect against invalid / non-monotonic write cursor within same session.
        if writeFrame < localReadFrame {
            localReadFrame = writeFrame
            map.setHostReadFrame(localReadFrame)
        }

        if muted {
            if state != .mutedDrain && !pendingMuteAfterFade {
                transitionIntoMutedDrainLocked()
            }
            if state == .mutedDrain {
                updateMuteDrainArming(map: map)
            }
            publishTelemetryLocked()
            return
        }

        switch state {
        case .playing:
            // Top up free AudioQueue buffers immediately when wakeFromDoorbell arrives.
            if sink.inFlightBufferCount < sink.bufferCount {
                _ = sink.enqueueAvailableBuffers(minInFlight: 2) { dst, maxFrames in
                    fillAudioBufferLocked(map: map, dst: dst, maxFrames: maxFrames)
                }
            }
            publishTelemetryLocked()

        case .waitingForGuest, .idlePaused:
            evaluateIdleWakeTransition(map: map, writeFrame: writeFrame, targetLead: targetLead)
            publishTelemetryLocked()

        case .mutedDrain:
            state = .idlePaused
            idleEnteredNs = clockNowNs()
            evaluateIdleWakeTransition(map: map, writeFrame: writeFrame, targetLead: targetLead)
            publishTelemetryLocked()

        case .detached, .vmPaused:
            break
        }
    }

    private func evaluateIdleWakeTransition(map: VaudMapping, writeFrame: UInt64, targetLead: Int) {
        if state != .idlePaused {
            state = .idlePaused
            idleEnteredNs = clockNowNs()
            scheduleDisposeTimerIfNeeded()
        }

        var unread = writeFrame &- localReadFrame
        if unread > UInt64(VaudABI.ringFrames) {
            let keepFrames = UInt64(min(VaudABI.ringFrames / 2, max(Self.startPrefillFrames, targetLead)))
            localReadFrame = writeFrame &- keepFrames
            map.setHostReadFrame(localReadFrame)
            overruns &+= 1
            map.setHostOverruns(UInt32(truncatingIfNeeded: overruns))
            unread = keepFrames
        }

        let lastNonzero = map.guestLastNonzeroFrame()

        if unread > 0 && lastNonzero <= localReadFrame {
            // Unread frames are guaranteed zero: skip immediately without starting AudioQueue.
            localReadFrame = writeFrame
            map.setHostReadFrame(localReadFrame)
            zeroSkips &+= 1
            shortBurstFirstSeenNs = nil
            enterSleepDekkerCheck(map: map, targetLead: targetLead)
            return
        }

        if unread > 0 && lastNonzero > localReadFrame {
            let nowNs = clockNowNs()
            if shortBurstFirstSeenNs == nil {
                shortBurstFirstSeenNs = nowNs
            }
            let ageNs = nowNs &- (shortBurstFirstSeenNs ?? nowNs)
            let readyByPrefill = unread >= UInt64(Self.startPrefillFrames)
            let readyByAge = ageNs >= Self.shortBurstAgeThresholdNs

            if readyByPrefill || readyByAge {
                shortBurstFirstSeenNs = nil
                startPlaybackFromIdle(map: map)
                return
            }

            // Wait briefly for the remaining prefill frames; keep an active short check timer.
            syncHostHeaderFlagsAndVolume(in: map, playing: false, sleeping: false)
            scheduleIdleCheckTimerIfNeeded(forceFastPoll: true)
            return
        }

        // unread == 0: arm Dekker HOST_SLEEPING and re-check write_frame / last_nonzero_frame.
        shortBurstFirstSeenNs = nil
        enterSleepDekkerCheck(map: map, targetLead: targetLead)
    }

    private func enterSleepDekkerCheck(map: VaudMapping, targetLead: Int) {
        syncHostHeaderFlagsAndVolume(in: map, playing: false, sleeping: true)
        violet_atomic_fence_seq_cst()

        let recheckWrite = map.guestWriteFrame()
        let recheckNonzero = map.guestLastNonzeroFrame()
        lastObservedWriteFrame = recheckWrite

        if recheckWrite > localReadFrame {
            if recheckNonzero <= localReadFrame {
                // Concurrent zeros arrived; skip while staying idlePaused.
                localReadFrame = recheckWrite
                map.setHostReadFrame(localReadFrame)
                zeroSkips &+= 1
            } else {
                let unread = recheckWrite &- localReadFrame
                if unread > UInt64(VaudABI.ringFrames) {
                    let keepFrames = UInt64(min(VaudABI.ringFrames / 2, max(Self.startPrefillFrames, targetLead)))
                    localReadFrame = recheckWrite &- keepFrames
                    map.setHostReadFrame(localReadFrame)
                    overruns &+= 1
                    map.setHostOverruns(UInt32(truncatingIfNeeded: overruns))
                }
                shortBurstFirstSeenNs = shortBurstFirstSeenNs ?? clockNowNs()
                if unread >= UInt64(Self.startPrefillFrames) {
                    shortBurstFirstSeenNs = nil
                    startPlaybackFromIdle(map: map)
                    return
                }
                syncHostHeaderFlagsAndVolume(in: map, playing: false, sleeping: false)
                scheduleIdleCheckTimerIfNeeded(forceFastPoll: true)
                return
            }
        }

        scheduleIdleCheckTimerIfNeeded()
        scheduleDisposeTimerIfNeeded()
    }

    /// On unmute, drops what piled up while muted so it does not stay as latency: for about
    /// 80 ms after a mute nothing reads the ring, and the muted drain never catches up.
    private func skipMutedBacklogLocked(map: VaudMapping) {
        let lead = UInt64(map.guestTargetLeadFrames() == 0 ? UInt32(VaudABI.defaultTargetLeadFrames) : map.guestTargetLeadFrames())
        let writeFrame = map.guestWriteFrame()
        guard writeFrame > localReadFrame &+ 2 * lead else { return }
        localReadFrame = writeFrame &- lead
        map.setHostReadFrame(localReadFrame)
    }

    private func startPlaybackFromIdle(map: VaudMapping) {
        cancelDisposeTimerLocked()
        cancelIdleCheckTimerLocked()
        cancelMuteDrainTimerLocked()

        state = .playing
        consecutiveZeroFramesPlaying = 0
        inUnderrunEpisode = false
        pendingMuteAfterFade = false

        // Click-free 128-frame linear fade-in from silence.
        currentGain = 0.0
        startGainRampLocked(target: volume, frames: Self.fadeFrames)
        lastOutputLeft = 0
        lastOutputRight = 0
        underrunDecayRemaining = 0

        syncHostHeaderFlagsAndVolume(in: map, playing: true, sleeping: false)
        sink.setHardwareVolume(1.0)

        let started = sink.start { dst, maxFrames in
            fillAudioBufferLocked(map: map, dst: dst, maxFrames: maxFrames)
        }
        if started {
            audioQueueStarts &+= 1
        } else {
            // Failed to start CoreAudio device (e.g. no output hardware): stay idle safely.
            state = .idlePaused
            idleEnteredNs = clockNowNs()
            syncHostHeaderFlagsAndVolume(in: map, playing: false, sleeping: true)
            scheduleIdleCheckTimerIfNeeded()
            scheduleDisposeTimerIfNeeded()
        }
    }

    // MARK: - Audio Buffer Callback & DSP Pipeline (runs on `workQueue`)

    private func handleSinkNeedBuffers() {
        guard let map = mapping, !vmPaused, state == .playing else { return }

        if pendingMuteAfterFade {
            if currentGain > 0.0001 {
                _ = sink.enqueueAvailableBuffers(minInFlight: 2) { dst, maxFrames in
                    fillAudioBufferLocked(map: map, dst: dst, maxFrames: maxFrames)
                }
            }
            // One wake can return several buffers, so wait for the queue to run empty
            // instead of counting wakes.
            if currentGain <= 0.0001 && sink.inFlightBufferCount == 0 {
                pendingMuteAfterFade = false
                transitionIntoMutedDrainLocked()
            }
            publishTelemetryLocked()
            return
        }

        _ = sink.enqueueAvailableBuffers(minInFlight: 2) { dst, maxFrames in
            fillAudioBufferLocked(map: map, dst: dst, maxFrames: maxFrames)
        }

        // Check 250 ms continuous drained silence auto-pause.
        if consecutiveZeroFramesPlaying >= Self.silenceAutoPauseFrames {
            pauseFromSustainedSilence(map: map)
        }

        publishTelemetryLocked()
    }

    /// Reads PCM frames from VAUD ring into `dst` (up to `maxFrames`) and applies
    /// fade-in/out/slew gain and mid-stream underrun decay.
    ///
    /// Returns the number of frames written into `dst`. Returns `0` ONLY when `unread == 0`
    /// AND the caller (`enqueueAvailableBuffers`) may hold extra free buffers back while
    /// keeping `minInFlight` queued, UNLESS we are completing a fade-out / underrun decay.
    private func fillAudioBufferLocked(
        map: VaudMapping,
        dst: UnsafeMutablePointer<Int16>,
        maxFrames: Int
    ) -> Int {
        guard maxFrames > 0 else { return 0 }

        var writeFrame = map.guestWriteFrame()
        lastObservedWriteFrame = writeFrame
        if writeFrame < localReadFrame {
            localReadFrame = writeFrame
            map.setHostReadFrame(localReadFrame)
        }

        var unread = writeFrame &- localReadFrame
        if unread > UInt64(VaudABI.ringFrames) {
            let keepFrames = UInt64(min(VaudABI.ringFrames / 2, max(Self.startPrefillFrames, VaudABI.defaultTargetLeadFrames)))
            localReadFrame = writeFrame &- keepFrames
            map.setHostReadFrame(localReadFrame)
            overruns &+= 1
            map.setHostOverruns(UInt32(truncatingIfNeeded: overruns))
            unread = keepFrames
        }

        // If pending mute fade-out needs to complete and no guest frames remain, still emit
        // faded-out samples or decayed last samples so the buffer isn't truncated with a pop.
        let mustEmitSilenceTail = (underrunDecayRemaining > 0)
            || (pendingMuteAfterFade && currentGain > 0.0001)
            || (sink.inFlightBufferCount < 2)

        if unread == 0 && !mustEmitSilenceTail {
            return 0
        }

        let framesToRead = min(maxFrames, Int(min(unread, UInt64(maxFrames))))
        let ringSamples = map.ringSamplesPtr()
        let guestFlags = map.guestFlags()
        let guestStreamActive = (guestFlags & VaudABI.guestFlagStreamActive) != 0
        let guestSilent = (guestFlags & VaudABI.guestFlagSilent) != 0

        if framesToRead > 0 {
            inUnderrunEpisode = false
            underrunDecayRemaining = 0

            var sumSquares: Double = 0.0
            var maxAbsSample: Int32 = 0
            var producedIdx = 0
            var allWrittenFramesWereZero = true
            var trailingZeros = 0

            while producedIdx < framesToRead {
                let frameCursor = localReadFrame &+ UInt64(producedIdx)
                let ringIdx = Int(frameCursor & VaudABI.ringMask)
                let srcOffset = ringIdx * 2
                let rawL = ringSamples[srcOffset]
                let rawR = ringSamples[srcOffset + 1]

                if rawL != 0 || rawR != 0 {
                    allWrittenFramesWereZero = false
                }

                let g = stepGainScalar()
                let outL = clampInt16(Int32((Float(rawL) * g).rounded()))
                let outR = clampInt16(Int32((Float(rawR) * g).rounded()))

                dst[producedIdx * 2] = outL
                dst[producedIdx * 2 + 1] = outR
                lastOutputLeft = outL
                lastOutputRight = outR

                if outL == 0 && outR == 0 {
                    trailingZeros += 1
                } else {
                    trailingZeros = 0
                }

                let absL = abs(Int32(outL))
                let absR = abs(Int32(outR))
                if absL > maxAbsSample { maxAbsSample = absL }
                if absR > maxAbsSample { maxAbsSample = absR }
                sumSquares += Double(outL) * Double(outL) + Double(outR) * Double(outR)
                producedIdx += 1
            }

            localReadFrame &+= UInt64(framesToRead)
            map.setHostReadFrame(localReadFrame)
            writeFrame = map.guestWriteFrame()
            lastObservedWriteFrame = writeFrame

            lastBufferEndedSilent = (trailingZeros >= 16)
            let unreadAfter = writeFrame >= localReadFrame ? (writeFrame &- localReadFrame) : 0
            let lastNonzero = map.guestLastNonzeroFrame()
            let ringHasNoFutureNonzero = unreadAfter == 0 || lastNonzero <= localReadFrame

            if maxAbsSample == 0 && allWrittenFramesWereZero && ringHasNoFutureNonzero {
                consecutiveZeroFramesPlaying += framesToRead
            } else {
                consecutiveZeroFramesPlaying = 0
            }

            let rmsNorm = Float(sqrt(sumSquares / Double(max(1, framesToRead * 2))) / 32_768.0)
            let peakNorm = Float(maxAbsSample) / 32_768.0
            smoothedRMS = min(1.0, max(rmsNorm, smoothedRMS * 0.6))
            smoothedPeak = min(1.0, max(peakNorm, smoothedPeak * 0.7))

            // Return exact frames read (`0 < framesToRead < maxFrames` supported cleanly
            // without fake mid-buffer underrun padding).
            return framesToRead
        }

        // framesToRead == 0 (empty ring while inFlight < minInFlight, or trailing decay/fade-out).
        var sumSquares: Double = 0.0
        var maxAbsSample: Int32 = 0
        var producedIdx = 0

        let hitUnderrun = (lastOutputLeft != 0 || lastOutputRight != 0)
        if hitUnderrun && !inUnderrunEpisode {
            inUnderrunEpisode = true
            if !pendingMuteAfterFade && guestStreamActive && !guestSilent {
                underruns &+= 1
                map.setHostUnderruns(UInt32(truncatingIfNeeded: underruns))
            }
            underrunStartLeft = lastOutputLeft
            underrunStartRight = lastOutputRight
            underrunDecayRemaining = Self.underrunDecayFrames
        } else if !pendingMuteAfterFade
                    && sink.inFlightBufferCount < 2
                    && guestStreamActive
                    && !guestSilent
                    && !inUnderrunEpisode
                    && !lastBufferEndedSilent
                    && smoothedPeak > 0.01
                    && consecutiveZeroFramesPlaying < maxFrames {
            inUnderrunEpisode = true
            underruns &+= 1
            map.setHostUnderruns(UInt32(truncatingIfNeeded: underruns))
        }
        lastBufferEndedSilent = false

        while producedIdx < maxFrames {
            var outL: Int16 = 0
            var outR: Int16 = 0
            if underrunDecayRemaining > 0 {
                let frac = Float(underrunDecayRemaining - 1) / Float(Self.underrunDecayFrames)
                outL = clampInt16(Int32((Float(underrunStartLeft) * frac).rounded()))
                outR = clampInt16(Int32((Float(underrunStartRight) * frac).rounded()))
                underrunDecayRemaining -= 1
            } else {
                _ = stepGainScalar()
            }
            dst[producedIdx * 2] = outL
            dst[producedIdx * 2 + 1] = outR
            lastOutputLeft = outL
            lastOutputRight = outR

            let absL = abs(Int32(outL))
            let absR = abs(Int32(outR))
            if absL > maxAbsSample { maxAbsSample = absL }
            if absR > maxAbsSample { maxAbsSample = absR }
            sumSquares += Double(outL) * Double(outL) + Double(outR) * Double(outR)
            producedIdx += 1
        }

        let unreadAfter = writeFrame >= localReadFrame ? (writeFrame &- localReadFrame) : 0
        let lastNonzero = map.guestLastNonzeroFrame()
        let ringHasNoFutureNonzero = unreadAfter == 0 || lastNonzero <= localReadFrame

        if maxAbsSample == 0 && ringHasNoFutureNonzero {
            consecutiveZeroFramesPlaying += maxFrames
        } else {
            consecutiveZeroFramesPlaying = 0
        }

        // Update normalized RMS / Peak telemetry.
        let rmsNorm = Float(sqrt(sumSquares / Double(max(1, maxFrames * 2))) / 32_768.0)
        let peakNorm = Float(maxAbsSample) / 32_768.0
        smoothedRMS = min(1.0, max(rmsNorm, smoothedRMS * 0.6))
        smoothedPeak = min(1.0, max(peakNorm, smoothedPeak * 0.7))

        return maxFrames
    }

    private func pauseFromSustainedSilence(map: VaudMapping) {
        if sink.isRunning {
            sink.pauseAndFlush()
            audioQueuePauses &+= 1
        }
        state = .idlePaused
        idleEnteredNs = clockNowNs()
        consecutiveZeroFramesPlaying = 0
        inUnderrunEpisode = false
        underrunDecayRemaining = 0
        lastOutputLeft = 0
        lastOutputRight = 0
        lastBufferEndedSilent = false
        smoothedRMS = 0.0
        smoothedPeak = 0.0

        // Fast-forward any trailing silent frames cleanly before Dekker sleep.
        let writeFrame = map.guestWriteFrame()
        let lastNonzero = map.guestLastNonzeroFrame()
        if writeFrame > localReadFrame && lastNonzero <= localReadFrame {
            localReadFrame = writeFrame
            map.setHostReadFrame(localReadFrame)
            zeroSkips &+= 1
        }

        enterSleepDekkerCheck(map: map, targetLead: VaudABI.defaultTargetLeadFrames)
    }

    // MARK: - Muted Drain Mode (48 kHz paced ring drain without AudioQueue)

    private func transitionIntoMutedDrainLocked() {
        cancelIdleCheckTimerLocked()
        cancelDisposeTimerLocked()
        if sink.isRunning {
            sink.pauseAndFlush()
            audioQueuePauses &+= 1
        }
        if sink.hasAllocatedQueue {
            sink.dispose()
            audioQueueDisposes &+= 1
        }
        state = .mutedDrain
        consecutiveZeroFramesPlaying = 0
        inUnderrunEpisode = false
        underrunDecayRemaining = 0
        lastOutputLeft = 0
        lastOutputRight = 0
        currentGain = 0.0
        rampTotalSamples = 0
        lastBufferEndedSilent = false
        smoothedRMS = 0.0
        smoothedPeak = 0.0
        muteDrainLastNs = clockNowNs()
        muteDrainRemainderNs = 0

        if let map = mapping {
            updateMuteDrainArming(map: map)
        }
    }

    private func updateMuteDrainArming(map: VaudMapping) {
        guard state == .mutedDrain, !vmPaused, muted else { return }
        let writeFrame = map.guestWriteFrame()
        lastObservedWriteFrame = writeFrame
        if writeFrame < localReadFrame {
            localReadFrame = writeFrame
            map.setHostReadFrame(localReadFrame)
        }
        let unread = writeFrame &- localReadFrame
        if unread > 0 {
            syncHostHeaderFlagsAndVolume(in: map, playing: false, sleeping: false)
            scheduleMuteDrainTimerIfNeeded()
            return
        }

        // Ring is empty: arm Dekker HOST_SLEEPING so idle muted CPU is zero until new audio arrives.
        cancelMuteDrainTimerLocked()
        syncHostHeaderFlagsAndVolume(in: map, playing: false, sleeping: true)
        violet_atomic_fence_seq_cst()

        let recheck = map.guestWriteFrame()
        if recheck > localReadFrame {
            syncHostHeaderFlagsAndVolume(in: map, playing: false, sleeping: false)
            muteDrainLastNs = clockNowNs()
            scheduleMuteDrainTimerIfNeeded()
        } else {
            scheduleIdleCheckTimerIfNeeded()
        }
    }

    private func runMuteDrainTick() {
        guard let map = mapping, !vmPaused, muted, state == .mutedDrain else {
            cancelMuteDrainTimerLocked()
            return
        }

        let nowNs = clockNowNs()
        let deltaNs = nowNs >= muteDrainLastNs ? (nowNs &- muteDrainLastNs) : 0
        muteDrainLastNs = nowNs

        var writeFrame = map.guestWriteFrame()
        lastObservedWriteFrame = writeFrame
        if writeFrame < localReadFrame {
            localReadFrame = writeFrame
            map.setHostReadFrame(localReadFrame)
        }

        var unread = writeFrame &- localReadFrame
        if unread > UInt64(VaudABI.ringFrames) {
            let keepFrames = UInt64(VaudABI.defaultTargetLeadFrames)
            localReadFrame = writeFrame &- keepFrames
            map.setHostReadFrame(localReadFrame)
            overruns &+= 1
            map.setHostOverruns(UInt32(truncatingIfNeeded: overruns))
            unread = keepFrames
        }

        if unread > 0 {
            let lastNonzero = map.guestLastNonzeroFrame()
            if lastNonzero <= localReadFrame {
                // Fast-skip trailing zeros cleanly.
                localReadFrame = writeFrame
                map.setHostReadFrame(localReadFrame)
                zeroSkips &+= 1
            } else {
                // Consume non-zero ring backlog at 48 kHz so guest pacing stays real-time.
                let totalNs = deltaNs &+ muteDrainRemainderNs
                let nsPerFrame: UInt64 = 1_000_000_000 / UInt64(VaudABI.sampleRate) // ~20,833 ns
                let exactFrames = (totalNs &* UInt64(VaudABI.sampleRate)) / 1_000_000_000
                muteDrainRemainderNs = totalNs &- ((exactFrames &* 1_000_000_000) / UInt64(VaudABI.sampleRate))

                // Ensure at least 1 frame advances if caller calls manually on a very small step,
                // while respecting wall-clock 48 kHz rate for live timers.
                let framesToDrain = min(unread, max(exactFrames, totalNs >= nsPerFrame ? exactFrames : 0))
                if framesToDrain > 0 {
                    localReadFrame &+= framesToDrain
                    map.setHostReadFrame(localReadFrame)
                }
            }
            writeFrame = map.guestWriteFrame()
            lastObservedWriteFrame = writeFrame
        }

        updateMuteDrainArming(map: map)
        publishTelemetryLocked()
    }

    // MARK: - Gain Ramp & Sample Helpers

    private func startGainRampLocked(target: Float, frames: Int) {
        rampStartGain = currentGain
        rampTargetGain = max(0.0, min(1.0, target))
        rampSamplesDone = 0
        rampTotalSamples = max(1, frames)
    }

    @inline(__always)
    private func stepGainScalar() -> Float {
        if rampSamplesDone < rampTotalSamples {
            rampSamplesDone += 1
            let t = Float(rampSamplesDone) / Float(rampTotalSamples)
            currentGain = rampStartGain + (rampTargetGain - rampStartGain) * t
        } else {
            currentGain = rampTargetGain
        }
        return currentGain
    }

    @inline(__always)
    private func clampInt16(_ value: Int32) -> Int16 {
        if value > Int32(Int16.max) { return Int16.max }
        if value < Int32(Int16.min) { return Int16.min }
        return Int16(value)
    }

    private func resetDSPStateLocked(keepUserControls: Bool) {
        if !keepUserControls {
            muted = false
            volume = 1.0
        }
        currentGain = 0.0
        rampStartGain = 0.0
        rampTargetGain = muted ? 0.0 : volume
        rampSamplesDone = 0
        rampTotalSamples = 0
        lastOutputLeft = 0
        lastOutputRight = 0
        underrunDecayRemaining = 0
        underrunStartLeft = 0
        underrunStartRight = 0
        smoothedRMS = 0.0
        smoothedPeak = 0.0
    }

    // MARK: - Host Header Sync & Adaptive Idle Timers

    private func syncHostHeaderFlagsAndVolume(in map: VaudMapping, playing: Bool, sleeping: Bool) {
        var flags = VaudABI.hostFlagReady
        if playing { flags |= VaudABI.hostFlagPlaying }
        if muted { flags |= VaudABI.hostFlagMuted }
        if sleeping { flags |= VaudABI.hostFlagSleeping }
        if vmPaused { flags |= VaudABI.hostFlagPaused }
        let q15 = UInt32((max(0.0, min(1.0, volume)) * 32_768.0).rounded())
        map.setHostVolumeQ15(q15)
        map.setHostFlags(flags)
    }

    private func desiredIdlePollNs(map: VaudMapping, forceFastPoll: Bool) -> (interval: UInt64, leeway: UInt64) {
        if forceFastPoll {
            return (Self.activeIdlePollNs, Self.activeIdleLeewayNs)
        }
        if map.isGuestHeaderValid() {
            let gFlags = map.guestFlags()
            let activeSnd = map.guestActiveSound()
            if (gFlags & VaudABI.guestFlagStreamActive) != 0 || activeSnd != 0 {
                return (Self.activeIdlePollNs, Self.activeIdleLeewayNs)
            }
        }
        return (Self.deepIdlePollNs, Self.deepIdleLeewayNs)
    }

    private func scheduleIdleCheckTimerIfNeeded(forceFastPoll: Bool = false) {
        guard useWallClockTimers, let map = mapping, !vmPaused, state != .playing else {
            cancelIdleCheckTimerLocked()
            return
        }
        let (intervalNs, leewayNs) = desiredIdlePollNs(map: map, forceFastPoll: forceFastPoll)
        if idleCheckTimer != nil, idleTimerIntervalNs == intervalNs {
            return
        }
        idleCheckTimer?.cancel()
        idleTimerIntervalNs = intervalNs
        let timer = DispatchSource.makeTimerSource(queue: workQueue)
        timer.schedule(
            deadline: .now() + .nanoseconds(Int(intervalNs)),
            repeating: .nanoseconds(Int(intervalNs)),
            leeway: .nanoseconds(Int(leewayNs))
        )
        timer.setEventHandler { [weak self] in
            self?.handleIdleCheckTimerFired()
        }
        timer.resume()
        idleCheckTimer = timer
    }

    private func handleIdleCheckTimerFired() {
        guard let map = mapping, !vmPaused, state != .playing else {
            cancelIdleCheckTimerLocked()
            return
        }
        timerWakeups &+= 1

        // Ultra-cheap fast path when valid & still completely quiet: one acquire load of write_frame.
        if state == .idlePaused && !muted && map.isGuestHeaderValid() && shortBurstFirstSeenNs == nil {
            let wf = map.guestWriteFrame()
            if wf == localReadFrame {
                // Re-tune cadence if guest_stream_active changed, otherwise return immediately.
                let (desired, _) = desiredIdlePollNs(map: map, forceFastPoll: false)
                if desired != idleTimerIntervalNs {
                    scheduleIdleCheckTimerIfNeeded()
                }
                return
            }
        }
        evaluateVAUDState()
    }

    private func scheduleMuteDrainTimerIfNeeded() {
        guard useWallClockTimers, !vmPaused, muted, state == .mutedDrain else {
            cancelMuteDrainTimerLocked()
            return
        }
        if muteDrainTimer != nil { return }
        let timer = DispatchSource.makeTimerSource(queue: workQueue)
        timer.schedule(
            deadline: .now() + .nanoseconds(Int(Self.muteDrainIntervalNs)),
            repeating: .nanoseconds(Int(Self.muteDrainIntervalNs)),
            leeway: .nanoseconds(Int(Self.muteDrainLeewayNs))
        )
        timer.setEventHandler { [weak self] in
            self?.runMuteDrainTick()
        }
        timer.resume()
        muteDrainTimer = timer
    }

    private func scheduleDisposeTimerIfNeeded() {
        guard useWallClockTimers, sink.hasAllocatedQueue, !sink.isRunning, !vmPaused, state == .idlePaused else {
            return
        }
        if disposeTimer != nil { return }
        let timer = DispatchSource.makeTimerSource(queue: workQueue)
        timer.schedule(deadline: .now() + Self.disposeAfterIdleSeconds, leeway: .milliseconds(250))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.disposeTimer = nil
            if self.state == .idlePaused && !self.sink.isRunning && self.sink.hasAllocatedQueue {
                self.sink.dispose()
                self.audioQueueDisposes &+= 1
                self.publishTelemetryLocked()
            }
        }
        timer.resume()
        disposeTimer = timer
    }

    private func cancelIdleCheckTimerLocked() {
        idleCheckTimer?.cancel()
        idleCheckTimer = nil
        idleTimerIntervalNs = 0
    }

    private func cancelMuteDrainTimerLocked() {
        muteDrainTimer?.cancel()
        muteDrainTimer = nil
    }

    private func cancelDisposeTimerLocked() {
        disposeTimer?.cancel()
        disposeTimer = nil
    }

    private func cancelAllTimersLocked() {
        cancelIdleCheckTimerLocked()
        cancelMuteDrainTimerLocked()
        cancelDisposeTimerLocked()
    }

    // MARK: - Telemetry Snapshot Publication

    private func publishTelemetryLocked() {
        let snap: EmulatorAudioTelemetry
        if let map = mapping {
            let guestValid = map.isGuestHeaderValid()
            let gSid = guestValid ? map.guestSessionID() : 0
            let wFrame = guestValid ? map.guestWriteFrame() : 0
            let lastNZ = guestValid ? map.guestLastNonzeroFrame() : 0
            let unread = wFrame >= localReadFrame ? (wFrame &- localReadFrame) : 0
            let hFlags = map.hostFlags()
            let gFlags = guestValid ? map.guestFlags() : 0
            let tLead = guestValid ? map.guestTargetLeadFrames() : UInt32(VaudABI.defaultTargetLeadFrames)

            snap = EmulatorAudioTelemetry(
                attached: true,
                state: state,
                guestSessionValid: guestValid,
                hostSessionID: hostSessionID,
                guestSessionID: gSid,
                ackedGuestSessionID: ackedGuestSessionID,
                readFrame: localReadFrame,
                writeFrame: wFrame,
                lastNonzeroFrame: lastNZ,
                unreadFrames: unread,
                sampleRate: guestValid ? map.guestSampleRate() : VaudABI.sampleRate,
                channels: guestValid ? map.guestChannels() : VaudABI.channels,
                ringFrames: guestValid ? map.guestRingFrames() : UInt32(VaudABI.ringFrames),
                targetLeadFrames: tLead == 0 ? UInt32(VaudABI.defaultTargetLeadFrames) : tLead,
                hostFlags: hFlags,
                guestFlags: gFlags,
                hostVolume: volume,
                hostVolumeQ15: UInt32((max(0.0, min(1.0, volume)) * 32_768.0).rounded()),
                muted: muted,
                playing: state == .playing,
                sleeping: (hFlags & VaudABI.hostFlagSleeping) != 0,
                guestOutputOn: (gFlags & VaudABI.guestFlagOutputOn) != 0,
                guestStreamActive: (gFlags & VaudABI.guestFlagStreamActive) != 0,
                guestVolume: guestValid ? map.guestVolume() : 0,
                activeSound: guestValid ? map.guestActiveSound() : 0,
                guestSerial: guestValid ? map.guestSerial() : 0,
                underruns: underruns,
                overruns: overruns,
                doorbellWakeups: doorbellWakeups,
                timerWakeups: timerWakeups,
                audioQueueStarts: audioQueueStarts,
                audioQueuePauses: audioQueuePauses,
                audioQueueDisposes: audioQueueDisposes,
                zeroSkips: zeroSkips,
                sinkQueueAlive: sink.hasAllocatedQueue,
                rmsLevel: smoothedRMS,
                peakLevel: smoothedPeak
            )
        } else {
            let q15 = UInt32((max(0.0, min(1.0, volume)) * 32_768.0).rounded())
            snap = EmulatorAudioTelemetry(
                attached: false,
                state: .detached,
                guestSessionValid: false,
                hostSessionID: 0,
                guestSessionID: 0,
                ackedGuestSessionID: 0,
                readFrame: 0,
                writeFrame: 0,
                lastNonzeroFrame: 0,
                unreadFrames: 0,
                sampleRate: VaudABI.sampleRate,
                channels: VaudABI.channels,
                ringFrames: UInt32(VaudABI.ringFrames),
                targetLeadFrames: UInt32(VaudABI.defaultTargetLeadFrames),
                hostFlags: 0,
                guestFlags: 0,
                hostVolume: volume,
                hostVolumeQ15: q15,
                muted: muted,
                playing: false,
                sleeping: false,
                guestOutputOn: false,
                guestStreamActive: false,
                guestVolume: 0,
                activeSound: 0,
                guestSerial: 0,
                underruns: underruns,
                overruns: overruns,
                doorbellWakeups: doorbellWakeups,
                timerWakeups: timerWakeups,
                audioQueueStarts: audioQueueStarts,
                audioQueuePauses: audioQueuePauses,
                audioQueueDisposes: audioQueueDisposes,
                zeroSkips: zeroSkips,
                sinkQueueAlive: sink.hasAllocatedQueue,
                rmsLevel: 0.0,
                peakLevel: 0.0
            )
        }

        os_unfair_lock_lock(&telemetryLock)
        cachedTelemetry = snap
        os_unfair_lock_unlock(&telemetryLock)

        onTelemetryChanged?(snap)
    }
}
