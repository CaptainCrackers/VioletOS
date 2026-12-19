// One phone, through the relay: the pairing handshake after a QR scan (the
// phone's code read by this Mac's camera, or this Mac's code read by the
// phone's), then sessions in the pair's room whenever both are online, moved
// to a direct UDP path when one opens (docs/agent-protocol.md).
import CryptoKit
import Foundation

protocol PhoneRelay: AnyObject {
    func send(_ data: Data)
    func stop()
    func flushNow()
}
extension PhoneRelay {
    func flushNow() {}
}
extension RelayLink: PhoneRelay {}

final class PhoneLink {
    static let emulatorRelay = "http://agent-relay.violet"
    typealias OpenRelay = (String, Data, @escaping (RelayLink.Event) -> Void) -> PhoneRelay?
    enum Event {
        case relay(Bool)
        case paired(PairedPhone)
        case online(Bool)
        case json([String: Any])
        case mic(Data)
        case dictationAudio(UInt32, Data)
        case shield(Data)
        /// A piece of an image for an app's request to the model (0x40, AppModel.swift `part`).
        case appImage(Data)
        /// A binary chunk for Phone Twin `twin_fetch` (0x41: req_id u32 LE || offset u32 LE || bytes).
        case twinChunk(UInt32, UInt32, Data)
        case note(String)
        /// The direct path opened (its address) or closed (nil).
        case direct(String?)
    }

    private let identity: Curve25519.Signing.PrivateKey
    private let onEvent: (Event) -> Void
    private let openRelay: OpenRelay
    private var relay: PhoneRelay?
    private var relayGeneration = UUID()
    private var room = Data()
    private var session: Session?
    /// The key of the offer `session` came from.
    private var answered: Data?
    private var pairing: Invitation?
    /// Showing our own code: its secret and relay.
    private var inviting: (secret: Data, relay: String)?
    /// Paired in this room: the phone, and the secret our answers prove (none for our own code).
    private var settled: (phone: Data, secret: Data?)?
    private var direct: DirectPath?
    private(set) var phone: PairedPhone?
    var localRelayPort: UInt16?

    var online: Bool { session != nil }

    init(identity: Curve25519.Signing.PrivateKey, openRelay: @escaping OpenRelay = {
        RelayLink(relay: $0, room: $1, role: "mac", onEvent: $2)
    }, onEvent: @escaping (Event) -> Void) {
        self.openRelay = openRelay
        self.identity = identity
        self.onEvent = onEvent
    }

    private var macKey: Data { identity.publicKey.rawRepresentation }

    /// Meet a paired phone in its room.
    func connect(_ p: PairedPhone) {
        stop()
        phone = p
        pairing = nil
        guard let key = Data(hex: p.key) else { return }
        room = sessionRoom(phone: key, mac: macKey)
        open(p.relay)
    }

    /// Pair with the phone whose code was scanned.
    func pair(_ inv: Invitation) {
        stop()
        phone = nil
        inviting = nil
        pairing = inv
        room = pairingRoom(inv.secret)
        open(inv.relay)
    }

    /// Show a one-time code for the phone's camera and wait in its room.
    func invite(relay: String, name: String) -> String {
        stop()
        phone = nil
        pairing = nil
        let secret = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        inviting = (secret, relay)
        room = pairingRoom(secret)
        open(relay)
        return Invitation.macCode(relay: relay, macKey: macKey, secret: secret, name: name)
    }

    private func open(_ given: String) {
        // VIOLET_AGENT_RELAY_MAP="FROM=TO" reaches a relay the phone names differently (tests).
        var relayURL = given
        if given == Self.emulatorRelay {
            guard let localRelayPort else { return }
            relayURL = "http://127.0.0.1:\(localRelayPort)"
        }
        if let map = ProcessInfo.processInfo.environment["VIOLET_AGENT_RELAY_MAP"], let eq = map.firstIndex(of: "=") {
            let from = String(map[..<eq]), to = String(map[map.index(after: eq)...])
            if relayURL.hasPrefix(from) { relayURL = to + relayURL.dropFirst(from.count) }
        }
        guard let address = URLComponents(string: relayURL),
              let scheme = address.scheme?.lowercased(), ["http", "https", "ws", "wss"].contains(scheme),
              let host = address.host, !host.isEmpty, address.user == nil, address.password == nil,
              address.fragment == nil else {
            onEvent(.relay(false))
            return
        }
        let generation = UUID()
        relayGeneration = generation
        relay = openRelay(relayURL, room) { [weak self] event in
            guard let self, self.relayGeneration == generation else { return }
            self.on(event)
        }
        if relay == nil { onEvent(.relay(false)) }
    }

    func stop() {
        relayGeneration = UUID()
        pairing = nil
        inviting = nil
        settled = nil
        relay?.stop()
        relay = nil
        session = nil
        stopDirect()
        onEvent(.online(false))
    }

    /// Stop showing our code (the sheet closed without a phone).
    func cancelInvite() {
        guard inviting != nil else { return }
        stop()
        inviting = nil
    }


    private func on(_ e: RelayLink.Event) {
        switch e {
        case .connected:
            onEvent(.relay(true))
        case .peerUp:
            break // the phone leads the handshake; its HELLO follows
        case .peerDown:
            onEvent(.note("relay: the phone left"))
            session = nil
            stopDirect()
            onEvent(.online(false))
        case .lost(let why):
            onEvent(.note("relay: \(why)"))
            session = nil
            stopDirect()
            onEvent(.relay(false))
            onEvent(.online(false))
        case .message(let m):
            if m.first == Wire.hello { onHello(m) } else if let s = session, let p = s.open(m) { onRecord(p) } else { dropped += 1 }
        }
    }

    private func onHello(_ m: Data) {
        guard let h = Hello(m, room: room), h.role == Wire.phone else { return }
        if let done = settled {
            // The phone offers again until an answer to its latest offer reaches it: without one
            // it goes on showing its code while this Mac already counts it as paired.
            guard h.mode == Wire.pairing, h.ed == done.phone else { return }
            relay?.send(Offer(identity: identity, role: Wire.mac, mode: Wire.pairing, room: room,
                              secret: done.secret, answering: h.x).message)
            return
        }
        if let inv = inviting {
            // Our code: the phone proves it read the secret; its key is new to us.
            guard h.mode == Wire.pairing, proofOK(secret: inv.secret, hello: h) else {
                NSLog("Violet Agent: a phone in our pairing room without the code's secret")
                return
            }
            let o = Offer(identity: identity, role: Wire.mac, mode: Wire.pairing, room: room, answering: h.x)
            relay?.send(o.message)
            guard Session(ours: o, theirs: h, role: Wire.mac, room: room, phone: h.ed, mac: macKey) != nil else { return }
            let name = inv.relay == Self.emulatorRelay ? "VioletOS emulator" : PairedPhone.defaultHandsetName
            let p = PairedPhone(key: h.ed.hex, name: name, relay: inv.relay)
            inviting = nil
            settled = (h.ed, nil)
            onEvent(.note(inv.relay == Self.emulatorRelay ? "paired with the local emulator" : "paired: the phone read this Mac's code"))
            onEvent(.paired(p))
            return
        }
        if let inv = pairing {
            guard h.mode == Wire.pairing, h.ed == inv.phoneKey else {
                NSLog("Violet Agent: the phone in the pairing room is not the one in the code")
                return
            }
        } else {
            guard h.mode == Wire.session, let p = phone, h.ed == Data(hex: p.key) else { return }
        }
        // The relay can deliver one offer twice. The phone holds what the first answer made and ignores another.
        if session != nil, h.x == answered { return }
        // Answer every new offer; the phone completes only with the answer to its latest.
        let o = Offer(identity: identity, role: Wire.mac, mode: pairing != nil ? Wire.pairing : Wire.session, room: room,
                      secret: pairing?.secret, answering: h.x)
        relay?.send(o.message)
        guard let s = Session(ours: o, theirs: h, role: Wire.mac, room: room, phone: h.ed, mac: macKey) else { return }
        if let inv = pairing {
            pairing = nil
            settled = (h.ed, inv.secret)
            let p = PairedPhone(key: inv.phoneKey.hex, name: PairedPhone.normalizedName(inv.name), relay: inv.relay)
            onEvent(.paired(p))
            return
        }
        // The phone offers again only once its side of the old connection is gone (it restarted, or changed networks),
        // and the relay does not always say so. What belonged to that connection ends here.
        if session != nil {
            session = nil
            bulkQueue = []
            stopDirect()
            onEvent(.online(false))
        }
        session = s
        answered = h.x
        bulkQueue = []
        stopDirect()
        onEvent(.online(true))
    }

    // MARK: the direct path

    private var stunServers: [String] {
        switch ProcessInfo.processInfo.environment["VIOLET_AGENT_STUN"] ?? "" {
        case "": return DirectPath.stunServers
        case "off": return []
        case let s: return [s]
        }
    }

    private func stopDirect() {
        if direct != nil { onEvent(.direct(nil)) }
        direct?.stop()
        direct = nil
    }

    /// The phone's key and candidates: answer with ours and probe. Or its word
    /// that the path failed on its side.
    private func onDirect(_ o: [String: Any]) {
        if let why = o["down"] as? String {
            onEvent(.note("direct: the phone gave up on the path: \(why)"))
            for m in direct?.stop() ?? [] { relay?.send(m) }
            if direct != nil { onEvent(.direct(nil)) }
            direct = nil
            return
        }
        guard let keyHex = o["key"] as? String, let key = Data(hex: keyHex), key.count == 32 else { return }
        let cands = (o["cands"] as? [String]) ?? []
        stopDirect()
        if CommandLine.arguments.contains("--no-direct") {
            send(["t": "direct", "down": "the Mac has the direct path off"])
            return
        }
        onEvent(.note("direct: the phone's candidates \(cands.joined(separator: " "))"))
        direct = DirectPath(key: key, peers: cands, stun: stunServers) { [weak self] e in self?.onDirectEvent(e) }
        direct?.onRoom = { [weak self] in self?.pumpBulk() }
        if direct == nil { send(["t": "direct", "down": "no UDP socket on the Mac"]) }
    }

    private func onDirectEvent(_ e: DirectPath.Event) {
        switch e {
        case .gathered(let cands):
            onEvent(.note("direct: our candidates \(cands.joined(separator: " "))"))
            send(["t": "direct", "cands": cands])
        case .open(let addr):
            onEvent(.note("direct: open to \(addr); the relay stands by"))
            onEvent(.direct(addr))
        case .message(let m):
            on(.message(m))
        case .down(let why, let left):
            direct = nil
            onEvent(.note("direct: \(why); using the relay"))
            onEvent(.direct(nil))
            for m in left { relay?.send(m) }
            send(["t": "direct", "down": why])
            pumpBulk()
        }
    }

    private var kinds: [UInt8: Int] = [:]
    private var kindsSince = Date()
    private var dropped = 0

    private func onRecord(_ p: Data) {
        guard let kind = p.first else { return }
        kinds[kind, default: 0] += 1
        if Date().timeIntervalSince(kindsSince) > 15 {
            onEvent(.note("records from the phone in 15 s: " + kinds.sorted { $0.key < $1.key }.map { String(format: "%02x×%d", $0.key, $0.value) }.joined(separator: " ") + ", undecryptable \(dropped)"))
            if let d = direct, d.isOpen { onEvent(.note(d.takeStats() + ", \(bulkQueue.count) bulk records held")) }
            kinds = [:]
            dropped = 0
            kindsSince = Date()
        }
        let body = p.dropFirst()
        switch kind {
        case 0x10:
            if let o = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                if o["t"] as? String == "direct" { onDirect(o) } else { onEvent(.json(o)) }
            }
        case 0x25 where body.count > 4 && body.count <= 4100 && body.count.isMultiple(of: 2):
            let id = body.prefix(4).enumerated().reduce(UInt32(0)) { $0 | UInt32($1.element) << (8 * $1.offset) }
            onEvent(.dictationAudio(id, Data(body.dropFirst(4))))
        case 0x20:
            onEvent(.mic(Data(body)))
        case 0x31 where body.count <= 1900:
            onEvent(.shield(Data(body)))
        case 0x40 where body.count <= 16 * 1024:
            onEvent(.appImage(Data(body)))
        case 0x41 where body.count >= 8 && body.count <= 16 * 1024:
            let reqID = body.prefix(4).enumerated().reduce(UInt32(0)) { $0 | UInt32($1.element) << (8 * $1.offset) }
            let offset = body.dropFirst(4).prefix(4).enumerated().reduce(UInt32(0)) { $0 | UInt32($1.element) << (8 * $1.offset) }
            onEvent(.twinChunk(reqID, offset, Data(body.dropFirst(8))))
        case 0x22:
            // µ-law (G.711) at 16 kHz.
            var out = Data(capacity: body.count * 2)
            for u in body {
                let x = ~u
                let sign = x & 0x80, exp = Int((x >> 4) & 7), mant = Int(x & 0x0f)
                var v = ((mant << 3) + 0x84) << exp
                v -= 0x84
                let s = Int16(sign != 0 ? -v : v)
                withUnsafeBytes(of: s.littleEndian) { out.append(contentsOf: $0) }
            }
            onEvent(.mic(out))
        case 0x23:
            // Silence the phone did not send: this many samples.
            let n = body.count >= 4 ? Int(body[body.startIndex]) | Int(body[body.startIndex + 1]) << 8 | Int(body[body.startIndex + 2]) << 16 | Int(body[body.startIndex + 3]) << 24 : 0
            if n > 0 && n <= 160000 { onEvent(.mic(Data(count: n * 2))) }
        default:
            break
        }
    }

    /// Send a record. A bulk record (an app or a song) waits here, unsealed,
    /// until the direct path has room, so speech and stops never queue behind
    /// megabytes: the phone takes records in order, and sealing fixes that
    /// order (it keeps only a 64-record replay window).
    func send(kind: UInt8, _ body: Data, bulk: Bool = false) {
        guard session != nil else { return }
        var plain = Data([kind])
        plain.append(body)
        if bulk {
            bulkQueue.append(plain)
            pumpBulk()
        } else {
            sendNow(plain)
        }
    }

    func send(_ json: [String: Any], bulk: Bool = false) {
        guard let d = try? JSONSerialization.data(withJSONObject: json) else { return }
        send(kind: 0x10, d, bulk: bulk)
        if direct?.isOpen != true, let kind = json["t"] as? String, kind == "glass_resp" || kind == "glass_end" {
            relay?.flushNow()
        }
    }

    private var bulkQueue: [Data] = []

    /// Forget bulk records that have not left yet.
    func dropBulk(_ unwanted: (_ kind: UInt8, _ body: Data) -> Bool) {
        bulkQueue.removeAll { unwanted($0.first ?? 0, $0.dropFirst()) }
    }

    /// Forget what has not left yet of one stream sent in a row: from its first record (or the front, once that
    /// left) through its last. Nothing goes unless its last record still waits. True when something went.
    @discardableResult
    func dropBulkRun(from first: (_ kind: UInt8, _ body: Data) -> Bool, through last: (_ kind: UInt8, _ body: Data) -> Bool) -> Bool {
        guard let end = bulkQueue.lastIndex(where: { last($0.first ?? 0, $0.dropFirst()) }) else { return false }
        let start = bulkQueue[...end].lastIndex(where: { first($0.first ?? 0, $0.dropFirst()) }) ?? bulkQueue.startIndex
        bulkQueue.removeSubrange(start...end)
        return true
    }

    private func sendNow(_ plain: Data) {
        guard let s = session else { return }
        let sealed = s.seal(plain)
        if let d = direct, d.isOpen { d.send(sealed) } else { relay?.send(sealed) }
    }

    /// Bulk records go out one at a time while the direct path has room
    /// (all at once to the relay).
    private func pumpBulk() {
        guard session != nil else { return bulkQueue = [] }
        while !bulkQueue.isEmpty {
            if let d = direct, d.isOpen, !d.hasRoom { return }
            sendNow(bulkQueue.removeFirst())
        }
    }
}
