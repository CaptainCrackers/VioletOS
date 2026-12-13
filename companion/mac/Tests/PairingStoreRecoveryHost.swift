import CryptoKit
import Foundation
import Security

/// Pure injected Keychain results and a temporary file, never the login keychain.
@main
struct PairingStoreRecoveryHost {
    final class Fake {
        var data: Data?
        var readStatus: OSStatus = errSecSuccess
        var addStatus: OSStatus = errSecSuccess
        var updateStatus: OSStatus = errSecSuccess
        var reads: [Bool] = []
        var adds = 0
        var updates = 0
        var competingData: Data?
        var approvalRequired = false
        var access: PairingKeychainAccess {
            PairingKeychainAccess(read: { allow in
                self.reads.append(allow)
                if self.approvalRequired && !allow { return (errSecInteractionNotAllowed, nil) }
                return (self.readStatus, self.data)
            }, add: { data, _ in
                self.adds += 1
                if let competing = self.competingData {
                    self.data = competing; self.readStatus = errSecSuccess
                    return errSecDuplicateItem
                }
                if self.addStatus == errSecSuccess { self.data = data; self.readStatus = errSecSuccess }
                return self.addStatus
            }, update: { data, allow in
                self.updates += 1
                if self.approvalRequired && !allow { return errSecInteractionNotAllowed }
                if self.updateStatus == errSecSuccess { self.data = data }
                return self.updateStatus
            })
        }
    }

    static func main() throws {
        let seed = String(repeating: "a1", count: 32)
        let phone = PairedPhone(key: String(repeating: "b2", count: 32), name: "Tester", relay: Store.productionRelay)
        let saved = Saved(seed: seed, phones: [phone])
        let data = try JSONEncoder().encode(saved)
        let f = Fake(); f.data = data
        let store = PairingStore(access: f.access)
        for status in [errSecDuplicateItem, errSecInteractionNotAllowed, errSecAuthFailed, errSecUserCanceled, errSecNotAvailable, errSecDecode] {
            f.readStatus = status
            precondition(store.load() == nil && store.lastError != nil && store.lastStatus == status)
            precondition(f.adds == 0 && f.updates == 0 && f.data == data)
            f.readStatus = errSecSuccess
            precondition(store.load(allowInteraction: true)?.seed == seed)
            precondition(store.lastError == nil)
        }
        f.approvalRequired = true
        precondition(store.load() == nil)
        precondition(store.load(allowInteraction: true)?.phones.map { $0.key } == [phone.key])
        var changed = saved; changed.name = "Iris"
        precondition(store.save(changed) == false)
        precondition(f.data == data)
        precondition(store.save(changed, allowInteraction: true))
        precondition(f.reads.last == true)
        f.approvalRequired = false
        precondition(store.load()?.name == "Iris")
        f.updateStatus = errSecAuthFailed
        var edited = changed; edited.voice = "new"
        precondition(!store.save(edited) && store.lastStatus == errSecAuthFailed)
        f.updateStatus = errSecSuccess
        precondition(store.save(edited))
        // Same-identity concurrent changes must not erase the second session's pairing.
        var concurrent = edited
        concurrent.phones.append(PairedPhone(key: String(repeating: "c3", count: 32), name: "Other", relay: "local"))
        f.data = try JSONEncoder().encode(concurrent)
        precondition(!store.save(edited))
        precondition(store.lastError?.contains("another Violet Agent session") == true)
        let retainedConcurrent = try JSONDecoder().decode(Saved.self, from: f.data!)
        precondition(retainedConcurrent.phones.count == 2)
        // A changed identity cannot be overwritten by an old in-memory host.
        concurrent.seed = String(repeating: "d4", count: 32)
        f.data = try JSONEncoder().encode(concurrent)
        precondition(!store.save(edited) && store.lastError?.contains("identity changed") == true)
        // First-launch creation is add-only and a duplicate reloads the winner.
        let race = Fake(); race.readStatus = errSecItemNotFound; race.competingData = data
        let racingStore = PairingStore(access: race.access)
        precondition(racingStore.load()?.seed == seed && race.adds == 1 && race.updates == 0)
        let fresh = Fake(); fresh.readStatus = errSecItemNotFound
        let newStore = PairingStore(access: fresh.access)
        precondition(newStore.load()?.seed.count == 64 && fresh.adds == 1)
        let persistedFresh = try JSONDecoder().decode(Saved.self, from: fresh.data!)
        precondition(newStore.load()?.seed == persistedFresh.seed)
        fresh.readStatus = errSecItemNotFound
        precondition(newStore.load() == nil && fresh.adds == 1, "Do not replace a disappeared identity")
        let failedCreate = Fake(); failedCreate.readStatus = errSecItemNotFound; failedCreate.addStatus = errSecInteractionNotAllowed
        precondition(PairingStore(access: failedCreate.access).load() == nil && failedCreate.data == nil)
        // Malformed data and invalid seeds never become new identities.
        for corrupt in [Data("broken".utf8), Data("{\"seed\":\"bad\",\"phones\":[]}".utf8)] {
            f.data = corrupt
            precondition(store.load() == nil && store.lastStatus == errSecDecode && f.data == corrupt)
        }
        var duplicate = saved; duplicate.phones.append(phone)
        f.data = try JSONEncoder().encode(duplicate)
        precondition(store.load() == nil && store.lastStatus == errSecDecode)
        var invalidPhone = saved; invalidPhone.phones[0].key = "bad"
        f.data = try JSONEncoder().encode(invalidPhone)
        precondition(store.load() == nil && store.lastStatus == errSecDecode)
        var forward = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        forward["inactivePhysicalPhones"] = [["key": String(repeating: "7a", count: 32), "name": "Other phone", "relay": Store.productionRelay]]
        let forwardData = try JSONSerialization.data(withJSONObject: forward)
        f.data = forwardData
        precondition(store.load()?.inactivePhysicalPhones?.first?.name == "Other phone")
        precondition(f.data == forwardData)
        // A pre-upgrade identity may need approval and hold multiple physical phones.
        // Unlocking must never select one or discard any of the saved pairings.
        let locked = Fake()
        let other = PairedPhone(key: String(repeating: "7a", count: 32), name: "Other", relay: Store.productionRelay)
        let originals = try JSONEncoder().encode(Saved(seed: seed, phones: [phone, other]))
        locked.data = originals
        locked.approvalRequired = true
        let upgrade = PairingStore(access: locked.access)
        precondition(upgrade.load() == nil)
        var recovered = upgrade.load(allowInteraction: true)!
        precondition(recovered.requiresPhysicalPhoneSelection && recovered.phones.isEmpty)
        precondition(locked.updates == 0 && locked.adds == 0 && locked.data == originals)
        precondition(recovered.choosePhysicalPhone(other.key)?.key == other.key)
        precondition(!upgrade.save(recovered) && locked.data == originals)
        precondition(upgrade.save(recovered, allowInteraction: true))
        let reopened = PairingStore(access: locked.access).load(allowInteraction: true)!
        precondition(reopened.seed == seed && reopened.phones.map { $0.key } == [other.key])
        precondition(reopened.inactivePhysicalPhones?.map { $0.key } == [phone.key])
        // Loading a legacy record migrates in memory without writing behind another host.
        var legacy = saved; legacy.phones[0].name = "Moto G Play"; legacy.phones[0].relay = "https://agent-2af29451c05342fcbb9db79b4df48ce1.apps.chariots.sh"
        f.data = try JSONEncoder().encode(legacy)
        let before = f.data; let writes = f.updates
        let migrated = store.load()!
        precondition(migrated.phones[0].name == "Violet phone" && migrated.phones[0].relay == Store.productionRelay)
        precondition(f.data == before && f.updates == writes)
        precondition(store.save(migrated))
        // File fixture validates silent clean creation, permissions, relaunch, corruption and retry.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pairing-store-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("keys.json")
        let files = PairingStore(file: file)
        let created = files.load()!
        precondition(created.phones.isEmpty)
        let perms = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as! NSNumber
        precondition(perms.intValue == 0o600)
        precondition(PairingStore(file: file).load()?.seed == created.seed)
        try Data("damaged".utf8).write(to: file)
        precondition(files.load() == nil && files.lastStatus == errSecDecode)
        let damaged = try Data(contentsOf: file)
        precondition(damaged == Data("damaged".utf8))
        try data.write(to: file)
        precondition(files.load()?.seed == seed && files.lastError == nil)
        precondition(files.save(saved))
        precondition(files.save(saved))
        precondition(files.save(saved))
        // Concurrent clean file starts all recover the one atomically installed seed.
        let racingFile = root.appendingPathComponent("concurrent/keys.json")
        let resultLock = NSLock()
        var identities: [String] = []
        DispatchQueue.concurrentPerform(iterations: 12) { _ in
            let result = PairingStore(file: racingFile).load()
            resultLock.lock(); defer { resultLock.unlock() }
            if let result { identities.append(result.seed) }
        }
        precondition(identities.count == 12 && Set(identities).count == 1)
        // A path or creation error cannot be mistaken for a missing identity.
        let blockedParent = root.appendingPathComponent("blocked")
        try Data("preserve".utf8).write(to: blockedParent)
        let blocked = PairingStore(file: blockedParent.appendingPathComponent("keys.json"))
        precondition(blocked.load() == nil && blocked.lastError != nil)
        let retained = try Data(contentsOf: blockedParent)
        precondition(retained == Data("preserve".utf8))
        print("PairingStoreRecoveryHost passed injected failures, retries, persistence, races and migration safeguards")
    }
}
