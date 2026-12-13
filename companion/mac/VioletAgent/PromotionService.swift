// PromotionService: Single-slot "Latest Draft Wins" staging queue & PhoneLink offer bridge.
// Every build (user app or OS edit) verifies in the Mac Preview simulator first, then stages here.
// Physical phones NEVER receive emu-fast or VBDL1 simulator artifacts: promotion always triggers
// a target-architecture --release rebuild before live delivery.
import Combine
import CryptoKit
import Foundation

enum PromotionKind: String, Codable, Sendable, Hashable {
    case app
    case osOverlay = "os_overlay"
    case osFull = "os_full"
}

enum PromotionState: String, Codable, Sendable, Hashable {
    case staged
    case queued
    case offered
    case promoting
    case promoted
    case dismissed
    case superseded
    case failed

    var isActive: Bool {
        switch self {
        case .staged, .queued, .offered, .promoting, .failed:
            return true
        case .promoted, .dismissed, .superseded:
            return false
        }
    }
}

enum PromotionSafetyError: Error, LocalizedError, Equatable, Sendable {
    case emuFastForbidden(String)
    case vbdl1Forbidden(String)
    case promotionNotFound(String)
    case supersededPromotion(String)
    case physicalPhoneUnavailable(String)
    case releaseBuildFailed(String)
    case overlaySigningFailed(String)

    var errorDescription: String? {
        switch self {
        case .emuFastForbidden(let msg),
             .vbdl1Forbidden(let msg),
             .promotionNotFound(let msg),
             .supersededPromotion(let msg),
             .physicalPhoneUnavailable(let msg),
             .releaseBuildFailed(let msg),
             .overlaySigningFailed(let msg):
            return msg
        }
    }
}

/// Manages the dedicated LocalMac P-256 overlay signing key (`<support>/local-mac-overlay.key`, mode `0600`)
/// and constructs canonical `VOVL1\0` signatures matching `runtime/open/overlay.rs`.
final class LocalMacOverlaySigner {
    /// Exact signing domain from `runtime/open/overlay.rs` (`pub const SIGNING_DOMAIN: &[u8] = b"VOVL1\0"`).
    static let signingDomain = Data([0x56, 0x4F, 0x56, 0x4C, 0x31, 0x00])
    static let keyFilename = "local-mac-overlay.key"

    let keyURL: URL
    private let privateKey: P256.Signing.PrivateKey

    init(supportDirectory: URL, fileManager: FileManager = .default) throws {
        self.keyURL = supportDirectory.appendingPathComponent(Self.keyFilename)
        if fileManager.fileExists(atPath: keyURL.path),
           let raw = try? Data(contentsOf: keyURL),
           let loaded = try? P256.Signing.PrivateKey(rawRepresentation: raw) {
            self.privateKey = loaded
            try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
            return
        }
        let generated = P256.Signing.PrivateKey()
        let dir = keyURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        try generated.rawRepresentation.write(to: keyURL, options: .atomic)
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
        self.privateKey = generated
    }

    /// 65-byte uncompressed P-256 public key (`0x04 || X(32) || Y(32)`).
    var uncompressedPublicKey: Data {
        var out = Data([0x04])
        out.append(privateKey.publicKey.rawRepresentation)
        return out
    }

    /// 130-character lowercase hex string for the 65-byte uncompressed P-256 public key.
    var publicKeyHex: String {
        Self.encodeHex(uncompressedPublicKey)
    }

    /// Maps Mac/PhoneLink arch names to `runtime/open/overlay.rs` `Arch::as_str()` (`"aarch64"` or `"armv7"`).
    static func overlayArch(from raw: String) -> String? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "aarch64", "arm64":
            return "aarch64"
        case "armv7", "aarch32", "arm", "armhf":
            return "armv7"
        default:
            return nil
        }
    }

    /// Maps arch names to `tools/violet_emu.py build-app --arch` (`"aarch64"` or `"aarch32"`).
    static func buildArch(from raw: String) -> String? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "aarch64", "arm64":
            return "aarch64"
        case "armv7", "aarch32", "arm", "armhf":
            return "aarch32"
        default:
            return nil
        }
    }

    /// Exact canonical signing payload matching `runtime/open/overlay.rs:signing_payload`:
    /// `b"VOVL1\0" || app_name || 0x00 || arch || 0x00 || base_os_digest(32) || local_seq(u64 LE) || sha256(32)`.
    static func signingPayload(
        appName: String,
        arch: String,
        baseOSDigest: Data,
        localSeq: UInt64,
        sha256: Data
    ) throws -> Data {
        guard let normalizedArch = overlayArch(from: arch) else {
            throw PromotionSafetyError.overlaySigningFailed("Unsupported overlay architecture '\(arch)'.")
        }
        guard baseOSDigest.count == 32 else {
            throw PromotionSafetyError.overlaySigningFailed("Invalid base_os_digest length (\(baseOSDigest.count); expected 32 bytes).")
        }
        guard sha256.count == 32 else {
            throw PromotionSafetyError.overlaySigningFailed("Invalid overlay SHA-256 length (\(sha256.count); expected 32 bytes).")
        }
        var out = Data()
        out.reserveCapacity(signingDomain.count + appName.utf8.count + 1 + normalizedArch.utf8.count + 1 + 32 + 8 + 32)
        out.append(signingDomain)
        out.append(contentsOf: appName.utf8)
        out.append(0)
        out.append(contentsOf: normalizedArch.utf8)
        out.append(0)
        out.append(baseOSDigest)
        var seqLE = localSeq.littleEndian
        withUnsafeBytes(of: &seqLE) { out.append(contentsOf: $0) }
        out.append(sha256)
        return out
    }

    /// Signs the canonical `VOVL1\0` overlay payload and returns a 64-byte `r || s` signature as 128 lowercase hex chars.
    func signOverlay(
        appName: String,
        arch: String,
        baseOSHex: String,
        localSeq: UInt64,
        sha256: Data
    ) throws -> String {
        guard let baseDigest = Self.decodeHex(baseOSHex), baseDigest.count == 32 else {
            throw PromotionSafetyError.overlaySigningFailed("Invalid or missing phone overlay_base digest.")
        }
        let payload = try Self.signingPayload(
            appName: appName,
            arch: arch,
            baseOSDigest: baseDigest,
            localSeq: localSeq,
            sha256: sha256
        )
        // `runtime/open/overlay.rs:normalize_p256_sig` distinguishes 64-byte raw `r||s` from DER by `sig[0] != 0x30`.
        // Re-sign if the random ECDSA nonce happens to yield `r[0] == 0x30` (1/256 chance).
        for _ in 0..<16 {
            let signature = try privateKey.signature(for: payload)
            let raw = signature.rawRepresentation
            if raw.count == 64 && raw.first != 0x30 {
                return Self.encodeHex(raw)
            }
        }
        let fallback = try privateKey.signature(for: payload)
        return Self.encodeHex(fallback.derRepresentation)
    }

    /// The raw `r || s` over SHA-256 of an owner build's manifest (OwnerOSBundle.swift). Its bytes start
    /// "VOT1", an overlay's "VOVL1", so neither signature passes as the other.
    func signOwnerBuild(_ manifest: Data) throws -> Data {
        try privateKey.signature(for: manifest).rawRepresentation
    }

    /// Verifies a 64-byte raw `r || s` (or DER) hex signature against the canonical `VOVL1\0` payload and 65-byte uncompressed pubkey hex.
    static func verifyOverlaySignature(
        pubkeyHex: String,
        appName: String,
        arch: String,
        baseOSHex: String,
        localSeq: UInt64,
        sha256: Data,
        signatureHex: String
    ) -> Bool {
        guard let pubBytes = decodeHex(pubkeyHex), pubBytes.count == 65, pubBytes[0] == 0x04,
              let pubKey = try? P256.Signing.PublicKey(x963Representation: pubBytes),
              let baseDigest = decodeHex(baseOSHex), baseDigest.count == 32,
              let sigBytes = decodeHex(signatureHex),
              let payload = try? signingPayload(
                appName: appName,
                arch: arch,
                baseOSDigest: baseDigest,
                localSeq: localSeq,
                sha256: sha256
              ) else {
            return false
        }
        if sigBytes.count == 64, let rawSig = try? P256.Signing.ECDSASignature(rawRepresentation: sigBytes) {
            return pubKey.isValidSignature(rawSig, for: payload)
        }
        if let derSig = try? P256.Signing.ECDSASignature(derRepresentation: sigBytes) {
            return pubKey.isValidSignature(derSig, for: payload)
        }
        return false
    }

    static func sha256Data(of data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }

    static func encodeHex(_ data: Data) -> String {
        let digits: [UInt8] = Array("0123456789abcdef".utf8)
        var out = [UInt8]()
        out.reserveCapacity(data.count * 2)
        for byte in data {
            out.append(digits[Int(byte >> 4)])
            out.append(digits[Int(byte & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    static func decodeHex(_ hex: String) -> Data? {
        let trimmed = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count % 2 == 0 else { return nil }
        let bytes = Array(trimmed.utf8)
        var out = Data()
        out.reserveCapacity(bytes.count / 2)
        func nibble(_ c: UInt8) -> UInt8? {
            switch c {
            case 48...57: return c - 48
            case 97...102: return c - 97 + 10
            case 65...70: return c - 65 + 10
            default: return nil
            }
        }
        var i = 0
        while i < bytes.count {
            guard let hi = nibble(bytes[i]), let lo = nibble(bytes[i + 1]) else { return nil }
            out.append((hi << 4) | lo)
            i += 2
        }
        return out
    }
}

/// Bind transient send instructions to the exact offer that produced them.
struct PromotionNotice {
    let text: String
    var offerID: String? = nil

    func message(in items: [StagedPromotion]) -> String? {
        guard let offerID else { return text }
        guard let item = items.first(where: { $0.id == offerID }) else { return nil }
        switch item.state {
        case .promoted: return "Installed \(item.title) on your phone."
        case .promoting: return "Installing \(item.title)…"
        case .failed: return item.lastError ?? "Couldn’t install \(item.title)."
        case .superseded, .dismissed: return nil
        case .queued: return "Queued \(item.title) for your phone."
        case .offered: return "Tap Install on your phone to add \(item.title)."
        case .staged: return text
        }
    }
}

struct StagedPromotion: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let kind: PromotionKind
    let targetName: String
    var title: String
    var summary: String
    var revision: Int
    var screenshotPath: String?
    var state: PromotionState
    let createdAt: Date
    var supersedesId: String?
    var artifactPath: String?
    var workspacePath: String?
    var diffSummary: String?
    var localSeq: Int
    var targetPhoneKey: String?
    var lastError: String?

    var slotKey: String { "\(kind.rawValue):\(targetName)" }
}

struct PromotionStoreSnapshot: Codable, Equatable, Sendable {
    var version: Int = 1
    var nextLocalSeq: Int = 1
    var items: [StagedPromotion] = []
}

final class PromotionService: ObservableObject {
    static let vbdl1Magic = Data("VBDL1".utf8)
    static let maxHistoryItems = 64

    @Published private(set) var items: [StagedPromotion] = []
    private(set) var nextLocalSeq: Int = 1

    let storeURL: URL
    private let fm: FileManager
    private let stateLock = NSLock()
    private var lockedItems: [StagedPromotion] = []

    /// Sends a PhoneLink JSON payload to the given physical phone key. Returns true if sent online.
    var sendPhoneJSON: ((_ phoneKey: String, _ payload: [String: Any]) -> Bool)?

    /// Executes a phone-accepted offer (`accept_offer` from the phone) — NEVER re-sends `staged_offer`.
    /// For `.app`: streams & installs live over PhoneLink.
    /// For `.osOverlay`: enrolls key if needed, builds `--release` ELF, signs `VOVL1\0`, and streams via `0x30`.
    /// Signature: (promotion, phoneKey, targetArch, completion(ok, message))
    var onExecuteAcceptedOffer: ((_ promotion: StagedPromotion, _ phoneKey: String, _ targetArch: String, _ done: @escaping (Bool, String) -> Void) -> Void)?

    /// Legacy alias for `onExecuteAcceptedOffer` (kept for compatibility).
    var releaseDeployHandler: ((_ promotion: StagedPromotion, _ phoneKey: String, _ targetArch: String, _ done: @escaping (Bool, String) -> Void) -> Void)?

    /// Optional callback invoked when a staged OS edit is reverted from the Mac UI.
    var onRevertOSEdit: ((_ promotion: StagedPromotion) -> Void)?

    init(supportDirectory: URL, fileManager: FileManager = .default) {
        self.fm = fileManager
        self.storeURL = supportDirectory.appendingPathComponent("staged-promotions.json")
        load()
    }

    // MARK: - Queries

    /// Active (non-superseded, non-promoted, non-dismissed) staged drafts, newest first.
    /// Guaranteed at most 1 active draft per `(kind, targetName)`.
    var activePromotions: [StagedPromotion] {
        stateLock.withLock { lockedItems }
            .filter { $0.state.isActive }
            .sorted { $0.createdAt > $1.createdAt }
    }

    /// Active promotions ordered oldest-first (`localSeq` ascending) so batch `Send`
    /// delivers the newest staged draft last and it wins the phone's single-slot offer card.
    var activePromotionsInSendOrder: [StagedPromotion] {
        stateLock.withLock { lockedItems }
            .filter { $0.state.isActive }
            .sorted { lhs, rhs in
                if lhs.localSeq != rhs.localSeq { return lhs.localSeq < rhs.localSeq }
                return lhs.createdAt < rhs.createdAt
            }
    }

    /// Look up the latest promotion for a given `(kind, targetName)`.
    func latestPromotion(kind: PromotionKind, targetName: String) -> StagedPromotion? {
        let key = "\(kind.rawValue):\(targetName)"
        return stateLock.withLock { lockedItems }
            .filter { $0.slotKey == key }
            .max { lhs, rhs in
                if lhs.revision != rhs.revision { return lhs.revision < rhs.revision }
                return lhs.createdAt < rhs.createdAt
            }
    }

    func promotion(id: String) -> StagedPromotion? {
        stateLock.withLock { lockedItems }.first { $0.id == id }
    }

    /// Computes genuinely active unpromoted targets in Preview for scoped Phone Twin conflict checks.
    /// Stale OS drafts when Preview is on Stock OS and orphaned app drafts whose artifact and workspace
    /// no longer exist are excluded so they never freeze Phone Twin sync.
    func previewDirtyTargets(
        osOverrideActive: Bool,
        isCheckout: Bool,
        liveHotSwappedOSApps: Set<String> = [],
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> (userApps: Set<String>, osApps: Set<String>, hasFullOS: Bool) {
        let active = activePromotions
        var userApps = Set<String>()
        var osApps = Set<String>()
        var hasFullOS = false

        for promo in active {
            switch promo.kind {
            case .app:
                if !Self.isOrphanedAppPromotion(promo, fileExists: fileExists) {
                    userApps.insert(promo.targetName)
                }
            case .osOverlay:
                if osOverrideActive || isCheckout || liveHotSwappedOSApps.contains(promo.targetName) {
                    osApps.insert(promo.targetName)
                }
            case .osFull:
                if osOverrideActive || isCheckout {
                    hasFullOS = true
                }
            }
        }
        return (userApps, osApps, hasFullOS)
    }

    private static func isOrphanedAppPromotion(_ promo: StagedPromotion, fileExists: (String) -> Bool) -> Bool {
        guard promo.kind == .app,
              let rawArtifact = promo.artifactPath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawArtifact.isEmpty else {
            return false
        }
        if fileExists(rawArtifact) {
            return false
        }
        if let rawWorkspace = promo.workspacePath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawWorkspace.isEmpty,
           fileExists(rawWorkspace) {
            return false
        }
        return true
    }

    // MARK: - Single-Slot Staging ("Latest Draft Wins")

    @discardableResult
    func stage(
        kind: PromotionKind,
        targetName: String,
        title: String,
        summary: String,
        screenshotPath: String? = nil,
        artifactPath: String? = nil,
        workspacePath: String? = nil,
        diffSummary: String? = nil,
        id: String = UUID().uuidString,
        createdAt: Date = Date()
    ) -> StagedPromotion {
        let cleanTarget = targetName.trimmingCharacters(in: .whitespacesAndNewlines)
        let slotKey = "\(kind.rawValue):\(cleanTarget)"

        return mutateStore {
            var maxRevision = 0
            var previousActiveId: String?

            for idx in lockedItems.indices where lockedItems[idx].slotKey == slotKey {
                if lockedItems[idx].revision > maxRevision {
                    maxRevision = lockedItems[idx].revision
                }
                if lockedItems[idx].state.isActive {
                    previousActiveId = lockedItems[idx].id
                    lockedItems[idx].state = .superseded
                }
            }

            let seq = nextLocalSeq
            nextLocalSeq += 1

            let staged = StagedPromotion(
                id: id,
                kind: kind,
                targetName: cleanTarget,
                title: title.isEmpty ? cleanTarget : title,
                summary: summary,
                revision: maxRevision + 1,
                screenshotPath: screenshotPath,
                state: .staged,
                createdAt: createdAt,
                supersedesId: previousActiveId,
                artifactPath: artifactPath,
                workspacePath: workspacePath,
                diffSummary: diffSummary,
                localSeq: seq,
                targetPhoneKey: nil,
                lastError: nil
            )
            lockedItems.append(staged)
            Self.pruneHistoryIfNeeded(&lockedItems)
            return (true, staged)
        }
    }

    // MARK: - PhoneLink Offer Bridge

    /// Builds the `staged_offer` PhoneLink JSON payload for a promotion.
    static func makeStagedOfferPayload(
        for promo: StagedPromotion,
        macName: String,
        baseVersion: Int = 0,
        initialState: String = "ready",
        initialPct: Int = 0
    ) -> [String: Any] {
        var payload: [String: Any] = [
            "t": "staged_offer",
            "offer_id": promo.id,
            "kind": promo.kind.rawValue,
            "target_name": promo.targetName,
            "title": promo.title,
            "summary": promo.summary,
            "revision": promo.revision,
            "base_version": baseVersion,
            "local_seq": promo.localSeq,
            "mac_name": macName,
        ]
        if initialState != "ready" || initialPct > 0 {
            payload["state"] = initialState
            payload["pct"] = max(0, min(100, initialPct))
        }
        if let supersedes = promo.supersedesId, !supersedes.isEmpty {
            payload["supersedes"] = supersedes
        }
        return payload
    }

    /// An `offer_status` that ends an offer with the reason in both fields: the phone's card shows
    /// `message`, and `error` is what this Mac reads.
    static func endedPayload(offerId: String, state: String = "failed", reason: String) -> [String: Any] {
        ["t": "offer_status", "offer_id": offerId, "state": state, "pct": 0, "error": reason, "message": reason]
    }

    /// Sends a `staged_offer` to the physical phone when online, or queues it cleanly when offline.
    @discardableResult
    func offerToPhone(
        id: String,
        phoneKey: String,
        macName: String,
        baseVersion: Int = 0,
        isPhoneOnline: Bool,
        initialState: String = "ready",
        initialPct: Int = 0
    ) throws -> StagedPromotion {
        let prep: Result<(StagedPromotion, [String: Any]?), PromotionSafetyError> = mutateStore {
            guard let idx = lockedItems.firstIndex(where: { $0.id == id }) else {
                return (false, .failure(.promotionNotFound("Staged promotion '\(id)' was not found.")))
            }
            if lockedItems[idx].state == .superseded {
                return (false, .failure(.supersededPromotion("Draft '\(lockedItems[idx].title)' was superseded by a newer revision.")))
            }
            lockedItems[idx].targetPhoneKey = phoneKey
            lockedItems[idx].lastError = nil
            if !isPhoneOnline {
                lockedItems[idx].state = .queued
                return (true, .success((lockedItems[idx], nil)))
            }
            let payload = Self.makeStagedOfferPayload(
                for: lockedItems[idx],
                macName: macName,
                baseVersion: baseVersion,
                initialState: initialState,
                initialPct: initialPct
            )
            return (true, .success((lockedItems[idx], payload)))
        }
        let (candidate, payload) = try prep.get()
        guard let payload else { return candidate }
        let sent = sendPhoneJSON?(phoneKey, payload) ?? false
        return mutateStore {
            guard let idx = lockedItems.firstIndex(where: { $0.id == id }) else {
                return (false, candidate)
            }
            lockedItems[idx].state = sent ? .offered : .queued
            return (true, lockedItems[idx])
        }
    }

    /// Flushes all `.queued` promotions for a physical phone as soon as it comes online.
    @discardableResult
    func flushQueuedOffers(
        forPhoneKey phoneKey: String,
        macName: String,
        baseVersion: Int = 0
    ) -> [StagedPromotion] {
        let queued: [(id: String, payload: [String: Any])] = stateLock.withLock {
            lockedItems.compactMap { item in
                guard item.state == .queued else { return nil }
                if let target = item.targetPhoneKey, target != phoneKey { return nil }
                var copy = item
                copy.targetPhoneKey = phoneKey
                let payload = Self.makeStagedOfferPayload(for: copy, macName: macName, baseVersion: baseVersion)
                return (item.id, payload)
            }
        }
        var sentIDs: [String] = []
        for entry in queued {
            if sendPhoneJSON?(phoneKey, entry.payload) == true {
                sentIDs.append(entry.id)
            }
        }
        guard !sentIDs.isEmpty else { return [] }
        let sentSet = Set(sentIDs)
        return mutateStore {
            var out: [StagedPromotion] = []
            for idx in lockedItems.indices where sentSet.contains(lockedItems[idx].id) {
                if lockedItems[idx].state == .queued {
                    lockedItems[idx].targetPhoneKey = phoneKey
                    lockedItems[idx].state = .offered
                    out.append(lockedItems[idx])
                }
            }
            return (!out.isEmpty, out)
        }
    }

    /// Handles incoming PhoneLink messages (`accept_offer`, `dismiss_offer`, `offer_status`).
    /// Returns true if the message was consumed by `PromotionService`.
    @discardableResult
    func handlePhoneMessage(
        _ payload: [String: Any],
        fromPhoneKey phoneKey: String?,
        targetArch: String = "aarch64"
    ) -> Bool {
        guard let type = payload["t"] as? String else { return false }
        switch type {
        case "accept_offer":
            guard let offerId = payload["offer_id"] as? String else { return true }
            enum AcceptCheck { case missing, superseded, alreadyPromoting, ready(String) }
            let check: AcceptCheck = stateLock.withLock {
                guard let item = lockedItems.first(where: { $0.id == offerId }) else { return .missing }
                if item.state == .superseded { return .superseded }
                if item.state == .promoting { return .alreadyPromoting }
                guard let effectivePhoneKey = phoneKey ?? item.targetPhoneKey else { return .missing }
                return .ready(effectivePhoneKey)
            }
            switch check {
            case .missing, .alreadyPromoting:
                return true
            case .superseded:
                if let phoneKey {
                    _ = sendPhoneJSON?(phoneKey, Self.endedPayload(
                        offerId: offerId, state: "superseded", reason: "A newer revision is available."))
                }
                return true
            case .ready(let effectivePhoneKey):
                let resolvedArch = (payload["arch"] as? String)
                    .flatMap { LocalMacOverlaySigner.buildArch(from: $0) } ?? targetArch
                executeAcceptedOffer(id: offerId, phoneKey: effectivePhoneKey, targetArch: resolvedArch) { _, _ in }
                return true
            }

        case "dismiss_offer":
            guard let offerId = payload["offer_id"] as? String else { return true }
            mutateStore {
                guard let idx = lockedItems.firstIndex(where: { $0.id == offerId }) else { return (false, ()) }
                lockedItems[idx].state = .dismissed
                return (true, ())
            }
            return true

        case "offer_status":
            guard let offerId = payload["offer_id"] as? String else { return true }
            let rawState = (payload["state"] as? String ?? "").lowercased()
            let errorText = [payload["error"], payload["message"]]
                .compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty } ?? "Promotion failed on phone."
            mutateStore {
                guard let idx = lockedItems.firstIndex(where: { $0.id == offerId }) else { return (false, ()) }
                switch rawState {
                case "promoted", "installed", "applied", "done":
                    lockedItems[idx].state = .promoted
                    lockedItems[idx].lastError = nil
                    return (true, ())
                case "promoting", "downloading", "installing":
                    lockedItems[idx].state = .promoting
                    return (true, ())
                case "dismissed", "cancelled":
                    lockedItems[idx].state = .dismissed
                    return (true, ())
                case "failed", "rolled_back", "error":
                    lockedItems[idx].state = .failed
                    lockedItems[idx].lastError = errorText
                    return (true, ())
                default:
                    return (false, ())
                }
            }
            return true

        default:
            return false
        }
    }

    // MARK: - Release Rebuild & Promotion

    /// Hard safety gate: blocks `emu-fast` profile artifacts and `VBDL1` emulator bundles from ever
    /// reaching a physical Violet phone.
    static func validatePhysicalArtifact(
        url: URL?,
        profile: String? = nil,
        fileManager: FileManager = .default
    ) throws {
        if let profile, profile.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "emu-fast" {
            throw PromotionSafetyError.emuFastForbidden(
                "Refused to ship emu-fast simulator artifact to a physical Violet phone. Rebuild with --release."
            )
        }
        guard let url else { return }
        let normalizedPath = url.path.lowercased()
        if normalizedPath.contains("/emu-fast/") || normalizedPath.hasSuffix("-emu-fast") {
            throw PromotionSafetyError.emuFastForbidden(
                "Refused to ship emu-fast artifact (\(url.lastPathComponent)) to a physical Violet phone."
            )
        }
        if normalizedPath.hasSuffix(".vbdl") || normalizedPath.hasSuffix(".vbdl1") {
            throw PromotionSafetyError.vbdl1Forbidden(
                "Refused to ship VBDL1 simulator bundle (\(url.lastPathComponent)) to a physical Violet phone."
            )
        }
        if fileManager.fileExists(atPath: url.path),
           let handle = try? FileHandle(forReadingFrom: url) {
            defer { try? handle.close() }
            if let head = try? handle.read(upToCount: vbdl1Magic.count), head == vbdl1Magic {
                throw PromotionSafetyError.vbdl1Forbidden(
                    "Refused to ship VBDL1 simulator bundle (\(url.lastPathComponent)) to a physical Violet phone."
                )
            }
        }
    }

    /// Executes an accepted offer (triggered by phone `accept_offer`, or directly for `.app` on phones without `staged_offers`).
    /// NEVER re-sends `staged_offer`.
    func executeAcceptedOffer(
        id: String,
        phoneKey: String,
        targetArch: String,
        done: @escaping (Bool, String) -> Void
    ) {
        let prep: Result<StagedPromotion, PromotionSafetyError> = mutateStore {
            guard let idx = lockedItems.firstIndex(where: { $0.id == id }) else {
                return (false, .failure(.promotionNotFound("Staged promotion '\(id)' not found.")))
            }
            if lockedItems[idx].state == .superseded {
                return (false, .failure(.supersededPromotion("This draft was superseded by a newer revision.")))
            }
            lockedItems[idx].state = .promoting
            lockedItems[idx].targetPhoneKey = phoneKey
            lockedItems[idx].lastError = nil
            return (true, .success(lockedItems[idx]))
        }
        let snapshot: StagedPromotion
        switch prep {
        case .success(let s):
            snapshot = s
        case .failure(let err):
            done(false, err.localizedDescription)
            return
        }

        guard let handler = onExecuteAcceptedOffer ?? releaseDeployHandler else {
            let err = "Accepted offer execution handler is not configured."
            markFailed(id: id, error: err)
            _ = sendPhoneJSON?(phoneKey, Self.endedPayload(offerId: id, reason: err))
            done(false, err)
            return
        }

        handler(snapshot, phoneKey, targetArch) { [weak self] ok, message in
            guard let self else {
                done(ok, message)
                return
            }
            if ok {
                // For `.app`, live PhoneLink install waits for `install_result` before calling `done(true, ...)`.
                // For `.osOverlay`, keep `.promoting` until the phone's `offer_status` (`installed`/`failed`) arrives
                // (unless `offer_status` already transitioned the state).
                if snapshot.kind == .app {
                    self.markPromoted(id: id)
                }
            } else {
                self.markFailed(id: id, error: message)
                _ = self.sendPhoneJSON?(phoneKey, Self.endedPayload(offerId: id, reason: message))
            }
            done(ok, message)
        }
    }

    /// Legacy entry point retained for direct callers; routes to `executeAcceptedOffer`.
    func promoteNow(
        id: String,
        phoneKey: String,
        targetArch: String,
        done: @escaping (Bool, String) -> Void
    ) {
        executeAcceptedOffer(id: id, phoneKey: phoneKey, targetArch: targetArch, done: done)
    }

    func markPromoted(id: String) {
        mutateStore {
            guard let idx = lockedItems.firstIndex(where: { $0.id == id }) else { return (false, ()) }
            lockedItems[idx].state = .promoted
            lockedItems[idx].lastError = nil
            return (true, ())
        }
    }

    func markFailed(id: String, error: String) {
        mutateStore {
            guard let idx = lockedItems.firstIndex(where: { $0.id == id }) else { return (false, ()) }
            lockedItems[idx].state = .failed
            lockedItems[idx].lastError = error
            return (true, ())
        }
    }

    func revert(id: String) {
        let promo: StagedPromotion? = mutateStore {
            guard let idx = lockedItems.firstIndex(where: { $0.id == id }) else { return (false, nil) }
            let target = lockedItems[idx]
            lockedItems[idx].state = .dismissed
            return (true, target)
        }
        guard let promo else { return }
        if promo.kind == .osOverlay || promo.kind == .osFull {
            onRevertOSEdit?(promo)
        }
    }

    func revertAllActive() {
        let activeOS: [StagedPromotion] = mutateStore {
            let osEdits = lockedItems.filter { $0.state.isActive && ($0.kind == .osOverlay || $0.kind == .osFull) }
            var changed = false
            for idx in lockedItems.indices where lockedItems[idx].state.isActive {
                lockedItems[idx].state = .dismissed
                changed = true
            }
            return (changed, osEdits)
        }
        for promo in activeOS {
            onRevertOSEdit?(promo)
        }
    }

    /// Quietly dismisses all active OS edits (`.osOverlay` and `.osFull`) when Preview resets to Stock OS,
    /// without invoking `onRevertOSEdit`.
    @discardableResult
    func dismissOSEditsOnStockReset() -> Int {
        mutateStore {
            var count = 0
            for idx in lockedItems.indices where lockedItems[idx].state.isActive {
                if lockedItems[idx].kind == .osOverlay || lockedItems[idx].kind == .osFull {
                    lockedItems[idx].state = .dismissed
                    count += 1
                }
            }
            return (count > 0, count)
        }
    }

    /// Quietly dismisses all active drafts when Preview disk + OS are wiped by factory reset,
    /// without invoking `onRevertOSEdit`.
    @discardableResult
    func dismissAllOnFactoryReset() -> Int {
        mutateStore {
            var count = 0
            for idx in lockedItems.indices where lockedItems[idx].state.isActive {
                lockedItems[idx].state = .dismissed
                count += 1
            }
            return (count > 0, count)
        }
    }

    /// Quietly dismisses an active `.osOverlay` draft for `targetName` after Preview rolled that component back to stock,
    /// without invoking `onRevertOSEdit`.
    @discardableResult
    func dismissOSEditIfActive(targetName: String) -> Bool {
        let clean = targetName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return false }
        return mutateStore {
            var changed = false
            for idx in lockedItems.indices where lockedItems[idx].state.isActive {
                if lockedItems[idx].kind == .osOverlay && lockedItems[idx].targetName == clean {
                    lockedItems[idx].state = .dismissed
                    changed = true
                }
            }
            return (changed, changed)
        }
    }

    /// Quietly dismisses active `.app` drafts whose `targetName` was uninstalled or replaced by `names`.
    @discardableResult
    func dismissAppEdits(named names: Set<String>) -> Int {
        guard !names.isEmpty else { return 0 }
        return mutateStore {
            var count = 0
            for idx in lockedItems.indices where lockedItems[idx].state.isActive {
                if lockedItems[idx].kind == .app && names.contains(lockedItems[idx].targetName) {
                    lockedItems[idx].state = .dismissed
                    count += 1
                }
            }
            return (count > 0, count)
        }
    }

    /// Reconciles active `staged-promotions.json` entries against the actual Preview state so
    /// ghost OS edits (when Preview is on Stock OS) and deleted/orphaned app drafts are marked `.dismissed`.
    @discardableResult
    func reconcileStalePromotions(
        osOverrideActive: Bool,
        isCheckout: Bool,
        liveHotSwappedOSApps: Set<String> = [],
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> Int {
        mutateStore {
            var dismissed = 0
            for idx in lockedItems.indices where lockedItems[idx].state.isActive {
                let promo = lockedItems[idx]
                switch promo.kind {
                case .osOverlay:
                    if !osOverrideActive && !isCheckout && !liveHotSwappedOSApps.contains(promo.targetName) {
                        lockedItems[idx].state = .dismissed
                        dismissed += 1
                    }
                case .osFull:
                    if !osOverrideActive && !isCheckout {
                        lockedItems[idx].state = .dismissed
                        dismissed += 1
                    }
                case .app:
                    if Self.isOrphanedAppPromotion(promo, fileExists: fileExists) {
                        lockedItems[idx].state = .dismissed
                        dismissed += 1
                    }
                }
            }
            return (dismissed > 0, dismissed)
        }
    }

    // MARK: - Persistence

    @discardableResult
    private func mutateStore<T>(_ body: () -> (changed: Bool, result: T)) -> T {
        stateLock.lock()
        let outcome = body()
        let snapshot = lockedItems
        let seq = nextLocalSeq
        stateLock.unlock()
        if outcome.changed {
            if Thread.isMainThread {
                items = snapshot
            } else {
                DispatchQueue.main.async { [weak self] in
                    self?.items = snapshot
                }
            }
            saveSnapshot(PromotionStoreSnapshot(version: 1, nextLocalSeq: seq, items: snapshot))
        }
        return outcome.result
    }

    private static func pruneHistoryIfNeeded(_ array: inout [StagedPromotion]) {
        guard array.count > maxHistoryItems else { return }
        let active = array.filter { $0.state.isActive }
        let inactive = array.filter { !$0.state.isActive }.suffix(max(0, maxHistoryItems - active.count))
        array = Array(inactive) + active
    }

    private func load() {
        guard fm.fileExists(atPath: storeURL.path),
              let data = try? Data(contentsOf: storeURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let snapshot = try? decoder.decode(PromotionStoreSnapshot.self, from: data) else { return }

        var normalized = snapshot.items
        var changed = false

        // 1. Recover any `.promoting` items left behind if the app closed mid-transfer.
        for idx in normalized.indices where normalized[idx].state == .promoting {
            normalized[idx].state = .staged
            changed = true
        }

        // 2. Enforce the single-slot invariant ("at most 1 active draft per slotKey") on load.
        var newestIdxBySlot: [String: Int] = [:]
        for idx in normalized.indices where normalized[idx].state.isActive {
            let key = normalized[idx].slotKey
            if let prevIdx = newestIdxBySlot[key] {
                let prev = normalized[prevIdx]
                let cur = normalized[idx]
                let curNewer = (cur.revision != prev.revision)
                    ? (cur.revision > prev.revision)
                    : (cur.localSeq != prev.localSeq ? cur.localSeq > prev.localSeq : cur.createdAt > prev.createdAt)
                if curNewer {
                    normalized[prevIdx].state = .superseded
                    newestIdxBySlot[key] = idx
                } else {
                    normalized[idx].state = .superseded
                }
                changed = true
            } else {
                newestIdxBySlot[key] = idx
            }
        }

        stateLock.lock()
        lockedItems = normalized
        nextLocalSeq = max(1, snapshot.nextLocalSeq)
        let seq = nextLocalSeq
        stateLock.unlock()
        items = normalized

        if changed {
            saveSnapshot(PromotionStoreSnapshot(version: 1, nextLocalSeq: seq, items: normalized))
        }
    }

    private func saveSnapshot(_ snapshot: PromotionStoreSnapshot) {
        let dir = storeURL.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(snapshot) {
            try? data.write(to: storeURL, options: .atomic)
        }
    }
}
