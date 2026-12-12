import Foundation

@main
enum MultiPhoneStoreHost {
    static func main() throws {
        if CommandLine.arguments.contains("--test-pairing-save-failure") {
            guard let initial = Store.initial,
                  let support = AgentIsolation.requestedSupportDirectory else { fatalError("isolated store missing") }
            precondition(Store.save(initial))
            let fm = FileManager.default
            try fm.removeItem(at: support)
            try Data("block writes".utf8).write(to: support)
            precondition(!Store.save(initial), "A failed pairing write must be reported to the caller")
            return
        }
        let alice = String(repeating: "a", count: 64)
        let bob = String(repeating: "b", count: 64)
        var fresh = Saved(seed: alice, phones: [])
        let first = fresh.paired(PairedPhone(key: alice, name: "Moto", relay: "local"))
        precondition(first.isPrimary == true && !first.discreet)
        let second = fresh.paired(PairedPhone(key: bob, name: "QEMU", relay: "local"))
        precondition(second.isPrimary == false && second.discreet)
        fresh.phones[0].isPrimary = false
        fresh.phones[0].discreetOnMac = true
        let repairedFirst = fresh.paired(PairedPhone(key: alice, name: "Moto", relay: "new"))
        precondition(repairedFirst.isPrimary == false && repairedFirst.discreet)
        let legacy: [String: Any] = ["seed": alice, "phones": [["key": alice, "name": "Moto", "relay": "old"]],
                                     "name": "Iris", "voice": "blue", "backend": "bro"]
        var saved = try JSONDecoder().decode(Saved.self, from: JSONSerialization.data(withJSONObject: legacy))
        saved.migrateSinglePhone()
        precondition(saved.phones[0].isPrimary == true && !saved.phones[0].discreet)
        precondition(saved.phones[0].agentName == "Iris" && saved.phones[0].voice == "blue")
        let other = saved.paired(PairedPhone(key: bob, name: "QEMU", relay: "local"))
        precondition(other.discreet && other.agentName == nil)
        saved.phones[1].label = "Jordan"
        saved.phones[1].allowPublishing = false
        let repaired = saved.paired(PairedPhone(key: bob, name: "Phone B", relay: "new"))
        precondition(saved.phones.count == 2 && repaired.displayName == "Jordan" && repaired.allowPublishing == false)
        saved.makePrimary(bob)
        precondition(!saved.phones[1].discreet && saved.phones[0].discreet)
        saved.forget(bob)
        saved.migrateSinglePhone()
        precondition(saved.phones.count == 1 && saved.phones[0].discreet && saved.legacyWorkspaceOwner == alice)
        let restored = try JSONDecoder().decode(Saved.self, from: JSONEncoder().encode(saved))
        precondition(restored.phones == saved.phones)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let original = Data("Alice's conversation".utf8)
        try original.write(to: root.appendingPathComponent("agent.log"))
        let icons = root.appendingPathComponent("app-icons")
        try fm.createDirectory(at: icons, withIntermediateDirectories: true)
        try original.write(to: icons.appendingPathComponent("portrait.jpg"))
        let dirB = try PhoneFiles.prepare(key: bob, support: root, legacyOwner: alice)
        precondition(!fm.fileExists(atPath: dirB.appendingPathComponent("agent.log").path))
        let dirA = try PhoneFiles.prepare(key: alice, support: root, legacyOwner: alice)
        _ = try PhoneFiles.prepare(key: alice, support: root, legacyOwner: alice)
        let moved = try Data(contentsOf: dirA.appendingPathComponent("agent.log"))
        precondition(moved == original)
        precondition(!fm.fileExists(atPath: root.appendingPathComponent("agent.log").path))
        let iconsA = dirA.appendingPathComponent("app-icons"), iconsB = dirB.appendingPathComponent("app-icons")
        let app = PhoneApp(name: "portrait", title: "Portrait", bytes: nil, builtIn: false, runningOnPhone: false)
        precondition(PhoneAppCatalog.customIconURL(for: app.name, in: iconsA) != nil)
        precondition(PhoneAppCatalog.customIconURL(for: app.name, in: iconsB) == nil)
        precondition(PhoneAppCatalog.sections(for: [app], iconDirectory: iconsA).first?.category == .people)
        precondition(PhoneAppCatalog.sections(for: [app], iconDirectory: iconsB).first?.category == .personal)
        try fm.createDirectory(at: iconsB, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: iconsB.appendingPathComponent("portrait.jpg"),
                                  withDestinationURL: iconsA.appendingPathComponent("portrait.jpg"))
        precondition(PhoneAppCatalog.customIconURL(for: app.name, in: iconsB) == nil)
        // Legacy Moto model names in existing pairings migrate in place without re-pairing.
        let charlie = String(repeating: "c", count: 64)
        let dave = String(repeating: "d", count: 64)
        let legacyModels: [String: Any] = [
            "seed": alice,
            "phones": [
                ["key": alice, "name": "Moto G Pure", "relay": "https://relay.chariots.sh"],
                ["key": bob, "name": "Moto G Play (2024)", "relay": "https://relay.chariots.sh", "label": "Jordan"],
                ["key": charlie, "name": "Motorola XT2413-2", "relay": "https://relay.chariots.sh"],
                ["key": dave, "name": "VioletOS emulator", "relay": "http://127.0.0.1:8787"],
            ],
        ]
        var migrated = try JSONDecoder().decode(Saved.self, from: JSONSerialization.data(withJSONObject: legacyModels))
        precondition(migrated.migrateLegacyNames() == true)
        precondition(migrated.migrateLegacyNames() == false)
        precondition(migrated.phones[0].name == "Violet phone" && migrated.phones[0].displayName == "Violet phone")
        precondition(migrated.phones[1].name == "Violet phone" && migrated.phones[1].displayName == "Jordan")
        precondition(migrated.phones[2].name == "Violet phone" && migrated.phones[2].displayName == "Violet phone")
        precondition(migrated.phones[3].name == "VioletOS emulator" && migrated.phones[3].displayName == "VioletOS emulator")
        // Normalized names also hold on incoming legacy handshakes / pairings.
        precondition(PairedPhone.normalizedName("Moto") == "Violet phone")
        precondition(PairedPhone.normalizedName("Moto G Pure (XT2163DL)") == "Violet phone")
        precondition(PairedPhone.normalizedName("Moto G Play 2024") == "Violet phone")
        precondition(PairedPhone.normalizedName("Violet phone") == "Violet phone")
        let updatedExisting = migrated.paired(PairedPhone(key: alice, name: "Moto G Pure", relay: "https://relay.chariots.sh"))
        precondition(updatedExisting.name == "Violet phone" && updatedExisting.displayName == "Violet phone")
        // A legacy primary cannot silently pick another person's handset.
        var legacyMany = Saved(seed: alice, phones: [
            PairedPhone(key: alice, name: "Alice", relay: "https://relay.chariots.sh", isPrimary: true),
            PairedPhone(key: bob, name: "Bob", relay: "https://relay.chariots.sh"),
            PairedPhone(key: charlie, name: "VioletOS emulator", relay: "http://agent-relay.violet")])
        precondition(legacyMany.migratePhysicalPhoneBinding())
        precondition(!legacyMany.migratePhysicalPhoneBinding())
        precondition(legacyMany.requiresPhysicalPhoneSelection)
        precondition(legacyMany.phones.map(\.key) == [charlie])
        precondition(Set(legacyMany.physicalPhoneCandidates.map(\.key)) == [alice, bob])
        let pendingMigration = try JSONDecoder().decode(Saved.self, from: JSONEncoder().encode(legacyMany))
        precondition(pendingMigration.requiresPhysicalPhoneSelection)
        let newPhone = PairedPhone(key: dave, name: "New phone", relay: "https://relay.chariots.sh")
        precondition(legacyMany.acceptPairing(newPhone, replacing: nil) == nil)
        precondition(legacyMany.choosePhysicalPhone(bob)?.key == bob)
        precondition(!legacyMany.requiresPhysicalPhoneSelection)
        precondition(legacyMany.phones.map(\.key) == [charlie, bob])
        precondition(legacyMany.inactivePhysicalPhones?.map(\.key) == [alice])
        // Canceling a replacement makes no change to the stored binding.
        let beforeReplace = try JSONEncoder().encode(legacyMany)
        precondition(!legacyMany.canAcceptPhysicalPairing(newPhone, replacing: nil))
        precondition(legacyMany.phones.map(\.key) == [charlie, bob])
        precondition(legacyMany.canAcceptPhysicalPairing(newPhone, replacing: bob))
        precondition(legacyMany.acceptPairing(newPhone, replacing: bob)?.key == dave)
        precondition(legacyMany.phones.map(\.key) == [charlie, dave])
        precondition(legacyMany.inactivePhysicalPhones?.map(\.key) == [alice, bob])
        precondition(!beforeReplace.isEmpty)
        // Forgetting a handset never selects an archived phone as a fallback.
        legacyMany.forget(dave)
        precondition(legacyMany.phones.map(\.key) == [charlie])
        precondition(legacyMany.requiresPhysicalPhoneSelection)
        precondition(legacyMany.acceptPairing(newPhone, replacing: Saved.legacyReplacementAuthorization)?.key == dave)
        let solo = Saved(seed: alice, phones: [PairedPhone(key: alice, name: "Violet", relay: "remote")])
        var one = solo
        precondition(!one.migratePhysicalPhoneBinding() && one.phones == solo.phones)
        // Exercise the actual persistence boundary in a process whose identity is isolated.
        let blockedSupport = root.appendingPathComponent("blocked-pairing-store")
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = ["--support-dir", blockedSupport.path, "--test-pairing-save-failure"]
        try child.run()
        child.waitUntilExit()
        precondition(child.terminationStatus == 0)
        print("Multi-phone store, preferences and private profile migration passed")
    }
}
