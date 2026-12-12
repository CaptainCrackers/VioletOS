// The Mac's identity and the phones it is paired with, kept in the login
// Keychain so a restart (or a move to another network) needs no new scan.
import CryptoKit
import Darwin
import Foundation
import Security

struct PairedPhone: Codable, Equatable, Identifiable {
    var key: String      // the phone's Ed25519 public key, hex
    var name: String
    var relay: String
    var architecture: String?
    var label: String?
    var agentName: String?
    var voice: String?
    var backend: String?
    var isPrimary: Bool?
    var discreetOnMac: Bool?
    var appModel: Bool?
    var allowPublishing: Bool?
    var addedAt: Date?
    var id: String { key }
    var displayName: String { label ?? Self.normalizedName(name) }
    var discreet: Bool { discreetOnMac ?? true }
    /// The emulator identity is defined by its local relay, never its display name.
    var isEmulator: Bool {
        relay.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "http://agent-relay.violet"
    }

    static let defaultHandsetName = "Violet phone"

    /// Replace legacy Moto model names (from older pairings, QR codes, or phone handshakes)
    /// with "Violet phone" without requiring re-pairing.
    static func normalizedName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return defaultHandsetName }
        let lower = trimmed.lowercased()
        if lower == "moto"
            || lower.contains("moto g")
            || lower.contains("motorola")
            || lower.contains("xt2163")
            || lower.contains("xt2413")
        {
            return defaultHandsetName
        }
        return trimmed
    }
}

struct Saved: Codable {
    var seed: String     // the Mac's Ed25519 seed, hex
    var phones: [PairedPhone]
    var name: String?    // what the user calls the agent; "Violet" when unset
    var voice: String?   // the Phonon voice
    var backend: String? // legacy voice backend
    /// Set only by a new explicit onboarding choice, never inferred from sign-in.
    var preferredConversationBackend: String?
    var phonesWithFirstApp: Set<String>?
    var legacyWorkspaceOwner: String?
    var appModel: Bool?  // legacy setting migrated into the original phone profile
    /// Preserved legacy identities, disconnected until the user explicitly keeps one.
    var inactivePhysicalPhones: [PairedPhone]?

    var physicalPhoneCandidates: [PairedPhone] {
        phones.filter { !$0.isEmulator } + (inactivePhysicalPhones ?? [])
    }

    var requiresPhysicalPhoneSelection: Bool {
        !phones.contains { !$0.isEmulator } && !(inactivePhysicalPhones ?? []).isEmpty
    }

    /// Older releases could connect several handsets. Do not guess which identity
    /// owns this instance, even if a legacy record says it is primary.
    @discardableResult
    mutating func migratePhysicalPhoneBinding() -> Bool {
        let physical = phones.filter { !$0.isEmulator }
        guard physical.count > 1 else { return false }
        var archived = inactivePhysicalPhones ?? []
        for phone in physical where !archived.contains(where: { $0.key == phone.key }) {
            archived.append(phone)
        }
        inactivePhysicalPhones = archived
        phones.removeAll { !$0.isEmulator }
        return true
    }

    @discardableResult
    mutating func choosePhysicalPhone(_ key: String) -> PairedPhone? {
        guard let selected = physicalPhoneCandidates.first(where: { $0.key == key }),
              !selected.isEmulator else { return nil }
        var archived = physicalPhoneCandidates.filter { $0.key != key }
        // Selection retains every other profile for recovery without connecting it.
        archived = archived.reduce(into: []) { result, p in
            if !result.contains(where: { $0.key == p.key }) { result.append(p) }
        }
        inactivePhysicalPhones = archived.isEmpty ? nil : archived
        phones.removeAll { !$0.isEmulator }
        var phone = selected
        phone.isPrimary = true
        phone.discreetOnMac = false
        phones.append(phone)
        return phone
    }

    static let legacyReplacementAuthorization = "legacy-selection-approved"

    func canAcceptPhysicalPairing(_ incoming: PairedPhone, replacing key: String?) -> Bool {
        guard !incoming.isEmulator else { return true }
        let physical = phones.filter { !$0.isEmulator }
        guard !requiresPhysicalPhoneSelection || key == Self.legacyReplacementAuthorization else { return false }
        return physical.isEmpty || (physical.count == 1 &&
            (physical[0].key == incoming.key || physical[0].key == key))
    }

    /// Called only after the user approved replacement and the new handshake completed.
    mutating func acceptPairing(_ incoming: PairedPhone, replacing key: String?) -> PairedPhone? {
        guard canAcceptPhysicalPairing(incoming, replacing: key) else { return nil }
        if !incoming.isEmulator {
            var archived = inactivePhysicalPhones ?? []
            for outgoing in phones where !outgoing.isEmulator && outgoing.key != incoming.key {
                if !archived.contains(where: { $0.key == outgoing.key }) { archived.append(outgoing) }
            }
            archived.removeAll { $0.key == incoming.key }
            inactivePhysicalPhones = archived.isEmpty ? nil : archived
            phones.removeAll { !$0.isEmulator && $0.key != incoming.key }
        }
        return paired(incoming)
    }

    mutating func migrateSinglePhone() {
        guard phones.count == 1, phones[0].isPrimary == nil, phones[0].addedAt == nil else { return }
        legacyWorkspaceOwner = phones[0].key
        phones[0].isPrimary = true
        phones[0].discreetOnMac = false
        phones[0].agentName = name
        phones[0].appModel = appModel
        phones[0].voice = voice
        phones[0].backend = backend
    }

    /// Rewrite any saved legacy Moto model names in-place so existing pairings stop surfacing them.
    @discardableResult
    mutating func migrateLegacyNames() -> Bool {
        var changed = false
        for i in phones.indices {
            let clean = PairedPhone.normalizedName(phones[i].name)
            if phones[i].name != clean {
                phones[i].name = clean
                changed = true
            }
        }
        return changed
    }

    /// A new handshake may change the route and reported name, but the phone keeps its profile.
    mutating func paired(_ incoming: PairedPhone) -> PairedPhone {
        let cleanName = PairedPhone.normalizedName(incoming.name)
        if let i = phones.firstIndex(where: { $0.key == incoming.key }) {
            phones[i].relay = incoming.relay
            phones[i].name = cleanName
            return phones[i]
        }
        var phone = incoming
        phone.backend = phone.backend ?? preferredConversationBackend
        phone.name = cleanName
        phone.isPrimary = phones.isEmpty
        phone.discreetOnMac = !phones.isEmpty
        phone.addedAt = Date()
        phones.append(phone)
        return phone
    }

    mutating func makePrimary(_ key: String) {
        for i in phones.indices {
            let mine = phones[i].key == key
            phones[i].isPrimary = mine
            phones[i].discreetOnMac = !mine
        }
    }

    mutating func forget(_ key: String) {
        phones.removeAll { $0.key == key }
        phonesWithFirstApp?.remove(key)
    }

    /// The phone the chat window targets: when the local emulator is active, route to the
    /// emulator so chat/builds/installs never hit a paired physical handset; otherwise the
    /// primary phone (or first paired).
    func activeShownPhone(emulatorActive: Bool, emulatorRelay: String) -> PairedPhone? {
        if emulatorActive, let emu = phones.first(where: { $0.relay == emulatorRelay }) {
            return emu
        }
        let physical = phones.filter { !$0.isEmulator }
        return physical.count == 1 ? physical[0] : nil
    }

    /// True when the local emulator entry is already registered with the exact expected metadata
    /// and no stale local-emulator entries exist (so re-registering would be a no-op).
    func hasRegisteredLocalEmulator(key: String, relay: String) -> Bool {
        guard !phones.contains(where: { $0.relay == relay && $0.key != key }) else { return false }
        return phones.contains(where: {
            $0.key == key && $0.relay == relay && $0.name == "VioletOS emulator" && $0.discreetOnMac == false
        })
    }

    /// Register or refresh the local emulator pairing without disturbing any physical phone
    /// pairing or its `isPrimary` flag.
    @discardableResult
    mutating func registerLocalEmulator(key: String, relay: String) -> PairedPhone {
        // Replace any stale local-emulator entry with a different key, leaving all physical phones intact.
        phones.removeAll { $0.relay == relay && $0.key != key }
        if let i = phones.firstIndex(where: { $0.key == key }) {
            phones[i].relay = relay
            phones[i].name = "VioletOS emulator"
            phones[i].discreetOnMac = false
            return phones[i]
        }
        var phone = PairedPhone(key: key, name: "VioletOS emulator", relay: relay)
        phone.backend = preferredConversationBackend
        phone.isPrimary = phones.isEmpty
        phone.discreetOnMac = false
        phone.addedAt = Date()
        phones.append(phone)
        return phone
    }

}

enum Store {
    static let productionRelay = "https://relay.chariots.sh"
    private static let service = "com.immortal.violet.agent"
    /// VIOLET_AGENT_PROFILE keeps a separate identity and pairing (the QEMU test uses "test").
    static var profile: String {
        AgentIsolation.profile
    }

    private static var account: String {
        profile.isEmpty ? "identity" : "identity-\(profile)"
    }

    // The login keychain uses legacy access controls. Disable their prompts
    // before any companion keychain access, including the Shield signer.
    private static let noninteractive = SecKeychainSetUserInteractionAllowed(false) == errSecSuccess
    /// the keys as the Keychain holds them; nil when bypassed (`--support-dir`) or refused.
    private static let fromKeychain = AgentIsolation.requestedSupportDirectory == nil ? load() : nil
    /// An isolated support dir (`--support-dir`) or a development profile (`VIOLET_AGENT_PROFILE`)
    /// refused by the Keychain keeps its keys in `<support>/pairing-keys.json`.
    static let initial = fromKeychain ?? loadFile()

    private static var file: URL? {
        if let explicit = AgentIsolation.requestedSupportDirectory {
            return explicit.appendingPathComponent("pairing-keys.json")
        }
        let p = profile
        guard !p.isEmpty else { return nil }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Violet Agent \(p)/pairing-keys.json")
    }

    private static func loadFile() -> Saved? {
        guard let file else { return nil }
        if let data = try? Data(contentsOf: file), var saved = try? JSONDecoder().decode(Saved.self, from: data) {
            let renamed = saved.migrateLegacyNames()
            if saved.migratePhysicalPhoneBinding() || renamed { writeFile(saved) }
            return saved
        }
        let fresh = Saved(seed: Curve25519.Signing.PrivateKey().rawRepresentation.hex, phones: [])
        return writeFile(fresh) ? fresh : nil
    }

    @discardableResult
    private static func writeFile(_ saved: Saved) -> Bool {
        guard let file, let data = try? JSONEncoder().encode(saved) else { return false }
        let fm = FileManager.default
        let parent = file.deletingLastPathComponent()
        try? fm.createDirectory(
            at: parent,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let tmp = parent.appendingPathComponent(".\(file.lastPathComponent).\(UUID().uuidString).tmp")
        defer { try? fm.removeItem(at: tmp) }
        guard fm.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            return false
        }
        return Darwin.rename(tmp.path, file.path) == 0
    }

    private static var item: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    private static func load() -> Saved? {
        guard noninteractive else { return nil }
        var query = item
        query[kSecReturnData as String] = true
        var out: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        if status == errSecItemNotFound {
            let fresh = Saved(seed: Curve25519.Signing.PrivateKey().rawRepresentation.hex, phones: [])
            // Add only. A concurrent launch may already have created the item.
            let added = add(fresh)
            if added == errSecSuccess { return fresh }
            guard added == errSecDuplicateItem,
                  SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess else { return nil }
        } else if status != errSecSuccess {
            return nil
        }
        guard let data = out as? Data, var saved = try? JSONDecoder().decode(Saved.self, from: data) else {
            return nil
        }
        let legacy = "https://agent-2af29451c05342fcbb9db79b4df48ce1.apps.chariots.sh"
        let migrated = saved.phones.indices.filter { saved.phones[$0].relay == legacy }
        for index in migrated {
            saved.phones[index].relay = productionRelay
        }
        let legacyProfile = saved.legacyWorkspaceOwner
        saved.migrateSinglePhone()
        let renamed = saved.migrateLegacyNames()
        let bindingChanged = saved.migratePhysicalPhoneBinding()
        if !migrated.isEmpty || legacyProfile != saved.legacyWorkspaceOwner || renamed || bindingChanged { update(saved) }
        return saved
    }

    @discardableResult
    static func save(_ saved: Saved) -> Bool {
        guard initial != nil else { return false }
        if fromKeychain == nil { return writeFile(saved) }
        let result = update(saved)
        return result == errSecSuccess || (result == errSecItemNotFound && add(saved) == errSecSuccess)
    }

    @discardableResult
    private static func update(_ saved: Saved) -> OSStatus {
        guard let data = try? JSONEncoder().encode(saved) else { return errSecParam }
        let values = [kSecValueData as String: data]
        return SecItemUpdate(item as CFDictionary, values as CFDictionary)
    }

    @discardableResult
    private static func add(_ saved: Saved) -> OSStatus {
        guard let data = try? JSONEncoder().encode(saved) else { return errSecParam }
        var attributes = item
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        attributes[kSecAttrLabel as String] = "Violet Agent pairing keys"
        return SecItemAdd(attributes as CFDictionary, nil)
    }

    static func identity(_ s: Saved) -> Curve25519.Signing.PrivateKey {
        (Data(hex: s.seed)).flatMap { try? Curve25519.Signing.PrivateKey(rawRepresentation: $0) } ?? Curve25519.Signing.PrivateKey()
    }
}

/// Only the phone that owned the legacy profile can inherit its private files.
/// Each rename is atomic. An interruption can resume at the first remaining file.
enum PhoneFiles {
    static func prepare(key: String, support: URL, legacyOwner: String?) throws -> URL {
        guard key.utf8.count == 64, key.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let directory = support.appendingPathComponent("phones").appendingPathComponent(key)
        let fm = FileManager.default
        let shield = directory.appendingPathComponent("shield")
        try fm.createDirectory(at: shield, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        func move(_ oldName: String, to target: URL) throws {
            let source = support.appendingPathComponent(oldName)
            if fm.fileExists(atPath: source.path), !fm.fileExists(atPath: target.path) {
                try fm.moveItem(at: source, to: target)
            }
        }
        try move("apps-cache-\(key.prefix(12)).json", to: directory.appendingPathComponent("apps-cache.json"))
        guard key == legacyOwner else { return directory }
        let voice = directory.appendingPathComponent("voice")
        try move("voice", to: voice)
        try move("rose", to: voice)
        for file in ["agent.log", "voice.log", "rose.log", "timings.jsonl", "mic.wav", "status.json",
                     "python-sent.json", "host-data", "host-apps", "app-icons"] {
            try move(file, to: directory.appendingPathComponent(file))
        }
        for file in ["shield-status.json", "shield-feedback.jsonl", "shield-verdicts.jsonl"] {
            try move(file, to: shield.appendingPathComponent(file))
        }
        return directory
    }
}
