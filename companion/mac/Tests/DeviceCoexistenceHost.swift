// Host tests for physical Violet + local emulator coexistence:
// - Violet tab (always physical phone status including offline; QR only when no physical Violet is saved)
// - Buy Violet visibility (strictly tied to physical phone pairing)
// - Default build/chat routing (emulator by default; never silently sending to physical phone when stopped)
// - Explicit "Send to Violet" targeting (physical phone only)
// - Unified Your Apps (both devices, clear origin, preserved offline caches, no same-name conflation, distinct open routing)
// - Unified Chats (single shared <support>/chats.json across Mac, emulator, and physical Violet; unified sidebar labels)
import Foundation

@main
enum DeviceCoexistenceHost {
    static func main() throws {
        try testBothPairedEmulatorRunningAndStopped()
        try testOfflinePairedPhysicalPhone()
        try testEmulatorOnly()
        testAmbiguousLegacyPhonesNeverRoute()
        testAssistantSelectionTargets()
        testConversationContextIsolation()
        try testAssistantSelectionPersistsAndReconnects()
        try testSameNameAppsNoConflationAndDistinctOpenRouting()
        try testUnifiedChatStoreAndCrossDeviceLiveTurns()
        try testUnifiedChatRowLabelsAndRenameDelete()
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

    private static func testConversationContextIsolation() {
        let mixed = [
            SavedLine(user: true, text: "Legacy unattributed private message"),
            SavedLine(user: true, text: "Phone private message", sourceKey: physicalKey),
            SavedLine(user: true, text: "Mac private message", sourceKey: "mac"),
            SavedLine(user: true, text: "My favorite color is lavender", sourceKey: emulatorKey),
            SavedLine(user: false, text: "Guest private reply", sourceKey: "guest"),
            SavedLine(user: false, text: "I will remember lavender", sourceKey: emulatorKey),
            SavedLine(user: true, text: "  \n  ", sourceKey: emulatorKey),
        ]
        let context = DeviceCoexistence.conversationContext(sourceKey: emulatorKey, lines: mixed)
        precondition(context.map(\.text) == ["My favorite color is lavender", "I will remember lavender"],
                     "Same-chat model switching must preserve relevant history in chronological order")
        precondition(context.map(\.user) == [true, false])
        precondition(DeviceCoexistence.conversationContext(sourceKey: physicalKey, lines: mixed).map(\.text)
                     == ["Phone private message"], "Another phone's messages must remain separate")
        precondition(DeviceCoexistence.conversationContext(sourceKey: emulatorKey, lines: []).isEmpty,
                     "A new chat must start with no previous conversation")
        precondition(DeviceCoexistence.conversationContext(sourceKey: "missing", lines: mixed).isEmpty)

        let many = (0..<120).map { SavedLine(user: $0 % 2 == 0, text: "Turn \($0)", sourceKey: emulatorKey) }
        let bounded = DeviceCoexistence.conversationContext(sourceKey: emulatorKey, lines: many)
        precondition(bounded == Array(many.suffix(80)), "Keep the newest context within the message limit")
        let long = [SavedLine(user: true, text: String(repeating: "é", count: 40_000), sourceKey: emulatorKey),
                    SavedLine(user: false, text: "Latest reply", sourceKey: emulatorKey)]
        let capped = DeviceCoexistence.conversationContext(sourceKey: emulatorKey, lines: long)
        precondition(capped.map { $0.text.count }.reduce(0, +) <= 32_000)
        precondition(capped.last?.text == "Latest reply", "Length bounds must keep the newest reply intact")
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

    private static func testUnifiedChatStoreAndCrossDeviceLiveTurns() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("violet-unified-coexist-\(UUID().uuidString)")
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        // Unified ChatStore folder lives directly in `<support>/chats.json`, never split per phone.
        let storeFolder = DeviceCoexistence.unifiedChatStoreFolder(support: tmp)
        precondition(storeFolder.standardizedFileURL == tmp.standardizedFileURL)

        let phones = [makePhysical(), makeEmulator()]
        // Device-level coexistence remains intact: default target stays emulator-first while
        // explicit Send to Violet targets the paired physical phone only.
        precondition(DeviceCoexistence.defaultChatTarget(phones: phones, hasEmulatorCapability: true)?.key == emulatorKey)
        precondition(DeviceCoexistence.explicitSendToVioletTarget(phones: phones)?.key == physicalKey)

        let store = ChatStore(folder: storeFolder)
        let t0 = Date(timeIntervalSince1970: 1_750_000_100)
        let t1 = t0.addingTimeInterval(2)
        let t2 = t0.addingTimeInterval(4)
        let t3 = t0.addingTimeInterval(6)

        // Turns originating from emulator, physical Violet, and Mac all merge into the SAME active unified thread.
        store.syncSource(key: "emulator", lines: [
            UnifiedChatSourceLine(id: "e1", user: true, text: "Build a tap counter", at: t0, sourceKey: "emulator"),
            UnifiedChatSourceLine(id: "e2", user: false, text: "Prototyping Tap Counter in emulator", at: t1, sourceKey: "emulator"),
        ])
        store.syncSource(key: "physical:\(physicalKey)", lines: [
            UnifiedChatSourceLine(id: "p1", user: true, text: "Nice, can we send it to my Violet?", at: t2, sourceKey: "physical:\(physicalKey)"),
        ])
        store.syncSource(key: "mac", lines: [
            UnifiedChatSourceLine(id: "m1", user: false, text: "Verified in preview; ready to promote to Violet phone.", at: t3, sourceKey: "mac"),
        ])

        precondition(store.live?.lines.count == 4)
        precondition(store.live?.lines.map(\.text) == [
            "Build a tap counter",
            "Prototyping Tap Counter in emulator",
            "Nice, can we send it to my Violet?",
            "Verified in preview; ready to promote to Violet phone.",
        ])
        precondition(store.live?.lines.compactMap(\.sourceKey) == [
            "emulator",
            "emulator",
            "physical:\(physicalKey)",
            "mac",
        ])

        let unifiedFile = tmp.appendingPathComponent("chats.json")
        precondition(fm.fileExists(atPath: unifiedFile.path))
        precondition(!fm.fileExists(atPath: tmp.appendingPathComponent("phones/\(emulatorKey)/chats.json").path))
        precondition(!fm.fileExists(atPath: tmp.appendingPathComponent("phones/\(physicalKey)/chats.json").path))

        // Relaunching reloads the unified active conversation intact with zero duplicates.
        let reloaded = ChatStore(folder: storeFolder)
        precondition(reloaded.live?.lines.count == 4)
        precondition(reloaded.live?.title == "Build a tap counter")

        // New chat archives the entire multi-device conversation into one unified saved entry and resets active state.
        reloaded.newChatFromLive()
        precondition(reloaded.live == nil)
        precondition(reloaded.chats.count == 1)
        precondition(reloaded.chats[0].lines.count == 4)

        let afterReset = ChatStore(folder: storeFolder)
        precondition(afterReset.live == nil)
        precondition(afterReset.chats.count == 1)
    }

    private static func testUnifiedChatRowLabelsAndRenameDelete() throws {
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

        // Both active and saved unified chats support rename & delete cleanly across reloads.
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("violet-unified-rename-del-\(UUID().uuidString)")
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        let store = ChatStore(folder: tmp)
        let t0 = Date(timeIntervalSince1970: 1_750_000_200)
        store.syncSource(key: "mac", lines: [
            UnifiedChatSourceLine(id: "m1", user: true, text: "First unified thread", at: t0, sourceKey: "mac"),
        ])
        store.renameCurrent(to: "Pinned Notes")
        store.newChatFromLive()
        precondition(store.chats.count == 1 && store.chats[0].title == "Pinned Notes")

        let savedID = store.chats[0].id
        store.rename(savedID, to: "Archived Notes")
        precondition(ChatStore(folder: tmp).chats[0].title == "Archived Notes")

        // Delete active current chat removes it cleanly without archiving it into `chats`.
        let t1 = Date().addingTimeInterval(1)
        store.syncSource(key: "physical:\(physicalKey)", lines: [
            UnifiedChatSourceLine(id: "p2", user: true, text: "Throwaway voice test", at: t1, sourceKey: "physical:\(physicalKey)"),
        ])
        precondition(store.live != nil)
        store.deleteCurrent()
        precondition(store.live == nil)
        precondition(store.chats.count == 1)

        // Delete saved chat removes it persistently.
        store.delete(savedID)
        let reloaded = ChatStore(folder: tmp)
        precondition(reloaded.chats.isEmpty && reloaded.live == nil)
    }
}
