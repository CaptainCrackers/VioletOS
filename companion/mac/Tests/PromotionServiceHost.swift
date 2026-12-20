// Standalone pure-Foundation host test for PromotionService:
// 1. Single-slot superseding by (kind, targetName) with monotonic revision++ and supersedesId chain
// 2. Persistence to <support>/staged-promotions.json and reload
// 3. Offline queueing and automatic flush on phone reconnect (staged_offer JSON)
// 4. PhoneLink responses (accept_offer -> onExecuteAcceptedOffer without looping staged_offer; dismiss_offer; offer_status)
// 5. Physical-phone artifact safety gate (blocking emu-fast and VBDL1)
// 6. Revert / revertAllActive OS rollback callback
// 7. LocalMacOverlaySigner: P-256 key persistence (0600), 65-byte uncompressed pubkey hex, exact VOVL1\0 canonical bytes & signature verification
// 8. A phone that pulls (docs/offer-pull.md): offer_list, offer_status, blob_need and 0x36, blobs pruned at launch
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
    try testAppOfferPreflight()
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
    try pullOffers()
    try pullFixes()
    try pullGensAndSystems()
    try pullHandOvers()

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

/// docs/offer-pull.md: to a phone that pulls, this Mac publishes one item and serves its bytes; the phone says how it fares.
private func pullOffers() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("pull-\(UUID().uuidString)")
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }

    var svc = PromotionService(supportDirectory: dir)
    var online = true
    var heard: [[String: Any]] = []
    var pieces: [Data] = []
    var base = String(repeating: "ab", count: 32)
    var builds: [String] = []
    var executed = 0
    func wire() {
        svc.phoneOffersPull = { $0 == "p" }
        svc.phoneOverlayBase = { _ in base }
        svc.sendPhoneJSON = { _, o in
            guard online else { return false }
            heard.append(o)
            return true
        }
        svc.sendPhoneBulk = { _, kind, body in
            guard kind == 0x36, online else { return false }
            pieces.append(body)
            return true
        }
        svc.buildOverlay = { item, _ in builds.append(item.id) }
        svc.onExecuteAcceptedOffer = { _, _, _, _ in executed += 1 }
        svc.blobPiece = 1000
    }
    wire()
    func lists() -> [[[String: Any]]] {
        heard.filter { $0["t"] as? String == "offer_list" }.map { $0["items"] as? [[String: Any]] ?? [] }
    }
    func listed() -> [String]? { lists().last?.compactMap { $0["offer_id"] as? String } }
    func says(_ o: [String: Any]) { svc.handlePhoneMessage(o, fromPhoneKey: "p") }
    func status(_ id: String, _ state: String, _ pct: Int = 0, _ message: String? = nil) {
        var o: [String: Any] = ["t": "offer_status", "offer_id": id, "state": state, "pct": pct]
        if let message { o["message"] = message }
        says(o)
    }
    func app(_ name: String) throws -> String {
        let file = dir.appendingPathComponent("\(name).bin")
        try Data(String(repeating: "\(name) program bytes ", count: 400).utf8).write(to: file)
        return svc.stage(kind: .app, targetName: name, title: name.capitalized, summary: "", artifactPath: file.path).id
    }
    func publish(_ id: String) throws -> StagedPromotion {
        try svc.offerToPhone(id: id, phoneKey: "p", macName: "Mac", baseVersion: 7, isPhoneOnline: online)
    }

    // Published while the phone is away: nothing queued, it goes at the hello, with its blob made at once.
    online = false
    let notes = try app("notes")
    let away = try publish(notes)
    let raw = try Data(contentsOf: dir.appendingPathComponent("notes.bin"))
    try check(away.state == .offered && away.publishedTo == "p" && heard.isEmpty, "Published while away: \(away.state)")
    let blob = try unwrap(away.blob, "An app's blob is made at once")
    let onWire = try Data(contentsOf: dir.appendingPathComponent("blobs/\(blob.sha256)"))
    try check(blob.encoding == "deflate" && blob.size == onWire.count && onWire.count < raw.count, "Deflated like install")
    try check(blob.bytes == raw.count && blob.rawSha256 == LocalMacOverlaySigner.encodeHex(LocalMacOverlaySigner.sha256Data(of: raw)), "Raw size and sha")
    try check(blob.sha256 == LocalMacOverlaySigner.encodeHex(LocalMacOverlaySigner.sha256Data(of: onWire)), "Named by its own sha")
    online = true
    svc.pullHello(phoneKey: "p", macName: "Mac", baseVersion: 7)
    try check(lists().count == 1 && heard.count == 1, "One list at the hello, nothing else: \(heard)")
    let item = try unwrap(lists().last?.first, "The item")
    let sentBlob = item["blob"] as? [String: Any]
    try check(item["offer_id"] as? String == notes && item["build"] as? String == "ready" && item["base_version"] as? Int == 7
              && item["kind"] as? String == "app" && heard[0]["mac_name"] as? String == "Mac", "The list: \(item)")
    try check(sentBlob?["sha256"] as? String == blob.sha256 && sentBlob?["encoding"] as? String == "deflate"
              && sentBlob?["raw_sha256"] as? String == blob.rawSha256 && sentBlob?["bytes"] as? Int == raw.count, "Its blob: \(sentBlob ?? [:])")
    svc.pullHello(phoneKey: "p", macName: "Mac", baseVersion: 7)
    try check(lists().count == 2 && listed() == [notes], "Each hello hears the whole list again")

    // blob_need: 0x36 pieces in order, sha prefix and offset first.
    says(["t": "blob_need", "sha256": blob.sha256, "offset": 0, "len": 2500])
    try check(pieces.count == Int(ceil(Double(min(2500, onWire.count)) / 1000)), "Pieces of at most blobPiece: \(pieces.count)")
    var joined = Data()
    for piece in pieces {
        try check(piece.prefix(8) == LocalMacOverlaySigner.decodeHex(blob.sha256)!.prefix(8), "sha256[0..8]")
        let at = piece.dropFirst(8).prefix(8).enumerated().reduce(0) { $0 | Int($1.element) << (8 * $1.offset) }
        try check(at == joined.count, "offset u64 LE in order: \(at)")
        joined.append(piece.dropFirst(16))
    }
    try check(joined == onWire.prefix(min(2500, onWire.count)), "The bytes asked for")
    pieces = []
    says(["t": "blob_need", "sha256": blob.sha256, "offset": onWire.count - 10, "len": 10_000_000])
    try check(pieces.count == 1 && pieces[0].count == 16 + 10, "The rest, no further")
    pieces = []
    let before = heard.count
    says(["t": "blob_need", "sha256": String(repeating: "0", count: 64), "offset": 0, "len": 100])
    says(["t": "blob_need", "sha256": "../staged-promotions.json", "offset": 0, "len": 100])
    try check(pieces.isEmpty && heard.dropFirst(before).map { $0["t"] as? String } == ["blob_missing", "blob_missing"]
              && heard.last?["sha256"] as? String == "../staged-promotions.json", "blob_missing")

    // The phone's states map straight on, any number of times; an accept pushes nothing.
    let listsBefore = lists().count
    status(notes, "ready")
    status(notes, "accepted")
    says(["t": "accept_offer", "offer_id": notes, "kind": "app"])
    try check(svc.promotion(id: notes)?.state == .offered && executed == 0, "Accepted: the phone pulls, the Mac pushes nothing")
    status(notes, "downloading", 40)
    status(notes, "downloading", 40)
    try check(svc.promotion(id: notes)?.state == .promoting && svc.progress[notes]?.pct == 40, "Downloading")
    status(notes, "failed", 0, "Not enough space")
    status(notes, "failed", 0, "Not enough space")
    let failed = svc.promotion(id: notes)
    try check(failed?.state == .failed && failed?.lastError == "Not enough space" && failed?.publishedTo == "p", "Failed, and still published")
    try check(svc.progress[notes] == nil, "No progress once it failed")
    status(notes, "accepted")
    try check(svc.promotion(id: notes)?.state == .offered && svc.promotion(id: notes)?.lastError == nil, "Tried again on the phone")
    status(notes, "installing", 92)
    try check(svc.promotion(id: notes)?.state == .promoting && lists().count == listsBefore, "No list for the phone's own part")
    status(notes, "installed", 100)
    try check(svc.promotion(id: notes)?.state == .promoted && svc.promotion(id: notes)?.publishedTo == nil, "Installed and unpublished")
    try check(lists().count == listsBefore + 1 && listed() == [], "The list without it")
    status(notes, "installed", 100)
    status(notes, "ready")
    try check(svc.promotion(id: notes)?.state == .promoted && lists().count == listsBefore + 1, "Said again, nothing changes")

    // Publishing replaces the other item on that phone, here, explicitly.
    let a = try app("alpha"), b = try app("beta")
    _ = try publish(a)
    try check(listed() == [a], "Alpha published")
    _ = try publish(b)
    let replaced = svc.promotion(id: a)
    try check(replaced?.state == .staged && replaced?.publishedTo == nil && replaced?.lastError == "Replaced on your phone by Beta. Send it again.",
              "Replaced: \(replaced?.lastError ?? "-")")
    try check(listed() == [b] && svc.published(to: "p")?.id == b, "One item per phone")
    // Late word of one no longer published changes nothing, but an install happened.
    status(a, "downloading", 50)
    status(a, "failed", 0, "x")
    status(a, "dismissed")
    try check(svc.promotion(id: a)?.state == .staged, "Not published: only installed counts")
    status(a, "installed")
    try check(svc.promotion(id: a)?.state == .promoted, "It was installed")

    // Dismissed on the phone: unpublished, and the list goes again.
    let n = lists().count
    says(["t": "dismiss_offer", "offer_id": b])
    status(b, "dismissed")
    try check(svc.promotion(id: b)?.state == .dismissed && svc.promotion(id: b)?.publishedTo == nil, "Dismissed")
    try check(lists().count == n + 1 && listed() == [], "One empty list: \(lists().count - n)")

    // Removed on the Mac: the list goes without it, now or at the hello.
    let c = try app("gamma")
    _ = try publish(c)
    online = false
    svc.revert(id: c)
    try check(svc.promotion(id: c)?.state == .dismissed && svc.promotion(id: c)?.waitingPhone == nil && svc.published(to: "p") == nil, "Removed")
    online = true
    svc.pullHello(phoneKey: "p", macName: "Mac")
    try check(listed() == [], "Heard at the hello")

    // An overlay is built, then signed for the phone's base and published again.
    let home = svc.stage(kind: .osOverlay, targetName: "home", title: "Home", summary: "").id
    let building = try publish(home)
    try check(building.state == .offered && building.build?.state == "building" && builds == [home], "Building")
    try check(lists().last?.first?["build"] as? String == "building" && lists().last?.first?["blob"] == nil, "Building, no blob yet")
    // Its key is on the item from this first list, so the phone can ask about it at the owner's tap on Install.
    let earlyKey = lists().last?.first?["pubkey"] as? String ?? ""
    try check(earlyKey.count == 130 && earlyKey.allSatisfy(\.isHexDigit)
              && earlyKey == (try LocalMacOverlaySigner(supportDirectory: dir)).publicKeyHex, "A building overlay carries this Mac's key: \(earlyKey)")
    let elf = Data((0..<3000).map { UInt8($0 % 251) })
    svc.overlayBuilt(id: home, elf: elf, arch: "arm64")
    let signed = try unwrap(lists().last?.first?["blob"] as? [String: Any], "Published again with its blob")
    try check(lists().last?.first?["pubkey"] as? String == earlyKey && signed["pubkey"] as? String == earlyKey, "The same key, built")
    let elfSha = LocalMacOverlaySigner.sha256Data(of: elf)
    func verifies(_ blob: [String: Any], _ base: String) -> Bool {
        LocalMacOverlaySigner.verifyOverlaySignature(
            pubkeyHex: blob["pubkey"] as? String ?? "", appName: "home", arch: "aarch64", baseOSHex: base,
            localSeq: UInt64(blob["seq"] as? Int ?? 0), sha256: elfSha, signatureHex: blob["sig"] as? String ?? "")
    }
    try check(signed["sha256"] as? String == LocalMacOverlaySigner.encodeHex(elfSha) && signed["size"] as? Int == elf.count
              && signed["name"] as? String == "home" && signed["arch"] as? String == "aarch64" && signed["base"] as? String == base
              && (signed["pubkey"] as? String)?.count == 130 && verifies(signed, base), "Signed blob: \(signed)")
    try check(lists().last?.first?["build"] as? String == "ready", "Ready")
    // The phone's base changed: signed again at the hello.
    base = String(repeating: "cd", count: 32)
    svc.pullHello(phoneKey: "p", macName: "Mac")
    let resigned = try unwrap(lists().last?.first?["blob"] as? [String: Any], "Still published")
    try check(resigned["base"] as? String == base && verifies(resigned, base) && resigned["sig"] as? String != signed["sig"] as? String,
              "Signed again for the new base")
    let m = lists().count
    svc.pullHello(phoneKey: "p", macName: "Mac")
    try check(lists().count == m + 1 && (lists().last?.first?["blob"] as? [String: Any])?["sig"] as? String == resigned["sig"] as? String,
              "Same base: not signed again")

    // A failed build is published as such; the phone's ready does not hide it.
    let dock = svc.stage(kind: .osOverlay, targetName: "dock", title: "Dock", summary: "").id
    _ = try publish(dock)
    try check(svc.promotion(id: home)?.state == .staged, "Home replaced by Dock")
    svc.overlayBuildFailed(id: dock, message: "The build broke")
    let broke = svc.promotion(id: dock)
    try check(broke?.state == .failed && broke?.lastError == "The build broke" && broke?.publishedTo == "p", "Failed build")
    try check(lists().last?.first?["build"] as? String == "failed" && lists().last?.first?["message"] as? String == "The build broke", "Said so")
    status(dock, "ready")
    try check(svc.promotion(id: dock)?.state == .failed, "Still failed")
    // Sent again: built anew.
    builds = []
    _ = try publish(dock)
    try check(builds == [dock] && svc.promotion(id: dock)?.state == .offered, "Built again")
    svc.overlayBuilt(id: dock, elf: Data("dock elf".utf8), arch: "aarch64")

    // At launch, blobs no published item names go; a published item keeps its state.
    try svc.blobs.put(Data("stray".utf8))
    let dockSha = try unwrap(svc.promotion(id: dock)?.blob?.sha256, "Dock's blob")
    status(dock, "downloading", 30)
    svc = PromotionService(supportDirectory: dir)
    wire()
    let kept = try fm.contentsOfDirectory(atPath: dir.appendingPathComponent("blobs").path)
    try check(kept == [dockSha], "Only the published blob stays: \(kept)")
    try check(svc.promotion(id: dock)?.state == .promoting && svc.promotion(id: dock)?.publishedTo == "p", "No repair at launch")
    heard = []
    svc.pullHello(phoneKey: "p", macName: "Mac")
    try check(heard.count == 1 && listed() == [dock], "Heard again at the hello")

    // A phone that does not pull keeps today's push.
    let old = try app("old")
    let pushed = try svc.offerToPhone(id: old, phoneKey: "q", macName: "Mac", isPhoneOnline: true)
    try check(pushed.state == .offered && pushed.publishedTo == nil && heard.last?["t"] as? String == "staged_offer", "staged_offer to an old phone")
    svc.handlePhoneMessage(["t": "accept_offer", "offer_id": old], fromPhoneKey: "q")
    try check(executed == 1, "Its accept still pushes")
}

/// docs/offer-pull.md, the Mac's side: gen, blob_need bounds, size limits, the phone's architecture, Python's font,
/// and the Mac's list of a phone's apps.
private func pullFixes() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("pull-fixes-\(UUID().uuidString)")
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }

    let svc = PromotionService(supportDirectory: dir)
    var heard: [[String: Any]] = []
    var pieces: [Data] = []
    var programs: [String: Data] = [:]
    var askedFor: [String] = []
    var fonts: [String] = []
    var installed: [(String, String, Int?)] = []
    svc.phoneOffersPull = { $0 == "p" }
    svc.phoneOverlayBase = { _ in String(repeating: "ab", count: 32) }
    svc.sendPhoneJSON = { _, o in heard.append(o); return true }
    svc.sendPhoneBulk = { _, _, body in pieces.append(body); return true }
    svc.buildOverlay = { _, _ in }
    svc.blobPiece = 1000
    svc.appProgram = { item, phoneKey in
        askedFor.append(phoneKey)
        return try unwrap(programs[item.targetName], "No program for \(item.targetName)")
    }
    svc.ensurePhoneFont = { fonts.append($0) }
    svc.onPulledAppInstalled = { phone, item in installed.append((phone, item.targetName, item.blob?.bytes)) }
    func lists() -> [[[String: Any]]] {
        heard.filter { $0["t"] as? String == "offer_list" }.map { $0["items"] as? [[String: Any]] ?? [] }
    }
    func says(_ o: [String: Any]) { svc.handlePhoneMessage(o, fromPhoneKey: "p") }
    func app(_ name: String, _ program: Data) -> String {
        programs[name] = program
        return svc.stage(kind: .app, targetName: name, title: name.capitalized, summary: "").id
    }
    func publish(_ id: String, online: Bool = true) throws -> StagedPromotion {
        try svc.offerToPhone(id: id, phoneKey: "p", macName: "Mac", baseVersion: 7, isPhoneOnline: online)
    }

    // 1. gen: each Send or Retry, the same id too, goes up and always sends a list.
    let notes = app("notes", Data(String(repeating: "notes ", count: 300).utf8))
    _ = try publish(notes)
    try check(lists().count == 1 && lists().last?.first?["gen"] as? Int == 1, "First send is gen 1: \(lists().last ?? [])")
    says(["t": "offer_status", "offer_id": notes, "state": "failed", "pct": 0, "message": "No room"])
    _ = try publish(notes)
    try check(lists().count == 2 && lists().last?.first?["gen"] as? Int == 2 && svc.promotion(id: notes)?.gen == 2,
              "A Retry of the same id sends a list with gen 2")
    _ = try publish(notes)
    try check(lists().count == 3 && lists().last?.first?["gen"] as? Int == 3, "And again")
    // An old saved file, with no gen, is 0.
    var old = try unwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(svc.promotion(id: notes)!)) as? [String: Any], "Encoded")
    old.removeValue(forKey: "gen")
    let legacy = try JSONDecoder().decode(StagedPromotion.self, from: JSONSerialization.data(withJSONObject: old))
    try check(legacy.gen == nil && PromotionService.offerListItem(for: legacy, baseVersion: 0, phoneTries: false)["gen"] as? Int == 0,
              "No gen loads as 0")
    // A hello that only makes the blob again does not count as a send.
    let sha = try unwrap(svc.promotion(id: notes)?.blob?.sha256, "Blob")
    try fm.removeItem(at: dir.appendingPathComponent("blobs/\(sha)"))
    svc.pullHello(phoneKey: "p", macName: "Mac", baseVersion: 7)
    try check(svc.promotion(id: notes)?.gen == 3 && lists().last?.first?["gen"] as? Int == 3
              && fm.fileExists(atPath: dir.appendingPathComponent("blobs/\(sha)").path), "Blob made again, gen kept")

    // 2. blob_need: whatever the phone says, no trap; a window inside the blob, or nothing.
    let size = try unwrap(svc.promotion(id: notes)?.blob?.size, "Size")
    for (offset, len) in [(Int.max, Int.max), (size - 1, Int.max), (-1, 100), (Int.min, Int.max), (0, -5), (0, Int.min),
                          (size, 10), (Int.max - 5, 10)] as [(Int, Int)] {
        says(["t": "blob_need", "sha256": sha, "offset": offset, "len": len])
    }
    try check(pieces.count == 1 && pieces[0].count == 16 + 1, "Only the last byte was a window: \(pieces.map(\.count))")
    pieces = []
    says(["t": "blob_need", "sha256": sha, "offset": "0", "len": 100.5])
    says(["t": "blob_need", "sha256": sha])
    try check(pieces.isEmpty, "Not numbers: nothing")

    // 3. Too large: failed here, never published, nothing stored.
    let blobsBefore = try fm.contentsOfDirectory(atPath: dir.appendingPathComponent("blobs").path).sorted()
    var noise = Data(count: BlobStore.maxApp + 1)
    noise.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, $0.count) }
    let big = app("big", noise)
    let listsBefore = lists().count
    let refused = try publish(big)
    try check(refused.state == .failed && refused.publishedTo == nil && refused.blob == nil
              && refused.lastError == "Big is too large for your phone. It takes at most 8 MB.", "Refused: \(refused.lastError ?? "-")")
    try check(svc.published(to: "p")?.id == notes && lists().count == listsBefore, "Notes stays the phone's card")
    try check(try fm.contentsOfDirectory(atPath: dir.appendingPathComponent("blobs").path).sorted() == blobsBefore, "No blob stored")
    // Just under, it goes (it does not deflate).
    let fits = app("fits", noise.prefix(BlobStore.maxApp))
    try check(try publish(fits).blob?.size == BlobStore.maxApp, "8 MiB exactly is published")
    let home = svc.stage(kind: .osOverlay, targetName: "home", title: "Home", summary: "").id
    _ = try publish(home)
    svc.overlayBuilt(id: home, elf: Data(count: BlobStore.maxOverlay + 1), arch: "aarch64")
    let overlay = svc.promotion(id: home)
    try check(overlay?.state == .failed && overlay?.blob == nil && overlay?.lastError == "Home is too large for your phone. It takes at most 16 MB."
              && lists().last?.first?["build"] as? String == "failed" && lists().last?.first?["blob"] == nil, "Overlay over 16 MiB never published")

    // 5. The program is checked for the phone it is published to, even with no target before.
    try check(!askedFor.isEmpty && askedFor.allSatisfy { $0 == "p" }, "appProgram asked for phone p: \(askedFor)")
    let wrong = app("wrong", Data())
    svc.appProgram = { _, phoneKey in throw PromotionSafetyError.releaseBuildFailed("Built for x86_64, not \(phoneKey)'s aarch64") }
    let mismatched = try publish(wrong)
    try check(mismatched.state == .failed && mismatched.lastError == "Built for x86_64, not p's aarch64", "Wrong architecture fails")
    svc.appProgram = { item, _ in try unwrap(programs[item.targetName], "No program") }

    // 4. A Python app: the font goes when published to a phone that is here, and at each hello.
    fonts = []
    let script = app("hello", Data("#!/bin/python3\nprint('hi')\n".utf8))
    _ = try publish(script, online: false)
    try check(fonts.isEmpty, "Away: no font yet")
    _ = try publish(script)
    try check(fonts == ["p"], "Online: the font")
    svc.pullHello(phoneKey: "p", macName: "Mac")
    try check(fonts == ["p", "p"], "At the hello: the font")
    _ = try publish(notes)
    svc.pullHello(phoneKey: "p", macName: "Mac")
    try check(fonts == ["p", "p"], "Not for a Rust app")

    // 6. Installed on the phone: the Mac's list of its apps hears it, once.
    says(["t": "offer_status", "offer_id": notes, "state": "installed", "pct": 100])
    says(["t": "offer_status", "offer_id": notes, "state": "installed", "pct": 100])
    try check(installed.count == 1 && installed[0].0 == "p" && installed[0].1 == "notes"
              && installed[0].2 == String(repeating: "notes ", count: 300).utf8.count, "Recorded once: \(installed)")
}

/// docs/offer-pull.md: word about an earlier send changes nothing, a raw program over 8 MiB is refused, a whole
/// system's card the phone ended leaves the list, and nothing replaces a system under way.
private func pullGensAndSystems() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("pull-gens-\(UUID().uuidString)")
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }

    let svc = PromotionService(supportDirectory: dir)
    var heard: [[String: Any]] = []
    var programs: [String: Data] = [:]
    var executed = 0
    svc.phoneOffersPull = { $0 == "p" }
    svc.phoneOverlayBase = { _ in String(repeating: "ab", count: 32) }
    svc.sendPhoneJSON = { _, o in heard.append(o); return true }
    svc.sendPhoneBulk = { _, _, _ in true }
    svc.buildOverlay = { _, _ in }
    svc.onExecuteAcceptedOffer = { _, _, _, _ in executed += 1 }
    svc.appProgram = { item, _ in try unwrap(programs[item.targetName], "No program for \(item.targetName)") }
    func listed() -> [String]? {
        heard.last { $0["t"] as? String == "offer_list" }.map { ($0["items"] as? [[String: Any]] ?? []).compactMap { $0["offer_id"] as? String } }
    }
    func says(_ o: [String: Any]) { svc.handlePhoneMessage(o, fromPhoneKey: "p") }
    func status(_ id: String, _ state: String, gen: Int?, _ message: String? = nil) {
        var o: [String: Any] = ["t": "offer_status", "offer_id": id, "state": state, "pct": 0]
        if let gen { o["gen"] = gen }
        if let message { o["message"] = message }
        says(o)
    }
    func app(_ name: String, _ program: Data) -> String {
        programs[name] = program
        return svc.stage(kind: .app, targetName: name, title: name.capitalized, summary: "").id
    }
    func publish(_ id: String) throws -> StagedPromotion {
        try svc.offerToPhone(id: id, phoneKey: "p", macName: "Mac", baseVersion: 7, isPhoneOnline: true)
    }

    // A. gen: a lower one is about an earlier send; none (a phone from before gen) is taken at its word.
    let notes = app("notes", Data(String(repeating: "notes ", count: 300).utf8))
    _ = try publish(notes)
    _ = try publish(notes)
    try check(svc.promotion(id: notes)?.gen == 2, "Sent twice: gen 2")
    status(notes, "failed", gen: 1, "From the first send")
    try check(svc.promotion(id: notes)?.state == .offered && svc.promotion(id: notes)?.lastError == nil, "A lower gen's failure is stale")
    status(notes, "dismissed", gen: 1)
    says(["t": "dismiss_offer", "offer_id": notes, "gen": 1])
    try check(svc.promotion(id: notes)?.state == .offered && svc.published(to: "p")?.id == notes, "A lower gen's dismissal is stale")
    status(notes, "downloading", gen: 2)
    try check(svc.promotion(id: notes)?.state == .promoting, "The current gen applies")
    status(notes, "failed", gen: nil, "No room")
    try check(svc.promotion(id: notes)?.state == .failed && svc.promotion(id: notes)?.lastError == "No room", "No gen: accepted")
    status(notes, "accepted", gen: 3)
    try check(svc.promotion(id: notes)?.state == .offered, "A higher gen applies")
    status(notes, "installed", gen: 1)
    try check(svc.promotion(id: notes)?.state == .promoted && svc.published(to: "p") == nil, "Installed counts whatever its gen")
    let maps = app("maps", Data("maps".utf8))
    _ = try publish(maps)
    try check(svc.promotion(id: maps)?.gen == 1, "Gen 1")
    says(["t": "dismiss_offer", "offer_id": maps])
    try check(svc.promotion(id: maps)?.state == .dismissed && svc.published(to: "p") == nil, "An old phone's dismiss, no gen, at gen 1")

    // B. A raw program over 8 MiB is refused, even when it deflates under.
    let zeros = app("zeros", Data(count: BlobStore.maxApp + 1))
    let refused = try publish(zeros)
    try check(refused.state == .failed && refused.publishedTo == nil && refused.blob == nil
              && refused.lastError == "Zeros is too large for your phone. It takes at most 8 MB.", "Raw over 8 MiB: \(refused.lastError ?? "-")")
    let full = app("full", Data(count: BlobStore.maxApp))
    try check(try publish(full).publishedTo == "p", "Raw at 8 MiB goes")

    // C. A whole system's card the phone ended leaves the list.
    let os = svc.stage(kind: .osFull, targetName: "violetos", title: "VioletOS", summary: "").id
    _ = try publish(os)
    try check(listed() == [os] && svc.promotion(id: os)?.gen == 1, "System published")
    says(["t": "offer_status", "offer_id": os, "state": "rolled_back"])
    try check(svc.promotion(id: os)?.state == .rolledBack && svc.published(to: "p")?.id == os, "Gone back: still published")
    heard = []
    svc.pullHello(phoneKey: "p", macName: "Mac", baseVersion: 7)
    try check(listed() == [os], "Each hello lists it until the phone says it ended")
    // From the phone's done list at a hello: offer_status dismissed. A lower gen changes nothing.
    _ = try publish(os)
    try check(svc.promotion(id: os)?.gen == 2, "Sent again")
    says(["t": "offer_status", "offer_id": os, "state": "rolled_back"])
    status(os, "dismissed", gen: 1)
    try check(svc.promotion(id: os)?.state == .rolledBack && svc.published(to: "p")?.id == os, "Dismissed at gen 1 is stale")
    status(os, "dismissed", gen: 2)
    try check(svc.promotion(id: os)?.state == .dismissed && svc.published(to: "p") == nil && listed() == [], "Dismissed: unpublished, list empty")
    status(os, "dismissed", gen: 2)
    try check(svc.promotion(id: os)?.state == .dismissed, "Said again: the same")
    // dismiss_offer for a failed one, and for one that went back after a try.
    _ = try publish(os)
    says(["t": "offer_status", "offer_id": os, "state": "failed", "message": "No room"])
    try check(svc.promotion(id: os)?.state == .failed, "Failed")
    says(["t": "dismiss_offer", "offer_id": os, "kind": "os_full", "gen": 3])
    try check(svc.promotion(id: os)?.state == .dismissed && svc.published(to: "p") == nil && listed() == [], "Failed, dismissed: unpublished")
    _ = try publish(os)
    says(["t": "offer_status", "offer_id": os, "state": "went_back"])
    says(["t": "dismiss_offer", "offer_id": os, "kind": "os_full"])
    try check(svc.promotion(id: os)?.state == .dismissed && svc.published(to: "p") == nil, "Went back, dismissed (no gen): unpublished")
    says(["t": "dismiss_offer", "offer_id": os, "kind": "os_full"])
    try check(svc.promotion(id: os)?.state == .dismissed, "Dismissed again: nothing")

    // D. While a system installs, waits for its restart, or is tried, nothing is published in its place.
    _ = try publish(os)
    says(["t": "accept_offer", "offer_id": os, "kind": "os_full"])
    try check(executed == 1 && svc.promotion(id: os)?.state == .promoting, "Installing the system")
    let later = app("later", Data("later".utf8))
    for state in ["installing", "restart_ready", "trying"] {
        says(["t": "offer_status", "offer_id": os, "state": state])
        let before = heard.count
        do {
            _ = try publish(later)
            throw TestFailure("Published over a system at \(state)")
        } catch let error as PromotionSafetyError {
            let expected = state == "trying" ? PromotionService.tryingFirst : PromotionService.systemInstalling
            try check(error == .physicalPhoneUnavailable(expected), "At \(state): \(error)")
        }
        try check(svc.published(to: "p")?.id == os && svc.promotion(id: later)?.state == .staged && heard.count == before,
                  "At \(state): the system's record stays")
    }
    says(["t": "offer_status", "offer_id": os, "state": "installed"])
    try check(svc.promotion(id: os)?.state == .promoted && svc.published(to: "p") == nil, "Installed: unpublished")
    try check(try publish(later).publishedTo == "p", "Done: it goes")
}

/// docs/offer-pull.md, where the two ways meet and where this Mac's app or the phone goes away: a system's build
/// lost with the app, an offer made the old way to a phone that now pulls (and the reverse), a pulled item whose
/// phone is away, a system this Mac no longer lists, and the bytes of a window past the first.
private func pullHandOvers() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("pull-hand-overs-\(UUID().uuidString)")
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }

    var svc = PromotionService(supportDirectory: dir)
    var pulls: Set<String> = ["p", "p2"]
    var heard: [(phone: String, o: [String: Any])] = []
    var pieces: [Data] = []
    var programs: [String: Data] = [:]
    var executed: [String] = []
    func wire() {
        svc.phoneOffersPull = { pulls.contains($0) }
        svc.phoneOverlayBase = { _ in String(repeating: "ab", count: 32) }
        svc.sendPhoneJSON = { phone, o in heard.append((phone, o)); return true }
        svc.sendPhoneBulk = { _, _, body in pieces.append(body); return true }
        svc.buildOverlay = { _, _ in }
        svc.onExecuteAcceptedOffer = { item, _, _, _ in executed.append(item.id) }
        svc.appProgram = { item, _ in try unwrap(programs[item.targetName], "No program for \(item.targetName)") }
        svc.blobPiece = 1000
    }
    wire()
    func relaunch() {
        svc = PromotionService(supportDirectory: dir)
        wire()
    }
    func said(_ t: String) -> [[String: Any]] { heard.filter { $0.o["t"] as? String == t }.map(\.o) }
    func listed(_ phone: String = "p") -> [String]? {
        heard.last { $0.phone == phone && $0.o["t"] as? String == "offer_list" }
            .map { ($0.o["items"] as? [[String: Any]] ?? []).compactMap { $0["offer_id"] as? String } }
    }
    func says(_ o: [String: Any], _ phone: String = "p") { svc.handlePhoneMessage(o, fromPhoneKey: phone) }
    func status(_ id: String, _ state: String, gen: Int? = nil) {
        var o: [String: Any] = ["t": "offer_status", "offer_id": id, "state": state, "pct": 0]
        if let gen { o["gen"] = gen }
        says(o)
    }
    func app(_ name: String, _ program: Data? = nil) -> String {
        programs[name] = program ?? Data("\(name) program".utf8)
        return svc.stage(kind: .app, targetName: name, title: name.capitalized, summary: "").id
    }
    func send(_ id: String, to phone: String = "p", online: Bool = true) throws -> StagedPromotion {
        try svc.offerToPhone(id: id, phoneKey: phone, macName: "Mac", baseVersion: 7, isPhoneOnline: online)
    }
    func end(_ ids: String...) { for id in ids { svc.revert(id: id) } }

    // 1. A system being built for a phone that pulls when this Mac's app ends: after the relaunch it is offered
    // as before (not a spinner for good), nothing cancels the phone's card, and the phone's repeated yes at its
    // hello starts the build anew.
    let os = svc.stage(kind: .osFull, targetName: "violetos", title: "VioletOS", summary: "").id
    _ = try send(os)
    says(["t": "accept_offer", "offer_id": os, "kind": "os_full"])
    try check(executed == [os] && svc.promotion(id: os)?.state == .promoting && svc.promotion(id: os)?.publishedTo == "p", "Building the system")
    // (a system this Mac builds or sends is under way here, though it is on the phone's list: nothing goes over it)
    try check(svc.promotion(id: os)?.pulled == false && svc.promotion(id: os)?.holdsSends == true, "A system under way holds the other drafts")
    relaunch()
    heard = []
    var lost = svc.promotion(id: os)
    try check(lost?.state == .offered && lost?.publishedTo == "p" && lost?.waitingPhone == nil && lost?.holdsSends == false,
              "The build was lost with the app: offered again, not under way (\(String(describing: lost?.state)))")
    svc.pullHello(phoneKey: "p", macName: "Mac", baseVersion: 7)
    try check(listed() == [os] && said("os_cancel").isEmpty, "Its card stays on the phone: \(heard.map(\.o))")
    says(["t": "accept_offer", "offer_id": os, "kind": "os_full", "again": true])
    try check(executed == [os, os] && svc.promotion(id: os)?.state == .promoting, "The phone's yes, said again, builds it anew")
    says(["t": "accept_offer", "offer_id": os, "kind": "os_full", "again": true])
    try check(executed == [os, os], "Once")
    // A transfer that goes on after the relaunch takes it up as it was (OwnerOSInstaller.restore).
    relaunch()
    svc.setSending(id: os, true)
    lost = svc.promotion(id: os)
    try check(lost?.state == .promoting && lost?.publishedTo == "p", "Taken up again, still published")
    // A failure from before it was sent again says nothing about this send.
    svc.markFailed(id: os, error: "The build broke")
    _ = try send(os)
    try check(svc.promotion(id: os)?.gen == 2 && svc.promotion(id: os)?.state == .offered, "Retry: gen 2")
    status(os, "failed", gen: 1)
    try check(svc.promotion(id: os)?.state == .offered, "A failure of the send before is stale")
    status(os, "failed", gen: 2)
    try check(svc.promotion(id: os)?.state == .failed, "This send's failure counts")
    end(os)

    // 2. Offered the old way, then the phone's hello says it pulls (this Mac's app updated, or the phone did):
    // the newest is published, so the card stays; the other goes back to Send. Nothing waits on a timer.
    pulls = []
    let one = app("one"), two = app("two")
    _ = try send(one)
    _ = try send(two)
    try check(said("staged_offer").count == 2 && svc.promotion(id: two)?.state == .offered && svc.promotion(id: two)?.publishedTo == nil,
              "Offered the old way")
    pulls = ["p", "p2"]
    heard = []
    svc.pullHello(phoneKey: "p", macName: "Mac", baseVersion: 7)
    try check(heard.count == 1 && listed() == [two], "One list, with the newest: \(heard.map(\.o))")
    try check(svc.promotion(id: two)?.state == .offered && svc.promotion(id: two)?.publishedTo == "p" && svc.promotion(id: two)?.blob != nil,
              "Published, with its blob")
    try check(svc.promotion(id: one)?.state == .staged && svc.promotion(id: one)?.lastError == "Replaced on your phone by Two. Send it again.",
              "The other can be sent again: \(svc.promotion(id: one)?.lastError ?? "-")")
    try check(svc.expireUnanswered(now: Date().addingTimeInterval(600)).isEmpty && svc.promotion(id: two)?.state == .offered,
              "Published: no answer is waited for")
    end(one, two)
    // The same when this Mac's app starts again in between (the installed build's saved file).
    pulls = []
    let saved = app("saved")
    _ = try send(saved)
    relaunch()
    pulls = ["p", "p2"]
    heard = []
    svc.pullHello(phoneKey: "p", macName: "Mac", baseVersion: 7)
    try check(listed() == [saved] && svc.promotion(id: saved)?.publishedTo == "p", "After a relaunch too")
    end(saved)
    // And what waited for the phone to connect, before this Mac knew that it pulls: the newest is its card.
    pulls = []
    let early = app("early"), late = app("late")
    _ = try send(early, online: false)
    _ = try send(late, online: false)
    try check(svc.promotion(id: early)?.state == .queued && svc.promotion(id: late)?.state == .queued, "Both wait")
    pulls = ["p", "p2"]
    heard = []
    svc.pullHello(phoneKey: "p", macName: "Mac", baseVersion: 7)
    try check(said("offer_list").count == 1 && listed() == [late] && said("staged_offer").isEmpty, "One list with the newer, no push: \(heard.map(\.o))")
    try check(svc.promotion(id: early)?.state == .staged && svc.promotion(id: early)?.lastError == "Replaced on your phone by Late. Send it again.",
              "The older goes back to Send")
    end(early)

    // 3. The reverse: a phone that pulled says hello without it. It reads no list, so the offer goes the old way.
    pulls = ["p2"]
    heard = []
    svc.flushQueuedOffers(forPhoneKey: "p", macName: "Mac", baseVersion: 7)
    let back = svc.promotion(id: late)
    try check(back?.state == .offered && back?.publishedTo == nil && back?.blob == nil, "No longer published: \(String(describing: back?.state))")
    try check(heard.map { $0.o["t"] as? String } == ["staged_offer"] && heard[0].o["offer_id"] as? String == late, "Offered the old way: \(heard.map(\.o))")
    end(late)
    pulls = ["p", "p2"]

    // 4. A pulled app the phone was downloading when it went away: it holds nothing on this Mac. It keeps its
    // state (the phone goes on at its hello), another draft can be sent, and it can be removed.
    let big = app("big"), next = app("next")
    _ = try send(big)
    status(big, "downloading")
    let going = try unwrap(svc.promotion(id: big), "Big")
    try check(going.state == .promoting && going.pulled && !going.holdsSends, "Pulled: under way on the phone, not here")
    try check(svc.phoneLeft("p").isEmpty && svc.promotion(id: big)?.state == .promoting && svc.promotion(id: big)?.waitingPhone == nil,
              "The phone left: its pull goes on later")
    try check(!svc.activePromotions.contains { $0.holdsSends }, "Nothing holds the other drafts")
    svc.revert(id: big)
    try check(svc.promotion(id: big)?.state == .dismissed && svc.published(to: "p") == nil && listed() == [], "Removed while the phone had it")
    status(big, "downloading")
    try check(svc.promotion(id: big)?.state == .dismissed, "Late word of it changes nothing")
    _ = try send(next)
    status(next, "installing")
    let other = app("other")
    try check(try send(other).publishedTo == "p" && svc.promotion(id: next)?.state == .staged, "Another takes its place")
    end(next, other)
    // (the old way still holds them: there this Mac is sending)
    pulls = []
    let pushed = app("pushed")
    _ = try send(pushed)
    says(["t": "accept_offer", "offer_id": pushed])
    try check(svc.promotion(id: pushed)?.holdsSends == true, "A pushed install is under way here")
    try check(svc.phoneLeft("p") == [pushed], "And ends when its phone leaves")
    end(pushed)
    pulls = ["p", "p2"]

    // 5. At launch a published offer is left as it is: not back to Send, not waited on like a pushed one.
    let home = svc.stage(kind: .osOverlay, targetName: "home", title: "Home", summary: "").id
    let kept = app("kept")
    _ = try send(home)
    _ = try send(kept, to: "p2")
    relaunch()
    for (id, phone) in [(home, "p"), (kept, "p2")] {
        let item = svc.promotion(id: id)
        try check(item?.state == .offered && item?.publishedTo == phone && item?.lastError == nil && item?.waitingPhone == nil,
                  "Published and offered, as before the relaunch: \(String(describing: item))")
    }
    try check(svc.expireUnanswered(now: Date().addingTimeInterval(600)).isEmpty && svc.promotion(id: kept)?.state == .offered, "Nothing is timed")
    end(home, kept)

    // 5a. Two phones: one's hello takes up only what was offered to it. The other's offer, made the old way,
    // stays as it is, with its card.
    pulls = ["p2"]
    let theirs = app("theirs")
    _ = try send(theirs)
    heard = []
    svc.pullHello(phoneKey: "p2", macName: "Mac", baseVersion: 7)
    let untouched = svc.promotion(id: theirs)
    try check(untouched?.state == .offered && untouched?.publishedTo == nil && untouched?.targetPhoneKey == "p" && listed("p2") == [],
              "Another phone's offer is not this phone's: \(String(describing: untouched))")
    end(theirs)
    pulls = ["p", "p2"]

    // 5b. A phone that was downloading a pulled app says hello without pulling (it went back to a system from
    // before): nothing here sends it, so it is offered the old way, once.
    let half = app("half")
    _ = try send(half)
    status(half, "downloading")
    try check(svc.promotion(id: half)?.state == .promoting && svc.promotion(id: half)?.pulled == true, "The phone pulls it")
    pulls = ["p2"]
    heard = []
    svc.flushQueuedOffers(forPhoneKey: "p", macName: "Mac", baseVersion: 7)
    let again = svc.promotion(id: half)
    try check(again?.state == .offered && again?.publishedTo == nil && again?.holdsSends == false,
              "Not left under way with nothing sending it: \(String(describing: again?.state))")
    try check(heard.map { $0.o["t"] as? String } == ["staged_offer"] && heard[0].o["offer_id"] as? String == half, "Offered the old way, once: \(heard.map(\.o))")
    end(half)

    // 5c. A system that went with a hello the old way, to a phone whose next hello says it pulls: it is published,
    // and the phone's yes, said again after that hello, counts (it is not taken for one from before a new send).
    pulls = ["p2"]
    let sys = svc.stage(kind: .osFull, targetName: "violetos", title: "VioletOS", summary: "").id
    _ = try send(sys, online: false)
    svc.flushQueuedOffers(forPhoneKey: "p", macName: "Mac", baseVersion: 7)
    try check(svc.promotion(id: sys)?.state == .offered && svc.promotion(id: sys)?.publishedTo == nil, "Sent with the hello, the old way")
    pulls = ["p", "p2"]
    svc.pullHello(phoneKey: "p", macName: "Mac", baseVersion: 7)
    try check(svc.promotion(id: sys)?.publishedTo == "p" && listed() == [sys], "Published at the hello that pulls")
    executed = []
    says(["t": "accept_offer", "offer_id": sys, "kind": "os_full", "again": true])
    try check(executed == [sys] && svc.promotion(id: sys)?.state == .promoting, "Its repeated yes runs: \(executed)")
    svc.markFailed(id: sys, error: "Stopped")
    end(sys)

    // 5d. A hello the old way that waited for a tried system to end, then a hello that pulls (the system tried
    // is one that pulls): what waited is published, and nothing is pushed when the trial ends.
    pulls = ["p2"]
    let tried = svc.stage(kind: .osFull, targetName: "violetos", title: "VioletOS", summary: "", canTry: true).id
    _ = try svc.offerToPhone(id: tried, phoneKey: "p", macName: "Mac", baseVersion: 7, isPhoneOnline: true, phoneTries: true)
    says(["t": "accept_offer", "offer_id": tried, "kind": "os_full", "try": 1])
    status(tried, "restart_ready")
    let clock = app("clock")
    _ = try send(clock, online: false)
    svc.flushQueuedOffers(forPhoneKey: "p", macName: "Mac", baseVersion: 7, phoneTries: true)
    try check(svc.promotion(id: clock)?.state == .queued, "It waits for the trial: \(String(describing: svc.promotion(id: clock)?.state))")
    pulls = ["p", "p2"]
    svc.pullHello(phoneKey: "p", macName: "Mac", baseVersion: 8, phoneTries: true)
    status(tried, "trying")
    heard = []
    status(tried, "installed")
    try check(said("staged_offer").isEmpty, "Nothing is pushed to a phone that pulls: \(heard.map(\.o))")
    end(tried, clock)

    // 6. How a system fared, for one this Mac no longer lists: answered, as to a phone that does not pull.
    heard = []
    for state in ["installed", "rolled_back", "went_back"] { status("gone-\(state)", state) }
    try check(heard.map { $0.o["t"] as? String } == ["os_ack", "os_ack", "os_ack"] && heard[1].o["offer_id"] as? String == "gone-rolled_back",
              "os_ack for each: \(heard.map(\.o))")
    status("gone", "failed")
    status("gone", "downloading")
    try check(heard.count == 3, "Nothing else is answered")

    // 7. blob_need past the first window: each piece says where it starts in the blob, and holds those bytes.
    var noise = Data(count: BlobStore.maxNeed + 5000)
    noise.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, $0.count) }
    let wide = app("wide", noise)
    let blob = try unwrap(try send(wide).blob, "Wide's blob")
    try check(blob.encoding == "none" && blob.size == noise.count, "Sent as it is")
    func window(_ offset: Int, _ len: Int) throws -> Data {
        pieces = []
        says(["t": "blob_need", "sha256": blob.sha256, "offset": offset, "len": len])
        var joined = Data()
        for piece in pieces {
            try check(piece.prefix(8) == LocalMacOverlaySigner.decodeHex(blob.sha256)!.prefix(8) && piece.count <= 16 + 1000, "sha256[0..8], one piece")
            let at = piece.dropFirst(8).prefix(8).enumerated().reduce(0) { $0 | Int($1.element) << (8 * $1.offset) }
            try check(at == offset + joined.count, "A piece at \(at), not \(offset + joined.count)")
            joined.append(piece.dropFirst(16))
        }
        return joined
    }
    try check(try window(1234, 2500) == noise.subdata(in: 1234..<3734) && pieces.count == 3, "A window in the middle, in three pieces")
    try check(try window(700, 10_000_000) == noise.subdata(in: 700..<700 + BlobStore.maxNeed), "At most one window's worth")
    // A blob's file cut short (the app ended as it was written) is written again.
    let file = try unwrap(svc.blobs.url(blob.sha256), "Its file")
    try noise.prefix(100).write(to: file)
    try check(try svc.blobs.put(noise) == blob.sha256 && svc.blobs.size(blob.sha256) == noise.count, "Whole again")
    try check(svc.blobs.url("../x") == nil && svc.blobs.url(String(repeating: "a", count: 63)) == nil
              && svc.blobs.url(String(repeating: "A", count: 64)) == nil && svc.blobs.url(String(repeating: "a", count: 64)) != nil,
              "Only a sha256 in lowercase hex names a blob")
}

private func unwrap<T>(_ value: T?, _ msg: String) throws -> T {
    guard let value else { throw TestFailure(msg) }
    return value
}

// A failed native artifact must never become an offer the user can approve.
private func testAppOfferPreflight() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("offer-preflight-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    let service = PromotionService(supportDirectory: directory)
    var messages: [[String: Any]] = []
    service.sendPhoneJSON = { _, message in messages.append(message); return true }
    service.appProgram = { _, _ in throw PromotionSafetyError.releaseBuildFailed("Rebuild with --release.") }
    for online in [true, false] {
        let draft = service.stage(kind: .app, targetName: "skybreak", title: "Skybreak", summary: "Checked in Preview")
        do {
            _ = try service.offerToPhone(id: draft.id, phoneKey: "phone", macName: "Mac", isPhoneOnline: online)
            throw TestFailure("Invalid program was offered")
        } catch is PromotionSafetyError {}
        try check(service.promotion(id: draft.id)?.state == .failed, "Preflight failure is shown on the Mac")
        try check(messages.allSatisfy { $0["t"] as? String != "staged_offer" }, "No unusable phone install card")
    }
    service.appProgram = { _, _ in Data([1, 2, 3]) }
    let good = service.stage(kind: .app, targetName: "skybreak", title: "Skybreak", summary: "Native build")
    let offered = try service.offerToPhone(id: good.id, phoneKey: "phone", macName: "Mac", isPhoneOnline: true)
    try check(offered.state == .offered && messages.last?["t"] as? String == "staged_offer", "Valid native app can still be offered")
}
