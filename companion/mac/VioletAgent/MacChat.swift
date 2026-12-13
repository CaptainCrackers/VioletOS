// Violet with ChatGPT on this Mac: the conversation goes straight to ChatGPT through the signed-in Codex app server
// (the same sign-in the builder uses, on your ChatGPT plan), so the agent talks even with no phone paired and no
// local models. It only talks: a read-only thread with no tools. When a phone's own agent is running, that agent
// answers instead (LiveConversation).
import AppKit
import Combine
import SwiftUI

final class MacChat: ObservableObject {
    struct Line: Identifiable, Equatable, Codable {
        let id: String; let user: Bool; let text: String; let at: Date
        var proposal: String? = nil, brief: String? = nil
        var plan: [String]? = nil
    }
    enum Status: Equatable { case off, starting, signIn, ready, failed(String) }

    static let shared = MacChat(codexHome: AppDelegate.shared.codexHome,
                                workspace: AppDelegate.shared.support.appendingPathComponent("mac-chat"))

    /// the current chat's words, kept on disk so quitting the app never loses them
    @Published private(set) var lines: [Line] = [] { didSet { if lines != oldValue { saveLines(); onConversationChanged?(lines) } } }
    var onConversationChanged: (([Line]) -> Void)?
    /// the ChatGPT account this Mac is signed in with (its email), once ChatGPT has started
    @Published private(set) var account: String?
    /// an earlier chat taken up again: what was said, for ChatGPT with the next message
    private var earlier: String?
    @Published private(set) var streaming: String?
    @Published private(set) var thinking: Date?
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

    /// One of the account's models, for the picker.
    struct ChatModel: Identifiable, Equatable {
        let id: String
        let name: String
        let line: String
        /// the thinking levels it offers, lightest first
        let efforts: [String]
    }
    /// the account's models (from ChatGPT, once it has started), and the one and the thinking level chosen
    @Published private(set) var models: [ChatModel] = []
    @Published private(set) var model = AgentIsolation.defaults.string(forKey: "violet.chat.model") ?? "gpt-6.2-sol"
    @Published private(set) var effort = AgentIsolation.defaults.string(forKey: "violet.chat.effort") ?? "high"
    /// the thinking levels the picker offers ("ultra" hands work to other agents, which a chat without tools has none of)
    static let efforts = ["low", "medium", "high", "xhigh", "max"]
    static func effortName(_ e: String) -> String {
        ["low": "Low", "medium": "Medium", "high": "High", "xhigh": "Extra high", "max": "Max"][e] ?? e.capitalized
    }
    static func effortLine(_ e: String) -> String {
        ["low": "Quick answers, light thinking.", "medium": "Balanced, for everyday questions.",
         "high": "Thinks it through. The default.", "xhigh": "More depth for hard questions.",
         "max": "Thinks longest. The slowest."][e] ?? ""
    }

    /// Answers with this model from the next message on (the chat carries on).
    func choose(model id: String) {
        model = id
        AgentIsolation.defaults.set(id, forKey: "violet.chat.model")
        codex?.use(model: id)
        // a level the new model does not offer falls to the nearest one it does
        if let m = models.first(where: { $0.id == id }), !m.efforts.contains(effort),
           let near = m.efforts.last(where: { (Self.efforts.firstIndex(of: $0) ?? 0) <= (Self.efforts.firstIndex(of: effort) ?? 2) }) ?? m.efforts.first {
            choose(effort: near)
        }
    }

    /// Thinks this hard from the next message on.
    func choose(effort e: String) {
        effort = e
        AgentIsolation.defaults.set(e, forKey: "violet.chat.effort")
        codex?.effort = e
    }

    /// The model menu's entries: the account's models (once ChatGPT has started), the chosen one ticked.
    var pickerModels: [ModelChoice] {
        models.isEmpty
            ? [ModelChoice(id: model, name: model.split(separator: "-").map { $0 == "gpt" ? "GPT" : $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: "-"), line: "", selected: true)]
            : models.map { ModelChoice(id: $0.id, name: $0.name, line: $0.line, selected: $0.id == model) }
    }

    /// The thinking slider: the levels the chosen model offers, and the one chosen.
    var thinkingChoice: ThinkingChoice {
        let offered = models.first(where: { $0.id == model })?.efforts ?? Self.efforts
        return ThinkingChoice(levels: offered.map { .init(id: $0, name: Self.effortName($0), line: Self.effortLine($0)) },
                              selected: effort, pick: { [weak self] in self?.choose(effort: $0) })
    }

    private let codexHome: URL
    private let workspace: URL
    private var codex: Codex?
    private var waiting: [String] = []
    private var partial: [String: String] = [:]
    private var turnTools: Set<String> = []
    private var turnLineIDs: [String] = []
    private var signingIn: ChatGPTSignIn?
    /// someone else shows the answer (the preview): the words so far, then the whole answer
    private var listener: ((_ partial: String?, _ final: String?) -> Void)?

    static let instructions = """
    You are Violet, the agent of the Violet phone (VioletOS, an open phone system on seL4). You are talking in the \
    Violet app on the user's Mac. Answer in a few plain sentences, as you would say them aloud: no headings, no \
    tables, no markdown. Think it through before you answer: a good answer matters more than a fast one.

    Building apps: the app shows a card with a Build button only for a line of exactly this form, as the last line \
    of your answer: BUILD: <short app name> | <one sentence: what it does and how it is used>. Without that line \
    there is no button, so never say "tap Build" or offer to build without it. Write it ONLY when you are proposing \
    an app that has not been built or installed yet: when you propose a new app for their phone (one screen, what a \
    tap does), when they change what an app you proposed should be (with the new description), when they ask you to \
    build one and you have not built or installed it with tools in this turn, and in your first answer to a message \
    that starts with "Mission:" for an app mission (for their own idea, choose one small, useful app yourself). \
    NEVER write a BUILD: line when you already built, installed, or hot-swapped the app in the same turn using \
    tools (`emulator_apps_build`, `emulator_apps_install`, `emulator_os_build_app`, `emulator_apps_hotswap`, etc.) \
    — the app is already built or installed, so a Build button would be redundant. Do not write it in answers that \
    only discuss, ask or chat, and never explain the line. The app builds on their phone or on the VioletOS \
    emulator, so never say you cannot build.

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

    init(codexHome: URL, workspace: URL) {
        self.codexHome = codexHome
        self.workspace = workspace
        // the chat that was open when the app last quit: its words again, and ChatGPT hears them with the next message
        if let data = try? Data(contentsOf: linesFile), let saved = try? JSONDecoder().decode([Line].self, from: data), !saved.isEmpty {
            lines = saved
            earlier = saved.map { ($0.user ? "Me: " : "You: ") + $0.text }.joined(separator: "\n")
        }
    }

    private var linesFile: URL { workspace.appendingPathComponent("current-chat.json") }

    private func saveLines() {
        try? FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        try? JSONEncoder().encode(lines).write(to: linesFile, options: .atomic)
    }

    var busy: Bool { thinking != nil || streaming != nil }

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
        guard let binary = Codex.cloudBinary() else {
            status = .failed("Codex isn’t on this Mac, so ChatGPT can’t answer here.")
            return
        }
        let login = CodexLogin(home: codexHome, binary: binary)
        try? login.prepare()
        try? FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let localRepo: URL? = AppDelegate.shared.effectiveLocalRepo ?? Emulator.shared.osWorkspaceURL
        let chatWorkspace = localRepo ?? workspace
        let chatSandbox = localRepo != nil ? "workspace-write" : "read-only"
        // the model and thinking level chosen in the picker (by default ChatGPT's newest, thinking it through on the
        // standard tier: a real answer, not an instant one); a change applies from the next message
        let c = Codex("chat", workspace: chatWorkspace, instructions: Self.instructions, tools: CapabilityCatalog.codexTools(for: .macChat), sandbox: chatSandbox, effort: effort, fast: false)
        c.onTool = { [weak self] name, args, done in
            self?.recordTurnTool(name)
            Task {
                let context = await MainActor.run { () -> CapabilityExecutionContext in
                    let host = AppDelegate.shared
                    return CapabilityExecutionContext(
                        caller: .macChat,
                        supportDirectory: Emulator.shared.supportDirectory,
                        activeWorkspace: host.emulatorTenant?.workspace,
                        localRepo: host.effectiveLocalRepo ?? localRepo,
                        activePhoneKey: host.emulatorPhone?.key,
                        isEmulatorTarget: true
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
        c.use(model: model)
        c.modelPerTurn = true
        c.onModels = { [weak self] list in
            guard let self, self.codex === c else { return }
            self.models = list.compactMap { m in
                guard let id = m["id"] as? String else { return nil }
                let offered = ((m["supportedReasoningEfforts"] as? [[String: Any]]) ?? []).compactMap { $0["reasoningEffort"] as? String }
                return ChatModel(id: id, name: m["displayName"] as? String ?? id, line: m["description"] as? String ?? "",
                                 efforts: Self.efforts.filter { offered.isEmpty || offered.contains($0) })
            }
            // a model kept from before that the account no longer offers gives way to the one ChatGPT chose
            if !self.models.contains(where: { $0.id == self.model }) { self.model = c.model }
        }
        c.onDelta = { [weak self] item, delta in
            guard let self, self.codex === c else { return }
            self.partial[item, default: ""] += delta
            // the build line is for the app, not for reading: it never shows while the answer streams
            let shown = Self.split(self.partial[item] ?? "").text
            if let listener = self.listener { listener(shown, nil); return }
            self.thinking = nil
            self.streaming = shown
        }
        c.onMessage = { [weak self] item, text in
            guard let self, self.codex === c else { return }
            self.partial.removeValue(forKey: item)
            let suppressProposal = Self.shouldSuppressProposal(forInvokedTools: self.turnTools)
            if let listener = self.listener {
                self.listener = nil
                let delivered = suppressProposal ? Self.split(text, suppressProposal: true).text : text
                listener(nil, delivered)
                return
            }
            self.settledID = item
            self.streaming = nil
            self.thinking = nil
            let (said, proposal) = Self.split(text, suppressProposal: suppressProposal)
            self.turnLineIDs.append(item)
            self.lines.append(Line(id: item, user: false, text: said, at: Date(), proposal: proposal?.title, brief: proposal?.brief,
                                   plan: proposal == nil ? Self.plan(text) : nil))
        }
        c.onTurnEnd = { [weak self] ok in
            guard let self, self.codex === c else { return }
            self.turnTools.removeAll()
            self.turnLineIDs.removeAll()
            if let listener = self.listener {
                self.listener = nil
                listener(nil, self.partial.values.first ?? (ok ? "" : "ChatGPT didn’t finish that answer."))
                self.partial = [:]
                return
            }
            self.thinking = nil
            if let left = self.streaming {
                // a stream that ended without its message: keep what came
                self.streaming = nil
                self.lines.append(Line(id: UUID().uuidString, user: false, text: left, at: Date()))
            }
            self.sendNext()
        }
        c.onStop = { [weak self] in
            guard let self, self.codex === c else { return }
            self.codex = nil
            self.thinking = nil
            self.turnTools.removeAll()
            self.turnLineIDs.removeAll()
            if self.status == .ready || self.status == .starting { self.status = .failed("ChatGPT stopped on this Mac. Send again to restart it.") }
        }
        codex = c
        status = .starting
        let launchCodex = {
            c.start(login: login, account: { [weak self, weak c] signedIn in
                guard let self, let c, self.codex === c else { return }
                if !signedIn { self.status = .signIn; self.account = nil } else { self.account = c.accountEmail }
            }, ready: { [weak self] error in
                guard let self, self.codex === c else { return }
                if let error {
                    if self.status != .signIn { self.status = .failed(error) }
                    if let listener = self.listener {
                        self.listener = nil
                        listener(nil, self.status == .signIn ? "Sign in to ChatGPT first: the model menu has Sign in." : "ChatGPT couldn’t start here: \(error)")
                    }
                    self.thinking = nil
                    c.stop()
                    self.codex = nil
                    return
                }
                self.status = .ready
                let said = self.waiting
                self.waiting = []
                for text in said { c.say(text) }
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

    private func recordTurnTool(_ name: String) {
        turnTools.insert(name)
        guard Self.shouldSuppressProposal(forInvokedTools: turnTools), !turnLineIDs.isEmpty else { return }
        let ids = Set(turnLineIDs)
        for i in lines.indices where ids.contains(lines[i].id) && lines[i].proposal != nil {
            lines[i].proposal = nil
            lines[i].brief = nil
        }
    }

    /// An answer from ChatGPT shown by someone else (the preview); nothing is added to this chat's lines.
    func ask(_ text: String, _ update: @escaping (_ partial: String?, _ final: String?) -> Void) {
        if codex?.activeTurn == nil {
            turnTools.removeAll()
            turnLineIDs.removeAll()
        }
        listener = update
        let said = earlier.map { "Earlier in this chat:\n\($0)\n\nNow: \(text)" } ?? text
        earlier = nil
        if status == .ready, let codex { codex.say(said) } else { waiting.append(said); start() }
    }

    /// whether ChatGPT can answer here (Codex is on this Mac)
    static var available: Bool {
        if let fixture = ChatGPTFixture.from(ProcessInfo.processInfo.environment) { return fixture != .missing }
        return Codex.cloudBinary() != nil
    }

    func send(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        // always after what stands (a chat taken up again is dated from the moment it was)
        let at = max(Date(), (lines.last?.at ?? .distantPast).addingTimeInterval(0.001))
        lines.append(Line(id: UUID().uuidString, user: true, text: text, at: at))
        thinking = Date()
        // a chat taken up again: ChatGPT gets what was said before with the first new message
        let said = earlier.map { "Earlier in this chat:\n\($0)\n\nNow: \(text)" } ?? text
        earlier = nil
        if codex?.activeTurn == nil {
            turnTools.removeAll()
            turnLineIDs.removeAll()
        }
        if status == .ready, let codex { codex.say(said) } else { waiting.append(said); start() }
    }

    /// Cmd-Return: after the answer being written
    func queue(_ text: String) {
        if busy { queued.append(QueuedMessage(text: text)) } else { send(text) }
    }

    func sendNow(_ id: UUID) {
        guard let i = queued.firstIndex(where: { $0.id == id }) else { return }
        send(queued.remove(at: i).text)
    }

    func remove(_ id: UUID) { queued.removeAll { $0.id == id } }

    private func sendNext() {
        guard !busy, !queued.isEmpty else { return }
        send(queued.removeFirst().text)
    }

    func newChat() {
        let shouldRestart = codex != nil || status == .ready || status == .starting
        codex?.interrupt()
        codex?.stop()
        codex = nil
        // a new chat does not sign anyone in: signed out stays signed out, with its Sign in button
        if status != .signIn { status = .off }
        lines = []
        earlier = nil
        streaming = nil
        thinking = nil
        queued = []
        partial = [:]
        turnTools.removeAll()
        turnLineIDs.removeAll()
        if shouldRestart {
            start()
        }
    }

    /// End this provider session without discarding the visible current chat.
    func pause() {
        let previous = codex
        codex = nil
        previous?.interrupt()
        previous?.stop()
        if status != .signIn { status = .off }
        waiting = []
        queued = []
        streaming = nil
        thinking = nil
        partial = [:]
        listener = nil
        turnTools.removeAll()
        turnLineIDs.removeAll()
    }

    /// A private device chat receives only that device's current conversation.
    func setConversationContext(_ saved: [SavedLine]) {
        pause()
        earlier = saved.isEmpty ? nil : saved.map { ($0.user ? "Me: " : "You: ") + $0.text }.joined(separator: "\n")
    }

    /// Takes up an earlier chat: its words stand again and the next message carries them to ChatGPT.
    func resume(_ saved: [SavedLine]) {
        newChat()
        let now = Date()
        // dated from now, in their order: the current chat shows what was said since it began
        lines = saved.enumerated().map { i, l in Line(id: UUID().uuidString, user: l.user, text: l.text, at: now.addingTimeInterval(Double(i + 1) * 0.001)) }
        earlier = saved.map { ($0.user ? "Me: " : "You: ") + $0.text }.joined(separator: "\n")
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
    func signOut() {
        codex?.stop()
        codex = nil
        if fixture != nil { account = nil; status = .signIn; return }
        guard let binary = Codex.cloudBinary() else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: binary)
        p.arguments = ["logout"]
        p.environment = ProcessInfo.processInfo.environment.merging(["CODEX_HOME": codexHome.path]) { _, new in new }
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
        account = nil
        status = .signIn
    }

    /// ChatGPT sign-in in the browser (the Codex app server's own login, with the app's Codex home; no Terminal);
    /// when it ends well, ChatGPT starts. A Mac already signed in starts at once and no browser opens.
    func signIn() {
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
                    self.codex?.stop()
                    self.codex = nil
                    self.status = .off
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

    // MARK: building without a phone

    /// An app written on this Mac while no phone can build it: Codex writes its real source in a folder of its own,
    /// and the chat shows each step and the code as it is written. It goes on the phone (or the emulator) once one
    /// is paired, built there by the phone's own builder.
    struct MacBuild: Identifiable {
        let id: String
        let jobID: UUID
        let title: String
        let brief: String
        let started: Date
        let folder: URL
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
        /// on a phone at the end
        var installed = false
        /// paired phone key this build belongs to (nil when started before a phone was paired)
        var phoneKey: String? = nil
        /// pre-built binary path so handOff and installMacApp never run MacAppBuild.run twice
        var builtBinary: URL? = nil
    }

    @Published private(set) var builds: [MacBuild] = []
    private var writers: [String: Codex] = [:]

    /// installs a checked app on a paired phone: name, title, the folder it was written in, optional pre-built binary, and callback
    typealias Installer = (_ name: String, _ title: String, _ folder: URL, _ builtBinary: URL?, _ done: @escaping (Bool, String) -> Void) -> Void

    private static func normalizedAppSlug(from title: String) -> String {
        let ascii = title.lowercased().unicodeScalars.filter {
            ($0.value >= 97 && $0.value <= 122)
                || ($0.value >= 48 && $0.value <= 57)
                || $0 == "_"
                || $0 == "-"
        }
        let raw = String(String.UnicodeScalarView(ascii).prefix(12))
        let candidate = raw.isEmpty ? "app" : raw
        return (try? CapabilityPathValidator.validateAppName(candidate)) ?? "app"
    }

    func build(title: String, brief: String, phoneKey: String? = nil, install: Installer? = nil) {
        let name = Self.normalizedAppSlug(from: title)
        // Red-Team #9: dedupe active builds by normalized package slug + target workspace/phoneKey.
        guard !builds.contains(where: {
            $0.name == name && $0.phoneKey == phoneKey && ($0.status == .running || $0.status == .queued)
        }) else { return }
        guard let binary = Codex.cloudBinary() else {
            status = .failed("Codex isn’t on this Mac, so nothing can be written here.")
            return
        }
        let id = UUID().uuidString
        let jobID = UUID()
        let folder = workspace.deletingLastPathComponent().appendingPathComponent("mac-builds/\(name)-\(id.prefix(6))")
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
            phoneKey: phoneKey
        )
        builds.append(b)
        installers[id] = install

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
                """, tools: [], sandbox: "read-only", effort: "high", fast: false)
                c.onActivity = { [weak self] a in
                    if a == "thinking" { self?.updateBuild(id) { if $0.code.isEmpty { $0.detail = "Thinking it through" } } }
                }
                c.onDelta = { [weak self] _, delta in
                    guard let self else { return }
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
                    c?.say("Write this app: \(title). \(brief)")
                })
            }
        }
    }

    private var installers: [String: Installer] = [:]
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
            if !b.steps.contains(where: { $0.hasPrefix("Wrote it") }) { b.steps.append("Wrote it: \(lines) lines of Python") }
            b.detail = "Checking it on this Mac"
            b.position = 3
        }
        let built = await MacAppBuild.run(b.name, in: b.folder)
        guard builds.first(where: { $0.id == id })?.status == .running else {
            finishWriter(id)
            finishBuildQueueSlot(id)
            return
        }
        guard built.ok, let builtPath = built.path else {
            if b.fixes < 2, let writer = writers[id] {
                // the error goes back to the writer once or twice: it answers with the whole file again
                updateBuild(id) { b in b.fixes += 1; b.code = ""; b.steps.append("Fixing what the check found"); b.detail = "Fixing it" }
                writer.say("The build failed with this. Answer with the corrected main.py only.\n\n\(built.error)")
                return
            }
            finishWriter(id)
            finishBuildQueueSlot(id)
            return updateBuild(id) { $0.status = .failed; $0.detail = "It didn’t pass its check: " + String(built.error.suffix(300)) }
        }
        finishWriter(id)

        // Sync sources & raw built artifact into the target phone's workspace inside the build queue slot
        // so YourAppsCatalog & SourcePeek stay in sync without racing AgentModel.startBuild.
        let builtURL = URL(fileURLWithPath: builtPath)
        var installFolder = b.folder
        var installBinaryURL = builtURL
        if let key = b.phoneKey ?? AppDelegate.shared.shownPhone?.key,
           let targetWorkspace = AppDelegate.shared.tenants[key]?.workspace {
            do {
                let synced = try await AppBuildDeployPipeline.syncBuiltAppToWorkspace(
                    name: b.name,
                    from: b.folder,
                    to: targetWorkspace,
                    builtBinaryURL: builtURL
                )
                installFolder = targetWorkspace
                installBinaryURL = synced.binaryURL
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
            b.builtBinary = installBinaryURL
        }
        guard let install = installers[id] else {
            return updateBuild(id) { $0.status = .done; $0.position = 3 }
        }
        updateBuild(id) { $0.detail = "Putting it on your phone"; $0.position = 3.6 }
        inFlightHandOff.insert(id)
        install(b.name, b.title, installFolder, installBinaryURL) { [weak self] ok, text in
            DispatchQueue.main.async {
                self?.inFlightHandOff.remove(id)
                if ok { self?.handed.insert(id) }
                self?.updateBuild(id) { b in
                    b.status = ok ? .done : .failed
                    b.position = ok ? 4 : 3.6
                    b.installed = ok
                    b.detail = ok ? "" : text
                }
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

    private var handed: Set<String> = []
    private var inFlightHandOff: Set<String> = []

    /// Installs the apps checked here before a phone was paired, once each.
    /// Marks `handed` only after install succeeds (Red-Team #12).
    func handOff(_ install: @escaping Installer, phoneKey: String? = nil) {
        for b in builds where b.status == .done && !b.installed && !handed.contains(b.id) && !inFlightHandOff.contains(b.id)
            && (b.phoneKey == nil || b.phoneKey == phoneKey) {
            inFlightHandOff.insert(b.id)
            let id = b.id
            let builtBinary = b.builtBinary ?? b.folder.appendingPathComponent("target/python/\(b.name)")
            updateBuild(id) {
                $0.detail = "Putting it on your phone"
                $0.status = .running
                $0.position = 3.6
                if let phoneKey { $0.phoneKey = phoneKey }
            }
            install(b.name, b.title, b.folder, builtBinary) { [weak self] ok, text in
                DispatchQueue.main.async {
                    self?.inFlightHandOff.remove(id)
                    if ok {
                        self?.handed.insert(id)
                    }
                    self?.updateBuild(id) { b in
                        b.status = ok ? .done : .failed
                        b.installed = ok
                        b.position = ok ? 4 : 3.6
                        b.detail = ok ? "" : text
                    }
                }
            }
        }
    }

    func stopBuild(_ id: String) {
        // Already on its way to the phone, which installs it.
        guard !inFlightHandOff.contains(id) else { return }
        let writer = writers.removeValue(forKey: id)
        writer?.interrupt()
        writer?.stop()
        finishBuildQueueSlot(id)
        updateBuild(id) { $0.status = .stopped; $0.detail = "Stopped." }
    }

    private func updateBuild(_ id: String, _ change: (inout MacBuild) -> Void) {
        guard let i = builds.firstIndex(where: { $0.id == id }) else { return }
        change(&builds[i])
    }

    /// what to say under the composer, if anything
    var notice: String? {
        if signInPhase == .waiting { return ChatGPTSignIn.handoff }
        if signInPhase == .failed, status != .ready { return signInProblem ?? ChatGPTSignIn.Failure.didNotFinish }
        switch status {
        case .signIn: return "Sign in to ChatGPT to talk to Violet on this Mac."
        case .failed(let why): return why
        default: return nil
        }
    }

    /// The conversation's items, for the view.
    var items: [ConversationItem] { items(forPhoneKey: nil) }

    /// All conversation items across all builds, preserving each build's target `deviceID`.
    var unifiedItems: [ConversationItem] {
        buildItems(from: builds)
    }

    /// The conversation's items scoped to a selected paired phone (or unpaired when `phoneKey == nil`).
    func items(forPhoneKey phoneKey: String?) -> [ConversationItem] {
        let scopedBuilds = builds.filter { b in
            guard let key = b.phoneKey else { return true }
            return key == phoneKey
        }
        return buildItems(from: scopedBuilds)
    }

    private func buildItems(from scopedBuilds: [MacBuild]) -> [ConversationItem] {
        // only the latest proposal of each app stands in the chat, and none once that app is being built
        let latest = Dictionary(lines.compactMap { l in l.proposal.map { ($0, l.id) } }, uniquingKeysWith: { _, b in b })
        let building = Set(scopedBuilds.map(\.title))
        var out: [ConversationItem] = []
        for l in lines {
            out.append(ConversationItem(id: l.id, at: l.at, kind: .message(user: l.user, text: l.text, linkURL: nil, linkLabel: nil)))
            if let steps = l.plan {
                out.append(ConversationItem(id: l.id + "-plan", at: l.at.addingTimeInterval(0.001), kind: .plan(steps)))
            }
            if let title = l.proposal, latest[title] == l.id, !building.contains(title) {
                out.append(ConversationItem(id: l.id + "-build", at: l.at.addingTimeInterval(0.001), kind: .proposal(title: title, brief: l.brief ?? title)))
            }
        }
        for b in scopedBuilds {
            let active = b.status == .running || b.status == .queued
            var card = BuildCardState(title: b.title, status: b.status, position: b.position, detail: b.detail, steps: b.steps,
                                      seconds: active ? nil : Date().timeIntervalSince(b.started),
                                      started: active ? b.started : nil, canStop: active && !inFlightHandOff.contains(b.id),
                                      retryLabel: b.status == .failed || b.status == .stopped ? "try again" : nil)
            card.code = b.code.isEmpty ? nil : Self.unfenced(b.code)
            card.installed = b.installed
            card.appName = b.name
            card.macPlan = true
            card.deviceID = b.phoneKey
            // the checked app, as ./build wrote it (the program with its manifest): one file a friend can install
            let built = b.builtBinary ?? b.folder.appendingPathComponent("target/python/\(b.name)")
            if b.status == .done, FileManager.default.fileExists(atPath: built.path) { card.file = built }
            out.append(ConversationItem(id: b.id, at: b.started, kind: .build(card)))
        }
        return out.sorted { $0.at < $1.at }
    }
}

/// The window with no phone's agent: the same unified conversation, with ChatGPT answering from this Mac.
struct MacConversation: View {
    @ObservedObject var chat: MacChat
    @ObservedObject private var chats = ChatStore.forSupport(AppDelegate.shared.support)
    @ObservedObject private var onboarding = AppDelegate.shared.onboarding
    @ObservedObject private var host = AppDelegate.shared
    @State private var draft = ""
    let pair: () -> Void

    /// Local models alone were chosen at setup: ChatGPT does not answer here, and nothing asks for it. What stands
    /// in the chat's place is the wait: the download, then a phone (or the emulator) for the local chat to run through.
    private var localWait: (hint: String, fix: (label: String, run: () -> Void))? {
        guard onboarding.record.path == .local else { return nil }
        if host.modelInstallSnapshot.localVoiceGroup.phase.isTerminalReady {
            return (LocalWait.needsPhone, (LocalWait.startEmulator, { ShellRouter.shared.pending = .emulator }))
        }
        let wait = LocalWait.waiting(host.modelInstallSnapshot)
        return (wait.hint, (wait.label, { ShellRouter.shared.pending = .models }))
    }

    var body: some View {
        AgentShell(state: state, actions: actions, chats: chats, draft: $draft, phone: nil, pair: pair) {
            Text("No phone paired yet. Until it is, ChatGPT answers from this Mac, on your plan.")
                .font(Violet.text(13.5)).foregroundStyle(Violet.inkSoft)
        }
            .onAppear {
                syncUnifiedStore()
                chat.start()
            }
            .onChange(of: chat.lines) { _, _ in
                syncUnifiedStore()
            }
            .onChange(of: chat.status) { _, now in
                if now == .off && localWait == nil {
                    chat.start()
                }
            }
    }

    private func syncUnifiedStore() {
        guard PreviewScreen.requested == nil, Snapshot.directory == nil else { return }
        let mapped = chat.lines.map {
            UnifiedChatSourceLine(id: $0.id, user: $0.user, text: $0.text, at: $0.at, sourceKey: "mac")
        }
        chats.syncSource(key: "mac", lines: mapped) { Mission.named($0)?.name }
    }

    private var state: ConversationState {
        var s = ConversationState()
        s.phoneName = "this Mac"
        s.online = true
        if !MacChat.available {
            s.canCompose = false
            s.composeHint = "ChatGPT is unavailable on this Mac. Set up local models in Settings → Models."
        } else if case .failed(let why) = chat.status {
            s.canCompose = false
            s.composeHint = why
        } else if chat.status == .ready {
            s.canCompose = true
            s.composeHint = ""
        } else if chat.status == .signIn {
            s.canCompose = false
            s.composeHint = chat.signInPhase == .idle ? "Sign in to ChatGPT to talk here." : (chat.notice ?? "")
        } else {
            s.canCompose = false
            s.composeHint = "Connecting to ChatGPT…"
        }
        s.chatReady = chat.status == .ready
        if let localWait {
            s.canCompose = false
            s.chatReady = false
            s.composeHint = localWait.hint
        }
        s.items = mergedMacItems
        s.streaming = chat.streaming
        s.live = chat.thinking.map { LiveRun(detail: "Thinking", started: $0, steps: []) }
        s.queued = chat.queued
        s.settledID = chat.settledID
        s.notice = chat.notice
        s.chatGPT = chat.status == .signIn ? false : (chat.status == .ready ? true : nil)
        // no phone: ChatGPT is the one provider here; its models under it, and how hard it thinks
        s.models = [ModelChoice(id: "chatgpt", name: "ChatGPT", line: "Answers on your ChatGPT plan.", selected: true)]
        s.modelOptions = ModelOptions(models: chat.pickerModels, pick: { chat.choose(model: $0) })
        s.thinking = chat.thinkingChoice
        if localWait != nil {
            // local models alone were chosen: the picker names them, not ChatGPT
            s.models = [ModelChoice(id: "local", name: "Local", line: "Runs on this Mac.", selected: true)]
            s.modelOptions = nil
            s.thinking = nil
        }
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
                id: "persisted-\(chats.live?.id.uuidString ?? "live")-\(i)",
                at: safeAt,
                kind: .message(user: line.user, text: line.text, linkURL: nil, linkLabel: nil)
            ))
        }
        out.append(contentsOf: liveItems)
        return out.sorted { $0.at < $1.at }
    }

    private var actions: ConversationActions {
        var a = ConversationActions()
        a.send = { chat.send($0) }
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
        a.stopBuild = { chat.stopBuild($0) }
        a.resume = { chat.resume($0) }
        a.signIn = { chat.signIn() }
        a.signOut = { chat.signOut() }
        a.accountName = chat.account
        a.retryBuild = { id in
            if let b = chat.builds.first(where: { $0.id == id }) { chat.build(title: b.title, brief: b.brief) }
            return true
        }
        a.addModel = { if chat.status == .signIn { chat.signIn() } else { pair() } }
        if chat.status == .signIn { a.fix = ChatGPTBrowser.fix(for: chat) }
        if let localWait { a.fix = localWait.fix }
        return a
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
