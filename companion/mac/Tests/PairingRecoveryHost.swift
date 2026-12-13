// Production PhoneLink and cryptography with an in-memory relay. No Keychain or sockets.
import CryptoKit
import Foundation

private final class RecoveryRelay: PhoneRelay {
    var outgoing: [Data] = []
    var stopped = false
    let receive: (RelayLink.Event) -> Void
    init(_ receive: @escaping (RelayLink.Event) -> Void) { self.receive = receive }
    func send(_ data: Data) { outgoing.append(data) }
    func stop() { stopped = true }
}
private struct Failure: Error { let message: String }
private func check(_ value: @autoclosure () -> Bool, _ message: String) throws {
    if !value() { throw Failure(message: message) }
}

@main enum PairingRecoveryHost {
    static func main() throws {
        let mac = Curve25519.Signing.PrivateKey()
        let phone = Curve25519.Signing.PrivateKey()
        let stranger = Curve25519.Signing.PrivateKey()
        var relays: [RecoveryRelay] = []
        var paired: [PairedPhone] = []
        var online: [Bool] = []
        var records: [String] = []
        let open: PhoneLink.OpenRelay = { _, _, receive in
            let relay = RecoveryRelay(receive)
            relays.append(relay)
            return relay
        }
        let events: (PhoneLink.Event) -> Void = {
            switch $0 {
            case .paired(let p): paired.append(p)
            case .online(let up): online.append(up)
            case .json(let o): records.append(o["t"] as? String ?? "")
            default: break
            }
        }
        let link = PhoneLink(identity: mac, openRelay: open, onEvent: events)
        let invite = Invitation(link.invite(relay: "https://example.test", name: "Test Mac"))!
        let room = pairingRoom(invite.secret)
        let first = relays.last!
        // A valid signature alone cannot prove the phone read the Mac's one-time code.
        first.receive(.message(Offer(identity: phone, role: Wire.phone, mode: Wire.pairing,
                                     room: room, secret: Data(repeating: 7, count: 32), answering: Data(count: 32)).message))
        try check(paired.isEmpty && first.outgoing.isEmpty, "Wrong QR proof was accepted")
        first.receive(.message(Data([Wire.hello, 1, 2])))
        try check(paired.isEmpty, "Malformed handshake was accepted")
        let valid = Offer(identity: phone, role: Wire.phone, mode: Wire.pairing,
                          room: room, secret: invite.secret, answering: Data(count: 32))
        first.receive(.message(valid.message))
        try check(paired.count == 1 && paired[0].key == phone.publicKey.rawRepresentation.hex,
                  "Mac-code pairing failed")
        let answer = Hello(first.outgoing.last!, room: room)!
        try check(answer.ed == mac.publicKey.rawRepresentation && answer.answer == valid.x,
                  "Pairing answer did not authenticate the existing Mac identity")
        // That answer may be lost or late: the phone offers again, and only its latest offer counts.
        let again = { (key: Curve25519.Signing.PrivateKey, room: Data, secret: Data?) in
            Offer(identity: key, role: Wire.phone, mode: Wire.pairing, room: room, secret: secret, answering: Data(count: 32))
        }
        let later = again(phone, room, invite.secret)
        first.receive(.message(later.message))
        try check(first.outgoing.count == 2 && Hello(first.outgoing[1], room: room)?.answer == later.x,
                  "A phone our answer did not reach was left waiting")
        first.receive(.message(again(stranger, room, invite.secret).message))
        try check(first.outgoing.count == 2 && paired.count == 1, "A paired room answered another phone or paired twice")
        link.stop()

        // The Mac scans a phone code, rejects other identities, and recovers after a relay failure.
        let secret = Data(repeating: 42, count: 32)
        let phoneCode = Invitation.macCode(relay: "https://example.test", macKey: phone.publicKey.rawRepresentation,
                                          secret: secret, name: "Phone").replacingOccurrences(of: "&o=m", with: "")
        let scanned = Invitation(phoneCode)!
        link.pair(scanned)
        let scanRoom = pairingRoom(secret), old = relays.last!
        old.receive(.message(Offer(identity: stranger, role: Wire.phone, mode: Wire.pairing,
                                  room: scanRoom, answering: Data(count: 32)).message))
        try check(paired.count == 1 && old.outgoing.isEmpty, "A different phone identity was accepted")
        old.receive(.lost("offline"))
        try check(!link.online && online.last == false, "Network failure left a live session")
        link.pair(scanned)
        let retry = relays.last!
        try check(old.stopped && retry !== old, "Retry did not retire the previous relay")
        let scanOffer = Offer(identity: phone, role: Wire.phone, mode: Wire.pairing,
                              room: scanRoom, answering: Data(count: 32))
        // Same room after retry makes generation checking necessary, even though signatures are valid.
        old.receive(.message(scanOffer.message))
        try check(paired.count == 1 && retry.outgoing.isEmpty,
                  "A retired relay completed a new pairing attempt")
        retry.receive(.message(scanOffer.message))
        try check(paired.count == 2, "Phone-code retry failed")
        let scanAnswer = Hello(retry.outgoing.last!, room: scanRoom)!
        try check(proofOK(secret: secret, hello: scanAnswer), "Scan response lost QR-secret authentication")
        let repeated = again(phone, scanRoom, nil)
        retry.receive(.message(repeated.message))
        let scanAgain = Hello(retry.outgoing.last!, room: scanRoom)!
        try check(scanAgain.answer == repeated.x && proofOK(secret: secret, hello: scanAgain) && paired.count == 2,
                  "A scanned phone our answer did not reach was left waiting")
        link.stop()
        retry.receive(.message(again(phone, scanRoom, nil).message))
        try check(retry.outgoing.count == 2, "A stopped link still answered")

        // Closing a shown QR must invalidate callbacks immediately.
        let cancelled = Invitation(link.invite(relay: "https://example.test", name: "Test Mac"))!
        let cancelledRelay = relays.last!
        link.stop()
        cancelledRelay.receive(.message(Offer(identity: phone, role: Wire.phone, mode: Wire.pairing,
                                              room: pairingRoom(cancelled.secret), secret: cancelled.secret,
                                              answering: Data(count: 32)).message))
        try check(paired.count == 2, "A stopped QR invitation still paired a phone")

        // Restore persisted identity and pairing into a new link, then exchange authenticated records.
        let saved = Saved(seed: mac.rawRepresentation.hex, phones: [paired.last!])
        let restored = try JSONDecoder().decode(Saved.self, from: JSONEncoder().encode(saved))
        let restoredIdentity = Store.identity(restored)
        try check(restoredIdentity.publicKey.rawRepresentation == mac.publicKey.rawRepresentation,
                  "Relaunch changed the existing identity")
        let resumed = PhoneLink(identity: restoredIdentity, openRelay: open, onEvent: events)
        resumed.connect(restored.phones[0])
        let relay = relays.last!, sessionRoom = sessionRoom(phone: phone.publicKey.rawRepresentation,
                                                           mac: mac.publicKey.rawRepresentation)
        let sessionOffer = Offer(identity: phone, role: Wire.phone, mode: Wire.session,
                                 room: sessionRoom, answering: Data(count: 32))
        relay.receive(.message(sessionOffer.message))
        let sessionAnswer = Hello(relay.outgoing.removeFirst(), room: sessionRoom)!
        let session = Session(ours: sessionOffer, theirs: sessionAnswer, role: Wire.phone,
                              room: sessionRoom, phone: phone.publicKey.rawRepresentation,
                              mac: mac.publicKey.rawRepresentation)!
        try check(resumed.online, "Saved pairing failed to reconnect")
        relay.receive(.message(session.seal(Data([0x10]) + Data(#"{"t":"restored"}"#.utf8))))
        try check(records == ["restored"], "Reconnected session could not authenticate phone records")
        relay.receive(.lost("offline"))
        try check(!resumed.online, "Disconnect retained a live session")
        // The existing relay may reconnect automatically without rescanning or changing identity.
        relay.receive(.connected)
        let reconnectOffer = Offer(identity: phone, role: Wire.phone, mode: Wire.session,
                                   room: sessionRoom, answering: Data(count: 32))
        relay.receive(.message(reconnectOffer.message))
        try check(resumed.online && paired.count == 2, "Trusted automatic reconnect required new pairing")
        // A phone that restarts takes its place in the room before the relay misses it: nobody says it was gone.
        online = []
        let restarted = Offer(identity: phone, role: Wire.phone, mode: Wire.session,
                              room: sessionRoom, answering: Data(count: 32))
        relay.receive(.message(restarted.message))
        try check(online == [false, true] && resumed.online, "What belonged to the replaced connection was kept for the new one")
        // The relay delivers the same offer again: the session that came of it stays.
        let sent = relay.outgoing.count
        relay.receive(.message(restarted.message))
        try check(online == [false, true] && resumed.online && relay.outgoing.count == sent, "A repeated offer replaced a working session")
        resumed.stop()
        var invalidRelayStates: [Bool] = []
        let invalid = PhoneLink(identity: mac, openRelay: { _, _, _ in nil }) {
            if case .relay(let up) = $0 { invalidRelayStates.append(up) }
        }
        invalid.pair(scanned)
        try check(invalidRelayStates == [false], "Invalid relay did not produce an actionable failure")
        invalid.stop()
        for endpoint in ["", "%%%", "file:///tmp/relay", "https://", "https://user:password@example.test", "https://example.test/#fragment"] {
            let code = Invitation.macCode(relay: endpoint, macKey: phone.publicKey.rawRepresentation,
                                          secret: secret, name: "Phone").replacingOccurrences(of: "&o=m", with: "")
            let badInvitation = Invitation(code)!
            var opened = false
            var rejected = false
            let bad = PhoneLink(identity: mac, openRelay: { _, _, _ in opened = true; return nil }) {
                if case .relay(false) = $0 { rejected = true }
            }
            bad.pair(badInvitation)
            try check(!opened && rejected, "Malformed or unsupported relay was opened")
            bad.stop()
        }
        print("Pairing recovery passed: both QR directions, bad proofs and identities, malformed input, network retry, cancellation, stale callbacks, persisted identity and trusted reconnect")
    }
}
