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

/// A narrow injectable boundary keeps failure and race tests away from the user's Keychain.
struct PairingKeychainAccess {
    var read: (Bool) -> (OSStatus, Data?)
    var add: (Data, Bool) -> OSStatus
    var update: (Data, Bool) -> OSStatus
}

final class PairingStore {
    private let lock = NSRecursiveLock()
    private let access: PairingKeychainAccess?
    private let file: URL?
    private var loadedData: Data?
    private(set) var lastError: String?
    private(set) var lastStatus: OSStatus?

    init(access: PairingKeychainAccess) { self.access = access; file = nil }
    init(file: URL) { self.file = file; access = nil }

    private static func encode(_ saved: Saved) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(saved)
    }

    private func fail(_ status: OSStatus?, _ message: String? = nil) {
        lastStatus = status
        if let message { lastError = message; return }
        switch status {
        case errSecInteractionNotAllowed:
            lastError = "Choose Try again and approve Violet Agent if macOS asks. If your login keychain is locked, unlock it first."
        case errSecDuplicateItem:
            lastError = "More than one Keychain record matches this Mac’s pairing identity. Contact Violet support. No records were changed."
        case errSecAuthFailed:
            // Legacy macOS keychains also report this when the keychain is locked.
            lastError = "Violet Agent couldn’t access its pairing keys. Unlock your login keychain if needed, then try again and approve access if macOS asks."
        case errSecUserCanceled:
            lastError = "Keychain access was not approved. Try again and approve Violet Agent when macOS asks."
        case errSecNotAvailable:
            lastError = "The login keychain is unavailable. Open Keychain Access, check that your login keychain is available and unlocked, then try again."
        case errSecDecode:
            lastError = "Your saved pairing keys could not be read. They have been preserved. Contact Violet support for recovery."
        case errSecItemNotFound:
            lastError = "Your saved pairing keys are no longer available. Try again. If this continues, contact Violet support."
        default:
            lastError = "Violet Agent could not access your saved pairing keys (macOS error \(status ?? errSecInternalComponent)). Try again. If this continues, contact Violet support."
        }
    }

    private func decode(_ data: Data?) -> Saved? {
        guard let data, var saved = try? JSONDecoder().decode(Saved.self, from: data) else {
            fail(errSecDecode); return nil
        }
        let records = saved.phones + (saved.inactivePhysicalPhones ?? [])
        guard Set(records.map { $0.key.lowercased() }).count == records.count,
              records.allSatisfy({ Data(hex: $0.key)?.count == 32 }),
              let seed = Data(hex: saved.seed), seed.count == 32,
              (try? Curve25519.Signing.PrivateKey(rawRepresentation: seed)) != nil else {
            fail(errSecDecode)
            return nil
        }
        let legacy = "https://agent-2af29451c05342fcbb9db79b4df48ce1.apps.chariots.sh"
        for index in saved.phones.indices where saved.phones[index].relay == legacy {
            saved.phones[index].relay = Store.productionRelay
        }
        saved.migrateSinglePhone()
        saved.migrateLegacyNames()
        saved.migratePhysicalPhoneBinding()
        // Migrations stay in memory until the next explicit save. Loading must never
        // overwrite pairings written by a second process between read and migration.
        return saved
    }

    private func loaded(_ data: Data?) -> Saved? {
        guard let saved = decode(data) else { return nil }
        loadedData = data
        lastError = nil; lastStatus = nil
        return saved
    }

    func load(allowInteraction: Bool = false) -> Saved? {
        lock.lock(); defer { lock.unlock() }
        lastError = nil; lastStatus = nil
        if let file {
            do { return loaded(try Data(contentsOf: file)) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                guard loadedData == nil else { fail(errSecItemNotFound); return nil }
                let fresh = Saved(seed: Curve25519.Signing.PrivateKey().rawRepresentation.hex, phones: [])
                // Atomic create-only linking prevents concurrent first launches from replacing an identity.
                guard writeFile(fresh, createOnly: true) else {
                    if FileManager.default.fileExists(atPath: file.path) {
                        do { return loaded(try Data(contentsOf: file)) }
                        catch { fail(nil, "Your saved pairing keys could not be opened. Check the support folder's permissions, then try again."); return nil }
                    }
                    return nil
                }
                loadedData = Self.encode(fresh)
                return fresh
            } catch {
                fail(nil, "Your saved pairing keys could not be opened. Check the support folder's permissions, then try again.")
                return nil
            }
        }
        guard let access else { return nil }
        let (status, data) = access.read(allowInteraction)
        if status == errSecSuccess { return loaded(data) }
        guard status == errSecItemNotFound, loadedData == nil else { fail(status); return nil }
        let fresh = Saved(seed: Curve25519.Signing.PrivateKey().rawRepresentation.hex, phones: [])
        guard let encoded = Self.encode(fresh) else { fail(errSecParam); return nil }
        let added = access.add(encoded, allowInteraction)
        if added == errSecSuccess { loadedData = encoded; return fresh }
        if added == errSecDuplicateItem {
            let (retry, existing) = access.read(allowInteraction)
            guard retry == errSecSuccess else { fail(retry); return nil }
            return loaded(existing)
        }
        fail(added)
        return nil
    }

    @discardableResult
    func save(_ saved: Saved, allowInteraction: Bool = false) -> Bool {
        lock.lock(); defer { lock.unlock() }
        lastError = nil; lastStatus = nil
        guard let encoded = Self.encode(saved), decode(encoded) != nil else { return false }
        // Never convert an inaccessible, damaged, missing, or different identity into
        // a new record. A pairing handshake must know its trust state was persisted.
        let existing: Saved?
        let persistedData: Data?
        if let file {
            do { persistedData = try Data(contentsOf: file); existing = decode(persistedData) }
            catch { fail(nil, "Your saved pairing keys could not be opened. Check the support folder's permissions, then try again."); return false }
        } else if let access {
            let (status, data) = access.read(allowInteraction)
            guard status == errSecSuccess else { fail(status); return false }
            persistedData = data
            existing = decode(data)
        } else { return false }
        guard let existing else { return false }
        guard existing.seed == saved.seed else {
            fail(nil, "Your pairing identity changed in another Violet Agent session. Close other copies, then try again.")
            return false
        }
        guard let loadedData, loadedData == persistedData else {
            fail(nil, "Your saved pairing settings changed in another Violet Agent session. Close other copies, then try again to reload them.")
            return false
        }
        if file != nil {
            guard writeFile(saved, createOnly: false) else { return false }
            self.loadedData = encoded
            return true
        }
        guard let access else { return false }
        let status = access.update(encoded, allowInteraction)
        guard status == errSecSuccess else { fail(status); return false }
        self.loadedData = encoded
        return true
    }

    private func writeFile(_ saved: Saved, createOnly: Bool) -> Bool {
        guard let file, let data = Self.encode(saved) else { fail(errSecParam); return false }
        let fm = FileManager.default
        let parent = file.deletingLastPathComponent()
        do { try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
        catch { fail(nil, "Your pairing keys could not be saved. Check the support folder's permissions and available disk space, then try again."); return false }
        let temp = parent.appendingPathComponent(".\(file.lastPathComponent).\(UUID().uuidString).tmp")
        defer { try? fm.removeItem(at: temp) }
        guard fm.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            fail(nil, "Your pairing keys could not be saved. Check the support folder's permissions and available disk space, then try again.")
            return false
        }
        // link is atomic and fails if the destination already exists.
        let result = createOnly ? Darwin.link(temp.path, file.path) : Darwin.rename(temp.path, file.path)
        guard result == 0 else {
            fail(nil, "Your pairing keys could not be saved. Check the support folder's permissions and available disk space, then try again.")
            return false
        }
        lastError = nil; lastStatus = nil
        return true
    }
}

enum Store {
    static let productionRelay = "https://relay.chariots.sh"
    private static let service = "com.immortal.violet.agent"
    static var profile: String { AgentIsolation.profile }
    private static var account: String { profile.isEmpty ? "identity" : "identity-\(profile)" }
    private static var item: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    private static let keychainLock = NSRecursiveLock()

    private static func withKeychain<T>(allowInteraction: Bool, _ body: () -> T) -> (OSStatus, T?) {
        keychainLock.lock(); defer { keychainLock.unlock() }
        let policy = SecKeychainSetUserInteractionAllowed(allowInteraction)
        guard policy == errSecSuccess else { return (policy, nil) }
        defer { SecKeychainSetUserInteractionAllowed(false) }
        return (errSecSuccess, body())
    }

    /// All companion clients share the lock because legacy login keychains use
    /// process-wide interaction policy. Approval is enabled only for a user action.
    static func withQuietKeychain<T>(_ body: () -> T) -> T? {
        withKeychain(allowInteraction: false, body).1
    }

    // A label is not unique. Look only at exact service/account matches and
    // refuse ambiguous identities across multiple keychains before reading or updating.
    private static func uniqueItemStatus() -> OSStatus {
        var query = item
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        query[kSecReturnRef as String] = true
        var refs: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &refs)
        guard status == errSecSuccess else { return status }
        guard let matches = refs as? [Any], !matches.isEmpty else { return errSecDecode }
        return matches.count == 1 ? errSecSuccess : errSecDuplicateItem
    }

    private static let storage: PairingStore = {
        if let explicit = AgentIsolation.requestedSupportDirectory {
            return PairingStore(file: explicit.appendingPathComponent("pairing-keys.json"))
        }
        // Retain existing development file identities when a profile already has one.
        if !profile.isEmpty {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            let file = base.appendingPathComponent("Violet Agent \(profile)/pairing-keys.json")
            if FileManager.default.fileExists(atPath: file.path),
               withQuietKeychain({ uniqueItemStatus() }) == errSecItemNotFound {
                return PairingStore(file: file)
            }
        }
        return PairingStore(access: PairingKeychainAccess(
            read: { allow in
                let (policy, result) = withKeychain(allowInteraction: allow) {
                    let match = uniqueItemStatus()
                    guard match == errSecSuccess else { return (match, nil as Data?) }
                    var query = item
                    query[kSecReturnData as String] = true
                    var out: AnyObject?
                    let status = SecItemCopyMatching(query as CFDictionary, &out)
                    return (status, out as? Data)
                }
                return result ?? (policy, nil)
            },
            add: { data, allow in
                let (policy, result) = withKeychain(allowInteraction: allow) {
                    var attributes = item
                    attributes[kSecValueData as String] = data
                    attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
                    attributes[kSecAttrLabel as String] = "Violet Agent pairing keys"
                    return SecItemAdd(attributes as CFDictionary, nil)
                }
                return result ?? policy
            },
            update: { data, allow in
                let (policy, result) = withKeychain(allowInteraction: allow) {
                    SecItemUpdate(item as CFDictionary, [kSecValueData as String: data] as CFDictionary)
                }
                return result ?? policy
            }
        ))
    }()

    static var initial: Saved? { reload() }
    static var lastError: String? { storage.lastError }
    static var lastStatus: OSStatus? { storage.lastStatus }
    static func reload(allowInteraction: Bool = false) -> Saved? { storage.load(allowInteraction: allowInteraction) }
    @discardableResult static func save(_ saved: Saved, allowInteraction: Bool = false) -> Bool {
        storage.save(saved, allowInteraction: allowInteraction)
    }

    static func identity(_ saved: Saved) -> Curve25519.Signing.PrivateKey {
        // All persistent records are validated by PairingStore before reaching HostModel.
        guard let seed = Data(hex: saved.seed), let identity = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed) else {
            preconditionFailure("Pairing identity must be validated before use")
        }
        return identity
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
