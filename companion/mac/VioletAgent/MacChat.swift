// The one chat engine of this Mac. A chat belongs to no device: `MacChat.shared` holds the current chat of
// `ChatStore` (UnifiedChatStore.swift) and answers it with that chat's model, either ChatGPT through the signed-in
// Codex app server (on your ChatGPT plan) or Inkling on this Mac (MacLocalChat.swift). Lines typed in the window,
// typed in a phone's Agent app (`via: phone`) and spoken on a device (`appendHeard`) are all lines of that chat.
// It also writes and checks the apps a chat asks for; where a checked app goes is BuildPlace's one decision.
// (`forDevice` makes a second, windowless engine: the answerer of a phone that does not show the Mac's chats.)
import AppKit
import Combine
import SwiftUI

final class MacChat: ObservableObject {
    struct Line: Identifiable, Equatable, Codable {
        let id: String; let user: Bool; let text: String; let at: Date
        var proposal: String? = nil, brief: String? = nil
        var plan: [String]? = nil
        /// when it was first said, in a chat taken up again: words from another ChatGPT account are shown, never sent
        var saidAt: Date? = nil
        /// "mac", "phone" (typed in a phone's Agent app) or "voice" (spoken on a device); `from`: that device's key
        var via = "mac"
        var from: String? = nil
        /// the phone's own id for a line it typed
        var mid: String? = nil

        var saved: SavedLine { SavedLine(user: user, text: text, at: at, saidAt: saidAt) }
        var kept: ChatFile.Line {
            ChatFile.Line(id: id, user: user, text: text, at: at, via: via, from: from, mid: mid, proposal: proposal,
                          brief: brief, plan: plan, saidAt: saidAt)
        }
        init(id: String, user: Bool, text: String, at: Date, proposal: String? = nil, brief: String? = nil,
             plan: [String]? = nil, saidAt: Date? = nil, via: String = "mac", from: String? = nil, mid: String? = nil) {
            self.id = id; self.user = user; self.text = text; self.at = at
            self.proposal = proposal; self.brief = brief; self.plan = plan; self.saidAt = saidAt
            self.via = via; self.from = from; self.mid = mid
        }
        init(_ k: ChatFile.Line) {
            self.init(id: k.id, user: k.user, text: k.text, at: k.at, proposal: k.proposal, brief: k.brief, plan: k.plan,
                      saidAt: k.saidAt, via: k.via, from: k.from, mid: k.mid)
        }
    }
    enum Status: Equatable { case off, starting, signIn, ready, failed(String) }

    /// Made from the launch's own folders (the ones `HostModel.init` works out), never from `AppDelegate.shared`:
    /// the host model reads this chat while it is itself being made (`refreshLocalModels` asks whether ChatGPT is
    /// connected), and a `shared` that needed the host model then waited on its own start and ended the app at
    /// launch. scripts/test_singleton_start.py holds every singleton to this.
    static let shared: MacChat = {
        let support = AgentIsolation.effectiveSupportDirectory()
        return MacChat(codexHome: AgentIsolation.codexHome(support: support),
                       workspace: support.appendingPathComponent("mac-chat"), store: ChatStore.forSupport(support))
    }()

    /// the current chat's words; the store keeps them on disk, so quitting the app never loses them
    @Published private(set) var lines: [Line] = [] {
        didSet { itemsCache = nil; if lines != oldValue { keepLines() } }
    }
    /// The chats this engine answers (nil: the windowless answerer of one phone, which keeps nothing).
    let store: ChatStore?
    /// the chat whose lines these are
    private(set) var chatID: String?
    /// the lines are being loaded or cleared, not said: nothing is written
    private var loading = false

    private func keepLines() {
        guard let store, !loading else { return }
        if chatID == nil, !lines.isEmpty { _ = ensureChat() }
        if let chatID { store.setLines(lines.map(\.kept), chat: chatID) }
    }

    /// Who answers the next message here, as a chat keeps it.
    private var answering: ChatModelPick {
        if answersLocally { return .local }
        let route = choices.route(.typedChat)
        return ChatModelPick(kind: "chatgpt", model: route.model, effort: route.effort)
    }

    /// A line is about to be added: a chat nobody picked a model for keeps the one that answers it (ChatStore.fix).
    private func fixModel() {
        guard let store, let id = ensureChat(), store.file(id)?.model == nil else { return }
        store.fix(answering, chat: id)
    }

    /// The picker's ChatGPT model or thinking changed. Picked by the owner, it is this chat's from now on and a new
    /// chat's; put back in the picker for a chat taken up again (`applyModel`), it changes no chat's and not what a
    /// new chat starts on.
    func modelPicked() {
        if !applyingModel, !answersLocally, let store { store.setModel(answering) }
        choiceChanged()
    }
    /// a chat taken up again is putting its own model back in the picker
    private(set) var applyingModel = false

    /// A phone's line that waited here and will not be sent after all (the chat it was typed into is no longer the
    /// engine's): that phone is told, so its line is marked and can be sent again. `chat`: the chat it was for.
    var onDropped: ((_ chat: String, _ message: QueuedMessage) -> Void)?

    private func dropped(_ messages: [QueuedMessage]) {
        guard let chatID else { return }
        for message in messages where message.mid != nil && message.via == "phone" { onDropped?(chatID, message) }
    }

    /// The apps that waited in the version before this one wait again, in a chat of their own (ChatStore).
    func takeEarlierBuilds(previewKey: String?) {
        guard let store, store.takeEarlierBuilds(previewKey: previewKey) else { return }
        restoreWaitingBuilds()
    }
    /// the ChatGPT account this Mac is signed in with (its email), once ChatGPT has started
    @Published private(set) var account: String?
    /// what was said in this chat, for a Codex that has not heard it: an earlier chat taken up again, or this one
    /// after its Codex ended
    private var transcript: [SavedLine] = []
    // Only retain explicit image selections for the last send in this session.
    // Never reconstruct file permissions from message text or archived conversations.
    private var lastImages: (id: String, paths: [String])?
    func retryImages(for id: String) -> [String] {
        guard let lastImages, lastImages.id == id else { return [] }
        return lastImages.paths
    }
    /// the Codex that runs now has heard it
    private var told = false
    @Published private(set) var streaming: String?
    @Published private(set) var thinking: Date?
    var activityStarted: Date? {
        guard thinking != nil || streaming != nil else { return nil }
        return turn.began ?? thinking
    }
    @Published private(set) var activity = "Thinking"
    @Published private(set) var activitySteps: [String] = []
    @Published private(set) var activePlan: [Codex.PlanItem] = []
    private func reportActivity(_ event: String) {
        guard listener == nil, turn.active, streaming?.isEmpty != false, event != "idle" else { return }
        if thinking == nil { thinking = Date() }
        let next = AgentActivity.summary(event, fallback: "Thinking")
        if next != activity {
            if activity != "Thinking" { activitySteps.append(activity) }
            activity = next
        }
    }
    @Published private(set) var status: Status = .off
    /// The sign-in opened from here: open in the browser, or ended without signing in.
    enum SignInPhase: Equatable { case idle, waiting, failed }
    @Published private(set) var signInPhase: SignInPhase = .idle
    /// why the last sign-in ended without signing in, in a plain sentence
    @Published private(set) var signInProblem: String?
    /// ChatGPT made up for previews and tests: nothing is started and no browser opens
    private let fixture = ChatGPTFixture.from(ProcessInfo.processInfo.environment)
    @Published var queued: [QueuedMessage] = []
    /// the line whose stream just ended, so it takes the streamed words' place without a transition
    @Published private(set) var settledID: String?

    /// The reply being written and the queue behind it: on until both end, whatever ends them (`endTurn`).
    @Published private(set) var turn = ChatTurn()
    var inTurn: Bool { turn.active || localTurn }
    /// a turn ended and none followed it
    var onTurnEnded: () -> Void = {}
    /// what went wrong with the last message, or another model that answered it, in one sentence
    @Published private(set) var problem: String?
    /// one more for each message sent here that ended without an answer
    @Published private(set) var failures = 0
    /// why the last turn failed, when ChatGPT said so
    private(set) var lastFailure: ModelFailure?
    /// the model this chat's Codex is too old for, though the account's list has it
    @Published private(set) var needsNewChatFor: String?

    private var choices: ModelChoices { AppDelegate.shared.modelChoices }
    /// the model and thinking of the next message, read when it goes
    private var route: ModelRoute { choices.route(.typedChat) }

    /// What the menu shows for ChatGPT here, and whether a message may go.
    var decision: ModelDecision {
        choices.decision(.codex) {
            $0.path = .typedChat
            $0.signedIn = status == .signIn ? false : (status == .ready ? true : nil)
            $0.needsNewChatFor = needsNewChatFor
            $0.answering = turn.route
        }
    }

    /// A new choice was made: it answers from the next message on, and what waited for one goes.
    func choiceChanged() {
        problem = nil
        turn.release()
        if status == .ready, !inTurn { sayWaiting() }
        sendNext()
    }

    /// Inkling is writing a reply here (the local route's own turn; ChatGPT's is `turn`)
    @Published private(set) var localTurn = false
    private var localRequest: LocalChatRequest?
    private var localAsked: UUID?
    /// the message Inkling is answering asked for an app in plain words (LocalBuildAsk)
    private var localAsk = false
    private var localShown = Date.distantPast

    private let codexHome: URL
    private let workspace: URL
    private var codex: Codex?
    /// said before ChatGPT was ready
    private var waiting: [QueuedMessage] = []
    /// Codex ended by itself after it had answered here: the next message starts it again
    private(set) var stopped = false
    /// the last whole message of a reply someone else shows
    private var asked: String?
    private var partial: [String: String] = [:]
    /// the answer being streamed, and the one flush owed to the window for it
    private var streamItem: String?
    private var streamFlush = StreamCoalescer()
    private var turnTools: Set<String> = []
    /// the apps this turn's tools built or installed in Preview
    private var turnApps: Set<String> = []
    static let previewAppTools: Set<String> = ["emulator_apps_build", "emulator_apps_install", "emulator_apps_hotswap"]
    /// who asked for the reply being written: a build it proposes or makes goes where BuildPlace says for them
    private var turnAsker: BuildPlace.Asker = .mac
    private var planningMission = false
    private var turnLineIDs: [String] = []
    private var signingIn: ChatGPTSignIn?
    /// someone else shows the answer (the preview): the words so far, then the whole answer
    private var listener: Listener?
    typealias Listener = (_ partial: String?, _ final: String?, _ failed: Bool) -> Void

    static let instructions = """
    You are Violet, the agent of the Violet phone (VioletOS, an open phone system on seL4). You are talking in the \
    Violet app on the user's Mac. Answer in a few plain sentences, as you would say them aloud: no headings, no \
    tables, no markdown. Think it through before you answer: a good answer matters more than a fast one.

    \(ChatLock.instruction) \(ChatLock.commands)

    For a new app conversation, start by asking what the user would like to make. Ask one question at a time. \
    Work out the title together, choose a project folder automatically, and only propose a build once the idea is clear. \
    For a selected mission, stay with the chosen issue and start working here. Never offer a second catalog, \
    a copyable prompt, or a handoff to another agent. For OS and security missions use update_plan first, \
    then begin the first feasible step in Preview. Explain any blocker and what is needed to continue. \
    Never propose a standalone app for an OS or security mission.

    Building apps: the app shows a card with a Build button only for a line of exactly this form, as the last line \
    of your answer: BUILD: <short app name> | <one sentence: what it does and how it is used>. Without that line \
    there is no button, so never say "tap Build" or offer to build without it. Write it ONLY when you are proposing \
    an app that has not been built or installed yet: when you propose a new app for their phone (one screen, what a \
    tap does), when they change what an app you proposed should be (with the new description), when they ask you to \
    build one and you have not built or installed it with tools in this turn. \
    NEVER write a BUILD: line when you already built, installed, or hot-swapped the app in the same turn using \
    tools (`emulator_apps_build`, `emulator_apps_install`, `emulator_os_build_app`, `emulator_apps_hotswap`, etc.) \
    — the app is already built or installed, so a Build button would be redundant. Do not write it in answers that \
    only discuss, ask or chat, and never explain the line. The app builds on their phone or on the VioletOS \
    emulator, so never say you cannot build.

    For multi-step work, use update_plan before starting and update the active step as you go.
    Report each milestone in everyday language.
    Keep command lines, tool identifiers and raw return values out of progress messages.
    Run probes outside the visible app. Never draw debug output or Rust Result strings on a Preview screen.
    Launch the user interface only when it is ready, then verify it with a screenshot.
    Use the current Studio controls, system fonts, grouped rows and shared back control in generated apps.
    Plans: when you plan work with them (a mission that is not an app, or when they ask how something would be \
    done), end with one line of this form, which the app shows as a plan: PLAN: <step> | <step> | <step> (three to \
    seven short steps, each a few words, in the order you would do them). Never both a BUILD and a PLAN line. \
    Be warm and direct.

    Emulator & OS control: you have direct typed tools (`emulator_status`, `emulator_os_build_app`, \
    `emulator_apps_build`, `emulator_apps_install`, `emulator_apps_hotswap`, `emulator_apps_rollback`, \
    `emulator_apps_list`, `emulator_apps_launch`, `emulator_apps_uninstall`, `emulator_screenshot`, \
    `emulator_input_tap`, `emulator_input_swipe`, `emulator_input_home`, `emulator_input_text`, \
    `emulator_input_key`, `emulator_input_multitouch`, `emulator_power_key`, `emulator_power_wake`, \
    `emulator_accel`, `emulator_shm_stats`, `emulator_logs`, `emulator_os_patch_initfs`, `emulator_os_reset`, \
    `emulator_reboot`) to inspect, drive, and modify the live VioletOS Preview emulator without touching the signed \
    `.app` bundle. Always prototype and visually verify app and OS edits in the live Preview emulator first \
    (even when paired with a physical Violet phone), and never silently push unverified or unrequested changes to \
    physical hardware. When `emulator_status` reports `canModifyOS: true` (`repoPath`, covering either a local \
    checkout or writable `os-workspace`), edit built-in OS apps such as `apps/open/home` and use \
    `emulator_os_build_app` (which builds the app and hot-swaps it live in RAM via VHSP when available, or patches \
    `initfs.cpio` + reboots otherwise) or `emulator_apps_hotswap`, then verify visually with `emulator_screenshot`. \
    For workspace user apps, use `emulator_apps_build` and `emulator_apps_install` (with `launch: true` when testing \
    on screen). Whenever you already built, installed, or hot-swapped an app with these tools in this turn, do not \
    emit a `BUILD:` line.
    """
    /// Build/install/deploy tools that suppress any redundant trailing `BUILD:` proposal card in the same turn.
    static var buildInstallTools: Set<String> { MacChatProposalPolicy.buildInstallTools }

    static func shouldSuppressProposal(forInvokedTools tools: Set<String>) -> Bool {
        MacChatProposalPolicy.shouldSuppressProposal(forInvokedTools: tools)
    }

    /// The answer without its build line, and the app it proposes, if any.
    /// When `suppressProposal` is true, any `BUILD:` line is still stripped from `text` and `proposal` is always `nil`.
    static func split(_ text: String, suppressProposal: Bool = false) -> (text: String, proposal: (title: String, brief: String)?) {
        MacChatProposalPolicy.split(text, suppressProposal: suppressProposal)
    }

    /// Convenience overload that suppresses proposals automatically when `invokedTools` contains a build/install tool.
    static func split(_ text: String, invokedTools: Set<String>) -> (text: String, proposal: (title: String, brief: String)?) {
        MacChatProposalPolicy.split(text, invokedTools: invokedTools)
    }

    /// The plan an answer ends with (its PLAN line), if any.
    static func plan(_ text: String) -> [String]? {
        guard let line = text.split(separator: "\n").last(where: { $0.trimmingCharacters(in: .whitespaces).uppercased().hasPrefix("PLAN:") }) else { return nil }
        let steps = line.trimmingCharacters(in: .whitespaces).dropFirst(5).split(separator: "|")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return steps.isEmpty ? nil : steps
    }

    /// A device's own chat (a paired phone's, or Preview's): its words and its ChatGPT thread are kept in the
    /// device's folder, and the apps it writes are built where every app written on this Mac is
    /// (AgentIsolation.macBuildsDirectory), because the check refuses a folder inside `phones/`.
    static func forDevice(codexHome: URL, deviceSupport: URL, appSupport: URL) -> MacChat {
        MacChat(codexHome: codexHome, workspace: deviceSupport.appendingPathComponent("typed-chat"),
                builds: AgentIsolation.macBuildsDirectory(support: appSupport))
    }

    /// The device was unpaired: what its typed chat kept of the owner's files goes (the added files, the
    /// screenshots, the temporary files).
    static func forgetDevice(deviceSupport: URL) {
        ChatFolders(chat: deviceSupport.appendingPathComponent("typed-chat"), work: nil).clear()
    }

    /// `builds`: where each build's folder is made (nil: `mac-builds` beside the workspace, which is the app's own
    /// when the workspace lies directly in the app's folder).
    init(codexHome: URL, workspace: URL, builds: URL? = nil, store: ChatStore? = nil) {
        self.codexHome = codexHome
        self.workspace = workspace
        self.store = store
        self.buildsFolder = builds ?? AgentIsolation.macBuildsDirectory(support: workspace.deletingLastPathComponent())
        // the chat that was current when the app last quit: its words again, and ChatGPT hears them with the next message
        take(store?.current)
        restoreWaitingBuilds()
    }

    /// The engine holds this chat now: its words stand, and the next message carries them to the model.
    private func take(_ chat: ChatFile?) {
        loading = true
        chatID = chat?.id
        lines = (chat?.lines ?? []).map(Line.init)
        transcript = lines.map(\.saved)
        loading = false
    }

    /// The chat this engine holds, made in the store when there is none yet (nil: the windowless answerer of one
    /// phone, which keeps nothing there).
    private func ensureChat() -> String? {
        guard let store else { return nil }
        if chatID == nil { chatID = store.currentID ?? store.newChat() }
        return chatID
    }

    /// The folder of this chat's own files: `chats/<id>/`, one for each chat for as long as it is, so a chat taken
    /// up again has its files back and no chat can read another's. (The windowless answerer of one phone keeps its
    /// files in its own folder.)
    var chatFolder: URL { ensureChat().flatMap { store?.folder(of: $0) } ?? workspace }

    /// The files added to this chat's messages, as copies in its own folder: all its ChatGPT can read of them.
    private var files: ChatFiles { ChatFiles(folder: ChatFolders(chat: chatFolder, work: nil).attachments) }

    /// Copies what the owner added to a message into the chat's folder: the message names the copies.
    func attach(_ urls: [URL]) -> Result<[URL], ChatFiles.Failure> { files.add(urls) }

    /// How files added to a message reach this chat: copied into its folder for ChatGPT, which reads nothing else;
    /// nil while Inkling answers, which reads words only.
    var attachFiles: (([URL]) -> Result<[URL], ChatFiles.Failure>)? {
        answersLocally ? nil : { [weak self] in self?.attach($0) ?? .failure(.folder) }
    }

    /// The message did not go after all: its copies are not kept.
    func discard(_ copies: [URL]) { files.remove(copies) }

    /// Starts the ChatGPT thread (once); what was said meanwhile goes when it is ready.
    func start() {
        switch status {
        case .starting, .ready: return
        default: break
        }
        if let fixture {
            switch fixture {
            case .signedIn: account = "you@example.com"; status = .ready
            case .missing: status = .failed("Codex isn’t on this Mac, so ChatGPT can’t answer here.")
            default: if status != .ready { account = nil; status = .signIn }
            }
            return
        }
        guard let binary = Codex.lockedBinary() else {
            let why = "Codex isn’t on this Mac, so ChatGPT can’t answer here."
            stopped = false
            status = .failed(why)
            giveBackWaiting()
            endTurn(.startFailed, saying: why, failed: true)
            return
        }
        let login = CodexLogin(home: codexHome, binary: binary)
        try? login.prepare()
        let localRepo: URL? = AppDelegate.shared.effectiveLocalRepo ?? Emulator.shared.osWorkspaceURL
        // ChatGPT reads only its own folder here and the files added to a message (ChatLock.swift): the VioletOS
        // source it works on, or with none a folder of its own, never the saved chats beside it. Its folders are this
        // chat's: another chat's files are not among them (a thread is started anew for each chat)
        let folders = ChatFolders(chat: chatFolder, work: localRepo)
        // the app's own folder, every chat's records and files, and the sign-in stay closed to it, wherever a
        // developer keeps them (only this chat's three folders are opened again)
        let closed = [Emulator.shared.supportDirectory, codexHome] + (store?.chatsFolder.map { [$0] } ?? [])
        guard (try? folders.prepare()) != nil, ChatLock.separable(folders, closed: closed) else {
            stopped = false
            status = .failed(ChatLock.failure)
            giveBackWaiting()
            endTurn(.startFailed, saying: ChatLock.failure, failed: true)
            return
        }
        // the model and thinking level of the picker go with every turn (`say`), on the standard tier: a real answer,
        // not an instant one
        let first = route
        let c = Codex("chat", workspace: folders.work, instructions: Self.instructions, tools: CapabilityCatalog.codexTools(for: .macChat), effort: first.effort, fast: false, lock: .chat(folders, closed: closed))
        c.onLog = { AppDelegate.shared.log($0) }
        c.onActivity = { [weak self, weak c] event in
            guard let self, self.codex === c else { return }
            self.reportActivity(event)
        }
        c.onPlan = { [weak self, weak c] plan in
            guard let self, self.codex === c, self.turn.active, self.listener == nil else { return }
            self.activePlan = plan
            if self.thinking == nil && self.streaming == nil { self.thinking = Date() }
        }
        c.onProgress = { [weak self, weak c] event in
            guard let self, self.codex === c else { return }
            self.reportActivity(event)
        }
        c.onTool = { [weak self] name, args, done in
            self?.recordTurnTool(name, app: args["name"] as? String)
            self?.reportActivity("calling " + name)
            Task {
                let context = await MainActor.run { () -> CapabilityExecutionContext in
                    let host = AppDelegate.shared
                    return CapabilityExecutionContext(
                        caller: .macChat,
                        supportDirectory: Emulator.shared.supportDirectory,
                        activeWorkspace: MacLocalBuildSteps.ready(folders.scratch.appendingPathComponent("mod-workspace"))
                            ? folders.scratch.appendingPathComponent("mod-workspace") : host.emulatorTenant?.workspace,
                        localRepo: host.effectiveLocalRepo ?? localRepo,
                        activePhoneKey: host.emulatorPhone?.key,
                        isEmulatorTarget: true,
                        // where this chat can look at them
                        screenshotDirectory: folders.screenshots,
                        ownFolders: [folders.work, folders.attachments, folders.scratch]
                    )
                }
                let result = await Emulator.shared.coordinator.executeCodexTool(
                    name: name,
                    arguments: args,
                    context: context
                )
                await MainActor.run {
                    done(result)
                }
            }
        }
        c.modelPerTurn = true
        c.use(model: first.model)
        c.onReroute = { [weak self] from, to in
            guard let self, self.codex === c else { return }
            self.problem = ModelFailure.rerouteSentence(from: from, to: to)
        }
        c.onDelta = { [weak self] item, delta in
            guard let self, self.codex === c else { return }
            self.partial[item, default: ""] += delta
            self.streamItem = item
            // the words arrive a few characters at a time: they reach the window at most every 80 ms, as they stand then
            guard self.streamFlush.changed() else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + StreamCoalescer.interval) { [weak self] in
                guard let self else { return }
                // ChatGPT was replaced meanwhile: this flush is void, and the next words ask for their own
                guard self.codex === c else { self.streamFlush.finish(); return }
                self.flushStream()
            }
        }
        c.onMessage = { [weak self] item, text in
            guard let self, self.codex === c else { return }
            // the whole message is here: it stands at once, and a flush still owed has nothing to add
            self.partial.removeValue(forKey: item)
            self.streamFlush.finish()
            let suppressProposal = self.planningMission || Self.shouldSuppressProposal(forInvokedTools: self.turnTools)
            if self.listener != nil {
                // the whole answer goes when the turn ends: a message before a tool call is not the last one
                self.asked = suppressProposal ? Self.split(text, suppressProposal: true).text : text
                return
            }
            self.settledID = item
            self.streaming = nil
            self.thinking = nil
            self.activity = "Thinking"
            // A completed message normally precedes turn/completed by a few milliseconds.
            // Only show another indicator if the same turn actually keeps working.
            let began = self.turn.began
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.28) { [weak self] in
                guard let self, self.turn.active, self.turn.began == began, self.settledID == item,
                      self.thinking == nil, self.streaming == nil, self.listener == nil else { return }
                self.thinking = Date()
            }
            let (said, proposal) = Self.split(text, suppressProposal: suppressProposal)
            self.turnLineIDs.append(item)
            self.transcript.append(SavedLine(user: false, text: said, at: Date()))
            // asked from a phone, where no card has a Build key: the build starts at once, for that phone
            if let proposal, case .handset = self.turnAsker {
                self.lines.append(Line(id: item, user: false, text: said, at: Date()))
                self.build(title: proposal.title, brief: proposal.brief, asker: self.turnAsker)
                return
            }
            self.lines.append(Line(id: item, user: false, text: said, at: Date(), proposal: proposal?.title, brief: proposal?.brief,
                                   plan: proposal == nil ? Self.plan(text) : nil))
        }
        c.onTurnEnd = { [weak self] ok in
            guard let self, self.codex === c else { return }
            if !ok, let failure = c.turnFailure { self.turnFailed(ModelFailure(codexErrorInfo: failure.info), client: c.clientVersion) }
            else { self.endTurn(.finished, saying: ok ? "" : "ChatGPT didn’t finish that answer.") }
        }
        c.onStop = { [weak self] in
            guard let self, self.codex === c else { return }
            self.codex = nil
            // it stays true through a restart that fails: the next message tries once more
            if self.status == .ready { self.stopped = true }
            let why = self.stopped ? "ChatGPT stopped on this Mac. Send again to restart it." : "ChatGPT couldn’t start on this Mac."
            if self.status == .ready || self.status == .starting {
                self.status = .failed(why)
                self.giveBackWaiting()
            }
            self.endTurn(.stopped, saying: why, failed: true)
        }
        codex = c
        told = false
        status = .starting
        let launchCodex = {
            c.start(login: login, account: { [weak self, weak c] signedIn in
                guard let self, let c, self.codex === c else { return }
                if !signedIn { self.status = .signIn; self.account = nil } else { self.account = c.accountEmail }
            }, ready: { [weak self] error in
                guard let self, self.codex === c else { return }
                if let error {
                    if self.status != .signIn {
                        self.status = .failed(error)
                        self.giveBackWaiting()
                    }
                    self.codex = nil
                    c.stop()
                    self.endTurn(.startFailed, saying: self.status == .signIn ? "Sign in to ChatGPT first: the model menu has Sign in."
                                 : error == ChatLock.failure ? error : "ChatGPT couldn’t start here: \(error)", failed: true)
                    return
                }
                self.status = .ready
                AppDelegate.shared.chatGPTConnected(ChatGPTAccount(email: c.accountEmail, workspace: c.accountWorkspace), client: c.clientVersion)
                self.sayWaiting()
                self.sendNext()
            })
        }
        if let localRepo,
           localRepo.standardizedFileURL == Emulator.shared.osWorkspaceURL?.standardizedFileURL {
            DispatchQueue.global(qos: .userInitiated).async { [weak self, weak c] in
                _ = try? HermeticToolchain.shared.osWorkspace.ensureSeeded()
                if !FileManager.default.fileExists(atPath: localRepo.path) {
                    try? FileManager.default.createDirectory(at: localRepo, withIntermediateDirectories: true)
                }
                DispatchQueue.main.async {
                    guard let self, let c, self.codex === c else { return }
                    launchCodex()
                }
            }
        } else {
            launchCodex()
        }
    }

    /// `app`: the app a build or install tool named, kept for where it goes when the turn ends (`placeToolBuilds`).
    func recordTurnTool(_ name: String, app: String? = nil) {
        turnTools.insert(name)
        if let app, !app.isEmpty, Self.previewAppTools.contains(name) { turnApps.insert(app) }
        guard Self.shouldSuppressProposal(forInvokedTools: turnTools), !turnLineIDs.isEmpty else { return }
        let ids = Set(turnLineIDs)
        for i in lines.indices where ids.contains(lines[i].id) && lines[i].proposal != nil {
            lines[i].proposal = nil
            lines[i].brief = nil
        }
    }

    /// What was said before ChatGPT was ready, now that it is, on the choice in force now.
    private func sayWaiting() {
        guard !waiting.isEmpty else { return }
        let said = waiting
        waiting = []
        if let why = decision.refusal {
            // what was typed here goes with the next choice; someone else's question is answered with the refusal
            waiting = said
            return endTurn(.failed(.modelUnavailable), saying: why, failed: true)
        }
        turn.begin(route, again: true)
        for message in said { say(message) }
    }

    /// Starts the turn (or adds to it) with the model and thinking it was begun on.
    private func deliver(_ message: QueuedMessage) {
        lastFailure = nil
        turn.begin(route)
        if message.missionContext != nil {
            planningMission = true
            activity = "Planning"
        }
        if status == .ready, codex != nil { say(message) }
        else { waiting.append(message); start() }
    }

    private func say(_ message: QueuedMessage) {
        let text = message.text
        guard let codex, let route = turn.route else { return }
        codex.use(model: route.model)
        codex.effort = route.effort
        // ChatGPT gets what was said before with the first message a Codex takes, but never what was said under
        // another account
        let before = told ? "" : transcript.filter { choices.mayShare($0.said) }
            .map { ($0.user ? "Me: " : "You: ") + $0.text }.joined(separator: "\n")
        told = true
        transcript.append(SavedLine(user: true, text: text, at: Date()))
        let input = message.missionContext.map { text + "\n\n" + $0 } ?? text
        codex.say(before.isEmpty ? input : "Earlier in this chat:\n\(before)\n\nNow: \(input)", images: message.images) { [weak self, weak codex] in
            // the reply it was added to had just ended: it is asked again as a turn of its own, on the choice in force
            guard let self, let codex, self.codex === codex else { return }
            self.transcript.removeLast { $0.user && $0.text == text }
            self.takeBack([message])
            self.sendNext()
        }
    }

    /// Words ChatGPT did not get wait at the front of the line, not in the chat as if they had been sent.
    private func takeBack(_ messages: [QueuedMessage]) {
        for message in messages { lines.removeLast { $0.user && $0.text == message.text } }
        var unsent = messages
        for index in unsent.indices { unsent[index].takenBack = true }
        queued.insert(contentsOf: unsent, at: queued.prefix(while: \.takenBack).count)
    }

    /// The streamed words as they stand now, shown (the flush `onDelta` asked for).
    private func flushStream() {
        guard streamFlush.fire(), let item = streamItem, let words = partial[item] else { return }
        // the build line is for the app, not for reading: it never shows while the answer streams
        let shown = MacChatProposalPolicy.streamingText(words)
        if let listener { listener(shown, nil, false); return }
        guard !shown.isEmpty else { return }
        thinking = nil
        streaming = shown
    }

    /// The only way a turn ends: its listener hears, what was streamed is kept, and the queue goes on or is held.
    private func endTurn(_ why: ChatTurn.End, saying: String = "", failed: Bool = false) {
        // Keep the live plan after settlement even if the model omitted its final PLAN line.
        if planningMission, !activePlan.isEmpty, let id = turnLineIDs.last,
           let last = lines.indices.last, lines[last].id == id, lines[last].plan == nil,
           !lines.suffix(turnLineIDs.count).contains(where: { $0.plan != nil }) {
            lines[last].plan = activePlan.map(\.step)
        }
        planningMission = false
        turnTools.removeAll()
        if why == .finished, listener == nil { placeToolBuilds() } else { turnApps.removeAll() }
        activity = "Thinking"
        activitySteps = []
        activePlan = []
        turnLineIDs.removeAll()
        // a stream that ends without its message keeps what came, to the last word (not only what was shown)
        let owed = streamFlush.pending ? streamItem.flatMap { partial[$0] }.map { Self.split($0).text } : nil
        let words = partial.values.first, left = listener == nil ? owed ?? streaming : streaming
        let heard = listener, whole = asked, began = turn.began
        streamFlush.finish()
        streamItem = nil
        partial = [:]
        asked = nil
        listener = nil
        thinking = nil
        streaming = nil
        guard turn.active || heard != nil else { return }
        let next = turn.end(why, queued: !queued.isEmpty)
        if let heard {
            // answered, or told that it failed: either way the question does not go again later
            waiting = []
            let final = failed ? saying : whole ?? words ?? saying
            if !failed { transcript.append(SavedLine(user: false, text: final, at: Date())) }
            // a failure never passes for the answer
            heard(nil, final, failed)
        } else {
            if failed || !saying.isEmpty { failures += 1 }
            if let left, why != .newChat {
                // words cut off belong to the account that was asked, also when another one's chat is what cut them
                let line = Line(id: UUID().uuidString, user: false, text: left, at: Date(), saidAt: began)
                transcript.append(line.saved)
                lines.append(line)
            }
        }
        if next == .sendNext { sendNext() }
        if !turn.active { onTurnEnded() }
    }

    private func turnFailed(_ why: ModelFailure, client: String?) {
        lastFailure = why
        let asked = turn.route ?? route
        var said = why.sentence(model: asked.model, effort: asked.effort)
        if choices.refused(why, route: asked, client: client) {
            needsNewChatFor = asked.model
            said = ModelFailure.newChatSentence(asked.model)
        }
        if why == .loginRequired {
            let old = codex
            codex = nil
            old?.stop()
            account = nil
            status = .signIn
        }
        problem = decision.notice(said)
        endTurn(.failed(why), saying: said, failed: true)
    }

    /// An answer from ChatGPT shown by someone else (the preview, a phone); nothing is added to this chat's lines.
    /// It starts a turn of its own: callers wait for `inTurn` to end.
    func ask(_ text: String, _ update: @escaping Listener) {
        if let why = decision.refusal { return update(nil, why, true) }
        problem = nil
        listener = update
        deliver(QueuedMessage(text: text))
    }

    /// whether ChatGPT can answer here (Codex is on this Mac)
    static var available: Bool {
        if let fixture = ChatGPTFixture.from(ProcessInfo.processInfo.environment) { return fixture != .missing }
        return Codex.cloudBinary() != nil
    }

    /// False when it may not go now: why stands under the composer, and the caller keeps the words.
    @discardableResult
    func send(_ text: String, images: [String] = [], via: String = "mac", from: String? = nil, mid: String? = nil) -> Bool {
        send(QueuedMessage(text: text.trimmingCharacters(in: .whitespacesAndNewlines), images: images, via: via, from: from, mid: mid))
    }

    /// The ids of the phone lines that wait in line here (they are not lines of the chat yet).
    var waitingMids: Set<String> { Set((queued + waiting).compactMap(\.mid)) }

    private func asker(of message: QueuedMessage) -> BuildPlace.Asker {
        guard message.via == "phone", let key = message.from, places?.isHandset(key) == true else { return .mac }
        return .handset(key)
    }

    @discardableResult
    func send(_ message: QueuedMessage) -> Bool {
        let text = message.text, images = message.images
        guard !text.isEmpty else { return false }
        if answersLocally {
            // Inkling on this Mac reads words only: a message with a picture stays in the composer, and why is said
            guard images.isEmpty else { problem = MacLocalChatCopy.wordsOnly; return false }
            // a mission's plan is ChatGPT's to make: Inkling would only talk about it, under the mission's banner
            guard message.missionContext == nil else { problem = MacLocalChatCopy.needsChatGPT; return false }
            return sendLocal(message)
        }
        guard decision.canSend else { return false }
        problem = nil
        choices.clearNotice()
        turn.release()
        // the reply being written is on another model, or is someone else's: this waits for its end
        if inTurn, listener != nil || !turn.canSteer(route) {
            queued.append(message)
            return true
        }
        // always after what stands (a chat taken up again is dated from the moment it was)
        let at = max(Date(), (lines.last?.at ?? .distantPast).addingTimeInterval(0.001))
        let line = Line(id: UUID().uuidString, user: true, text: text, at: at, via: message.via, from: message.from, mid: message.mid)
        fixModel()
        lastImages = images.isEmpty ? nil : (line.id, images)
        turnAsker = asker(of: message)
        lines.append(line)
        thinking = Date()
        deliver(message)
        return true
    }

    // MARK: answered by Inkling on this Mac

    /// What the host tells this chat about the local model. Nil (a phone's own typed chat, a test of ChatGPT):
    /// ChatGPT alone answers.
    struct LocalRoute {
        /// Inkling answers the next message (MacLocalChatRule)
        var answers: () -> Bool
        /// where the Inkling server listens
        var port: () -> Int
    }
    var local: LocalRoute?
    var answersLocally: Bool { local?.answers() == true }
    /// ChatGPT cannot answer here now: signed out, or not on this Mac at all
    var chatGPTNotConnected: Bool { status == .signIn || !Self.available }

    private func sendLocal(_ message: QueuedMessage) -> Bool {
        let text = message.text
        problem = nil
        if localTurn {
            queued.append(QueuedMessage(text: text, via: message.via, from: message.from, mid: message.mid))
            return true
        }
        let at = max(Date(), (lines.last?.at ?? .distantPast).addingTimeInterval(0.001))
        turnAsker = asker(of: message)
        // a plain "make me a … app" gets its card whatever Inkling answers
        let ask = LocalBuildAsk.proposal(in: text)
        localAsk = ask != nil
        var line = Line(id: UUID().uuidString, user: true, text: text, at: at, via: message.via, from: message.from, mid: message.mid)
        if let ask {
            if case .mac = turnAsker { line.proposal = ask.title; line.brief = ask.brief }
        }
        fixModel()
        lines.append(line)
        if let ask, case .handset = turnAsker { build(title: ask.title, brief: ask.brief, asker: turnAsker) }
        transcript.append(SavedLine(user: true, text: text, at: at))
        thinking = Date()
        localTurn = true
        let asked = UUID()
        localAsked = asked
        localShown = .distantPast
        // the whole chat goes along, as far as it fits (LocalChatHistory): the same words this window shows
        let request = LocalChatRequest(
            port: local?.port() ?? 8080,
            turns: lines.map { LocalChatHistory.Turn(user: $0.user, text: $0.text) },
            warmingVoice: { VoiceChat.shared.availability == .warming },
            onDelta: { [weak self] words in
                guard let self, self.localAsked == asked else { return }
                // the words reach the window at most every 80 ms; the whole reply stands when it ends
                let now = Date()
                guard now.timeIntervalSince(self.localShown) >= StreamCoalescer.interval else { return }
                self.localShown = now
                self.thinking = nil
                self.streaming = words
            },
            onEnd: { [weak self] result in
                guard let self, self.localAsked == asked else { return }
                self.localEnded(result)
            })
        localRequest = request
        request.start()
        return true
    }

    private func localEnded(_ result: Result<String, LocalChatRequest.Failure>) {
        let came = localRequest?.words.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        endLocalTurn()
        switch result {
        case .success(let whole):
            let id = UUID().uuidString
            settledID = id
            // its BUILD line makes a card like ChatGPT's (not a second one under a message that already has its own)
            let (said, proposal) = Self.split(whole, suppressProposal: localAsk)
            transcript.append(SavedLine(user: false, text: said, at: Date()))
            if let proposal, case .handset = turnAsker {
                lines.append(Line(id: id, user: false, text: said, at: Date()))
                build(title: proposal.title, brief: proposal.brief, asker: turnAsker)
            } else {
                lines.append(Line(id: id, user: false, text: said, at: Date(), proposal: proposal?.title, brief: proposal?.brief))
            }
            // what waited behind it goes next, one at a time
            if !queued.isEmpty, answersLocally { _ = sendLocal(queued.removeFirst()) }
        case .failure(let failure):
            // what had come stays, and one plain sentence says why it ended; what waits in line stays there
            keepLocalWords(came)
            problem = MacLocalChatCopy.sentence(failure, macTooSmall: AppDelegate.shared.onboarding.tooSmallForLocal)
            failures += 1
            AppDelegate.shared.log("local chat on this Mac failed: \(failure)")
        }
        if !inTurn { onTurnEnded() }
    }

    /// A reply from Inkling is being written, and Stop would end it.
    var canStopReply: Bool { localTurn }

    /// Stop: the reply ends where it is, its words so far stay in the chat, and nothing is said about a failure.
    func stopReply() {
        guard let request = localRequest else { return }
        request.cancel()
        let came = request.words.trimmingCharacters(in: .whitespacesAndNewlines)
        endLocalTurn()
        keepLocalWords(came)
        if !inTurn { onTurnEnded() }
    }

    /// A new chat: the reply ends and nothing of it is kept.
    private func dropLocalReply() {
        localRequest?.cancel()
        endLocalTurn()
    }

    private func endLocalTurn() {
        localRequest = nil
        localAsked = nil
        localTurn = false
        thinking = nil
        streaming = nil
    }

    private func keepLocalWords(_ words: String) {
        guard !words.isEmpty else { return }
        let line = Line(id: UUID().uuidString, user: false, text: words, at: Date())
        transcript.append(line.saved)
        lines.append(line)
    }

    /// Whether the composer may send now, and what to say when not.
    var composer: (canCompose: Bool, hint: String) {
        let now: ChatSendRouter.MacProviderStatus
        switch status {
        case .off: now = Self.available ? .off : .unavailable
        case .starting: now = .starting
        case .signIn: now = .signIn
        case .ready: now = .ready
        case .failed(let why): now = stopped ? .stopped : .failed(why)
        }
        let ready = ChatSendRouter.macReadiness(for: now)
        if ready.canCompose, let why = decision.refusal { return (false, why) }
        return ready
    }

    /// Cmd-Return: after the answer being written
    func queue(_ text: String, images: [String] = []) {
        queue(QueuedMessage(text: text.trimmingCharacters(in: .whitespacesAndNewlines), images: images))
    }

    private func queue(_ message: QueuedMessage) {
        guard !message.text.isEmpty else { return }
        // Inkling on this Mac reads words only. What is queued has left the composer, so its words go and the
        // picture is said to be left out.
        let pictures = answersLocally && !message.images.isEmpty
        let message = pictures ? QueuedMessage(text: message.text) : message
        if inTurn || !send(message) { queued.append(message) }
        if pictures { problem = MacLocalChatCopy.pictureLeftOut }
    }

    func sendNow(_ id: UUID) {
        guard let i = queued.firstIndex(where: { $0.id == id }) else { return }
        if answersLocally {
            // one reply at a time: it goes now, or stays first in line
            if !localTurn { _ = sendLocal(queued.remove(at: i)) } else if i != 0 { queued.insert(queued.remove(at: i), at: 0) }
            return
        }
        guard decision.canSend else { return }
        turn.release()
        let message = queued.remove(at: i)
        if inTurn, listener != nil || !turn.canSteer(route) { queued.insert(message, at: 0) } else { send(message) }
    }

    func remove(_ id: UUID) {
        dropped(queued.filter { $0.id == id })
        let gone = queued.filter { $0.id == id }.map(\.text)
        queued.removeAll { $0.id == id }
        // the copies of the files added to it go with it, but for those another message names
        files.forgo(gone, keeping: queued.map(\.text) + waiting.map(\.text) + lines.map(\.text))
    }

    /// What waits in line goes only with a new choice, or an explicit send.
    var queueHeld: Bool { turn.held && !queued.isEmpty }

    private func sendNext() {
        guard !inTurn, !turn.held, !queued.isEmpty, decision.canSend else { return }
        let message = queued.removeFirst()
        send(message)
    }

    /// A new chat: the reply ends, the chat that was current is kept by the store, and a new one is the current.
    func newChat() {
        clear()
        guard let store else { return }
        // (whoever asked may have made the new chat already, or deleted the one that was current)
        if store.currentID == nil || store.currentID == chatID { store.newChat() }
        chatID = store.currentID
        applyModel()
        if restartAfterClear, !answersLocally { start() }
    }

    /// A chat a phone made, with the id the phone gave it, is the current one.
    func newChat(id: String) {
        clear()
        guard let store else { return }
        store.newChat(id: id)
        chatID = store.currentID
        applyModel()
        if restartAfterClear, !answersLocally { start() }
    }

    /// A phone asked for the reply to end: Inkling's stops where it is; ChatGPT's turn is ended.
    func stopFromPhone() {
        if localTurn { stopReply() } else if turn.active { pause() }
    }

    /// An earlier chat is taken up again (or a chat a phone wrote into becomes the current one): its words stand
    /// as they were written, its model answers, and the next message carries the words to it.
    func open(_ id: String) {
        guard let store, id != chatID || store.currentID != id else { return }
        clear()
        take(store.makeCurrent(id))
        applyModel()
        if restartAfterClear, !answersLocally { start() }
    }

    /// The model of the chat this engine holds, as far as the owner picked one: Inkling is asked through
    /// `local`, which reads the same pick; a ChatGPT model and thinking go to the picker's own store.
    private func applyModel() {
        guard let pick = store?.currentModel, !pick.isLocal, let model = pick.model else { return }
        applyingModel = true
        defer { applyingModel = false }
        if choices.route(.typedChat).model != model { choices.choose(.codex, model: model, path: .typedChat) }
        if let effort = pick.effort, choices.route(.typedChat).effort != effort { choices.choose(.codex, effort: effort, path: .typedChat) }
    }

    private var restartAfterClear = false

    /// Ends what is being written and empties the engine, without telling the store: what it holds is no longer
    /// the engine's to change.
    private func clear() {
        loading = true
        defer { loading = false }
        lastImages = nil
        dropLocalReply()
        let shouldRestart = codex != nil || status == .ready || status == .starting
        let previous = codex
        codex = nil
        previous?.interrupt()
        previous?.stop()
        // a new chat does not sign anyone in: signed out stays signed out, with its Sign in button
        if status != .signIn { status = .off }
        // (what waited is not this chat's to send any more: a phone that typed some of it is told)
        dropped(queued)
        waiting = []
        queued = []
        // a chat's files stay in its own folder as long as the chat is (the store deletes them with it); the
        // windowless answerer of one phone keeps none past its conversation
        if store == nil { ChatFolders(chat: workspace, work: nil).clear() }
        endTurn(.newChat, saying: "A new chat was started.", failed: true)
        turn = ChatTurn()
        lines = []
        transcript = []
        stopped = false
        problem = nil
        needsNewChatFor = nil
        restartAfterClear = shouldRestart
        if store == nil, shouldRestart { start() }
    }

    /// End this provider session without discarding the visible current chat or what waits in line.
    func pause(_ why: ChatTurn.End = .paused) {
        stopReply()
        let previous = codex
        codex = nil
        previous?.interrupt()
        previous?.stop()
        if status != .signIn { status = .off }
        stopped = false
        needsNewChatFor = nil
        giveBackWaiting()
        endTurn(why, saying: "The reply was stopped. Send it again.", failed: true)
    }

    /// The Codex they waited for will not come: what was typed here goes back in line.
    private func giveBackWaiting() {
        let unsent = waiting
        waiting = []
        if listener == nil { takeBack(unsent) }
    }

    /// A private device chat receives only that device's current conversation.
    func setConversationContext(_ saved: [SavedLine]) {
        lastImages = nil
        pause()
        transcript = saved
    }

    /// Another account's chat ended elsewhere: nothing of it goes on here, and what waits in line goes only when asked.
    func forget() {
        setConversationContext([])
        turn.hold()
    }

    // MARK: said on a device

    /// A spoken exchange on a device is lines of the current chat: appended, and told to the model with the next
    /// message. No turn starts here (the device's own voice assistant answered).
    func appendHeard(user: Bool, text: String, from key: String?) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let at = max(Date(), (lines.last?.at ?? .distantPast).addingTimeInterval(0.001))
        let line = Line(id: UUID().uuidString, user: user, text: text, at: at, via: "voice", from: key)
        fixModel()
        transcript.append(line.saved)
        lines.append(line)
    }

    /// A build a device's own agent runs (asked by voice, or in a phone that keeps its own conversation) is a card
    /// in the chat that was current when it began, saying where it installed.
    func noteDeviceBuild(id: String, title: String, stage: String, words: String, from key: String? = nil) {
        if let i = notes.firstIndex(where: { $0.card.id == id }) {
            guard notes[i].card.stage != stage || notes[i].card.words != words || notes[i].card.title != title else { return }
            notes[i].card.stage = stage
            notes[i].card.words = words
            notes[i].card.title = title
        } else {
            _ = ensureChat()
            notes.append((chatID, ChatFile.Card(id: id, title: title, stage: stage, asked: key ?? "mac", words: words, at: Date())))
        }
        itemsCache = nil
        keepCards()
        objectWillChange.send()
    }

    private var notes: [(chat: String?, card: ChatFile.Card)] = []

    /// the chat each noted device build belongs to, by the card's id
    var noteChats: [String: String] {
        Dictionary(notes.compactMap { note in note.chat.map { (note.card.id, $0) } }, uniquingKeysWith: { a, _ in a })
    }

    /// Lines nobody typed, shown in the current chat and kept with it (the mission list, and the question that
    /// asked for it). The model is told them with the next message. One id is shown once.
    func appendShown(id: String, user: Bool, text: String) {
        guard !lines.contains(where: { $0.id == id }) else { return }
        let at = max(Date(), (lines.last?.at ?? .distantPast).addingTimeInterval(0.001))
        let line = Line(id: id, user: user, text: text, at: at)
        transcript.append(line.saved)
        lines.append(line)
    }

    private struct WriterContext {
        let recipe: String
        let guide: String
        let example: String
        let design: String
        let skill: String
        let briefSkill: String
    }

    /// Signs this Mac out of ChatGPT (`codex logout` with the app's Codex home).
    @Published private(set) var signingOut = false
    func signOut() {
        guard !signingOut else { return }
        cancelSignIn()
        signInProblem = nil
        if fixture != nil { signedOut(); return }
        guard let binary = Codex.cloudBinary() else {
            signInProblem = "Codex isn’t available. ChatGPT is still connected."
            return
        }
        signingOut = true
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = ["logout"]
        process.environment = ProcessInfo.processInfo.environment.merging(["CODEX_HOME": codexHome.path]) { _, new in new }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [weak self] task in
            DispatchQueue.main.async {
                guard let self else { return }
                self.signingOut = false
                if task.terminationStatus == 0 {
                    self.signedOut()
                    AppDelegate.shared.chatGPTDidSignOut()
                } else {
                    self.signInProblem = "Couldn’t disconnect ChatGPT. Try again."
                }
            }
        }
        do { try process.run() }
        catch {
            signingOut = false
            signInProblem = "Couldn’t start Codex to disconnect ChatGPT. Try again."
        }
    }

    func reopenSignIn() {
        if signingIn?.reopenBrowser() != true { signIn() }
    }

    /// This Mac is signed out, here or from another phone's chat: the reply ends, the words and the queue stay.
    func signedOut() {
        lastImages = nil
        let previous = codex
        codex = nil
        previous?.stop()
        account = nil
        status = .signIn
        giveBackWaiting()
        endTurn(.signedOut, saying: ModelFailure.loginRequired.sentence(model: nil), failed: true)
    }

    /// Signed in from another chat of this Mac: this one can start again, and what waited for that goes.
    func signedInElsewhere() {
        guard status == .signIn, signInPhase != .waiting else { return }
        status = .off
        turn.release()
    }

    /// ChatGPT sign-in in the browser (the Codex app server's own login, with the app's Codex home; no Terminal);
    /// when it ends well, ChatGPT starts. A Mac already signed in starts at once and no browser opens.
    func signIn() {
        guard !signingOut else { return }
        // asked again while one is open (its browser tab was lost): that one ends and a new one starts
        if signInPhase == .waiting { cancelSignIn() }
        signInProblem = nil
        if let fixture {
            signInPhase = .waiting
            guard [.succeeds, .cancels, .fails].contains(fixture) else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self, self.signInPhase == .waiting else { return }
                if fixture == .succeeds {
                    AppDelegate.shared.onboarding.connectedChatGPT()
                    self.signInPhase = .idle
                    self.account = "you@example.com"
                    self.status = .ready
                } else {
                    self.signInPhase = fixture == .fails ? .failed : .idle
                    if fixture == .fails { self.signInProblem = ChatGPTSignIn.Failure.didNotFinish }
                }
            }
            return
        }
        guard let binary = Codex.cloudBinary() else {
            signInProblem = "Codex isn’t on this Mac, so ChatGPT can’t sign in here."
            signInPhase = .failed
            return
        }
        let attempt = ChatGPTSignIn(login: CodexLogin(home: codexHome, binary: binary), openBrowser: ChatGPTBrowser.open)
        signingIn = attempt
        signInPhase = .waiting
        attempt.start { [weak self, weak attempt] outcome in
            guard let self, let attempt, self.signingIn === attempt else { return }
            self.signingIn = nil
            switch outcome {
            case .signedIn(let already):
                self.signInPhase = .idle
                AppDelegate.shared.chatGPTDidSignIn(home: self.codexHome)
                // the browser kept the focus: Violet comes forward with ChatGPT connected
                if !already { ChatGPTBrowser.comeBack() }
                if self.status != .ready && self.status != .starting {
                    let previous = self.codex
                    self.codex = nil
                    previous?.stop()
                    self.status = .off
                    // signing in again is what the line waited for
                    self.turn.release()
                    self.start()
                }
            case .canceled:
                self.signInPhase = .idle
            case .failed(let why):
                self.signInProblem = why
                self.signInPhase = .failed
            }
        }
    }

    /// Stops a sign-in that is open; the page in the browser then has nothing to come back to.
    func cancelSignIn() {
        let attempt = signingIn
        signingIn = nil
        attempt?.cancel()
        signInPhase = .idle
    }

    // MARK: building

    /// An app written on this Mac: the chat's model writes its real source (ChatGPT in a folder of its own, Inkling
    /// in a device's workspace), the Mac checks it, and the chat shows each step and the code as it is written.
    /// Where it goes once checked is BuildPlace's decision, kept here as `preview` and `handset`.
    struct MacBuild: Identifiable {
        let id: String
        let jobID: UUID
        let title: String
        let brief: String
        let started: Date
        let folder: URL
        /// when it last stopped running (done, failed or stopped): how long it took is counted to here
        var ended: Date? = nil
        var steps: [String] = []
        var detail = "Starting the writer"
        var status: BuildCardState.Status = .running
        var position: Double = 1
        /// the source as it streams in
        var code = ""
        /// the app's folder name (python/NAME)
        var name = "app"
        /// how often the writer was asked to fix a failed check
        var fixes = 0
        /// the chat it was asked in, which shows its card
        var chat: String? = nil
        /// who asked: where it goes follows from that (BuildPlace)
        var asker: BuildPlace.Asker = .mac
        /// where it is in Preview, and on the handset
        var preview: BuildPlace.State = .none
        var handset: BuildPlace.State = .none
        /// the handset it goes on, and whether it installs there or arrives as a card with Install
        var handsetKey: String? = nil
        var handsetDelivery: BuildPlace.Delivery? = nil
        /// why the handset install failed
        var handsetReason = ""
        /// "Once" was pressed on its card
        var once = false
        /// where it is installed from once checked: the workspace it was copied into (nil: its own folder)
        var installFolder: URL? = nil
        /// in Preview or on a handset at the end
        var installed: Bool { preview == .installed || handset == .installed }
        /// the handset that asked for it (nil: asked on the Mac, so it is Preview's)
        var phoneKey: String? { if case .handset(let key) = asker { return key } else { return nil } }
        var previewOnly = false
        /// Inkling writes it, in a device's workspace
        var local = false
        /// the built file is a tool's, in Preview's workspace: there is no folder of its own to install from
        var fromTools = false
        /// Preserve the previous job for diagnostics but present its retry in its place.
        var replaces: String? = nil
        /// pre-built binary path so handOff and installMacApp never run MacAppBuild.run twice
        var builtBinary: URL? = nil
        /// a later build of the same app is done: the folder this one was written in is gone, and it is not put on
        /// a phone after the newer one
        var superseded = false
    }

    /// What the engine asks of whoever owns the devices (HostModel). Nil in a test or the windowless answerer:
    /// a checked app then waits for `handOff`.
    struct Places {
        /// what BuildPlace decides from, for a build asked for by `asker` (mission, system and once are the build's)
        var facts: (_ asker: BuildPlace.Asker) -> BuildPlace.Facts
        /// this key is a paired handset's (not Preview's)
        var isHandset: (_ key: String) -> Bool
        /// puts a checked app in Preview, when Preview can take it now (nil: it waits for the hand-off)
        var preview: () -> Installer?
        /// installs a checked app on this handset, when it is here now (nil: it waits)
        var handset: (_ key: String) -> Installer?
        /// sends a card with Install to this handset (it is kept for a handset that is away)
        var handsetCard: (_ key: String) -> Installer?
        /// why a build waits for Preview, in BuildHandOff's sentence
        var previewWait: () -> String
        /// "Always" was pressed: the Mac's switch goes on
        var always: () -> Void
        /// exactly one handset is paired with this Mac
        var handsetPaired: () -> Bool
        /// the workspace Inkling writes in (Preview's, or the one handset's); nil: none yet
        var localWorkspace: () -> URL?
        /// starts Inkling's builder on a request; nil when it cannot start
        var localBuild: (_ request: String, _ events: LocalBuild) -> LocalWriter?
    }
    var places: Places?

    /// What Inkling's builder says of one build.
    struct LocalBuild {
        var progress: (String) -> Void
        /// written and checked: name, title, the built file
        var installed: (_ name: String, _ title: String, _ path: String) -> Void
        var done: (_ ok: Bool, _ summary: String) -> Void
    }
    struct LocalWriter { var cancel: () -> Void }
    private var localWriters: [String: LocalWriter] = [:]
    /// Inkling builds that wait for a workspace to be written in
    private var localWaits: Set<String> = []

    @Published private(set) var builds: [MacBuild] = [] { didSet { itemsCache = nil } }
    private var writers: [String: Codex] = [:]

    /// installs a checked app on a paired phone: name, title, the folder it was written in, optional pre-built binary, and callback
    typealias Installer = (_ name: String, _ title: String, _ folder: URL, _ builtBinary: URL?, _ done: @escaping (Bool, String) -> Void) -> Void

    /// what a build says when the check on this Mac could not run at all (not: the app failed it)
    static let checkCouldNotRun = "Violet couldn’t check this app on your Mac. Try again."

    /// never a built-in app's name: an install under it would replace the phone's own app (AppSlug)
    /// For each try, the try it took the place of: the builds of this run and the cards the chats kept.
    var replacedBy: [String: String] {
        var out: [String: String] = [:]
        for file in store?.newestFirst ?? [] { for c in file.cards { if let r = c.replaces { out[c.id] = r } } }
        for b in builds { if let r = b.replaces { out[b.id] = r } }
        return out
    }

    /// The chat a card was asked for in: a build of this run, a device's note, or a card a chat kept.
    func originChat(of id: String) -> String? {
        if let b = builds.first(where: { $0.id == id }) { return b.chat }
        if let n = notes.first(where: { $0.card.id == id }) { return n.chat }
        return store?.newestFirst.first(where: { $0.cards.contains { $0.id == id } })?.id
    }

    private static func normalizedAppSlug(from title: String) -> String {
        let name = AppSlug.make(from: title)
        return (try? CapabilityPathValidator.validateAppName(name)) ?? "app"
    }

    /// A mission goes straight to the writer. Record its visible turn for future follow-ups,
    /// without also asking the conversational model for a second build proposal.
    /// `asker`: who asked, which decides where it goes once checked (BuildPlace). `previewOnly`: a mission's app.
    @discardableResult
    func build(title: String, brief: String, asker: BuildPlace.Asker = .mac,
               previewOnly: Bool = false, missionRequest: String? = nil, replacing: String? = nil, once: Bool = false) -> Bool {
        // a mission's app is ChatGPT's to write: with Inkling answering nothing is written (and no request is put in the chat)
        // Try again on a card is asked in the chat the card is in, with that chat's model: the chat is taken up again
        if let replacing {
            // the try that already took its place still waits or runs: Try again again starts nothing more
            if builds.contains(where: { ($0.status == .running || $0.status == .queued) &&
                YourAppsCatalog.earlierTries(of: $0.id, replaces: replacedBy).contains(replacing) }) { return true }
            if let store, let theirs = originChat(of: replacing), theirs != chatID, store.file(theirs) != nil {
                open(theirs)
            }
        }
        if missionRequest != nil, answersLocally { problem = MacLocalChatCopy.needsChatGPT; return false }
        let name = Self.normalizedAppSlug(from: title)
        // Red-Team #9: dedupe active builds by normalized package slug and who asked.
        guard !builds.contains(where: {
            $0.name == name && $0.asker == asker && ($0.status == .running || $0.status == .queued)
        }) else { return replacing != nil }   // (a Try again while that app is being built: it already is)
        let writtenLocally = answersLocally
        let binary = Codex.lockedBinary()
        if !writtenLocally, binary == nil {
            status = .failed("Codex isn’t on this Mac, so nothing can be written here.")
            return false
        }
        if let missionRequest {
            let line = Line(id: UUID().uuidString, user: true, text: missionRequest, at: Date())
            fixModel()
            lines.append(line)
            transcript.append(line.saved)
        }
        _ = ensureChat()
        let id = UUID().uuidString
        let jobID = UUID()
        let folder = buildsFolder.appendingPathComponent("\(name)-\(id.prefix(6))")
        let b = MacBuild(
            id: id,
            jobID: jobID,
            title: title,
            brief: brief,
            started: Date(),
            folder: folder,
            detail: "Queued on this Mac",
            status: .queued,
            position: 0,
            name: name,
            chat: chatID, asker: asker, once: once,
            previewOnly: previewOnly, local: writtenLocally, replaces: replacing
        )
        builds.append(b)
        keepCards()
        if writtenLocally { startLocal(id); return true }
        guard let binary else { return false }
        made.insert(folder.lastPathComponent)

        let template = AppDelegate.shared.workspaceTemplate
        let repo = AppDelegate.shared.repo
        let hostBuilds = AppDelegate.shared.buildServices.builds
        let codexHome = self.codexHome

        hostBuilds.submit(jobID) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else {
                    hostBuilds.finish(jobID)
                    return
                }
                guard let current = self.builds.first(where: { $0.id == id }), current.status == .queued else {
                    hostBuilds.finish(jobID)
                    return
                }
                self.updateBuild(id) {
                    $0.status = .running
                    $0.position = 1
                    $0.detail = "Preparing workspace"
                }

                // Copy workspaceTemplate and load writer instructions off @MainActor.
                self.busy.insert(id)
                let prepared: Result<WriterContext, Error> = await Task.detached(priority: .userInitiated) {
                    do {
                        let fm = FileManager.default
                        try fm.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
                        if (try? fm.copyItem(at: template, to: folder)) == nil {
                            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                        }
                        let atlas = repo.appendingPathComponent("build/violet-font.bin")
                        let pylib = folder.appendingPathComponent("pylib/violet_font.bin")
                        if fm.fileExists(atPath: atlas.path) {
                            try? fm.createDirectory(at: pylib.deletingLastPathComponent(), withIntermediateDirectories: true)
                            try? fm.removeItem(at: pylib)
                            try? fm.copyItem(at: atlas, to: pylib)
                        }

                        let agents = (try? String(contentsOf: folder.appendingPathComponent("AGENTS.md"), encoding: .utf8))
                            ?? (try? String(contentsOf: repo.appendingPathComponent("tools/agent-workspace/AGENTS.md"), encoding: .utf8)) ?? ""
                        let recipe = agents.range(of: "## Python recipe").map { String(agents[$0.lowerBound...].prefix(2500)) } ?? ""
                        let guide = agents.range(of: "### The phone, from Python").map { String(agents[$0.lowerBound...].prefix(3500)) } ?? ""
                        let example = (try? String(contentsOf: folder.appendingPathComponent("python/tally/main.py"), encoding: .utf8))
                            ?? (try? String(contentsOf: repo.appendingPathComponent("tools/agent-workspace/pyexample/main.py"), encoding: .utf8)) ?? ""
                        let design = (try? String(contentsOf: folder.appendingPathComponent("DESIGN.md"), encoding: .utf8))
                            ?? (try? String(contentsOf: repo.appendingPathComponent("tools/agent-workspace/DESIGN.md"), encoding: .utf8)) ?? ""
                        let skillPath = ".agents/skills/violet-app-design/SKILL.md"
                        let skillText = (try? String(contentsOf: folder.appendingPathComponent(skillPath), encoding: .utf8))
                            ?? (try? String(contentsOf: repo.appendingPathComponent("tools/agent-workspace/" + skillPath), encoding: .utf8)) ?? ""
                        let skill = skillText.components(separatedBy: "\n---\n").dropFirst().joined(separator: "\n---\n")
                        let briefPath = ".agents/skills/violet-app-brief/SKILL.md"
                        let briefText = (try? String(contentsOf: folder.appendingPathComponent(briefPath), encoding: .utf8))
                            ?? (try? String(contentsOf: repo.appendingPathComponent("tools/agent-workspace/" + briefPath), encoding: .utf8)) ?? ""
                        let briefSkill = briefText.components(separatedBy: "\n---\n").dropFirst().joined(separator: "\n---\n")
                        return .success(WriterContext(
                            recipe: recipe,
                            guide: guide,
                            example: example,
                            design: design,
                            skill: skill,
                            briefSkill: briefSkill
                        ))
                    } catch {
                        return .failure(error)
                    }
                }.value
                self.free(id)

                guard let buildState = self.builds.first(where: { $0.id == id }), buildState.status == .running else {
                    self.finishBuildQueueSlot(id)
                    return
                }

                let ctx: WriterContext
                switch prepared {
                case .success(let value):
                    ctx = value
                case .failure(let error):
                    self.finishBuildQueueSlot(id)
                    self.updateBuild(id) { $0.status = .failed; $0.detail = "Workspace preparation failed: \(error.localizedDescription)" }
                    return
                }

                let login = CodexLogin(home: codexHome, binary: binary)
                do {
                    try login.prepare()
                } catch {
                    self.finishBuildQueueSlot(id)
                    self.updateBuild(id) { $0.status = .failed; $0.detail = error.localizedDescription }
                    return
                }

                let c = Codex("writer", workspace: folder, instructions: """
                You write one small app for VioletOS, an open phone system, as one Python file (main.py) for its phone. \
                Answer with the complete contents of main.py and nothing else: no prose, no markdown fences, no tools. \
                One screen, readable, with short comments. Use only what the guide and the working example below use. \
                It must look and behave as DESIGN.md says (its values, tiles, the one round key, pressed tiles, kept data, \
                empty states, undo): never the violet module's old dark colours (BACKGROUND, PANEL, ACCENT). \
                If it needs the internet or the Mac's model, make its first line `# caps: net` (or `# caps: llm`, or both: \
                `# caps: net llm`; the other words are audio-out, mic, camera, bluetooth), ask with violet.ask first, and \
                show a failed request on screen: the check on the Mac has no network.

                First, the brief (its result is main.py's docstring):
                \(ctx.briefSkill)

                \(ctx.design)

                Work through this before you answer:
                \(ctx.skill)

                \(ctx.recipe)

                \(ctx.guide)

                The working example, python/tally/main.py:
                \(ctx.example)
                """, tools: [], sandbox: "read-only", effort: "high", fast: false, lock: .writer)
                c.onActivity = { [weak self] a in
                    self?.seen[id] = Date()
                    if a == "thinking" { self?.updateBuild(id) { if $0.code.isEmpty { $0.detail = "Thinking it through" } } }
                }
                c.onDelta = { [weak self] _, delta in
                    guard let self else { return }
                    self.seen[id] = Date()
                    self.pendingCode[id, default: ""] += delta
                    guard self.flushing.insert(id).inserted else { return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.flushCode(id) }
                }
                c.onMessage = { [weak self] _, text in
                    self?.pendingCode[id] = nil
                    self?.updateBuild(id) { $0.code = text }
                }
                c.onTurnEnd = { [weak self] ok in
                    guard let self else { return }
                    Task { @MainActor in await self.check(id, ok: ok) }
                }
                c.onStop = { [weak self, weak c] in
                    guard let self, let c, self.writers[id] === c else { return }
                    self.writers[id] = nil
                    self.finishBuildQueueSlot(id)
                    if let current = self.builds.first(where: { $0.id == id }),
                       current.status == .running || current.status == .queued {
                        self.updateBuild(id) {
                            $0.status = .failed
                            $0.detail = "The writer stopped unexpectedly. Try again."
                        }
                    }
                }
                self.writers[id] = c
                self.updateBuild(id) { $0.detail = "Starting the writer" }
                c.start(login: login, account: { _ in }, ready: { [weak self, weak c] error in
                    guard let self else { return }
                    if let error {
                        self.finishWriter(id)
                        self.finishBuildQueueSlot(id)
                        self.updateBuild(id) { $0.status = .failed; $0.detail = error }
                        return
                    }
                    guard let active = self.builds.first(where: { $0.id == id }), active.status == .running else {
                        self.finishWriter(id)
                        self.finishBuildQueueSlot(id)
                        return
                    }
                    self.updateBuild(id) { $0.detail = "Thinking it through" }
                    self.seen[id] = Date()
                    self.watchQuiet(id)
                    c?.say("Write this app: \(title). \(brief)")
                })
            }
        }
        return true
    }

    private var pendingCode: [String: String] = [:]
    private var flushing: Set<String> = []
    private var finishedQueueSlots: Set<String> = []

    private func finishBuildQueueSlot(_ id: String) {
        guard finishedQueueSlots.insert(id).inserted,
              let jobID = builds.first(where: { $0.id == id })?.jobID else { return }
        AppDelegate.shared.buildServices.builds.finish(jobID)
    }

    private func flushCode(_ id: String) {
        flushing.remove(id)
        guard let more = pendingCode.removeValue(forKey: id), !more.isEmpty else { return }
        // far more than an app is: only a writer that does not stop reaches it
        if let b = builds.first(where: { $0.id == id }), b.status == .running, b.code.utf8.count + more.utf8.count > Self.mostCode {
            return endRunaway(id, "The writer didn’t stop writing, so this was ended. Try again.")
        }
        updateBuild(id) { b in
            if b.code.isEmpty {
                b.detail = "Writing main.py"
                b.position = 2
            }
            b.code += more
        }
    }

    /// Saves what was written, builds and checks it here; a failed check goes back to the writer (twice at most);
    /// syncs into the target workspace while inside `buildServices.builds`, then hands off to `AppBuildDeployPipeline`.
    @MainActor private func check(_ id: String, ok: Bool) async {
        guard let b = builds.first(where: { $0.id == id }), b.status == .running else {
            finishWriter(id)
            finishBuildQueueSlot(id)
            return
        }
        let source = Self.unfenced(b.code)
        guard ok, source.contains("violet") else {
            finishWriter(id)
            finishBuildQueueSlot(id)
            return updateBuild(id) { $0.status = .failed; $0.detail = ok ? "The answer wasn’t a whole app. Try again." : "ChatGPT didn’t finish writing it. Try again." }
        }
        let lines = source.split(separator: "\n", omittingEmptySubsequences: false).count
        let app = b.folder.appendingPathComponent("python/\(b.name)")
        try? await Task.detached(priority: .userInitiated) {
            try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
            try source.write(to: app.appendingPathComponent("main.py"), atomically: true, encoding: .utf8)
            try b.title.write(to: app.appendingPathComponent("app.txt"), atomically: true, encoding: .utf8)
            try? FileManager.default.removeItem(at: app.appendingPathComponent("manifest.txt"))
            if let caps = Self.caps(in: source) {
                try "caps: \(caps.joined(separator: " "))\n".write(to: app.appendingPathComponent("manifest.txt"), atomically: true, encoding: .utf8)
            }
        }.value
        updateBuild(id) { b in
            b.code = source
            // written again after a fix: the step says what stands now
            if let i = b.steps.firstIndex(where: { $0.hasPrefix("Wrote it") }) { b.steps[i] = "Wrote it: \(lines) lines of Python" }
            else { b.steps.append("Wrote it: \(lines) lines of Python") }
            b.detail = "Checking it on this Mac"
            b.position = 3
        }
        seen[id] = Date()
        busy.insert(id)
        let built = await MacAppBuild.run(b.name, in: b.folder)
        free(id)
        guard builds.first(where: { $0.id == id })?.status == .running else {
            finishWriter(id)
            finishBuildQueueSlot(id)
            return
        }
        guard built.ok, let builtPath = built.path else {
            // the check never ran (its folder was refused, or the build tool did not start): nothing the writer
            // wrote is at fault, so it is not asked to fix it, and the owner reads a plain line; the reason is logged
            if built.couldNotRun {
                AppDelegate.shared.log("Mac check could not run for \(b.name) in \(b.folder.path): \(built.error)")
                finishWriter(id)
                finishBuildQueueSlot(id)
                return updateBuild(id) { $0.status = .failed; $0.detail = Self.checkCouldNotRun }
            }
            if b.fixes < 2, let writer = writers[id] {
                // the error goes back to the writer once or twice: it answers with the whole file again
                updateBuild(id) { b in b.fixes += 1; b.code = ""; b.position = 2; b.steps.append("Fixing what the check found"); b.detail = "Fixing it" }
                seen[id] = Date()
                writer.say("The build failed with this. Answer with the corrected main.py only.\n\n\(built.error)")
                return
            }
            finishWriter(id)
            finishBuildQueueSlot(id)
            return updateBuild(id) { $0.status = .failed; $0.detail = "It didn’t pass its check: " + String(built.error.suffix(300)) }
        }
        finishWriter(id)
        await place(id, folder: b.folder, built: URL(fileURLWithPath: builtPath))
    }

    private var placing: Set<String> = []

    /// A checked app. Where it goes is decided here, once (BuildPlace): Preview, a handset, or both. Its source is
    /// copied into the workspace of the place that lists it while still inside the build queue slot, so Your apps
    /// and SourcePeek stay in step without racing a device's own build. Then each place is tried; one that cannot
    /// take it now waits for the hand-off.
    @MainActor private func place(_ id: String, folder: URL, built: URL) async {
        guard let b = builds.first(where: { $0.id == id }), b.status == .running else { return finishBuildQueueSlot(id) }
        placing.insert(id)
        defer { placing.remove(id) }
        var facts = places?.facts(b.asker) ?? BuildPlace.Facts()
        facts.asker = b.asker
        facts.mission = b.previewOnly
        facts.once = b.once
        let to = BuildPlace.decide(facts)
        var installFolder = folder
        var installBinary = built
        let lists = to.preview ? AppDelegate.shared.emulatorPhone?.key : to.handset
        if !b.local, let lists, let targetWorkspace = AppDelegate.shared.tenants[lists]?.workspace {
            busy.insert(id)
            defer { free(id) }
            do {
                let synced = try await AppBuildDeployPipeline.syncBuiltAppToWorkspace(
                    name: b.name,
                    from: b.folder,
                    to: targetWorkspace,
                    builtBinaryURL: built
                )
                installFolder = targetWorkspace
                installBinary = synced.binaryURL
            } catch {
                finishBuildQueueSlot(id)
                return updateBuild(id) {
                    $0.status = .failed
                    $0.detail = "Workspace sync failed: \(error.localizedDescription)"
                }
            }
        }
        finishBuildQueueSlot(id)
        // Stopped while it was copied: it is not installed after all.
        guard builds.first(where: { $0.id == id })?.status == .running else { return }

        updateBuild(id) { b in
            b.steps.append("Checked it on this Mac")
            b.detail = ""
            b.builtBinary = installBinary
            b.installFolder = installFolder
            b.status = .done
            b.position = 3
            // (a Mac with no Preview and no one handset: it waits for Preview, as an app made before any device did)
            b.preview = to.preview || to.handset == nil ? .waiting : .none
            b.handsetKey = to.handset
            b.handsetDelivery = to.delivery
            b.handset = to.handset == nil ? .none : .waiting
        }
        deliver(id)
        // nothing here to put it on, or its device is not ready: it waits, and whoever owns the devices is told
        // once (HostModel hands it over when the place is ready; see BuildHandOff)
        if let now = builds.first(where: { $0.id == id }), now.preview == .waiting || now.handset == .waiting { onBuildWaiting?() }
    }

    private enum Spot { case preview, handset }

    /// Tries each place a checked app still waits for. A place that is installing, done or failed is not asked again.
    private func deliver(_ id: String, preview given: Installer? = nil) {
        guard let b = builds.first(where: { $0.id == id }), b.status == .done || b.status == .running, !b.superseded else { return }
        if b.preview == .waiting, let install = given ?? places?.preview() { run(id, .preview, install) }
        if b.handset == .waiting, let places {
            // (one that waited through a restart is decided again for the handset as it is now)
            let facts = b.handsetKey == nil || b.handsetDelivery == nil ? places.facts(b.asker) : nil
            guard let key = b.handsetKey ?? facts?.handset else { return }
            let delivery = b.handsetDelivery ?? (facts?.autoApps == false ? .card : .install)
            guard let install = delivery == .card ? places.handsetCard(key) : places.handset(key) else { return }
            updateBuild(id) { $0.handsetKey = key; $0.handsetDelivery = delivery }
            run(id, .handset, install)
        }
    }

    private func run(_ id: String, _ spot: Spot, _ install: Installer) {
        guard let b = builds.first(where: { $0.id == id }) else { return }
        updateBuild(id) {
            if spot == .preview { $0.preview = .installing } else { $0.handset = .installing }
            $0.status = .running
            $0.position = 3.6
            $0.detail = spot == .preview ? "Putting it in Preview" : "Putting it on your Violet"
        }
        let folder = b.installFolder ?? b.folder
        let built: URL? = b.fromTools ? nil : (b.builtBinary ?? b.folder.appendingPathComponent("target/python/\(b.name)"))
        install(b.name, b.title, folder, built) { [weak self] ok, text in
            DispatchQueue.main.async {
                guard let self else { return }
                self.updateBuild(id) { b in
                    if spot == .preview { b.preview = ok ? .installed : .failed }
                    else {
                        b.handset = ok ? (b.handsetDelivery == .card ? .sent : .installed) : .failed
                        b.handsetReason = ok ? "" : text
                    }
                    guard b.preview != .installing, b.handset != .installing else { return }
                    // it failed where it was for; a handset it was only also sent to says so on its card
                    let failed = b.preview == .failed || (b.handset == .failed && b.preview == .none)
                    b.status = failed ? .failed : .done
                    b.position = failed ? 3.6 : (b.installed || b.handset == .sent ? 4 : 3)
                    b.detail = failed ? text : ""
                }
                self.deliver(id)
            }
        }
    }

    /// "Once" on a card: this app also goes on the handset. "Always": the Mac's switch goes on first.
    func alsoOnHandset(_ id: String, always: Bool) {
        if always { places?.always() }
        guard revive(id), let b = builds.first(where: { $0.id == id }), b.status == .done, b.handset == .none || b.handset == .failed,
              let places else { return }
        var facts = places.facts(b.asker)
        facts.once = true
        guard let key = BuildPlace.decide(facts).handset else { return }
        updateBuild(id) { $0.once = true; $0.handset = .waiting; $0.handsetKey = key; $0.handsetDelivery = facts.autoApps ? .install : .card }
        deliver(id)
        if builds.first(where: { $0.id == id })?.handset == .waiting { onBuildWaiting?() }
    }

    /// The chat's tools built or installed these apps in Preview during the turn that just ended. Preview has them,
    /// so only the handset part of the decision is acted on, once per app and turn: with a handset paired each gets
    /// a card, which installs it there (the Mac's switch is on, or it was asked on the handset) or asks whether to.
    /// With no handset nothing is added: the words of the turn say what was done.
    static func toolSourceWorkspace(name: String, authored: URL?, installed: URL) -> URL {
        if let authored, ["python/\(name)/main.py", "apps/\(name)/Cargo.toml"].contains(where: {
            FileManager.default.fileExists(atPath: authored.appendingPathComponent($0).path)
        }) { return authored }
        return installed
    }

    func placeToolBuilds() {
        let apps = turnApps.sorted()
        turnApps.removeAll()
        guard let places, !apps.isEmpty, let workspace = AppDelegate.shared.emulatorTenant?.workspace else { return }
        for name in apps {
            var facts = places.facts(turnAsker)
            facts.asker = turnAsker
            let to = BuildPlace.decide(facts)
            guard to.handset != nil || (turnAsker == .mac && places.handsetPaired()) else { continue }
            _ = ensureChat()
            var b = MacBuild(id: UUID().uuidString, jobID: UUID(), title: name.prefix(1).uppercased() + name.dropFirst(),
                             brief: "", started: Date(), folder: Self.toolSourceWorkspace(name: name,
                                authored: AppDelegate.shared.effectiveLocalRepo ?? Emulator.shared.osWorkspaceURL, installed: workspace))
            b.ended = Date()
            b.detail = ""
            b.status = .done
            b.position = 3
            b.name = name
            b.chat = chatID
            b.asker = turnAsker
            b.preview = turnAsker == .mac ? .installed : .none
            b.handset = to.handset == nil ? .none : .waiting
            b.handsetKey = to.handset
            b.handsetDelivery = to.delivery
            b.fromTools = true
            b.installFolder = workspace
            builds.append(b)
            keepCards()
            deliver(b.id)
        }
    }

    // MARK: written by Inkling

    /// Inkling writes the app in a device's workspace (Preview's, or with no Preview the one handset's), through the
    /// same queue as every build, so it never runs beside a device's own build in that folder.
    private func startLocal(_ id: String) {
        guard let b = builds.first(where: { $0.id == id }), b.status == .queued else { return }
        guard let places, let workspace = places.localWorkspace() else {
            // nowhere to write it yet: it waits, and is written once Preview is set up
            localWaits.insert(id)
            updateBuild(id) { $0.detail = self.places?.previewWait() ?? "Preview isn’t set up on this Mac yet." }
            onBuildWaiting?()
            return
        }
        localWaits.remove(id)
        let hostBuilds = AppDelegate.shared.buildServices.builds
        hostBuilds.submit(b.jobID) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, let current = self.builds.first(where: { $0.id == id }), current.status == .queued else {
                    hostBuilds.finish(b.jobID)
                    return
                }
                self.updateBuild(id) { $0.status = .running; $0.position = 1; $0.detail = "Starting Inkling’s builder"; $0.installFolder = workspace }
                self.seen[id] = Date()
                self.watchQuiet(id)
                let events = LocalBuild(
                    progress: { [weak self] detail in
                        self?.seen[id] = Date()
                        self?.updateBuild(id) { if $0.status == .running, $0.builtBinary == nil { $0.detail = detail; $0.position = max($0.position, 2) } }
                    },
                    installed: { [weak self] name, _, path in
                        // written and checked: it goes on from the point after the check
                        guard let self, self.builds.first(where: { $0.id == id })?.status == .running, !self.placing.contains(id) else { return }
                        self.localWriters[id] = nil
                        self.placing.insert(id)
                        self.updateBuild(id) { $0.name = name; $0.steps.append("Inkling wrote it") }
                        Task { @MainActor in await self.place(id, folder: workspace, built: URL(fileURLWithPath: path)) }
                    },
                    done: { [weak self] ok, summary in
                        guard let self, let now = self.builds.first(where: { $0.id == id }), now.status == .running,
                              now.builtBinary == nil, !self.placing.contains(id) else { return }
                        self.localWriters[id] = nil
                        self.finishBuildQueueSlot(id)
                        self.updateBuild(id) {
                            $0.status = .failed
                            $0.detail = !ok && !summary.isEmpty ? summary : "Inkling didn’t finish writing it. Try again."
                        }
                    })
                guard let writer = places.localBuild("\(b.title): \(b.brief)", events) else {
                    self.finishBuildQueueSlot(id)
                    self.updateBuild(id) { $0.status = .failed; $0.detail = "Inkling’s builder couldn’t start on this Mac. Try again." }
                    return
                }
                self.localWriters[id] = writer
            }
        }
    }

    private func finishWriter(_ id: String) {
        let w = writers.removeValue(forKey: id)
        w?.stop()
    }

    /// The source without the fences a model sometimes adds anyway.
    /// The powers a written app asks for, from a `# caps: net llm` line in its first lines: only the words the
    /// phone knows, so a stray word cannot fail the build.
    static func caps(in source: String) -> [String]? {
        let known = ["net", "audio-out", "mic", "camera", "bluetooth", "llm"]
        for line in source.split(separator: "\n").prefix(8) {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("#"), let r = t.range(of: "caps:") else { continue }
            let words = t[r.upperBound...].split(whereSeparator: { $0 == " " || $0 == "," }).map(String.init).filter(known.contains)
            return words.isEmpty ? nil : words
        }
        return nil
    }

    static func unfenced(_ text: String) -> String {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.first?.hasPrefix("```") == true { lines.removeFirst() }
        if lines.last?.trimmingCharacters(in: .whitespaces).hasPrefix("```") == true { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    /// a build was checked with nothing to install it on, and now waits
    var onBuildWaiting: (() -> Void)?
    /// exactly one handset was paired when the cards last said where they are
    private var handsetWasPaired = false

    /// The hand-off: every place a checked app still waits for is tried again, and an app Inkling could not start
    /// writing is started. A build is installed in a place once: one that fails there ends with its sentence, and
    /// is not sent again by itself. `install`: what puts an app in Preview now (nil: whoever owns the devices says).
    func handOff(_ install: Installer? = nil) {
        // a handset paired or unpaired since: each card's sentence, and whether it asks, follow (decision 4)
        let paired = places?.handsetPaired() ?? false
        if paired != handsetWasPaired {
            handsetWasPaired = paired
            itemsCache = nil
            keepCards()
            objectWillChange.send()
        }
        for id in localWaits { startLocal(id) }
        for b in builds where b.status == .done && !b.superseded && (b.preview == .waiting || b.handset == .waiting) {
            deliver(b.id, preview: install)
        }
    }

    /// What a hand-off decision does: when it says Preview is ready, what waits for Preview is installed there.
    /// Any other decision installs nothing. `install`: what installs on the device with that key (nil: none here).
    static func handOver(_ decision: BuildHandOff.Decision, shared: MacChat, install: (String) -> Installer?) {
        guard case .ready(let key) = decision, let found = install(key) else { return }
        shared.handOff(found)
    }

    // MARK: cards, kept by the store

    private func stage(_ b: MacBuild) -> String {
        switch b.status {
        case .queued: return "queued"
        case .failed: return "failed"
        case .stopped: return "stopped"
        case .running:
            if b.preview == .installing || b.handset == .installing { return "installing" }
            return b.position >= 3 ? "checking" : "building"
        case .done:
            if b.installed || b.handset == .sent { return "installed" }
            return b.superseded ? "stopped" : "waiting"
        }
    }

    private func place(of b: MacBuild) -> BuildPlace.Card {
        BuildPlace.Card(asked: b.asker, mission: b.previewOnly, preview: b.preview, handset: b.handset,
                        handsetPaired: places?.handsetPaired() ?? false, reason: b.handsetReason,
                        previewWait: b.preview == .waiting ? (places?.previewWait() ?? "") : "")
    }

    private func card(_ b: MacBuild) -> ChatFile.Card {
        var words = BuildPlace.words(place(of: b))
        if b.status == .failed || b.status == .stopped || (words.isEmpty && b.status != .done) { words = b.detail }
        let built = b.builtBinary ?? b.folder.appendingPathComponent("target/python/\(b.name)")
        return ChatFile.Card(id: b.id, title: b.title, name: b.name, stage: stage(b), asked: b.asker.saved,
                             mission: b.previewOnly, system: false, preview: b.preview, handset: b.handset, words: words,
                             at: b.started, folder: b.folder.path, built: built.path, brief: b.brief,
                             replaces: b.replaces)
    }

    /// Each chat's cards as they stand now, told to the store (which writes only what changed). A card of an
    /// earlier run of the app stays as it was kept.
    private func keepCards() {
        guard let store else { return }
        var live: [String: [ChatFile.Card]] = [:]
        for b in builds { if let chat = b.chat { live[chat, default: []].append(card(b)) } }
        for note in notes { if let chat = note.chat { live[chat, default: []].append(note.card) } }
        for (chat, cards) in live {
            var kept = store.file(chat)?.cards ?? []
            for card in cards {
                if let i = kept.firstIndex(where: { $0.id == card.id }) { kept[i] = card } else { kept.append(card) }
            }
            store.setCards(kept, chat: chat)
        }
    }

    /// The apps that were checked and still waited when the app last quit wait again, with their cards: the
    /// hand-off installs them like any other (for Preview, or for a handset that was away). One whose checked file
    /// is gone is not brought back, and a card of a build that was still being written when the app quit says that
    /// it stopped.
    private func restoreWaitingBuilds() {
        guard let store else { return }
        for file in store.newestFirst {
            var cards = file.cards
            for (i, c) in cards.enumerated() where !builds.contains(where: { $0.id == c.id }) {
                let waits = c.stage == "waiting" || c.stage == "installing" || c.handset == .waiting || c.handset == .installing
                if waits, let b = revived(c, chat: file.id) {
                    builds.append(b)
                } else if ["queued", "building", "checking", "installing", "waiting"].contains(c.stage) {
                    cards[i].stage = "stopped"
                    cards[i].words = "Stopped."
                }
            }
            store.setCards(cards, chat: file.id)
        }
    }

    /// A checked app as its card was kept, ready to be installed from where it was checked (nil: its checked file is
    /// gone, or the card is not of an app written here).
    private func revived(_ c: ChatFile.Card, chat: String) -> MacBuild? {
        guard let built = c.built, FileManager.default.fileExists(atPath: built), let path = c.folder, !c.name.isEmpty else { return nil }
        let folder = URL(fileURLWithPath: path)
        var b = MacBuild(id: c.id, jobID: UUID(), title: c.title, brief: c.brief ?? c.title, started: c.at, folder: folder)
        b.ended = c.at
        b.steps = ["Checked it on this Mac"]
        b.detail = ""
        b.status = .done
        b.position = c.preview == .installed || c.handset == .installed || c.handset == .sent ? 4 : 3
        b.name = c.name
        b.chat = chat
        b.asker = BuildPlace.Asker(saved: c.asked)
        b.previewOnly = c.mission
        b.preview = c.preview == .installing ? .waiting : c.preview
        b.handset = c.handset == .installing ? .waiting : c.handset
        if case .handset(let key) = b.asker { b.handsetKey = key }
        b.builtBinary = URL(fileURLWithPath: built)
        b.installFolder = folder
        b.code = (try? String(contentsOf: folder.appendingPathComponent("python/\(c.name)/main.py"), encoding: .utf8)) ?? ""
        // (a folder under mac-builds is this app's own: it goes when a newer build of the same app takes its place)
        made.insert(folder.lastPathComponent)
        return b
    }

    /// A card of an earlier run of the app that still asks "Install on your Violet?" is a build again, so its keys
    /// work after a relaunch too.
    private func revive(_ id: String) -> Bool {
        guard !builds.contains(where: { $0.id == id }), let store else { return builds.contains { $0.id == id } }
        for file in store.newestFirst {
            guard let c = file.cards.first(where: { $0.id == id }), Self.asksHandset(c), let b = revived(c, chat: file.id) else { continue }
            builds.append(b)
            return true
        }
        return false
    }

    /// A kept card in Preview that may still go on the handset: asked on the Mac, not a mission, never sent there or
    /// sent and failed.
    private static func asksHandset(_ c: ChatFile.Card) -> Bool {
        c.asked == "mac" && !c.mission && c.preview == .installed && (c.handset == .none || c.handset == .failed)
    }

    func stopBuild(_ id: String) {
        // Already on its way to a device, which installs it.
        guard !installing(id) else { return }
        // Only a build that waits or runs: one that has ended keeps how it ended.
        guard let b = builds.first(where: { $0.id == id }), b.status == .running || b.status == .queued else { return }
        let writer = writers.removeValue(forKey: id)
        writer?.interrupt()
        writer?.stop()
        pendingCode[id] = nil
        localWriters.removeValue(forKey: id)?.cancel()
        localWaits.remove(id)
        finishBuildQueueSlot(id)
        updateBuild(id) { $0.status = .stopped; $0.detail = "Stopped." }
    }

    private func installing(_ id: String) -> Bool {
        builds.contains { $0.id == id && ($0.preview == .installing || $0.handset == .installing) }
    }

    // MARK: a build that hangs, and what a build leaves behind

    /// when each running build last showed a sign of life: the writer thinking or writing, or a check starting
    private var seen: [String: Date] = [:]
    /// how long the writer may be silent before the build is taken for hung
    static var quietLimit: TimeInterval = 15 * 60 // (a test shortens it)
    /// the most of one app's source that is kept as it streams in
    private static let mostCode = 400_000

    /// A build has no fixed limit: it ends when its writer has been silent for fifteen minutes, so one that hangs
    /// does not hold the Mac's one build slot for ever. Not while it is on its way to a phone, which ends it.
    private func watchQuiet(_ id: String) {
        guard let b = builds.first(where: { $0.id == id }), b.status == .running, let last = seen[id] else {
            seen[id] = nil
            return
        }
        // (anything the writer's app server says of it counts, its thinking too: `BuilderLife`)
        let left = BuilderLife.left(writers[id]?.life, of: Self.quietLimit, seen: last)
        guard left <= 0, !installing(id) else {
            DispatchQueue.main.asyncAfter(deadline: .now() + (left > 0 ? left + 1 : 30)) { [weak self] in self?.watchQuiet(id) }
            return
        }
        endRunaway(id, "The writer stopped responding, so this was ended. Try again.")
    }

    /// Ends a build whose writer hung or would not stop, as failed.
    private func endRunaway(_ id: String, _ why: String) {
        guard builds.first(where: { $0.id == id })?.status == .running, !installing(id) else { return }
        let writer = writers.removeValue(forKey: id)
        writer?.interrupt()
        writer?.stop()
        pendingCode[id] = nil
        seen[id] = nil
        finishBuildQueueSlot(id)
        updateBuild(id) { $0.status = .failed; $0.detail = why }
    }

    /// where each build's folder is made: the app's `mac-builds`, beside `phones/` (never inside a phone's folder)
    private let buildsFolder: URL
    /// the folders made there since the app started, by name: the only ones ever deleted
    private var made: Set<String> = []
    /// builds with work under way in their folder (the template being copied, the check): a folder is not deleted
    /// under it, but as that work ends
    private var busy: Set<String> = []
    private var leaving: Set<String> = []

    private func free(_ id: String) {
        busy.remove(id)
        if leaving.remove(id) != nil, let b = builds.first(where: { $0.id == id }) { discard(b) }
    }

    /// Deletes the folder a build was written in, once the build has left the lists (dismissed, or passed by a later
    /// build of the same app). Only a folder this app made for a build since it started, directly under mac-builds;
    /// never one a build still waits, runs or is being installed from.
    private func discard(_ b: MacBuild) {
        guard b.status != .running, b.status != .queued, !installing(b.id) else { return }
        guard !busy.contains(b.id) else { leaving.insert(b.id); return }
        let folder = b.folder.standardizedFileURL
        guard made.contains(folder.lastPathComponent),
              folder.deletingLastPathComponent().path == buildsFolder.standardizedFileURL.path else { return }
        // a send to the phone that is still open (waiting, offered, on its way) installs the file from this folder
        let inside = folder.path + "/"
        let sending = AppDelegate.shared.promotionService.activePromotions.contains {
            guard let path = $0.artifactPath else { return false }
            return URL(fileURLWithPath: path).standardizedFileURL.path.hasPrefix(inside)
        }
        guard !sending else { return }
        made.remove(folder.lastPathComponent)
        pendingCode[b.id] = nil
        seen[b.id] = nil
        DispatchQueue.global(qos: .utility).async { try? FileManager.default.removeItem(at: folder) }
    }

    /// The builds you dismissed (their cards stay in the chat, where each can be tried again, which writes it anew):
    /// the folders they were written in go. Only builds that failed or were stopped.
    func discardBuilds(_ ids: [String]) {
        for b in builds where ids.contains(b.id) && (b.status == .failed || b.status == .stopped) { discard(b) }
    }

    /// A build that is done takes the place of the earlier ones of the same app for the same phone (or for none yet):
    /// they keep their cards, lose their folders, and are not put on a phone after it.
    private func supersede(by id: String) {
        guard let new = builds.first(where: { $0.id == id }), new.status == .done else { return }
        for i in builds.indices {
            let b = builds[i]
            guard b.id != new.id, b.name == new.name, b.asker == .mac || b.asker == new.asker,
                  b.started < new.started, b.status != .running, b.status != .queued, !b.superseded,
                  !installing(b.id) else { continue }
            builds[i].superseded = true
            discard(builds[i])
        }
    }

    private func updateBuild(_ id: String, _ change: (inout MacBuild) -> Void) {
        guard let i = builds.firstIndex(where: { $0.id == id }) else { return }
        var b = builds[i]
        change(&b)
        // it took from its start to the moment it stopped running; taken up again (the hand-over), it runs on
        let active = b.status == .running || b.status == .queued
        if active { b.ended = nil } else if b.ended == nil { b.ended = Date() }
        let finished = b.status == .done && builds[i].status != .done
        builds[i] = b
        if !active { seen[id] = nil }
        if finished { supersede(by: id) }
        keepCards()
    }

    /// what to say under the composer, if anything
    var notice: String? {
        if signInPhase == .waiting { return ChatGPTSignIn.handoff }
        if signInPhase == .failed, status != .ready { return signInProblem ?? ChatGPTSignIn.Failure.didNotFinish }
        // Inkling answers here: nothing about ChatGPT is asked of the owner
        if answersLocally { return problem }
        if let problem, status != .signIn { return problem }
        switch status {
        case .signIn: return "Sign in to ChatGPT to talk to Violet on this Mac."
        case .failed(let why): return why
        default: return nil
        }
    }

    /// The conversation's items, for the view.
    var items: [ConversationItem] { unifiedItems }

    /// The current chat's words, and the cards of every build this run of the app knows (each names its chat:
    /// the chat's page shows its own, Your apps lists them all).
    /// The window asks for these every time it draws; they are made again only when the words or a build change
    /// (making them reads the disk for each finished build and strips the fences from each build's code).
    var unifiedItems: [ConversationItem] {
        if let itemsCache { return itemsCache }
        let made = buildItems(from: builds)
        itemsCache = made
        return made
    }
    private var itemsCache: [ConversationItem]?

    /// A card as the store kept it (a build of an earlier run of the app, or one a device's own agent ran).
    private func kept(_ c: ChatFile.Card, chat: String?) -> ConversationItem {
        let status: BuildCardState.Status
        switch c.stage {
        case "queued": status = .queued
        case "building", "checking", "installing": status = .running
        case "failed": status = .failed
        case "stopped": status = .stopped
        default: status = .done
        }
        var card = BuildCardState(title: c.title, status: status, position: status == .done ? 4 : 3,
                                  detail: status == .done ? "" : c.words, steps: [], seconds: nil, started: nil,
                                  canStop: false, retryLabel: BuildCardActions.retries(c) ? "try again" : nil)
        card.installed = c.stage == "installed"
        card.appName = c.name.isEmpty ? nil : c.name
        card.sourceWorkspace = c.folder.map { URL(fileURLWithPath: $0) }
        card.deviceID = c.asked == "mac" ? nil : c.asked
        card.previewOnly = c.mission
        card.chat = chat
        card.earlier = YourAppsCatalog.earlierTries(of: c.id, replaces: replacedBy)
        card.place = status == .done ? c.words : ""
        // an app written here says where it is as things stand now (a handset paired since, or no longer), and one
        // that may still go on the handset keeps its keys
        if status == .done, c.preview != .none || c.handset != .none {
            let place = BuildPlace.Card(asked: BuildPlace.Asker(saved: c.asked), mission: c.mission, preview: c.preview,
                                        handset: c.handset, handsetPaired: places?.handsetPaired() ?? false)
            let words = BuildPlace.words(place)
            if !words.isEmpty, c.handset != .failed { card.place = words }
            if Self.asksHandset(c), c.built.map({ FileManager.default.fileExists(atPath: $0) }) == true {
                card.placeKeys = BuildPlace.keys(place).map(\.rawValue)
            }
        }
        return ConversationItem(id: c.id, at: c.at, kind: .build(card))
    }

    /// Whether an app's proposal is held back by its builds: while one runs, or when it came before the newest
    /// build began. A proposal made after the last build (a change to the app) offers its Build again, in this run
    /// or after a restart (saved cards keep their build's start).
    static func proposalHeld(at: Date, builds: [(started: Date, ended: Bool)]) -> Bool {
        guard let newest = builds.map(\.started).max() else { return false }
        if builds.contains(where: { !$0.ended }) { return true }
        return at <= newest
    }

    private func buildItems(from scopedBuilds: [MacBuild]) -> [ConversationItem] {
        // only the latest proposal of each app stands in the chat, and none once that app is being built
        let latest = Dictionary(lines.compactMap { l in l.proposal.map { ($0, l.id) } }, uniquingKeysWith: { _, b in b })
        // (a card the chat saved counts: after a restart its Try again stands, not the plan's Build it)
        let mine = scopedBuilds.filter { $0.chat == chatID }
        let live = Set(mine.map(\.id))
        // a saved card's `at` is its build's start (card(_:)): after a restart it still dates the app's last build
        let saved = (store?.newestFirst ?? []).filter { $0.id == chatID }.flatMap(\.cards).filter { !live.contains($0.id) }
        // a change asked for after a build ("change the colors") is a new proposal for the same app: it stands
        func held(_ title: String, at: Date) -> Bool {
            Self.proposalHeld(at: at, builds: mine.filter { $0.title == title }.map { ($0.started, $0.ended != nil) }
                              + saved.filter { $0.title == title }.map { ($0.at, true) })
        }
        var out: [ConversationItem] = []
        for l in lines {
            out.append(ConversationItem(id: l.id, at: l.at, kind: .message(user: l.user, text: l.text, linkURL: nil, linkLabel: nil),
                                        saidAt: l.saidAt))
            if let steps = l.plan {
                out.append(ConversationItem(id: l.id + "-plan", at: l.at.addingTimeInterval(0.001), kind: .plan(steps)))
            }
            if let title = l.proposal, latest[title] == l.id, !held(title, at: l.at) {
                out.append(ConversationItem(id: l.id + "-build", at: l.at.addingTimeInterval(0.001), kind: .proposal(title: title, brief: l.brief ?? title)))
            }
        }
        // (a kept card names the try it took the place of too: after a restart, or across an app's renamed slug)
        let replaces = replacedBy
        let superseded = Set(replaces.values)
        for b in scopedBuilds where !superseded.contains(b.id) {
            let active = b.status == .running || b.status == .queued
            var card = BuildCardState(title: b.title, status: b.status, position: b.position, detail: b.detail, steps: b.steps,
                                      seconds: active ? nil : (b.ended ?? Date()).timeIntervalSince(b.started),
                                      started: active ? b.started : nil, canStop: active && !installing(b.id),
                                      retryLabel: (b.status == .failed || b.status == .stopped) && !b.fromTools ? "try again" : nil)
            card.code = b.code.isEmpty ? nil : Self.unfenced(b.code)
            card.installed = b.installed
            card.superseded = b.superseded
            card.waitsToInstall = b.status == .done && b.preview == .waiting && !b.superseded
            card.chat = b.chat
            if b.status == .done, !b.superseded, b.preview != .waiting {
                let place = place(of: b)
                card.place = BuildPlace.words(place)
                card.placeKeys = BuildPlace.keys(place).map(\.rawValue)
            }
            card.appName = b.name
            card.sourceWorkspace = b.folder
            card.macPlan = true
            card.deviceID = b.phoneKey
            card.previewOnly = b.previewOnly
            card.earlier = YourAppsCatalog.earlierTries(of: b.id, replaces: replaces)
            // the checked app, as ./build wrote it (the program with its manifest): one file a friend can install
            let built = b.builtBinary ?? b.folder.appendingPathComponent("target/python/\(b.name)")
            // (a build another took the place of loses its folder: a file in there is going, and is not offered)
            let going = b.superseded && built.path.hasPrefix(b.folder.path + "/")
            if b.status == .done, !going, FileManager.default.fileExists(atPath: built.path) { card.file = built }
            out.append(ConversationItem(id: b.id, at: b.started, kind: .build(card)))
        }
        // what devices built, and the cards the store kept that no build of this run stands for (each names its
        // chat: the window shows a card in the chat it belongs to)
        // (a try another took the place of is not drawn again: the newer one carries it in `earlier`)
        var shown = Set(builds.map(\.id)).union(superseded)
        for note in notes where shown.insert(note.card.id).inserted { out.append(kept(note.card, chat: note.chat)) }
        for file in store?.newestFirst ?? [] {
            for c in file.cards where shown.insert(c.id).inserted { out.append(kept(c, chat: file.id)) }
        }
        // an earlier try of an app above a newer one in the same chat offers nothing of its own
        let stale = BuildCardActions.stale(out.compactMap { item in
            guard case .build(let c) = item.kind else { return nil }
            return BuildCardActions.Entry(id: item.id, title: c.title, chat: c.chat, at: item.at)
        })
        for i in out.indices where stale.contains(out[i].id) {
            if case .build(var c) = out[i].kind, c.retryLabel != nil {
                c.retryLabel = nil
                out[i] = ConversationItem(id: out[i].id, at: out[i].at, kind: .build(c))
            }
        }
        return out.sorted { $0.at < $1.at }
    }

    /// Try again on a card the chat saved (an earlier run of the app): what it asked for is asked for again, here.
    func retryKept(_ id: String) -> Bool {
        let saved = notes.map(\.card) + (store?.newestFirst ?? []).flatMap(\.cards)
        guard let c = saved.first(where: { $0.id == id }), BuildCardActions.retries(c) else { return false }
        return build(title: c.title, brief: c.brief ?? c.title, asker: BuildPlace.Asker(saved: c.asked),
                     previewOnly: c.mission, replacing: id)
    }
}

/// Where a ChatGPT sign-in goes: the default browser, opened once per sign-in.
enum ChatGPTBrowser {
    /// Opens the sign-in page in the default browser. A test profile (`VIOLET_AGENT_PROFILE` set) can name a file
    /// in `VIOLET_SIGNIN_BROWSER_LOG` instead: each sign-in then adds one line there with the page's scheme, host,
    /// port and path (never its query, which carries the OAuth state) and no browser opens.
    static func open(_ url: URL) -> Bool {
        if let path = testLog {
            var page = URLComponents(url: url, resolvingAgainstBaseURL: false)
            page?.query = nil
            page?.fragment = nil
            guard let line = page?.string.map({ $0 + "\n" }) else { return false }
            let file = URL(fileURLWithPath: path)
            if let h = try? FileHandle(forWritingTo: file) {
                defer { try? h.close() }
                _ = try? h.seekToEnd()
                try? h.write(contentsOf: Data(line.utf8))
                return true
            }
            return (try? Data(line.utf8).write(to: file)) != nil
        }
        return NSWorkspace.shared.open(url)
    }

    /// the file a test profile logs sign-in pages to instead of opening them
    private static var testLog: String? {
        guard !Store.profile.isEmpty, let path = ProcessInfo.processInfo.environment["VIOLET_SIGNIN_BROWSER_LOG"],
              !path.isEmpty else { return nil }
        return path
    }

    /// Signed in: the browser has the focus, so Violet comes forward (not when no browser opened: a test's log).
    static func comeBack() {
        if testLog == nil { NSApp.activate(ignoringOtherApps: true) }
    }

    /// The button under the conversation for a Mac that is not signed in: sign in, cancel the open one, or try again.
    static func fix(for chat: MacChat) -> (label: String, run: () -> Void) {
        switch chat.signInPhase {
        case .waiting: return ("Cancel sign-in", { chat.cancelSignIn() })
        case .failed: return ("Try again", { chat.signIn() })
        case .idle: return ("Sign in to ChatGPT", { chat.signIn() })
        }
    }
}

/// One live Mac conversation owns a voice task, but the chat owns its card and writer.
/// Ending the call detaches announcements without cancelling the owner's build.
final class MacVoiceBuild {
    private let chat: MacChat
    private let progress: (Int, String) -> Void
    private let finish: (Int, String, String) -> Void
    private var watch: AnyCancellable?
    private var active: (task: Int, id: String)?

    init(chat: MacChat, progress: @escaping (Int, String) -> Void,
         finish: @escaping (Int, String, String) -> Void) {
        self.chat = chat
        self.progress = progress
        self.finish = finish
    }

    func start(_ task: Int, request: String) {
        let brief = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard task > 0, !brief.isEmpty else { return finish(task, "failed", "Please describe the app to build.") }
        if let active {
            if task != active.task { finish(task, "failed", "Another voice build is still running.") }
            return
        }
        let title = LocalBuildAsk.proposal(in: brief)?.title ?? BuildName.of(brief).name
        guard chat.build(title: title, brief: brief, asker: .mac, previewOnly: true),
              let card = chat.builds.last else {
            return finish(task, "failed", "The build couldn’t start. Check the Mac chat for an active build or a sign-in error.")
        }
        active = (task, card.id)
        watch = chat.$builds.map { cards in cards.first { $0.id == card.id } }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] current in
                guard let self, self.active?.id == card.id else { return }
                guard let current else { return self.end("cancelled", "Build removed.") }
                switch current.status {
                case .queued, .running:
                    guard !current.detail.isEmpty, current.detail != self.lastDetail else { return }
                    self.lastDetail = current.detail
                    self.progress(task, current.detail)
                case .failed: self.end("failed", "The build failed. See the build card in Mac chat.")
                case .stopped: self.end("cancelled", "Build stopped.")
                case .done:
                    switch current.preview {
                    case .installed: self.end("done", "The app is installed in Preview.")
                    case .failed: self.end("failed", "The app built, but couldn’t install in Preview.")
                    case .installing: break
                    default: self.end("done", "The app built and is waiting for Preview to be ready.")
                    }
                }
            }
    }

    private var lastDetail = ""
    private func end(_ status: String, _ result: String) {
        guard let active else { return }
        watch = nil
        self.active = nil
        lastDetail = ""
        finish(active.task, status, result)
    }

    func cancel(_ task: Int) {
        guard let active, active.task == task else { return }
        chat.stopBuild(active.id)
    }
}
