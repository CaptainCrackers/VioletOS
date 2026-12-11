// The agent's state, apart from how it is drawn: what was said, the runs and builds between the words, follow-ups
// queued while it works, and the adapter that reads all of it from an AgentModel. AgentView.swift draws it.
import AppKit
import Combine
import SwiftUI

// MARK: state

struct ConversationState {
    var agentName = "Violet"
    var phoneName = "your phone"
    var online = false
    var discreet = false
    var canCompose = false
    /// a message sent now is answered (canCompose also holds while ChatGPT is still starting)
    var chatReady = false
    var composeHint = "Available when the models are running"
    var items: [ConversationItem] = []
    /// the reply being written now
    var streaming: String?
    var live: LiveRun?
    /// what the phone's microphone is hearing now
    var heard = ""
    var queued: [QueuedMessage] = []
    var notice: String?
    /// the reply that has just finished streaming: it takes the place of the streamed words without a transition,
    /// and the ring that spoke it settles over it and fades
    var settledID: String?
    /// the minds the agent can use, for the model menu in the composer
    var models: [ModelChoice] = []
    /// the chosen provider's own models, when it has a choice of them (ChatGPT on this Mac)
    var modelOptions: ModelOptions?
    /// how hard the chosen model thinks, when it can be chosen (ChatGPT on this Mac)
    var thinking: ThinkingChoice?
    /// an old chat, read but not written in
    var readOnly = false
    /// the mission this chat took on
    var mission: Mission?
    /// signed in to ChatGPT (nil: not known yet)
    var chatGPT: Bool?
    /// the phone's screen as it is now (its mirror), when the Mac has it: a build shows it beside its steps
    var screen: NSImage?
    /// the paired phone's synced or cached app inventory, used to reconcile Your apps across relaunches and chat switches
    var phoneApps: PhoneAppInventory = .unpaired
    /// the paired phone's app workspace, used to find local shareable artifacts for installed apps
    var appsWorkspace: URL? = nil
}

/// A provider's own models, for the menu under it, and what picking one does.
struct ModelOptions {
    let models: [ModelChoice]
    let pick: (String) -> Void
}

/// How hard the model thinks, for the thinking key in the composer: the levels it offers, lightest first, and the one chosen.
struct ThinkingChoice {
    struct Level: Identifiable { let id: String; let name: String; let line: String }
    let levels: [Level]
    let selected: String
    let pick: (String) -> Void
    var current: Level? { levels.first { $0.id == selected } }
}

struct LiveRun: Equatable {
    var detail: String
    var started: Date
    var steps: [String]
}

struct QueuedMessage: Identifiable, Equatable {
    let id = UUID()
    let text: String
}

struct ConversationItem: Identifiable {
    enum Kind {
        case message(user: Bool, text: String, linkURL: String?, linkLabel: String?)
        case run(seconds: Double, steps: [String], stopped: Bool)
        case build(BuildCardState)
        case approval(ApprovalState)
        /// an app the agent proposes to build: its name and what it is
        case proposal(title: String, brief: String)
        /// the agent's plan for a piece of work: its steps, in order
        case plan([String])
    }
    let id: String
    let at: Date
    let kind: Kind
}

struct BuildCardState: Equatable {
    enum Status: Equatable { case queued, running, done, failed, stopped }
    static let stages = ["you say it", "the store", "it writes it", "it builds it", "on your phone", "you share it"]

    var title: String
    var status: Status
    var position: Double
    var detail: String
    var steps: [String]
    var seconds: Double?
    var started: Date?
    var canStop = false
    var retryLabel: String?
    /// the source as it is being written, when the Mac can read it
    var code: String?
    /// on the phone at the end (false: written on the Mac, waiting for a phone to install it on)
    var installed = true
    /// the app's name on the phone (python/NAME), to open it there
    var appName: String?
    /// the app as one installable file, when the Mac built it: what "Share with a friend" sends
    var file: URL?
    /// the paired phone key this build belongs to, if scoped to a specific device
    var deviceID: String? = nil

    static func == (a: Self, b: Self) -> Bool {
        a.title == b.title && a.status == b.status && a.position == b.position && a.detail == b.detail && a.steps == b.steps
            && a.seconds == b.seconds && a.started == b.started && a.canStop == b.canStop && a.retryLabel == b.retryLabel
            && a.code == b.code && a.installed == b.installed && a.appName == b.appName && a.file == b.file
            && a.deviceID == b.deviceID
    }
}

struct ApprovalState: Equatable {
    var title: String
    var detail: String
    var reason: String
}

struct ConversationActions {
    var send: (String) -> Void = { _ in }
    /// Cmd-Return: wait for the agent to finish, then send
    var queue: (String) -> Void = { _ in }
    var sendNow: (UUID) -> Void = { _ in }
    var removeQueued: (UUID) -> Void = { _ in }
    /// takes up an earlier chat (nil: earlier chats can only be read)
    var resume: (([SavedLine]) -> Void)? = nil
    /// signs in to ChatGPT, or out of it
    var signIn: (() -> Void)? = nil
    var connectCloud: (() -> Void)? = nil
    var signOut: (() -> Void)? = nil
    /// the ChatGPT account signed in
    var accountName: String? = nil
    /// opens an app on the paired phone, by its name there
    var openApp: (String) -> Void = { _ in }
    var stopBuild: (String) -> Void = { _ in }
    var retryBuild: (String) -> Void = { _ in }
    var approve: (String, Bool) -> Void = { _, _ in }
    var deny: (String) -> Void = { _ in }
    var pickModel: (String) -> Void = { _ in }
    var addModel: () -> Void = {}
    /// a new chat was opened
    var newChat: () -> Void = {}
    /// build an app on the paired phone (nil: no phone that can build yet)
    var build: ((_ title: String, _ brief: String) -> Void)?
    /// pair a phone (or the emulator)
    var pair: () -> Void = {}
    /// the one thing that would let it answer (sign in to ChatGPT), shown under the composer
    var fix: (label: String, run: () -> Void)?
}

// MARK: from the model

/// What the view keeps about a phone's conversation that the model does not: finished runs and queued follow-ups.
/// One per phone, so it outlives switching between sections.
final class ConversationLedger: ObservableObject {
    struct Run { let started: Date; let seconds: Double; let steps: [String]; let stopped: Bool }

    @Published private(set) var runs: [Run] = []
    @Published private(set) var live: LiveRun?
    @Published var queued: [QueuedMessage] = []
    /// the agent line that ended a stream
    @Published private(set) var settledID: String?
    private var streamedAt: Date?
    private var watchLines: AnyCancellable?
    private var watchStream: AnyCancellable?
    private weak var model: AgentModel?
    private var watch: AnyCancellable?
    private static var ledgers: [ObjectIdentifier: ConversationLedger] = [:]

    static func of(_ model: AgentModel) -> ConversationLedger {
        if let ledger = ledgers[ObjectIdentifier(model)] { return ledger }
        let ledger = ConversationLedger(model)
        ledgers[ObjectIdentifier(model)] = ledger
        return ledger
    }

    private init(_ model: AgentModel) {
        self.model = model
        watch = model.$textTurnStatus.removeDuplicates().sink { [weak self] status in self?.update(status) }
        watchStream = model.$replyText.sink { [weak self] replies in
            if replies.values.contains(where: { !$0.isEmpty }) { self?.streamedAt = Date() }
        }
        watchLines = model.$lines.sink { [weak self, weak model] lines in
            guard let self else { return }
            if let model {
                ChatStore.of(model).syncLive(lines: lines.map { ($0.user, $0.text, $0.at) })
            }
            guard let last = lines.last, !last.user, let at = self.streamedAt,
                  Date().timeIntervalSince(at) < 2 else { return }
            self.settledID = last.id.uuidString
            self.streamedAt = nil
        }
    }

    private func update(_ status: AgentModel.TextTurnStatus) {
        switch status {
        case .connecting, .sending:
            if live == nil { live = LiveRun(detail: status == .connecting ? "connecting" : "sending", started: Date(), steps: []) }
        case .working(let detail):
            let text = detail.trimmingCharacters(in: .whitespacesAndNewlines)
            var run = live ?? LiveRun(detail: "", started: Date(), steps: [])
            if !text.isEmpty && run.steps.last != text { run.steps.append(text) }
            run.detail = text.isEmpty ? "working" : text
            live = run
        case .idle, .interrupted:
            if let run = live {
                let seconds = Date().timeIntervalSince(run.started)
                if seconds >= 2 || !run.steps.isEmpty {
                    runs.append(Run(started: run.started, seconds: seconds, steps: run.steps, stopped: status == .interrupted))
                }
            }
            live = nil
            sendNext()
        }
    }

    var busy: Bool { live != nil }

    /// Return: send now, even while it works.
    func send(_ text: String) { model?.userTurn(text) }

    /// Cmd-Return: wait in line while it works; sent when it is done.
    func queue(_ text: String) {
        if busy { queued.append(QueuedMessage(text: text)) } else { model?.userTurn(text) }
    }

    func sendNow(_ id: UUID) {
        guard let i = queued.firstIndex(where: { $0.id == id }) else { return }
        let message = queued.remove(at: i)
        model?.userTurn(message.text)
    }

    func remove(_ id: UUID) { queued.removeAll { $0.id == id } }

    private func sendNext() {
        guard !queued.isEmpty, let model, model.canCompose else { return }
        model.userTurn(queued.removeFirst().text)
    }
}

/// The conversation of a paired phone, drawn from its AgentModel.
struct LiveConversation: View {
    @ObservedObject var model: AgentModel
    @ObservedObject var ledger: ConversationLedger
    @ObservedObject var chats: ChatStore
    /// ChatGPT on this Mac, which talks when the phone's own agent is not running here
    @ObservedObject private var mac = MacChat.shared
    @ObservedObject private var onboarding = AppDelegate.shared.onboarding
    @ObservedObject private var host = AppDelegate.shared
    @ObservedObject private var emulator = Emulator.shared
    let discreet: Bool
    @Binding var draft: String
    let pair: () -> Void
    @State private var addingModel = false

    init(model: AgentModel, discreet: Bool, draft: Binding<String>, pair: @escaping () -> Void) {
        self.model = model
        self.ledger = ConversationLedger.of(model)
        self.chats = ChatStore.of(model)
        self.discreet = discreet
        self._draft = draft
        self.pair = pair
    }

    var body: some View {
        AgentShell(state: state, actions: actions, chats: chats, draft: $draft, phone: sidebarPhone, pair: pair) {
            if let phone = model.phone { PhoneDetails(model: model, phone: phone, pair: pair) }
        }
        .sheet(isPresented: $addingModel) { AddModelSheet(model: model, close: { addingModel = false }) }
        // ChatGPT is the one talking here: it starts now, not with the first message, so the chat is ready to be told so
        .onAppear { if useMac { mac.start() } }
        .onChange(of: useMac) { _, now in if now { mac.start() } }
        // apps written on this Mac before the phone was paired are built on it now, once the target phone is ready
        .task(id: handoffReadinessKey) {
            let ready = model.online || (Emulator.shared.ramInspector.isAttached && model.phoneHelloDone)
            guard ready, let key = model.phone?.key else { return }
            mac.handOff(installer, phoneKey: key)
        }
    }

    private var handoffReadinessKey: String {
        let ready = model.online || (Emulator.shared.ramInspector.isAttached && model.phoneHelloDone)
        return "\(model.phone?.key ?? ""):\(ready):\(emulator.state)"
    }

    private var sidebarPhone: SidebarPhone {
        let working = model.buildingApp || (model.textTurnStatus != .idle && model.textTurnStatus != .interrupted)
        return SidebarPhone(name: model.phone?.displayName ?? "Your phone", online: model.online,
                            state: model.buildingApp ? "building" : working ? "thinking" : (model.online ? "here" : "away"),
                            working: working)
    }

    private var models: [ModelChoice] {
        AgentModelChoices.liveChoices(
            backendKind: model.backendKind,
            signedIn: model.codexSignIn == .signedIn,
            hasBroPairToken: BroAgent.hasPairToken()
        )
    }

    private var state: ConversationState {
        var s = ConversationState()
        s.agentName = AgentBackendKind.resolved(model.backendKind, hasBroPairToken: BroAgent.hasPairToken()) == .bro
            ? "Bro"
            : model.agentName
        s.phoneName = model.phone?.displayName ?? "your phone"
        s.online = model.online
        s.discreet = discreet
        s.canCompose = model.canCompose
        s.chatReady = model.canCompose || (useMac && mac.status == .ready)
        s.composeHint = model.speechEnabled ? "Available when the models are running" : "The agent is off on this Mac"
        // local models alone were chosen at setup: while they arrive, say so (nothing asks for ChatGPT)
        if localOnly, !model.canCompose {
            s.composeHint = host.modelInstallSnapshot.localVoiceGroup.phase.isTerminalReady
                ? LocalWait.starting : LocalWait.waiting(host.modelInstallSnapshot).hint
        }
        s.heard = model.heard
        s.streaming = model.streamingReply
        s.live = ledger.live
        s.queued = ledger.queued
        s.settledID = ledger.settledID
        s.models = models
        s.screen = model.activeMirrorFrame
        s.phoneApps = model.phoneAppsInventory
        s.appsWorkspace = model.workspace
        if useMac {
            if case .failed(let why) = mac.status {
                s.canCompose = false
                s.composeHint = why
            } else if mac.status == .signIn || model.codexSignIn == .required {
                s.canCompose = false
                s.composeHint = "Sign in to ChatGPT to send messages here."
            } else if mac.status == .ready {
                s.canCompose = true
            } else {
                s.canCompose = false
                s.composeHint = "Connecting to ChatGPT…"
            }
            s.streaming = mac.streaming
            s.live = mac.thinking.map { LiveRun(detail: "Thinking", started: $0, steps: []) }
            s.queued = mac.queued
            s.settledID = mac.settledID
            s.notice = mac.notice
            // ChatGPT on this Mac is the one talking: it is the provider chosen, its models under it, and how hard it thinks
            s.models = s.models.map { ModelChoice(id: $0.id, name: $0.id == "codex" ? "ChatGPT" : $0.name,
                                                  line: $0.id == "codex" ? "Answers on your ChatGPT plan." : $0.line,
                                                  selected: $0.id == "codex") }
            s.modelOptions = ModelOptions(models: mac.pickerModels, pick: { mac.choose(model: $0) })
            s.thinking = mac.thinkingChoice
        } else {
            if s.streaming == nil, let macStreaming = mac.streaming {
                s.streaming = macStreaming
            }
            if s.live == nil, let macThinking = mac.thinking {
                s.live = LiveRun(detail: "Thinking", started: macThinking, steps: [])
            }
        }
        s.chatGPT = model.codexSignIn == .signedIn ? true : (model.codexSignIn == .required ? false : nil)
        // when ChatGPT on this Mac is the one talking, its own sign-in is the one that counts
        if useMac { s.chatGPT = mac.status == .signIn ? false : (mac.account != nil || mac.status == .ready ? true : s.chatGPT) }
        if !s.canCompose, model.inklingStartupError != nil {
            s.composeHint = "Set up Inkling in Settings → Models to chat locally."
            s.notice = s.composeHint
        }
        if model.textTurnStatus == .interrupted { s.notice = "The chat disconnected before the reply arrived." }

        var items: [ConversationItem] = model.lines.map {
            ConversationItem(id: $0.id.uuidString, at: $0.at,
                             kind: .message(user: $0.user, text: $0.text, linkURL: $0.linkURL, linkLabel: $0.linkLabel))
        }
        for (i, run) in ledger.runs.enumerated() {
            items.append(ConversationItem(id: "run-\(i)", at: run.started.addingTimeInterval(run.seconds),
                                          kind: .run(seconds: run.seconds, steps: run.steps, stopped: run.stopped)))
        }
        for (id, task) in model.tasks {
            guard var card = Self.card(task, building: model.buildingApp) else { continue }
            card.deviceID = model.phone?.key
            let started = (task["started"] as? Double).map { Date(timeIntervalSince1970: $0) } ?? Date()
            items.append(ConversationItem(id: "task-\(id)", at: started, kind: .build(card)))
        }
        for job in model.missionBuilds {
            var card = Self.card(job)
            card.deviceID = model.phone?.key
            card.steps = model.missionSteps[job.id] ?? []
            if job.stage != .queued { card.code = SourcePeek.newest(in: model.workspace, since: job.created) }
            items.append(ConversationItem(id: "mission-\(job.id)", at: job.created, kind: .build(card)))
        }
        // apps written on this Mac stand in the conversation either way; keep in-flight Mac streaming/proposals visible until terminal state
        let macItems = mac.items(forPhoneKey: model.phone?.key)
        let macInFlight = mac.streaming != nil || mac.thinking != nil
        items += (useMac || macInFlight) ? macItems : macItems.filter {
            switch $0.kind {
            case .build, .proposal: return true
            default: return false
            }
        }
        s.items = items.sorted { $0.at < $1.at }
        return s
    }

    /// the phone's own agent is not running on this Mac (no voice server or local models): ChatGPT talks instead
    private var useMac: Bool { !model.canCompose && MacChat.available && !localOnly }

    /// local models alone were chosen at setup: ChatGPT does not stand in for them
    private var localOnly: Bool { onboarding.record.path == .local }

    private var installer: MacChat.Installer {
        { [model] name, title, folder, builtBinary, done in
            model.installMacApp(name: name, title: title, from: folder, builtBinary: builtBinary, done)
        }
    }

    private var actions: ConversationActions {
        var a = ConversationActions()
        if useMac {
            a.send = { mac.send($0) }
            a.queue = { mac.queue($0) }
            a.sendNow = { mac.sendNow($0) }
            a.removeQueued = { mac.remove($0) }
            a.newChat = { mac.newChat() }
        } else {
            a.send = { ledger.send($0) }
            a.queue = { ledger.queue($0) }
            a.sendNow = { ledger.sendNow($0) }
            a.removeQueued = { ledger.remove($0) }
        }
        // ChatGPT writes the app on this Mac and the Mac checks it; then it goes onto the paired phone (or the
        // emulator, which pairs as one). The phone's own builder needs Codex's tools, which this build can't run.
        let install: MacChat.Installer? = model.phone == nil ? nil : installer
        let targetPhoneKey = model.phone?.key
        a.build = { title, brief in
            mac.build(title: title, brief: brief, phoneKey: targetPhoneKey, install: install)
            if model.phone == nil, !Emulator.shared.on { Emulator.shared.start() }
        }
        a.pair = pair
        a.openApp = { model.openOnPhone($0) }
        a.connectCloud = { model.signInToCodex() }
        if useMac {
            a.resume = { mac.resume($0) }
            a.signIn = { mac.signIn() }
            a.signOut = { mac.signOut() }
            a.accountName = mac.account
            if mac.status == .signIn {
                a.fix = ("Sign in to ChatGPT", { mac.signIn() })
            }
        }
        a.stopBuild = { id in if mac.builds.contains(where: { $0.id == id }) { mac.stopBuild(id) } else { model.stopBuilder() } }
        a.addModel = { addingModel = true }
        a.pickModel = { id in
            if useMac && id == "codex" { return }
            switch id {
            case "bro": model.setBackend(AgentModelChoices.pickActionBackend(for: "bro"))
            case "codex":
                model.setBackend(.local)
                if model.codexSignIn != .signedIn { model.signInToCodex() }
            default: model.setBackend(.local)
            }
        }
        a.retryBuild = { id in
            if let b = mac.builds.first(where: { $0.id == id }) {
                mac.build(title: b.title, brief: b.brief, phoneKey: targetPhoneKey, install: install)
            } else if id.hasPrefix("mission-"), let n = UInt64(id.dropFirst("mission-".count)),
               let job = model.missionBuilds.first(where: { $0.id == n }) {
                model.retryMission(job)
            } else if let title = cardTitle(id) {
                draft = "Try building \(title) again"
            }
        }
        return a
    }

    private func cardTitle(_ id: String) -> String? {
        guard id.hasPrefix("task-"), let n = Int(id.dropFirst("task-".count)), let task = model.tasks[n] else { return nil }
        return task["goal"] as? String
    }

    /// Merges persisted pre-relaunch live lines from `ChatStore.live` with live `model.lines` (at >= since)
    /// so a conversation started on a device remains intact in its history across relaunches without duplicates.
    static func mergedLiveItems(model: AgentModel, ledger: ConversationLedger, chats: ChatStore) -> [ConversationItem] {
        let liveModelLines = model.lines.filter { $0.at >= chats.since }
        let persisted = chats.live?.lines ?? []
        let incoming = liveModelLines.map { SavedLine(user: $0.user, text: $0.text) }
        let mergedLines = ChatStore.mergeLines(base: persisted, incoming: incoming)
        let prefixCount = max(0, mergedLines.count - liveModelLines.count)

        var items: [ConversationItem] = []
        let baseStart = chats.live?.started ?? Date()
        for i in 0..<prefixCount {
            let line = mergedLines[i]
            items.append(ConversationItem(
                id: "persisted-\(chats.live?.id.uuidString ?? "live")-\(i)",
                at: baseStart.addingTimeInterval(Double(i) * 0.001),
                kind: .message(user: line.user, text: line.text, linkURL: nil, linkLabel: nil)
            ))
        }
        for line in liveModelLines {
            items.append(ConversationItem(
                id: line.id.uuidString,
                at: line.at,
                kind: .message(user: line.user, text: line.text, linkURL: line.linkURL, linkLabel: line.linkLabel)
            ))
        }
        for (i, run) in ledger.runs.enumerated() where run.started >= chats.since {
            items.append(ConversationItem(
                id: "run-\(i)",
                at: run.started.addingTimeInterval(run.seconds),
                kind: .run(seconds: run.seconds, steps: run.steps, stopped: run.stopped)
            ))
        }
        for (id, task) in model.tasks {
            guard var card = Self.card(task, building: model.buildingApp) else { continue }
            card.deviceID = model.phone?.key
            let started = (task["started"] as? Double).map { Date(timeIntervalSince1970: $0) } ?? Date()
            if started >= chats.since {
                items.append(ConversationItem(id: "task-\(id)", at: started, kind: .build(card)))
            }
        }
        for job in model.missionBuilds where job.created >= chats.since {
            var card = Self.card(job)
            card.deviceID = model.phone?.key
            card.steps = model.missionSteps[job.id] ?? []
            if job.stage != .queued { card.code = SourcePeek.newest(in: model.workspace, since: job.created) }
            items.append(ConversationItem(id: "mission-\(job.id)", at: job.created, kind: .build(card)))
        }
        return items.sorted { $0.at < $1.at }
    }

    /// A task from the voice server: builds get the stages; phone tasks a shorter card.
    static func card(_ task: [String: Any], building: Bool) -> BuildCardState? {
        let goal = (task["goal"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !goal.isEmpty else { return nil }
        let statusText = task["status"] as? String ?? ""
        let detail = (task["detail"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let result = (task["result"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let steps: [String] = (task["steps"] as? [[String: Any]] ?? []).compactMap { step in
            let actions = step["actions"] as? [[String: Any]] ?? []
            let said = actions.compactMap { ($0["result"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return said.last ?? (step["what"] as? String)
        }
        let status: BuildCardState.Status
        switch statusText {
        case "running": status = .running
        case "done": status = .done
        case "cancelled": status = .stopped
        case "failed": status = .failed
        default: status = .queued
        }
        let ms = task["ms"] as? Double ?? (task["ms"] as? Int).map(Double.init)
        return BuildCardState(
            title: goal.prefix(1).uppercased() + goal.dropFirst(),
            status: status,
            position: status == .done ? 4 : stage(detail + " " + steps.joined(separator: " ")),
            detail: status == .running ? detail : (result.isEmpty ? detail : result),
            steps: steps,
            seconds: ms.map { $0 / 1000 },
            started: (task["started"] as? Double).map { Date(timeIntervalSince1970: $0) },
            canStop: false,
            retryLabel: status == .failed || status == .stopped ? "try again" : nil)
    }

    /// A build handed over by the phone's Missions app.
    static func card(_ job: MissionBuild) -> BuildCardState {
        let status: BuildCardState.Status
        let position: Double
        switch job.stage {
        case .queued: status = .queued; position = 0
        case .building: status = .running; position = 3
        case .ready: status = .running; position = 3.5
        case .installing: status = .running; position = 3.75
        case .installed: status = .done; position = 4
        case .failed: status = .failed; position = job.artifact == nil ? 3 : 4
        }
        return BuildCardState(title: job.title, status: status, position: position,
                              detail: job.detail.isEmpty ? job.stage.label : job.detail, steps: [],
                              seconds: nil, started: job.stage == .building ? job.created : nil,
                              canStop: job.stage == .building,
                              retryLabel: job.stage == .failed ? (job.artifact == nil ? "build again" : "install again") : nil,
                              installed: job.stage == .installed,
                              appName: job.artifact?.name)
    }

    /// Where a build is, read from what it last said it was doing.
    static func stage(_ text: String) -> Double {
        let t = text.lowercased()
        if t.contains("install") || t.contains("phone") && t.contains("open") { return 3.6 }
        if t.contains("build") || t.contains("compil") || t.contains("cargo") { return 3 }
        if t.contains("writ") || t.contains("edit") || t.contains("code") || t.contains("creat") { return 2 }
        if t.contains("github") || t.contains("store") || t.contains("search") || t.contains("look") { return 1 }
        return 1.5
    }
}

/// Add a model: download or import one to run on this Mac, or sign in to ChatGPT for the bigger ones.
struct AddModelSheet: View {
    @ObservedObject var model: AgentModel
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Add a model").font(Violet.display(28)).foregroundStyle(Violet.ink)
            Text("Models on this Mac stay private and work without an account. ChatGPT adds GPT 6.1 Terra Fast for the harder turns and builds.")
                .font(Violet.text(13.5)).foregroundStyle(Violet.inkSoft).fixedSize(horizontal: false, vertical: true)
            HostLocalModelsView(host: AppDelegate.shared)
                .frame(minHeight: 260)
            HStack(spacing: 8) {
                if model.codexSignIn != .signedIn {
                    Button("Sign in to ChatGPT", action: model.signInToCodex).buttonStyle(Pill())
                }
                Spacer()
                Button("Done", action: close).buttonStyle(Pill(kind: .dark)).keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        .frame(width: 600)
        .background(Violet.ground)
    }
}


/// The newest source file the builder wrote in the phone's app workspace since a build began, read at most once a
/// second (the view asks for it on every redraw).
enum SourcePeek {
    private static var cache: (key: String, at: Date, text: String?)?

    static func newest(in folder: URL, since: Date) -> String? {
        let key = folder.path + "\(since.timeIntervalSince1970)"
        if let c = cache, c.key == key, Date().timeIntervalSince(c.at) < 1 { return c.text }
        let fm = FileManager.default
        var best: (URL, Date)?
        if let walk = fm.enumerator(at: folder, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
                                     options: [.skipsHiddenFiles]) {
            for case let url as URL in walk {
                if url.pathComponents.contains("target") || url.pathComponents.contains("node_modules") { walk.skipDescendants(); continue }
                guard ["rs", "py", "toml", "js", "ts", "swift"].contains(url.pathExtension),
                      let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                      date >= since else { continue }
                if best == nil || date > best!.1 { best = (url, date) }
            }
        }
        var text: String?
        if let (url, _) = best, let source = try? String(contentsOf: url, encoding: .utf8) {
            text = "// \(url.lastPathComponent)\n" + source
        }
        cache = (key, Date(), text)
        return text
    }
}

/// Live conversation screen for a paired non-default device (such as a paired physical Violet phone
/// while the local emulator is the default Mac chat target). Observes that device's own AgentModel,
/// ConversationLedger, and ChatStore directly so phone-originated turns stream live and stay in that
/// device's history without touching emulator chats.
struct DeviceLiveChatView: View {
    @ObservedObject var model: AgentModel
    @ObservedObject var ledger: ConversationLedger
    @ObservedObject var chats: ChatStore
    let discreet: Bool
    @Binding var draft: String
    let pair: () -> Void
    let newChat: () -> Void
    let takeOn: (Mission) -> Void

    init(
        model: AgentModel,
        discreet: Bool,
        draft: Binding<String>,
        pair: @escaping () -> Void,
        newChat: @escaping () -> Void,
        takeOn: @escaping (Mission) -> Void
    ) {
        self.model = model
        self.ledger = ConversationLedger.of(model)
        self.chats = ChatStore.of(model)
        self.discreet = discreet
        self._draft = draft
        self.pair = pair
        self.newChat = newChat
        self.takeOn = takeOn
    }

    var body: some View {
        AgentScreen(state: state, actions: actions, draft: $draft, newChat: newChat, takeOn: takeOn)
            .id("\(model.phone?.key ?? "device")-\(chats.since.timeIntervalSince1970)")
            .transition(.opacity)
    }

    private var state: ConversationState {
        var s = ConversationState()
        s.agentName = AgentBackendKind.resolved(model.backendKind, hasBroPairToken: BroAgent.hasPairToken()) == .bro
            ? "Bro"
            : model.agentName
        s.phoneName = model.phone?.displayName ?? "Violet"
        s.online = model.online
        s.discreet = discreet
        s.canCompose = model.canCompose
        s.chatReady = model.canCompose
        s.composeHint = model.online
            ? (model.speechEnabled ? "Available when the models are running" : "The agent is off on this Mac")
            : "\(s.phoneName) is offline · saved conversation"
        s.heard = model.heard
        s.streaming = model.streamingReply
        s.live = ledger.live
        s.queued = ledger.queued
        s.settledID = ledger.settledID
        s.screen = model.activeMirrorFrame
        s.phoneApps = model.phoneAppsInventory
        s.appsWorkspace = model.workspace
        s.mission = chats.mission.flatMap(Mission.named)
        s.chatGPT = model.codexSignIn == .signedIn ? true : (model.codexSignIn == .required ? false : nil)
        if model.textTurnStatus == .interrupted { s.notice = "The chat disconnected before the reply arrived." }
        s.items = LiveConversation.mergedLiveItems(model: model, ledger: ledger, chats: chats)
        return s
    }

    private var actions: ConversationActions {
        var a = ConversationActions()
        a.send = { ledger.send($0) }
        a.queue = { ledger.queue($0) }
        a.sendNow = { ledger.sendNow($0) }
        a.removeQueued = { ledger.remove($0) }
        a.pair = pair
        a.openApp = { model.openOnPhone($0) }
        a.connectCloud = { model.signInToCodex() }
        a.stopBuild = { _ in model.stopBuilder() }
        return a
    }
}
