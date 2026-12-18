// Host test for sending a whole system to the phone: OwnerOSBuild.swift (with a stand-in for
// tools/owner_os.py in a checkout of its own), OwnerOSTransfer.swift and OwnerOSInstaller.swift
// with the real PromotionService, against a phone that asks for the system as apps/open/agent does.
import CryptoKit
import Foundation

private struct Failure: Error, CustomStringConvertible { let description: String }
private func check(_ ok: Bool, _ what: String) throws { if !ok { throw Failure(description: what) } }
private let fm = FileManager.default

/// Lets the main queue work until `done`, at most 20 s.
private func wait(_ what: String, _ done: () -> Bool) throws {
    let end = Date().addingTimeInterval(20)
    while !done() {
        guard Date() < end else { throw Failure(description: "timed out: \(what)") }
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
}

private let tool = #"""
import hashlib, json, os, sys, time
from pathlib import Path
root = Path(__file__).resolve().parents[1]
mode = (root / "mode").read_text()
(root / "calls").open("a").write(json.dumps(sys.argv[1:]) + "\n")
if sys.argv[1] == "source":
    print(json.dumps({"source": "abc+1", **({"tries": True} if mode == "tries" else {})}))
    sys.exit()
(root / "pid").write_text(str(os.getpid()))
print(json.dumps({"pct": 2, "message": "Building the kernel"}), flush=True)
sys.stderr.write("noise\n" * 40000)  # more than a pipe holds
if mode == "fail":
    print(json.dumps({"error": "The build failed. No room."}))
    sys.exit(1)
if mode == "crash":
    sys.exit("no such module")
while mode == "wait" and not (root / "go").exists():
    time.sleep(0.01)
print(json.dumps({"pct": 94, "message": "Checking the system"}), flush=True)
data = (root / "image").read_bytes()
print(json.dumps({"image": str(root / "image"), "size": len(data), "warnings": ["No cellular data: x"], "version": 7,
                  "sha256": hashlib.sha256(data if mode != "torn" else b"").hexdigest()}))
"""#

/// The phone's half of the protocol, as far as the Mac can see it.
private final class Phone {
    static let key = "phone"
    var online = true
    var hello: [String: Any] = ["version": 1, "board": "fogona", "owner_os": 1, "system_version": 7, "slot_sectors": 4096]
    var heard: [[String: Any]] = []
    var written = Data()
    var manifest = ""
    var size = 0
    var offer = ""
    /// What it asks for at once, and where it stops asking (as if the link went quiet).
    var window = 64 * 1024
    var stopAt = Int.max
    var pieces = 0
    /// Records sent and not yet delivered, as the link holds them.
    var queue: [(Int, Data)] = []
    weak var promotions: PromotionService?
    var installer: OwnerOSInstaller?

    func says(_ o: [String: Any]) {
        if o["t"] as? String == "offer_status" || o["t"] as? String == "accept_offer" {
            promotions?.handlePhoneMessage(o, fromPhoneKey: Self.key)
        }
        installer?.receive(o, phoneKey: Self.key)
    }
    func status(_ state: String, pct: Int = 0, message: String = "") {
        says(["t": "offer_status", "offer_id": offer, "state": state, "pct": pct, "message": message])
    }
    func hears(_ o: [String: Any]) -> Bool {
        guard online else { return false }
        heard.append(o)
        if o["t"] as? String == "os_install" {
            let again = manifest == o["manifest"] as? String
            offer = o["offer_id"] as? String ?? ""
            manifest = o["manifest"] as? String ?? ""
            size = o["size"] as? Int ?? 0
            if !again { written = Data() }
            DispatchQueue.main.async { again ? self.ask() : self.status("approving") }
        }
        return true
    }
    func ask() {
        guard written.count < min(size, stopAt) else { return }
        says(["t": "os_need", "offer_id": offer, "offset": written.count, "len": min(window, size - written.count)])
        DispatchQueue.main.async { self.deliver() }
    }
    func deliver() {
        guard online else { return }
        for (offset, bytes) in queue where offset == written.count { written.append(bytes); pieces += 1 }
        queue = []
        status("installing", pct: size == 0 ? 0 : written.count * 100 / size)
        ask()
    }
    var link: OwnerOSInstaller.Link {
        OwnerOSInstaller.Link(ready: online, phone: OwnerOSPhone(hello: hello), piece: 14 * 1024,
                              sendPiece: { self.queue.append(($0, $1)) },
                              dropPieces: { r in self.queue.removeAll { r.contains($0.0) } })
    }
    func told(_ t: String) -> [[String: Any]] { heard.filter { $0["t"] as? String == t } }
    func told(state: String) -> [String: Any]? { told("offer_status").last { $0["state"] as? String == state } }
}

private final class Bench {
    let dir: URL, checkout: URL, support: URL, image: Data
    var promotions: PromotionService
    let phone = Phone()
    var installer: OwnerOSInstaller!

    init() throws {
        dir = fm.temporaryDirectory.appendingPathComponent("owner-install-\(UUID().uuidString)").resolvingSymlinksInPath()
        checkout = dir.appendingPathComponent("checkout")
        support = dir.appendingPathComponent("support")
        for d in ["tools", "targets/moto-g-play-2024", "system/supervisor", ".git", "build/sel4/qemu-aarch64"] {
            try fm.createDirectory(at: checkout.appendingPathComponent(d), withIntermediateDirectories: true)
        }
        try fm.createDirectory(at: support, withIntermediateDirectories: true)
        try Data(tool.utf8).write(to: checkout.appendingPathComponent("tools/owner_os.py"))
        try Data().write(to: checkout.appendingPathComponent("targets/moto-g-play-2024/build.py"))
        image = Data((0..<(700 * 512)).map { UInt8(truncatingIfNeeded: $0 * 31 ^ $0 >> 9) })
        try image.write(to: checkout.appendingPathComponent("image"))
        promotions = PromotionService(supportDirectory: support)
        try mode("")
        wire()
    }
    deinit { try? fm.removeItem(at: dir) }

    func mode(_ m: String) throws { try Data(m.utf8).write(to: checkout.appendingPathComponent("mode")) }
    func wire() {
        promotions.sendPhoneJSON = { [phone] _, o in phone.hears(o) }
        installer = OwnerOSInstaller(promotions: promotions, support: support, log: { _ in }) { [phone] in
            $0 == Phone.key ? phone.link : nil
        }
        promotions.onExecuteAcceptedOffer = { [weak self] p, key, _, done in self?.installer.start(p, phoneKey: key, done: done) }
        phone.promotions = promotions
        phone.installer = installer
    }
    /// Violet Agent ends and starts again: only what is on disk is left.
    func restartApp() {
        installer = nil
        phone.installer = nil
        promotions = PromotionService(supportDirectory: support)
        wire()
    }
    /// The phone's link is up and it has said hello, as AgentModel handles it.
    func hello() {
        phone.online = true
        promotions.flushQueuedOffers(forPhoneKey: Phone.key, macName: "Mac")
        installer.phoneReady(Phone.key)
    }
    /// Until the build has begun; the process that runs it.
    func buildRuns(_ id: String) throws -> Int32 {
        let pid = checkout.appendingPathComponent("pid")
        try wait("the build") { fm.fileExists(atPath: pid.path) && promotions.progress[id]?.pct == 2 }
        defer { try? fm.removeItem(at: pid) }
        return Int32(try String(contentsOf: pid, encoding: .utf8)) ?? 0
    }
    func offered() throws -> String {
        let p = promotions.stage(kind: .osFull, targetName: "os", title: "Your VioletOS", summary: "Try", workspacePath: checkout.path,
                                 sourceID: "abc+1")
        _ = try promotions.offerToPhone(id: p.id, phoneKey: Phone.key, macName: "Mac", isPhoneOnline: true)
        phone.offer = p.id
        return p.id
    }
    func accept(_ id: String) {
        phone.says(["t": "accept_offer", "offer_id": id])
        phone.status("installing")
    }
    func state(_ id: String) -> PromotionState? { promotions.promotion(id: id)?.state }
    var leftOver: Bool { fm.fileExists(atPath: support.appendingPathComponent("owner-os").path) }
}

private func builds() throws {
    let b = try Bench()
    try check(OwnerOSBuild.isPhoneCheckout(b.checkout), "A checkout")
    try check(OwnerOSBuild.checkout(containing: b.checkout.appendingPathComponent("build/sel4/qemu-aarch64/initfs.cpio"))?.path == b.checkout.path, "Built in it")
    try check(OwnerOSBuild.checkout(containing: b.support.appendingPathComponent("initfs.cpio")) == nil, "Built elsewhere")
    try fm.removeItem(at: b.checkout.appendingPathComponent("system"))
    try check(!OwnerOSBuild.isPhoneCheckout(b.checkout), "Bundled sources are not a checkout")
    let draft = b.promotions.stage(kind: .osFull, targetName: "os", title: "T", summary: "", workspacePath: b.checkout.path)
    let phone = OwnerOSPhone(hello: b.phone.hello)
    try check(OwnerOSInstaller.refusal(draft, phone: phone) == OwnerOSBuild.checkoutOnly, "Only from a checkout")

    var hello = b.phone.hello
    try check(phone.refusal == nil && phone.version == 7, "A phone that takes one")
    try check(phone.refusal(size: 4095 * 512) == nil && phone.refusal(size: 4096 * 512) != nil, "The manifest needs a sector")
    for (name, value) in [("owner_os", 0), ("system_version", 0), ("board", "pure")] as [(String, Any)] {
        hello = b.phone.hello
        hello[name] = value
        try check(OwnerOSPhone(hello: hello).refusal != nil, "\(name)=\(value) must refuse")
    }
    try check(OwnerOSPhone(hello: ["version": 1, "board": "fogona"]).refusal?.contains("Update VioletOS") == true, "An older phone")

    for (value, tries) in [(nil, false), (0, false), (1, true)] as [(Int?, Bool)] {
        hello = b.phone.hello
        hello["owner_try"] = value
        try check(OwnerOSPhone(hello: hello).tries == tries && OwnerOSPhone(hello: hello).refusal == nil, "owner_try=\(value ?? -1)")
    }

    for (mode, tries) in [("", false), ("tries", true)] {
        try b.mode(mode)
        var pinned: OwnerOSBuild.Source?
        Task { pinned = try? await b.installer.source(of: b.checkout) }
        try wait("source") { pinned != nil }
        try check(pinned == OwnerOSBuild.Source(id: "abc+1", tries: tries), "The source's ID, and whether it can be tried")
    }
}

private func wholeWay() throws {
    let b = try Bench()
    let id = try b.offered()
    b.phone.window = 1 << 20 // asks for more than is sent at once
    b.accept(id)
    try check(b.promotions.progress[id]?.stage == "building", "The build shows first")
    try wait("approval") { b.promotions.progress[id]?.stage == "approving" }
    let code = OwnerOSBundle.keyCode(publicKey: try LocalMacOverlaySigner(supportDirectory: b.support).uncompressedPublicKey)
    let shown = b.promotions.progress[id]
    try check(shown?.keyCode == code && shown?.warnings == ["No cellular data: x"], "The code and what is left out")
    try check(shown?.line(phone: "Violet") == "Allow it on Violet", "What the list says")
    let building = b.phone.told("offer_status").filter { $0["state"] as? String == "building" }
    try check(building.compactMap { $0["pct"] as? Int } == [1, 2, 94], "Only what the build reported")
    let calls = try String(contentsOf: b.checkout.appendingPathComponent("calls"), encoding: .utf8)
    try check(calls.contains(#""--version", "7""#) && calls.contains(#""--source", "abc+1""#), "The phone's version, the pinned source")
    try check(b.phone.written.isEmpty && b.phone.told("os_install").count == 1, "Nothing is sent before the phone asks")

    let manifest = LocalMacOverlaySigner.decodeHex(b.phone.manifest) ?? Data()
    try check(manifest.count == 224 && manifest.subdata(in: 32..<64) == Data(SHA256.hash(data: b.image)), "The manifest")
    // A build in the checkout meanwhile does not change what is sent.
    try Data("other".utf8).write(to: b.checkout.appendingPathComponent("image"))
    b.phone.ask()
    try wait("the image") { b.phone.written.count == b.image.count }
    try check(b.phone.written == b.image, "The image arrived whole")
    b.phone.status("verifying", pct: 50)
    try check(b.promotions.progress[id]?.stage == "verifying" && b.leftOver, "Still there while the phone checks")
    b.phone.status("restart_ready")
    try check(b.state(id) == .awaitingRestart && !b.leftOver && b.promotions.progress[id] == nil, "Waiting for the restart")
    try check(b.phone.told("os_cancel").isEmpty, "Nothing to cancel")

    // Word that was still on its way, Preview going back to stock, and a restart of the app change nothing.
    b.phone.status("verifying", pct: 90)
    b.promotions.dismissOSEditsOnStockReset()
    b.promotions.dismissAllOnFactoryReset()
    b.restartApp()
    b.promotions.reconcileStalePromotions(osOverrideActive: false, isCheckout: false)
    try check(b.state(id) == .awaitingRestart, "The wait survives")
    b.phone.says(["t": "accept_offer", "offer_id": id])
    try check(b.state(id) == .awaitingRestart, "It is not built again")
    try check(b.promotions.installedNotice == nil, "Nothing to say yet")
    b.phone.status("installed")
    let says = b.promotions.installedNotice ?? ""
    try check(says.contains("was installed on your phone") && says.contains("Settings > Updates"), "The list says how it ended: \(says)")
    try check(PromotionNotice(text: "", offerID: id).message(in: b.promotions.items) == nil, "It is said once")
    b.promotions.installedID = nil
    b.phone.status("installed")
    try check(b.state(id) == .promoted && b.phone.told("os_ack").count == 2, "Installed, and the phone knows we know")
    try check(b.promotions.installedNotice == nil, "Once closed it stays closed")
    b.promotions.installedID = id
    let app = b.promotions.stage(kind: .app, targetName: "timer", title: "Timer", summary: "")
    try check(b.promotions.installedNotice == nil, "Something else is staged")
    b.promotions.installedID = id
    _ = try b.promotions.offerToPhone(id: app.id, phoneKey: "phone", macName: "Mac", isPhoneOnline: false)
    try check(b.promotions.installedNotice == nil, "Something else is sent")
}

private func rollsBack() throws {
    let b = try Bench()
    let id = try b.offered()
    b.accept(id)
    try wait("approval") { b.promotions.progress[id]?.stage == "approving" }
    b.phone.status("restart_ready")
    b.phone.status("rolled_back")
    try check(b.state(id) == .rolledBack && b.promotions.promotion(id: id)?.lastError?.contains("went back") == true, "Why")
    try check(b.phone.told("os_ack").first?["offer_id"] as? String == id, "Acknowledged")
    b.phone.offer = "long gone"
    b.phone.status("installed")
    try check(b.phone.told("os_ack").count == 2, "One this Mac no longer lists is acknowledged too")
    // An overlay's result is not repeated by the phone, so it has no acknowledgement.
    let overlay = b.promotions.stage(kind: .osOverlay, targetName: "home", title: "Home", summary: "")
    b.phone.offer = overlay.id
    b.phone.status("installed")
    try check(b.phone.told("os_ack").count == 2 && b.state(overlay.id) == .promoted, "Overlays are as before")
    b.phone.offer = id
    b.promotions.revert(id: id)
    b.phone.status("rolled_back")
    try check(b.state(id) == .dismissed, "A removed draft stays removed")
}

private func linkLost() throws {
    let b = try Bench()
    let id = try b.offered()
    b.phone.stopAt = 128 * 1024
    b.accept(id)
    try wait("approval") { b.promotions.progress[id]?.stage == "approving" }
    let first = b.phone.manifest
    b.phone.ask()
    try wait("the first part") { b.phone.written.count >= b.phone.stopAt }
    b.phone.online = false
    b.phone.queue = []
    b.installer.linkChanged(Phone.key)
    try check(b.promotions.progress[id]?.line(phone: "Violet") == "Waiting for Violet to reconnect…", "The list says so")
    b.phone.says(["t": "os_need", "offer_id": id, "offset": 0, "len": 512])
    try check(b.phone.queue.isEmpty, "Nothing is sent without a link")
    // This app ends, starts again, and the phone comes back.
    b.restartApp()
    try check(b.state(id) == .promoting, "It goes on")
    b.phone.online = true
    b.phone.stopAt = .max
    let pieces = b.phone.pieces
    b.installer.phoneReady(Phone.key)
    b.installer.phoneReady(Phone.key) // a second hello on the same link
    try wait("the rest") { b.phone.written.count == b.image.count }
    try check(b.phone.manifest == first && b.phone.told("os_install").count == 2, "The same manifest, once per link")
    try check(b.phone.written == b.image && b.phone.pieces - pieces < pieces * 3, "Only the rest was sent")
}

private func failures() throws {
    for (mode, why) in [("fail", "No room"), ("crash", "no such module"), ("torn", "changed while")] {
        let b = try Bench()
        try b.mode(mode)
        let id = try b.offered()
        b.accept(id)
        try wait(mode) { b.state(id) == .failed }
        let told = b.phone.told(state: "failed")
        try check((told?["message"] as? String)?.contains(why) == true && told?["message"] as? String == told?["error"] as? String,
                  "\(mode): the phone hears \(told ?? [:])")
        try check(b.phone.told("os_install").isEmpty && !b.leftOver && b.promotions.progress[id] == nil, "\(mode): nothing left")
    }
    let b = try Bench()
    b.phone.hello["slot_sectors"] = 700 // one short: the manifest needs its own
    let id = try b.offered()
    b.accept(id)
    try wait("too big") { b.state(id) == .failed }
    try check(b.promotions.promotion(id: id)?.lastError?.contains("too big") == true, "Too big")

    // Refused on the phone: its words, and the phone is not told again.
    let c = try Bench()
    let refused = try c.offered()
    c.accept(refused)
    try wait("approval") { c.promotions.progress[refused]?.stage == "approving" }
    c.phone.status("failed", message: "You chose not to install it.")
    try check(c.state(refused) == .failed && c.promotions.promotion(id: refused)?.lastError == "You chose not to install it.", "Refused")
    try check(c.phone.told(state: "failed") == nil && c.phone.told("os_cancel").isEmpty && !c.leftOver, "Nothing more to say")
}

private func stops() throws {
    let b = try Bench()
    try b.mode("wait")
    let id = try b.offered()
    b.accept(id)
    let pid = try b.buildRuns(id)
    b.installer.cancel(id: id)
    try check(b.state(id) == .staged && b.phone.told("os_cancel").count == 1, "Stopped here: the draft stays, the phone knows")
    try wait("the build to end") { kill(pid, 0) != 0 }
    b.phone.status("installing", pct: 5)
    b.phone.status("failed", message: "cancelled")
    try check(b.state(id) == .staged && b.promotions.progress[id] == nil, "Late word changes nothing")
    try check(b.phone.told("os_install").isEmpty, "The phone was never asked")

    // A phone that still wants what ended here is told so.
    b.phone.says(["t": "os_need", "offer_id": id, "offset": 0, "len": 512])
    try check(b.phone.told("os_cancel").count == 2 && b.phone.queue.isEmpty, "Not sent any more")
    b.promotions.markFailed(id: id, error: "Out of reach")
    b.phone.says(["t": "os_need", "offer_id": id, "offset": 0, "len": 512])
    try check(b.phone.told(state: "failed")?["message"] as? String == "Out of reach", "With the reason, if it failed")

    // While it waits for the phone: dismissed there, stopped there, replaced here.
    try b.mode("")
    for (how, state) in [("dismiss", PromotionState.dismissed), ("stop", .failed), ("replace", .superseded)] {
        b.phone.heard = []
        let id = try b.offered()
        b.accept(id)
        try wait("approval") { b.promotions.progress[id]?.stage == "approving" }
        switch how {
        case "dismiss": b.promotions.handlePhoneMessage(["t": "dismiss_offer", "offer_id": id], fromPhoneKey: Phone.key)
        case "stop": b.phone.says(["t": "os_cancel", "offer_id": id])
        default: _ = b.promotions.stage(kind: .osFull, targetName: "os", title: "Newer", summary: "", workspacePath: b.checkout.path)
        }
        try check(b.state(id) == state && !b.leftOver, "\(how): \(String(describing: b.state(id)))")
        try check(b.phone.told("os_cancel").count == (how == "replace" ? 1 : 0) && b.phone.told(state: "failed") == nil,
                  "\(how): the phone hears what it does not know")
        b.hello()
        try check(b.phone.told("os_cancel").count == (how == "replace" ? 1 : 0), "\(how): once")
    }

    // While it is still being built, the phone's card waits for this Mac just the same.
    try b.mode("wait")
    for (how, state) in [("remove", PromotionState.dismissed), ("replace", .superseded)] {
        b.phone.heard = []
        let id = try b.offered()
        b.accept(id)
        let pid = try b.buildRuns(id)
        if how == "remove" { b.promotions.revert(id: id) } else {
            _ = b.promotions.stage(kind: .osFull, targetName: "os", title: "Newer", summary: "", workspacePath: b.checkout.path)
        }
        try check(b.state(id) == state && b.phone.told("os_cancel").map { $0["offer_id"] as? String } == [id], "\(how) while it is built")
        try wait("the build to end") { kill(pid, 0) != 0 }
    }
}

/// What ended here while the phone was away, or with this app, is told once it is back.
private func endsWhileAway() throws {
    let b = try Bench()
    try b.mode("wait")
    // Stopped, then queued again before the phone is back: it hears both, in that order.
    let id = try b.offered()
    b.accept(id)
    _ = try b.buildRuns(id)
    b.phone.online = false
    b.installer.linkChanged(Phone.key)
    b.installer.cancel(id: id)
    try check(b.state(id) == .staged, "Stopped")
    _ = try b.promotions.offerToPhone(id: id, phoneKey: Phone.key, macName: "Mac", isPhoneOnline: false)
    b.phone.heard = []
    b.hello()
    try check(b.phone.heard.compactMap { $0["t"] as? String } == ["os_cancel", "staged_offer"] && b.state(id) == .offered, "Told, then offered: \(b.phone.heard)")
    b.hello()
    try check(b.phone.told("os_cancel").count == 1, "Once")

    // The build failed.
    b.accept(id)
    let failing = try b.buildRuns(id)
    b.phone.online = false
    kill(failing, SIGKILL)
    try wait("the failure") { b.state(id) == .failed }
    try check(b.phone.told(state: "failed") == nil, "It is away")
    b.restartApp()
    b.hello()
    b.hello()
    let failed = b.phone.told("offer_status").filter { $0["state"] as? String == "failed" }
    try check(failed.count == 1 && failed.first?["message"] as? String == b.promotions.promotion(id: id)?.lastError, "The reason, once, also after a restart")

    // This app ended during the build, and the compilers with it.
    b.phone.heard = []
    b.accept(id)
    let pid = try b.buildRuns(id)
    b.installer.appEnds()
    try wait("the build to end") { kill(pid, 0) != 0 }
    try check(b.phone.told("os_cancel").isEmpty && b.state(id) == .promoting, "Nothing is said on the way out")
    b.restartApp()
    b.hello()
    try check(b.state(id) == .staged && b.phone.told("os_cancel").count == 1 && b.phone.told(state: "failed") == nil, "Ready to send again, and the phone knows")
    // One that was being sent goes on instead.
    try b.mode("")
    b.accept(id)
    try wait("approval") { b.promotions.progress[id]?.stage == "approving" }
    b.installer.appEnds()
    b.restartApp()
    b.hello()
    try check(b.state(id) == .promoting && b.phone.told("os_cancel").count == 1 && b.phone.told("os_install").count == 2, "A transfer goes on")
}

/// A phone that pulls (docs/offer-pull.md): this app ended while it built the system. After the restart the draft is
/// offered as before, the phone's card stays, and the phone's yes, said again at its hello, starts the build anew.
private func pullsAcrossRestart() throws {
    let b = try Bench()
    func pulls() { b.promotions.phoneOffersPull = { _ in true } }
    func hello() {
        b.phone.online = true
        b.promotions.pullHello(phoneKey: Phone.key, macName: "Mac")
        b.installer.phoneReady(Phone.key)
    }
    pulls()
    try b.mode("wait")
    let id = try b.offered()
    try check(b.promotions.published(to: Phone.key)?.id == id && b.phone.told("offer_list").count == 1, "Published to it")
    b.accept(id)
    let pid = try b.buildRuns(id)
    b.installer.appEnds()
    try wait("the build to end") { kill(pid, 0) != 0 }
    b.restartApp()
    pulls()
    try check(b.state(id) == .offered && b.promotions.published(to: Phone.key)?.id == id, "Offered as before, not under way for good: \(String(describing: b.state(id)))")
    b.phone.heard = []
    hello()
    let listed = (b.phone.told("offer_list").last?["items"] as? [[String: Any]])?.compactMap { $0["offer_id"] as? String }
    try check(listed == [id] && b.phone.told("os_cancel").isEmpty, "Its card stays: \(b.phone.heard)")
    b.phone.says(["t": "accept_offer", "offer_id": id, "kind": "os_full", "again": true])
    _ = try b.buildRuns(id)
    try check(b.state(id) == .promoting, "Built anew")
    // One that was being sent goes on after a restart, still published.
    try Data().write(to: b.checkout.appendingPathComponent("go"))
    try wait("approval") { b.promotions.progress[id]?.stage == "approving" }
    b.installer.appEnds()
    b.restartApp()
    pulls()
    hello()
    try check(b.state(id) == .promoting && b.promotions.published(to: Phone.key)?.id == id && b.phone.told("os_cancel").isEmpty
              && b.phone.told("os_install").count == 2, "A transfer goes on: \(String(describing: b.state(id)))")
}

/// What the phone starts next is still followed when something newer is tried in Preview.
private func newerWhileWaiting() throws {
    let b = try Bench()
    let id = try b.offered()
    b.accept(id)
    try wait("approval") { b.promotions.progress[id]?.stage == "approving" }
    b.phone.status("restart_ready")
    let newer = b.promotions.stage(kind: .osFull, targetName: "os", title: "Newer", summary: "", workspacePath: b.checkout.path)
    b.restartApp()
    try check(b.state(id) == .awaitingRestart && b.state(newer.id) == .staged, "Both are listed")
    let early = try? b.promotions.offerToPhone(id: newer.id, phoneKey: Phone.key, macName: "Mac", isPhoneOnline: true)
    try check(early == nil && b.state(newer.id) == .staged, "The phone would lose that offer at its restart")
    b.phone.status("rolled_back", message: "It did not start.")
    try check(b.state(id) == .rolledBack && b.promotions.promotion(id: id)?.lastError == "It did not start."
        && b.phone.told("os_ack").count == 1, "The result is shown before it is acknowledged")
    b.restartApp()
    try check(b.state(id) == .rolledBack && b.state(newer.id) == .staged, "Also after a restart of this app")
    _ = try b.promotions.offerToPhone(id: newer.id, phoneKey: Phone.key, macName: "Mac", isPhoneOnline: true)
    try check(b.state(newer.id) == .offered, "Now it can be sent")
    b.promotions.stopWaiting(id: id)
    try check(b.state(id) == .dismissed && b.state(newer.id) == .offered, "Put away by itself")

    // Replaced here when the phone had it whole already.
    let late = try b.offered()
    b.accept(late)
    try wait("approval") { b.promotions.progress[late]?.stage == "approving" }
    let last = b.promotions.stage(kind: .osFull, targetName: "os", title: "Newest", summary: "", workspacePath: b.checkout.path)
    try check(b.state(late) == .superseded, "Replaced")
    _ = try b.promotions.offerToPhone(id: last.id, phoneKey: Phone.key, macName: "Mac", isPhoneOnline: false)
    b.phone.status("restart_ready")
    b.hello()
    try check(b.state(late) == .awaitingRestart && b.state(last.id) == .queued, "The phone starts it after all")
    b.phone.status("installed")
    b.hello()
    try check(b.state(late) == .promoted && b.state(last.id) == .offered, "Then comes the next")
}

private func inTime() throws {
    let file = fm.temporaryDirectory.appendingPathComponent("owner-os-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: file) }
    let data = Data((0..<(600 * 1024)).map { UInt8(truncatingIfNeeded: $0 >> 8) })
    try data.write(to: file)
    var clock = Date(timeIntervalSince1970: 1_000_000)
    var said: [String] = [], sent: [(Int, Data)] = [], dropped: [Range<Int>] = [], end: OwnerOSTransfer.End?
    func make() throws -> OwnerOSTransfer {
        said = []; sent = []; dropped = []; end = nil
        return try OwnerOSTransfer(
            .init(offerID: "o", phoneKey: "p", title: "T", macName: "M", size: data.count, manifest: "00", keyCode: "A", warnings: [],
                  file: file, seen: clock),
            piece: 14 * 1024, now: { clock }, sendJSON: { said.append($0["t"] as? String ?? ""); return true },
            sendPiece: { sent.append(($0, $1)) }, dropPieces: { dropped.append($0) }, ended: { end = $0 })
    }
    func need(_ t: OwnerOSTransfer, _ offset: Int, _ count: Int, offer: String = "o") {
        sent = []
        t.receive(["t": "os_need", "offer_id": offer, "offset": offset, "len": count])
    }
    var t = try make()
    need(t, 0, 512)
    try check(sent.isEmpty, "Not before the phone was told what this is")
    t.linkUp()
    need(t, 64 * 1024, 64 * 1024)
    try check(sent.first?.0 == 64 * 1024 && sent.allSatisfy { $0.1.count <= 14 * 1024 }, "Pieces")
    try check(sent.reduce(Data()) { $0 + $1.1 } == data.subdata(in: 64 * 1024..<128 * 1024), "The bytes asked for")
    try check(dropped == [64 * 1024..<128 * 1024], "Asked twice is not queued twice")
    need(t, 0, data.count)
    try check(sent.reduce(0) { $0 + $1.1.count } == OwnerOSTransfer.window, "At most a window at once")
    need(t, data.count - 100, 1 << 30)
    try check(sent.reduce(0) { $0 + $1.1.count } == 100, "Up to its end")
    for (offset, count) in [(-1, 512), (data.count, 512), (0, 0), (0, -5)] {
        need(t, offset, count)
        try check(sent.isEmpty && end == nil, "\(offset), \(count) is ignored")
    }
    need(t, 0, 512, offer: "another")
    try check(sent.isEmpty, "Another offer's")

    // Linked: the phone may take its time, not for ever.
    clock += OwnerOSTransfer.silence
    t.tick()
    try check(end == nil, "Still waiting")
    t.receive(["t": "offer_status", "offer_id": "o", "state": "verifying"])
    clock += OwnerOSTransfer.silence
    t.tick()
    try check(end == nil, "Any word counts")
    clock += 1
    t.tick()
    try check(end == .failed("Your phone stopped answering. Send it again.") && said == ["os_install"], "Gave up")
    need(t, 0, 512)
    try check(sent.isEmpty, "Over is over")

    // Away: as long as the phone keeps its half.
    t = try make()
    t.linkUp()
    t.linkDown()
    clock += OwnerOSTransfer.away
    t.tick()
    try check(end == nil, "Not yet")
    t.linkUp()
    t.linkDown()
    clock += OwnerOSTransfer.away + 1
    t.tick()
    try check(end == .failed("Your phone was out of reach for too long. Send it again.") && said == ["os_install", "os_install"], "Too long")

    t = try make()
    t.linkUp()
    try Data().write(to: file)
    need(t, 0, 512)
    try check(sent.isEmpty && end == .failed("The system’s file on this Mac is gone. Send it again."), "A file that went away")
}

@main
struct OwnerOSInstallHost {
    static func main() {
        for (name, test) in [("builds", builds), ("wholeWay", wholeWay), ("rollsBack", rollsBack), ("linkLost", linkLost),
                             ("failures", failures), ("stops", stops), ("endsWhileAway", endsWhileAway), ("pullsAcrossRestart", pullsAcrossRestart),
                             ("newerWhileWaiting", newerWhileWaiting), ("inTime", inTime)] {
            do { try test() } catch {
                print("FAIL \(name): \(error)")
                exit(1)
            }
        }
        print("OwnerOSInstallHost: ALL PASSED")
    }
}
