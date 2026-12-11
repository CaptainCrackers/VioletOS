// Pure Swift implementation of the VioletOS QEMU NET2 shared-memory socket bridge
// (matching tools/net_relay.py and runtime/open/net.rs).
// Maps guest RAM at 0x49230000 - 0x40000000 and serves TCP and UDP slots directly from
// Violet Agent, routing agent-relay.violet / agent-pair.violet / outbound connections
// through the app's own LocalCompanion without Python or repo-checkout symlinks.
import Darwin
import Foundation

final class EmulatorNetRelay {
    static let pageOffset: off_t = 0x4923_0000 - 0x4000_0000
    static let slots = 32
    static let txSize = 8192
    static let rxSize = 16384
    static let stride = txSize + rxSize
    static let magic: UInt32 = 0x3254_454E // "NET2"
    static let headersOffset = 0x1000
    static let headerSize = 512
    static let nameMaxLength = 256
    static let ringsA = 0x5000
    static let firstB = 9
    static let ringsB = 0x43000
    static let mapSize = ringsB + (slots - firstB) * stride

    private static let stateIdle: UInt32 = 0
    private static let stateConnecting: UInt32 = 1
    private static let stateOpen: UInt32 = 2
    private static let statePeerClosed: UInt32 = 3
    private static let stateFailed: UInt32 = 4

    private static let cmdConnect: UInt32 = 1
    private static let cmdClose: UInt32 = 2
    private static let cmdUDP: UInt32 = 3
    private static let cmdListen: UInt32 = 4
    private static let cmdAccept: UInt32 = 5

    private static let localNames: Set<String> = [
        "agent-pair.violet",
        "agent-relay.violet",
        "sentinel.violet",
        "shield-flows.violet",
    ]

    struct LocalCompanionInfo: Decodable, Equatable {
        let pid: Int32
        let relayPort: UInt16
        let socksPort: UInt16
        let password: String
    }

    private struct DialResult {
        let slot: Int
        let use: Int
        let fd: Int32
        let linuxErrno: UInt32
    }

    private let ramURL: URL
    private let companionProvider: () -> LocalCompanionInfo?
    private let offset: off_t

    private var ramFD: Int32 = -1
    private var mem: UnsafeMutableRawPointer?
    private var thread: Thread?
    private let stopLock = NSLock()
    private var shouldStop = false
    private let pauseCondition = NSCondition()
    private var isPaused = false
    private let doneSemaphore = DispatchSemaphore(value: 0)

    private var fds = [Int32](repeating: -1, count: slots)
    private var isUDP = [Bool](repeating: false, count: slots)
    private var shutWR = [Bool](repeating: false, count: slots)
    private var uses = [Int](repeating: 0, count: slots)

    private let finishedLock = NSLock()
    private var finished: [DialResult] = []

    init(ramURL: URL, localCompanionDirectory: URL, offset: off_t = EmulatorNetRelay.pageOffset) {
        self.ramURL = ramURL
        self.offset = offset
        let manifestURL = localCompanionDirectory.appendingPathComponent("connection.json")
        self.companionProvider = {
            Self.readLocalCompanion(at: manifestURL)
        }
    }

    init(ramURL: URL, offset: off_t = EmulatorNetRelay.pageOffset, companionProvider: @escaping () -> LocalCompanionInfo?) {
        self.ramURL = ramURL
        self.offset = offset
        self.companionProvider = companionProvider
    }

    static func readLocalCompanion(at url: URL) -> LocalCompanionInfo? {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0,
              st.st_uid == getuid(),
              (st.st_mode & S_IFMT) == S_IFREG,
              (st.st_mode & 0o077) == 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: 4096)
        let n = Darwin.read(fd, &buf, buf.count)
        guard n > 0 else { return nil }
        let data = Data(buf[0..<n])
        guard let info = try? JSONDecoder().decode(LocalCompanionInfo.self, from: data),
              info.relayPort > 0, info.socksPort > 0,
              !info.password.isEmpty, info.password.utf8.count <= 255,
              info.pid > 0,
              Darwin.kill(info.pid, 0) == 0 else { return nil }
        return info
    }

    func start(resetOrphanedSlots: Bool = false, startPaused: Bool = false) throws {
        let fd = Darwin.open(ramURL.path, O_RDWR)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT)
        }
        let mapped = mmap(nil, Self.mapSize, PROT_READ | PROT_WRITE, MAP_SHARED, fd, offset)
        guard let mapped, mapped != MAP_FAILED else {
            let err = errno
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .ENOMEM)
        }
        ramFD = fd
        mem = mapped
        shouldStop = false

        if resetOrphanedSlots {
            resetOrphanedSlotsInMemory()
        }
        publishHeader()

        pauseCondition.lock()
        isPaused = startPaused
        pauseCondition.unlock()

        let t = Thread { [weak self] in
            self?.runLoop()
        }
        t.name = "violet.emulator.net-relay"
        thread = t
        t.start()
    }

    /// Pause the relay polling loop (0 wakeups/s while VM is paused / drawer closed).
    func pause() {
        pauseCondition.lock()
        isPaused = true
        pauseCondition.unlock()
    }

    /// Resume the relay polling loop when the VM resumes (`QMP cont`).
    func resume() {
        pauseCondition.lock()
        isPaused = false
        pauseCondition.broadcast()
        pauseCondition.unlock()
    }

    /// Transition any guest slot left in `stateOpen` or `stateConnecting` from a restored
    /// VM snapshot to `statePeerClosed` so guest sockets reconnect cleanly after `QMP cont`.
    private func resetOrphanedSlotsInMemory() {
        for slot in 0..<Self.slots {
            let st = word(slot, 3)
            if st == Self.stateOpen || st == Self.stateConnecting {
                put(slot, 3, Self.statePeerClosed)
            }
        }
        OSMemoryBarrier()
    }

    private func publishHeader() {
        writeHeaderUInt32(at: 4, value: 3)
        writeHeaderUInt32(at: 8, value: UInt32(Self.slots))
        writeHeaderUInt32(at: 12, value: UInt32(Self.txSize))
        writeHeaderUInt32(at: 16, value: UInt32(Self.rxSize))
        OSMemoryBarrier()
        writeHeaderUInt32(at: 0, value: Self.magic)
    }

    func stop() {
        stopLock.lock()
        let wasRunning = thread != nil && !shouldStop
        shouldStop = true
        stopLock.unlock()

        pauseCondition.lock()
        isPaused = false
        pauseCondition.broadcast()
        pauseCondition.unlock()

        if wasRunning {
            _ = doneSemaphore.wait(timeout: .now() + 1.5)
        }
        thread = nil

        for slot in 0..<Self.slots {
            drop(slot)
        }
        finishedLock.lock()
        for item in finished where item.fd >= 0 {
            Darwin.close(item.fd)
        }
        finished.removeAll()
        finishedLock.unlock()

        if let mem {
            munmap(mem, Self.mapSize)
            self.mem = nil
        }
        if ramFD >= 0 {
            Darwin.close(ramFD)
            ramFD = -1
        }
    }

    deinit {
        stop()
    }

    private func isStopped() -> Bool {
        stopLock.lock()
        defer { stopLock.unlock() }
        return shouldStop
    }

    private func ringsBase(for slot: Int) -> Int {
        slot < Self.firstB ? Self.ringsA + slot * Self.stride : Self.ringsB + (slot - Self.firstB) * Self.stride
    }

    private func word(_ slot: Int, _ index: Int) -> UInt32 {
        guard let mem else { return 0 }
        let ptr = mem.advanced(by: Self.headersOffset + slot * Self.headerSize + 4 * index)
            .assumingMemoryBound(to: UInt32.self)
        return UInt32(littleEndian: ptr.pointee)
    }

    private func put(_ slot: Int, _ index: Int, _ value: UInt32) {
        guard let mem else { return }
        let ptr = mem.advanced(by: Self.headersOffset + slot * Self.headerSize + 4 * index)
            .assumingMemoryBound(to: UInt32.self)
        ptr.pointee = value.littleEndian
    }

    private func writeHeaderUInt32(at byteOffset: Int, value: UInt32) {
        guard let mem else { return }
        mem.advanced(by: byteOffset).assumingMemoryBound(to: UInt32.self).pointee = value.littleEndian
    }

    private func drop(_ slot: Int) {
        isUDP[slot] = false
        shutWR[slot] = false
        uses[slot] += 1
        if fds[slot] >= 0 {
            Darwin.close(fds[slot])
            fds[slot] = -1
        }
    }

    private func runLoop() {
        defer { doneSemaphore.signal() }
        publishHeader()

        var lastActivity = Date.distantPast

        while !isStopped() {
            pauseCondition.lock()
            while isPaused && !isStopped() {
                pauseCondition.wait()
            }
            pauseCondition.unlock()
            if isStopped() { break }

            var hadActivity = false
            takeFinished()
            for slot in 0..<Self.slots {
                let seq = word(slot, 0)
                if seq != word(slot, 2) {
                    hadActivity = true
                    let command = word(slot, 1)
                    drop(slot)
                    for i in [8, 9, 12, 13, 15] {
                        put(slot, i, 0)
                    }
                    switch command {
                    case Self.cmdConnect:
                        put(slot, 4, 0)
                        put(slot, 3, Self.stateConnecting)
                        startConnect(slot)
                    case Self.cmdUDP:
                        openUDP(slot)
                    case Self.cmdListen:
                        fail(slot, linuxErrno: 95) // EOPNOTSUPP
                    case Self.cmdAccept:
                        fail(slot, linuxErrno: 22) // EINVAL
                    default:
                        put(slot, 3, Self.stateIdle)
                    }
                    OSMemoryBarrier()
                    put(slot, 2, seq)
                }
                if fds[slot] >= 0 {
                    hadActivity = true
                }
                pump(slot)
            }
            let now = Date()
            if hadActivity {
                lastActivity = now
                usleep(2000) // 2 ms active poll
            } else if now.timeIntervalSince(lastActivity) < 0.25 {
                usleep(2000) // 250 ms tail after activity
            } else {
                usleep(16000) // 16 ms idle backoff
            }
        }
    }

    private func fail(_ slot: Int, linuxErrno: UInt32) {
        put(slot, 4, linuxErrno)
        put(slot, 3, Self.stateFailed)
    }

    private func startConnect(_ slot: Int) {
        guard let mem else { return }
        let namePtr = mem.advanced(by: Self.headersOffset + slot * Self.headerSize + 64)
            .assumingMemoryBound(to: UInt8.self)
        var nameBytes: [UInt8] = []
        nameBytes.reserveCapacity(64)
        for i in 0..<Self.nameMaxLength {
            let b = namePtr[i]
            if b == 0 { break }
            nameBytes.append(b)
        }
        let name = String(decoding: nameBytes, as: UTF8.self)
        let ip = word(slot, 5)
        let port = UInt16(word(slot, 6) & 0xFFFF)
        let use = uses[slot]

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let (fd, err) = self.dial(name: name, ip: ip, port: port)
            self.finishedLock.lock()
            self.finished.append(DialResult(slot: slot, use: use, fd: fd, linuxErrno: err))
            self.finishedLock.unlock()
        }
    }

    private func takeFinished() {
        finishedLock.lock()
        let batch = finished
        finished.removeAll(keepingCapacity: true)
        finishedLock.unlock()

        for item in batch {
            if item.use != uses[item.slot] {
                if item.fd >= 0 { Darwin.close(item.fd) }
                continue
            }
            if item.fd >= 0 {
                fds[item.slot] = item.fd
                put(item.slot, 4, 0)
                put(item.slot, 3, Self.stateOpen)
            } else {
                put(item.slot, 4, item.linuxErrno)
                put(item.slot, 3, Self.stateFailed)
            }
        }
    }

    private func dial(name: String, ip: UInt32, port: UInt16) -> (Int32, UInt32) {
        if !name.isEmpty, Self.isNumericIPv4(name) {
            return (-1, 2) // ENOENT: address is not a name
        }
        let host = name.isEmpty ? Self.ipv4String(ip) : name
        let local = companionProvider()

        if let local, host == "agent-relay.violet", port == 80 {
            let (fd, err) = Self.connectTCP(host: "127.0.0.1", port: local.relayPort, timeoutSeconds: 2)
            if fd >= 0 { Self.setNonBlocking(fd) }
            return (fd, err)
        }
        if let local, (!host.hasSuffix(".violet") || Self.localNames.contains(host)) {
            let (fd, err) = Self.socks5Connect(
                host: host,
                port: port,
                byName: !name.isEmpty,
                proxyHost: "127.0.0.1",
                proxyPort: local.socksPort,
                password: local.password
            )
            if fd >= 0 { Self.setNonBlocking(fd) }
            return (fd, err)
        }
        if host.hasSuffix(".violet") {
            return (-1, 111) // ECONNREFUSED: no companion relay
        }
        let (fd, err) = Self.connectTCP(host: host, port: port, timeoutSeconds: 8)
        if fd >= 0 { Self.setNonBlocking(fd) }
        return (fd, err)
    }

    private func openUDP(_ slot: Int) {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else {
            fail(slot, linuxErrno: Self.linuxErrno(errno))
            return
        }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)
        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {
            Darwin.close(fd)
            fail(slot, linuxErrno: 98) // EADDRINUSE
            return
        }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        Self.setNonBlocking(fd)
        fds[slot] = fd
        isUDP[slot] = true
        let wanted = word(slot, 6) & 0xFFFF
        put(slot, 12, wanted != 0 ? wanted : UInt32(UInt16(bigEndian: bound.sin_port)))
        put(slot, 13, 0x7F00_0001)
        put(slot, 4, 0)
        put(slot, 3, Self.stateOpen)
    }

    private func superseded(_ slot: Int) -> Bool {
        word(slot, 0) != word(slot, 2)
    }

    private func pump(_ slot: Int) {
        let fd = fds[slot]
        let st = word(slot, 3)
        guard fd >= 0, (st == Self.stateOpen || st == Self.statePeerClosed) else { return }
        if isUDP[slot] {
            pumpUDP(slot, fd: fd)
            return
        }
        guard let mem else { return }
        let base = ringsBase(for: slot)

        let head = word(slot, 7)
        var tail = word(slot, 8)
        if superseded(slot) { return }

        while head != tail {
            let at = Int(tail % UInt32(Self.txSize))
            let avail = Int(head &- tail)
            let n = min(avail, Self.txSize - at)
            guard n > 0 else { break }
            let sent = Darwin.send(fd, mem.advanced(by: base + at), n, 0)
            if sent < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK { break }
                put(slot, 4, 104) // ECONNRESET
                put(slot, 3, Self.stateFailed)
                return
            }
            tail = tail &+ UInt32(sent)
            if sent < n { break }
        }
        put(slot, 8, tail)

        if word(slot, 11) == 1 && head == tail && !shutWR[slot] {
            Darwin.shutdown(fd, SHUT_WR)
            shutWR[slot] = true
        }
        guard word(slot, 3) == Self.stateOpen else { return }

        var rin = word(slot, 9)
        let rout = word(slot, 10)
        while Int(rin &- rout) < Self.rxSize {
            let at = Int(rin % UInt32(Self.rxSize))
            let room = min(Self.rxSize - Int(rin &- rout), Self.rxSize - at)
            guard room > 0 else { break }
            let n = Darwin.recv(fd, mem.advanced(by: base + Self.txSize + at), room, 0)
            if n < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK { break }
                put(slot, 4, 104)
                put(slot, 3, Self.stateFailed)
                break
            }
            if n == 0 {
                put(slot, 9, rin)
                put(slot, 3, Self.statePeerClosed)
                return
            }
            rin = rin &+ UInt32(n)
        }
        put(slot, 9, rin)
    }

    private func readRing(base: Int, at start: UInt32, count: Int, size: Int) -> Data {
        guard let mem, count > 0 else { return Data() }
        var out = Data(count: count)
        var pos = start
        var remaining = count
        var dstOffset = 0
        out.withUnsafeMutableBytes { dst in
            guard let dstBase = dst.baseAddress else { return }
            while remaining > 0 {
                let idx = Int(pos % UInt32(size))
                let chunk = min(remaining, size - idx)
                memcpy(dstBase.advanced(by: dstOffset), mem.advanced(by: base + idx), chunk)
                pos = pos &+ UInt32(chunk)
                dstOffset += chunk
                remaining -= chunk
            }
        }
        return out
    }

    private func pumpUDP(_ slot: Int, fd: Int32) {
        guard let mem else { return }
        let base = ringsBase(for: slot)
        let head = word(slot, 7)
        var tail = word(slot, 8)
        if superseded(slot) { return }
        if Int(head &- tail) > Self.txSize {
            tail = head
        }
        while Int(head &- tail) >= 2 {
            let lenBytes = readRing(base: base, at: tail, count: 2, size: Self.txSize)
            let bodyLen = Int(lenBytes[0]) | (Int(lenBytes[1]) << 8)
            if bodyLen < 7 || Int(head &- tail) < bodyLen + 2 {
                if bodyLen < 7 { tail = head }
                break
            }
            let frame = readRing(base: base, at: tail &+ 2, count: bodyLen, size: Self.txSize)
            tail = tail &+ UInt32(2 + bodyLen)
            let ip = UInt32(frame[0]) | (UInt32(frame[1]) << 8) | (UInt32(frame[2]) << 16) | (UInt32(frame[3]) << 24)
            let port = UInt16(frame[4]) | (UInt16(frame[5]) << 8)
            let nameLen = Int(frame[6])
            guard 7 + nameLen <= bodyLen else { continue }
            let name = nameLen > 0 ? String(decoding: frame[7..<(7 + nameLen)], as: UTF8.self) : ""
            let payload = frame[(7 + nameLen)...]
            var dest = sockaddr_in()
            dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            dest.sin_family = sa_family_t(AF_INET)
            dest.sin_port = port.bigEndian
            if name.isEmpty {
                dest.sin_addr = in_addr(s_addr: ip.bigEndian)
            } else if !Self.isNumericIPv4(name), let resolved = Self.resolveIPv4(name) {
                dest.sin_addr = resolved
            } else {
                continue
            }
            payload.withUnsafeBytes { raw in
                _ = withUnsafePointer(to: &dest) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.sendto(fd, raw.baseAddress, raw.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }
        put(slot, 8, tail)

        var rin = word(slot, 9)
        let rout = word(slot, 10)
        var recvBuf = [UInt8](repeating: 0, count: 2048)
        while true {
            var from = sockaddr_in()
            var fromLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.recvfrom(fd, &recvBuf, recvBuf.count, 0, $0, &fromLen)
                }
            }
            if n < 0 { break }
            let bodyLen = UInt16(n + 7)
            let ipHost = UInt32(bigEndian: from.sin_addr.s_addr)
            let portHost = UInt16(bigEndian: from.sin_port)
            var frame = Data(capacity: 9 + n)
            var bl = bodyLen.littleEndian
            var ipLE = ipHost.littleEndian
            var portLE = portHost.littleEndian
            withUnsafeBytes(of: &bl) { frame.append(contentsOf: $0) }
            withUnsafeBytes(of: &ipLE) { frame.append(contentsOf: $0) }
            withUnsafeBytes(of: &portLE) { frame.append(contentsOf: $0) }
            frame.append(0)
            frame.append(contentsOf: recvBuf[0..<n])
            if Self.rxSize - Int(rin &- rout) < frame.count { continue }
            for k in 0..<frame.count {
                let idx = Int((rin &+ UInt32(k)) % UInt32(Self.rxSize))
                mem.storeBytes(of: frame[k], toByteOffset: base + Self.txSize + idx, as: UInt8.self)
            }
            rin = rin &+ UInt32(frame.count)
        }
        put(slot, 9, rin)
    }

    // MARK: Socket helpers

    private static func setNonBlocking(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    private static func isNumericIPv4(_ name: String) -> Bool {
        var addr = in_addr()
        return name.withCString { inet_aton($0, &addr) != 0 }
    }

    private static func ipv4String(_ ip: UInt32) -> String {
        "\((ip >> 24) & 0xFF).\((ip >> 16) & 0xFF).\((ip >> 8) & 0xFF).\(ip & 0xFF)"
    }

    private static func resolveIPv4(_ name: String) -> in_addr? {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_DGRAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(name, nil, &hints, &res) == 0, let first = res else { return nil }
        defer { freeaddrinfo(res) }
        guard let sa = first.pointee.ai_addr else { return nil }
        return sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
    }

    private static func connectTCP(host: String, port: UInt16, timeoutSeconds: Int) -> (Int32, UInt32) {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        let gai = getaddrinfo(host, String(port), &hints, &res)
        guard gai == 0, let first = res else {
            return (-1, 2) // ENOENT
        }
        defer { freeaddrinfo(res) }

        var lastErrno: Int32 = ECONNREFUSED
        var current: UnsafeMutablePointer<addrinfo>? = first
        while let info = current {
            let fd = Darwin.socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            if fd >= 0 {
                var one: Int32 = 1
                setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                var tv = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
                setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                if Darwin.connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen) == 0 {
                    return (fd, 0)
                }
                lastErrno = errno
                Darwin.close(fd)
            }
            current = info.pointee.ai_next
        }
        return (-1, linuxErrno(lastErrno))
    }

    private static func socks5Connect(
        host: String,
        port: UInt16,
        byName: Bool,
        proxyHost: String,
        proxyPort: UInt16,
        password: String
    ) -> (Int32, UInt32) {
        let (fd, err) = connectTCP(host: proxyHost, port: proxyPort, timeoutSeconds: 8)
        guard fd >= 0 else { return (-1, err) }

        func sendAll(_ bytes: [UInt8]) -> Bool {
            var sent = 0
            while sent < bytes.count {
                let n = bytes.withUnsafeBytes { ptr in
                    Darwin.send(fd, ptr.baseAddress!.advanced(by: sent), bytes.count - sent, 0)
                }
                if n <= 0 { return false }
                sent += n
            }
            return true
        }

        func readExact(_ count: Int) -> [UInt8]? {
            var buf = [UInt8](repeating: 0, count: count)
            var got = 0
            while got < count {
                let n = buf.withUnsafeMutableBytes { ptr in
                    Darwin.recv(fd, ptr.baseAddress!.advanced(by: got), count - got, 0)
                }
                if n <= 0 { return nil }
                got += n
            }
            return buf
        }

        // Greeting: version 5, 1 method: username/password (2)
        guard sendAll([0x05, 0x01, 0x02]),
              let methodReply = readExact(2),
              methodReply == [0x05, 0x02] else {
            Darwin.close(fd)
            return (-1, 111)
        }

        let userBytes = Array("violet".utf8)
        let passBytes = Array(password.utf8)
        var auth: [UInt8] = [0x01, UInt8(userBytes.count)]
        auth.append(contentsOf: userBytes)
        auth.append(UInt8(passBytes.count))
        auth.append(contentsOf: passBytes)
        guard sendAll(auth),
              let authReply = readExact(2),
              authReply[1] == 0 else {
            Darwin.close(fd)
            return (-1, 13) // EACCES
        }

        var req: [UInt8] = [0x05, 0x01, 0x00]
        if byName {
            let hostBytes = Array(host.utf8)
            guard hostBytes.count <= 255 else {
                Darwin.close(fd)
                return (-1, 22)
            }
            req.append(0x03)
            req.append(UInt8(hostBytes.count))
            req.append(contentsOf: hostBytes)
        } else {
            var addr = in_addr()
            guard host.withCString({ inet_aton($0, &addr) != 0 }) else {
                Darwin.close(fd)
                return (-1, 22)
            }
            req.append(0x01)
            var saddr = addr.s_addr
            withUnsafeBytes(of: &saddr) { req.append(contentsOf: $0) }
        }
        req.append(UInt8((port >> 8) & 0xFF))
        req.append(UInt8(port & 0xFF))

        guard sendAll(req),
              let head = readExact(4) else {
            Darwin.close(fd)
            return (-1, 104)
        }
        if head[1] != 0 {
            let socksErrno: [UInt8: UInt32] = [1: 5, 2: 13, 3: 101, 4: 113, 5: 111, 6: 110, 7: 95, 8: 97]
            Darwin.close(fd)
            return (-1, socksErrno[head[1]] ?? 111)
        }
        let trailing: Int
        switch head[3] {
        case 1: trailing = 4 + 2
        case 4: trailing = 16 + 2
        case 3:
            guard let lenByte = readExact(1) else {
                Darwin.close(fd)
                return (-1, 104)
            }
            trailing = Int(lenByte[0]) + 2
        default:
            trailing = 2
        }
        guard readExact(trailing) != nil else {
            Darwin.close(fd)
            return (-1, 104)
        }
        return (fd, 0)
    }

    private static func linuxErrno(_ code: Int32) -> UInt32 {
        switch code {
        case EPERM: return 1
        case ENOENT: return 2
        case EIO: return 5
        case EACCES: return 13
        case EINVAL: return 22
        case EOPNOTSUPP: return 95
        case EAFNOSUPPORT: return 97
        case EADDRNOTAVAIL: return 99
        case ENETDOWN: return 100
        case ENETUNREACH: return 101
        case ECONNABORTED: return 103
        case ECONNRESET: return 104
        case ETIMEDOUT: return 110
        case ECONNREFUSED: return 111
        case EHOSTDOWN: return 112
        case EHOSTUNREACH: return 113
        default: return 111
        }
    }
}
