// A made-up Inkling server on a loopback port, for MacLocalChatHost and MacChatHost: it hands each request to the
// test, which answers as the real one would (a streamed reply, an error, nothing at all).
import Foundation

/// One request the made-up server got, and the socket to answer on.
final class Call {
    let fd: Int32
    let path: String
    let body: [String: Any]
    init(fd: Int32, path: String, body: [String: Any]) { self.fd = fd; self.path = path; self.body = body }

    func write(_ text: String) { _ = text.withCString { send(fd, $0, strlen($0), 0) } }
    func head(_ status: Int = 200, type: String = "text/event-stream") {
        write("HTTP/1.1 \(status) X\r\nContent-Type: \(type)\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n")
    }
    /// one chunk of the body
    func chunk(_ text: String) { write(String(text.utf8.count, radix: 16) + "\r\n" + text + "\r\n") }
    func piece(_ words: String) {
        let data = try! JSONSerialization.data(withJSONObject: ["choices": [["delta": ["content": words]]]])
        chunk("data: " + String(decoding: data, as: UTF8.self) + "\n\n")
    }
    /// the body ends as it should
    func end() { write("0\r\n\r\n"); close(fd) }
    /// the server goes away in the middle
    func drop() { close(fd) }
    func json(_ status: Int, _ object: [String: Any]) {
        let data = String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        write("HTTP/1.1 \(status) X\r\nContent-Type: application/json\r\nContent-Length: \(data.utf8.count)\r\nConnection: close\r\n\r\n" + data)
        close(fd)
    }
}

/// A loopback server that hands each request to the test.
final class FakeInkling {
    let port: Int
    private let listener: Int32
    private let lock = NSLock()
    private var handler: (Call) -> Void = { $0.json(404, [:]) }
    private var seen: [Call] = []

    init() {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        self.listener = listener
        var yes: Int32 = 1
        setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        _ = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        listen(listener, 16)
        var bound = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &length) } }
        port = Int(UInt16(bigEndian: bound.sin_port))
        Thread.detachNewThread { [weak self] in
            while true {
                let fd = accept(listener, nil, nil)
                if fd < 0 { return }
                var on: Int32 = 1
                setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                Thread.detachNewThread { self?.serve(fd) }
            }
        }
    }

    func on(_ handler: @escaping (Call) -> Void) { lock.lock(); self.handler = handler; seen = []; lock.unlock() }
    /// the chat requests got since `on`
    var calls: [Call] { lock.lock(); defer { lock.unlock() }; return seen.filter { $0.path.hasSuffix("/chat/completions") } }
    func stop() { close(listener) }

    private func serve(_ fd: Int32) {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        var bodyStart: Int?
        var length = 0
        while true {
            let n = recv(fd, &buffer, buffer.count, 0)
            if n <= 0 { close(fd); return }
            data.append(contentsOf: buffer[0..<n])
            if bodyStart == nil, let range = data.range(of: Data("\r\n\r\n".utf8)) {
                bodyStart = range.upperBound
                let head = String(decoding: data[..<range.lowerBound], as: UTF8.self)
                for line in head.split(separator: "\r\n") where line.lowercased().hasPrefix("content-length:") {
                    length = Int(line.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) ?? 0
                }
            }
            if let bodyStart, data.count >= bodyStart + length { break }
        }
        let head = String(decoding: data[..<bodyStart!], as: UTF8.self)
        let path = head.split(separator: " ").dropFirst().first.map(String.init) ?? ""
        let body = (try? JSONSerialization.jsonObject(with: data[bodyStart!...])) as? [String: Any] ?? [:]
        let call = Call(fd: fd, path: path, body: body)
        // as the real engine (nano): greedy only, anything but temperature 0 is refused
        if path.hasSuffix("/chat/completions"), let t = body["temperature"] as? Double, t != 0 {
            call.json(400, ["error": ["message": "native greedy inference requires temperature=0"]])
            return
        }
        lock.lock()
        seen.append(call)
        let handler = self.handler
        lock.unlock()
        handler(call)
    }
}
