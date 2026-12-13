// Sends a signed system to the phone, which asks for it piece by piece (docs/agent-protocol.md,
// "A system from the Mac"): `os_install` describes it, each `os_need` is answered with records
// of kind 0x34 from the file on disk. The phone decides everything, after its owner said yes
// there; this side only answers, starts again on a new link, and gives up in time.
import Foundation

/// What a phone's hello says about taking a system from this Mac.
struct OwnerOSPhone: Equatable {
    var board = ""
    var accepts = false
    var version: Int?
    var slotSectors: Int?
    /// It can run a system for one start only, and go back at the next ("Try it first").
    var tries = false

    init(hello o: [String: Any]) {
        board = o["board"] as? String ?? ""
        accepts = o["owner_os"] as? Int == 1
        version = (o["system_version"] as? Int).flatMap { $0 > 0 ? $0 : nil }
        slotSectors = o["slot_sectors"] as? Int
        tries = o["owner_try"] as? Int == 1
    }

    /// Why it cannot take one; nil when it can.
    var refusal: String? {
        if board != "fogona" { return "This phone can’t take a whole system from your Mac. Only the Moto G Play 2024 can." }
        if !accepts || version == nil { return "Update VioletOS on your phone first. The version on it can’t take a system from your Mac." }
        return nil
    }

    /// The last sector of the slot holds the manifest.
    func refusal(size: Int) -> String? {
        guard let slotSectors, size / 512 > slotSectors - 1 else { return nil }
        return "The system is too big for your phone: \(Self.megabytes(size)), and there is room for \(Self.megabytes(max(0, slotSectors - 1) * 512))."
    }

    private static func megabytes(_ bytes: Int) -> String { String(format: "%.1f MB", Double(bytes) / 1_000_000) }
}

final class OwnerOSTransfer {
    /// Everything a new link, or this app after a restart, needs to go on.
    struct Install: Codable, Equatable {
        let offerID: String
        let phoneKey: String
        let title: String
        let macName: String
        let size: Int
        let manifest: String
        let keyCode: String
        let warnings: [String]
        let file: URL
        /// When the phone was last linked.
        var seen: Date
    }

    enum End: Equatable {
        /// Not told to the phone: `offer_status` "failed" ends it there, and keeps the reason on its card.
        case failed(String)
        case cancelledOnPhone
    }

    static let kind: UInt8 = 0x34
    /// The phone has at most this much asked for and not written.
    static let window = 256 * 1024
    /// How long the phone keeps what it wrote without this Mac.
    static let away: TimeInterval = 600
    /// The phone speaks at least this often while linked: locked, it waits 10 minutes to ask its
    /// owner, then 2 for the answer. It ends a transfer that stalls by itself.
    static let silence: TimeInterval = 900

    private(set) var install: Install
    private let piece: Int
    private let file: FileHandle
    private let now: () -> Date
    private let sendJSON: ([String: Any]) -> Bool
    private let sendPiece: (_ offset: Int, _ bytes: Data) -> Void
    private let dropPieces: (Range<Int>) -> Void
    private let ended: (End) -> Void
    private var linked = false
    private var heard: Date
    private(set) var isOver = false

    /// `sendPiece` queues one record; `dropPieces` takes back those still queued in a range of offsets.
    init(_ install: Install, piece: Int, now: @escaping () -> Date = Date.init,
         sendJSON: @escaping ([String: Any]) -> Bool,
         sendPiece: @escaping (_ offset: Int, _ bytes: Data) -> Void,
         dropPieces: @escaping (Range<Int>) -> Void,
         ended: @escaping (End) -> Void) throws {
        file = try FileHandle(forReadingFrom: install.file)
        self.install = install
        self.piece = piece
        self.now = now
        self.sendJSON = sendJSON
        self.sendPiece = sendPiece
        self.dropPieces = dropPieces
        self.ended = ended
        heard = install.seen
    }

    deinit { try? file.close() }

    /// The phone is there and has said hello: describe the system, for the first time or again
    /// (it goes on from the last piece it wrote).
    func linkUp() {
        guard !isOver, !linked else { return }
        linked = sendJSON([
            "t": "os_install", "offer_id": install.offerID, "title": install.title, "mac_name": install.macName,
            "size": install.size, "manifest": install.manifest,
        ])
        if linked {
            heard = now()
            install.seen = heard
        }
    }

    /// The link went, or began again: what was asked for on it is gone.
    func linkDown() { linked = false }

    /// Any word from the phone about this offer.
    func receive(_ o: [String: Any]) {
        guard !isOver, o["offer_id"] as? String == install.offerID else { return }
        heard = now()
        switch o["t"] as? String {
        case "os_need": answer(offset: o["offset"] as? Int ?? -1, count: o["len"] as? Int ?? 0)
        case "os_cancel": end(.cancelledOnPhone)
        default: break
        }
    }

    /// Call every few seconds.
    func tick() {
        guard !isOver else { return }
        if linked {
            install.seen = now()
            if now().timeIntervalSince(heard) > Self.silence { fail("Your phone stopped answering. Send it again.") }
        } else if now().timeIntervalSince(install.seen) > Self.away {
            fail("Your phone was out of reach for too long. Send it again.")
        }
    }

    func fail(_ why: String) {
        guard !isOver else { return }
        end(.failed(why))
    }

    /// Stop without a word to the owner of this or to the phone: the caller knows why, and PromotionService tells it.
    func cancel() {
        guard !isOver else { return }
        isOver = true
        dropPieces(0..<install.size)
    }

    private func end(_ how: End) {
        cancel()
        ended(how)
    }

    private func answer(offset: Int, count: Int) {
        guard linked, offset >= 0, offset < install.size, count > 0 else { return }
        let end = offset + min(count, Self.window, install.size - offset)
        // Asked again after a stall: not twice in the queue.
        dropPieces(offset..<end)
        do {
            try file.seek(toOffset: UInt64(offset))
            var at = offset
            while at < end {
                guard let bytes = try file.read(upToCount: min(piece, end - at)), !bytes.isEmpty else {
                    return fail("The system’s file on this Mac is gone. Send it again.")
                }
                sendPiece(at, bytes)
                at += bytes.count
            }
        } catch {
            fail("The system’s file on this Mac can’t be read. Send it again.")
        }
    }
}
