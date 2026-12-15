// Standalone pure-Foundation host test for PromotionService:
// 1. Single-slot superseding by (kind, targetName) with monotonic revision++ and supersedesId chain
// 2. Persistence to <support>/staged-promotions.json and reload
// 3. Offline queueing and automatic flush on phone reconnect (staged_offer JSON)
// 4. PhoneLink responses (accept_offer -> onExecuteAcceptedOffer without looping staged_offer; dismiss_offer; offer_status)
// 5. Physical-phone artifact safety gate (blocking emu-fast and VBDL1)
// 6. Revert / revertAllActive OS rollback callback
// 7. LocalMacOverlaySigner: P-256 key persistence (0600), 65-byte uncompressed pubkey hex, exact VOVL1\0 canonical bytes & signature verification
import CryptoKit
import Foundation

private struct TestFailure: Error, CustomStringConvertible {
    let description: String
    init(_ msg: String) { self.description = msg }
}

private func check(_ cond: Bool, _ msg: String) throws {
    if !cond { throw TestFailure(msg) }
}

private func runAll() throws {
    let fm = FileManager.default
    let tmp = fm.temporaryDirectory.appendingPathComponent("violet-promo-test-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tmp) }

    // 1. Single-slot superseding ("yellow" -> "blue" -> "sky blue")
    let svc = PromotionService(supportDirectory: tmp)
    let d1 = svc.stage(kind: .osOverlay, targetName: "home", title: "Home", summary: "Make music card yellow")
    try check(d1.revision == 1, "Expected revision 1, got \(d1.revision)")
    try check(d1.supersedesId == nil, "First draft must have nil supersedesId")
    try check(d1.state == .staged, "Expected .staged")

    let d2 = svc.stage(kind: .osOverlay, targetName: "home", title: "Home", summary: "Make music card blue")
    try check(d2.revision == 2, "Expected revision 2, got \(d2.revision)")
    try check(d2.supersedesId == d1.id, "d2 must supersede d1")
    try check(svc.promotion(id: d1.id)?.state == .superseded, "d1 must be marked .superseded")

    let d3 = svc.stage(kind: .osOverlay, targetName: "home", title: "Home", summary: "Make music card sky blue")
    try check(d3.revision == 3, "Expected revision 3, got \(d3.revision)")
    try check(d3.supersedesId == d2.id, "d3 must supersede d2")
    try check(svc.promotion(id: d2.id)?.state == .superseded, "d2 must be marked .superseded")

    // Distinct slot (user app) coexists independently
    let appDraft = svc.stage(kind: .app, targetName: "pomodoro", title: "Pomodoro", summary: "Timer app")
    try check(appDraft.revision == 1, "Distinct slot must start at revision 1")
    try check(svc.activePromotions.count == 2, "Expected 2 active promotions (home + pomodoro), got \(svc.activePromotions.count)")

    // 2. Persistence & reload
    try check(fm.fileExists(atPath: tmp.appendingPathComponent("staged-promotions.json").path), "staged-promotions.json must exist")
    let reloaded = PromotionService(supportDirectory: tmp)
    try check(reloaded.activePromotions.count == 2, "Reloaded activePromotions count mismatch")
    try check(reloaded.latestPromotion(kind: .osOverlay, targetName: "home")?.id == d3.id, "Reloaded latest home draft mismatch")
    try check(reloaded.promotion(id: d1.id)?.state == .superseded, "Reloaded d1 superseded state mismatch")
    try check(reloaded.nextLocalSeq == svc.nextLocalSeq, "Reloaded nextLocalSeq mismatch")

    // 3. Offline queueing & reconnect flush
    var sentPayloads: [(String, [String: Any])] = []
    reloaded.sendPhoneJSON = { phoneKey, payload in
        sentPayloads.append((phoneKey, payload))
        return true
    }

    let queued = try reloaded.offerToPhone(
        id: d3.id,
        phoneKey: "phone-abc",
        macName: "TestMac",
        baseVersion: 15,
        isPhoneOnline: false
    )
    try check(queued.state == .queued, "Offline offer must transition to .queued")
    try check(sentPayloads.isEmpty, "Offline offer must not send immediately")

    let flushed = reloaded.flushQueuedOffers(forPhoneKey: "phone-abc", macName: "TestMac", baseVersion: 15)
    try check(flushed.count == 1 && flushed[0].id == d3.id, "Reconnect flush must send queued offer")
    try check(reloaded.promotion(id: d3.id)?.state == .offered, "Flushed offer must be .offered")
    try check(sentPayloads.count == 1, "Expected 1 sent staged_offer payload")
    try check(sentPayloads[0].1["t"] as? String == "staged_offer", "Expected t == staged_offer")
    try check(sentPayloads[0].1["offer_id"] as? String == d3.id, "Expected offer_id == d3.id")
    try check(sentPayloads[0].1["supersedes"] as? String == d2.id, "Expected supersedes == d2.id")

    // 4. PhoneLink responses: accept_offer -> onExecuteAcceptedOffer (MUST NOT loop staged_offer!);
    //    offer_status (installing -> installed / failed); dismiss_offer
    var executedOffers: [(String, String, String)] = []
    let stagedCountBeforeAccept = sentPayloads.filter { ($0.1["t"] as? String) == "staged_offer" }.count
    reloaded.onExecuteAcceptedOffer = { promo, phoneKey, arch, done in
        executedOffers.append((promo.id, phoneKey, arch))
        done(true, "Streamed signed overlay for \(promo.targetName) to \(phoneKey)")
    }
    let handledAccept = reloaded.handlePhoneMessage(
        ["t": "accept_offer", "offer_id": d3.id, "arch": "aarch64"],
        fromPhoneKey: "phone-abc"
    )
    try check(handledAccept, "accept_offer must be consumed")
    try check(executedOffers.count == 1, "Expected 1 executed offer, got \(executedOffers.count)")
    try check(executedOffers[0].0 == d3.id && executedOffers[0].2 == "aarch64", "Expected executeAcceptedOffer for d3 / aarch64")
    let stagedCountAfterAccept = sentPayloads.filter { ($0.1["t"] as? String) == "staged_offer" }.count
    try check(stagedCountAfterAccept == stagedCountBeforeAccept, "accept_offer MUST NOT re-send staged_offer in a loop")
    try check(reloaded.promotion(id: d3.id)?.state == .promoting, "Accepted .osOverlay must stay .promoting until phone offer_status arrives")

    // Duplicate accept_offer while .promoting must be ignored (no duplicate execution or staged_offer)
    _ = reloaded.handlePhoneMessage(
        ["t": "accept_offer", "offer_id": d3.id, "arch": "aarch64"],
        fromPhoneKey: "phone-abc"
    )
    try check(executedOffers.count == 1, "Duplicate accept_offer while .promoting must be ignored")

    // Phone reports offer_status installing -> stays .promoting; then installed -> .promoted
    _ = reloaded.handlePhoneMessage(
        ["t": "offer_status", "offer_id": d3.id, "state": "installing", "pct": 50],
        fromPhoneKey: "phone-abc"
    )
    try check(reloaded.promotion(id: d3.id)?.state == .promoting, "offer_status installing must keep .promoting")
    _ = reloaded.handlePhoneMessage(
        ["t": "offer_status", "offer_id": d3.id, "state": "installed", "pct": 100],
        fromPhoneKey: "phone-abc"
    )
    try check(reloaded.promotion(id: d3.id)?.state == .promoted, "offer_status installed must transition to .promoted")

    // App offer accepted -> immediately marks .promoted on handler completion without looping staged_offer
    let appOffer = reloaded.stage(kind: .app, targetName: "weather", title: "Weather", summary: "Weather app")
    _ = try reloaded.offerToPhone(id: appOffer.id, phoneKey: "phone-abc", macName: "TestMac", isPhoneOnline: true)
    let stagedBeforeAppAccept = sentPayloads.filter { ($0.1["t"] as? String) == "staged_offer" }.count
    _ = reloaded.handlePhoneMessage(
        ["t": "accept_offer", "offer_id": appOffer.id, "arch": "armv7"],
        fromPhoneKey: "phone-abc"
    )
    try check(executedOffers.count == 2 && executedOffers[1].2 == "aarch32", "armv7 accept_offer must normalize build arch to aarch32")
    let stagedAfterAppAccept = sentPayloads.filter { ($0.1["t"] as? String) == "staged_offer" }.count
    try check(stagedAfterAppAccept == stagedBeforeAppAccept, "app accept_offer MUST NOT re-send staged_offer")
    try check(reloaded.promotion(id: appOffer.id)?.state == .promoted, "Accepted .app must transition to .promoted on completion")

    let notice = PromotionNotice(text: "Sent", offerID: appOffer.id)
    let installed = reloaded.promotion(id: appOffer.id)!
    try check(notice.message(in: [installed]) == "Installed \(installed.title) on your phone.", "Install receipt replaces pending instructions")
    try check(notice.message(in: [d3]) == nil, "A different offer cannot inherit this notice")

    let handledDismiss = reloaded.handlePhoneMessage(
        ["t": "dismiss_offer", "offer_id": appDraft.id],
        fromPhoneKey: "phone-abc"
    )
    try check(handledDismiss, "dismiss_offer must be consumed")
    try check(reloaded.promotion(id: appDraft.id)?.state == .dismissed, "Dismissed offer must be .dismissed")

    let d4 = reloaded.stage(kind: .app, targetName: "notes", title: "Notes", summary: "Notes app")
    reloaded.handlePhoneMessage(
        ["t": "offer_status", "offer_id": d4.id, "state": "rolled_back", "error": "First-frame timeout"],
        fromPhoneKey: "phone-abc"
    )
    try check(reloaded.promotion(id: d4.id)?.state == .failed, "rolled_back offer_status must set .failed")
    try check(reloaded.promotion(id: d4.id)?.lastError == "First-frame timeout", "lastError mismatch")

    // The phone says why in `message`; an older one, or this Mac, in `error`.
    let saidWhy = reloaded.stage(kind: .app, targetName: "notes", title: "Notes", summary: "Notes app")
    reloaded.handlePhoneMessage(
        ["t": "offer_status", "offer_id": saidWhy.id, "state": "failed", "pct": 0, "message": "No room on the phone"],
        fromPhoneKey: "phone-abc"
    )
    try check(reloaded.promotion(id: saidWhy.id)?.lastError == "No room on the phone", "A failure told only in message must be kept")

    // A failure on this Mac reaches the phone with its reason in both fields.
    let savedHandler = reloaded.onExecuteAcceptedOffer
    reloaded.onExecuteAcceptedOffer = { _, _, _, done in done(false, "The build stopped") }
    reloaded.handlePhoneMessage(["t": "accept_offer", "offer_id": saidWhy.id], fromPhoneKey: "phone-abc")
    try check(reloaded.promotion(id: saidWhy.id)?.lastError == "The build stopped", "Handler failure must be recorded")
    let told = sentPayloads.last?.1 ?? [:]
    try check(told["state"] as? String == "failed" && told["offer_id"] as? String == saidWhy.id, "The phone must hear of the failure")
    try check(told["error"] as? String == "The build stopped" && told["message"] as? String == "The build stopped",
              "The reason must be in both error and message")
    reloaded.onExecuteAcceptedOffer = savedHandler

    // 5. Physical-phone artifact safety gate (blocks emu-fast & VBDL1)
    var emuFastBlocked = false
    do {
        try PromotionService.validatePhysicalArtifact(url: nil, profile: "emu-fast")
    } catch PromotionSafetyError.emuFastForbidden {
        emuFastBlocked = true
    }
    try check(emuFastBlocked, "emu-fast profile must be blocked for physical phones")

    let emuFastPath = tmp.appendingPathComponent("target/aarch64-unknown-linux-musl/emu-fast/home")
    var emuFastPathBlocked = false
    do {
        try PromotionService.validatePhysicalArtifact(url: emuFastPath, profile: nil)
    } catch PromotionSafetyError.emuFastForbidden {
        emuFastPathBlocked = true
    }
    try check(emuFastPathBlocked, "/emu-fast/ path must be blocked for physical phones")

    let vbdlFile = tmp.appendingPathComponent("bundle.bin")
    try Data("VBDL1\u{00}\u{00}\u{00}".utf8).write(to: vbdlFile)
    var vbdlBlocked = false
    do {
        try PromotionService.validatePhysicalArtifact(url: vbdlFile, profile: "release")
    } catch PromotionSafetyError.vbdl1Forbidden {
        vbdlBlocked = true
    }
    try check(vbdlBlocked, "VBDL1 magic bytes must be blocked for physical phones")

    let cleanELF = tmp.appendingPathComponent("home-release")
    try Data([0x7F, 0x45, 0x4C, 0x46, 0x02, 0x01, 0x01, 0x00]).write(to: cleanELF)
    try PromotionService.validatePhysicalArtifact(url: cleanELF, profile: "release")

    // 6. Revert OS edit invokes rollback callback
    var revertedTargets: [String] = []
    reloaded.onRevertOSEdit = { promo in
        revertedTargets.append(promo.targetName)
    }
    let osEdit = reloaded.stage(kind: .osOverlay, targetName: "music", title: "Music", summary: "Yellow theme")
    reloaded.revert(id: osEdit.id)
    try check(revertedTargets == ["music"], "revert() must invoke onRevertOSEdit for OS overlays")
    try check(reloaded.promotion(id: osEdit.id)?.state == .dismissed, "Reverted draft must be .dismissed")

    // 7. LocalMacOverlaySigner: P-256 key persistence (0600), 65-byte uncompressed pubkey hex, exact VOVL1\0 signing
    let signer1 = try LocalMacOverlaySigner(supportDirectory: tmp)
    let keyPath = tmp.appendingPathComponent("local-mac-overlay.key").path
    try check(fm.fileExists(atPath: keyPath), "local-mac-overlay.key must be persisted")
    let attrs = try fm.attributesOfItem(atPath: keyPath)
    let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
    try check((perms & 0o777) == 0o600, "local-mac-overlay.key must have 0600 permissions, got \(String(perms, radix: 8))")
    try check(signer1.uncompressedPublicKey.count == 65, "Uncompressed P-256 pubkey must be 65 bytes")
    try check(signer1.uncompressedPublicKey.first == 0x04, "Uncompressed P-256 pubkey must start with 0x04")
    try check(signer1.publicKeyHex.count == 130 && signer1.publicKeyHex.hasPrefix("04"), "pubkeyHex must be 130 hex chars starting with 04")

    // Reloading from the same support directory must load the exact same keypair
    let signer2 = try LocalMacOverlaySigner(supportDirectory: tmp)
    try check(signer2.publicKeyHex == signer1.publicKeyHex, "Reloaded LocalMacOverlaySigner must preserve pubkey")

    // Verify exact canonical VOVL1\0 byte layout matches runtime/open/overlay.rs:signing_payload
    let baseBytes = Data((0..<32).map { UInt8($0) })
    let baseHex = LocalMacOverlaySigner.encodeHex(baseBytes)
    let elfBytes = Data("synthetic-release-pie-elf".utf8)
    let shaBytes = LocalMacOverlaySigner.sha256Data(of: elfBytes)
    let seq: UInt64 = 0x0102030405060708
    let payload = try LocalMacOverlaySigner.signingPayload(
        appName: "home",
        arch: "aarch32",
        baseOSDigest: baseBytes,
        localSeq: seq,
        sha256: shaBytes
    )
    var expectedPayload = Data([0x56, 0x4F, 0x56, 0x4C, 0x31, 0x00]) // b"VOVL1\0"
    expectedPayload.append(Data("home".utf8))
    expectedPayload.append(0x00)
    expectedPayload.append(Data("armv7".utf8)) // aarch32 normalized to runtime Arch::as_str() == "armv7"
    expectedPayload.append(0x00)
    expectedPayload.append(baseBytes)
    expectedPayload.append(Data([0x08, 0x07, 0x06, 0x05, 0x04, 0x03, 0x02, 0x01])) // u64 LE
    expectedPayload.append(shaBytes)
    try check(payload == expectedPayload, "Canonical VOVL1\\0 signing payload byte mismatch")

    let sigHex = try signer1.signOverlay(
        appName: "home",
        arch: "aarch64",
        baseOSHex: baseHex,
        localSeq: 42,
        sha256: shaBytes
    )
    try check(sigHex.count == 128, "Expected 64-byte raw r||s hex (128 chars), got \(sigHex.count)")
    try check(
        LocalMacOverlaySigner.verifyOverlaySignature(
            pubkeyHex: signer2.publicKeyHex,
            appName: "home",
            arch: "aarch64",
            baseOSHex: baseHex,
            localSeq: 42,
            sha256: shaBytes,
            signatureHex: sigHex
        ),
        "Valid VOVL1\\0 P-256 signature must verify"
    )
    try check(
        !LocalMacOverlaySigner.verifyOverlaySignature(
            pubkeyHex: signer2.publicKeyHex,
            appName: "home",
            arch: "aarch64",
            baseOSHex: baseHex,
            localSeq: 43,
            sha256: shaBytes,
            signatureHex: sigHex
        ),
        "Tampered localSeq must fail VOVL1\\0 signature verification"
    )
    try check(
        !LocalMacOverlaySigner.verifyOverlaySignature(
            pubkeyHex: signer2.publicKeyHex,
            appName: "settings",
            arch: "aarch64",
            baseOSHex: baseHex,
            localSeq: 42,
            sha256: shaBytes,
            signatureHex: sigHex
        ),
        "Tampered appName must fail VOVL1\\0 signature verification"
    )

    // 9. activePromotionsInSendOrder delivers oldest-first so newest wins the phone's single-slot offer card.
    let orderDir = FileManager.default.temporaryDirectory.appendingPathComponent("promo-order-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: orderDir) }
    let orderSvc = PromotionService(supportDirectory: orderDir)
    let first = orderSvc.stage(kind: .osOverlay, targetName: "music", title: "Music", summary: "v1")
    let second = orderSvc.stage(kind: .osOverlay, targetName: "home", title: "Home", summary: "v2")
    let sendOrder = orderSvc.activePromotionsInSendOrder
    try check(sendOrder.map(\.id) == [first.id, second.id], "Expected oldest-first send order so newest wins single-slot offer")

    // 10. load() hygiene: recover stuck .promoting across app restart + dedup legacy multiple-active slots.
    let hygieneDir = tmp.appendingPathComponent("hygiene", isDirectory: true)
    try fm.createDirectory(at: hygieneDir, withIntermediateDirectories: true)
    let stuckPromoting = StagedPromotion(
        id: "stuck-1",
        kind: .osOverlay,
        targetName: "home",
        title: "Home",
        summary: "Stuck promoting",
        revision: 2,
        screenshotPath: nil,
        state: .promoting,
        createdAt: Date(),
        supersedesId: "dup-old",
        artifactPath: nil,
        workspacePath: nil,
        diffSummary: nil,
        localSeq: 2,
        targetPhoneKey: "phone-abc",
        lastError: nil
    )
    let legacyDupOld = StagedPromotion(
        id: "dup-old",
        kind: .osOverlay,
        targetName: "home",
        title: "Home",
        summary: "Older active duplicate",
        revision: 1,
        screenshotPath: nil,
        state: .staged,
        createdAt: Date().addingTimeInterval(-60),
        supersedesId: nil,
        artifactPath: nil,
        workspacePath: nil,
        diffSummary: nil,
        localSeq: 1,
        targetPhoneKey: nil,
        lastError: nil
    )
    let enc = JSONEncoder()
    enc.dateEncodingStrategy = .iso8601
    let rawSnap = PromotionStoreSnapshot(version: 1, nextLocalSeq: 3, items: [legacyDupOld, stuckPromoting])
    try enc.encode(rawSnap).write(to: hygieneDir.appendingPathComponent("staged-promotions.json"))
    let hygieneSvc = PromotionService(supportDirectory: hygieneDir)
    // (an overlay the phone was taking when the app closed cannot finish: it failed, and can be sent again)
    try check(hygieneSvc.promotion(id: "stuck-1")?.state == .failed, "Stuck .promoting overlay must recover to .failed on load()")
    try check(hygieneSvc.promotion(id: "stuck-1")?.waitingPhone == "phone-abc", "Its phone hears that at its hello")
    try check(hygieneSvc.promotion(id: "dup-old")?.state == .superseded, "Duplicate older active slot must be marked .superseded on load()")
    try check(hygieneSvc.activePromotions.count == 1, "Only 1 active item must remain for slot after load()")

    // 11. Quiet dismissal helpers (Stock OS / Factory Reset / Single-component rollback) never fire onRevertOSEdit.
    var quietRevertCalls = 0
    hygieneSvc.onRevertOSEdit = { _ in quietRevertCalls += 1 }
    _ = hygieneSvc.stage(kind: .osOverlay, targetName: "music", title: "Music", summary: "Yellow")
    _ = hygieneSvc.stage(kind: .osFull, targetName: "os", title: "Custom OS", summary: "Full image")
    let keepApp = hygieneSvc.stage(kind: .app, targetName: "pomodoro", title: "Pomodoro", summary: "Timer")

    try check(hygieneSvc.dismissOSEditIfActive(targetName: "music"), "dismissOSEditIfActive must dismiss active music overlay")
    try check(hygieneSvc.promotion(id: "music")?.state != .dismissed || quietRevertCalls == 0, "Quiet dismiss must not invoke onRevertOSEdit")
    try check(quietRevertCalls == 0, "dismissOSEditIfActive must not fire onRevertOSEdit")
    try check(hygieneSvc.activePromotions.count == 3, "Expected home + os + pomodoro remaining active")

    let osDismissed = hygieneSvc.dismissOSEditsOnStockReset()
    try check(osDismissed == 2, "dismissOSEditsOnStockReset must dismiss home + os (got \(osDismissed))")
    try check(quietRevertCalls == 0, "dismissOSEditsOnStockReset must not fire onRevertOSEdit")
    try check(hygieneSvc.activePromotions.map(\.id) == [keepApp.id], "App draft must survive OS stock reset")

    _ = hygieneSvc.stage(kind: .osOverlay, targetName: "settings", title: "Settings", summary: "Edit")
    let allDismissed = hygieneSvc.dismissAllOnFactoryReset()
    try check(allDismissed == 2, "dismissAllOnFactoryReset must dismiss all active drafts")
    try check(hygieneSvc.activePromotions.isEmpty, "Factory reset dismissal must leave zero active promotions")
    try check(quietRevertCalls == 0, "dismissAllOnFactoryReset must not fire onRevertOSEdit")

    // 12. reconcileStalePromotions & previewDirtyTargets filter ghost OS drafts and orphaned app drafts.
    let existingWS = hygieneDir.appendingPathComponent("ws-live", isDirectory: true)
    try fm.createDirectory(at: existingWS, withIntermediateDirectories: true)
    let existingArtifact = hygieneDir.appendingPathComponent("live.vbdl")
    try Data("VBDL1".utf8).write(to: existingArtifact)

    let ghostOS = hygieneSvc.stage(kind: .osOverlay, targetName: "home", title: "Home", summary: "Old OS edit")
    let ghostFull = hygieneSvc.stage(kind: .osFull, targetName: "os", title: "OS", summary: "Old full edit")
    let orphanApp = hygieneSvc.stage(
        kind: .app,
        targetName: "deleted_app",
        title: "Deleted",
        summary: "Missing files",
        artifactPath: hygieneDir.appendingPathComponent("missing.vbdl").path,
        workspacePath: hygieneDir.appendingPathComponent("missing-ws").path
    )
    let wsFallbackApp = hygieneSvc.stage(
        kind: .app,
        targetName: "ws_app",
        title: "WS App",
        summary: "Rebuildable from workspace",
        artifactPath: hygieneDir.appendingPathComponent("missing2.vbdl").path,
        workspacePath: existingWS.path
    )
    let liveApp = hygieneSvc.stage(
        kind: .app,
        targetName: "live_app",
        title: "Live App",
        summary: "Present on disk",
        artifactPath: existingArtifact.path
    )

    let stockTargets = hygieneSvc.previewDirtyTargets(osOverrideActive: false, isCheckout: false)
    try check(stockTargets.osApps.isEmpty && !stockTargets.hasFullOS, "Stock OS must ignore ghost OS drafts in previewDirtyTargets")
    try check(stockTargets.userApps == Set(["ws_app", "live_app"]), "Orphan app must be excluded from dirty user apps (got \(stockTargets.userApps))")

    let overrideTargets = hygieneSvc.previewDirtyTargets(osOverrideActive: true, isCheckout: false)
    try check(overrideTargets.osApps == Set(["home"]) && overrideTargets.hasFullOS, "Active override must report OS targets")

    let hotswapTargets = hygieneSvc.previewDirtyTargets(osOverrideActive: false, isCheckout: false, liveHotSwappedOSApps: ["home"])
    try check(hotswapTargets.osApps == Set(["home"]), "Live unpersisted hot-swap must retain its OS target")

    let pruned = hygieneSvc.reconcileStalePromotions(osOverrideActive: false, isCheckout: false)
    try check(pruned == 3, "Expected ghostOS + ghostFull + orphanApp reconciled (got \(pruned))")
    try check(hygieneSvc.promotion(id: ghostOS.id)?.state == .dismissed, "ghostOS must be dismissed")
    try check(hygieneSvc.promotion(id: ghostFull.id)?.state == .dismissed, "ghostFull must be dismissed")
    try check(hygieneSvc.promotion(id: orphanApp.id)?.state == .dismissed, "orphanApp must be dismissed")
    try check(hygieneSvc.promotion(id: wsFallbackApp.id)?.state == .staged, "wsFallbackApp must remain staged")
    try check(hygieneSvc.promotion(id: liveApp.id)?.state == .staged, "liveApp must remain staged")

    // A whole system on its way to the phone: its restart is waited for across a relaunch and a Preview reset.
    var acks: [String] = []
    hygieneSvc.sendPhoneJSON = { _, o in
        if o["t"] as? String == "os_ack" { acks.append(o["offer_id"] as? String ?? "") }
        return true
    }
    let system = hygieneSvc.stage(kind: .osFull, targetName: "os", title: "Your VioletOS", summary: "", sourceID: "abc")
    func phoneSays(_ state: String, _ message: String = "") {
        hygieneSvc.handlePhoneMessage(["t": "offer_status", "offer_id": system.id, "state": state, "pct": 40, "message": message],
                                      fromPhoneKey: "phone")
    }
    phoneSays("installing")
    try check(hygieneSvc.promotion(id: system.id)?.state == .staged, "Word about a send that is not under way changes nothing")
    hygieneSvc.setSending(id: system.id, true)
    phoneSays("approving")
    try check(hygieneSvc.progress[system.id]?.line(phone: "Violet") == "Allow it on Violet", "The list follows the phone")
    phoneSays("approving", "Unlock your phone to allow it")
    try check(hygieneSvc.progress[system.id]?.line(phone: "Violet") == "Unlock your phone to allow it", "Also when it is locked")
    phoneSays("restart_ready")
    phoneSays("verifying")
    hygieneSvc.dismissOSEditsOnStockReset()
    let relaunched = PromotionService(supportDirectory: hygieneDir)
    relaunched.reconcileStalePromotions(osOverrideActive: false, isCheckout: false)
    try check(relaunched.promotion(id: system.id)?.state == .awaitingRestart && relaunched.promotion(id: system.id)?.sourceID == "abc",
              "Waiting for the restart must survive")
    // Something newer tried in Preview meanwhile does not end that wait.
    let newer = hygieneSvc.stage(kind: .osFull, targetName: "os", title: "Your VioletOS", summary: "")
    try check(hygieneSvc.promotion(id: system.id)?.state == .awaitingRestart && newer.supersedesId == nil, "A newer draft must leave the wait alone")
    phoneSays("rolled_back")
    try check(hygieneSvc.promotion(id: system.id)?.state == .rolledBack && acks == [system.id], "rolled_back must be kept and acknowledged")
    let third = hygieneSvc.stage(kind: .osFull, targetName: "os", title: "Your VioletOS", summary: "")
    try check(hygieneSvc.activePromotions.filter { $0.kind == .osFull }.map(\.id) == [third.id], "The next draft replaces both")
    hygieneSvc.handlePhoneMessage(["t": "offer_status", "offer_id": "gone", "state": "installed"], fromPhoneKey: "phone")
    try check(acks == [system.id, "gone"], "The result of a system this Mac no longer lists must be acknowledged")
    hygieneSvc.setSending(id: system.id, true)
    phoneSays("restart_ready")
    hygieneSvc.stopWaiting(id: system.id)
    try check(hygieneSvc.promotion(id: system.id)?.state == .dismissed, "stopWaiting must take it off the list")
    let refused = hygieneSvc.stage(kind: .osFull, targetName: "os", title: "Your VioletOS", summary: "")
    _ = try hygieneSvc.offerToPhone(id: refused.id, phoneKey: "phone", macName: "Mac", isPhoneOnline: false)
    let offered = hygieneSvc.flushQueuedOffers(forPhoneKey: "phone", macName: "Mac", osRefusal: "Update VioletOS first.")
    try check(offered.isEmpty && hygieneSvc.promotion(id: refused.id)?.lastError == "Update VioletOS first.",
              "A phone that cannot take a system must not be offered one")

    // The phone repeats an accept after its hello. Only an offer still open here is started by it.
    var started: [String] = []
    hygieneSvc.onExecuteAcceptedOffer = { promo, _, _, _ in started.append(promo.id) }
    let repeated = hygieneSvc.stage(kind: .osFull, targetName: "os", title: "Your VioletOS", summary: "")
    func phoneAccepts(_ id: String, again: Bool = true) {
        var o: [String: Any] = ["t": "accept_offer", "offer_id": id, "kind": "os_full"]
        if again { o["again"] = true }
        hygieneSvc.handlePhoneMessage(o, fromPhoneKey: "phone")
    }
    phoneAccepts(repeated.id)
    try check(started.isEmpty && hygieneSvc.promotion(id: repeated.id)?.state == .staged, "A stopped draft must stay stopped")
    hygieneSvc.markFailed(id: repeated.id, error: "No room")
    phoneAccepts(repeated.id)
    try check(started.isEmpty && hygieneSvc.promotion(id: repeated.id)?.state == .failed, "A failed draft must stay failed")
    _ = try hygieneSvc.offerToPhone(id: repeated.id, phoneKey: "phone", macName: "Mac", isPhoneOnline: false)
    _ = hygieneSvc.flushQueuedOffers(forPhoneKey: "phone", macName: "Mac")
    phoneAccepts(repeated.id)
    try check(started.isEmpty && hygieneSvc.promotion(id: repeated.id)?.state == .offered, "An offer sent anew must wait for a new yes")
    _ = hygieneSvc.flushQueuedOffers(forPhoneKey: "phone", macName: "Mac")
    phoneAccepts(repeated.id)
    phoneAccepts(repeated.id)
    try check(started == [repeated.id] && hygieneSvc.promotion(id: repeated.id)?.state == .promoting, "An accept that was lost must start it, once")

    // An offer sent just after the phone went away reached nobody: its next hello gets it again, once.
    hygieneSvc.setSending(id: repeated.id, false)
    var offers: [String] = []
    let quiet = hygieneSvc.sendPhoneJSON
    hygieneSvc.sendPhoneJSON = { _, o in
        if o["t"] as? String == "staged_offer" { offers.append(o["offer_id"] as? String ?? "") }
        return true
    }
    _ = try hygieneSvc.offerToPhone(id: repeated.id, phoneKey: "phone", macName: "Mac", isPhoneOnline: true)
    _ = hygieneSvc.flushQueuedOffers(forPhoneKey: "phone", macName: "Mac")
    try check(offers == [repeated.id, repeated.id], "An offer nobody answered must be sent again")
    hygieneSvc.handlePhoneMessage(["t": "offer_status", "offer_id": repeated.id, "state": "ready", "pct": 0], fromPhoneKey: "phone")
    _ = hygieneSvc.flushQueuedOffers(forPhoneKey: "phone", macName: "Mac")
    try check(offers.count == 2 && hygieneSvc.promotion(id: repeated.id)?.state == .offered, "An answered offer must not be sent again")
    hygieneSvc.sendPhoneJSON = quiet

    // One that was discarded here, or is no longer listed, is not built, and its card on the phone goes.
    hygieneSvc.setSending(id: repeated.id, false)
    _ = try hygieneSvc.offerToPhone(id: repeated.id, phoneKey: "phone", macName: "Mac", isPhoneOnline: true)
    hygieneSvc.dismissOSEditsOnStockReset()
    var cancelled: [String] = []
    hygieneSvc.sendPhoneJSON = { _, o in
        if o["t"] as? String == "os_cancel" { cancelled.append(o["offer_id"] as? String ?? "") }
        return true
    }
    started = []
    phoneAccepts(repeated.id, again: false)
    phoneAccepts(repeated.id)
    phoneAccepts("long gone", again: false)
    hygieneSvc.handlePhoneMessage(["t": "accept_offer", "offer_id": "an app", "kind": "app"], fromPhoneKey: "phone")
    try check(started.isEmpty && hygieneSvc.promotion(id: repeated.id)?.state == .dismissed, "A discarded system must not be built")
    try check(cancelled == [repeated.id, repeated.id, "long gone"], "The phone must hear that it is off: \(cancelled)")

    // The phone does not take an offer while a system on it waits to start: the draft says so and can be sent again.
    let busy = "Restart the phone first. Another build waits to start"
    for (kind, target) in [(PromotionKind.app, "notes"), (.osOverlay, "home"), (.osFull, "os")] {
        let draft = hygieneSvc.stage(kind: kind, targetName: target, title: "T", summary: "")
        let sent = PromotionNotice(text: "Continue on Violet.", offerID: draft.id)
        for _ in 0..<2 {
            let open = try hygieneSvc.offerToPhone(id: draft.id, phoneKey: "phone", macName: "Mac", isPhoneOnline: true)
            try check(open.state == .offered && open.lastError == nil, "\(kind): it can be sent, also after a refusal")
            try check(sent.message(in: hygieneSvc.items) == (kind == .app ? "Tap Install on your phone to add T." : sent.text), "\(kind): where to go on")
            hygieneSvc.handlePhoneMessage(["t": "offer_status", "offer_id": draft.id, "state": "failed", "pct": 0, "error": busy, "message": busy],
                                          fromPhoneKey: "phone")
            let refused = hygieneSvc.promotion(id: draft.id)
            try check(refused?.state == .failed && refused?.lastError == busy && refused?.targetPhoneKey == "phone", "\(kind): refused, with the reason")
            try check(sent.message(in: hygieneSvc.items) == busy, "\(kind): the notice no longer says to go on at the phone")
        }
    }

    try tryFirst()
    try lateWordFromPhone()
    try macAppRestartedMidSend()
    try offersThatWentNowhere()
    try offersInTurn()
    try removedOfferTold()
    try phoneWentAwayMidInstall()
    try sendsOnlyWhatIsStillWanted()

    print("PromotionServiceHost: ALL PASSED")
}

/// A service on its own directory whose phone is online while `online` says so; it keeps what was sent.
private final class Rig {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rig-\(UUID().uuidString)")
    var svc: PromotionService
    var online = true
    var heard: [[String: Any]] = []

    init() {
        svc = PromotionService(supportDirectory: dir)
        wire()
    }

    deinit { try? FileManager.default.removeItem(at: dir) }

    /// The app started again on the same directory.
    func relaunch() {
        svc = PromotionService(supportDirectory: dir)
        wire()
    }

    func wire() {
        svc.sendPhoneJSON = { [unowned self] _, o in
            guard self.online else { return false }
            self.heard.append(o)
            return true
        }
        svc.phoneIsOnline = { [unowned self] _ in self.online }
        // The build streams it at once; the phone's word comes later.
        svc.onExecuteAcceptedOffer = { _, _, _, done in done(true, "streamed") }
    }

    /// Staged, offered to a phone ("p" unless said) and accepted there.
    func accepted(_ kind: PromotionKind, _ name: String, on phone: String = "p") throws -> String {
        let id = svc.stage(kind: kind, targetName: name, title: name.capitalized, summary: "").id
        _ = try svc.offerToPhone(id: id, phoneKey: phone, macName: "Mac", isPhoneOnline: true)
        svc.handlePhoneMessage(["t": "accept_offer", "offer_id": id], fromPhoneKey: phone)
        return id
    }

    func says(_ o: [String: Any]) { svc.handlePhoneMessage(o, fromPhoneKey: "p") }

    func status(_ id: String, _ state: String, _ pct: Int = 0) {
        says(["t": "offer_status", "offer_id": id, "state": state, "pct": pct])
    }

    func state(_ id: String) -> PromotionState? { svc.promotion(id: id)?.state }

    /// What the phone heard ending `id`.
    func ends(_ id: String) -> [String] {
        heard.filter { $0["t"] as? String == "offer_status" && $0["offer_id"] as? String == id }.compactMap { $0["state"] as? String }
    }
}

/// Word from the phone still on its way after a draft was removed, installed or replaced brings nothing back.
private func lateWordFromPhone() throws {
    let rig = Rig()
    let overlay = try rig.accepted(.osOverlay, "miniatures")
    rig.status(overlay, "installing", 50)
    try check(rig.state(overlay) == .promoting, "Installing")
    rig.says(["t": "dismiss_offer", "offer_id": overlay])
    rig.status(overlay, "installing", 95)
    try check(rig.state(overlay) == .dismissed, "A late installing must not bring a removed overlay back: \(String(describing: rig.state(overlay)))")
    rig.status(overlay, "failed")
    try check(rig.state(overlay) == .dismissed, "Nor a late failure: \(String(describing: rig.state(overlay)))")

    // The build ending after the owner removed it does not bring it back as failed, nor tells the phone.
    rig.heard = []
    rig.svc.fail(id: overlay, phoneKey: "p", reason: "Stopped on your phone.")
    try check(rig.state(overlay) == .dismissed && rig.ends(overlay).isEmpty, "A removed draft stays removed when its build ends")
    rig.svc.markFailed(id: overlay, error: "x")
    try check(rig.state(overlay) == .dismissed, "markFailed leaves a removed draft alone")

    let app = try rig.accepted(.app, "notes")
    try check(rig.state(app) == .promoted, "An app is installed")
    rig.status(app, "installing", 40)
    try check(rig.state(app) == .promoted, "A late installing leaves an installed app alone")

    // What the phone really has still counts.
    let again = try rig.accepted(.osOverlay, "clock")
    rig.says(["t": "dismiss_offer", "offer_id": again])
    rig.status(again, "installed", 100)
    try check(rig.state(again) == .promoted, "The phone has it after all")
}

/// The app quit while an overlay was going to the phone: it comes back failed, and the phone's card ends at its hello.
private func macAppRestartedMidSend() throws {
    let rig = Rig()
    let overlay = try rig.accepted(.osOverlay, "miniatures")
    rig.status(overlay, "installing", 90)
    rig.online = false
    rig.relaunch()
    let back = rig.svc.promotion(id: overlay)
    try check(back?.state == .failed && back?.lastError?.isEmpty == false,
              "After a restart the overlay is failed with a reason: \(String(describing: back?.state))")
    try check(!rig.svc.activePromotions.contains { [.offered, .promoting, .queued].contains($0.state) }, "Nothing holds up the next send")
    rig.online = true
    rig.heard = []
    _ = rig.svc.flushQueuedOffers(forPhoneKey: "p", macName: "Mac")
    try check(rig.ends(overlay) == ["failed"], "The phone hears it ended: \(rig.ends(overlay))")
    _ = rig.svc.flushQueuedOffers(forPhoneKey: "p", macName: "Mac")
    try check(rig.ends(overlay) == ["failed"], "Only once: \(rig.ends(overlay))")
}

/// No offer is out for good: one the phone replaced, never answered, or had out when the app closed can be sent
/// again, and an offer waiting on the phone does not hold up another.
private func offersThatWentNowhere() throws {
    // The phone holds one card: the offer it shows now took the place of the one before.
    var rig = Rig()
    let app = rig.svc.stage(kind: .app, targetName: "miniatures", title: "Miniatures", summary: "").id
    _ = try rig.svc.offerToPhone(id: app, phoneKey: "p", macName: "Mac", isPhoneOnline: true)
    rig.status(app, "ready")
    try check(rig.state(app) == .offered, "Offered and shown")
    let overlay = rig.svc.stage(kind: .osOverlay, targetName: "miniatures", title: "Miniatures OS", summary: "").id
    _ = try rig.svc.offerToPhone(id: overlay, phoneKey: "p", macName: "Mac", isPhoneOnline: true)
    let other = try rig.accepted(.app, "notes", on: "q")
    rig.status(overlay, "building", 10)
    try check(rig.state(overlay) == .offered, "The new offer is out")
    let back = rig.svc.promotion(id: app)
    try check(back?.state == .staged && back?.lastError?.contains("in its place") == true,
              "The offer the phone no longer shows goes back to Send: \(String(describing: back?.state))")
    try check(rig.state(other) != .staged, "Another phone's send is left alone")

    // Never answered by a phone this Mac has: back to Send after the time limit, and not before.
    rig = Rig()
    let quiet = rig.svc.stage(kind: .app, targetName: "timer", title: "Timer", summary: "").id
    _ = try rig.svc.offerToPhone(id: quiet, phoneKey: "p", macName: "Mac", isPhoneOnline: true)
    try check(rig.svc.expireUnanswered(now: Date().addingTimeInterval(30)).isEmpty && rig.state(quiet) == .offered, "Still in time")
    let later = Date().addingTimeInterval(PromotionService.answerTimeout + 1)
    try check(rig.svc.expireUnanswered(now: later) == [quiet], "Late")
    try check(rig.state(quiet) == .staged && rig.svc.promotion(id: quiet)?.lastError == "Your phone didn’t answer. Send it again.",
              "Back to Send, saying why")
    // Answered in time: it stays, however long its owner takes on the phone.
    let shown = rig.svc.stage(kind: .app, targetName: "clock", title: "Clock", summary: "").id
    _ = try rig.svc.offerToPhone(id: shown, phoneKey: "p", macName: "Mac", isPhoneOnline: true)
    rig.status(shown, "ready")
    try check(rig.svc.expireUnanswered(now: later.addingTimeInterval(3600)).isEmpty && rig.state(shown) == .offered, "Answered: it waits on the phone")
    // To a phone that is away it is sent again at the hello instead.
    let away = rig.svc.stage(kind: .app, targetName: "notes", title: "Notes", summary: "").id
    _ = try rig.svc.offerToPhone(id: away, phoneKey: "p", macName: "Mac", isPhoneOnline: true)
    rig.online = false
    try check(rig.svc.expireUnanswered(now: Date().addingTimeInterval(PromotionService.answerTimeout + 1)).isEmpty, "Away: kept")
    rig.online = true
    rig.heard = []
    _ = rig.svc.flushQueuedOffers(forPhoneKey: "p", macName: "Mac")
    try check(rig.heard.contains { $0["t"] as? String == "staged_offer" && $0["offer_id"] as? String == away }, "Sent again at the hello")

    // Out when the app closed: what was not answered is not known to have arrived.
    rig = Rig()
    let first = rig.svc.stage(kind: .app, targetName: "a", title: "A", summary: "").id
    _ = try rig.svc.offerToPhone(id: first, phoneKey: "p", macName: "Mac", isPhoneOnline: true)
    let second = rig.svc.stage(kind: .app, targetName: "b", title: "B", summary: "").id
    _ = try rig.svc.offerToPhone(id: second, phoneKey: "p", macName: "Mac", isPhoneOnline: true)
    let built = rig.svc.stage(kind: .osOverlay, targetName: "c", title: "C", summary: "").id
    _ = try rig.svc.offerToPhone(id: built, phoneKey: "p", macName: "Mac", isPhoneOnline: true)
    rig.online = false
    rig.relaunch()
    try check(rig.state(first) == .staged, "The older of two offers to one phone goes back to Send")
    try check(rig.state(second) == .offered, "The newest app offer is still out")
    let lost = rig.svc.promotion(id: built)
    try check(lost?.state == .staged && lost?.lastError?.isEmpty == false, "An overlay whose build closed with the app goes back to Send")
    rig.online = true
    rig.heard = []
    _ = rig.svc.flushQueuedOffers(forPhoneKey: "p", macName: "Mac")
    try check(rig.heard.contains { $0["t"] as? String == "staged_offer" && $0["offer_id"] as? String == second }, "Offered again at the hello")
    try check(rig.ends(built) == ["cleared"], "The overlay's card on the phone ends: \(rig.ends(built))")
    try check(!rig.heard.contains { $0["t"] as? String == "staged_offer" && $0["offer_id"] as? String == first }, "The older one is not")
}

/// Answers that come in out of turn, and whole systems, after the review of the above.
private func offersInTurn() throws {
    // Two out at once: the phone shows the later one, and only the earlier goes back to Send, whatever order
    // the answers come in.
    var rig = Rig()
    let a = rig.svc.stage(kind: .app, targetName: "a", title: "A", summary: "").id
    let b = rig.svc.stage(kind: .app, targetName: "b", title: "B", summary: "").id
    _ = try rig.svc.offerToPhone(id: a, phoneKey: "p", macName: "Mac", isPhoneOnline: true)
    _ = try rig.svc.offerToPhone(id: b, phoneKey: "p", macName: "Mac", isPhoneOnline: true)
    rig.status(a, "ready")
    try check(rig.state(a) == .offered && rig.state(b) == .offered, "An earlier answer resets nothing sent after it")
    rig.status(b, "ready")
    try check(rig.state(a) == .staged && rig.state(b) == .offered, "The later answer resets the earlier offer")
    rig.status(a, "ready")
    try check(rig.state(b) == .offered, "A late echo of the earlier offer leaves the later alone")

    // A whole system shown in an app's place resets the app.
    rig = Rig()
    let app = rig.svc.stage(kind: .app, targetName: "notes", title: "Notes", summary: "").id
    _ = try rig.svc.offerToPhone(id: app, phoneKey: "p", macName: "Mac", isPhoneOnline: true)
    rig.status(app, "ready")
    let system = rig.svc.stage(kind: .osFull, targetName: "os", title: "System", summary: "").id
    _ = try rig.svc.offerToPhone(id: system, phoneKey: "p", macName: "Mac", isPhoneOnline: true)
    rig.svc.handlePhoneMessage(["t": "offer_status", "offer_id": system, "state": "ready", "pct": 0], fromPhoneKey: "p")
    try check(rig.state(app) == .staged && rig.state(system) == .offered, "The system's card took the app's place")

    // Out when the app closed: a whole system is not sent again (its card repeats the owner's answer itself),
    // and an older offer beside it goes back to Send rather than over its card.
    rig = Rig()
    let older = rig.svc.stage(kind: .app, targetName: "clock", title: "Clock", summary: "").id
    _ = try rig.svc.offerToPhone(id: older, phoneKey: "p", macName: "Mac", isPhoneOnline: true)
    let newer = rig.svc.stage(kind: .osFull, targetName: "os", title: "System", summary: "").id
    _ = try rig.svc.offerToPhone(id: newer, phoneKey: "p", macName: "Mac", isPhoneOnline: true)
    rig.online = false
    rig.relaunch()
    try check(rig.state(newer) == .offered && rig.state(older) == .staged, "The system stays offered; the app goes back to Send")
    rig.online = true
    rig.heard = []
    _ = rig.svc.flushQueuedOffers(forPhoneKey: "p", macName: "Mac")
    try check(!rig.heard.contains { $0["t"] as? String == "staged_offer" }, "Nothing offered over it: \(rig.heard)")
    rig.svc.handlePhoneMessage(["t": "accept_offer", "offer_id": newer, "kind": "os_full", "again": true], fromPhoneKey: "p")
    try check(rig.state(newer) == .promoting, "The owner's repeated tap is taken")
    // One that never reached the phone: no answer comes, and it goes back to Send in time.
    rig = Rig()
    let lost = rig.svc.stage(kind: .osFull, targetName: "os", title: "System", summary: "").id
    _ = try rig.svc.offerToPhone(id: lost, phoneKey: "p", macName: "Mac", isPhoneOnline: true)
    rig.relaunch()
    rig.heard = []
    _ = rig.svc.flushQueuedOffers(forPhoneKey: "p", macName: "Mac")
    try check(!rig.heard.contains { $0["t"] as? String == "staged_offer" }, "Not sent again")
    _ = rig.svc.expireUnanswered(now: Date().addingTimeInterval(PromotionService.answerTimeout + 1))
    try check(rig.state(lost) == .staged, "Back to Send: \(String(describing: rig.state(lost)))")
}

/// The phone went away while it took an overlay (its Agent died at 90%): the draft fails here so it can be
/// sent again, nothing else waits behind it, and the phone's card ends once it is back.
private func phoneWentAwayMidInstall() throws {
    let rig = Rig()
    let overlay = try rig.accepted(.osOverlay, "miniatures")
    rig.status(overlay, "installing", 90)
    try check(rig.state(overlay) == .promoting, "Installing")
    let system = try rig.accepted(.osFull, "os")
    try check(rig.state(system) == .promoting, "A whole system on its way")
    let other = try rig.accepted(.osOverlay, "elsewhere", on: "q")

    rig.online = false
    let ended = rig.svc.phoneLeft("p")
    try check(ended == [overlay], "Only the overlay for that phone ends: \(ended)")
    let failed = rig.svc.promotion(id: overlay)
    try check(failed?.state == .failed && failed?.lastError == "Your phone went away while Miniatures was installing. Send it again.",
              "Failed, saying why: \(String(describing: failed?.lastError))")
    try check(rig.state(system) == .promoting, "OwnerOSInstaller keeps the whole system")
    try check(rig.state(other) == .promoting, "Another phone's send goes on")
    try check(!rig.svc.stillSending(overlay), "Nothing more goes for it")

    rig.online = true
    rig.heard = []
    _ = rig.svc.flushQueuedOffers(forPhoneKey: "p", macName: "Mac")
    try check(rig.ends(overlay) == ["failed"], "The phone's card ends at its hello: \(rig.ends(overlay))")
    _ = rig.svc.flushQueuedOffers(forPhoneKey: "p", macName: "Mac")
    try check(rig.ends(overlay) == ["failed"], "Only once: \(rig.ends(overlay))")

    // Sent again: it is offered anew, and no old word ends the new card.
    rig.heard = []
    _ = try rig.svc.offerToPhone(id: overlay, phoneKey: "p", macName: "Mac", isPhoneOnline: true)
    try check(rig.state(overlay) == .offered && rig.ends(overlay).isEmpty, "Offered again")
}

/// The overlay build checks the draft before each word and before it streams the overlay.
private func sendsOnlyWhatIsStillWanted() throws {
    let rig = Rig()
    let overlay = try rig.accepted(.osOverlay, "miniatures")
    try check(rig.svc.stillSending(overlay), "Accepted: it goes")
    rig.says(["t": "dismiss_offer", "offer_id": overlay])
    try check(!rig.svc.stillSending(overlay), "Removed on the phone: it does not")
    rig.status(overlay, "installing", 95)
    try check(!rig.svc.stillSending(overlay), "Nor after late word from the phone")
    try check(!rig.svc.stillSending("long gone"), "Nor what this Mac no longer lists")
}

/// An offer the owner removes here before the phone answered: its card on the phone ends.
private func removedOfferTold() throws {
    let rig = Rig()
    let id = rig.svc.stage(kind: .osOverlay, targetName: "miniatures", title: "Miniatures", summary: "").id
    _ = try rig.svc.offerToPhone(id: id, phoneKey: "p", macName: "Mac", isPhoneOnline: true)
    rig.online = false
    rig.svc.revert(id: id)
    try check(rig.state(id) == .dismissed, "Removed")
    rig.online = true
    rig.heard = []
    _ = rig.svc.flushQueuedOffers(forPhoneKey: "p", macName: "Mac")
    try check(rig.ends(id) == ["cleared"], "The phone's card ends at its hello: \(rig.ends(id))")

    // So too a whole system it was offered: Remove shows for it as well.
    let system = rig.svc.stage(kind: .osFull, targetName: "os", title: "System", summary: "").id
    _ = try rig.svc.offerToPhone(id: system, phoneKey: "p", macName: "Mac", isPhoneOnline: true)
    rig.online = false
    rig.svc.revert(id: system)
    rig.online = true
    rig.heard = []
    _ = rig.svc.flushQueuedOffers(forPhoneKey: "p", macName: "Mac")
    let cancels = rig.heard.filter { $0["t"] as? String == "os_cancel" && $0["offer_id"] as? String == system }
    try check(cancels.count == 1, "The phone's system card ends at its hello: \(rig.heard)")
}

/// A whole system the phone's owner tries first: shown until it is kept or the phone went back.
private func tryFirst() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("try-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    var svc = PromotionService(supportDirectory: dir)
    var heard: [[String: Any]] = []
    func wire() {
        svc.sendPhoneJSON = { _, o in heard.append(o); return true }
        svc.onExecuteAcceptedOffer = { _, _, _, _ in }
    }
    func offers() -> [[String: Any]] { heard.filter { $0["t"] as? String == "staged_offer" } }
    func acks() -> Int { heard.filter { $0["t"] as? String == "os_ack" }.count }
    func system(_ canTry: Bool?) -> StagedPromotion {
        svc.stage(kind: .osFull, targetName: "os", title: "Your VioletOS", summary: "", canTry: canTry)
    }
    func send(_ id: String, phoneTries: Bool = true) throws {
        _ = try svc.offerToPhone(id: id, phoneKey: "phone", macName: "Mac", isPhoneOnline: true, phoneTries: phoneTries)
    }
    func says(_ id: String, _ state: String) {
        svc.handlePhoneMessage(["t": "offer_status", "offer_id": id, "state": state, "pct": 0], fromPhoneKey: "phone")
    }
    func accepts(_ id: String, _ more: [String: Any]) {
        svc.handlePhoneMessage(["t": "accept_offer", "offer_id": id, "kind": "os_full"].merging(more) { $1 }, fromPhoneKey: "phone")
    }
    wire()

    // Offered only where the phone and the build both have it.
    for (draft, phone, can) in [(true, true, true), (true, false, false), (false, true, false), (nil, true, false)] as [(Bool?, Bool, Bool)] {
        heard = []
        try send(system(draft).id, phoneTries: phone)
        try check((offers().first?["can_try"] as? Int == 1) == can, "can_try for \(String(describing: draft)) and \(phone)")
    }
    let app = svc.stage(kind: .app, targetName: "notes", title: "Notes", summary: "", canTry: true)
    heard = []
    try send(app.id)
    try check(offers().first?["can_try"] == nil, "An app has none")

    // Tried: it is on the list, nothing else is sent, and a newer draft leaves it alone.
    let id = system(true).id
    _ = try svc.offerToPhone(id: id, phoneKey: "phone", macName: "Mac", isPhoneOnline: false)
    heard = []
    _ = svc.flushQueuedOffers(forPhoneKey: "phone", macName: "Mac", phoneTries: true)
    try check(offers().last?["can_try"] as? Int == 1, "Also when it was queued")
    accepts(id, ["try": 1])
    try check(svc.promotion(id: id)?.state == .promoting && svc.promotion(id: id)?.asTry == true, "The owner chose to try it")
    says(id, "restart_ready")
    let notice = PromotionNotice(text: "x", offerID: id)
    try check(notice.message(in: svc.items) == "Restart your phone to try Your VioletOS.", "What to do next")
    for _ in 0..<2 { says(id, "trying") }
    svc = PromotionService(supportDirectory: dir)
    wire()
    svc.dismissOSEditsOnStockReset()
    let newer = system(true)
    try check(svc.promotion(id: id)?.state == .trying && acks() == 0 && newer.supersedesId == nil, "Trying, over a relaunch and a newer draft")
    try check(svc.isTrying(phoneKey: "phone") && !svc.isTrying(phoneKey: "other") && !svc.isTrying(phoneKey: nil), "On that phone only")
    for refused in [newer.id, app.id] {
        do {
            try send(refused)
            try check(false, "Nothing is sent while a system is tried")
        } catch let why as PromotionSafetyError {
            try check(why.localizedDescription == PromotionService.tryingFirst, "\(why)")
        }
    }
    accepts(id, ["again": true, "try": 1])
    try check(svc.promotion(id: id)?.state == .trying, "A repeated accept changes nothing")

    // Kept: said as such, with the way back.
    says(id, "installed")
    try check(svc.promotion(id: id)?.state == .promoted && acks() == 1, "Kept")
    try check(svc.installedNotice == "Your VioletOS was kept on your phone. To go back, open Settings > Updates on the phone.", "\(svc.installedNotice ?? "-")")

    // Went back as planned: no failure, acknowledged, and it can be sent again, then for good.
    try send(newer.id)
    accepts(newer.id, ["try": 1])
    let clock = svc.stage(kind: .app, targetName: "clock", title: "Clock", summary: "").id
    _ = try svc.offerToPhone(id: clock, phoneKey: "phone", macName: "Mac", isPhoneOnline: false)
    says(newer.id, "restart_ready")
    heard = []
    _ = svc.flushQueuedOffers(forPhoneKey: "phone", macName: "Mac", phoneTries: true)
    try check(offers().isEmpty && svc.promotion(id: clock)?.state == .queued, "The hello after the restart comes first")
    says(newer.id, "trying")
    _ = svc.flushQueuedOffers(forPhoneKey: "phone", macName: "Mac", phoneTries: true)
    try check(offers().isEmpty, "Nor while it is tried")
    says(newer.id, "went_back")
    // (with the Notes offer the phone never answered before the relaunch: it is owed again too)
    try check(offers().compactMap { $0["offer_id"] as? String } == [app.id, clock] && svc.promotion(id: clock)?.state == .offered,
              "It goes once the try is over: \(offers().compactMap { $0["offer_id"] as? String })")
    let back = svc.promotion(id: newer.id)
    try check(back?.state == .wentBack && back?.lastError == nil && acks() == 1 && !svc.isTrying(phoneKey: "phone"), "Went back")
    try check(PromotionNotice(text: "x", offerID: newer.id).message(in: svc.items) == "Your phone went back to the system from before.", "Said so")
    try send(newer.id)
    accepts(newer.id, [:])
    try check(svc.promotion(id: newer.id)?.state == .promoting && svc.promotion(id: newer.id)?.asTry == false, "For good this time")
    says(newer.id, "restart_ready")
    try check(PromotionNotice(text: "x", offerID: newer.id).message(in: svc.items) == "Restart your phone to finish installing Your VioletOS.", "Installing")
    says(newer.id, "trying")
    svc.stopWaiting(id: newer.id)
    says(newer.id, "trying")
    try check(svc.promotion(id: newer.id)?.state == .dismissed, "Taken off the list")

    // An entry a later version wrote is left out; the others stay.
    var saved = try String(contentsOf: svc.storeURL, encoding: .utf8)
    try check(saved.contains("\"state\" : \"dismissed\""), "Saved")
    saved = saved.replacingOccurrences(of: "\"state\" : \"dismissed\"", with: "\"state\" : \"from_tomorrow\"")
    try Data(saved.utf8).write(to: svc.storeURL)
    let reloaded = PromotionService(supportDirectory: dir)
    try check(reloaded.promotion(id: newer.id) == nil && reloaded.promotion(id: id)?.state == .promoted, "Only the unknown one is lost")
}

@main
struct PromotionServiceHost {
    static func main() {
        do {
            try runAll()
        } catch {
            fputs("PromotionServiceHost FAILED: \(error)\n", stderr)
            exit(1)
        }
    }
}
