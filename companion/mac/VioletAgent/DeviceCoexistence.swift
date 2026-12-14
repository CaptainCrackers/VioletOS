// Pure coexistence rules for using a physical Violet phone alongside the local VioletOS emulator:
// - Violet tab always represents the physical Violet (offline status if paired, QR only if no physical Violet is saved).
// - Buy Violet visibility depends strictly on whether a physical Violet is paired.
// - Default build & test target is the emulator; work stays local unless the user explicitly chooses "Send to Violet".
// - Your Apps shows both devices' apps with clear origin, preserved offline caches, no same-name conflation,
//   and per-device open/send routing.
// - Chats is ONE unified chronological history across the Mac app, bundled emulator, and paired physical
//   Violet phone(s), stored at `<support>/chats.json`.
// Foundation only so Tests/DeviceCoexistenceHost.swift checks all of it directly.
import Foundation

/// Where an app, build, or saved chat lives.
enum DeviceOrigin: Hashable, Codable {
    case emulator
    case physical(deviceID: String, name: String)

    var storageKey: String {
        switch self {
        case .emulator: return "emulator"
        case .physical(let deviceID, _): return "physical:\(deviceID)"
        }
    }

    var displayLabel: String {
        switch self {
        case .emulator: return "Emulator"
        case .physical(_, let name): return name
        }
    }

    var isEmulator: Bool {
        if case .emulator = self { return true }
        return false
    }

    var isPhysical: Bool { !isEmulator }

    var deviceID: String? {
        switch self {
        case .emulator: return nil
        case .physical(let id, _): return id
        }
    }
}

/// Action routing for opening an app from the unified Your Apps catalog.
enum AppOpenTarget: Equatable {
    case emulator(packageName: String)
    case physical(deviceID: String, packageName: String)
}

/// Violet tab state: strictly tied to physical Violet pairing, never replaced by the emulator.
enum VioletTabState: Equatable {
    case unpairedShowQR
    case pairedPhysical(PairedPhone, online: Bool)

    var showsPairingQR: Bool {
        if case .unpairedShowQR = self { return true }
        return false
    }
}

/// Coexistence policy helpers shared by HostModel, Sidebar, Your Apps, and Chats.
enum DeviceCoexistence {
    /// The unified assistant picker controls Preview and the sole paired handset.
    /// Count saved identities, including offline phones, so connection churn never
    /// redirects a selection to a different person's phone. With several handsets
    /// there is no implicit shared assistant scope, so only the source is changed.
    static func assistantSelectionTargets(sourceKey: String, phones: [PairedPhone]) -> [String] {
        guard phones.contains(where: { $0.key == sourceKey }) else { return [] }
        let physical = phones.filter { !$0.isEmulator }
        guard physical.count == 1 else { return [sourceKey] }
        var targets = [sourceKey]
        for phone in phones where phone.isEmulator || phone.key == physical[0].key {
            if !targets.contains(phone.key) { targets.append(phone.key) }
        }
        return targets
    }

    /// Only this device's active chat is supplied to its assistant. Legacy lines
    /// without a source cannot safely be attributed to a device.
    static func conversationContext(sourceKey: String, lines: [SavedLine]) -> [SavedLine] {
        var remaining = 32_000
        var result: [SavedLine] = []
        for line in lines.reversed() where line.sourceKey == sourceKey {
            guard result.count < 80, remaining > 0 else { break }
            guard !line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let text = String(line.text.suffix(remaining))
            result.append(SavedLine(user: line.user, text: text, at: line.at,
                                    sourceKey: line.sourceKey, lineID: line.lineID, saidAt: line.saidAt))
            remaining -= text.count
        }
        return result.reversed()
    }

    /// Exactly one handset owns this instance. Legacy ambiguity cannot route traffic.
    static func physicalPhone(in phones: [PairedPhone]) -> PairedPhone? {
        let physical = phones.filter { !$0.isEmulator }
        return physical.count == 1 ? physical[0] : nil
    }

    /// The paired local VioletOS emulator, if any.
    static func emulatorPhone(in phones: [PairedPhone]) -> PairedPhone? {
        phones.first { $0.isEmulator }
    }

    /// Violet tab always shows the physical Violet (including offline status when paired),
    /// and shows a pairing QR only when no physical Violet is saved.
    static func violetTabState(phones: [PairedPhone], physicalOnline: Bool) -> VioletTabState {
        if let physical = physicalPhone(in: phones) {
            return .pairedPhysical(physical, online: physicalOnline)
        }
        return .unpairedShowQR
    }

    /// Buy Violet visibility is tied strictly to physical phone pairing.
    static func shouldShowBuyViolet(phones: [PairedPhone]) -> Bool {
        BuyVioletVisibility.shouldShow(phones: phones)
    }

    /// Default chat/build/test target:
    /// - Always prefers the local emulator when an emulator is paired (even if currently stopped,
    ///   so stopping the emulator NEVER silently routes builds to the physical phone).
    /// - When no emulator is paired yet but the app has emulator capability, returns nil so chat
    ///   boots & provisions the emulator instead of silently targeting a paired physical phone.
    /// - Falls back to the physical phone only when no emulator capability exists at all.
    static func defaultChatTarget(phones: [PairedPhone], hasEmulatorCapability: @autoclosure () -> Bool) -> PairedPhone? {
        if let emu = emulatorPhone(in: phones) {
            return emu
        }
        if hasEmulatorCapability() {
            return nil
        }
        return physicalPhone(in: phones)
    }

    /// Explicit "Send to Violet" target: always the paired physical Violet, never the emulator.
    static func explicitSendToVioletTarget(phones: [PairedPhone]) -> PairedPhone? {
        physicalPhone(in: phones)
    }

    /// Folder holding the unified single `chats.json` shared across Mac, emulator, and paired physical phones.
    static func unifiedChatStoreFolder(support: URL) -> URL {
        support
    }

    /// Sidebar title for the unified current chat row.
    static func unifiedChatRowTitle(
        currentTitleOverride: String?,
        missionName: String?,
        firstUserText: String?,
        firstAnyText: String?,
        heard: String
    ) -> String {
        if let override = currentTitleOverride?.trimmingCharacters(in: .whitespacesAndNewlines), !override.isEmpty {
            return override
        }
        if let mission = missionName?.trimmingCharacters(in: .whitespacesAndNewlines), !mission.isEmpty {
            return mission
        }
        for raw in [firstUserText, firstAnyText, heard] {
            guard let raw else { continue }
            let words = raw.split(separator: " ").prefix(7).joined(separator: " ")
            let trimmed = words.trimmingCharacters(in: .punctuationCharacters.union(.whitespacesAndNewlines))
            if !trimmed.isEmpty {
                return trimmed.prefix(1).uppercased() + trimmed.dropFirst()
            }
        }
        return "This chat"
    }

    /// Sidebar subtitle for the unified current chat row.
    static func unifiedChatRowSubtitle(heard: String, isReplying: Bool, hasMission: Bool) -> String {
        if !heard.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Listening…" }
        if isReplying { return "Live · replying" }
        return hasMission ? "Mission · now" : "Now"
    }
}

extension Saved {
    /// Persist the complete assistant selection, even when the source already
    /// uses it or a target has no running tenant. Reconnection loads this profile.
    @discardableResult
    mutating func selectConversationBackend(_ backend: String, sourceKey: String) -> [String] {
        let targets = DeviceCoexistence.assistantSelectionTargets(sourceKey: sourceKey, phones: phones)
        let keys = Set(targets)
        for i in phones.indices where keys.contains(phones[i].key) {
            phones[i].backend = backend
        }
        return targets
    }
}

/// Unified Your Apps catalog reconciling both emulator and physical Violet inventories
/// without conflating same-name apps and while preserving each device's offline cache.
enum CoexistingAppsCatalog {
    struct DeviceSource {
        let origin: DeviceOrigin
        let builds: [YourAppsCatalog.BuildInput]
        let inventory: PhoneAppInventory
        let workspace: URL?
    }

    struct Item: Identifiable, Equatable {
        /// Scoped globally by device origin so same-name apps on Emulator & Physical Violet stay distinct.
        let id: String
        let rawEntryID: String
        let origin: DeviceOrigin
        let entry: YourAppsCatalog.Entry
        let isOfflineCached: Bool
        let canOpen: Bool

        var appName: String? { entry.appName }

        var openTarget: AppOpenTarget? {
            guard let pkg = appName, !pkg.isEmpty else { return nil }
            switch origin {
            case .emulator:
                return .emulator(packageName: pkg)
            case .physical(let deviceID, _):
                return .physical(deviceID: deviceID, packageName: pkg)
            }
        }
    }

    struct Snapshot: Equatable {
        let items: [Item]
        let emptyState: YourAppsCatalog.EmptyState
        let emulatorOfflineCached: Bool
        let physicalOfflineCached: Bool
    }

    static func scopedID(origin: DeviceOrigin, entryID: String) -> String {
        "\(origin.storageKey)::\(entryID)"
    }

    static func reconcile(emulator: DeviceSource?, physical: DeviceSource?) -> Snapshot {
        var combined: [Item] = []
        var emulatorSnap: YourAppsCatalog.Snapshot?
        var physicalSnap: YourAppsCatalog.Snapshot?

        if let emulator {
            let snap = YourAppsCatalog.reconcile(
                builds: emulator.builds,
                inventory: emulator.inventory,
                workspace: emulator.workspace
            )
            emulatorSnap = snap
            for entry in snap.entries {
                combined.append(Item(
                    id: scopedID(origin: emulator.origin, entryID: entry.id),
                    rawEntryID: entry.id,
                    origin: emulator.origin,
                    entry: entry,
                    isOfflineCached: snap.isOfflineCached,
                    canOpen: snap.canOpenOnPhone
                ))
            }
        }

        if let physical {
            let snap = YourAppsCatalog.reconcile(
                builds: physical.builds,
                inventory: physical.inventory,
                workspace: physical.workspace
            )
            physicalSnap = snap
            for entry in snap.entries {
                combined.append(Item(
                    id: scopedID(origin: physical.origin, entryID: entry.id),
                    rawEntryID: entry.id,
                    origin: physical.origin,
                    entry: entry,
                    isOfflineCached: snap.isOfflineCached,
                    canOpen: snap.canOpenOnPhone
                ))
            }
        }

        let emptyState: YourAppsCatalog.EmptyState
        if !combined.isEmpty {
            emptyState = .none
        } else if emulatorSnap?.emptyState == .syncing || physicalSnap?.emptyState == .syncing {
            emptyState = .syncing
        } else if emulatorSnap?.emptyState == .unavailable || physicalSnap?.emptyState == .unavailable {
            emptyState = .unavailable
        } else {
            emptyState = .nothingYet
        }

        return Snapshot(
            items: combined,
            emptyState: emptyState,
            emulatorOfflineCached: emulatorSnap?.isOfflineCached ?? false,
            physicalOfflineCached: physicalSnap?.isOfflineCached ?? false
        )
    }
}
