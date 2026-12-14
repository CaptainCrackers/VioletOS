// Event-driven guest→host frame-commit doorbell and frame pump state machine
// (docs/design/doorbell-frame-signaling.md).
//
// Channel: stock QEMU virt 2nd PL011 UART (0x09040000) → AF_UNIX socket listened on by the app.
// Protocol: level-triggered seq compare in shared guest.ram dirty tail with Dekker suppression:
//   guest:  pixels + rows → Release → store seq → SeqCst → if seen == oldSeq: dmb oshst → ring
//   host:   drain → Acquire(seq) → present → store seen = seq → SeqCst → recheck seq
// Fallback: if doorbell socket is absent/EOF or guest has not published BEL1 in tail[5],
//           runs adaptive polling (33 ms active → 66 ms idle cap, 0.5 s full refresh).
import CoreGraphics
import Darwin
import Dispatch
import Foundation

// MARK: - Low-level fd helpers

@inline(__always)
private func setCloseOnExecAndNonBlock(_ fd: Int32) -> Bool {
    let fdFlags = fcntl(fd, F_GETFD)
    if fdFlags < 0 || fcntl(fd, F_SETFD, fdFlags | FD_CLOEXEC) < 0 {
        return false
    }
    let flFlags = fcntl(fd, F_GETFL)
    if flFlags < 0 || fcntl(fd, F_SETFL, flFlags | O_NONBLOCK) < 0 {
        return false
    }
    return true
}

// MARK: - DoorbellSocketListener (M4: RAII fd ownership + FD_CLOEXEC)

/// Owns a listening AF_UNIX stream socket created before `Process.run()` on `lifecycleQueue`.
/// If launch is cancelled or throws before handoff to `FrameDoorbellSession`, `deinit` closes
/// the fd and unlinks the socket path so no fd or path can ever leak.
final class DoorbellSocketListener {
    let socketURL: URL
    private let lock = NSLock()
    private var listenFD: Int32
    private let socketDevice: dev_t
    private let socketInode: ino_t

    init(socketURL: URL) throws {
        self.socketURL = socketURL
        let pathBytes = Array(socketURL.path.utf8)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard !pathBytes.isEmpty, pathBytes.count < maxPathLen else {
            throw POSIXError(.ENAMETOOLONG)
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard setCloseOnExecAndNonBlock(fd) else {
            let err = errno
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }

        // Remove any stale file at this path before binding.
        Darwin.unlink(socketURL.path)

        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: UInt8.self, capacity: maxPathLen) { buf in
                for i in 0..<pathBytes.count {
                    buf[i] = pathBytes[i]
                }
                buf[pathBytes.count] = 0
            }
        }

        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, addrLen)
            }
        }
        guard bindRes == 0 else {
            let err = errno
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }

        _ = Darwin.chmod(socketURL.path, 0o600)

        guard Darwin.listen(fd, 4) == 0 else {
            let err = errno
            Darwin.close(fd)
            Darwin.unlink(socketURL.path)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }

        var fileInfo = stat()
        guard Darwin.lstat(socketURL.path, &fileInfo) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }
        self.socketDevice = fileInfo.st_dev
        self.socketInode = fileInfo.st_ino
        self.listenFD = fd
    }

    /// Transfers ownership of the listen fd to `FrameDoorbellSession` (which closes it in its
    /// `DispatchSourceRead` cancel handler). Returns `nil` if already handed off or closed.
    func handOff() -> Int32? {
        lock.lock()
        defer { lock.unlock() }
        guard listenFD >= 0 else { return nil }
        let fd = listenFD
        listenFD = -1
        return fd
    }

    /// Explicitly closes and unlinks if not yet handed off.
    func closeIfOwned() {
        lock.lock()
        let fd = listenFD
        listenFD = -1
        lock.unlock()
        if fd >= 0 {
            Darwin.close(fd)
            unlinkIfOwned()
        }
    }

    /// A replacement listener may already have bound the same pathname.
    func unlinkIfOwned() {
        var fileInfo = stat()
        guard Darwin.lstat(socketURL.path, &fileInfo) == 0,
              fileInfo.st_dev == socketDevice, fileInfo.st_ino == socketInode else { return }
        Darwin.unlink(socketURL.path)
    }

    deinit {
        closeIfOwned()
    }
}

// MARK: - FrameDoorbellSession (runs strictly on target queue)

/// Manages the AF_UNIX accept + peer read `DispatchSourceRead`s on `frameQueue`.
/// - Records `expectedPeerPID` BEFORE resuming the accept source (M5).
/// - Sets `FD_CLOEXEC` and `O_NONBLOCK` on every accepted fd (M4).
/// - Closes every fd exclusively inside its `DispatchSource` cancel handler (M4).
/// - Supports QEMU reconnect after transient EOF (M5) and peer suspension for flood rate-limiting (S1).
final class FrameDoorbellSession {
    private let queue: DispatchQueue
    private var listenSource: DispatchSourceRead?
    private var peerSource: DispatchSourceRead?
    private var peerSuspended = false
    private var expectedPeerPID: pid_t?
    private var socketListener: DoorbellSocketListener?

    var onConnected: (() -> Void)?
    var onDisconnected: (() -> Void)?
    var onDoorbell: (() -> Void)?
    var onAudioWakeCheck: (() -> Void)?

    init(queue: DispatchQueue) {
        self.queue = queue
    }

    /// Starts accepting on `listener` for `expectedPeerPID` (pass `nil` in tests to skip PID check).
    /// Must be called on `queue`.
    func start(listener: DoorbellSocketListener, expectedPeerPID: pid_t?) {
        stop()
        guard let listenFD = listener.handOff() else { return }
        // M5: record pid before resuming the accept source so early connects never race.
        self.expectedPeerPID = expectedPeerPID
        self.socketListener = listener

        let src = DispatchSource.makeReadSource(fileDescriptor: listenFD, queue: queue)
        src.setEventHandler { [weak self] in
            self?.handleAccept(listenFD: listenFD)
        }
        src.setCancelHandler {
            Darwin.close(listenFD)
        }
        self.listenSource = src
        src.resume()
    }

    /// Suspends the peer read source for S1 flood rate-limiting. Must be called on `queue`.
    func suspendPeer() {
        guard let peer = peerSource, !peerSuspended else { return }
        peerSuspended = true
        peer.suspend()
    }

    /// Resumes the peer read source after S1 rate-limit backoff. Must be called on `queue`.
    func resumePeer() {
        guard let peer = peerSource, peerSuspended else { return }
        peerSuspended = false
        peer.resume()
    }

    /// Stops peer and listen sources; fds are closed in their cancel handlers. Must be called on `queue`.
    func stop() {
        cancelPeer(notify: false)
        if let listen = listenSource {
            listenSource = nil
            listen.cancel()
        }
        socketListener?.unlinkIfOwned()
        socketListener = nil
        expectedPeerPID = nil
    }

    private func handleAccept(listenFD: Int32) {
        while true {
            let clientFD = Darwin.accept(listenFD, nil, nil)
            if clientFD < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK { break }
                if errno == EINTR { continue }
                break
            }
            guard setCloseOnExecAndNonBlock(clientFD) else {
                Darwin.close(clientFD)
                continue
            }
            if let wantPID = expectedPeerPID {
                var peerPID: pid_t = -1
                var len = socklen_t(MemoryLayout<pid_t>.size)
                let rc = getsockopt(clientFD, SOL_LOCAL, LOCAL_PEERPID, &peerPID, &len)
                if rc != 0 || peerPID != wantPID {
                    Darwin.close(clientFD)
                    continue
                }
            }
            // Replace any existing peer (e.g. QEMU reconnected) and keep listenSource alive.
            cancelPeer(notify: false)
            let pSrc = DispatchSource.makeReadSource(fileDescriptor: clientFD, queue: queue)
            pSrc.setEventHandler { [weak self] in
                self?.handlePeerReadable(clientFD: clientFD)
            }
            pSrc.setCancelHandler {
                Darwin.close(clientFD)
            }
            self.peerSource = pSrc
            self.peerSuspended = false
            pSrc.resume()
            onConnected?()
        }
    }

    private func handlePeerReadable(clientFD: Int32) {
        var buf = [UInt8](repeating: 0, count: 4096)
        var gotBytes = false
        var eof = false
        while true {
            let n = Darwin.read(clientFD, &buf, buf.count)
            if n > 0 {
                gotBytes = true
                continue
            }
            if n == 0 {
                eof = true
                break
            }
            let err = errno
            if err == EAGAIN || err == EWOULDBLOCK {
                break
            }
            if err == EINTR {
                continue
            }
            eof = true
            break
        }
        if gotBytes {
            onDoorbell?()
            onAudioWakeCheck?()
        }
        if eof {
            cancelPeer(notify: true)
        }
    }

    private func cancelPeer(notify: Bool) {
        guard let peer = peerSource else { return }
        peerSource = nil
        if peerSuspended {
            peerSuspended = false
            peer.resume()
        }
        peer.cancel()
        if notify {
            onDisconnected?()
        }
    }
}

// MARK: - FramePumpCore (frameQueue state machine)

/// Pure event-driven + adaptive-fallback frame pump state machine.
/// All methods MUST be called on `queue`.
final class FramePumpCore {
    enum Mode: Equatable {
        case poll
        case bell
    }

    enum WakeReason {
        case pollTimer
        case doorbell
        case pacingTimer
        case kick
    }

    static let dirtyMagic: UInt32 = 0x5452_4944 // "DIRT"
    static let bellMagic: UInt32 = 0x314C_4542  // "BEL1"
    static let pollActiveIntervalNs: UInt64 = 33_000_000
    static let pollIdleCapNs: UInt64 = 66_000_000      // S2: cap fallback backoff at 66 ms
    static let pollActiveWindowNs: UInt64 = 2_000_000_000
    static let pollFullRefreshNs: UInt64 = 500_000_000 // 0.5 s forced refresh in poll mode only
    static let defaultRefreshIntervalNs: UInt64 = 16_666_667 // 60 Hz fallback

    private let queue: DispatchQueue
    private let nowNs: () -> UInt64
    private let resolveDirtyPointer: (() -> UnsafeMutablePointer<UInt32>?)?
    private let hasVisiblePixels: () -> Bool
    private let presentFrame: (UInt32) -> Void
    private let suspendDoorbell: () -> Void
    private let resumeDoorbell: () -> Void
    private let onTraceWake: ((UInt32) -> Void)?
    private let onTraceDetect: ((UInt32) -> Void)?
    private let onTraceFloodDrop: ((UInt32) -> Void)?

    private(set) var mode: Mode = .poll
    private(set) var lastPresentedSeq: UInt32? = nil // S5: Optional, never .max sentinel
    private(set) var hasRendered: Bool = false
    private(set) var isVisible: Bool = true
    private(set) var bellConnected: Bool = false
    private(set) var isPollTimerActive: Bool = false
    private(set) var isPacingTimerActive: Bool = false

    private var dirtyPtr: UnsafeMutablePointer<UInt32>?
    private var minRefreshIntervalNs: UInt64 = defaultRefreshIntervalNs
    private var nextPresentSlotNs: UInt64 = 0
    private var lastSeqChangeNs: UInt64 = 0
    private var lastTouchNs: UInt64 = 0
    private var lastFullRefreshNs: UInt64 = 0
    private var floodWindowStartNs: UInt64 = 0
    private var floodNoSeqCount: Int = 0
    private var doorbellSuspendedForFlood: Bool = false
    private var currentPollIntervalNs: UInt64 = 0

    private var pollTimer: DispatchSourceTimer?
    private var pacingTimer: DispatchSourceTimer?
    private var stopped: Bool = false

    init(
        queue: DispatchQueue,
        nowNs: @escaping () -> UInt64 = { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) },
        resolveDirtyPointer: (() -> UnsafeMutablePointer<UInt32>?)? = nil,
        hasVisiblePixels: @escaping () -> Bool,
        presentFrame: @escaping (UInt32) -> Void,
        suspendDoorbell: @escaping () -> Void = {},
        resumeDoorbell: @escaping () -> Void = {},
        onTraceWake: ((UInt32) -> Void)? = nil,
        onTraceDetect: ((UInt32) -> Void)? = nil,
        onTraceFloodDrop: ((UInt32) -> Void)? = nil
    ) {
        self.queue = queue
        self.nowNs = nowNs
        self.resolveDirtyPointer = resolveDirtyPointer
        self.hasVisiblePixels = hasVisiblePixels
        self.presentFrame = presentFrame
        self.suspendDoorbell = suspendDoorbell
        self.resumeDoorbell = resumeDoorbell
        self.onTraceWake = onTraceWake
        self.onTraceDetect = onTraceDetect
        self.onTraceFloodDrop = onTraceFloodDrop
    }

    func setDirtyPointer(_ ptr: UnsafeMutablePointer<UInt32>?) {
        dirtyPtr = ptr
    }

    func start() {
        stopped = false
        mode = .poll
        lastPresentedSeq = nil
        hasRendered = false
        nextPresentSlotNs = 0
        lastFullRefreshNs = 0
        lastSeqChangeNs = nowNs()
        lastTouchNs = lastSeqChangeNs
        floodNoSeqCount = 0
        doorbellSuspendedForFlood = false
        schedulePollTimer(intervalNs: Self.pollActiveIntervalNs)
    }

    func stop() {
        stopped = true
        cancelPollTimer()
        cancelPacingTimer()
        if doorbellSuspendedForFlood {
            doorbellSuspendedForFlood = false
            resumeDoorbell()
        }
        dirtyPtr = nil
        bellConnected = false
    }

    func setMinRefreshInterval(_ seconds: Double) {
        guard seconds.isFinite, seconds > 0 else {
            minRefreshIntervalNs = Self.defaultRefreshIntervalNs
            return
        }
        let clamped = min(max(seconds, 1.0 / 240.0), 1.0 / 30.0)
        minRefreshIntervalNs = UInt64(clamped * 1_000_000_000.0)
    }

    func setVisible(_ visible: Bool) {
        let wasVisible = isVisible
        isVisible = visible
        if !wasVisible && visible && !stopped {
            // M1 + M3: on unhide, run full onWake kick so any suppressed commits present immediately.
            onWake(reason: .kick)
        }
    }

    func noteTouch() {
        lastTouchNs = nowNs()
        if mode == .poll && !stopped && currentPollIntervalNs > Self.pollActiveIntervalNs {
            schedulePollTimer(intervalNs: Self.pollActiveIntervalNs)
        }
    }

    func setBellConnected(_ connected: Bool) {
        guard !stopped else { return }
        bellConnected = connected
        if connected {
            // M1: kick on connect/reconnect to transition into bell mode (if BEL1 is set) and drain.
            onWake(reason: .kick)
        } else if mode == .bell {
            // EOF mid-session: revert to adaptive poll immediately and re-sample seq.
            enterPollMode()
            onWake(reason: .kick)
        }
    }

    /// Main frame-pump wake entrypoint (doorbell, pacing timer, poll timer, or kick).
    func onWake(reason: WakeReason) {
        guard !stopped else { return }
        if reason == .pacingTimer {
            cancelPacingTimer()
            if doorbellSuspendedForFlood {
                doorbellSuspendedForFlood = false
                floodNoSeqCount = 0
                resumeDoorbell()
            }
        }
        if dirtyPtr == nil, let resolver = resolveDirtyPointer {
            dirtyPtr = resolver()
        }
        guard let dirty = dirtyPtr else { return }

        let hasDirtyMagic = violet_atomic_load_acquire_u32(dirty) == Self.dirtyMagic
        let bellCapable = hasDirtyMagic && violet_atomic_load_acquire_u32(dirty.advanced(by: 5)) == Self.bellMagic

        if mode == .poll && bellConnected && bellCapable {
            // M1: enter bell mode and immediately fall through to run the full Dekker loop.
            enterBellMode()
        } else if mode == .bell && (!bellConnected || !bellCapable) {
            enterPollMode()
        }

        // M3: hidden gating applies ONLY after the first frame has rendered so `.starting` → `.running` never stalls.
        if hasRendered && !isVisible {
            // In bell mode we deliberately do NOT ack `seen`, so the guest stops ringing after ≤1 byte.
            return
        }

        if mode == .bell {
            runBellLoop(dirty: dirty, reason: reason)
        } else {
            runPollStep(dirty: dirty, hasDirtyMagic: hasDirtyMagic)
        }
    }

    private func enterBellMode() {
        mode = .bell
        cancelPollTimer()
        floodNoSeqCount = 0
    }

    private func enterPollMode() {
        mode = .poll
        cancelPacingTimer()
        if doorbellSuspendedForFlood {
            doorbellSuspendedForFlood = false
            resumeDoorbell()
        }
        schedulePollTimer(intervalNs: Self.pollActiveIntervalNs)
    }

    private func runBellLoop(dirty: UnsafeMutablePointer<UInt32>, reason: WakeReason) {
        var didTraceWake = false
        var presentedAny = false
        while !stopped {
            let seq = violet_atomic_load_acquire_u32(dirty.advanced(by: 3))
            if !didTraceWake {
                onTraceWake?(seq)
                didTraceWake = true
            }
            if seq == lastPresentedSeq {
                if !presentedAny && reason == .doorbell {
                    // S1: rate-limit hostile/buggy byte floods without seq advancing.
                    let now = nowNs()
                    if now &- floodWindowStartNs >= minRefreshIntervalNs {
                        floodWindowStartNs = now
                        floodNoSeqCount = 1
                    } else {
                        floodNoSeqCount += 1
                    }
                    if floodNoSeqCount > 2 && !doorbellSuspendedForFlood {
                        doorbellSuspendedForFlood = true
                        suspendDoorbell()
                        onTraceFloodDrop?(seq)
                        armPacingTimer(deadlineNs: now + minRefreshIntervalNs, now: now)
                    }
                }
                break
            }

            let now = nowNs()
            if now < nextPresentSlotNs {
                // Frame arrived faster than display refresh: arm one-shot pacer and leave unacked
                // so the guest stays silent until this slot fires.
                armPacingTimer(deadlineNs: nextPresentSlotNs, now: now)
                return
            }

            floodNoSeqCount = 0
            onTraceDetect?(seq)
            presentFrame(seq)
            lastPresentedSeq = seq
            hasRendered = true
            presentedAny = true
            let after = nowNs()
            nextPresentSlotNs = after + minRefreshIntervalNs

            // Host half of Dekker handshake: ack `seen = seq`, then full SeqCst fence,
            // then loop to re-load `seq` in case the guest bumped while we presented.
            violet_atomic_store_release_u32(dirty.advanced(by: 4), seq)
            violet_atomic_fence_seq_cst()
        }
    }

    private func runPollStep(dirty: UnsafeMutablePointer<UInt32>, hasDirtyMagic: Bool) {
        if !hasRendered && !hasDirtyMagic && !hasVisiblePixels() {
            return
        }
        let seq = hasDirtyMagic ? violet_atomic_load_acquire_u32(dirty.advanced(by: 3)) : 0
        onTraceWake?(seq)
        let now = nowNs()
        let seqChanged = (seq != lastPresentedSeq)
        let fullRefreshDue = !hasRendered || (now &- lastFullRefreshNs) > Self.pollFullRefreshNs
        if seqChanged || fullRefreshDue {
            if seqChanged {
                onTraceDetect?(seq)
                lastSeqChangeNs = now
            }
            presentFrame(seq)
            lastPresentedSeq = seq
            hasRendered = true
            lastFullRefreshNs = now
            if hasDirtyMagic {
                // M1: ack `seen` in poll mode too so transitioning to bell mode never leaves guest suppressed.
                violet_atomic_store_release_u32(dirty.advanced(by: 4), seq)
                violet_atomic_fence_seq_cst()
            }
        }
        // S2: adaptive poll (33 ms while active or within 2 s of seq/touch, else 66 ms cap).
        let lastActivity = max(lastSeqChangeNs, lastTouchNs)
        let wantInterval = (now &- lastActivity) < Self.pollActiveWindowNs
            ? Self.pollActiveIntervalNs
            : Self.pollIdleCapNs
        if wantInterval != currentPollIntervalNs {
            schedulePollTimer(intervalNs: wantInterval)
        }
    }

    private func schedulePollTimer(intervalNs: UInt64) {
        cancelPollTimer()
        currentPollIntervalNs = intervalNs
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let ms = Int(max(1, intervalNs / 1_000_000))
        timer.schedule(deadline: .now() + .milliseconds(ms), repeating: .milliseconds(ms), leeway: .milliseconds(4))
        timer.setEventHandler { [weak self] in
            self?.onWake(reason: .pollTimer)
        }
        pollTimer = timer
        isPollTimerActive = true
        timer.resume()
    }

    private func cancelPollTimer() {
        if let t = pollTimer {
            pollTimer = nil
            t.cancel()
        }
        isPollTimerActive = false
        currentPollIntervalNs = 0
    }

    private func armPacingTimer(deadlineNs: UInt64, now: UInt64) {
        guard pacingTimer == nil else { return }
        let delayNs = deadlineNs > now ? (deadlineNs - now) : 0
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .nanoseconds(Int(min(delayNs, UInt64(Int.max)))), repeating: .never, leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            self?.onWake(reason: .pacingTimer)
        }
        pacingTimer = timer
        isPacingTimerActive = true
        timer.resume()
    }

    private func cancelPacingTimer() {
        if let t = pacingTimer {
            pacingTimer = nil
            t.cancel()
        }
        isPacingTimerActive = false
    }
}

// MARK: - CoalescedMainPresenter (S7: latest-frame-wins main hop)

/// Ensures at most one main-thread presentation block is in flight; if newer frames arrive
/// while the main thread is busy, intermediate frames are coalesced and only the latest is presented.
final class CoalescedMainPresenter<Image> {
    private let lock = NSLock()
    private var pending: (image: Image, seq: UInt32, gen: Int)?
    private var inFlight = false
    private let dispatchMain: (@escaping () -> Void) -> Void

    init(dispatchMain: @escaping (@escaping () -> Void) -> Void = { DispatchQueue.main.async(execute: $0) }) {
        self.dispatchMain = dispatchMain
    }

    func submit(image: Image, seq: UInt32, gen: Int, deliver: @escaping (Image, UInt32, Int) -> Void) {
        lock.lock()
        pending = (image, seq, gen)
        let shouldDispatch = !inFlight
        if shouldDispatch { inFlight = true }
        lock.unlock()

        guard shouldDispatch else { return }
        dispatchMain { [weak self] in
            self?.drain(deliver: deliver)
        }
    }

    func reset() {
        lock.lock()
        pending = nil
        lock.unlock()
    }

    private func drain(deliver: @escaping (Image, UInt32, Int) -> Void) {
        while true {
            lock.lock()
            guard let item = pending else {
                inFlight = false
                lock.unlock()
                return
            }
            pending = nil
            lock.unlock()
            deliver(item.image, item.seq, item.gen)
        }
    }
}
