// Which model answers: the one rule behind the menus and every send, the choices and lists kept for it, the typed
// chat's turn, and what Codex is asked for each turn (against a fake app server: this binary, run as its child).
import Foundation

// No Chariot credentials are used by the synthetic child.
enum AgentSetupTool {
    static func withoutChariot(_ environment: [String: String]) -> [String: String] { environment }
}

/// Defaults kept in memory: a suite would leave a file in the person's Preferences.
final class MemoryDefaults: UserDefaults {
    private var kept: [String: Any] = [:]
    override func object(forKey key: String) -> Any? { kept[key] }
    override func data(forKey key: String) -> Data? { kept[key] as? Data }
    override func string(forKey key: String) -> String? { kept[key] as? String }
    override func set(_ value: Any?, forKey key: String) { kept[key] = value }
    override func removeObject(forKey key: String) { kept[key] = nil }
}

@main
enum ModelSelectionHost {
    private static func fail(_ message: String, _ line: UInt) -> Never {
        fputs("FAIL (line \(line)): \(message)\n", stderr)
        exit(1)
    }
    private static func check(_ ok: Bool, _ message: String, line: UInt = #line) { if !ok { fail(message, line) } }
    private static func same<T: Equatable>(_ a: T, _ b: T, _ message: String, line: UInt = #line) {
        if a != b { fail("\(message) (expected \(b), got \(a))", line) }
    }

    static func main() throws {
        if CommandLine.arguments.contains("app-server") { return FakeCodex.serve() }
        // the fake Codex: `codex debug models` (CodexDirectTools) answers at once with no catalog
        if CommandLine.arguments.dropFirst().first == "debug" { exit(1) }
        parsing()
        chatGPTMatrix()
        broMatrix()
        broReplies()
        voiceFailures()
        turns()
        try choicesKept()
        try accounts()
        try refusals()
        try lists()
        try broChoices()
        try codexTurns()
        print("ModelSelectionHost: ok")
    }

    // MARK: lists

    private static let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private static let ada = ChatGPTAccount(email: "ada@example.invalid", workspace: "w1")
    private static let bob = ChatGPTAccount(email: "bob@example.invalid", workspace: "w2")
    private static let sol = CatalogModel(id: "gpt-6.2-sol", name: "GPT-6.2 Sol", line: "Everyday work.", efforts: ["low", "medium", "high", "xhigh"], defaultEffort: "medium")
    private static let terra = CatalogModel(id: "gpt-6.1-terra", name: "GPT-6.1 Terra", efforts: ["low", "medium"], defaultEffort: "medium")
    private static let plain = CatalogModel(id: "gpt-plain", name: "GPT-plain")
    private static func catalog(_ models: [CatalogModel], at: Date = t0, client: String? = "x/0.170.0") -> ModelCatalog {
        ModelCatalog(account: ada, client: client, models: models, checkedAt: at)
    }

    private static func parsing() {
        same(CatalogModel.displayName("GPT-6.2-Sol"), "GPT-6.2 Sol", "a listed name")
        same(CatalogModel.displayName("gpt-6-astra"), "GPT-6 Astra", "an id")
        same(CatalogModel.displayName("codex-mini"), "codex-mini", "another family stays as it is")
        func row(_ id: String, _ more: [String: Any] = [:]) -> [String: Any] { ["id": id, "displayName": id].merging(more) { _, b in b } }
        func efforts(_ e: [String]) -> [[String: Any]] { e.map { ["reasoningEffort": $0] } }
        let got = CatalogModel.list([
            row("gpt-6.2-sol", ["supportedReasoningEfforts": efforts(["high", "ultra", "low"])]),
            row("gpt-hidden", ["hidden": true]),
            row("gpt-words", ["inputModalities": ["text"]]),
            row("gpt-ultra", ["supportedReasoningEfforts": efforts(["ultra"])]),
            row("gpt-plain", ["inputModalities": ["text", "image"]]),
        ])
        same(got.map(\.id), ["gpt-6.2-sol", "gpt-plain"], "hidden, text-only and unknown-level models are left out")
        same(got[0].efforts, ["low", "high"], "levels lightest first, without ultra")
        same(ModelEffort.nearest("max", in: ["low", "high"]), "high", "the nearest lighter level")
        same(ModelEffort.nearest("low", in: ["high", "max"]), "high", "else the lightest")
    }

    // MARK: ChatGPT

    private static func chatGPTMatrix() {
        func make(_ path: ChatPath, _ change: (inout ModelDecisionInput) -> Void = { _ in }) -> ModelDecision {
            var i = ModelDecisionInput(backend: .codex, path: path)
            i.signedIn = true
            i.time = { _ in "noon" }
            change(&i)
            return ModelDecision.make(i)
        }
        let bench = Bench()
        let choices = bench.open()
        func thinking(_ d: ModelDecision) -> ThinkingChoice { d.thinking(.codex, choices, path: .voiceWorker)! }
        // the reported bug: ChatGPT chosen, speech on, voice models installed, nothing picked, no list yet
        let voice = make(.voiceWorker)
        check(!voice.rows.isEmpty, "ChatGPT by voice has a list")
        same(voice.levels, ModelEffort.known, "and a thinking key")
        same(voice.keyLabel, "GPT-6.1 Terra", "which names the model in force")
        same(ModelDecision.shortKey("ChatGPT", "GPT-6.1 Terra"), "GPT-6.1 Terra", "and a narrow window still reads it")
        same(voice.route, ModelRoute(model: "gpt-6.1-terra", effort: "medium"), "nobody picked: by voice")
        check(voice.canSend, "and it sends")
        same(make(.typedChat).route, ModelRoute(model: "gpt-6.2-sol", effort: "high"), "nobody picked: typed")

        // the same list and the same pick wherever ChatGPT answers
        for path in [ChatPath.voiceWorker, .typedChat] {
            let d = make(path) { $0.catalog = catalog([sol, terra, plain]); $0.choice = ModelRoute(model: "gpt-6.2-sol", effort: "xhigh") }
            same(d.rows.map(\.id), ["gpt-6.2-sol", "gpt-6.1-terra", "gpt-plain"], "every listed model")
            same(d.rows.filter(\.selected).map(\.id), ["gpt-6.2-sol"], "one is ticked")
            same(d.levels, sol.efforts, "the levels of that model")
            same(d.level, "xhigh", "the level chosen")
            same(d.notes, [ModelDecision.buildsNote], "builds are told apart")
            same(d.status, "Last checked noon.", "when the list was checked")
            check(d.canSend && d.canRefresh, "sends and refreshes")
        }

        let unlevelled = make(.typedChat) { $0.catalog = catalog([plain]); $0.choice = ModelRoute(model: "gpt-plain", effort: "high") }
        same(unlevelled.route, ModelRoute(model: "gpt-plain", effort: nil), "a model without levels is asked without one")
        check(unlevelled.levels.isEmpty && unlevelled.canSend, "and has no thinking key")

        let gone = make(.voiceWorker) { $0.catalog = catalog([terra]); $0.choice = ModelRoute(model: "gpt-6.2-sol", effort: "high") }
        same(gone.route?.model, "gpt-6.2-sol", "a removed choice is kept, never replaced")
        same(gone.rows.first, .init(id: "gpt-6.2-sol", name: "GPT-6.2 Sol", selected: true, unavailable: true), "and shown unavailable")
        same(gone.refusal, "GPT-6.2 Sol isn’t available on your ChatGPT account right now. Choose another model.", "sending is refused")
        check(!make(.voiceWorker) { $0.catalog = catalog([sol]) }.canSend, "also for the usual model nobody picked")

        let level = make(.voiceWorker) { $0.catalog = catalog([terra]); $0.choice = ModelRoute(model: "gpt-6.1-terra", effort: "max") }
        same(level.refusal, "GPT-6.1 Terra no longer offers Max thinking. Choose another level.", "a removed level")
        same(level.levels, ["low", "medium"], "the others can be chosen")
        let key = thinking(level)
        same(key.levels.map(\.name), ["Low", "Medium", "Max"], "the one chosen stays in the menu")
        same(key.levels.map(\.unavailable), [false, false, true], "marked as not offered")
        same(key.current?.name, "Max", "and the key names it")
        same(key.needle, nil, "without pointing at another level")
        same(thinking(make(.voiceWorker) { $0.catalog = catalog([terra]) }).needle, 4, "a level that is offered has its place")
        let none = make(.voiceWorker) { $0.catalog = catalog([terra]); $0.choice = ModelRoute(model: terra.id, effort: nil) }
        same(none.level, "medium", "with no level chosen the key shows the one the model uses")
        same(none.route?.effort, nil, "and the message still leaves it to the model")

        let failed = make(.voiceWorker) { $0.list = .failed; $0.choice = ModelRoute(model: "gpt-6.2-sol", effort: "high") }
        check(failed.canSend && !failed.rows.isEmpty, "no list says nothing about what was removed")
        same(failed.status, "Couldn’t get your ChatGPT models. Check your connection, then refresh.", "and says so")
        same(make(.voiceWorker) { $0.list = .failed; $0.catalog = catalog([terra]) }.status, "Couldn’t refresh. Showing the list from noon.", "an older list")
        same(make(.voiceWorker) { $0.list = .refreshing }.status, "Checking models…", "while it is fetched")

        let out = make(.typedChat) { $0.signedIn = false }
        check(out.rows.isEmpty && !out.canSend && !out.canRefresh, "signed out there is nothing to choose")
        check(!make(.voiceWorker) { $0.accountKnown = false }.canRefresh, "nor to refresh before an account is known")
        // a refusal speaks for itself for as long as it stands; another failure keeps its sentence
        same(out.notice("Sign in again."), nil, "no copy of a refusal is kept")
        same(voice.notice("Too busy."), "Too busy.", "a failure that refuses nothing is")
        // the sign-in, for the composer and the model menu
        same(CodexSignIn.inBrowser.hint, "Sign in to ChatGPT to send messages here.", "a sign-in that is open")
        same(CodexSignIn.checking.hint, "Connecting to ChatGPT…", "one being checked")
        same(CodexSignIn.signedIn.hint, nil, "signed in, something else is awaited")
        same([CodexSignIn.checking, .required, .inBrowser, .signedIn].map(\.asksOnPick), [false, true, false, false],
             "choosing ChatGPT again leaves an open sign-in alone")
        let other = make(.voiceWorker) { $0.accountChanged = true }
        same(other.refusal, "You’re signed in to a different ChatGPT account. Start a new chat to continue.", "another account")
        check(other.needsNewChat && !other.rows.isEmpty, "a new chat helps; the list stays")
        let old = make(.voiceWorker) { $0.catalog = catalog([sol]); $0.choice = ModelRoute(model: "gpt-6.2-sol", effort: "high"); $0.needsNewChatFor = "gpt-6.2-sol" }
        same(old.refusal, "Start a new chat to use GPT-6.2 Sol.", "a chat on an older Codex")
        check(!old.rows[0].unavailable, "the model itself is available")

        let mid = make(.voiceWorker) { $0.answering = ModelRoute(model: "gpt-6.1-terra", effort: "medium"); $0.choice = ModelRoute(model: "gpt-6.2-sol", effort: "high") }
        same(mid.notes.first, "GPT-6.1 Terra is finishing this reply. GPT-6.2 Sol answers next.", "changed during a reply")

        let local = ModelDecision.make(ModelDecisionInput(backend: .local))
        check(local.rows.isEmpty && local.levels.isEmpty && local.canSend, "Violet has no models to choose here")
    }

    // MARK: Bro

    private static func models(_ change: (inout [String: Any]) -> Void = { _ in }) -> BroTaskModels {
        var o: [String: Any] = ["v": 1, "revision": "r1", "checkedAt": "2026-12-12T10:00:00Z",
            "shared": ["model": "gpt-6-astra", "effort": "high", "label": "GPT-6 Astra, High"],
            "options": [["id": "gpt-6-astra", "name": "GPT-6-Astra", "efforts": ["medium", "high", "ultra"], "defaultEffort": "high"]],
            "reason": NSNull()]
        change(&o)
        return BroTaskModels(json: o)!
    }

    private static func broMatrix() {
        func make(_ change: (inout ModelDecisionInput) -> Void) -> ModelDecision {
            var i = ModelDecisionInput(backend: .bro)
            i.time = { _ in "noon" }
            change(&i)
            return ModelDecision.make(i)
        }
        let own = make { $0.bro = models(); $0.broCheckedAt = t0 }
        same(own.keyLabel, "· tasks: GPT-6 Astra", "the key names what the tasks run on")
        same(ModelDecision.shortKey("Bro", own.keyLabel ?? ""), "Bro · 6 Astra", "also in a narrow window")
        same(own.rows.map(\.name), ["Bro’s own setting", "GPT-6 Astra"], "Bro's own setting first")
        check(own.rows[0].selected && own.route == nil && own.canSend, "nothing picked is Bro's own setting")
        check(own.levels.isEmpty, "which has no thinking key")
        same(own.notes, ["Bro’s voice stays the same.", ModelDecision.buildsNote], "what it does not change")

        let astra = ModelRoute(model: "gpt-6-astra", effort: "high")
        let picked = make { $0.bro = models(); $0.broChoice = astra }
        same(picked.route, astra, "the route of the next task")
        same(picked.levels, ["medium", "high"], "levels without ultra")
        check(picked.canSend, "offered, so it goes")
        for (problem, sends) in [(BroListProblem.needsUpdate, false), (.silent, true), (.unreadable, true), (.refused, true)] {
            let d = make { $0.broProblem = problem; $0.broChoice = astra }
            same(d.canSend, sends, "a choice with \(problem)")
            same(d.route, astra, "is kept with \(problem)")
            check(d.rows.contains { $0.id == "gpt-6-astra" && $0.selected }, "and shown with \(problem)")
            check(make { $0.broProblem = problem }.canSend, "Bro's own setting still works with \(problem)")
        }
        same(make { $0.broProblem = .needsUpdate }.notes, ["Update the Bro server to choose a model for its tasks."], "an older server")
        check(!make { $0.bro = models { $0["options"] = [] as [Any] }; $0.broChoice = astra }.canSend, "no longer offered")
        check(!make { $0.bro = models { $0["options"] = [] as [Any]; $0["reason"] = "provider_conflict" }; $0.broChoice = astra }.canSend, "another provider")
        check(make { $0.bro = models { $0["options"] = [] as [Any]; $0["reason"] = "unchecked" }; $0.broChoice = astra }.canSend, "an unchecked list says nothing about what was removed")
        same(make { $0.bro = models(); $0.broChoice = ModelRoute(model: "gpt-6-astra", effort: "low") }.refusal,
             "GPT-6 Astra no longer offers Low thinking. Choose another level.", "a removed level")
        let unpaired = make { $0.broPaired = false; $0.broChoice = astra }
        check(!unpaired.canSend, "without its pairing Bro cannot answer")
        same(unpaired.notes, ["Set up Bro again."], "and says what to do")
    }

    private static func broReplies() {
        func why(_ status: Int?, _ body: String = "") -> BroListProblem? {
            if case .failure(let w) = BroListProblem.read(status: status, body: Data(body.utf8)) { return w }
            return nil
        }
        same(why(nil), .silent, "no answer")
        same(why(404), .needsUpdate, "no such path")
        same(why(401), .refused, "a refused pairing")
        same(why(500), .unreadable, "a server error")
        same(why(200, "{"), .unreadable, "a broken body")
        same(why(200, #"{"v":2}"#), .needsUpdate, "a newer version")
        same(why(200, #"{"v":1,"revision":"a","options":[]}"#), nil, "a list")
    }

    // MARK: the typed chat's turn

    private static func turns() {
        let a = ModelRoute(model: "a", effort: "low"), b = ModelRoute(model: "b", effort: "low")
        let ends: [ChatTurn.End] = [.finished, .failed(.turnFailed), .failed(.usageLimit), .startFailed, .stopped, .signedOut, .paused, .newChat, .timedOut]
        for end in ends {
            var t = ChatTurn()
            t.begin(a)
            check(t.active, "a turn is on until it ends")
            let next = t.end(end, queued: true)
            check(!t.active && t.route == nil, "\(end) ends the turn")
            let goesOn = end == .finished || end == .failed(.turnFailed)
            same(next, goesOn ? .sendNext : .wait, "what follows \(end)")
            same(t.held, !goesOn && end != .newChat, "the queue after \(end)")
            t.release()
            check(!t.held, "a new choice lets the queue go")
        }
        var t = ChatTurn()
        t.begin(a)
        check(t.canSteer(a) && !t.canSteer(b), "more words go only to the model writing the reply")
        t.begin(b)
        same(t.route, a, "the reply keeps the model it began on")
        t.hold()
        t.begin(b)
        check(t.held, "a question that is not the person's own lets nothing go")
        t.release()
        same(t.end(.finished, queued: false), .wait, "nothing in line")
        for failure in [ModelFailure.modelUnavailable, .effortUnavailable, .modelUnsupported, .modelRequired, .accountChanged, .loginRequired,
                        .usageLimit, .rateLimit, .overloaded, .chatTooLong, .turnFailed] {
            let said = failure.sentence(model: "gpt-6.2-sol", effort: "high")
            check(said.hasSuffix(".") && !said.contains("_"), "\(failure) is said in words")
            same(failure.holdsQueue, failure != .turnFailed, "\(failure) and the queue")
        }
        for (info, failure) in [("modelNotFound", ModelFailure.modelUnavailable), ("unauthorized", .loginRequired), ("usageLimitExceeded", .usageLimit),
                                ("rateLimitExceeded", .rateLimit), ("serverOverloaded", .overloaded), ("contextWindowExceeded", .chatTooLong), ("other", .turnFailed)] {
            same(ModelFailure(codexErrorInfo: info), failure, info)
        }
        same(ModelFailure(codexErrorInfo: ["httpConnectionFailed": ["httpStatusCode": 500]]), .turnFailed, "an object")
    }

    // MARK: kept choices

    private final class Bench {
        let defaults = MemoryDefaults()
        var now = t0
        var timers: [() -> Void] = []
        var fetches: [(FetchedModels?) -> Void] = []
        var stopped = 0
        var broFetches: [(refresh: Bool, done: (Result<BroTaskModels, BroListProblem>) -> Void)] = []
        func open() -> ModelChoices {
            let c = ModelChoices(defaults: defaults, now: { self.now }, after: { _, run in self.timers.append(run) })
            c.fetchModels = { done in self.fetches.append(done); return { self.stopped += 1 } }
            c.fetchBro = { self.broFetches.append(($0, $1)) }
            return c
        }
    }
    private static func fetched(_ models: [CatalogModel], _ account: ChatGPTAccount = ada, client: String? = "x/0.170.0") -> FetchedModels {
        FetchedModels(account: account, client: client, models: models)
    }

    private static func choicesKept() throws {
        let b = Bench()
        b.defaults.set("gpt-6-astra", forKey: "violet.chat.model")
        var c = b.open()
        c.signedIn(ada, client: "x/0.170.0")
        same(c.pick, ModelRoute(model: "gpt-6-astra", effort: "high"), "the old picker's choice is adopted")
        same(b.defaults.string(forKey: "violet.chat.model"), "gpt-6-astra", "and its key is kept")
        c.refreshModels(.stale)
        b.fetches[0](fetched([sol, terra]))
        check(!c.decision(.codex).canSend, "a whole list without it makes it unavailable")
        same(c.pick?.model, "gpt-6-astra", "but never changes it")
        var told: [ModelProvider] = []
        c.onPick = { told.append($0) }
        c.choose(.codex, model: "gpt-6.1-terra")
        same(c.pick, ModelRoute(model: "gpt-6.1-terra", effort: "medium"), "the level falls to the nearest offered")
        same(c.notice, "GPT-6.1 Terra doesn’t offer High thinking, so it’s now set to Medium.", "and says so")
        same(told, [.codex], "those who answer are told")
        c.choose(.codex, effort: "low")
        c = b.open()
        same(c.pick, ModelRoute(model: "gpt-6.1-terra", effort: "low"), "kept over a restart")
        same(c.catalog?.models.count, 2, "with the list")
        c.signedIn(ada, client: "x/0.171.0")
        check(c.catalog == nil, "a different client invalidates even a fresh list")
        let before = b.fetches.count
        c.refreshModels(.stale)
        same(b.fetches.count, before + 1, "refresh after switching clients does not wait ten minutes")
        for path in [ChatPath.voiceWorker, .typedChat] { same(c.route(path).model, "gpt-6.1-terra", "a pick holds on every path") }
    }

    /// What the app makes of a failure the voice server reports (its real bytes: VoiceModelContractHost).
    private static func voiceFailures() {
        let asked = ModelRoute(model: "gpt-6.2-sol", effort: "max")
        let level = VoiceTurnFailure(bus: ["kind": "error", "code": "effort_unavailable", "model": "gpt-6.2-sol", "effort": "max", "message": "x"])
        same(level?.route, asked, "the refused choice")
        same(level?.sentence(for: asked), "GPT-6.2 Sol no longer offers Max thinking. Choose another level.", "in the app's own words")
        let other = VoiceTurnFailure(bus: ["code": "turn_failed", "message": "The sandbox could not be verified.", "task": 3])
        same(other?.sentence(for: asked), "The sandbox could not be verified.", "a reason without a code of its own keeps the server's words")
        check(other?.phoneTask == true && other?.route == nil, "a phone task's")
        check(VoiceTurnFailure(bus: ["message": "tts: x"]) == nil && VoiceTurnFailure(bus: ["code": "new_code"]) == nil, "anything else is not a turn's")
        same(VoiceTurnFailure.words(["text": "Half.\n\nToo busy.", "failure": "Too busy."]), "Half.", "only the words that came")
        same(VoiceTurnFailure.words(["text": "Whole."]), nil, "a turn that did not fail")
    }

    private static func accounts() throws {
        // the workspace is named only later; after that another one is another account
        let later = Bench()
        let w = later.open()
        func workspace(_ name: String?) { w.signedIn(ChatGPTAccount(email: "ada@example.invalid", workspace: name), client: nil) }
        check(!w.decision(.codex).canRefresh, "no account, no list")
        workspace(nil)
        workspace("w1")
        check(!w.accountChanged, "the same person")
        workspace("w2")
        check(w.accountChanged, "in another workspace")

        let b = Bench()
        let c = b.open()
        c.signedIn(ada, client: nil)
        c.choose(.codex, model: "gpt-6.2-sol")
        check(!c.accountChanged, "the first account")
        c.signedIn(ChatGPTAccount(email: "ada@example.invalid", workspace: nil), client: nil)
        check(!c.accountChanged && c.pick != nil, "an older Codex does not name the workspace")
        c.signedIn(ada, client: nil)
        c.signedIn(bob, client: nil)
        check(c.accountChanged, "another account")
        same(c.pick, nil, "has its own choice")
        check(c.decision(.codex).needsNewChat, "and needs a new chat")
        check(!c.mayShare(b.now), "nothing of this chat goes to it")
        same(c.accountBoundary, b.now, "a journal of the voice worker is told so")
        b.now += 10
        let before = b.now - 5
        c.newChat()
        check(!c.accountChanged, "a new chat is its own")
        check(!c.mayShare(before) && c.mayShare(b.now + 1) && !c.mayShare(nil), "only words said since")
        same(c.accountBoundary, b.now, "and since when")
        let said: [(user: Bool, text: String, said: Date?)] = [(true, "old", before), (false, "new", b.now + 1)]
        same(c.voiceContext(said, onMac: false).map { $0["text"] as? String }, ["new"], "ChatGPT's worker gets those")
        let here = c.voiceContext(said, onMac: true)
        same(here.map { $0["text"] as? String }, ["old", "new"], "the model on this Mac gets its whole conversation")
        same(here.map { $0["private"] as? Bool }, [true, nil], "and which lines ChatGPT may not have")
        c.signedIn(ada, client: nil)
        same(c.pick?.model, "gpt-6.2-sol", "the first account's choice is still there")
        c.newChat()
        _ = c.refused(.accountChanged, route: c.route(.voiceWorker), client: nil)
        check(c.accountChanged, "the worker can find out first")
        c.newChat()
        check(!c.accountChanged, "and a new chat ends that too")
        let saved = String(data: b.defaults.data(forKey: "violet.models.v2")!, encoding: .utf8)!
        check(!saved.contains("ada") && !saved.contains("bob") && !saved.contains("example"), "no address is kept")
    }

    private static func refusals() throws {
        let b = Bench()
        let c = b.open()
        c.signedIn(ada, client: "x/0.170.0")
        c.choose(.codex, model: "gpt-6.2-sol")
        let route = c.route(.voiceWorker)
        c.refreshModels(.stale)
        b.fetches.removeFirst()(fetched([sol, terra]))
        check(c.refused(.modelUnavailable, route: route, client: "codex 0.167.1"), "an older Codex that lacks a listed model needs a new chat")
        check(c.decision(.codex).canSend, "and the model is not marked")
        b.now += 10
        check(!c.refused(.modelUnavailable, route: route, client: "codex 0.170.0"), "the same Codex: the model was refused")
        check(!c.decision(.codex).canSend, "so it is unavailable")
        same(b.fetches.count, 1, "and the list is asked for")
        b.fetches.removeFirst()(fetched([sol, terra]))
        check(!c.decision(.codex).canSend, "a list still warm from before does not clear it")
        b.now += 301
        c.refreshModels(.person)
        b.fetches.removeFirst()(fetched([sol, terra]))
        check(c.decision(.codex).canSend, "one fetched five minutes later does")
        _ = c.refused(.effortUnavailable, route: route, client: nil)
        check(c.decision(.codex).refusal?.contains("thinking") == true, "a refused level")
        c.choose(.codex, model: "gpt-6.2-sol")
        check(c.decision(.codex).canSend, "picking it again tries it again")
        for why in [ModelFailure.usageLimit, .rateLimit, .overloaded, .turnFailed, .chatTooLong] {
            check(!c.refused(why, route: route, client: nil) && c.decision(.codex).canSend, "\(why) says nothing about the model")
        }
        check(ModelChoices.older("a/0.9.1", than: "b/0.10.0") && !ModelChoices.older(nil, than: "0.1.0"), "versions compare as numbers")
    }

    private static func lists() throws {
        let b = Bench()
        let c = b.open()
        c.refreshModels(.person)
        same(b.fetches.count, 0, "nobody signed in: nothing to list")
        c.signedIn(ada, client: "x/0.170.0")
        same(b.fetches.count, 0, "signing in alone waits for the caller")
        c.refreshModels(.stale)
        c.refreshModels(.person)
        same(b.fetches.count, 1, "one at a time")
        same(c.list, .refreshing, "it says it is checking")
        b.timers.removeFirst()()
        same(c.list, .failed, "twenty seconds is enough")
        same(b.stopped, 1, "its Codex is stopped")
        b.fetches.removeFirst()(fetched([sol]))
        check(c.catalog == nil, "a late answer is dropped")
        b.now += 30
        c.refreshModels(.stale)
        same(b.fetches.count, 0, "after a failure the menu waits a minute")
        c.refreshModels(.person)
        same(b.fetches.count, 1, "a person does not")
        b.fetches.removeFirst()(fetched([sol, terra]))
        c.refreshModels(.person)
        same(b.fetches.count, 0, "not twice in five seconds")
        b.now += 599
        c.refreshModels(.stale)
        same(b.fetches.count, 0, "ten minutes is fresh")
        b.now += 2
        c.refreshModels(.stale)
        b.fetches.removeFirst()(fetched([]))
        same(c.catalog?.models.count, 2, "an empty list removes nothing")
        b.now += 61
        c.refreshModels(.stale)
        c.signedIn(bob, client: "x/0.170.0")
        same(b.stopped, 4, "another account ends the fetch")
        b.fetches.removeFirst()(fetched([sol]))
        check(c.catalog == nil, "and its list is dropped")
    }

    private static func broChoices() throws {
        let b = Bench()
        let c = b.open()
        c.choose(.bro, model: "gpt-6-astra")
        same(b.open().broPick, ModelRoute(model: "gpt-6-astra", effort: nil), "kept, with no account")
        c.broReady(revision: nil)
        check(!c.decision(.bro).canSend, "a server that takes no model refuses the task")
        c.broReady(revision: "r1")
        same(b.broFetches.count, 1, "a new list is fetched")
        same(b.broFetches[0].refresh, false, "without asking Bro to check again")
        b.broFetches.removeFirst().done(.success(models()))
        check(c.decision(.bro).canSend, "offered")
        c.broReady(revision: "r1")
        same(b.broFetches.count, 0, "the same list is not fetched again")
        b.now += 10
        c.broRefused(ModelRoute(model: "gpt-6-astra", effort: nil), reason: "unchecked")
        check(c.decision(.bro).canSend, "a model Bro could not check is not marked")
        var offers = 0
        c.onBroOffers = { offers += 1 }
        b.broFetches.removeFirst().done(.success(models()))
        same(offers, 1, "and once its list comes, it can be told again")
        b.now += 10
        c.broRefused(ModelRoute(model: "gpt-6-astra", effort: nil), reason: "unavailable")
        check(!c.decision(.bro).canSend, "refused by Bro")
        same(c.broPick?.model, "gpt-6-astra", "and still the choice")
        if let level = c.bro?.options.first(where: { $0.id == "gpt-6-astra" })?.efforts.first {
            c.choose(.bro, effort: level)
            check(c.decision(.bro).canSend, "another level is tried: Bro did not say which of the two it refused")
            c.broRefused(ModelRoute(model: "gpt-6-astra", effort: level), reason: "unavailable")
            check(!c.decision(.bro).canSend, "and refused again if it was the model")
        } else { check(false, "the model has levels") }
        c.choose(.bro, model: ModelDecision.broOwn)
        check(c.broPick == nil && c.decision(.bro).canSend, "Bro's own setting")
        b.now += 10
        b.broFetches.removeFirst().done(.failure(.silent))
        c.refreshBro(.person)
        same(b.broFetches.first?.refresh, true, "Refresh asks Bro to check again")
        b.broFetches.removeFirst().done(.failure(.silent))
        same(c.bro?.options.count, 1, "a silent Bro keeps its list")
    }

    // MARK: Codex

    private static func codexTurns() throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent("violet-model-codex-\(UUID().uuidString)")
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: home) }
        let login = CodexLogin(home: home, binary: URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path)
        func wait(_ what: String, _ ready: () -> Bool) {
            let deadline = Date().addingTimeInterval(5)
            while !ready(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            check(ready(), what)
        }
        func list() -> (Codex, String?) {
            let codex = Codex("models", workspace: home, instructions: "", tools: [])
            var ended: String??
            codex.start(login: login, listOnly: true, account: { _ in }, ready: { ended = .some($0) })
            wait("the list ends") { ended != nil }
            codex.stop()
            return (codex, ended!)
        }
        let (whole, error) = list()
        same(error, nil, "a whole list")
        same(CatalogModel.list(whole.available).map(\.id), ["gpt-6.1-terra", "gpt-6.2-sol"], "every page")
        same(whole.accountWorkspace, "w1", "the workspace")
        same(ModelChoices.version(whole.clientVersion), "0.170.2", "the version")
        fm.createFile(atPath: home.appendingPathComponent("second-page-fails").path, contents: nil)
        check(list().1 != nil, "a partial list is a failed one")
        try fm.removeItem(at: home.appendingPathComponent("second-page-fails"))

        let chat = Codex("chat", workspace: home, instructions: "", tools: [], effort: "high", fast: false,
                         lock: .chat(ChatFolders(chat: home, work: nil)))
        chat.modelPerTurn = true
        chat.use(model: "gpt-gone")
        var ended: [Bool] = [], rerouted: [String] = [], ready = false
        chat.onTurnEnd = { ended.append($0) }
        chat.onReroute = { rerouted = [$0, $1] }
        chat.start(login: login, account: { _ in }, ready: { check($0 == nil, "the chat starts: \($0 ?? "")"); ready = true })
        wait("the chat is ready") { ready }
        same(chat.model, "gpt-gone", "a removed choice is never replaced")
        chat.say("one")
        wait("the turn fails") { ended.count == 1 }
        check(!ended[0], "it failed")
        same(ModelFailure(codexErrorInfo: chat.turnFailure?.info), .modelUnavailable, "and says why")
        chat.use(model: "gpt-6.2-sol")
        chat.effort = nil
        chat.say("two")
        wait("the turn ends") { ended.count == 2 }
        check(ended[1] && chat.turnFailure == nil, "it finished")
        same(rerouted, ["gpt-6.2-sol", "gpt-6.1-terra"], "another model is reported")
        chat.stop()
        let asked = try String(contentsOf: home.appendingPathComponent("turns.log"), encoding: .utf8).split(separator: "\n").map(String.init)
        same(asked, ["gpt-gone high default", "gpt-6.2-sol low default"], "every turn names its model, level (its own when none is chosen) and tier")
    }
}

/// The parts of `codex app-server` a chat uses. Nothing leaves this Mac and there is no account.
private enum FakeCodex {
    static func serve() {
        let home = URL(fileURLWithPath: ProcessInfo.processInfo.environment["CODEX_HOME"]!)
        func send(_ o: [String: Any]) { FileHandle.standardOutput.write(try! JSONSerialization.data(withJSONObject: o) + Data("\n".utf8)) }
        func model(_ id: String, _ first: Bool) -> [String: Any] {
            ["id": id, "displayName": id, "isDefault": first, "supportedReasoningEfforts": [["reasoningEffort": "low"]],
             "defaultReasoningEffort": "low", "inputModalities": ["text", "image"]]
        }
        var log = ""
        while let line = readLine(), let request = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] {
            guard let id = request["id"] else { continue }
            let p = request["params"] as? [String: Any] ?? [:]
            func reply(_ o: [String: Any]) { send(["id": id, "result": o]) }
            switch request["method"] as? String {
            case "initialize": reply(["userAgent": "fake/0.170.2 (test)"])
            case "account/read":
                reply(["account": ["type": "chatgpt", "email": "ada@example.invalid", "planType": "plus"], "requiresOpenaiAuth": true,
                       "workspaceRouting": ["chatgptAccountId": "w1", "backendOrigin": "", "accountRoutingOverride": NSNull()]])
            case "model/list":
                if p["cursor"] as? String != "more" { reply(["data": [model("gpt-6.1-terra", true)], "nextCursor": "more"]) }
                else if FileManager.default.fileExists(atPath: home.appendingPathComponent("second-page-fails").path) {
                    send(["id": id, "error": ["code": -32000, "message": "no"]])
                } else { reply(["data": [model("gpt-6.2-sol", false)]]) }
            case "config/read": reply(["config": FakeLockedCodex.config()])
            case "thread/start": reply(FakeLockedCodex.started(p).merging(["thread": ["id": "t"]]) { $1 })
            case "turn/start":
                let asked = p["model"] as? String ?? "none"
                log += "\(asked) \(p["effort"] as? String ?? "none") \(p["serviceTierForTurn"] as? String ?? "none")\n"
                try! Data(log.utf8).write(to: home.appendingPathComponent("turns.log"))
                reply(["turn": ["id": "u"]])
                send(["method": "turn/started", "params": ["threadId": "t", "turn": ["id": "u"]]])
                var turn: [String: Any] = ["id": "u", "status": "completed"]
                if asked == "gpt-gone" { turn = ["id": "u", "status": "failed", "error": ["message": "no such model", "codexErrorInfo": "modelNotFound"]] }
                else { send(["method": "model/rerouted", "params": ["threadId": "t", "turnId": "u", "fromModel": asked, "toModel": "gpt-6.1-terra", "reason": "x"]]) }
                send(["method": "turn/completed", "params": ["threadId": "t", "turn": turn]])
            default: reply([:])
            }
        }
    }
}
