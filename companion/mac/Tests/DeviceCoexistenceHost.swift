// Host tests for physical Violet + local emulator coexistence:
// - Violet tab (always physical phone status including offline; QR only when no physical Violet is saved)
// - Buy Violet visibility (strictly tied to physical phone pairing)
// - Default build/chat routing (emulator by default; never silently sending to physical phone when stopped)
// - Explicit "Send to Violet" targeting (physical phone only)
// - Unified Your Apps (both devices, clear origin, preserved offline caches, no same-name conflation, distinct open routing)
// - The sidebar's labels of the current chat (the chats themselves: UnifiedChatHost)
import Foundation

@main
enum DeviceCoexistenceHost {
    static func main() throws {
        try testBothPairedEmulatorRunningAndStopped()
        try testOfflinePairedPhysicalPhone()
        try testEmulatorOnly()
        testAmbiguousLegacyPhonesNeverRoute()
        testAssistantSelectionTargets()
        try testAssistantSelectionPersistsAndReconnects()
        try testSameNameAppsNoConflationAndDistinctOpenRouting()
        testUnifiedChatRowLabels()
        print("DeviceCoexistenceHost: all tests passed")
    }

    private static let physicalKey = String(repeating: "a", count: 64)
    private static let emulatorKey = String(repeating: "b", count: 64)

    private static func makePhysical(label: String? = nil) -> PairedPhone {
        var p = PairedPhone(key: physicalKey, name: "Violet phone", relay: Store.productionRelay)
        p.label = label
        p.isPrimary = true
        p.discreetOnMac = false
        return p
    }

    private static func makeEmulator() -> PairedPhone {
        var e = PairedPhone(key: emulatorKey, name: "VioletOS emulator", relay: BuyVioletVisibility.emulatorRelay)
        e.isPrimary = false
        e.discreetOnMac = false
        return e
    }

    private static func testAmbiguousLegacyPhonesNeverRoute() {
        let first = makePhysical()
        var other = first
        other.key = String(repeating: "c", count: 64)
        other.isPrimary = false
        let phones = [first, other, makeEmulator()]
        precondition(DeviceCoexistence.physicalPhone(in: phones) == nil)
        precondition(DeviceCoexistence.explicitSendToVioletTarget(phones: phones) == nil)
        precondition(DeviceCoexistence.defaultChatTarget(phones: [first, other], hasEmulatorCapability: false) == nil)
        precondition(DeviceCoexistence.defaultChatTarget(phones: phones, hasEmulatorCapability: true)?.key == emulatorKey)
    }

    private static func testBothPairedEmulatorRunningAndStopped() throws {
        let physical = makePhysical()
        let emulator = makeEmulator()
        let phones = [physical, emulator]

        // (a) Both paired + emulator running:
        precondition(DeviceCoexistence.violetTabState(phones: phones, physicalOnline: true) == .pairedPhysical(physical, online: true))
        precondition(!DeviceCoexistence.violetTabState(phones: phones, physicalOnline: true).showsPairingQR)
        precondition(DeviceCoexistence.shouldShowBuyViolet(phones: phones) == false)
        var evaluatedCapability = false
        precondition(DeviceCoexistence.defaultChatTarget(phones: phones, hasEmulatorCapability: { evaluatedCapability = true; return true }())?.key == emulatorKey)
        precondition(!evaluatedCapability, "defaultChatTarget must short-circuit before evaluating hasEmulatorCapability when an emulator is already paired")
        precondition(DeviceCoexistence.explicitSendToVioletTarget(phones: phones)?.key == physicalKey)

        // (b) Both paired + emulator stopped:
        // Physical phone pairing/status stays intact; emulator cache preserved; stopping emulator NEVER silently routes builds to physical phone.
        precondition(DeviceCoexistence.violetTabState(phones: phones, physicalOnline: true) == .pairedPhysical(physical, online: true))
        precondition(DeviceCoexistence.shouldShowBuyViolet(phones: phones) == false)
        precondition(DeviceCoexistence.defaultChatTarget(phones: phones, hasEmulatorCapability: true)?.key == emulatorKey)

        let emuApp = PhoneApp(name: "sketch", title: "Sketch", bytes: 4096, builtIn: false, runningOnPhone: false)
        let physApp = PhoneApp(name: "journal", title: "Journal", bytes: 8192, builtIn: false, runningOnPhone: false)
        let snap = CoexistingAppsCatalog.reconcile(
            emulator: .init(origin: .emulator, builds: [], inventory: .cachedOffline(deviceID: emulatorKey, apps: [emuApp]), workspace: nil),
            physical: .init(origin: .physical(deviceID: physicalKey, name: physical.displayName), builds: [], inventory: .synced(deviceID: physicalKey, apps: [physApp]), workspace: nil)
        )
        precondition(snap.emulatorOfflineCached == true)
        precondition(snap.physicalOfflineCached == false)
        precondition(snap.items.count == 2)
        let emuItem = snap.items.first { $0.origin.isEmulator }!
        let physItem = snap.items.first { $0.origin.isPhysical }!
        precondition(emuItem.appName == "sketch" && emuItem.isOfflineCached && !emuItem.canOpen)
        precondition(physItem.appName == "journal" && !physItem.isOfflineCached && physItem.canOpen)
        precondition(emuItem.openTarget == .emulator(packageName: "sketch"))
        precondition(physItem.openTarget == .physical(deviceID: physicalKey, packageName: "journal"))
    }

    private static func testOfflinePairedPhysicalPhone() throws {
        let physical = makePhysical(label: "My Violet")
        let emulator = makeEmulator()
        let phones = [physical, emulator]

        // Offline physical phone: Violet tab STILL shows physical phone with offline status (NO QR), Buy Violet stays hidden.
        let tab = DeviceCoexistence.violetTabState(phones: phones, physicalOnline: false)
        precondition(tab == .pairedPhysical(physical, online: false))
        precondition(!tab.showsPairingQR)
        precondition(DeviceCoexistence.shouldShowBuyViolet(phones: phones) == false)

        // Physical phone's last synced catalog is preserved while offline alongside live emulator apps.
        let emuApp = PhoneApp(name: "timer", title: "Timer", bytes: 2048, builtIn: false, runningOnPhone: false)
        let physApp = PhoneApp(name: "notespro", title: "Notes Pro", bytes: 4096, builtIn: false, runningOnPhone: false)
        let snap = CoexistingAppsCatalog.reconcile(
            emulator: .init(origin: .emulator, builds: [], inventory: .synced(deviceID: emulatorKey, apps: [emuApp]), workspace: nil),
            physical: .init(origin: .physical(deviceID: physicalKey, name: physical.displayName), builds: [], inventory: .cachedOffline(deviceID: physicalKey, apps: [physApp]), workspace: nil)
        )
        precondition(snap.physicalOfflineCached == true)
        precondition(snap.emulatorOfflineCached == false)
        precondition(snap.items.count == 2)
        let physItem = snap.items.first { $0.origin.isPhysical }!
        precondition(physItem.origin.displayLabel == "My Violet")
        precondition(physItem.appName == "notespro" && physItem.isOfflineCached && !physItem.canOpen)

        // Even with ONLY an offline physical phone + bundled emulator capability, default build does NOT silently target physical phone.
        precondition(DeviceCoexistence.defaultChatTarget(phones: [physical], hasEmulatorCapability: true) == nil)
        precondition(DeviceCoexistence.explicitSendToVioletTarget(phones: [physical])?.key == physicalKey)
    }

    private static func testEmulatorOnly() throws {
        let emulator = makeEmulator()
        let phones = [emulator]

        // Emulator-only: Violet tab shows pairing QR, Buy Violet visible, default build targets emulator, Send to Violet has no target.
        let tab = DeviceCoexistence.violetTabState(phones: phones, physicalOnline: false)
        precondition(tab == .unpairedShowQR && tab.showsPairingQR)
        precondition(DeviceCoexistence.shouldShowBuyViolet(phones: phones) == true)
        precondition(DeviceCoexistence.defaultChatTarget(phones: phones, hasEmulatorCapability: true)?.key == emulatorKey)
        precondition(DeviceCoexistence.explicitSendToVioletTarget(phones: phones) == nil)
    }

    private static func testAssistantSelectionTargets() {
        let physical = makePhysical()
        let emulator = makeEmulator()
        let pair = [physical, emulator]
        let expected = Set([physicalKey, emulatorKey])

        // The Mac composer and the handset represent the same assistant when one
        // physical phone is paired. A saved offline phone must still receive the
        // preference so reconnect cannot silently restore the previous assistant.
        for phones in [pair, Array(pair.reversed())] {
            for source in [physicalKey, emulatorKey] {
                let targets = DeviceCoexistence.assistantSelectionTargets(sourceKey: source, phones: phones)
                precondition(Set(targets) == expected, "One-phone assistant selection must include Preview and handset")
                precondition(targets.count == expected.count, "Each profile must be updated once")
                precondition(DeviceCoexistence.assistantSelectionTargets(sourceKey: source, phones: phones) == targets,
                             "Reselecting Bro must still target a handset that missed an earlier change")
            }
        }

        precondition(DeviceCoexistence.assistantSelectionTargets(sourceKey: emulatorKey, phones: [emulator]) == [emulatorKey])
        precondition(DeviceCoexistence.assistantSelectionTargets(sourceKey: physicalKey, phones: [physical]) == [physicalKey])
        precondition(DeviceCoexistence.assistantSelectionTargets(sourceKey: "forgotten", phones: pair).isEmpty,
                     "A stale picker must never change a different device")
        precondition(DeviceCoexistence.assistantSelectionTargets(sourceKey: emulatorKey, phones: []).isEmpty)

        var guest = PairedPhone(key: String(repeating: "c", count: 64), name: "Guest Violet", relay: Store.productionRelay)
        guest.isPrimary = false
        guest.discreetOnMac = true
        let sharedHub = [physical, emulator, guest]
        for phones in [sharedHub, Array(sharedHub.reversed())] {
            for source in [physicalKey, emulatorKey, guest.key] {
                precondition(DeviceCoexistence.assistantSelectionTargets(sourceKey: source, phones: phones) == [source],
                             "Multiple paired handsets require explicit device selection, even if one is primary")
            }
        }
    }

    private static func testAssistantSelectionPersistsAndReconnects() throws {
        var handset = makePhysical(label: "My Violet")
        handset.backend = "local"
        handset.voice = "blue"
        handset.agentName = "Violet"
        handset.allowPublishing = false
        var emulator = makeEmulator()
        emulator.backend = "bro"
        var saved = Saved(seed: String(repeating: "d", count: 64), phones: [handset, emulator])

        // Rechoosing the already selected Bro option repairs the handset's old
        // preference. No live connection is required to save an offline profile.
        let selected = saved.selectConversationBackend("bro", sourceKey: emulatorKey)
        precondition(Set(selected) == Set([physicalKey, emulatorKey]))
        precondition(saved.phones.allSatisfy { $0.backend == "bro" })
        var expectedHandset = handset
        expectedHandset.backend = "bro"
        precondition(saved.phones.first { $0.key == physicalKey } == expectedHandset,
                     "Assistant changes must preserve the phone's other permissions and preferences")

        var restored = try JSONDecoder().decode(Saved.self, from: JSONEncoder().encode(saved))
        precondition(restored.phones == saved.phones, "A Mac restart must preserve both assistant preferences")
        let reconnected = restored.paired(PairedPhone(key: physicalKey, name: "Violet phone", relay: "new-relay"))
        precondition(reconnected.backend == "bro", "A fresh connection must retain the saved assistant")
        precondition(reconnected.voice == handset.voice && reconnected.allowPublishing == false)
        precondition(Set(restored.selectConversationBackend("local", sourceKey: physicalKey)) == Set([physicalKey, emulatorKey]))
        precondition(restored.phones.allSatisfy { $0.backend == "local" }, "Switching back to Violet must reach both profiles")
        let beforeStale = restored.phones
        precondition(restored.selectConversationBackend("bro", sourceKey: "forgotten").isEmpty)
        precondition(restored.phones == beforeStale)

        var guest = PairedPhone(key: String(repeating: "e", count: 64), name: "Guest Violet", relay: Store.productionRelay)
        guest.backend = "local"
        guest.discreetOnMac = true
        restored.phones.append(guest)
        precondition(restored.selectConversationBackend("bro", sourceKey: emulatorKey) == [emulatorKey])
        precondition(restored.phones.first { $0.key == physicalKey }?.backend == "local")
        precondition(restored.phones.first { $0.key == guest.key } == guest,
                     "Changing the Mac's assistant must preserve every guest profile")
        let multiRestored = try JSONDecoder().decode(Saved.self, from: JSONEncoder().encode(restored))
        precondition(multiRestored.phones == restored.phones)
    }

    private static func testSameNameAppsNoConflationAndDistinctOpenRouting() throws {
        let physical = makePhysical()
        let emuCounter = PhoneApp(name: "tapcounter", title: "Tap Counter", bytes: 5000, builtIn: false, runningOnPhone: false)
        let physCounter = PhoneApp(name: "tapcounter", title: "Tap Counter", bytes: 5200, builtIn: false, runningOnPhone: false)

        let snap = CoexistingAppsCatalog.reconcile(
            emulator: .init(origin: .emulator, builds: [], inventory: .synced(deviceID: emulatorKey, apps: [emuCounter]), workspace: nil),
            physical: .init(origin: .physical(deviceID: physicalKey, name: physical.displayName), builds: [], inventory: .synced(deviceID: physicalKey, apps: [physCounter]), workspace: nil)
        )
        precondition(snap.items.count == 2, "Same-name apps on Emulator & Physical Violet must not be conflated")
        let emuItem = snap.items.first { $0.origin.isEmulator }!
        let physItem = snap.items.first { $0.origin.isPhysical }!
        precondition(emuItem.id != physItem.id, "Same-name apps must have distinct IDs")
        precondition(emuItem.origin.displayLabel == "Emulator")
        precondition(physItem.origin.displayLabel == "Violet phone")
        precondition(emuItem.openTarget == .emulator(packageName: "tapcounter"))
        precondition(physItem.openTarget == .physical(deviceID: physicalKey, packageName: "tapcounter"))
    }

    private static func testUnifiedChatRowLabels() {
        // Unified sidebar title priority: custom override -> mission -> firstUserText -> firstAnyText -> heard -> "This chat".
        precondition(DeviceCoexistence.unifiedChatRowTitle(
            currentTitleOverride: "Custom Timer",
            missionName: "Mission Name",
            firstUserText: "hello world",
            firstAnyText: "hi",
            heard: "listening"
        ) == "Custom Timer")
        precondition(DeviceCoexistence.unifiedChatRowTitle(
            currentTitleOverride: nil,
            missionName: "Morning Routine",
            firstUserText: "hello world",
            firstAnyText: nil,
            heard: ""
        ) == "Morning Routine")
        precondition(DeviceCoexistence.unifiedChatRowTitle(
            currentTitleOverride: nil,
            missionName: nil,
            firstUserText: "remind me to buy milk tomorrow morning!",
            firstAnyText: "assistant",
            heard: ""
        ) == "Remind me to buy milk tomorrow morning")
        precondition(DeviceCoexistence.unifiedChatRowTitle(
            currentTitleOverride: nil,
            missionName: nil,
            firstUserText: nil,
            firstAnyText: nil,
            heard: "check my calendar"
        ) == "Check my calendar")
        precondition(DeviceCoexistence.unifiedChatRowTitle(
            currentTitleOverride: nil,
            missionName: nil,
            firstUserText: nil,
            firstAnyText: nil,
            heard: ""
        ) == "This chat")

        // Unified sidebar subtitle states.
        precondition(DeviceCoexistence.unifiedChatRowSubtitle(heard: "hey violet", isReplying: true, hasMission: true) == "Listening…")
        precondition(DeviceCoexistence.unifiedChatRowSubtitle(heard: "", isReplying: true, hasMission: true) == "Live · replying")
        precondition(DeviceCoexistence.unifiedChatRowSubtitle(heard: "", isReplying: false, hasMission: true) == "Mission · now")
        precondition(DeviceCoexistence.unifiedChatRowSubtitle(heard: "", isReplying: false, hasMission: false) == "Now")
    }
}
