// Minimal pure-Darwin POSIX Unix-domain QMP client for Violet Agent's bundled QEMU.
// Synchronous on `lifecycleQueue`, zero external dependencies, strict poll() timeouts
// so a wedged or crashed QEMU can never deadlock lifecycle or termination paths.
// Foundation + Darwin only so Tests/BundledEmulatorHost.swift compiles it directly.
import Darwin
import Foundation

final class EmulatorQMP {
    enum QMPError: Error, Equatable, CustomStringConvertible {
        case pathTooLong(Int)
        case connectTimeout
        case ioTimeout
        case corruptSnapshot(String)
        case remoteError(String)
        case protocolError(String)
        case closed

        var description: String {
            switch self {
            case .pathTooLong(let n): return "QMP socket path too long (\(n) bytes)"
            case .connectTimeout: return "QMP connect timed out"
            case .ioTimeout: return "QMP read/write timed out"
            case .corruptSnapshot(let msg): return "QMP corrupt snapshot: \(msg)"
            case .remoteError(let msg): return "QMP error: \(msg)"
            case .protocolError(let msg): return "QMP protocol error: \(msg)"
            case .closed: return "QMP socket closed"
            }
        }
    }

    let socketURL: URL
    private var fd: Int32 = -1
    private var readBuffer = Data()

    init(socketURL: URL) {
        self.socketURL = socketURL
    }

    deinit {
        close()
    }

    var isConnected: Bool { fd >= 0 }

    func close() {
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
        readBuffer.removeAll(keepingCapacity: false)
    }

    /// Connect to QEMU's QMP Unix socket with fast exponential backoff (1ms -> 2ms -> 4ms -> 8ms)
    /// and complete the greeting + `qmp_capabilities` handshake.
    func connect(timeout: TimeInterval = 3.0) throws {
        close()
        let pathBytes = Array(socketURL.path.utf8)
        let maxSunPath = MemoryLayout.size(ofValue: sockaddr_un().sun_path)
        guard pathBytes.count < maxSunPath else {
            throw QMPError.pathTooLong(pathBytes.count)
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (idx, b) in pathBytes.enumerated() {
                buf[idx] = b
            }
            buf[pathBytes.count] = 0
        }
        let addrLen = socklen_t(MemoryLayout<sa_family_t>.size + MemoryLayout<UInt8>.size + pathBytes.count + 1)

        let deadline = Date().addingTimeInterval(timeout)
        var backoffUs: useconds_t = 1000 // 1 ms

        while true {
            let s = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard s >= 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            var one: Int32 = 1
            _ = setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

            let rc = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.connect(s, sa, addrLen)
                }
            }
            if rc == 0 {
                self.fd = s
                break
            }
            Darwin.close(s)
            if Date() >= deadline {
                throw QMPError.connectTimeout
            }
            usleep(backoffUs)
            backoffUs = min(backoffUs * 2, 8000)
        }

        // Read QMP greeting banner: {"QMP": {...}}
        let remaining = max(0.2, deadline.timeIntervalSinceNow)
        let greeting = try readJSONObject(timeout: remaining)
        guard greeting["QMP"] != nil else {
            close()
            throw QMPError.protocolError("missing QMP greeting")
        }
        _ = try execute("qmp_capabilities", timeout: max(0.2, deadline.timeIntervalSinceNow))
    }

    @discardableResult
    func execute(
        _ command: String,
        arguments: [String: Any]? = nil,
        timeout: TimeInterval = 2.0,
        treatEOFAsCorruptSnapshot: Bool = false
    ) throws -> Any {
        guard fd >= 0 else { throw QMPError.closed }
        var payload: [String: Any] = ["execute": command]
        if let arguments {
            payload["arguments"] = arguments
        }
        let encoded = try JSONSerialization.data(withJSONObject: payload, options: [])
        var line = encoded
        line.append(0x0A) // '\n'
        do {
            try writeAll(line, timeout: timeout)
        } catch {
            if treatEOFAsCorruptSnapshot {
                throw QMPError.corruptSnapshot("write failed during \(command): \(error)")
            }
            throw error
        }

        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 {
                throw QMPError.ioTimeout
            }
            let obj: [String: Any]
            do {
                obj = try readJSONObject(timeout: remaining)
            } catch QMPError.closed {
                if treatEOFAsCorruptSnapshot {
                    throw QMPError.corruptSnapshot("QEMU closed QMP during \(command)")
                }
                throw QMPError.closed
            }
            // Drain asynchronous QMP events (STOP, RESUME, MIGRATION, SHUTDOWN, etc.)
            if obj["event"] != nil {
                continue
            }
            if let errObj = obj["error"] as? [String: Any] {
                let desc = (errObj["desc"] as? String) ?? String(describing: errObj)
                if treatEOFAsCorruptSnapshot {
                    throw QMPError.corruptSnapshot(desc)
                }
                throw QMPError.remoteError(desc)
            }
            if let ret = obj["return"] {
                return ret
            }
            throw QMPError.protocolError("unexpected QMP reply: \(obj)")
        }
    }

    func stop(timeout: TimeInterval = 1.0) throws {
        _ = try execute("stop", timeout: timeout)
    }

    func cont(timeout: TimeInterval = 1.0) throws {
        _ = try execute("cont", timeout: timeout)
    }

    func queryStatus(timeout: TimeInterval = 1.0) throws -> (running: Bool, status: String) {
        guard let dict = try execute("query-status", timeout: timeout) as? [String: Any] else {
            throw QMPError.protocolError("query-status returned non-object")
        }
        let running = (dict["running"] as? Bool) ?? false
        let status = (dict["status"] as? String) ?? ""
        return (running, status)
    }

    func setMigrateCapability(_ name: String, enabled: Bool, timeout: TimeInterval = 1.0) throws {
        _ = try execute(
            "migrate-set-capabilities",
            arguments: ["capabilities": [["capability": name, "state": enabled]]],
            timeout: timeout
        )
    }

    /// Save device state to `fileURL` using `x-ignore-shared` (RAM is cloned via APFS CoW).
    func migrate(toFile fileURL: URL, timeout: TimeInterval = 2.0) throws {
        try setMigrateCapability("x-ignore-shared", enabled: true, timeout: min(timeout, 1.0))
        _ = try execute("migrate", arguments: ["uri": "file:\(fileURL.path)"], timeout: timeout)
        try waitForMigration(timeout: timeout, treatEOFAsCorruptSnapshot: false)
    }

    /// Restore device state from `fileURL` into a QEMU spawned with `-incoming defer`.
    /// Socket EOF / QEMU exit(1) during incoming migration is classified as `.corruptSnapshot`.
    func migrateIncoming(fromFile fileURL: URL, timeout: TimeInterval = 2.0) throws {
        do {
            try setMigrateCapability("x-ignore-shared", enabled: true, timeout: min(timeout, 1.0))
        } catch QMPError.closed {
            throw QMPError.corruptSnapshot("QEMU exited before migrate-set-capabilities")
        }
        _ = try execute(
            "migrate-incoming",
            arguments: ["uri": "file:\(fileURL.path)"],
            timeout: timeout,
            treatEOFAsCorruptSnapshot: true
        )
        try waitForMigration(timeout: timeout, treatEOFAsCorruptSnapshot: true)
    }

    private func waitForMigration(timeout: TimeInterval, treatEOFAsCorruptSnapshot: Bool) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 {
                throw QMPError.ioTimeout
            }
            let raw = try execute(
                "query-migrate",
                timeout: remaining,
                treatEOFAsCorruptSnapshot: treatEOFAsCorruptSnapshot
            )
            guard let dict = raw as? [String: Any],
                  let status = dict["status"] as? String else {
                throw QMPError.protocolError("query-migrate missing status")
            }
            switch status {
            case "completed":
                return
            case "failed", "cancelled":
                let desc = (dict["error-desc"] as? String) ?? status
                if treatEOFAsCorruptSnapshot {
                    throw QMPError.corruptSnapshot("migration \(status): \(desc)")
                }
                throw QMPError.remoteError("migration \(status): \(desc)")
            default:
                usleep(2000) // 2 ms poll
            }
        }
    }

    // MARK: Low-level POSIX I/O with poll() timeouts

    private func writeAll(_ data: Data, timeout: TimeInterval) throws {
        let deadline = Date().addingTimeInterval(timeout)
        var offset = 0
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            while offset < data.count {
                let remainingMs = Int32(max(1, min(60_000, Int(deadline.timeIntervalSinceNow * 1000))))
                if deadline.timeIntervalSinceNow <= 0 {
                    throw QMPError.ioTimeout
                }
                var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let pr = Darwin.poll(&pfd, 1, remainingMs)
                if pr == 0 { throw QMPError.ioTimeout }
                if pr < 0 {
                    if errno == EINTR { continue }
                    throw QMPError.closed
                }
                if (pfd.revents & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0 {
                    throw QMPError.closed
                }
                let n = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    throw QMPError.closed
                }
            }
        }
    }

    private func readJSONObject(timeout: TimeInterval) throws -> [String: Any] {
        let deadline = Date().addingTimeInterval(timeout)
        var chunk = [UInt8](repeating: 0, count: 4096)

        while true {
            if let nlIndex = readBuffer.firstIndex(of: 0x0A) {
                let lineData = readBuffer.subdata(in: readBuffer.startIndex..<nlIndex)
                readBuffer.removeSubrange(readBuffer.startIndex...nlIndex)
                if lineData.isEmpty { continue }
                guard let obj = try JSONSerialization.jsonObject(with: lineData, options: []) as? [String: Any] else {
                    throw QMPError.protocolError("QMP line is not a JSON object")
                }
                return obj
            }

            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 {
                throw QMPError.ioTimeout
            }
            let remainingMs = Int32(max(1, min(60_000, Int(remaining * 1000))))
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let pr = Darwin.poll(&pfd, 1, remainingMs)
            if pr == 0 { throw QMPError.ioTimeout }
            if pr < 0 {
                if errno == EINTR { continue }
                throw QMPError.closed
            }
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n > 0 {
                readBuffer.append(contentsOf: chunk[0..<n])
            } else if n == 0 {
                throw QMPError.closed
            } else if errno == EINTR {
                continue
            } else {
                throw QMPError.closed
            }
        }
    }
}

// MARK: - One-shot static QMP helpers (used by EmulatorControl / CapabilityRuntime)
extension EmulatorQMP {
    /// Gracefully ask QEMU to quit via QMP.
    static func quit(socketURL: URL, timeout: TimeInterval = 1.5) -> Bool {
        guard let result = runCommand(
            command: "quit",
            socketURL: socketURL,
            timeout: timeout,
            acceptCleanEOFOnCommand: true
        ) else {
            return false
        }
        return result.ok
    }

    /// Issue a hard machine reset (`system_reset`) via QMP.
    static func systemReset(socketURL: URL, timeout: TimeInterval = 3.0) -> Bool {
        runCommand(command: "system_reset", socketURL: socketURL, timeout: timeout)?.ok ?? false
    }

    /// Pause vCPUs (`stop`) via QMP.
    static func stop(socketURL: URL, timeout: TimeInterval = 2.0) -> Bool {
        runCommand(command: "stop", socketURL: socketURL, timeout: timeout)?.ok ?? false
    }

    /// Resume vCPUs (`cont`) via QMP.
    static func cont(socketURL: URL, timeout: TimeInterval = 2.0) -> Bool {
        runCommand(command: "cont", socketURL: socketURL, timeout: timeout)?.ok ?? false
    }

    /// Query QEMU run state (`"running"`, `"paused"`, etc.) via `query-status`.
    static func queryStatus(socketURL: URL, timeout: TimeInterval = 2.0) -> String? {
        guard let result = runCommand(command: "query-status", socketURL: socketURL, timeout: timeout),
              result.ok,
              let ret = result.payload as? [String: Any] else {
            return nil
        }
        return ret["status"] as? String
    }

    private struct CommandResult {
        let ok: Bool
        let payload: Any?
    }

    private static func runCommand(
        command: String,
        socketURL: URL,
        timeout: TimeInterval,
        acceptCleanEOFOnCommand: Bool = false
    ) -> CommandResult? {
        let clampedTimeout = max(0.05, timeout)
        let deadline = DispatchTime.now() + clampedTimeout

        let fd = connectNonBlocking(socketURL: socketURL, deadline: deadline)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var reader = LineReader(fd: fd)

        // 1. Read QMP banner greeting.
        guard let greeting = readJSONLine(reader: &reader, deadline: deadline),
              greeting["QMP"] != nil else {
            return nil
        }

        // 2. Enter QMP command mode.
        guard sendJSONLine(["execute": "qmp_capabilities"], fd: fd, deadline: deadline),
              let capsReply = readCommandReply(reader: &reader, deadline: deadline),
              capsReply["return"] != nil else {
            return nil
        }

        // 3. Execute target command.
        guard sendJSONLine(["execute": command], fd: fd, deadline: deadline) else {
            return nil
        }
        if let reply = readCommandReply(reader: &reader, deadline: deadline) {
            if let ret = reply["return"] {
                return CommandResult(ok: true, payload: ret)
            }
            return CommandResult(ok: false, payload: reply["error"])
        }
        if acceptCleanEOFOnCommand && reader.sawCleanEOF {
            return CommandResult(ok: true, payload: nil)
        }
        return nil
    }

    private static func connectNonBlocking(socketURL: URL, deadline: DispatchTime) -> Int32 {
        let pathBytes = Array(socketURL.path.utf8)
        var addr = sockaddr_un()
        let maxPathBytes = MemoryLayout.size(ofValue: addr.sun_path)
        guard !pathBytes.isEmpty, pathBytes.count < maxPathBytes else {
            return -1
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            for (idx, byte) in pathBytes.enumerated() {
                raw[idx] = byte
            }
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }

        _ = Darwin.fcntl(fd, F_SETFD, FD_CLOEXEC)
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        guard flags >= 0, Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            Darwin.close(fd)
            return -1
        }

        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if rc == 0 {
            return fd
        }
        if errno != EINPROGRESS && errno != EINTR {
            Darwin.close(fd)
            return -1
        }
        guard waitReady(fd: fd, events: Int16(POLLOUT), deadline: deadline) else {
            Darwin.close(fd)
            return -1
        }
        var sockErr: Int32 = 0
        var errLen = socklen_t(MemoryLayout<Int32>.size)
        if getsockopt(fd, SOL_SOCKET, SO_ERROR, &sockErr, &errLen) != 0 || sockErr != 0 {
            Darwin.close(fd)
            return -1
        }
        return fd
    }

    private static func waitReady(fd: Int32, events: Int16, deadline: DispatchTime) -> Bool {
        while true {
            let nowNs = DispatchTime.now().uptimeNanoseconds
            let endNs = deadline.uptimeNanoseconds
            if nowNs >= endNs { return false }
            let remMs = Int32(min((endNs - nowNs) / 1_000_000 + 1, UInt64(Int32.max)))
            var pfd = pollfd(fd: fd, events: events, revents: 0)
            let rc = Darwin.poll(&pfd, 1, remMs)
            if rc > 0 {
                let mask = events | Int16(POLLERR) | Int16(POLLHUP) | Int16(POLLNVAL)
                return (pfd.revents & mask) != 0
            }
            if rc == 0 { return false }
            if errno != EINTR { return false }
        }
    }

    private static func sendJSONLine(_ obj: [String: Any], fd: Int32, deadline: DispatchTime) -> Bool {
        guard var data = try? JSONSerialization.data(withJSONObject: obj) else { return false }
        data.append(0x0D)
        data.append(0x0A)
        return data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.send(fd, base.advanced(by: sent), raw.count - sent, 0)
                if n > 0 {
                    sent += n
                    continue
                }
                if n < 0 && errno == EINTR {
                    continue
                }
                if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    if !waitReady(fd: fd, events: Int16(POLLOUT), deadline: deadline) {
                        return false
                    }
                    continue
                }
                return false
            }
            return true
        }
    }

    private static func readCommandReply(reader: inout LineReader, deadline: DispatchTime) -> [String: Any]? {
        while let dict = readJSONLine(reader: &reader, deadline: deadline) {
            if dict["return"] != nil || dict["error"] != nil {
                return dict
            }
            // Skip asynchronous QMP event lines while waiting for our command response.
        }
        return nil
    }

    private static func readJSONLine(reader: inout LineReader, deadline: DispatchTime) -> [String: Any]? {
        guard let lineData = reader.readLine(deadline: deadline) else { return nil }
        return try? JSONSerialization.jsonObject(with: lineData) as? [String: Any]
    }

    private struct LineReader {
        let fd: Int32
        var buffer = Data()
        var sawCleanEOF = false

        mutating func readLine(deadline: DispatchTime) -> Data? {
            var tmp = [UInt8](repeating: 0, count: 4096)
            while true {
                if let nl = buffer.firstIndex(of: 0x0A) {
                    let line = Data(buffer[..<nl])
                    buffer.removeSubrange(...nl)
                    return line
                }
                if buffer.count > 256 * 1024 {
                    return nil
                }
                let n = Darwin.recv(fd, &tmp, tmp.count, 0)
                if n > 0 {
                    buffer.append(contentsOf: tmp[0..<n])
                    continue
                }
                if n == 0 {
                    sawCleanEOF = true
                    return nil
                }
                if errno == EINTR {
                    continue
                }
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    if !EmulatorQMP.waitReady(fd: fd, events: Int16(POLLIN), deadline: deadline) {
                        return nil
                    }
                    continue
                }
                return nil
            }
        }
    }
}
