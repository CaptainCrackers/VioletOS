// Standalone host unit tests for FrameDoorbell (M1, M3, M4, M5, M7, S1, S2, S5, S7).
// Compiled via `tools/run_unit_tests.py --swift-only` with `-import-objc-header FrameAtomics.h`.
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

@main
struct FrameDoorbellHost {
    static func main() throws {
        try testPollToBellKickAndPollAck()
        try testStartHiddenReachesFirstFrameAndGatesAfter()
        try testCoalescingPacingAndFloodRateLimit()
        try testUInt32MaxWrapAndFallback()
        try testCoalescedMainPresenter()
        try testPeerPIDCheckAndReconnect()
        try testFDLeakStress100Cycles()
        try testDekkerConcurrentStress()
        print("FrameDoorbellHost: all tests passed")
    }

    // MARK: 1. M1: Poll -> Bell transition kick + Poll mode acks seen

    private static func testPollToBellKickAndPollAck() throws {
        let q = DispatchQueue(label: "test.m1")
        let tail = UnsafeMutablePointer<UInt32>.allocate(capacity: 32)
        tail.initialize(repeating: 0, count: 32)
        defer { tail.deallocate() }

        var fakeNow: UInt64 = 1_000_000_000
        var presented: [UInt32] = []

        let pump = FramePumpCore(
            queue: q,
            nowNs: { fakeNow },
            hasVisiblePixels: { false },
            presentFrame: { presented.append($0) }
        )

        q.sync {
            tail[0] = FramePumpCore.dirtyMagic
            tail[3] = 1
            tail[5] = FramePumpCore.bellMagic
            pump.setDirtyPointer(tail)
            pump.start()
            precondition(pump.mode == .poll && pump.isPollTimerActive)

            // Poll tick presents seq 1 and MUST ack seen=1 (M1).
            pump.onWake(reason: .pollTimer)
            precondition(presented == [1], "expected [1], got \(presented)")
            precondition(violet_atomic_load_acquire_u32(tail.advanced(by: 4)) == 1, "poll mode must ack seen")

            // Guest advances seq 100x while host is still in poll mode (no byte sent).
            tail[3] = 101
            fakeNow += 100_000_000

            // Host connects bell socket with NO byte sent: M1 kick must present 101,
            // enter bell mode, cancel pollTimer, and ack seen=101.
            pump.setBellConnected(true)
            precondition(pump.mode == .bell, "expected bell mode")
            precondition(!pump.isPollTimerActive, "poll timer must be cancelled in bell mode")
            precondition(presented == [1, 101], "M1 kick failed: \(presented)")
            precondition(violet_atomic_load_acquire_u32(tail.advanced(by: 4)) == 101, "expected seen=101")
            pump.stop()
        }
    }

    // MARK: 2. M3: Start hidden still renders first frame; hidden after first frame stops acking; unhide kicks

    private static func testStartHiddenReachesFirstFrameAndGatesAfter() throws {
        let q = DispatchQueue(label: "test.m3")
        let tail = UnsafeMutablePointer<UInt32>.allocate(capacity: 32)
        tail.initialize(repeating: 0, count: 32)
        defer { tail.deallocate() }

        var fakeNow: UInt64 = 1_000_000_000
        var presented: [UInt32] = []

        let pump = FramePumpCore(
            queue: q,
            nowNs: { fakeNow },
            hasVisiblePixels: { false },
            presentFrame: { presented.append($0) }
        )

        q.sync {
            tail[0] = FramePumpCore.dirtyMagic
            tail[3] = 1
            tail[5] = FramePumpCore.bellMagic
            pump.setDirtyPointer(tail)
            pump.setVisible(false) // started hidden (slid out)
            pump.start()
            pump.setBellConnected(true)

            // M3: first frame MUST present even while hidden so state reaches .running.
            precondition(pump.hasRendered, "M3: must render first frame even when started hidden")
            precondition(presented == [1])
            precondition(violet_atomic_load_acquire_u32(tail.advanced(by: 4)) == 1)

            // Subsequent frame while hidden: MUST NOT copy and MUST NOT ack seen.
            fakeNow += 50_000_000
            tail[3] = 2
            pump.onWake(reason: .doorbell)
            precondition(presented == [1], "must not present while hidden after first frame")
            precondition(violet_atomic_load_acquire_u32(tail.advanced(by: 4)) == 1, "must not ack seen while hidden")

            // Guest commits more frames (suppressed because seen != seq).
            tail[3] = 7
            fakeNow += 50_000_000

            // Unhide: M1 + M3 kick presents latest seq=7 and acks seen=7.
            pump.setVisible(true)
            precondition(presented == [1, 7], "unhide kick must present latest seq=7, got \(presented)")
            precondition(violet_atomic_load_acquire_u32(tail.advanced(by: 4)) == 7)
            pump.stop()
        }
    }

    // MARK: 3. Coalescing, pacing (16.6ms slot), and S1 flood rate-limiting

    private static func testCoalescingPacingAndFloodRateLimit() throws {
        let q = DispatchQueue(label: "test.pace")
        let tail = UnsafeMutablePointer<UInt32>.allocate(capacity: 32)
        tail.initialize(repeating: 0, count: 32)
        defer { tail.deallocate() }

        var fakeNow: UInt64 = 1_000_000_000
        var presented: [UInt32] = []
        var suspended = 0
        var resumed = 0
        var floodDrops = 0

        let pump = FramePumpCore(
            queue: q,
            nowNs: { fakeNow },
            hasVisiblePixels: { false },
            presentFrame: { presented.append($0) },
            suspendDoorbell: { suspended += 1 },
            resumeDoorbell: { resumed += 1 },
            onTraceFloodDrop: { _ in floodDrops += 1 }
        )

        q.sync {
            tail[0] = FramePumpCore.dirtyMagic
            tail[3] = 1
            tail[5] = FramePumpCore.bellMagic
            pump.setMinRefreshInterval(1.0 / 60.0)
            pump.setDirtyPointer(tail)
            pump.start()
            pump.setBellConnected(true)
            precondition(presented == [1])

            // 5 rapid frames within 4 ms (< 16.67 ms refresh slot): none presented yet, pacing timer armed.
            for s: UInt32 in 2...6 {
                fakeNow += 800_000
                tail[3] = s
                pump.onWake(reason: .doorbell)
            }
            precondition(presented == [1], "must pace frames within refresh interval")
            precondition(pump.isPacingTimerActive, "one-shot pacing timer must be armed")
            precondition(violet_atomic_load_acquire_u32(tail.advanced(by: 4)) == 1, "must stay unacked while paced")

            // Advance past slot and fire pacing timer: coalesces 2..6 into a single present of 6!
            fakeNow += 20_000_000
            pump.onWake(reason: .pacingTimer)
            precondition(presented == [1, 6], "expected coalesced [1, 6], got \(presented)")
            precondition(!pump.isPacingTimerActive)
            precondition(violet_atomic_load_acquire_u32(tail.advanced(by: 4)) == 6)

            // S1: 4 doorbell wakes within 1 ms without seq advancing -> suspend peer + flood_drop.
            for _ in 0..<4 {
                fakeNow += 200_000
                pump.onWake(reason: .doorbell)
            }
            precondition(suspended == 1 && floodDrops == 1, "S1 flood protection must suspend peer")
            fakeNow += 20_000_000
            pump.onWake(reason: .pacingTimer)
            precondition(resumed == 1, "pacing timer must resume peer after flood backoff")

            pump.stop()
        }
    }

    // MARK: 4. S5 UInt32.max sentinel + Fallback (no BEL1 / EOF)

    private static func testUInt32MaxWrapAndFallback() throws {
        let q = DispatchQueue(label: "test.fallback")
        let tail = UnsafeMutablePointer<UInt32>.allocate(capacity: 32)
        tail.initialize(repeating: 0, count: 32)
        defer { tail.deallocate() }

        var fakeNow: UInt64 = 1_000_000_000
        var presented: [UInt32] = []

        let pump = FramePumpCore(
            queue: q,
            nowNs: { fakeNow },
            hasVisiblePixels: { false },
            presentFrame: { presented.append($0) }
        )

        q.sync {
            // S5: first frame has seq == UInt32.max, no BEL1 -> must still present and stay in poll mode.
            tail[0] = FramePumpCore.dirtyMagic
            tail[3] = UInt32.max
            tail[5] = 0 // old guest without BEL1
            pump.setDirtyPointer(tail)
            pump.start()
            pump.setBellConnected(true)
            precondition(pump.mode == .poll, "must stay in poll mode when BEL1 is absent")
            precondition(presented == [UInt32.max], "S5: UInt32.max must not be skipped as sentinel")

            // Wrap to 0:
            fakeNow += 40_000_000
            tail[3] = 0
            pump.onWake(reason: .pollTimer)
            precondition(presented == [UInt32.max, 0])

            // Now guest publishes BEL1 -> transitions to bell, then EOF reverts to poll immediately.
            tail[5] = FramePumpCore.bellMagic
            fakeNow += 40_000_000
            tail[3] = 1
            pump.onWake(reason: .pollTimer)
            precondition(pump.mode == .bell && !pump.isPollTimerActive)
            precondition(presented == [UInt32.max, 0, 1])

            pump.setBellConnected(false)
            precondition(pump.mode == .poll && pump.isPollTimerActive, "EOF must revert to poll mode")
            pump.stop()
        }
    }

    // MARK: 5. S7 CoalescedMainPresenter

    private static func testCoalescedMainPresenter() throws {
        var queuedBlocks: [() -> Void] = []
        let presenter = CoalescedMainPresenter<Int>(dispatchMain: { queuedBlocks.append($0) })
        var delivered: [Int] = []

        for i in 1...50 {
            presenter.submit(image: i, seq: UInt32(i), gen: 1) { img, _, _ in
                delivered.append(img)
            }
        }
        precondition(queuedBlocks.count == 1, "at most one main.async in flight")
        queuedBlocks.removeFirst()()
        precondition(delivered == [50], "latest frame wins, got \(delivered)")
    }

    // MARK: 6. M5 Peer PID check + Reconnect

    private static func testPeerPIDCheckAndReconnect() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("violet-bell-m5-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let q = DispatchQueue(label: "test.m5")
        let sockURL = dir.appendingPathComponent("bell.sock")

        // Part A: wrong PID is rejected and listener stays alive.
        do {
            let listener = try DoorbellSocketListener(socketURL: sockURL)
            let session = FrameDoorbellSession(queue: q)
            var connectedCount = 0
            session.onConnected = { connectedCount += 1 }
            q.sync { session.start(listener: listener, expectedPeerPID: getpid() + 99999) }

            let badClient = connectUnix(sockURL.path)
            // Wait briefly for accept + rejection (peer read returns 0/EOF).
            usleep(30_000)
            var b: UInt8 = 0
            let n = Darwin.read(badClient, &b, 1)
            Darwin.close(badClient)
            precondition(n == 0, "wrong-PID client should have been closed by server, n=\(n)")
            precondition(connectedCount == 0, "wrong-PID client must not trigger onConnected")
            q.sync { session.stop() }
        }

        // Part B: correct PID accepted, EOF disconnects, reconnect accepted again.
        do {
            let listener = try DoorbellSocketListener(socketURL: sockURL)
            let session = FrameDoorbellSession(queue: q)
            let conn1 = DispatchSemaphore(value: 0)
            let disc1 = DispatchSemaphore(value: 0)
            let conn2 = DispatchSemaphore(value: 0)
            var connects = 0
            session.onConnected = {
                connects += 1
                if connects == 1 { conn1.signal() } else { conn2.signal() }
            }
            session.onDisconnected = { disc1.signal() }
            q.sync { session.start(listener: listener, expectedPeerPID: getpid()) }

            let c1 = connectUnix(sockURL.path)
            precondition(conn1.wait(timeout: .now() + 2) == .success, "first connect timed out")
            Darwin.close(c1)
            precondition(disc1.wait(timeout: .now() + 2) == .success, "disconnect on EOF timed out")

            let c2 = connectUnix(sockURL.path)
            precondition(conn2.wait(timeout: .now() + 2) == .success, "reconnect timed out")
            Darwin.close(c2)
            q.sync { session.stop() }
        }
    }

    // MARK: 7. M4 100x start/cancel/stop fd leak stress + FD_CLOEXEC check

    private static func testFDLeakStress100Cycles() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("violet-bell-m4-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let q = DispatchQueue(label: "test.m4")

        // Verify FD_CLOEXEC on listen fd.
        do {
            let l = try DoorbellSocketListener(socketURL: dir.appendingPathComponent("cloexec.sock"))
            let fd = l.handOff()!
            let flags = fcntl(fd, F_GETFD)
            precondition((flags & FD_CLOEXEC) != 0, "FD_CLOEXEC must be set on listen fd")
            Darwin.close(fd)
        }

        // Warm up DispatchQueue internal fds before baseline count.
        q.sync {}
        usleep(20_000)
        let baselineFDs = openFDCount()

        for i in 0..<100 {
            let sock = dir.appendingPathComponent("s-\(i).sock")
            let listener = try DoorbellSocketListener(socketURL: sock)
            switch i % 3 {
            case 0:
                // Early cancel before handoff (RAII deinit must close + unlink).
                _ = listener
            case 1:
                // Handed off to session, stopped without any peer connecting.
                let s = FrameDoorbellSession(queue: q)
                q.sync {
                    s.start(listener: listener, expectedPeerPID: getpid())
                    s.stop()
                }
            default:
                // Peer connects, rings, then stopped (including while suspended for S1).
                let s = FrameDoorbellSession(queue: q)
                let sem = DispatchSemaphore(value: 0)
                s.onConnected = { sem.signal() }
                q.sync { s.start(listener: listener, expectedPeerPID: getpid()) }
                let c = connectUnix(sock.path)
                _ = sem.wait(timeout: .now() + 1)
                var byte: UInt8 = 0x46
                _ = Darwin.write(c, &byte, 1)
                q.sync {
                    s.suspendPeer()
                    s.stop()
                }
                Darwin.close(c)
            }
        }

        // Drain cancel handlers on q.
        q.sync {}
        usleep(50_000)
        let afterFDs = openFDCount()
        precondition(afterFDs <= baselineFDs + 2, "FD leak detected: baseline=\(baselineFDs), after 100 cycles=\(afterFDs)")
    }

    // MARK: 8. Dekker concurrent stress test (real guest thread + AF_UNIX socket + host frameQueue)

    private static func testDekkerConcurrentStress() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("violet-bell-dekker-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sockURL = dir.appendingPathComponent("bell.sock")
        let listener = try DoorbellSocketListener(socketURL: sockURL)
        let q = DispatchQueue(label: "test.dekker", qos: .userInteractive)
        let tail = UnsafeMutablePointer<UInt32>.allocate(capacity: 32)
        tail.initialize(repeating: 0, count: 32)
        defer { tail.deallocate() }

        tail[0] = FramePumpCore.dirtyMagic
        tail[5] = FramePumpCore.bellMagic

        let targetSeq: UInt32 = 1000
        let doneSem = DispatchSemaphore(value: 0)
        let connSem = DispatchSemaphore(value: 0)
        var lastSeenOnHost: UInt32 = 0
        var presents = 0

        let session = FrameDoorbellSession(queue: q)
        var fakeClock: UInt64 = 10_000_000_000
        let pump = FramePumpCore(
            queue: q,
            nowNs: {
                fakeClock += 20_000_000 // advance > 1 refresh slot per check so Dekker runs unpaced
                return fakeClock
            },
            hasVisiblePixels: { false },
            presentFrame: { seq in
                presents += 1
                lastSeenOnHost = seq
                if seq == targetSeq {
                    doneSem.signal()
                }
            }
        )

        session.onConnected = {
            pump.setBellConnected(true)
            connSem.signal()
        }
        session.onDoorbell = {
            pump.onWake(reason: .doorbell)
        }

        q.sync {
            pump.setDirtyPointer(tail)
            pump.start()
            session.start(listener: listener, expectedPeerPID: getpid())
        }

        let clientFD = connectUnix(sockURL.path)
        defer { Darwin.close(clientFD) }
        precondition(connSem.wait(timeout: .now() + 2) == .success)

        // Simulated guest vCPU thread implementing exact display.rs Dekker protocol:
        //   store_release(seq, old+1) -> SeqCst fence -> if load(seen) == old: write 1 byte
        var ringsSent = 0
        let guestDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInteractive).async {
            var byte: UInt8 = 0x46
            for nextSeq: UInt32 in 1...targetSeq {
                let old = nextSeq - 1
                violet_atomic_store_release_u32(tail.advanced(by: 3), nextSeq)
                violet_atomic_fence_seq_cst()
                let seen = violet_atomic_load_acquire_u32(tail.advanced(by: 4))
                if seen == old {
                    _ = Darwin.write(clientFD, &byte, 1)
                    ringsSent += 1
                }
                if nextSeq % 17 == 0 {
                    usleep(50) // introduce varied interleavings
                }
            }
            guestDone.signal()
        }

        precondition(guestDone.wait(timeout: .now() + 5) == .success, "guest thread timed out")
        let waited = doneSem.wait(timeout: .now() + 5)
        q.sync {
            session.stop()
            pump.stop()
        }
        precondition(waited == .success, "Dekker lost wakeup! host stuck at seq=\(lastSeenOnHost) (target=\(targetSeq)), ringsSent=\(ringsSent)")
        precondition(lastSeenOnHost == targetSeq)
        precondition(ringsSent <= Int(targetSeq))
    }
}
