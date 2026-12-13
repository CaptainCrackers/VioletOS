// A whole system from this Mac to its owner's phone, once the phone accepted the offer:
// build it from the checkout that was tried in Preview, sign it with this Mac's key, and
// answer the phone's requests for it until the phone has it. One at a time, main queue only.
import Combine
import Foundation

final class OwnerOSInstaller {
    /// The app's side of one phone's link. `ready` once the phone has said hello on it.
    struct Link {
        let ready: Bool
        let phone: OwnerOSPhone?
        let piece: Int
        let sendPiece: (_ offset: Int, _ bytes: Data) -> Void
        let dropPieces: (Range<Int>) -> Void
    }

    private struct Building {
        let id: String
        let token = UUID()
        var run: OwnerOSBuild.Run?
    }

    private let promotions: PromotionService
    private let support: URL
    private let log: (String) -> Void
    private let link: (_ phoneKey: String) -> Link?
    private var building: Building?
    private var transfer: OwnerOSTransfer?
    private var timer: Timer?
    private var watching: AnyCancellable?

    private var folder: URL { support.appendingPathComponent("owner-os", isDirectory: true) }
    private var record: URL { folder.appendingPathComponent("install.json") }

    init(promotions: PromotionService, support: URL, log: @escaping (String) -> Void,
         link: @escaping (_ phoneKey: String) -> Link?) {
        self.promotions = promotions
        self.support = support
        self.log = log
        self.link = link
        restore()
        watching = promotions.$items.sink { [weak self] _ in self?.followDraft() }
    }

    /// Why a draft cannot be offered to this phone; nil when it can, or when the phone is away.
    static func refusal(_ promotion: StagedPromotion, phone: OwnerOSPhone?) -> String? {
        if let why = phone?.refusal { return why }
        guard let path = promotion.workspacePath, OwnerOSBuild.isPhoneCheckout(URL(fileURLWithPath: path)) else {
            return OwnerOSBuild.checkoutOnly
        }
        return nil
    }

    // MARK: build

    /// What a checkout holds now, to build exactly that later.
    func source(of checkout: URL) async throws -> OwnerOSBuild.Source {
        try OwnerOSBuild.source(try await tool(checkout, ["source"]).result())
    }

    /// The phone's owner accepted. `done(true)` once the system is built, signed and described to the phone.
    func start(_ promotion: StagedPromotion, phoneKey: String, done: @escaping (Bool, String) -> Void) {
        guard building == nil, transfer == nil else {
            return done(false, "Another system is on its way to your phone. Finish or stop that one first.")
        }
        guard let phone = link(phoneKey)?.phone else { return done(false, "Your phone is not connected.") }
        if let why = Self.refusal(promotion, phone: phone) { return done(false, why) }
        let checkout = URL(fileURLWithPath: promotion.workspacePath ?? "")
        var arguments = ["build", "--version", String(phone.version ?? 0),
                         "--out", checkout.appendingPathComponent("build/sel4/fogona-owner").path]
        if let source = promotion.sourceID { arguments += ["--source", source] }
        let run = tool(checkout, arguments)
        let mine = Building(id: promotion.id, run: run)
        building = mine
        report(promotion.id, phoneKey, pct: 1, message: "Starting the build")
        Task { @MainActor [weak self] in
            guard let self else { return run.cancel() }
            // False once it was stopped here or on the phone; whoever did that has said so.
            let current = { self.building?.token == mine.token }
            do {
                let signer = try LocalMacOverlaySigner(supportDirectory: self.support)
                let image = try OwnerOSBuild.image(try await run.result { pct, message in
                    DispatchQueue.main.async { if current() { self.report(promotion.id, phoneKey, pct: pct, message: message) } }
                })
                guard current() else { return }
                if let why = phone.refusal(size: image.size) { throw OwnerOSBuild.Problem.said(why) }
                let install = try await Task.detached { [folder = self.folder] in
                    try Self.sign(image, promotion: promotion, phoneKey: phoneKey, signer: signer, folder: folder)
                }.value
                guard current() else { return self.clean() }
                try self.send(install)
                self.building = nil
                self.log("system \(promotion.id) built for the phone: version \(image.version), \(image.size) bytes, sha256 \(image.sha256)")
                done(true, "Approve \(promotion.title) on your phone. It shows the code \(install.keyCode).")
            } catch {
                guard current() else { return }
                self.building = nil
                self.clean()
                done(false, error.localizedDescription)
            }
        }
    }

    private static func sign(_ image: OwnerOSBuild.Image, promotion: StagedPromotion, phoneKey: String,
                             signer: LocalMacOverlaySigner, folder: URL) throws -> OwnerOSTransfer.Install {
        // A copy of our own: a later build in the checkout must not change what the phone is sent.
        let file = folder.appendingPathComponent("system.img")
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: image.file, to: file)
        let copy = try OwnerOSBundle.measure(file)
        guard copy.size == image.size, LocalMacOverlaySigner.encodeHex(copy.sha256) == image.sha256 else {
            throw OwnerOSBuild.Problem.said("The built system changed while it was being copied. Send it again.")
        }
        let name = OwnerOSBundle.cleanName(Host.current().localizedName ?? "")
        let manifest = try OwnerOSBundle.manifest(version: image.version, size: copy.size, sha256: copy.sha256, name: name,
                                                  publicKey: signer.uncompressedPublicKey, sign: signer.signOwnerBuild)
        return OwnerOSTransfer.Install(
            offerID: promotion.id, phoneKey: phoneKey, title: promotion.title, macName: name, size: copy.size,
            manifest: LocalMacOverlaySigner.encodeHex(manifest), keyCode: OwnerOSBundle.keyCode(publicKey: signer.uncompressedPublicKey),
            warnings: image.warnings, file: file, seen: Date())
    }

    private func tool(_ checkout: URL, _ arguments: [String]) -> OwnerOSBuild.Run {
        var base = ProcessInfo.processInfo.environment
        base["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (base["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
        let env = HermeticToolchain.shared.buildEnvironment(base: base, workspace: nil, support: support)
        let python = env["VIOLET_HOST_PYTHON"].flatMap { FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil }
        return OwnerOSBuild.Run(checkout: checkout, python: python ?? "/usr/bin/python3", environment: env, arguments: arguments)
    }

    private func report(_ id: String, _ phoneKey: String, pct: Int, message: String) {
        promotions.setProgress(id: id) { _ in PromotionProgress(stage: "building", pct: pct, message: message) }
        _ = promotions.sendPhoneJSON?(phoneKey, [
            "t": "offer_status", "offer_id": id, "state": "building", "pct": pct, "message": message,
        ])
    }

    // MARK: send

    private func send(_ install: OwnerOSTransfer.Install) throws {
        let key = install.phoneKey
        let piece = link(key)?.piece ?? 12 * 1024
        transfer = try OwnerOSTransfer(
            install, piece: piece,
            sendJSON: { [weak self] in self?.promotions.sendPhoneJSON?(key, $0) ?? false },
            sendPiece: { [weak self] in self?.link(key)?.sendPiece($0, $1) },
            dropPieces: { [weak self] in self?.link(key)?.dropPieces($0) },
            ended: { [weak self] in self?.ended($0) })
        save()
        promotions.setProgress(id: install.offerID) { _ in
            PromotionProgress(stage: "away", keyCode: install.keyCode, warnings: install.warnings)
        }
        timer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            self?.transfer?.tick()
            self?.save()
        }
        phoneReady(key)
    }

    /// The phone has said hello.
    func phoneReady(_ phoneKey: String) {
        guard let transfer, transfer.install.phoneKey == phoneKey, let link = link(phoneKey), link.ready else { return }
        if let why = link.phone?.refusal { return transfer.fail(why) }
        transfer.linkUp()
        promotions.setProgress(id: transfer.install.offerID) { p in
            guard var p, p.stage == "away" else { return p }
            p.stage = "sending"
            return p
        }
    }

    /// The phone's link went, or began anew.
    func linkChanged(_ phoneKey: String) {
        guard let transfer, transfer.install.phoneKey == phoneKey else { return }
        transfer.linkDown()
        promotions.setProgress(id: transfer.install.offerID) { p in
            var p = p
            p?.stage = "away"
            return p
        }
    }

    func receive(_ message: [String: Any], phoneKey: String) {
        if let transfer, transfer.install.phoneKey == phoneKey, transfer.install.offerID == message["offer_id"] as? String {
            return transfer.receive(message)
        }
        // It still wants one that ended here while it was away.
        guard message["t"] as? String == "os_need", let id = message["offer_id"] as? String else { return }
        if let draft = promotions.promotion(id: id), draft.state == .failed, let why = draft.lastError {
            _ = promotions.sendPhoneJSON?(phoneKey, PromotionService.endedPayload(offerId: id, reason: why))
        } else {
            _ = promotions.sendPhoneJSON?(phoneKey, ["t": "os_cancel", "offer_id": id])
        }
    }

    /// Stopped by the person at this Mac: the draft stays, to send again.
    func cancel(id: String) {
        guard building?.id == id || transfer?.install.offerID == id else { return }
        stop()
        promotions.setSending(id: id, false)
    }

    private func ended(_ how: OwnerOSTransfer.End) {
        guard let install = transfer?.install else { return }
        stop()
        switch how {
        case .failed(let why): promotions.fail(id: install.offerID, phoneKey: install.phoneKey, reason: why)
        case .cancelledOnPhone:
            promotions.setProgress(id: install.offerID) { _ in nil }
            promotions.markFailed(id: install.offerID, error: "Stopped on your phone.", phoneKnows: true)
        }
    }

    /// The draft was dismissed, replaced or finished elsewhere (PromotionService tells the phone).
    private func followDraft() {
        guard let id = building?.id ?? transfer?.install.offerID else { return }
        if promotions.promotion(id: id)?.state != .promoting { stop() }
    }

    /// This app ends: a build's compilers must not outlive it and keep its folder locked. The phone hears of it
    /// when the app is back. A transfer goes on then, from its record.
    func appEnds() {
        building?.run?.cancel()
        building = nil
    }

    private func stop() {
        building?.run?.cancel()
        building = nil
        transfer?.cancel()
        transfer = nil
        timer?.invalidate()
        timer = nil
        clean()
    }

    // MARK: across a restart of this app

    private func save() {
        guard let install = transfer?.install, let data = try? JSONEncoder().encode(install) else { return }
        try? data.write(to: record, options: .atomic)
    }

    private func clean() { try? FileManager.default.removeItem(at: folder) }

    /// The phone keeps its half for a while: go on with the same manifest, which it need not ask about again.
    private func restore() {
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        guard let data = try? Data(contentsOf: record), let install = try? JSONDecoder().decode(OwnerOSTransfer.Install.self, from: data),
              Date().timeIntervalSince(install.seen) < OwnerOSTransfer.away else { return clean() }
        promotions.setSending(id: install.offerID, true)
        guard promotions.promotion(id: install.offerID)?.state == .promoting, (try? send(install)) != nil else {
            promotions.setSending(id: install.offerID, false)
            return clean()
        }
    }
}
