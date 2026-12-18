// Chats and builders: SwiftUI/AgentState adapters over UnifiedChatStore.swift.
// All Mac, emulator, and physical Violet turns live in one unified chat store at <support>/chats.json.
import Foundation
import SwiftUI

/// What the main area shows.
enum AgentPlace: Hashable {
    case current
    case missions
    case apps
    case settings
    case buyViolet
    case chat(UUID)
    case builder(String)
}

extension ChatStore {
    /// Unified store shared by all devices under the host's Application Support folder.
    static func of(_ model: AgentModel) -> ChatStore {
        forSupport(model.host.support)
    }

    /// Puts what was said in the current unified chat away under its title, and starts an empty one.
    func newChat(from items: [ConversationItem]) {
        let itemLines: [SavedLine] = items.compactMap { item in
            if case .message(let user, let text, _, _) = item.kind {
                return SavedLine(
                    user: user,
                    text: text,
                    at: item.at == .distantPast ? nil : item.at,
                    sourceKey: nil,
                    lineID: item.id,
                    saidAt: item.saidAt
                )
            }
            return nil
        }
        newChat(
            fromLines: itemLines,
            startedAt: items.first?.at,
            missionTitle: mission.flatMap(Mission.named)?.name
        )
    }

    /// What the current chat is called: its first words.
    static func title(of items: [ConversationItem]) -> String? {
        for item in items {
            if case .message(let user, let text, _, _) = item.kind, user { return title(text) }
        }
        return nil
    }
}

extension ChatRecord {
    /// An old chat as the conversation view draws it.
    var state: ConversationState {
        var s = ConversationState()
        s.readOnly = true
        s.putAway = true
        s.mission = mission.flatMap(Mission.named)
        s.canCompose = false
        s.online = true
        s.items = lines.enumerated().map { i, line in
            ConversationItem(id: MissionPage.savedID(line.lineID) ?? "\(id)-\(i)", at: started.addingTimeInterval(Double(i)),
                             kind: .message(user: line.user, text: line.text, linkURL: nil, linkLabel: nil))
        }
        return s
    }
}

/// A builder in the sidebar: a build or task, its title and where it is.
struct BuilderSummary: Identifiable, Equatable {
    let id: String
    var build: BuildCardState
    /// True when this entry is backed by the paired phone's last cached inventory while the phone is offline.
    var isOfflineCached: Bool = false
    /// Which device this app/build belongs to (Emulator vs Physical Violet).
    var origin: DeviceOrigin = .emulator
    /// Whether this entry can currently be opened on its owning device.
    var canOpen: Bool = true
    /// Original un-scoped build/entry ID (for stop/retry on the owning device).
    var rawID: String? = nil
    /// how many times this app was tried since it last built, when this is a build that failed or was stopped
    var tries = 1
    /// the builds it stands for (itself and the earlier tries): dismissing it dismisses them
    var stands: [String] = []
    var sourceWorkspace: URL? = nil

    /// The sidebar displays a compact copy. Details and retry keep the original request.
    var sidebarSummary: BuilderSummary {
        var summary = self
        summary.build.title = build.name
        return summary
    }

    var stage: String {
        switch build.status {
        case .queued: return "Waiting"
        case .running: return build.activity
        // (one that waits: the views that know the hand-off decision say it in its words, BuildHandOffContext.stage)
        case .done: return build.installed ? "Installed" : build.waitsToInstall ? BuildHandOff.waiting(nil) : "Built"
        case .failed: return "Needs you"
        case .stopped: return "Stopped"
        }
    }

    /// one plain line for the sidebar
    var line: String {
        switch build.status {
        case .queued: return "Waiting to start"
        case .running: return "Making it now"
        case .done: return build.installed ? "Installed" : "Built"
        case .failed: return "Stopped on an error"
        case .stopped: return "Stopped"
        }
    }

    static func from(_ items: [ConversationItem]) -> [BuilderSummary] {
        items.compactMap { item in
            if case .build(let b) = item.kind, b.isApp { return BuilderSummary(id: item.id, build: b) }
            return nil
        }
        .sorted { ($0.build.status == .running ? 0 : 1) < ($1.build.status == .running ? 0 : 1) }
    }

    /// Reconcile chat/session build cards with the selected paired phone's installed app inventory.
    static func reconciled(
        from items: [ConversationItem],
        inventory: PhoneAppInventory,
        workspace: URL? = nil
    ) -> (builders: [BuilderSummary], snapshot: YourAppsCatalog.Snapshot) {
        var byID: [String: BuildCardState] = [:]
        var inputs: [YourAppsCatalog.BuildInput] = []
        for item in items {
            // something else the agent did on the phone has its card in the chat; only apps stand here
            guard case .build(let card) = item.kind, card.isApp else { continue }
            byID[item.id] = card
            let status: YourAppsCatalog.BuildStatus
            switch card.status {
            case .queued: status = .queued
            case .running: status = .running
            case .done: status = .done
            case .failed: status = .failed
            case .stopped: status = .stopped
            }
            inputs.append(YourAppsCatalog.BuildInput(
                id: item.id,
                title: card.title,
                appName: card.appName,
                status: status,
                installed: card.installed,
                deviceID: card.deviceID,
                app: card.app,
                earlier: card.earlier
            ))
        }

        let snapshot = YourAppsCatalog.reconcile(builds: inputs, inventory: inventory, workspace: workspace)
        let standing = Dictionary(YourAppsCatalog.needsYou(inputs).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let builders: [BuilderSummary] = snapshot.entries.compactMap { entry in
            switch entry {
            case .build(let id, let matchedApp):
                guard var card = byID[id] else { return nil }
                if let matchedApp {
                    card.appName = matchedApp.name
                    // (a new version that still waits to be installed is not the copy that is on the device)
                    if card.status == .done, !card.waitsToInstall { card.installed = true }
                    if card.file == nil {
                        card.file = YourAppsCatalog.localShareFile(for: matchedApp.name, in: workspace)
                    }
                }
                return BuilderSummary(id: id, build: card, isOfflineCached: snapshot.isOfflineCached && matchedApp != nil,
                                      tries: standing[id]?.tries ?? 1, stands: standing[id]?.ids ?? [id], sourceWorkspace: workspace)
            case .installed(let app, let file):
                let card = BuildCardState(
                    title: PhoneAppCatalog.displayLabel(for: app),
                    status: .done,
                    position: 4,
                    detail: "",
                    steps: [],
                    seconds: nil,
                    started: nil,
                    canStop: false,
                    retryLabel: nil,
                    code: nil,
                    installed: true,
                    appName: app.name,
                    file: file,
                    deviceID: inventory.deviceID
                )
                return BuilderSummary(id: entry.id, build: card, isOfflineCached: snapshot.isOfflineCached, sourceWorkspace: workspace)
            }
        }
        return (builders, snapshot)
    }

    /// Coexisting Your Apps catalog: combines emulator and physical Violet inventories with clear origin,
    /// distinct IDs (never conflating same-name apps), and preserved offline caches for each device.
    static func reconciledCoexisting(
        emulatorItems: [ConversationItem],
        emulatorInventory: PhoneAppInventory,
        emulatorWorkspace: URL?,
        physicalPhone: PairedPhone?,
        physicalItems: [ConversationItem],
        physicalInventory: PhoneAppInventory,
        physicalWorkspace: URL?
    ) -> (builders: [BuilderSummary], snapshot: CoexistingAppsCatalog.Snapshot) {
        func buildInputs(from items: [ConversationItem]) -> (inputs: [YourAppsCatalog.BuildInput], cardsByID: [String: BuildCardState], standing: [String: YourAppsCatalog.Standing]) {
            var cardsByID: [String: BuildCardState] = [:]
            var inputs: [YourAppsCatalog.BuildInput] = []
            for item in items {
                guard case .build(let card) = item.kind, card.isApp else { continue }
                cardsByID[item.id] = card
                let status: YourAppsCatalog.BuildStatus
                switch card.status {
                case .queued: status = .queued
                case .running: status = .running
                case .done: status = .done
                case .failed: status = .failed
                case .stopped: status = .stopped
                }
                inputs.append(YourAppsCatalog.BuildInput(
                    id: item.id,
                    title: card.title,
                    appName: card.appName,
                    status: status,
                    installed: card.installed,
                    app: card.app,
                    earlier: card.earlier
                ))
            }
            return (inputs, cardsByID, Dictionary(YourAppsCatalog.needsYou(inputs).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }))
        }

        let emuParsed = buildInputs(from: emulatorItems)
        let physParsed = buildInputs(from: physicalItems)

        let emuSource: CoexistingAppsCatalog.DeviceSource? = (emulatorInventory != .unpaired || !emuParsed.inputs.isEmpty)
            ? CoexistingAppsCatalog.DeviceSource(
                origin: .emulator,
                builds: emuParsed.inputs,
                inventory: emulatorInventory,
                workspace: emulatorWorkspace
            )
            : nil

        let physOrigin: DeviceOrigin? = physicalPhone.map { .physical(deviceID: $0.key, name: $0.displayName) }
        let physSource: CoexistingAppsCatalog.DeviceSource? = physOrigin.map { origin in
            CoexistingAppsCatalog.DeviceSource(
                origin: origin,
                builds: physParsed.inputs,
                inventory: physicalInventory,
                workspace: physicalWorkspace
            )
        }

        let snapshot = CoexistingAppsCatalog.reconcile(emulator: emuSource, physical: physSource)
        var builders: [BuilderSummary] = []
        for item in snapshot.items {
            let cardsByID = item.origin.isEmulator ? emuParsed.cardsByID : physParsed.cardsByID
            let standing = item.origin.isEmulator ? emuParsed.standing : physParsed.standing
            let workspace = item.origin.isEmulator ? emulatorWorkspace : physicalWorkspace
            switch item.entry {
            case .build(let rawID, let matchedApp):
                guard var card = cardsByID[rawID] else { continue }
                if let matchedApp {
                    card.appName = matchedApp.name
                    if !card.waitsToInstall { card.installed = true }
                    if card.file == nil {
                        card.file = YourAppsCatalog.localShareFile(for: matchedApp.name, in: workspace)
                    }
                }
                builders.append(BuilderSummary(
                    id: item.id,
                    build: card,
                    isOfflineCached: item.isOfflineCached,
                    origin: item.origin,
                    canOpen: item.canOpen,
                    rawID: rawID,
                    tries: standing[rawID]?.tries ?? 1,
                    stands: standing[rawID]?.ids ?? [rawID],
                    sourceWorkspace: workspace
                ))
            case .installed(let app, let file):
                let card = BuildCardState(
                    title: PhoneAppCatalog.displayLabel(for: app),
                    status: .done,
                    position: 1,
                    detail: "",
                    steps: [],
                    installed: true,
                    appName: app.name,
                    file: file
                )
                builders.append(BuilderSummary(
                    id: item.id,
                    build: card,
                    isOfflineCached: item.isOfflineCached,
                    origin: item.origin,
                    canOpen: item.canOpen,
                    rawID: item.rawEntryID, sourceWorkspace: workspace
                ))
            }
        }
        return (builders, snapshot)
    }
}
