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
    /// an earlier chat, drawn from what was kept of it: nothing in it is starting
    var putAway = false
    /// the mission this chat took on
    var mission: Mission?
    /// one more for each message sent here that ended without an answer
    var failures = 0
    /// signed in to ChatGPT (nil: not known yet)
    var chatGPT: Bool?
    /// who answers in a window with no phone, in a sentence: a quiet line by the composer when nothing else is said
    var answeredBy: String?
    /// the paired phone's synced or cached app inventory, used to reconcile Your apps across relaunches and chat switches
    var phoneApps: PhoneAppInventory = .unpaired
    /// the paired phone's app workspace, used to find local shareable artifacts for installed apps
    var appsWorkspace: URL? = nil
}

/// A provider's own models, for the menu under it, and what picking one does.
struct ModelOptions {
    var heading: String?
    let models: [ModelChoice]
    /// the model's part of the composer's key
    var keyLabel: String?
    var notes: [String] = []
    /// when the list was checked, or why it could not be
    var status: String?
    var refresh: (() -> Void)?
    /// the menu was opened
    var opened: () -> Void = {}
    let pick: (String) -> Void
}

extension ModelDecision {
    /// This decision as the composer's menu (nil: the provider has no models to choose from).
    func options(_ backend: ModelProvider, _ choices: ModelChoices, path: ChatPath) -> ModelOptions? {
        guard canRefresh || !notes.isEmpty else { return nil }
        let refresh: (ListGate.Why) -> Void = { backend == .bro ? choices.refreshBro($0) : choices.refreshModels($0) }
        return ModelOptions(heading: heading,
                            models: rows.map { ModelChoice(id: $0.id, name: $0.name, line: $0.line, selected: $0.selected, unavailable: $0.unavailable) },
                            keyLabel: keyLabel, notes: notes, status: status, refresh: canRefresh ? { refresh(.person) } : nil,
                            opened: { refresh(.stale) }, pick: { choices.choose(backend, model: $0, path: path) })
    }
}

extension MacChat {
    var liveRun: LiveRun? {
        activityStarted.map { LiveRun(detail: activity, started: $0, steps: activitySteps, plan: activePlan) }
    }
}

struct LiveRun: Equatable {
    var detail: String
    var started: Date
    var steps: [String]
    var plan: [Codex.PlanItem] = []
}


struct ConversationItem: Identifiable, Equatable {
    enum Kind: Equatable {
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
    /// when it was first said, when a chat taken up again dates it anew
    var saidAt: Date? = nil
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
    /// written by the Mac chat, whose steps are always the same four
    var macPlan = false
    /// the app as one installable file, when the Mac built it: what "Share with a friend" sends
    var file: URL?
    /// the paired phone key this build belongs to, if scoped to a specific device
    var deviceID: String? = nil
    /// an app (false: something else the agent did on the phone: it has its card in the chat and no page)
    var isApp = true
    /// its name as read with the phone's apps in hand (nil: read from the title alone)
    var known: BuildName.Named? = nil
    /// the tries that Try again put this one in the place of, oldest first: they have no card, and count with it
    var earlier: [String] = []
    /// checked on this Mac and not on a device yet: it is installed when Preview is ready (BuildHandOff says
    /// whether it is, or why not)
    var waitsToInstall = false
    /// a later build of the same app took its place: it is not installed after that one
    var superseded = false
    /// made for Preview alone (a mission's app): a phone is never where it goes, whichever device is shown
    var previewOnly = false

    private var naming: BuildName.Named { known ?? BuildNames.of(title) }
    /// What it is called wherever it is named: the app's name. The title of a build the chat agent handed over is
    /// the agent's whole brief; the title stays what builds are matched by.
    var name: String { isApp ? naming.name : (BuildName.isName(title) ? title : BuildName.short(title)) }
    /// What heads its card and its page, where what was asked is written out underneath: a build with no name to
    /// be found is not headed with the first words of what follows.
    var heading: String {
        guard asked != nil, !isApp || (naming.package == nil && naming.name.hasSuffix("…")) else { return name }
        return isApp ? "New app" : "Phone task"
    }
    /// what was asked for, when the title is that and not a name
    var asked: String? { (isApp ? naming.asked : !BuildName.isName(title)) ? title : nil }
    /// which app it is a build of: tries at the same app share it
    var app: String? { isApp ? BuildName.key(appName: appName, named: naming) : nil }
    /// it failed or was stopped
    var needsYou: Bool { status == .failed || status == .stopped }

    static func == (a: Self, b: Self) -> Bool {
        a.isApp == b.isApp && a.known == b.known && a.title == b.title && a.status == b.status && a.position == b.position && a.detail == b.detail && a.steps == b.steps
            && a.seconds == b.seconds && a.started == b.started && a.canStop == b.canStop && a.retryLabel == b.retryLabel
            && a.code == b.code && a.installed == b.installed && a.appName == b.appName && a.file == b.file
            && a.deviceID == b.deviceID && a.macPlan == b.macPlan && a.earlier == b.earlier
    }
}

/// The names read out of builds' titles, kept: a title is a brief of a thousand characters and is asked for its name
/// every time a row, a card or a tile is drawn.
enum BuildNames {
    private static var kept: [String: BuildName.Named] = [:]

    static func of(_ title: String) -> BuildName.Named {
        if let named = kept[title] { return named }
        let named = BuildName.of(title)
        if kept.count > 400 { kept.removeAll() }
        kept[title] = named
        return named
    }

    /// the apps a phone has, for reading a name with them in hand
    static func known(on tenant: AgentModel) -> [BuildName.Known] {
        tenant.phoneAppsInventory.installedCustomApps.map { BuildName.Known(package: $0.name, title: PhoneAppCatalog.displayLabel(for: $0)) }
    }
}

struct ApprovalState: Equatable {
    var title: String
    var detail: String
    var reason: String
}

struct ConversationActions {
    /// False when it may not go now: the caller keeps the words.
    var send: (String) -> Bool = { _ in false }
    var sendImages: ((String, [String]) -> Bool)?
    var retryImages: (String) -> [String] = { _ in [] }
    var queueImages: ((String, [String]) -> Void)?
    /// Copies the files added to a message into the chat's own folder, all it can read of them (nil: this chat
    /// is sent the files where they lie); `discard` takes the copies back when the message did not go.
    var attach: (([URL]) -> Result<[URL], ChatFiles.Failure>)?
    var discard: ([URL]) -> Void = { _ in }
    /// Cmd-Return: wait for the agent to finish, then send
    var queue: (String) -> Void = { _ in }
    var sendNow: (UUID) -> Void = { _ in }
    var removeQueued: (UUID) -> Void = { _ in }
    /// takes up an earlier chat (nil: earlier chats can only be read)
    var resume: (([SavedLine]) -> Void)? = nil
    /// signs in to ChatGPT, or out of it
    var signIn: (() -> Void)? = nil
    var signOut: (() -> Void)? = nil
    /// the ChatGPT account signed in
    var accountName: String? = nil
    /// Opens an app by its name on the phone with this key (nil: the phone shown now).
    var openApp: (String, String?) -> Void = { _, _ in }
    var stopBuild: (String) -> Void = { _ in }
    /// builds that were dismissed: what this Mac kept on disk for them can go
    var forgetBuilds: ([String]) -> Void = { _ in }
    /// Direct build and retry commands never edit the composer.
    var startAppMission: ((Mission) -> Bool)?
    var startSystemMission: ((Mission) -> Bool)?
    /// Returns whether it started.
    var retryBuild: (String) -> Bool = { _ in false }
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
    /// stops the reply being written (nil: nothing here to stop)
    var stop: (() -> Void)? = nil
    /// Why a mission cannot be started here now (nil: it can), and the key that would change that, if one would.
    /// A mission taken on waits under its banner with this sentence; nothing of it is sent.
    var missionBlock: (reason: String, fix: (label: String, run: () -> Void)?)? = nil
    /// Why the message just refused did not go, read after the refusal (the state drawn is from before it).
    var whyNot: () -> String? = { nil }
}

// MARK: from the model

/// What the view keeps about a phone's conversation that the model does not: finished runs and queued follow-ups.
/// One per phone, so it outlives switching between sections.
final class ConversationLedger: ObservableObject {
    struct Run { let started: Date; let seconds: Double; let steps: [String]; let stopped: Bool }

    @Published private(set) var runs: [Run] = []
    @Published private(set) var live: LiveRun?
    @Published private var followUps = FollowUps()
    var queued: [QueuedMessage] { followUps.messages }
    /// the agent line that ended a stream
    @Published private(set) var settledID: String?
    private var streamedAt: Date?
    private var watchLines: AnyCancellable?
    private var watchStream: AnyCancellable?
    private var watchReset: AnyCancellable?
    private weak var model: AgentModel?
    private var watch: AnyCancellable?
    private static var ledgers: [ObjectIdentifier: ConversationLedger] = [:]

    static func of(_ model: AgentModel) -> ConversationLedger {
        if let ledger = ledgers[ObjectIdentifier(model)] { return ledger }
        let ledger = ConversationLedger(model)
        ledgers[ObjectIdentifier(model)] = ledger
        return ledger
    }

    static func sourceKey(for model: AgentModel) -> String {
        guard let phone = model.phone else { return "device" }
        return phone.isEmulator ? "emulator" : "physical:\(phone.key)"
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
                let sourceKey = Self.sourceKey(for: model)
                let mapped = lines.map {
                    UnifiedChatSourceLine(
                        id: $0.id.uuidString,
                        user: $0.user,
                        text: $0.text,
                        at: $0.at,
                        sourceKey: sourceKey
                    )
                }
                ChatStore.of(model).syncSource(key: sourceKey, lines: mapped) {
                    Mission.named($0)?.name
                }
            }
            guard let last = lines.last, !last.user, let at = self.streamedAt,
                  Date().timeIntervalSince(at) < 2 else { return }
            self.settledID = last.id.uuidString
            self.streamedAt = nil
        }
        watchReset = NotificationCenter.default.publisher(
            for: HostModel.unifiedChatResetNotification,
            object: model.host
        ).sink { [weak self] _ in
            self?.resetForNewChat()
        }
    }

    func resetForNewChat() {
        followUps = FollowUps()
        live = nil
        settledID = nil
        streamedAt = nil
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
            continueQueue()
        }
    }

    var busy: Bool { live != nil }

    func hold() { followUps.hold() }
    func releaseHold() { followUps.release() }
    func release() { followUps.release(); continueQueue() }
    func putBack(_ texts: [String]) { if !texts.isEmpty { followUps.putBack(texts) } }

    /// Return: send now, even while it works. False when it may not go.
    @discardableResult
    func send(_ text: String) -> Bool {
        guard model?.userTurn(text) == true else { return false }
        followUps.release()
        return true
    }

    /// Cmd-Return: wait in line while it works; sent when it is done.
    func queue(_ text: String) {
        if busy || !send(text) { followUps.messages.append(QueuedMessage(text: text)) }
    }

    func sendNow(_ id: UUID) {
        guard let i = queued.firstIndex(where: { $0.id == id }), send(queued[i].text) else { return }
        remove(id)
    }

    func remove(_ id: UUID) { followUps.messages.removeAll { $0.id == id } }

    /// What waits here, for the typed chat when it takes over; and the other way.
    func takeQueued() -> [QueuedMessage] { followUps.takeAll() }
    var queueHeld: Bool { followUps.held }
    func take(_ messages: [QueuedMessage], held: Bool) {
        followUps.take(messages, held: held)
        continueQueue()
    }

    func continueQueue() {
        guard let next = followUps.next(busy: busy), let model, model.takesFollowUp, model.composer.canCompose,
              !model.usesTypedChat, model.userTurn(next.text) else { return }
        remove(next.id)
    }
}

/// Observes all paired device tenants and `MacChat.shared` conversation streams so turns from Mac,
/// emulator, and physical Violet phone(s) update the single unified conversation immediately without
/// triggering 60 Hz SwiftUI redraws from the emulator framebuffer.
final class UnifiedConversationObserver: ObservableObject {
    private static var observers: [ObjectIdentifier: UnifiedConversationObserver] = [:]

    static func of(_ host: HostModel) -> UnifiedConversationObserver {
        let key = ObjectIdentifier(host)
        if let existing = observers[key] { return existing }
        let observer = UnifiedConversationObserver(host: host)
        observers[key] = observer
        return observer
    }

    private unowned let host: HostModel
    private var hostSub: AnyCancellable?
    private var macSubs: [AnyCancellable] = []
    private var tenantSubs: [String: [AnyCancellable]] = [:]

    private init(host: HostModel) {
        self.host = host
        let mac = MacChat.shared
        macSubs = [
            mac.$lines.sink { [weak self] lines in
                self?.syncMacLines(lines)
                self?.objectWillChange.send()
            },
            mac.$streaming.sink { [weak self] _ in self?.objectWillChange.send() },
            mac.$thinking.sink { [weak self] _ in self?.objectWillChange.send() },
            mac.$activePlan.sink { [weak self] _ in self?.objectWillChange.send() },
            mac.$activity.sink { [weak self] _ in self?.objectWillChange.send() },
            mac.$queued.sink { [weak self] _ in self?.objectWillChange.send() },
            mac.$builds.sink { [weak self] _ in self?.objectWillChange.send() },
            mac.$status.sink { [weak self] _ in self?.objectWillChange.send() },
            mac.$settledID.sink { [weak self] _ in self?.objectWillChange.send() },
            Emulator.shared.$state.removeDuplicates().sink { [weak self] _ in self?.objectWillChange.send() },
            // the source a build is writing was read again (off the main thread) and differs
            NotificationCenter.default.publisher(for: SourcePeek.changed).sink { [weak self] _ in self?.objectWillChange.send() },
        ]
        hostSub = host.$tenants.sink { [weak self] tenants in
            self?.bindTenants(tenants)
            self?.objectWillChange.send()
        }
        bindTenants(host.tenants)
        syncMacLines(mac.lines)
    }

    private func syncMacLines(_ lines: [MacChat.Line]) {
        guard PreviewScreen.requested == nil, Snapshot.directory == nil else { return }
        let mapped = lines.map {
            $0.source("mac")
        }
        ChatStore.forSupport(host.support).syncSource(key: "mac", lines: mapped) {
            Mission.named($0)?.name
        }
    }

    private func bindTenants(_ tenants: [String: AgentModel]) {
        let activeKeys = Set(tenants.keys)
        for staleKey in tenantSubs.keys where !activeKeys.contains(staleKey) {
            tenantSubs.removeValue(forKey: staleKey)
        }
        for (key, tenant) in tenants {
            guard tenantSubs[key] == nil else { continue }
            let ledger = ConversationLedger.of(tenant)
            tenantSubs[key] = [
                tenant.$lines.sink { [weak self] _ in self?.objectWillChange.send() },
                tenant.$heard.sink { [weak self] _ in self?.objectWillChange.send() },
                tenant.$replyText.sink { [weak self] _ in self?.objectWillChange.send() },
                tenant.$textTurnStatus.sink { [weak self] _ in self?.objectWillChange.send() },
                tenant.$tasks.sink { [weak self] _ in self?.objectWillChange.send() },
                tenant.$missionBook.sink { [weak self] _ in self?.objectWillChange.send() },
                tenant.$missionBuildError.removeDuplicates().sink { [weak self] _ in self?.objectWillChange.send() },
                tenant.$online.sink { [weak self] _ in self?.objectWillChange.send() },
                tenant.$phoneApps.sink { [weak self] _ in self?.objectWillChange.send() },
                tenant.$phoneAppsSyncing.sink { [weak self] _ in self?.objectWillChange.send() },
                tenant.typedChat.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() },
                tenant.$backendKind.sink { [weak self] _ in self?.objectWillChange.send() },
                tenant.$agentName.sink { [weak self] _ in self?.objectWillChange.send() },
                ledger.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() },
            ]
        }
    }
}

/// A phone's tasks as cards in the chat, made again only when its tasks change. The window asks for them every time
/// it is drawn (each word of a reply, each publish of any model), and making them reads every step of every task and
/// looks on disk for each installed app's file.
enum TaskCards {
    private static var kept: [ObjectIdentifier: (revision: Int, key: String, phone: String?, apps: Int, building: Int?, items: [ConversationItem])] = [:]

    static func of(_ tenant: AgentModel, key: String) -> [ConversationItem] {
        let id = ObjectIdentifier(tenant), phone = tenant.phone?.key
        // (a build is named with the phone's apps in hand: when their number changes the names are read again)
        let apps = tenant.phoneAppsInventory.apps.count
        // (the task that is the build under way has the Stop key)
        let building = tenant.buildingTask
        if let k = kept[id], k.revision == tenant.tasksRevision, k.key == key, k.phone == phone, k.apps == apps,
           k.building == building { return k.items }
        let known = BuildNames.known(on: tenant)
        var items: [ConversationItem] = []
        for (n, task) in tenant.tasks {
            guard var card = LiveConversation.card(task, building: tenant.buildingApp, known: known) else { continue }
            card.deviceID = phone
            card.canStop = n == building && (card.status == .running || card.status == .queued)
            let started = (task["started"] as? Double).map { Date(timeIntervalSince1970: $0) } ?? Date()
            items.append(ConversationItem(id: BuildCardID.task(key, n), at: started, kind: .build(card)))
        }
        kept[id] = (tenant.tasksRevision, key, phone, apps, building, items)
        return items
    }
}

/// The unified conversation across the Mac app, bundled emulator, and paired physical Violet phone(s).

struct LiveConversation: View {
    @ObservedObject var model: AgentModel
    @ObservedObject var ledger: ConversationLedger
    @ObservedObject var chats: ChatStore
    @ObservedObject private var observer: UnifiedConversationObserver
    /// ChatGPT on this Mac, which talks when the phone's own agent is not running here
    @ObservedObject private var mac: MacChat
    @ObservedObject private var onboarding = AppDelegate.shared.onboarding
    @ObservedObject private var host = AppDelegate.shared

    let discreet: Bool
    /// what is being written: held, not observed, so a keystroke does not build the conversation again
    let draft: DraftStore
    let pair: () -> Void
    @State private var addingModel = false

    init(model: AgentModel, discreet: Bool, draft: DraftStore, pair: @escaping () -> Void) {
        self.model = model
        self.mac = model.typedChat
        self.ledger = ConversationLedger.of(model)
        self.chats = ChatStore.of(model)
        self.observer = UnifiedConversationObserver.of(model.host)
        self.discreet = discreet
        self.draft = draft
        self.pair = pair
    }

    var body: some View {
        AgentShell(state: state, actions: actions, chats: chats, draft: draft, phone: sidebarPhone, pair: pair) {
            if let phone = model.phone { PhoneDetails(model: model, phone: phone, pair: pair) }
        }
        .sheet(isPresented: $addingModel) { AddModelSheet(model: model, close: { addingModel = false }) }
        // ChatGPT is the one talking here: it starts now, not with the first message, so the chat is ready to be told so
        .onAppear { if useMac { model.prepareTypedChat(); mac.start() } }
         .onChange(of: useMac) { _, now in
            if now { model.prepareTypedChat(); mac.start() }
            else { model.activateVoiceConversation() }
        }
        .onChange(of: mac.status) { _, now in if useMac && now == .off { mac.start() } }
        // (apps written on this Mac before a device was here are installed by HostModel.handOffWaitingBuilds, which
        // outlives this window: nothing is handed over from a view)
    }

    /// the chat that ran before any device was here: its builds stay its own, and their cards stay in this window
    private var shared: MacChat { MacChat.shared }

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

    private var allTenants: [AgentModel] {
        var list = host.tenants.sorted { $0.key < $1.key }.map(\.value)
        if !list.contains(where: { $0 === model }) {
            list.insert(model, at: 0)
        }
        return list
    }

    private var prioritizedTenants: [AgentModel] {
        [model] + allTenants.filter { $0 !== model }
    }

    private var state: ConversationState {
        var s = ConversationState()
        let tenants = prioritizedTenants
        let activeSpeakerTenant = tenants.first { tenant in
            !tenant.heard.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || tenant.streamingReply != nil
                || ConversationLedger.of(tenant).live != nil
        } ?? model
        switch activeSpeakerTenant.backendKind {
        case .bro: s.agentName = "Bro"
        case .codex: s.agentName = "ChatGPT"
        case .local: s.agentName = activeSpeakerTenant.agentName
        }
        s.phoneName = model.phone?.displayName ?? "your phone"
        s.online = model.online || tenants.contains(where: \.online)
        s.discreet = discreet
        // one yes or no for the composer, the queue and the sendMacChat hook
        let composer = model.composer
        s.canCompose = composer.canCompose
        s.chatReady = composer.canCompose
        s.composeHint = composer.hint
        // local models alone were chosen at setup: while they arrive, say so (nothing asks for ChatGPT)
        if localOnly, !model.canCompose {
            s.composeHint = model.localSetupHint ?? (host.modelInstallSnapshot.localVoiceGroup.phase.isTerminalReady
                ? LocalWait.starting : LocalWait.waiting(host.modelInstallSnapshot).hint)
        }
        let anyHeard = tenants.map(\.heard).first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? model.heard
        let anyTenantStreaming = tenants.compactMap(\.streamingReply).first
        let anyTenantLive = tenants.compactMap { ConversationLedger.of($0).live }.first
        s.heard = anyHeard
        s.streaming = anyTenantStreaming
        s.live = anyTenantLive
        s.queued = ledger.queued
        s.settledID = ledger.settledID
        s.models = models
        s.phoneApps = model.phoneAppsInventory
        s.appsWorkspace = model.workspace
        let provider = ModelProvider(rawValue: model.backendKind.rawValue) ?? .local
        let path: ChatPath = useMac ? .typedChat : .voiceWorker
        let decision = model.modelDecision
        s.modelOptions = decision.options(provider, host.modelChoices, path: path)
        s.thinking = decision.thinking(provider, host.modelChoices, path: path)
        s.notice = model.modelNotice
        if useMac {
            if mac.status == .signIn, mac.signInPhase != .idle { s.composeHint = mac.notice ?? "" }
            s.streaming = mac.streaming ?? anyTenantStreaming
            s.live = mac.liveRun ?? anyTenantLive
            s.queued = mac.queued
            s.settledID = mac.settledID
            s.notice = mac.notice ?? s.notice
            s.failures = mac.failures
        } else {
            if s.streaming == nil, let macStreaming = mac.streaming {
                s.streaming = macStreaming
            }
            if s.live == nil {
                s.live = mac.liveRun
            }
        }
        s.notice = s.notice ?? host.modelChoices.notice ?? decision.refusal
        s.chatGPT = model.codexSignIn.signedIn
        // when ChatGPT on this Mac is the one talking, its own sign-in is the one that counts
        if useMac { s.chatGPT = mac.status == .signIn ? false : (mac.account != nil || mac.status == .ready ? true : s.chatGPT) }
        if !s.canCompose, let hint = model.localSetupHint {
            s.composeHint = hint
            s.notice = hint
        } else if !s.canCompose, model.inklingStartupError != nil {
            s.composeHint = "Set up Inkling in Settings → Models to chat locally."
            s.notice = s.composeHint
        }
        if tenants.contains(where: { $0.textTurnStatus == .interrupted }) {
            s.notice = model.modelNotice ?? "The chat disconnected before the reply arrived."
        }

        s.items = Self.unifiedLiveItems(
            tenants: allTenants,
            chats: chats,
            macItems: mac.unifiedItems,
            sharedBuilds: BuildHandOff.deviceWindowItems(own: [], shared: mac === shared ? [] : shared.unifiedItems),
            includeAllMac: useMac || mac.streaming != nil || mac.thinking != nil || mac.lines.contains(where: { $0.at >= chats.since })
        )
        return s
    }

    /// the phone's own agent is not running on this Mac (no voice server or local models): ChatGPT talks instead
    private var useMac: Bool { model.usesTypedChat }

    /// local models alone were chosen at setup: ChatGPT does not stand in for them
    private var localOnly: Bool { onboarding.record.path == .local }

    private var installer: MacChat.Installer { model.macAppInstaller }

    private var actions: ConversationActions {
        var a = ConversationActions()
        if useMac {
            a.whyNot = { mac.notice }
            a.send = { mac.send($0) }
            a.startSystemMission = { mac.send($0.planMessage) }
            a.sendImages = { mac.send($0, images: $1) }
            a.retryImages = { mac.retryImages(for: $0) }
            a.queueImages = { mac.queue($0, images: $1) }
            a.attach = { mac.attach($0) }
            a.discard = { mac.discard($0) }
            a.queue = { mac.queue($0) }
            a.sendNow = { mac.sendNow($0) }
            a.removeQueued = { mac.remove($0) }
        } else {
            a.send = { ledger.send($0) }
            a.queue = { ledger.queue($0) }
            a.sendNow = { ledger.sendNow($0) }
            a.removeQueued = { ledger.remove($0) }
        }
        a.newChat = { MainActor.assumeIsolated { model.host.resetActiveConversationsForNewChat(from: model) } }
        // ChatGPT writes the app on this Mac and the Mac checks it; then it goes onto the paired phone (or the
        // emulator, which pairs as one). The phone's own builder needs Codex's tools, which this build can't run.
        let install: MacChat.Installer? = model.phone == nil ? nil : installer
        let targetPhoneKey = model.phone?.key
        a.build = { title, brief in
            // (a device that is not ready when the app is checked does not fail it: it waits for the hand-off)
            mac.build(title: title, brief: brief, phoneKey: targetPhoneKey, install: install,
                      ready: { [weak model] in model?.readyForMacApp ?? false })
            if model.phone == nil, !Emulator.shared.on { Emulator.shared.start() }
        }
        a.startAppMission = { mission in
            let target = host.emulatorTenant.flatMap { $0.phone == nil ? nil : $0 }
            return mac.build(title: mission.appTitle, brief: mission.buildBrief,
                             phoneKey: target?.phone?.key, install: target?.macAppInstaller,
                             ready: { [weak target] in target?.readyForMacApp ?? false },
                             previewOnly: true, missionRequest: mission.request)
        }
        a.pair = pair
        // A card's app opens on the phone it was built for, which need not be the one shown now.
        a.openApp = { name, phone in
            (phone == nil ? model : model.host.tenants[phone!])?.openOnPhone(name)
        }
        a.resume = { [weak model] savedLines in
            if useMac {
                mac.resume(savedLines)
            } else {
                model?.clearActiveChatState()
            }
        }
        if useMac {
            a.signIn = { mac.signIn() }
            a.signOut = { mac.signOut() }
            a.accountName = mac.account
            if mac.status == .signIn {
                a.fix = ChatGPTBrowser.fix(for: mac)
            }
        } else if model.backendKind == .codex, model.codexSignIn == .required {
            a.fix = ("Sign in to ChatGPT", { model.signInToCodex() })
        }
        a.stopBuild = { id in
            if mac.builds.contains(where: { $0.id == id }) { mac.stopBuild(id) }
            else if shared.builds.contains(where: { $0.id == id }) { shared.stopBuild(id) }
            else if let (phone, number) = mission(id) { phone.stopMission(number) }
            else if let (phone, number) = buildTask(id) { phone.cancelBuild(task: number) }
        }
        a.forgetBuilds = { mac.discardBuilds($0); if mac !== shared { shared.discardBuilds($0) } }
        a.addModel = { addingModel = true }
        a.pickModel = { id in
            let kind = AgentModelChoices.pickActionBackend(for: id)
            model.setBackend(kind)
            if kind == .codex, model.codexSignIn.asksOnPick { model.signInToCodex() }
        }
        let send = a.send
        a.retryBuild = { id in
            // (one begun before any device was here is written again in this device's chat, which can install it)
            if let b = mac.builds.first(where: { $0.id == id }) ?? shared.builds.first(where: { $0.id == id }) {
                let target: AgentModel? = b.previewOnly ? host.emulatorTenant : (b.phoneKey == nil ? model : b.phoneKey.flatMap { model.host.tenants[$0] })
                guard b.previewOnly || b.phoneKey == nil || target?.phone != nil else { return false }
                let begun = mac.build(title: b.title, brief: b.brief, phoneKey: target?.phone?.key,
                                      install: target?.phone == nil ? nil : target?.macAppInstaller,
                                      ready: { [weak target] in target?.readyForMacApp ?? false },
                                      previewOnly: b.previewOnly, replacing: id)
                // the new try takes the old card's place; one that stood in the other chat leaves it there
                // (it still counts as a try of the new one, which names it)
                if begun, mac !== shared, !mac.builds.contains(where: { $0.id == id }) { shared.triedElsewhere(id) }
                return begun
            }
            if let (phone, number) = mission(id) {
                phone.retryMission(number)
                return true
            }
            guard let title = cardTitle(id) else { return false }
            return send("Try this build again with the original requirements.\n\(title)")
        }
        return a
    }

    /// The phone and the build a card's button is about, whichever phone is shown.
    private func mission(_ id: String) -> (AgentModel, UInt64)? {
        for phone in model.host.tenants.values {
            guard let key = phone.phone?.key else { continue }
            for job in phone.missionBuilds where BuildCardID.mission(key, job.id) == id { return (phone, job.id) }
        }
        return nil
    }

    /// The phone and the agent's task a card's button is about.
    private func buildTask(_ id: String) -> (AgentModel, Int)? {
        for phone in model.host.tenants.values {
            guard let key = phone.phone?.key else { continue }
            for n in phone.tasks.keys where BuildCardID.task(key, n) == id { return (phone, n) }
        }
        return nil
    }

    /// what a build the phone's agent ran was asked for, to ask for it again
    private func cardTitle(_ id: String) -> String? {
        for phone in model.host.tenants.values {
            guard let key = phone.phone?.key else { continue }
            for (n, task) in phone.tasks where BuildCardID.task(key, n) == id { return task["goal"] as? String }
        }
        return nil
    }

    /// Aggregates persisted/reopened lines from `ChatStore.live`, all live paired device `AgentModel`s,
    /// and `MacChat` items into one chronological unified thread without duplicating overlapping turns.
    static func unifiedLiveItems(
        tenants: [AgentModel],
        chats: ChatStore,
        macItems: [ConversationItem],
        sharedBuilds: [ConversationItem] = [],
        includeAllMac: Bool
    ) -> [ConversationItem] {
        let since = chats.since
        let shownMacItems: [ConversationItem] = macItems.filter { item in
            if includeAllMac { return true }
            switch item.kind {
            case .build, .proposal: return true
            default: return false
            }
        }
        // the builds of the chat that ran before a device was here keep their cards (never its words: those come
        // from the chat store)
        let visibleMacItems = BuildHandOff.deviceWindowItems(own: shownMacItems, shared: sharedBuilds)

        let persisted = chats.live?.lines ?? []
        var liveMessageIDs = Set<String>()
        var liveMacMessageCounts: [String: Int] = [:]

        for tenant in tenants {
            for line in tenant.lines where line.at >= since && (line.at > .distantPast || persisted.isEmpty) {
                liveMessageIDs.insert(line.id.uuidString)
            }
        }
        for item in visibleMacItems where item.at >= since {
            if case .message(let user, let text, _, _) = item.kind {
                liveMessageIDs.insert(item.id)
                let sig = "\(user ? "U" : "A"):\(text)"
                liveMacMessageCounts[sig, default: 0] += 1
            }
        }

        var items: [ConversationItem] = []
        let baseStart = max(chats.live?.started ?? since, since)
        for (i, line) in persisted.enumerated() {
            if let lid = line.lineID, liveMessageIDs.contains(lid) {
                continue
            }
            if line.sourceKey == "mac" || line.lineID == nil {
                let sig = "\(line.user ? "U" : "A"):\(line.text)"
                if let count = liveMacMessageCounts[sig], count > 0 {
                    liveMacMessageCounts[sig] = count - 1
                    continue
                }
            }
            let rawAt = line.at ?? baseStart
            let safeAt = max(rawAt, since).addingTimeInterval(Double(i) * 0.0001)
            items.append(ConversationItem(
                id: MissionPage.savedID(line.lineID) ?? "persisted-\(chats.live?.id.uuidString ?? "live")-\(i)",
                at: safeAt,
                kind: .message(user: line.user, text: line.text, linkURL: nil, linkLabel: nil),
                saidAt: line.said ?? .distantPast
            ))
        }

        for tenant in tenants {
            let tenantKey = tenant.phone?.key ?? "device"
            let ledger = ConversationLedger.of(tenant)
            for line in tenant.lines where line.at >= since && (line.at > .distantPast || persisted.isEmpty) {
                items.append(ConversationItem(
                    id: line.id.uuidString,
                    at: line.at,
                    kind: .message(user: line.user, text: line.text, linkURL: line.linkURL, linkLabel: line.linkLabel)
                ))
            }
            for (i, run) in ledger.runs.enumerated() where run.started >= since {
                items.append(ConversationItem(
                    id: "run-\(tenantKey)-\(i)",
                    at: run.started.addingTimeInterval(run.seconds),
                    kind: .run(seconds: run.seconds, steps: run.steps, stopped: run.stopped)
                ))
            }
            items.append(contentsOf: TaskCards.of(tenant, key: tenantKey))
            for job in tenant.missionBuilds {
                var card = Self.card(job)
                card.deviceID = tenant.phone?.key
                card.steps = tenant.missionSteps[job.id] ?? []
                if tenant.missionStoreUnreadable { card.retryLabel = nil }
                if job.stage == .building { card.code = SourcePeek.newest(in: tenant.workspace, since: job.since ?? job.created) }
                items.append(ConversationItem(id: BuildCardID.mission(tenantKey, job.id), at: job.created, kind: .build(card)))
            }
        }

        items.append(contentsOf: visibleMacItems)
        return items.sorted { $0.at < $1.at }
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
        let baseStart = max(chats.live?.started ?? chats.since, chats.since)
        for i in 0..<prefixCount {
            let line = mergedLines[i]
            items.append(ConversationItem(
                id: MissionPage.savedID(line.lineID) ?? "persisted-\(chats.live?.id.uuidString ?? "live")-\(i)",
                at: max(line.at ?? baseStart, chats.since).addingTimeInterval(Double(i) * 0.0001),
                kind: .message(user: line.user, text: line.text, linkURL: nil, linkLabel: nil),
                saidAt: line.said ?? .distantPast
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
            if model.missionStoreUnreadable { card.retryLabel = nil }
            if job.stage == .building { card.code = SourcePeek.newest(in: model.workspace, since: job.since ?? job.created) }
            items.append(ConversationItem(id: "mission-\(job.id)", at: job.created, kind: .build(card)))
        }
        return items.sorted { $0.at < $1.at }
    }

    /// A task from the voice server: builds get the stages; phone tasks a shorter card.
    static func card(_ task: [String: Any], building: Bool, known: [BuildName.Known] = []) -> BuildCardState? {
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
        }.suffix(StepFold.kept).map { $0 }   // (a builder reports every tool it calls: the latest are enough here)
        let status: BuildCardState.Status
        switch statusText {
        case "running": status = .running
        case "done": status = .done
        case "cancelled": status = .stopped
        case "failed": status = .failed
        default: status = .queued
        }
        let installedApp = InstalledAppReceipt(task: task)
        let ms = task["ms"] as? Double ?? (task["ms"] as? Int).map(Double.init)
        let title = installedApp?.title ?? (goal.prefix(1).uppercased() + goal.dropFirst())
        // the voice server says what kind of task it is: only a build is an app (one that does not say is, as before)
        let isApp = (task["kind"] as? String).map { $0 == "build" } ?? true
        var card = BuildCardState(
            title: title,
            status: status,
            position: status == .done ? 4 : stage(detail + " " + steps.joined(separator: " ")),
            detail: status == .running ? detail : (result.isEmpty ? detail : result),
            steps: steps,
            seconds: ms.map { $0 / 1000 },
            started: (task["started"] as? Double).map { Date(timeIntervalSince1970: $0) },
            canStop: false,
            retryLabel: status == .failed || status == .stopped ? "try again" : nil,
            installed: installedApp != nil,
            appName: installedApp?.name,
            file: installedApp?.artifactURL)
        card.isApp = isApp || installedApp != nil
        if card.isApp, !known.isEmpty, !BuildName.isName(title) { card.known = BuildName.of(title, known: known) }
        return card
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
        case .failed: status = job.stopped == true ? .stopped : .failed; position = job.artifact == nil ? 3 : 4
        }
        return BuildCardState(title: job.title, status: status, position: position,
                              detail: job.detail.isEmpty ? job.stage.label : job.detail, steps: [],
                              seconds: nil, started: job.stage == .building ? job.since ?? job.created : nil,
                              canStop: job.canStop,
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

/// The window with no phone's agent: the same unified conversation, answered from this Mac by Inkling (for an
/// owner who chose the local models) or by ChatGPT. No phone is needed to chat; one is needed only to send to it.
struct MacConversation: View {
    @ObservedObject var chat: MacChat
    @ObservedObject private var chats = ChatStore.forSupport(AppDelegate.shared.support)
    @ObservedObject private var onboarding = AppDelegate.shared.onboarding
    @ObservedObject private var host = AppDelegate.shared
    @State private var draft = DraftStore()
    let pair: () -> Void

    /// Inkling on this Mac answers here (MacLocalChatRule): ChatGPT is not asked, and nothing asks for it.
    private var localAnswers: Bool { host.macChatAnswersLocally }

    /// What stands under the composer while Inkling cannot answer yet: the download, then its start. Nil when it can.
    private var localWait: (hint: String, fix: (label: String, run: () -> Void)?)? {
        guard localAnswers else { return nil }
        let gate = host.macLocalChatGate
        guard !gate.canCompose else { return nil }
        switch gate.fix {
        case .openModels(let label)?: return (gate.hint, (label, { ShellRouter.shared.pending = .models }))
        case .startInkling?: return (gate.hint, (MacLocalChatCopy.start, { host.startModel(id: "inkling-llm") }))
        case nil: return (gate.hint, nil)
        }
    }

    var body: some View {
        AgentShell(state: state, actions: actions, chats: chats, draft: draft, phone: nil, pair: pair) {
            // who is answering, by name
            Text(MacLocalChatCopy.under(local: localAnswers))
                .font(Violet.text(13.5)).foregroundStyle(Violet.inkSoft)
        }
            .onAppear {
                syncUnifiedStore()
                // the local models start by themselves when the setup choice asks for them (asking twice is nothing)
                host.startLocalModelsIfWanted()
                if onboarding.record.path != .local { chat.start() }
            }
            .onChange(of: chat.lines) { _, _ in
                syncUnifiedStore()
            }
            .onChange(of: chat.status) { _, now in
                if now == .off && !localAnswers {
                    chat.start()
                }
            }
    }

    private func syncUnifiedStore() {
        guard PreviewScreen.requested == nil, Snapshot.directory == nil else { return }
        let mapped = chat.lines.map {
            $0.source("mac")
        }
        chats.syncSource(key: "mac", lines: mapped) { Mission.named($0)?.name }
    }

    private var state: ConversationState {
        var s = ConversationState()
        s.phoneName = "this Mac"
        s.online = true
        let composer = HostModel.macComposer(chat)
        s.canCompose = composer.canCompose
        s.composeHint = composer.hint
        if chat.status == .signIn, chat.signInPhase != .idle, !localAnswers { s.composeHint = chat.notice ?? "" }
        s.chatReady = composer.canCompose
        s.items = mergedMacItems
        s.streaming = chat.streaming
        s.live = chat.liveRun
        s.queued = chat.queued
        s.settledID = chat.settledID
        s.notice = chat.notice
        s.failures = chat.failures
        s.chatGPT = chat.status == .signIn ? false : (chat.status == .ready ? true : nil)
        // no phone: ChatGPT is the one provider here; its models under it, and how hard it thinks
        s.models = [ModelChoice(id: "chatgpt", name: "ChatGPT", line: "Answers on your ChatGPT plan.", selected: true)]
        let decision = chat.decision
        s.modelOptions = decision.options(.codex, host.modelChoices, path: .typedChat)
        s.thinking = decision.thinking(.codex, host.modelChoices, path: .typedChat)
        s.notice = s.notice ?? host.modelChoices.notice ?? decision.refusal
        if localAnswers {
            // Inkling answers: the picker names it, not ChatGPT, and ChatGPT's refusals are not this chat's
            s.models = [ModelChoice(id: "local", name: "Inkling 2 Mini", line: "Runs on this Mac.", selected: true)]
            s.modelOptions = nil
            s.thinking = nil
            s.notice = chat.notice
            s.chatGPT = nil
        }
        // who answers, by name, in the chat itself (a phone that is saved and only away is not "not paired")
        if host.saved.phones.isEmpty { s.answeredBy = MacLocalChatCopy.under(local: localAnswers) }
        return s
    }

    private var mergedMacItems: [ConversationItem] {
        let since = chats.since
        let liveItems = chat.unifiedItems
        let liveMessageIDs = Set(liveItems.compactMap { item -> String? in
            guard item.at >= since else { return nil }
            if case .message = item.kind { return item.id }
            return nil
        })
        var liveMacCounts: [String: Int] = [:]
        for item in liveItems where item.at >= since {
            if case .message(let user, let text, _, _) = item.kind {
                liveMacCounts["\(user ? "U" : "A"):\(text)", default: 0] += 1
            }
        }
        var out: [ConversationItem] = []
        let baseStart = max(chats.live?.started ?? since, since)
        for (i, line) in (chats.live?.lines ?? []).enumerated() {
            if let lid = line.lineID, liveMessageIDs.contains(lid) { continue }
            if line.sourceKey == "mac" || line.lineID == nil {
                let sig = "\(line.user ? "U" : "A"):\(line.text)"
                if let count = liveMacCounts[sig], count > 0 {
                    liveMacCounts[sig] = count - 1
                    continue
                }
            }
            let safeAt = max(line.at ?? baseStart, since).addingTimeInterval(Double(i) * 0.0001)
            out.append(ConversationItem(
                id: MissionPage.savedID(line.lineID) ?? "persisted-\(chats.live?.id.uuidString ?? "live")-\(i)",
                at: safeAt,
                kind: .message(user: line.user, text: line.text, linkURL: nil, linkLabel: nil),
                saidAt: line.said ?? .distantPast
            ))
        }
        out.append(contentsOf: liveItems)
        return out.sorted { $0.at < $1.at }
    }

    private var actions: ConversationActions {
        var a = ConversationActions()
        a.whyNot = { chat.notice }
        a.send = { chat.send($0) }
        a.startSystemMission = { chat.send($0.planMessage) }
        a.sendImages = { chat.send($0, images: $1) }
        a.retryImages = { chat.retryImages(for: $0) }
        a.queueImages = { chat.queue($0, images: $1) }
        a.attach = { chat.attach($0) }
        a.discard = { chat.discard($0) }
        a.queue = { chat.queue($0) }
        a.sendNow = { chat.sendNow($0) }
        a.removeQueued = { chat.remove($0) }
        a.newChat = { MainActor.assumeIsolated { host.resetActiveConversationsForNewChat() } }
        a.pair = pair
        // no phone: the app is written on this Mac, with the emulator started for when it connects
        a.build = { title, brief in
            chat.build(title: title, brief: brief)
            if !Emulator.shared.on { Emulator.shared.start() }
        }
        a.startAppMission = { mission in
            chat.build(title: mission.appTitle, brief: mission.buildBrief, previewOnly: true, missionRequest: mission.request)
        }
        a.stopBuild = { chat.stopBuild($0) }
        a.resume = { chat.resume($0) }
        a.signIn = { chat.signIn() }
        a.signOut = { chat.signOut() }
        a.accountName = chat.account
        a.retryBuild = { id in
            guard let b = chat.builds.first(where: { $0.id == id }), b.phoneKey == nil || b.previewOnly else { return false }
            return chat.build(title: b.title, brief: b.brief, previewOnly: b.previewOnly, replacing: id)
        }
        a.addModel = { if chat.status == .signIn { chat.signIn() } else { pair() } }
        if chat.status == .signIn { a.fix = ChatGPTBrowser.fix(for: chat) }
        if localAnswers { a.fix = localWait?.fix }
        if localAnswers {
            // Inkling only talks: a mission waits for ChatGPT. Someone who chose both can sign in (then ChatGPT
            // answers here and the mission starts); someone who chose local alone has no key that would change it.
            a.missionBlock = (MacLocalChatCopy.needsChatGPT, chat.status == .signIn ? ChatGPTBrowser.fix(for: chat) : nil)
        }
        if chat.canStopReply { a.stop = { chat.stopReply() } }
        return a
    }
}

/// Add a model: download or import one to run on this Mac, or sign in to ChatGPT for the bigger ones.
struct AddModelSheet: View {
    @ObservedObject var model: AgentModel
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Add a model").font(Violet.display(28)).foregroundStyle(Violet.ink)
            Text("Models on this Mac stay private and work without an account. ChatGPT answers with the model you choose, and writes apps faster.")
                .font(Violet.text(13.5)).foregroundStyle(Violet.inkSoft).fixedSize(horizontal: false, vertical: true)
            HostLocalModelsView(host: AppDelegate.shared)
                .frame(minHeight: 260)
            ModelsAccountRow()
            HStack(spacing: 8) {
                Spacer()
                Button("Done", action: close).buttonStyle(Pill(kind: .dark)).keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        .frame(width: 600)
        .background(Violet.ground)
    }
}


/// The newest source file the builder wrote in the phone's app workspace since a build began. The window asks for it
/// every time it is drawn: it gets what was last read, at once. The folder is walked off the main thread, at most
/// once a second, and `changed` is posted when the source differs, so the window is drawn again with it.
enum SourcePeek {
    static let changed = Notification.Name("SourcePeek.changed")
    /// what was last read, for each folder asked about (two phones can each have a build being written)
    private static var cache: [String: (at: Date, text: String?)] = [:]
    /// the folders being walked now
    private static var reading: Set<String> = []
    private static let queue = DispatchQueue(label: "violet.source-peek", qos: .utility)

    /// Main thread only.
    static func newest(in folder: URL, since: Date) -> String? {
        let key = folder.path + "\(since.timeIntervalSince1970)"
        let now = Date()
        let kept = cache[key]
        if let kept, now.timeIntervalSince(kept.at) < 1 { return kept.text }
        if reading.insert(key).inserted {
            queue.async {
                let text = read(folder, since: since)
                DispatchQueue.main.async {
                    reading.remove(key)
                    let was = cache[key]?.text
                    // (a build that ended is asked about no more: what was read for it goes)
                    cache = cache.filter { Date().timeIntervalSince($0.value.at) < 30 }
                    cache[key] = (Date(), text)
                    if text != was { NotificationCenter.default.post(name: changed, object: nil) }
                }
            }
        }
        return kept?.text
    }

    private static func read(_ folder: URL, since: Date) -> String? {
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
        guard let (url, _) = best, let source = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return "// \(url.lastPathComponent)\n" + source
    }
}
