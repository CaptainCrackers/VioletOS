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
    /// The phone holds the new system and starts it at its next restart.
    case awaitingRestart = "awaiting_restart"
    case promoted
    case dismissed
    case superseded
    case failed
    /// The phone held the new system, which did not start: the one before runs again.
    case rolledBack = "rolled_back"
    /// The phone runs the new system until its next restart, unless its owner keeps it.
    case trying
    /// It was tried, and the phone went back as planned.
    case wentBack = "went_back"

    var isActive: Bool {
        switch self {
        case .staged, .queued, .offered, .promoting, .awaitingRestart, .failed, .rolledBack, .trying, .wentBack:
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
        case .promoted: return item.kind == .osFull ? nil : "Installed \(item.title) on your phone." // (`installedNotice`)
        case .promoting: return item.kind == .osFull ? nil : "Installing \(item.title)…" // (its row says how far it is)
        case .failed: return item.lastError ?? "Couldn’t install \(item.title)."
        case .superseded, .dismissed: return nil
        case .queued: return "Queued \(item.title) for your phone."
        case .offered: return item.kind == .app ? "Tap Install on your phone to add \(item.title)." : text
        case .awaitingRestart:
            return item.asTry == true ? "Restart your phone to try \(item.title)." : "Restart your phone to finish installing \(item.title)."
        case .trying: return "You are trying \(item.title) on your phone. A restart goes back."
        case .wentBack: return "Your phone went back to the system from before."
        case .rolledBack:
            return item.lastError ?? (item.asTry == true
                ? "\(item.title) stopped early, so your phone went back."
                : "\(item.title) didn’t start, so your phone went back.")
        case .staged: return item.kind == .osFull ? nil : text // (stopped)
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
    /// The checkout's source when an `.osFull` draft was applied in Preview (tools/owner_os.py source).
    var sourceID: String?
    /// The phone that accepted an `.osFull` draft, until it has heard how that ended: its card waits for this Mac.
    /// For an overlay or app, the phone whose card still shows a send that ended here while it was away.
    var waitingPhone: String?
    /// The source of an `.osFull` draft has "Try it first", so a phone that has it too may offer that. nil: not known.
    var canTry: Bool?
    /// The phone's owner chose to try this `.osFull` draft, not to install it for good.
    var asTry: Bool?
    /// The phone this Mac publishes it to, one that pulls (`offers_pull`): at most one item per phone.
    var publishedTo: String?
    /// The Mac's part of a published item: built, being built, or why not.
    var build: OfferBuild?
    /// What the phone pulls, once built (and signed, for an overlay).
    var blob: OfferBlob?
    /// How many times the Mac has sent it (Send or Retry): a higher one starts the phone's card over.
    /// A file saved before it has none, which is 0.
    var gen: Int?

    var slotKey: String { "\(kind.rawValue):\(targetName)" }

    /// A system on its way to the phone was built from its own copy: what Preview does no longer matters to it.
    var leftPreview: Bool { kind == .osFull && [.promoting, .awaitingRestart, .trying].contains(state) }
    /// An app or overlay published to a phone that pulls it. How far the phone is with it is the phone's to say,
    /// so it is never under way on this Mac: it can be removed or replaced whatever the phone last said.
    var pulled: Bool { publishedTo != nil && kind != .osFull }
    /// Nothing else is sent while this is under way here: it waits for its phone, or this Mac builds or sends it.
    /// Not one a phone pulls, which would hold every other draft for as long as that phone is away.
    var holdsSends: Bool { state == .queued || (state == .promoting && !pulled) }
}

/// `build` of an `offer_list` item (docs/offer-pull.md).
struct OfferBuild: Codable, Equatable, Sendable {
    var state: String // building, ready or failed
    var pct: Int = 0
    var message: String = ""

    static let ready = OfferBuild(state: "ready", pct: 100)
}

/// `blob` of an `offer_list` item: the exact bytes the phone pulls, and how to install them.
struct OfferBlob: Codable, Equatable, Sendable {
    var sha256: String
    var size: Int
    // An app, as `install` says it.
    var encoding: String?
    var bytes: Int?
    var rawSha256: String?
    // An overlay, as `overlay_install` says it, with the key it is signed with.
    var name: String?
    var arch: String?
    var base: String?
    var seq: Int?
    var sig: String?
    var pubkey: String?
    /// An app that is a Python script (`#!`), which needs the phone's text font. Not sent.
    var python: Bool?

    var json: [String: Any] {
        var out: [String: Any] = ["sha256": sha256, "size": size]
        let optional: [(String, Any?)] = [("encoding", encoding), ("bytes", bytes), ("raw_sha256", rawSha256), ("name", name),
                                          ("arch", arch), ("base", base), ("seq", seq), ("sig", sig), ("pubkey", pubkey)]
        for case let (key, value?) in optional { out[key] = value }
        return out
    }
}

/// Content-addressed files under `<support>/blobs/<sha256>`, which phones pull in `0x36` pieces.
struct BlobStore {
    let directory: URL
    /// The most one `blob_need` asks for.
    static let maxNeed = 262_144
    /// The most a phone takes: an app's wire bytes, an overlay's ELF.
    static let maxApp = 8 << 20
    static let maxOverlay = 16 << 20

    /// Only 64 lowercase hex characters name a blob (the name comes from the phone).
    static func isName(_ sha: String) -> Bool {
        sha.utf8.count == 64 && sha.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    func url(_ sha: String) -> URL? { Self.isName(sha) ? directory.appendingPathComponent(sha) : nil }

    @discardableResult
    func put(_ data: Data) throws -> String {
        let sha = LocalMacOverlaySigner.encodeHex(LocalMacOverlaySigner.sha256Data(of: data))
        let file = directory.appendingPathComponent(sha)
        // (one cut short when the app ended is written again, not offered as it is)
        if size(sha) != data.count {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
        }
        return sha
    }

    func size(_ sha: String) -> Int? {
        url(sha).flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? Int }
    }

    func read(_ sha: String, offset: Int, count: Int) -> Data? {
        guard let file = url(sha), let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: UInt64(offset))) != nil else { return nil }
        return try? handle.read(upToCount: count) ?? Data()
    }

    /// Everything else goes.
    func prune(keeping: Set<String>) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where !keeping.contains(name) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    /// The bytes an app goes to the phone as: raw DEFLATE halves a Rust program, and the phone's link is the slow part.
    static func appWire(_ data: Data) -> (wire: Data, deflated: Bool) {
        let packed = (try? (data as NSData).compressed(using: .zlib) as Data) ?? data
        let deflated = packed.count < data.count * 9 / 10
        return (deflated ? packed : data, deflated)
    }
}

/// How far an `.osFull` draft is, for the Mac's list. Not saved.
struct PromotionProgress: Equatable, Sendable {
    /// `building` here, then what the phone reports: `approving`, `installing`, `verifying`.
    var stage: String
    var pct: Int = 0
    var message: String = ""
    /// The code the phone shows for this Mac's key while it asks its owner.
    var keyCode: String?
    /// What the phone will lack, as the build reported it.
    var warnings: [String] = []

    func line(phone: String) -> String {
        switch stage {
        case "building": return "\(message.isEmpty ? "Building" : message)… \(pct)%"
        case "approving": return message.isEmpty ? "Allow it on \(phone)" : message // (or to unlock it first)
        case "installing": return "Sending to \(phone)… \(pct)%"
        case "verifying": return "Checking on \(phone)…"
        case "away": return "Waiting for \(phone) to reconnect…"
        default: return "Sending to \(phone)…"
        }
    }
}

struct PromotionStoreSnapshot: Codable, Equatable, Sendable {
    var version: Int = 1
    var nextLocalSeq: Int = 1
    var items: [StagedPromotion] = []
}

extension PromotionStoreSnapshot {
    private struct Entry: Decodable {
        let item: StagedPromotion?
        init(from decoder: Decoder) { item = try? StagedPromotion(from: decoder) }
    }

    /// An entry that a later version of this app wrote and this one cannot read is left out, not the whole list.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        nextLocalSeq = try c.decode(Int.self, forKey: .nextLocalSeq)
        items = try c.decode([Entry].self, forKey: .items).compactMap(\.item)
    }
}

final class PromotionService: ObservableObject {
    static let vbdl1Magic = Data("VBDL1".utf8)
    static let maxHistoryItems = 64

    @Published private(set) var items: [StagedPromotion] = []
    /// By draft ID, on the main queue.
    @Published private(set) var progress: [String: PromotionProgress] = [:]
    /// The whole system whose install the list still tells of (`installedNotice`), on the main queue.
    @Published var installedID: String?
    private(set) var nextLocalSeq: Int = 1

    let storeURL: URL
    private let fm: FileManager
    private let stateLock = NSLock()
    private var lockedItems: [StagedPromotion] = []
    /// Offers that went out at the phone's last hello: an accept it repeats then is of an earlier sending.
    private var sentAtHello: Set<String> = []
    /// What the hello of a phone that tries a system said, for the offers that wait until that ends.
    private var held: [String: Hello] = [:]
    private struct Hello {
        let macName: String, baseVersion: Int, phoneTries: Bool, osRefusal: String?
    }
    /// Offers no phone has answered yet, with when they went. A phone answers each one at once; one sent in
    /// the half minute before this Mac notices that the phone is gone reaches nobody. Not saved: an offer
    /// still out when the app starts is owed again (see `load`).
    private var unanswered: [String: Date] = [:]
    /// The order offers went out in, this run: a phone's answer puts back only the offers sent before it.
    private var sendCount = 0
    /// Whole systems still out when the app started: timed like any offer, but not sent again (see `load`).
    private var notResent: Set<String> = []
    private var sentRank: [String: Int] = [:]
    /// How long a phone that is online may take to answer an offer before it goes back to Send.
    static let answerTimeout: TimeInterval = 90
    /// Whether this Mac has the phone now. Unset (a test), it counts as there.
    var phoneIsOnline: ((_ phoneKey: String) -> Bool)?

    /// Sends a PhoneLink JSON payload to the given physical phone key. Returns true if sent online.
    var sendPhoneJSON: ((_ phoneKey: String, _ payload: [String: Any]) -> Bool)?

    /// Executes a phone-accepted offer (`accept_offer` from the phone) — NEVER re-sends `staged_offer`.
    /// For `.app`: streams & installs live over PhoneLink.
    /// For `.osFull`: builds, signs and describes the system, which the phone then asks for (OwnerOSInstaller).
    /// For `.osOverlay`: enrolls key if needed, builds `--release` ELF, signs `VOVL1\0`, and streams via `0x30`.
    /// Signature: (promotion, phoneKey, targetArch, completion(ok, message))
    var onExecuteAcceptedOffer: ((_ promotion: StagedPromotion, _ phoneKey: String, _ targetArch: String, _ done: @escaping (Bool, String) -> Void) -> Void)?

    /// Legacy alias for `onExecuteAcceptedOffer` (kept for compatibility).
    var releaseDeployHandler: ((_ promotion: StagedPromotion, _ phoneKey: String, _ targetArch: String, _ done: @escaping (Bool, String) -> Void) -> Void)?

    /// Optional callback invoked when a staged OS edit is reverted from the Mac UI.
    var onRevertOSEdit: ((_ promotion: StagedPromotion) -> Void)?

    // A phone whose hello says `offers_pull` is published to and pulls (docs/offer-pull.md).
    var phoneOffersPull: ((_ phoneKey: String) -> Bool)?
    /// The phone's `overlay_base`, which an overlay is signed for.
    var phoneOverlayBase: ((_ phoneKey: String) -> String?)?
    /// Starts an overlay's `--release` build, which ends in `overlayBuilt` or `overlayBuildFailed`.
    var buildOverlay: ((_ promotion: StagedPromotion, _ phoneKey: String) -> Void)?
    /// The program an app's blob is made of, checked for the phone it goes to. Unset, the file at `artifactPath`.
    var appProgram: ((_ promotion: StagedPromotion, _ phoneKey: String) throws -> Data)?
    /// Sends the text font a Python app draws with, if that phone lacks it (as a pushed install does first).
    var ensurePhoneFont: ((_ phoneKey: String) -> Void)?
    /// A phone that pulls installed a published app: the Mac's list of that phone's apps hears of it.
    var onPulledAppInstalled: ((_ phoneKey: String, _ promotion: StagedPromotion) -> Void)?
    /// Sends a binary record on the phone's bulk queue.
    var sendPhoneBulk: ((_ phoneKey: String, _ kind: UInt8, _ body: Data) -> Bool)?
    /// A `0x36` piece's bytes, at most (`AgentModel.bulkPiece - 16`).
    var blobPiece = 12 * 1200 - 64 - 16
    static let blobRecord: UInt8 = 0x36
    var macName = "Your Mac"
    let blobs: BlobStore
    private let supportDirectory: URL
    /// What the phone's hello said, for the items it is published.
    private var pullHellos: [String: (baseVersion: Int, phoneTries: Bool)] = [:]
    /// Phones whose hello is answered with one list at its end.
    private var quietPhones: Set<String> = []

    init(supportDirectory: URL, fileManager: FileManager = .default) {
        self.fm = fileManager
        self.supportDirectory = supportDirectory
        self.storeURL = supportDirectory.appendingPathComponent("staged-promotions.json")
        self.blobs = BlobStore(directory: supportDirectory.appendingPathComponent("blobs", isDirectory: true))
        load()
        // What no published item names is left over from an item that ended.
        blobs.prune(keeping: Set(lockedItems.compactMap { $0.publishedTo == nil ? nil : $0.blob?.sha256 }))
    }

    // MARK: - Queries

    /// Active (non-superseded, non-promoted, non-dismissed) staged drafts, newest first.
    /// Guaranteed at most 1 active draft per `(kind, targetName)`, besides a system the phone starts next, is trying or went back from.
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
        sourceID: String? = nil,
        canTry: Bool? = nil,
        id: String = UUID().uuidString,
        createdAt: Date = Date()
    ) -> StagedPromotion {
        onMain { $0.installedID = nil }
        let cleanTarget = targetName.trimmingCharacters(in: .whitespacesAndNewlines)
        let slotKey = "\(kind.rawValue):\(cleanTarget)"

        return mutateStore {
            var maxRevision = 0
            var previousActiveId: String?

            for idx in lockedItems.indices where lockedItems[idx].slotKey == slotKey {
                if lockedItems[idx].revision > maxRevision {
                    maxRevision = lockedItems[idx].revision
                }
                // (the phone starts or runs that one whatever is tried here next)
                if lockedItems[idx].state.isActive && ![.awaitingRestart, .trying].contains(lockedItems[idx].state) {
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
                lastError: nil,
                sourceID: sourceID,
                canTry: canTry
            )
            lockedItems.append(staged)
            Self.pruneHistoryIfNeeded(&lockedItems)
            return (true, staged)
        }
    }

    // MARK: - PhoneLink Offer Bridge

    /// Builds the `staged_offer` PhoneLink JSON payload for a promotion.
    /// `phoneTries`: the phone can run a system for one start only (`OwnerOSPhone.tries`).
    static func makeStagedOfferPayload(
        for promo: StagedPromotion,
        macName: String,
        baseVersion: Int = 0,
        phoneTries: Bool = false,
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
        if phoneTries, promo.kind == .osFull, promo.canTry == true { payload["can_try"] = 1 }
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
        phoneTries: Bool = false,
        initialState: String = "ready",
        initialPct: Int = 0
    ) throws -> StagedPromotion {
        onMain { $0.installedID = nil }
        if phoneOffersPull?(phoneKey) == true {
            self.macName = macName
            stateLock.withLock { pullHellos[phoneKey] = (baseVersion, phoneTries) }
            let published = try publish(id: id, to: phoneKey)
            if isPhoneOnline, published.publishedTo == phoneKey, published.blob?.python == true { ensurePhoneFont?(phoneKey) }
            return published
        }
        // The phone can accept immediately. Resolve and validate the same program the
        // transfer will send before showing an install card, including when queued.
        // Pull offers perform this check while making their published blob above.
        if let item = promotion(id: id), item.kind == .app, let appProgram {
            do {
                _ = try appProgram(item, phoneKey)
            } catch {
                markFailed(id: id, error: error.localizedDescription)
                throw error
            }
        }
        let prep: Result<(StagedPromotion, [String: Any]?), PromotionSafetyError> = mutateStore {
            guard let idx = lockedItems.firstIndex(where: { $0.id == id }) else {
                return (false, .failure(.promotionNotFound("Staged promotion '\(id)' was not found.")))
            }
            if lockedItems[idx].state == .superseded {
                return (false, .failure(.supersededPromotion("Draft '\(lockedItems[idx].title)' was superseded by a newer revision.")))
            }
            if Self.isTrying(lockedItems, phoneKey) {
                return (false, .failure(.physicalPhoneUnavailable(Self.tryingFirst)))
            }
            if lockedItems[idx].kind == .osFull, Self.awaitsRestart(lockedItems, phoneKey) {
                return (false, .failure(.physicalPhoneUnavailable("Restart your phone first. Another system on it waits to start.")))
            }
            lockedItems[idx].targetPhoneKey = phoneKey
            lockedItems[idx].lastError = nil
            // (sent anew, it takes the place of the card that ended: no word of that end comes after it)
            if lockedItems[idx].kind != .osFull { lockedItems[idx].waitingPhone = nil }
            if !isPhoneOnline {
                lockedItems[idx].state = .queued
                return (true, .success((lockedItems[idx], nil)))
            }
            let payload = Self.makeStagedOfferPayload(
                for: lockedItems[idx],
                macName: macName,
                baseVersion: baseVersion,
                phoneTries: phoneTries,
                initialState: initialState,
                initialPct: initialPct
            )
            return (true, .success((lockedItems[idx], payload)))
        }
        let (candidate, payload) = try prep.get()
        guard let payload else { return candidate }
        stateLock.withLock { unanswered[id] = Date(); sendCount += 1; sentRank[id] = sendCount }
        let sent = sendPhoneJSON?(phoneKey, payload) ?? false
        if sent { expireLater() }
        return mutateStore {
            guard let idx = lockedItems.firstIndex(where: { $0.id == id }) else {
                return (false, candidate)
            }
            lockedItems[idx].state = sent ? .offered : .queued
            return (true, lockedItems[idx])
        }
    }

    static let tryingFirst = "You are trying a system on your phone. Keep it or restart the phone first."

    /// A phone takes nothing while it runs a system that the next restart leaves.
    func isTrying(phoneKey: String?) -> Bool {
        phoneKey.map { Self.isTrying(stateLock.withLock { lockedItems }, $0) } ?? false
    }

    private static func isTrying(_ items: [StagedPromotion], _ phoneKey: String) -> Bool {
        items.contains { $0.state == .trying && $0.targetPhoneKey == phoneKey }
    }

    /// A phone with a system to start would lose the offer of another at that restart.
    private static func awaitsRestart(_ items: [StagedPromotion], _ phoneKey: String) -> Bool {
        items.contains { $0.state == .awaitingRestart && $0.targetPhoneKey == phoneKey }
    }

    /// It tries a system, or does from its next start (its hello comes before word of that).
    private static func triesNext(_ items: [StagedPromotion], _ phoneKey: String) -> Bool {
        items.contains { ($0.state == .trying || $0.state == .awaitingRestart && $0.asTry == true) && $0.targetPhoneKey == phoneKey }
    }

    // MARK: - Published offers (docs/offer-pull.md)

    /// The item this Mac publishes to `phoneKey`, if any.
    func published(to phoneKey: String) -> StagedPromotion? {
        stateLock.withLock { lockedItems.first { $0.publishedTo == phoneKey } }
    }

    func isPublished(_ id: String) -> Bool { promotion(id: id)?.publishedTo != nil }

    /// Publish `id` to a phone that pulls. What was published there before goes back to Send: the phone
    /// shows one card. The phone hears the list now, or at its hello. `sent`: the owner sent it (Send or Retry),
    /// so its `gen` goes up; not when this Mac only makes its blob again.
    private func publish(id: String, to phoneKey: String, sent: Bool = true) throws -> StagedPromotion {
        guard let item = promotion(id: id) else {
            throw PromotionSafetyError.promotionNotFound("Staged promotion '\(id)' was not found.")
        }
        // (an app's blob is made first, so the list goes once, with it)
        let made: (blob: OfferBlob?, build: OfferBuild)
        do {
            made = item.kind == .app ? try makeAppBlob(item, phoneKey) : readyOverlay(item, phoneKey)
        } catch {
            return refuse(item, message: error.localizedDescription)
        }
        let result: Result<StagedPromotion, PromotionSafetyError> = mutateStore {
            guard let idx = lockedItems.firstIndex(where: { $0.id == id }) else {
                return (false, .failure(.promotionNotFound("Staged promotion '\(id)' was not found.")))
            }
            if lockedItems[idx].state == .superseded {
                return (false, .failure(.supersededPromotion("Draft '\(lockedItems[idx].title)' was superseded by a newer revision.")))
            }
            if Self.isTrying(lockedItems, phoneKey) {
                return (false, .failure(.physicalPhoneUnavailable(Self.tryingFirst)))
            }
            if lockedItems[idx].kind == .osFull, Self.awaitsRestart(lockedItems, phoneKey) {
                return (false, .failure(.physicalPhoneUnavailable("Restart your phone first. Another system on it waits to start.")))
            }
            // A system under way on that phone keeps its record: nothing takes its place.
            if lockedItems[idx].publishedTo != phoneKey, Self.installsSystem(lockedItems, phoneKey, besides: id) {
                return (false, .failure(.physicalPhoneUnavailable(Self.systemInstalling)))
            }
            let title = lockedItems[idx].title
            for other in lockedItems.indices where other != idx && lockedItems[other].publishedTo == phoneKey {
                lockedItems[other].publishedTo = nil
                lockedItems[other].state = .staged
                lockedItems[other].lastError = "Replaced on your phone by \(title). Send it again."
            }
            lockedItems[idx].publishedTo = phoneKey
            lockedItems[idx].targetPhoneKey = phoneKey
            lockedItems[idx].waitingPhone = nil
            if sent { lockedItems[idx].gen = (lockedItems[idx].gen ?? 0) + 1 }
            lockedItems[idx].build = made.build
            lockedItems[idx].blob = made.blob
            if made.build.state == "failed" {
                lockedItems[idx].state = .failed
                lockedItems[idx].lastError = made.build.message
            } else {
                lockedItems[idx].state = .offered
                lockedItems[idx].lastError = nil
            }
            return (true, .success(lockedItems[idx]))
        }
        let published = try result.get()
        if published.kind == .osOverlay, published.blob == nil { buildOverlay?(published, phoneKey) }
        return published
    }

    static let systemInstalling = "Your phone is installing a system. Send this when it is done."

    /// A whole system other than `id` is installing on `phoneKey`, waits for its restart, or is tried there.
    private static func installsSystem(_ items: [StagedPromotion], _ phoneKey: String, besides id: String) -> Bool {
        items.contains { $0.id != id && $0.kind == .osFull && [.promoting, .awaitingRestart, .trying].contains($0.state)
            && ($0.publishedTo ?? $0.targetPhoneKey) == phoneKey }
    }

    /// A word from the phone about an earlier send of the item than this Mac's last: a `gen` it says, lower than
    /// the item's. A phone that says none (from before `gen`) is taken at its word.
    static func isStale(_ payload: [String: Any], _ item: StagedPromotion?) -> Bool {
        guard let item, let gen = payload["gen"] as? Int else { return false }
        return gen < (item.gen ?? 0)
    }

    /// An app's blob: the bytes `install` would send, checked for `phoneKey`'s architecture. One larger than a
    /// phone takes throws: it is never published.
    private func makeAppBlob(_ item: StagedPromotion, _ phoneKey: String) throws -> (blob: OfferBlob?, build: OfferBuild) {
        let raw: Data
        do {
            raw = try appProgram.map { try $0(item, phoneKey) } ?? Self.artifactProgram(item)
        } catch {
            return (nil, OfferBuild(state: "failed", message: error.localizedDescription))
        }
        // (the phone inflates it whole: over the limit raw, it is refused too)
        guard raw.count <= BlobStore.maxApp else { throw PromotionSafetyError.releaseBuildFailed(Self.tooLarge(item, BlobStore.maxApp)) }
        let (wire, deflated) = BlobStore.appWire(raw)
        guard wire.count <= BlobStore.maxApp else { throw PromotionSafetyError.releaseBuildFailed(Self.tooLarge(item, BlobStore.maxApp)) }
        do {
            let sha = try blobs.put(wire)
            let rawSha = LocalMacOverlaySigner.encodeHex(LocalMacOverlaySigner.sha256Data(of: raw))
            return (OfferBlob(sha256: sha, size: wire.count, encoding: deflated ? "deflate" : "none", bytes: raw.count, rawSha256: rawSha,
                              python: raw.starts(with: Data("#!".utf8))), .ready)
        } catch {
            return (nil, OfferBuild(state: "failed", message: error.localizedDescription))
        }
    }

    static func tooLarge(_ item: StagedPromotion, _ limit: Int) -> String {
        "\(item.title) is too large for your phone. It takes at most \(limit >> 20) MB."
    }

    /// Not published, and no longer if it was: it failed here, and says why.
    private func refuse(_ item: StagedPromotion, message: String) -> StagedPromotion {
        let refused: StagedPromotion? = mutateStore {
            guard let idx = lockedItems.firstIndex(where: { $0.id == item.id }) else { return (false, nil) }
            lockedItems[idx].publishedTo = nil
            lockedItems[idx].build = nil
            lockedItems[idx].blob = nil
            lockedItems[idx].state = .failed
            lockedItems[idx].lastError = message
            return (true, lockedItems[idx])
        }
        return refused ?? item
    }

    private static func artifactProgram(_ item: StagedPromotion) throws -> Data {
        guard let path = item.artifactPath, !path.isEmpty else {
            throw PromotionSafetyError.releaseBuildFailed("Could not locate the built app file for \(item.title).")
        }
        let url = URL(fileURLWithPath: path)
        try validatePhysicalArtifact(url: url)
        return try Data(contentsOf: url)
    }

    /// An overlay built before keeps its blob, signed again if the phone's base changed. Otherwise it is built.
    private func readyOverlay(_ item: StagedPromotion, _ phoneKey: String) -> (blob: OfferBlob?, build: OfferBuild) {
        guard item.kind == .osOverlay else { return (nil, .ready) } // (a whole system has its own pull)
        guard let blob = item.blob, held(blob) else {
            return (nil, OfferBuild(state: "building", pct: 10, message: "Building…"))
        }
        do {
            return (try signedAgain(blob, item, phoneKey), .ready)
        } catch {
            return (nil, OfferBuild(state: "failed", message: error.localizedDescription))
        }
    }

    private func signedAgain(_ blob: OfferBlob, _ item: StagedPromotion, _ phoneKey: String) throws -> OfferBlob {
        guard let base = phoneOverlayBase?(phoneKey)?.lowercased(), base != blob.base else { return blob }
        return try signedBlob(item, sha256: blob.sha256, size: blob.size, arch: blob.arch ?? "aarch64", base: base)
    }

    private func signedBlob(_ item: StagedPromotion, sha256: String, size: Int, arch: String, base: String?) throws -> OfferBlob {
        guard let base, LocalMacOverlaySigner.decodeHex(base)?.count == 32 else {
            throw PromotionSafetyError.overlaySigningFailed("Violet phone did not report a valid overlay_base OS digest.")
        }
        guard let digest = LocalMacOverlaySigner.decodeHex(sha256),
              let overlayArch = LocalMacOverlaySigner.overlayArch(from: arch) else {
            throw PromotionSafetyError.overlaySigningFailed("Unsupported overlay architecture '\(arch)'.")
        }
        let signer = try LocalMacOverlaySigner(supportDirectory: supportDirectory)
        let seq = max(1, item.localSeq)
        let sig = try signer.signOverlay(appName: item.targetName, arch: overlayArch, baseOSHex: base,
                                         localSeq: UInt64(seq), sha256: digest)
        return OfferBlob(sha256: sha256, size: size, name: item.targetName, arch: overlayArch, base: base.lowercased(),
                         seq: seq, sig: sig, pubkey: signer.publicKeyHex)
    }

    /// An overlay's build ended: signed for the phone's base, stored and published again.
    func overlayBuilt(id: String, elf: Data, arch: String) {
        guard let item = promotion(id: id), let phone = item.publishedTo else { return }
        let blob: OfferBlob
        do {
            guard !elf.isEmpty else {
                throw PromotionSafetyError.releaseBuildFailed("Built release ELF for '\(item.targetName)' is empty.")
            }
            // (its blob is never stored or published: the phone's card says why)
            guard elf.count <= BlobStore.maxOverlay else {
                throw PromotionSafetyError.releaseBuildFailed(Self.tooLarge(item, BlobStore.maxOverlay))
            }
            let sha = try blobs.put(elf)
            blob = try signedBlob(item, sha256: sha, size: elf.count, arch: arch, base: phoneOverlayBase?(phone))
        } catch {
            return overlayBuildFailed(id: id, message: error.localizedDescription)
        }
        mutateStore {
            guard let idx = lockedItems.firstIndex(where: { $0.id == id && $0.publishedTo == phone }) else { return (false, ()) }
            lockedItems[idx].blob = blob
            lockedItems[idx].build = .ready
            return (true, ())
        }
    }

    /// The build failed: the phone's card says why, and the item can be sent again or removed.
    func overlayBuildFailed(id: String, message: String) {
        mutateStore {
            guard let idx = lockedItems.firstIndex(where: { $0.id == id && $0.publishedTo != nil }) else { return (false, ()) }
            lockedItems[idx].build = OfferBuild(state: "failed", message: message)
            lockedItems[idx].blob = nil
            lockedItems[idx].state = .failed
            lockedItems[idx].lastError = message
            return (true, ())
        }
    }

    /// One `offer_list` item: what `staged_offer` says, with the Mac's part.
    /// `overlayKey`: this Mac's overlay key, which an overlay carries from its first list on, so the phone can
    /// ask its owner about the key when they tap Install and not minutes later, when the build ends.
    static func offerListItem(for promo: StagedPromotion, baseVersion: Int, phoneTries: Bool, overlayKey: String? = nil) -> [String: Any] {
        var item = makeStagedOfferPayload(for: promo, macName: "", baseVersion: baseVersion, phoneTries: phoneTries)
        for key in ["t", "mac_name", "state", "pct"] { item.removeValue(forKey: key) }
        let build = promo.build ?? .ready
        item["build"] = build.state
        item["pct"] = build.pct
        item["message"] = build.message
        item["gen"] = promo.gen ?? 0
        if build.state == "ready", promo.kind != .osFull, let blob = promo.blob { item["blob"] = blob.json }
        if promo.kind == .osOverlay, let key = promo.blob?.pubkey ?? overlayKey { item["pubkey"] = key }
        return item
    }

    /// This Mac's overlay key as an `offer_list` item carries it (made the first time it is wanted).
    private lazy var overlayKey: String? = (try? LocalMacOverlaySigner(supportDirectory: supportDirectory))?.publicKeyHex

    /// Tells the phone the whole of what this Mac publishes to it. One that is away hears it at its hello.
    @discardableResult
    func sendOfferList(to phoneKey: String) -> Bool {
        let (item, hello) = stateLock.withLock { (lockedItems.first { $0.publishedTo == phoneKey }, pullHellos[phoneKey]) }
        let key = item?.kind == .osOverlay ? stateLock.withLock { overlayKey } : nil
        let items = item.map { [Self.offerListItem(for: $0, baseVersion: hello?.baseVersion ?? 0, phoneTries: hello?.phoneTries ?? false, overlayKey: key)] }
        return sendPhoneJSON?(phoneKey, ["t": "offer_list", "mac_name": macName, "items": items ?? []]) ?? false
    }

    /// A phone that pulls said hello: what was queued for it before this Mac knew goes (the newest wins its one
    /// card), an overlay is signed again for a new base or built again after a relaunch, and it hears the list.
    func pullHello(phoneKey: String, macName: String, baseVersion: Int = 0, phoneTries: Bool = false, osRefusal: String? = nil) {
        self.macName = macName
        stateLock.withLock { pullHellos[phoneKey] = (baseVersion, phoneTries); quietPhones.insert(phoneKey) }
        defer {
            stateLock.withLock { _ = quietPhones.remove(phoneKey) }
            // (a Python app it may pull draws with the phone's text font, as a pushed one does)
            if let item = published(to: phoneKey), item.kind == .app, item.blob?.python == true { ensurePhoneFont?(phoneKey) }
            sendOfferList(to: phoneKey)
        }
        // What was offered to it the old way (by this Mac's app before it updated, or before the phone did, or
        // before this hello said that it pulls) is on no list: its card goes with this hello's list. So it is
        // published like what was queued, and the old way's waiting for an answer ends.
        mutateStore {
            held[phoneKey] = nil
            sentAtHello.subtract(lockedItems.filter { $0.targetPhoneKey == phoneKey }.map(\.id))
            var changed = false
            for idx in lockedItems.indices where lockedItems[idx].state == .offered && lockedItems[idx].publishedTo == nil
                && lockedItems[idx].targetPhoneKey == phoneKey {
                lockedItems[idx].state = .queued
                lockedItems[idx].waitingPhone = nil
                unanswered.removeValue(forKey: lockedItems[idx].id)
                notResent.remove(lockedItems[idx].id)
                changed = true
            }
            return (changed, ())
        }
        let queued = stateLock.withLock { lockedItems }
            .filter { $0.state == .queued && ($0.targetPhoneKey ?? phoneKey) == phoneKey }
            .sorted { $0.localSeq < $1.localSeq }
        for item in queued { _ = try? publish(id: item.id, to: phoneKey) }
        if let osRefusal {
            mutateStore {
                guard let idx = lockedItems.firstIndex(where: { $0.publishedTo == phoneKey && $0.kind == .osFull && $0.state == .offered })
                else { return (false, ()) }
                lockedItems[idx].state = .failed
                lockedItems[idx].lastError = osRefusal
                lockedItems[idx].build = OfferBuild(state: "failed", message: osRefusal)
                return (true, ())
            }
        }
        if let item = published(to: phoneKey), item.build?.state != "failed" {
            switch item.kind {
            case .app where !held(item.blob):
                _ = try? publish(id: item.id, to: phoneKey, sent: false)
            case .osOverlay:
                if let blob = item.blob, held(blob) {
                    let again = Result { try signedAgain(blob, item, phoneKey) }
                    mutateStore {
                        guard let idx = lockedItems.firstIndex(where: { $0.id == item.id && $0.publishedTo == phoneKey }) else { return (false, ()) }
                        switch again {
                        case .success(let signed):
                            guard signed != blob else { return (false, ()) }
                            lockedItems[idx].blob = signed
                        case .failure(let error):
                            lockedItems[idx].blob = nil
                            lockedItems[idx].build = OfferBuild(state: "failed", message: error.localizedDescription)
                            lockedItems[idx].state = .failed
                            lockedItems[idx].lastError = error.localizedDescription
                        }
                        return (true, ())
                    }
                } else {
                    // (its build was lost with this Mac's app, or its file is gone)
                    if item.blob != nil {
                        mutateStore {
                            guard let idx = lockedItems.firstIndex(where: { $0.id == item.id }) else { return (false, ()) }
                            lockedItems[idx].blob = nil
                            lockedItems[idx].build = OfferBuild(state: "building", pct: 10, message: "Building…")
                            return (true, ())
                        }
                    }
                    buildOverlay?(item, phoneKey)
                }
            default:
                break
            }
        }
    }

    /// The blob's file is here, whole.
    private func held(_ blob: OfferBlob?) -> Bool { blob.map { blobs.size($0.sha256) == $0.size } ?? false }

    /// How the phone fares with a published app or overlay. It is applied as said, any number of times.
    private func pulledStatus(_ id: String, _ state: String, pct: Int, message: String?, phoneKey: String, gen: Int? = nil) {
        let next: PromotionState
        switch state {
        case "ready", "accepted": next = .offered
        case "downloading", "installing": next = .promoting
        case "installed": next = .promoted
        case "failed": next = .failed
        case "dismissed": next = .dismissed
        default: return
        }
        let installed: StagedPromotion? = mutateStore {
            guard let idx = lockedItems.firstIndex(where: { $0.id == id }), lockedItems[idx].kind != .osFull else { return (false, nil) }
            let was = lockedItems[idx]
            // Not published any more, only an install changes it: that happened.
            guard was.publishedTo == phoneKey || next == .promoted else { return (false, nil) }
            // About an earlier send: only an install changes it (that happened).
            if next != .promoted, let gen, gen < (was.gen ?? 0) { return (false, nil) }
            // A build that failed here stays failed until it is sent again.
            if next == .offered, was.build?.state == "failed" { return (false, nil) }
            lockedItems[idx].state = next
            lockedItems[idx].lastError = next == .failed ? (message ?? "It failed on your phone.") : nil
            if next == .promoted || next == .dismissed { lockedItems[idx].publishedTo = nil }
            let newlyInstalled = next == .promoted && was.state != .promoted && was.kind == .app
            return (lockedItems[idx] != was, newlyInstalled ? lockedItems[idx] : nil)
        }
        // (once, as a pushed install records it)
        if let installed { onPulledAppInstalled?(phoneKey, installed) }
        setProgress(id: id) { old in
            guard next == .promoting else { return nil }
            var p = old ?? PromotionProgress(stage: "installing")
            p.stage = "installing"
            p.pct = max(0, min(100, pct))
            return p
        }
    }

    /// `blob_need`: those bytes go in `0x36` pieces, in order, on the bulk queue.
    private func serveBlob(_ payload: [String: Any], to phoneKey: String) {
        let sha = (payload["sha256"] as? String ?? "").lowercased()
        guard let size = blobs.size(sha), let prefix = LocalMacOverlaySigner.decodeHex(sha)?.prefix(8) else {
            _ = sendPhoneJSON?(phoneKey, ["t": "blob_missing", "sha256": sha])
            return
        }
        // The phone says where and how much: a window inside the blob, or nothing (no sum can overflow).
        guard let offset = payload["offset"] as? Int, let len = payload["len"] as? Int,
              offset >= 0, len > 0, offset < size else { return }
        let end = offset + min(len, BlobStore.maxNeed, size - offset)
        guard let bytes = blobs.read(sha, offset: offset, count: end - offset) else { return }
        var at = 0
        while at < bytes.count {
            var body = Data(prefix)
            withUnsafeBytes(of: UInt64(offset + at).littleEndian) { body.append(contentsOf: $0) }
            let piece = bytes[bytes.startIndex + at ..< bytes.startIndex + min(at + blobPiece, bytes.count)]
            body.append(piece)
            guard sendPhoneBulk?(phoneKey, Self.blobRecord, body) == true else { return }
            at += blobPiece
        }
    }

    /// Queued, or offered to a phone that was gone already. An overlay is built at once, and its
    /// build tells the phone itself.
    private func goesAtHello(_ item: StagedPromotion) -> Bool {
        item.state == .queued || (item.state == .offered && item.kind != .osOverlay && unanswered[item.id] != nil
            && !notResent.contains(item.id))
    }

    /// What the phone was tried with is over, kept or not: what waited for that goes now.
    private func sendHeldOffers(_ phoneKey: String) {
        let hello: Hello? = stateLock.withLock {
            Self.triesNext(lockedItems, phoneKey) ? nil : held.removeValue(forKey: phoneKey)
        }
        guard let hello else { return }
        flushQueuedOffers(forPhoneKey: phoneKey, macName: hello.macName, baseVersion: hello.baseVersion,
                          phoneTries: hello.phoneTries, osRefusal: hello.osRefusal)
    }

    /// A phone that pulled said hello without it (it went back to a system from before): it reads no list, so
    /// what was published to it is offered the old way. An offer goes again with this hello; a system under way
    /// goes on as it is.
    private func unpublish(from phoneKey: String) {
        guard published(to: phoneKey) != nil, phoneOffersPull?(phoneKey) != true else { return }
        stateLock.withLock { _ = quietPhones.insert(phoneKey) } // (it would not read the empty list)
        defer { stateLock.withLock { _ = quietPhones.remove(phoneKey) } }
        let again: [String] = mutateStore {
            var again: [String] = []
            for idx in lockedItems.indices where lockedItems[idx].publishedTo == phoneKey {
                let ours = lockedItems[idx].pulled
                lockedItems[idx].publishedTo = nil
                lockedItems[idx].targetPhoneKey = phoneKey
                lockedItems[idx].build = nil
                lockedItems[idx].blob = nil
                if lockedItems[idx].state == .offered || (ours && lockedItems[idx].state == .promoting) {
                    lockedItems[idx].state = .queued
                    again.append(lockedItems[idx].id)
                }
            }
            return (true, again)
        }
        for id in again { setProgress(id: id) { _ in nil } }
    }

    /// Flushes all `.queued` promotions for a physical phone as soon as it comes online, with the
    /// offers it never answered, after word of what ended here while it was away.
    /// `osRefusal`: why this phone cannot take a whole system, which fails a queued one.
    /// While the phone tries a system it would refuse them all: they stay queued until that ends.
    @discardableResult
    func flushQueuedOffers(
        forPhoneKey phoneKey: String,
        macName: String,
        baseVersion: Int = 0,
        phoneTries: Bool = false,
        osRefusal: String? = nil
    ) -> [StagedPromotion] {
        unpublish(from: phoneKey)
        tellEnds()
        let waits: Bool = stateLock.withLock {
            let waits = Self.triesNext(lockedItems, phoneKey)
            held[phoneKey] = waits ? Hello(macName: macName, baseVersion: baseVersion, phoneTries: phoneTries, osRefusal: osRefusal) : nil
            return waits
        }
        if waits { return [] }
        if let osRefusal {
            mutateStore {
                var changed = false
                for idx in lockedItems.indices where lockedItems[idx].kind == .osFull && goesAtHello(lockedItems[idx])
                    && (lockedItems[idx].targetPhoneKey ?? phoneKey) == phoneKey {
                    lockedItems[idx].state = .failed
                    lockedItems[idx].lastError = osRefusal
                    changed = true
                }
                return (changed, ())
            }
        }
        let queued: [(id: String, payload: [String: Any])] = stateLock.withLock {
            lockedItems.compactMap { item in
                guard goesAtHello(item) else { return nil }
                if item.kind == .osFull, Self.awaitsRestart(lockedItems, phoneKey) { return nil }
                if let target = item.targetPhoneKey, target != phoneKey { return nil }
                var copy = item
                copy.targetPhoneKey = phoneKey
                let payload = Self.makeStagedOfferPayload(for: copy, macName: macName, baseVersion: baseVersion, phoneTries: phoneTries)
                return (item.id, payload)
            }
        }
        var sentIDs: [String] = []
        stateLock.withLock { for entry in queued { unanswered[entry.id] = Date(); sendCount += 1; sentRank[entry.id] = sendCount } }
        for entry in queued {
            if sendPhoneJSON?(phoneKey, entry.payload) == true {
                sentIDs.append(entry.id)
            }
        }
        let sentSet = Set(sentIDs)
        stateLock.withLock { sentAtHello = sentSet }
        expireLater() // (also what stays out from before: an overlay is not sent again)
        guard !sentIDs.isEmpty else { return [] }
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
        if let answered = payload["offer_id"] as? String { stateLock.withLock { _ = unanswered.removeValue(forKey: answered) } }
        // A phone that pulls says how it fares, and asks for bytes; this Mac pushes nothing to it but a whole system.
        if let phoneKey, phoneOffersPull?(phoneKey) == true {
            let offerId = payload["offer_id"] as? String ?? ""
            let kind = promotion(id: offerId)?.kind ?? PromotionKind(rawValue: payload["kind"] as? String ?? "")
            switch type {
            case "blob_need":
                serveBlob(payload, to: phoneKey)
                return true
            case "accept_offer" where kind != .osFull:
                return true
            // How a system fared, for one this Mac no longer lists (the phone names no kind): answered as below,
            // or the phone says it again at every hello.
            case "offer_status" where kind == nil && ["installed", "rolled_back", "went_back"].contains((payload["state"] as? String ?? "").lowercased()):
                _ = sendPhoneJSON?(phoneKey, ["t": "os_ack", "offer_id": offerId])
                return true
            case "offer_status" where kind != .osFull:
                let message = (payload["message"] as? String ?? payload["error"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                pulledStatus(offerId, (payload["state"] as? String ?? "").lowercased(), pct: payload["pct"] as? Int ?? 0,
                             message: message?.isEmpty == false ? message : nil, phoneKey: phoneKey, gen: payload["gen"] as? Int)
                return true
            case "dismiss_offer" where kind != .osFull:
                pulledStatus(offerId, "dismissed", pct: 0, message: nil, phoneKey: phoneKey, gen: payload["gen"] as? Int)
                return true
            // A whole system's card the phone ended (put away, or failed or gone back and then put away), said now
            // or from its done list at a hello: dismissed here, so it leaves the list. One about an earlier send
            // changes nothing.
            case "dismiss_offer" where kind == .osFull,
                 "offer_status" where kind == .osFull && (payload["state"] as? String)?.lowercased() == "dismissed":
                guard !Self.isStale(payload, promotion(id: offerId)) else { return true }
                mutateStore {
                    guard let idx = lockedItems.firstIndex(where: { $0.id == offerId }), lockedItems[idx].state.isActive
                    else { return (false, ()) }
                    lockedItems[idx].state = .dismissed
                    lockedItems[idx].waitingPhone = nil
                    return (true, ())
                }
                setProgress(id: offerId) { _ in nil }
                return true
            // A system's failure from before it was sent again here: the card of this send is still to come.
            case "offer_status" where (payload["state"] as? String)?.lowercased() == "failed" && Self.isStale(payload, promotion(id: offerId)):
                return true
            default:
                break // (a whole system goes as before; ended, it leaves the list)
            }
        }
        switch type {
        case "accept_offer":
            guard let offerId = payload["offer_id"] as? String else { return true }
            enum AcceptCheck { case missing, superseded, alreadyPromoting, stale, ready(String) }
            let check: AcceptCheck = stateLock.withLock {
                guard let item = lockedItems.first(where: { $0.id == offerId }) else { return .missing }
                if item.state == .superseded { return .superseded }
                if item.kind == .osFull, item.state == .dismissed { return .missing }
                if [.promoting, .awaitingRestart, .trying].contains(item.state) { return .alreadyPromoting }
                // The phone says it again after its hello, in case the first was lost. A draft that was stopped,
                // failed or sent anew here since then waits for a new yes.
                if payload["again"] as? Bool == true, item.state != .offered || sentAtHello.contains(offerId) { return .stale }
                guard let effectivePhoneKey = phoneKey ?? item.targetPhoneKey else { return .missing }
                return .ready(effectivePhoneKey)
            }
            switch check {
            case .alreadyPromoting, .stale:
                return true
            case .missing:
                // (its card would say this Mac builds it)
                if payload["kind"] as? String == PromotionKind.osFull.rawValue, let phoneKey {
                    _ = sendPhoneJSON?(phoneKey, ["t": "os_cancel", "offer_id": offerId])
                }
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
                executeAcceptedOffer(id: offerId, phoneKey: effectivePhoneKey, targetArch: resolvedArch,
                                     asTry: payload["try"] as? Int == 1) { _, _ in }
                return true
            }

        case "dismiss_offer":
            guard let offerId = payload["offer_id"] as? String else { return true }
            mutateStore {
                guard let idx = lockedItems.firstIndex(where: { $0.id == offerId }) else { return (false, ()) }
                lockedItems[idx].state = .dismissed
                lockedItems[idx].waitingPhone = nil
                return (true, ())
            }
            return true

        case "offer_status":
            guard let offerId = payload["offer_id"] as? String else { return true }
            let rawState = (payload["state"] as? String ?? "").lowercased()
            let errorText = [payload["error"], payload["message"]]
                .compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
            let known = promotion(id: offerId)
            let reason = errorText ?? (rawState == "rolled_back" && known?.kind == .osFull
                ? "Your system \(known?.asTry == true ? "stopped early" : "did not start"), so the phone went back to the one before."
                : "Promotion failed on phone.")
            if known?.kind == .osFull {
                handleOSStatus(rawState, payload, id: offerId, reason: reason)
            }
            // The phone repeats how a new system fared at each hello until this Mac has it; one this
            // Mac no longer lists is answered too.
            if ["installed", "rolled_back", "went_back"].contains(rawState), known == nil || known?.kind == .osFull, let phoneKey {
                _ = sendPhoneJSON?(phoneKey, ["t": "os_ack", "offer_id": offerId])
            }
            if known?.kind == .osFull {
                if ["ready", "building"].contains(rawState) {
                    mutateStore {
                        guard let idx = lockedItems.firstIndex(where: { $0.id == offerId }) else { return (false, ()) }
                        return (replaced(by: idx), ())
                    }
                }
                if let phoneKey { sendHeldOffers(phoneKey) }
                return true
            }
            mutateStore {
                guard let idx = lockedItems.firstIndex(where: { $0.id == offerId }) else { return (false, ()) }
                // Word still on its way after the owner removed it, or after it was installed or replaced, changes
                // nothing, unless the phone has it after all.
                if !lockedItems[idx].state.isActive, !["promoted", "installed", "applied", "done"].contains(rawState) {
                    return (false, ())
                }
                switch rawState {
                case "promoted", "installed", "applied", "done":
                    lockedItems[idx].state = .promoted
                    lockedItems[idx].lastError = nil
                    lockedItems[idx].waitingPhone = nil
                    return (true, ())
                case "promoting", "downloading", "installing":
                    lockedItems[idx].state = .promoting
                    return (true, ())
                case "ready", "building":
                    // The phone shows this offer now. It holds one card, so any other offer to it went away
                    // without a word: that one can be sent again.
                    return (replaced(by: idx), ())
                case "dismissed", "cancelled":
                    lockedItems[idx].state = .dismissed
                    lockedItems[idx].waitingPhone = nil
                    return (true, ())
                case "failed", "rolled_back", "error":
                    lockedItems[idx].state = .failed
                    lockedItems[idx].lastError = reason
                    lockedItems[idx].waitingPhone = nil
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

    private func handleOSStatus(_ state: String, _ payload: [String: Any], id: String, reason: String) {
        let next: PromotionState
        switch state {
        case "approving", "installing", "verifying": next = .promoting
        case "restart_ready": next = .awaitingRestart
        case "installed": next = .promoted
        case "failed": next = .failed
        case "rolled_back": next = .rolledBack
        case "trying": next = .trying
        case "went_back": next = .wentBack
        default: return
        }
        var installed = false
        let applies: Bool = mutateStore {
            guard let idx = lockedItems.firstIndex(where: { $0.id == id }) else { return (false, false) }
            let was = lockedItems[idx].state
            let ends = next != .promoting && lockedItems[idx].waitingPhone != nil
            if ends { lockedItems[idx].waitingPhone = nil }
            // Word still on its way when this Mac stopped, replaced or removed a draft changes nothing,
            // unless the phone holds, held or runs the system after all.
            let applies: Bool
            switch next {
            case .promoting: applies = was == .promoting
            case .failed: applies = [.offered, .promoting, .awaitingRestart, .failed].contains(was)
            case .awaitingRestart, .rolledBack, .trying, .wentBack: applies = was.isActive || was == .superseded
            default: applies = true
            }
            guard applies else { return (ends, false) }
            lockedItems[idx].state = next
            let why = next == .failed || next == .rolledBack ? reason : nil
            let changed = ends || was != next || lockedItems[idx].lastError != why
            lockedItems[idx].lastError = why
            if next == .trying { lockedItems[idx].asTry = true }
            installed = next == .promoted && was != .promoted
            return (changed, true)
        }
        guard applies else { return }
        // (once: the phone repeats it until it has heard that this Mac knows)
        if installed { onMain { $0.installedID = id } }
        setProgress(id: id) { old in
            guard next == .promoting else { return nil }
            // The phone's card says "installing" from the tap on; the build comes first.
            if let old, old.stage == "building" { return old }
            var p = old ?? PromotionProgress(stage: state)
            p.stage = state
            p.pct = max(0, min(100, payload["pct"] as? Int ?? 0))
            p.message = payload["message"] as? String ?? ""
            return p
        }
    }

    /// Change what the list shows for a draft under way; nil shows nothing.
    func setProgress(id: String, _ change: @escaping (PromotionProgress?) -> PromotionProgress?) {
        onMain { $0.progress[id] = change($0.progress[id]) }
    }

    /// A whole system was installed, maybe while the list was closed: said until that is put away, or
    /// something else is staged or sent.
    var installedNotice: String? {
        installedID.flatMap { promotion(id: $0) }
            .map { "\($0.title) was \($0.asTry == true ? "kept" : "installed") on your phone. To go back, open Settings > Updates on the phone." }
    }

    private func onMain(_ change: @escaping (PromotionService) -> Void) {
        if Thread.isMainThread { change(self) } else { DispatchQueue.main.async { [weak self] in if let self { change(self) } } }
    }

    /// Other offers to the phone of `idx`, sent before it, that its card no longer shows go back to Send.
    /// (Called with the store locked. One sent after it, or before this run, is left to its own answer.)
    private func replaced(by idx: Int) -> Bool {
        guard let phone = lockedItems[idx].targetPhoneKey, let rank = sentRank[lockedItems[idx].id] else { return false }
        var changed = false
        for other in lockedItems.indices where other != idx && lockedItems[other].state == .offered
            && lockedItems[other].targetPhoneKey == phone && (sentRank[lockedItems[other].id] ?? 0) < rank {
            lockedItems[other].state = .staged
            lockedItems[other].lastError = "Your phone showed \(lockedItems[idx].title) in its place. Send it again."
            unanswered.removeValue(forKey: lockedItems[other].id)
            changed = true
        }
        return changed
    }

    private func expireLater() {
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.answerTimeout + 1) { [weak self] in
            self?.expireUnanswered()
        }
    }

    /// An offer that a phone this Mac has did not answer in time never reached it: it goes back to Send.
    /// One to a phone that is away is sent again at its hello instead.
    @discardableResult
    func expireUnanswered(now: Date = Date()) -> [String] {
        let late: [String] = stateLock.withLock {
            unanswered.filter { now.timeIntervalSince($0.value) >= Self.answerTimeout }.map(\.key)
        }
        guard !late.isEmpty else { return [] }
        // (asked outside the lock: the answer may come from the main thread)
        let phones: [String: String] = stateLock.withLock {
            Dictionary(uniqueKeysWithValues: lockedItems.compactMap { item in
                late.contains(item.id) && item.state == .offered ? item.targetPhoneKey.map { (item.id, $0) } : nil
            })
        }
        let here = Set(phones.filter { phoneIsOnline?($0.value) ?? true }.keys)
        let ended: [String] = mutateStore {
            var ended: [String] = []
            for idx in lockedItems.indices where here.contains(lockedItems[idx].id) && lockedItems[idx].state == .offered {
                lockedItems[idx].state = .staged
                lockedItems[idx].lastError = "Your phone didn’t answer. Send it again."
                ended.append(lockedItems[idx].id)
            }
            return (!ended.isEmpty, ended)
        }
        stateLock.withLock {
            for id in late where promotion(lockedID: id)?.state != .offered || ended.contains(id) { unanswered.removeValue(forKey: id) }
        }
        return ended
    }

    private func promotion(lockedID id: String) -> StagedPromotion? { lockedItems.first { $0.id == id } }

    /// Ends a send that had been accepted, here and on the phone's card.
    func fail(id: String, phoneKey: String, reason: String) {
        setProgress(id: id) { _ in nil }
        // Removed, installed or replaced while it was under way: it stays so, and the phone already knows.
        guard promotion(id: id)?.state.isActive == true else { return }
        markFailed(id: id, error: reason)
        if promotion(id: id)?.kind == .osFull { return } // (told by tellEnds, now or when the phone is back)
        _ = sendPhoneJSON?(phoneKey, Self.endedPayload(offerId: id, reason: reason))
    }

    /// Tell each phone how a system it accepted ended here, whatever ended it: failed, stopped, removed, replaced,
    /// or lost with the app. One that is away hears it when it is back. So too an overlay or app whose card
    /// the phone kept while it was away.
    private func tellEnds() {
        let ended = stateLock.withLock { lockedItems }
            .filter { $0.waitingPhone != nil && ![.promoting, .awaitingRestart, .trying].contains($0.state) }
        let heard = Set(ended.filter { draft in
            let word = draft.state == .failed ? Self.endedPayload(offerId: draft.id, reason: draft.lastError ?? "It failed on your Mac.")
                : draft.kind != .osFull ? Self.endedPayload(offerId: draft.id, state: "cleared", reason: "Removed on your Mac.")
                : ["t": "os_cancel", "offer_id": draft.id]
            return draft.waitingPhone.flatMap { sendPhoneJSON?($0, word) } ?? false
        }.map(\.id))
        guard !heard.isEmpty else { return }
        mutateStore {
            for idx in lockedItems.indices where heard.contains(lockedItems[idx].id) { lockedItems[idx].waitingPhone = nil }
            return (true, ())
        }
    }

    /// The phone went away while it took an overlay or app: that cannot finish now, so it fails here and can be
    /// sent again, and the phone's card ends at its next hello. A whole system is OwnerOSInstaller's.
    /// Returns what ended.
    @discardableResult
    func phoneLeft(_ phoneKey: String) -> [String] {
        let ended: [String] = mutateStore {
            var ended: [String] = []
            // (a phone that pulls goes on from where it was at its next hello)
            for idx in lockedItems.indices where lockedItems[idx].state == .promoting && lockedItems[idx].kind != .osFull
                && lockedItems[idx].targetPhoneKey == phoneKey && lockedItems[idx].publishedTo == nil {
                lockedItems[idx].state = .failed
                lockedItems[idx].lastError = "Your phone went away while \(lockedItems[idx].title) was installing. Send it again."
                lockedItems[idx].waitingPhone = phoneKey
                ended.append(lockedItems[idx].id)
            }
            return (!ended.isEmpty, ended)
        }
        for id in ended { setProgress(id: id) { _ in nil } }
        return ended
    }

    /// An accepted overlay still goes to the phone: not removed, failed or ended there since.
    func stillSending(_ id: String) -> Bool {
        promotion(id: id)?.state == .promoting
    }

    /// Back to a draft that can be sent again (stopped here), or to one on its way
    /// (this app restarted while the phone still holds its half).
    func setSending(id: String, _ sending: Bool) {
        setProgress(id: id) { sending ? $0 : nil }
        mutateStore {
            guard let idx = lockedItems.firstIndex(where: { $0.id == id }), lockedItems[idx].state.isActive else { return (false, ()) }
            lockedItems[idx].state = sending ? .promoting : .staged
            lockedItems[idx].lastError = nil
            return (true, ())
        }
    }

    /// Take a system the phone will start, is trying or went back from, out of the list. Preview and the phone stay as they are.
    func stopWaiting(id: String) {
        mutateStore {
            guard let idx = lockedItems.firstIndex(where: { $0.id == id }),
                  [.awaitingRestart, .rolledBack, .trying, .wentBack].contains(lockedItems[idx].state) else { return (false, ()) }
            lockedItems[idx].state = .dismissed
            return (true, ())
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
        asTry: Bool = false,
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
            if lockedItems[idx].kind == .osFull {
                lockedItems[idx].waitingPhone = phoneKey
                lockedItems[idx].asTry = asTry
            }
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
            fail(id: id, phoneKey: phoneKey, reason: err)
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
                // For `.osOverlay` and `.osFull`, keep `.promoting` until the phone's `offer_status` (`installed`/`failed`) arrives
                // (unless `offer_status` already transitioned the state).
                if snapshot.kind == .app {
                    self.markPromoted(id: id)
                }
            } else {
                self.fail(id: id, phoneKey: phoneKey, reason: message)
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

    /// `phoneKnows`: it ended there.
    func markFailed(id: String, error: String, phoneKnows: Bool = false) {
        mutateStore {
            guard let idx = lockedItems.firstIndex(where: { $0.id == id }) else { return (false, ()) }
            let told = phoneKnows && lockedItems[idx].waitingPhone != nil
            if phoneKnows { lockedItems[idx].waitingPhone = nil }
            // Removed, installed or replaced meanwhile: it stays so.
            guard lockedItems[idx].state.isActive else { return (told, ()) }
            lockedItems[idx].state = .failed
            lockedItems[idx].lastError = error
            return (true, ())
        }
    }

    func revert(id: String) {
        let promo: StagedPromotion? = mutateStore {
            guard let idx = lockedItems.firstIndex(where: { $0.id == id }) else { return (false, nil) }
            let target = lockedItems[idx]
            // The phone shows what it was offered until it hears this, now or at its hello. (One that pulls
            // hears the list without it: see mutateStore.)
            if target.state == .offered, target.publishedTo == nil { lockedItems[idx].waitingPhone = target.targetPhoneKey }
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
            for idx in lockedItems.indices where lockedItems[idx].state.isActive && !lockedItems[idx].leftPreview {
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
            for idx in lockedItems.indices where lockedItems[idx].state.isActive && !lockedItems[idx].leftPreview {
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
            for idx in lockedItems.indices where lockedItems[idx].state.isActive && !lockedItems[idx].leftPreview {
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
        let before = publishedLocked()
        let outcome = body()
        // What leaves the Mac's list (installed, removed, replaced by a newer draft) leaves the phone's too.
        var unpublished = false
        for idx in lockedItems.indices where lockedItems[idx].publishedTo != nil && !lockedItems[idx].state.isActive {
            lockedItems[idx].publishedTo = nil
            unpublished = true
        }
        let after = publishedLocked()
        let phones = Set(before.keys).union(after.keys).filter { before[$0] != after[$0] && !quietPhones.contains($0) }
        let snapshot = lockedItems
        let seq = nextLocalSeq
        stateLock.unlock()
        if !phones.isEmpty {
            onMain { service in for phone in phones { service.sendOfferList(to: phone) } }
        }
        if outcome.changed || unpublished {
            saveSnapshot(PromotionStoreSnapshot(version: 1, nextLocalSeq: seq, items: snapshot))
            if Thread.isMainThread {
                items = snapshot
                tellEnds()
            } else {
                DispatchQueue.main.async { [weak self] in
                    self?.items = snapshot
                    self?.tellEnds()
                }
            }
        }
        return outcome.result
    }

    /// What each phone is published: the Mac's part of it, which the phone hears again when it changes.
    private struct Shown: Equatable { let id: String; let gen: Int?; let build: OfferBuild?; let blob: OfferBlob? }
    private func publishedLocked() -> [String: Shown] {
        var out: [String: Shown] = [:]
        for item in lockedItems { if let phone = item.publishedTo { out[phone] = Shown(id: item.id, gen: item.gen, build: item.build, blob: item.blob) } }
        return out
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

        // 1. Recover any `.promoting` items left behind if the app closed mid-transfer. An overlay or app the
        // phone was taking cannot finish: it failed, and the phone's card ends at its next hello.
        // A published app or overlay keeps its state: the phone's next report settles it. A published system
        // was being built or sent here, which only this Mac can say: its build was lost with the app, so it is
        // offered as before. Its phone says its yes again at its hello, and the build starts anew; a transfer
        // that can go on takes it up before that (OwnerOSInstaller.restore).
        for idx in normalized.indices where normalized[idx].state == .promoting && normalized[idx].publishedTo != nil
            && normalized[idx].kind == .osFull {
            normalized[idx].state = .offered
            normalized[idx].waitingPhone = nil
            changed = true
        }
        for idx in normalized.indices where normalized[idx].state == .promoting && normalized[idx].publishedTo == nil {
            if normalized[idx].kind != .osFull, let phoneKey = normalized[idx].targetPhoneKey {
                normalized[idx].state = .failed
                normalized[idx].lastError = "This Mac's app closed while \(normalized[idx].title) was installing. Send it again."
                normalized[idx].waitingPhone = phoneKey
            } else {
                normalized[idx].state = .staged
            }
            changed = true
        }

        // 1b. An offer still out cannot be known to have reached the phone. An overlay's build was lost with the
        // app: it goes back to Send, and the phone's card ends at its hello. Another is offered again at the
        // hello, the newest one per phone only (the phone holds one card).
        var owed: [String: Date] = [:]
        var newestOffer: [String: Int] = [:]
        for idx in normalized.indices where normalized[idx].state == .offered && normalized[idx].publishedTo == nil {
            if normalized[idx].kind == .osOverlay {
                normalized[idx].state = .staged
                normalized[idx].lastError = "This Mac’s app closed before \(normalized[idx].title) was built. Send it again."
                normalized[idx].waitingPhone = normalized[idx].targetPhoneKey
                changed = true
                continue
            }
            let phone = normalized[idx].targetPhoneKey ?? ""
            if let prev = newestOffer[phone], normalized[prev].localSeq > normalized[idx].localSeq {
                normalized[idx].state = .staged
                normalized[idx].lastError = "Your phone has one card at a time. Send it again."
                changed = true
            } else {
                if let prev = newestOffer[phone] {
                    normalized[prev].state = .staged
                    normalized[prev].lastError = "Your phone has one card at a time. Send it again."
                    changed = true
                }
                newestOffer[phone] = idx
            }
        }
        // (a whole system's card repeats the owner's answer itself at the hello: sent again, that answer is lost)
        // It is timed all the same: one that never reached the phone goes back to Send once the phone is here.
        for idx in newestOffer.values { owed[normalized[idx].id] = Date() }
        let systemsOut = Set(newestOffer.values.filter { normalized[$0].kind == .osFull }.map { normalized[$0].id })

        // 2. Enforce the single-slot invariant ("at most 1 active draft per slotKey") on load.
        // What the phone starts next, is trying or went back from, sits beside a newer draft.
        var newestIdxBySlot: [String: Int] = [:]
        for idx in normalized.indices where normalized[idx].state.isActive
            && ![.awaitingRestart, .rolledBack, .trying, .wentBack].contains(normalized[idx].state) {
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
        for idx in normalized.indices where normalized[idx].publishedTo != nil && !normalized[idx].state.isActive {
            normalized[idx].publishedTo = nil
            changed = true
        }

        stateLock.lock()
        lockedItems = normalized
        unanswered = owed
        notResent = systemsOut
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
