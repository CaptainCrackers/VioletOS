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
    /// The workspace containing source, independent of the installed artifact.
    var sourceWorkspace: URL? = nil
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
    /// the chat it was asked in (nil: a device's own, shown in the current chat)
    var chat: String? = nil
    /// where it is, once checked, in one sentence (BuildPlace.words), and the keys that sentence offers
    var place = ""
    var placeKeys: [String] = []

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
    /// is sent the files where they lie); `discard` takes the copies back when the message did not go. It answers
    /// nil when, at the moment it is asked, the chat is sent the files where they lie after all (Inkling answers).
    var attach: (([URL]) -> Result<[URL], ChatFiles.Failure>?)?
    /// the same for whichever chat the engine holds when it is asked, set on every page (an earlier chat's page
    /// takes its chat up first, then asks this)
    var attachNow: ([URL]) -> Result<[URL], ChatFiles.Failure>? = { _ in nil }
    var discard: ([URL]) -> Void = { _ in }
    /// Cmd-Return: wait for the agent to finish, then send
    var queue: (String) -> Void = { _ in }
    var sendNow: (UUID) -> Void = { _ in }
    var removeQueued: (UUID) -> Void = { _ in }
    /// takes up an earlier chat: it becomes the current one (nil: earlier chats can only be read)
    var reopen: ((UUID) -> Void)? = nil
    /// set on an earlier chat's page: makes that chat the current one before a key that talks to it (live voice)
    var takeUp: (() -> Void)? = nil
    /// puts lines in the current chat that nobody typed (the mission list that was asked for, and its question)
    var addLines: (([(id: String, user: Bool, text: String)]) -> Void)? = nil
    /// a key under a card's place sentence was pressed: the card's id, and the key ("Once", "Always", "Try again")
    var placeKey: (String, String) -> Void = { _, _ in }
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

/// Tells the window when something a device shows in it changed (its builds, its apps, whether it is here), without
/// the 60 Hz redraws the emulator's framebuffer would cause. The chat's own words and builds are the engine's
/// (MacChat.shared), which the window observes itself.
final class UnifiedConversationObserver: ObservableObject {
    private static var observers: [ObjectIdentifier: UnifiedConversationObserver] = [:]

    static func of(_ host: HostModel) -> UnifiedConversationObserver {
        let key = ObjectIdentifier(host)
        if let existing = observers[key] { return existing }
        let observer = UnifiedConversationObserver(host: host)
        observers[key] = observer
        return observer
    }

    private var hostSub: AnyCancellable?
    private var shared: [AnyCancellable] = []
    private var tenantSubs: [String: [AnyCancellable]] = [:]

    private init(host: HostModel) {
        shared = [
            Emulator.shared.$state.removeDuplicates().sink { [weak self] _ in self?.objectWillChange.send() },
            // the source a build is writing was read again (off the main thread) and differs
            NotificationCenter.default.publisher(for: SourcePeek.changed).sink { [weak self] _ in self?.objectWillChange.send() },
        ]
        hostSub = host.$tenants.sink { [weak self] tenants in
            self?.bindTenants(tenants)
            self?.objectWillChange.send()
        }
        bindTenants(host.tenants)
    }

    private func bindTenants(_ tenants: [String: AgentModel]) {
        let activeKeys = Set(tenants.keys)
        for staleKey in tenantSubs.keys where !activeKeys.contains(staleKey) {
            tenantSubs.removeValue(forKey: staleKey)
        }
        for (key, tenant) in tenants {
            guard tenantSubs[key] == nil else { continue }
            tenantSubs[key] = [
                tenant.$heard.sink { [weak self] _ in self?.objectWillChange.send() },
                tenant.$tasks.sink { [weak self] _ in self?.objectWillChange.send() },
                tenant.$missionBook.sink { [weak self] _ in self?.objectWillChange.send() },
                tenant.$missionBuildError.removeDuplicates().sink { [weak self] _ in self?.objectWillChange.send() },
                tenant.$online.sink { [weak self] _ in self?.objectWillChange.send() },
                tenant.$phoneApps.sink { [weak self] _ in self?.objectWillChange.send() },
                tenant.$phoneAppsSyncing.sink { [weak self] _ in self?.objectWillChange.send() },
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
            guard var card = DeviceCards.card(task, building: tenant.buildingApp, known: known) else { continue }
            card.deviceID = phone
            card.canStop = n == building && (card.status == .running || card.status == .queued)
            let started = (task["started"] as? Double).map { Date(timeIntervalSince1970: $0) } ?? Date()
            items.append(ConversationItem(id: BuildCardID.task(key, n), at: started, kind: .build(card)))
        }
        kept[id] = (tenant.tasksRevision, key, phone, apps, building, items)
        return items
    }
}

/// The cards of what the devices' own agents build (asked by voice, or in a phone's Missions app): each device's
/// work, shown in the chat that was current when it began.
enum DeviceCards {
    /// Every device's cards. `chat`: the chat a card belongs to, by its id (nil: none noted it).
    static func items(_ tenants: [AgentModel], chat: (String) -> String?) -> [ConversationItem] {
        var items: [ConversationItem] = []
        for tenant in tenants {
            guard let key = tenant.phone?.key else { continue }
            items.append(contentsOf: TaskCards.of(tenant, key: key))
            for job in tenant.missionBuilds {
                var card = Self.card(job)
                card.deviceID = key
                card.steps = tenant.missionSteps[job.id] ?? []
                if tenant.missionStoreUnreadable { card.retryLabel = nil }
                if job.stage == .building { card.code = SourcePeek.newest(in: tenant.workspace, since: job.since ?? job.created) }
                items.append(ConversationItem(id: BuildCardID.mission(key, job.id), at: job.created, kind: .build(card)))
            }
        }
        return items.map { item in
            guard case .build(var card) = item.kind else { return item }
            card.chat = chat(item.id)
            return ConversationItem(id: item.id, at: item.at, kind: .build(card))
        }
    }

    /// The phone and the build a card's button is about.
    static func mission(_ id: String, in tenants: [AgentModel]) -> (AgentModel, UInt64)? {
        for phone in tenants {
            guard let key = phone.phone?.key else { continue }
            for job in phone.missionBuilds where BuildCardID.mission(key, job.id) == id { return (phone, job.id) }
        }
        return nil
    }

    /// The phone and the agent's task a card's button is about.
    static func buildTask(_ id: String, in tenants: [AgentModel]) -> (AgentModel, Int)? {
        for phone in tenants {
            guard let key = phone.phone?.key else { continue }
            for n in phone.tasks.keys where BuildCardID.task(key, n) == id { return (phone, n) }
        }
        return nil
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

/// The window's one conversation: the current chat of this Mac, answered by the model the chat was given (ChatGPT,
/// or Inkling on this Mac). It belongs to no device. Preview starting or a phone pairing changes nothing here: they
/// are places an app installs, named on its card.
struct MacConversation: View {
    @ObservedObject var chat: MacChat
    @ObservedObject private var chats = ChatStore.forSupport(AppDelegate.shared.support)
    @ObservedObject private var onboarding = AppDelegate.shared.onboarding
    @ObservedObject private var host = AppDelegate.shared
    @ObservedObject private var devices = UnifiedConversationObserver.of(AppDelegate.shared)
    @State private var draft = DraftStore()
    @State private var addingModel = false
    let pair: () -> Void

    /// Inkling on this Mac answers this chat (MacLocalChatRule): ChatGPT is not asked, and nothing asks for it.
    private var localAnswers: Bool { host.macChatAnswersLocally }

    /// The device whose details the window's corner shows: Preview, or with none the one handset.
    private var device: AgentModel? { host.emulatorTenant ?? host.physicalTenant }

    private var tenants: [AgentModel] { host.tenants.sorted { $0.key < $1.key }.map(\.value) }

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

    private var sidebarPhone: SidebarPhone? {
        guard let device, let phone = device.phone else { return nil }
        return SidebarPhone(name: phone.displayName, online: device.online,
                            state: device.buildingApp ? "building" : (device.online ? "here" : "away"),
                            working: device.buildingApp)
    }

    var body: some View {
        AgentShell(state: state, actions: actions, chats: chats, draft: draft, phone: sidebarPhone, pair: pair) {
            if let device, let phone = device.phone { PhoneDetails(model: device, phone: phone, pair: pair) }
            else {
                // who is answering, by name
                Text(MacLocalChatCopy.under(local: localAnswers))
                    .font(Violet.text(13.5)).foregroundStyle(Violet.inkSoft)
            }
        }
            .sheet(isPresented: $addingModel) { if let device { AddModelSheet(model: device, close: { addingModel = false }) } }
            .onAppear {
                // the local models start by themselves when the setup choice asks for them (asking twice is nothing)
                host.startLocalModelsIfWanted()
                host.startPreviewAgent()
                if !localAnswers { chat.start() }
            }
            .onChange(of: chat.status) { _, now in
                if now == .off && !localAnswers {
                    chat.start()
                }
            }
    }

    private var state: ConversationState {
        var s = ConversationState()
        s.phoneName = "this Mac"
        s.online = true
        s.discreet = device?.phone?.discreet ?? false
        let composer = HostModel.macComposer(chat)
        s.canCompose = composer.canCompose
        s.composeHint = composer.hint
        if chat.status == .signIn, chat.signInPhase != .idle, !localAnswers { s.composeHint = chat.notice ?? "" }
        s.chatReady = composer.canCompose
        s.items = items
        // words being spoken to a device, until they are a line of this chat
        s.heard = tenants.map(\.heard).first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? ""
        s.streaming = chat.streaming
        s.live = chat.liveRun
        s.queued = chat.queued
        s.settledID = chat.settledID
        s.notice = chat.notice
        s.failures = chat.failures
        s.chatGPT = chat.status == .signIn ? false : (chat.status == .ready ? true : nil)
        if let device {
            s.phoneApps = device.phoneAppsInventory
            s.appsWorkspace = device.workspace
        }
        // who answers this chat: ChatGPT (its models under it, and how hard it thinks) or Inkling on this Mac
        var models = [ModelChoice(id: "chatgpt", name: "ChatGPT", line: "Answers on your ChatGPT plan.", selected: !localAnswers)]
        if !onboarding.tooSmallForLocal || localAnswers {
            models.append(ModelChoice(id: "local", name: "Inkling", line: "On this Mac", selected: localAnswers))
        }
        s.models = models
        let decision = chat.decision
        s.modelOptions = decision.options(.codex, host.modelChoices, path: .typedChat)
        s.thinking = decision.thinking(.codex, host.modelChoices, path: .typedChat)
        s.notice = s.notice ?? host.modelChoices.notice ?? decision.refusal
        if localAnswers {
            // Inkling answers: ChatGPT's models and refusals are not this chat's
            s.modelOptions = nil
            s.thinking = nil
            s.notice = chat.notice
            s.chatGPT = nil
        }
        // who answers, by name, in the chat itself, until a device is here
        if host.saved.phones.isEmpty { s.answeredBy = MacLocalChatCopy.under(local: localAnswers) }
        return s
    }

    /// The chat's words and its builds, with what the devices' own agents build: a device's live card stands in
    /// the place of the note the chat keeps of it.
    private var items: [ConversationItem] {
        let notes = chat.noteChats
        let current = chats.currentID
        let live = DeviceCards.items(tenants) { id in
            notes[id] ?? nil
        }.map { item -> ConversationItem in
            // one no chat noted (a Missions build of the phone) shows in the chat that is current while it is new
            guard case .build(var card) = item.kind, notes[item.id] == nil else { return item }
            card.chat = item.at >= chats.since ? current : ""
            return ConversationItem(id: item.id, at: item.at, kind: .build(card))
        }
        let ids = Set(live.map(\.id))
        return (chat.unifiedItems.filter { !ids.contains($0.id) } + live).sorted { $0.at < $1.at }
    }

    private var actions: ConversationActions {
        var a = ConversationActions()
        a.whyNot = { chat.notice }
        a.send = { chat.send($0) }
        a.startSystemMission = { chat.send($0.planMessage) }
        a.sendImages = { chat.send($0, images: $1) }
        a.retryImages = { chat.retryImages(for: $0) }
        a.queueImages = { chat.queue($0, images: $1) }
        // (asked when the message goes, so it is the chat's model and folder at that moment)
        a.attachNow = { chat.attachFiles?($0) }
        if chat.attachFiles != nil { a.attach = a.attachNow }
        a.discard = { chat.discard($0) }
        a.queue = { chat.queue($0) }
        a.sendNow = { chat.sendNow($0) }
        a.removeQueued = { chat.remove($0) }
        a.newChat = { MainActor.assumeIsolated { host.resetActiveConversationsForNewChat() } }
        a.reopen = { id in MainActor.assumeIsolated { host.reopenChat(id) } }
        a.addLines = { lines in for line in lines { chat.appendShown(id: line.id, user: line.user, text: line.text) } }
        a.pair = pair
        // the app is written on this Mac; Preview is started for it, and BuildPlace says where it goes once checked
        a.build = { title, brief in
            chat.build(title: title, brief: brief)
            if host.hasEmulatorCapability, !Emulator.shared.on { Emulator.shared.start() }
        }
        a.startAppMission = { mission in
            chat.build(title: mission.appTitle, brief: mission.buildBrief, previewOnly: true, missionRequest: mission.request)
        }
        a.placeKey = { id, key in
            // "Try again" is for the handset alone: the app is checked and stays where it is
            chat.alsoOnHandset(id, always: key == BuildPlace.Key.always.rawValue)
        }
        // A card's app opens on the handset that asked for it, or else in Preview.
        a.openApp = { name, phone in
            (phone.flatMap { host.tenants[$0] } ?? device)?.openOnPhone(name)
        }
        a.stopBuild = { id in
            if chat.builds.contains(where: { $0.id == id }) { chat.stopBuild(id) }
            else if let (phone, number) = DeviceCards.mission(id, in: tenants) { phone.stopMission(number) }
            else if let (phone, number) = DeviceCards.buildTask(id, in: tenants) { phone.cancelBuild(task: number) }
        }
        a.forgetBuilds = { chat.discardBuilds($0) }
        a.signIn = { chat.signIn() }
        a.signOut = { chat.signOut() }
        a.accountName = chat.account
        a.retryBuild = { id in
            if let b = chat.builds.first(where: { $0.id == id }) {
                return chat.build(title: b.title, brief: b.brief, asker: b.asker, previewOnly: b.previewOnly, replacing: id)
            }
            if chat.retryKept(id) { return true }
            if let (phone, number) = DeviceCards.mission(id, in: tenants) {
                phone.retryMission(number)
                return true
            }
            // what a device's agent built is asked for again here, in the chat
            guard let (phone, number) = DeviceCards.buildTask(id, in: tenants), let goal = phone.tasks[number]?["goal"] as? String else { return false }
            return chat.send("Try this build again with the original requirements.\n\(goal)")
        }
        a.pickModel = { id in host.pickChatModel(local: id == "local") }
        a.addModel = {
            if chat.status == .signIn, !localAnswers { chat.signIn() }
            else if device != nil { addingModel = true }
            else { pair() }
        }
        if chat.status == .signIn { a.fix = ChatGPTBrowser.fix(for: chat) }
        if localAnswers { a.fix = localWait?.fix }
        if localAnswers {
            // a mission's plan is ChatGPT's to make: one taken on waits for it. Someone signed out can sign in.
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
