// The chat typed on this Mac, as shipped: MacChat and Codex against a fake app server (this binary, started again
// with `app-server`), and VoiceChat with ears that hear only what the test says. No account, model or network.
import Foundation

@main
enum MacChatHost {
    private static func check(_ ok: Bool, _ message: String, line: UInt = #line) {
        if !ok { fputs("FAIL (line \(line)): \(message)\n", stderr); exit(1) }
    }
    private static func same<T: Equatable>(_ a: T, _ b: T, _ message: String, line: UInt = #line) {
        check(a == b, "\(message) (expected \(b), got \(a))", line: line)
    }
    private static func wait(_ what: String, line: UInt = #line, _ ready: () -> Bool) {
        let end = Date().addingTimeInterval(15)
        while !ready(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
        check(ready(), "waited for: " + what, line: line)
    }
    private static func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.15)) }

    private static var home: URL { AppDelegate.home }
    private static var choices: ModelChoices { AppDelegate.shared.modelChoices }
    private static var log: URL { home.appendingPathComponent("turns.log") }
    /// what ChatGPT was asked: "account model text", or "account steer text"
    private static func asked() -> [String] {
        ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }
    private static func account(_ who: String) { try! Data(who.utf8).write(to: home.appendingPathComponent("who")) }
    private static func clear() { try? FileManager.default.removeItem(at: log) }
    private static func chat(_ name: String) -> MacChat { MacChat(codexHome: home, workspace: home.appendingPathComponent(name)) }
    private static func started(_ name: String) -> MacChat {
        let c = chat(name)
        c.start()
        wait("ChatGPT is ready") { c.status == .ready }
        clear()
        return c
    }
    private static func say(_ text: String, to c: MacChat, line: UInt = #line) {
        check(c.send(text), "it goes", line: line)
        wait("the reply ends", line: line) { !c.inTurn }
    }
    private static func signIn(_ c: MacChat, line: UInt = #line) {
        c.signIn()
        wait("signed in", line: line) { c.status == .ready }
    }
    private static let sol = "gpt-6.2-sol", terra = "gpt-6.1-terra"

    static func main() throws {
        if CommandLine.arguments.contains("app-server") { return serve() }
        signal(SIGPIPE, SIG_IGN)
        AppDelegate.home = FileManager.default.temporaryDirectory.appendingPathComponent("violet-macchat-\(getpid())")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: home)
        }
        setenv("PIXEL_CODEX_BIN", URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path, 1)
        account("ada")
        steerRefused()
        steersRefusedInOrder()
        signInLost()
        codexStops()
        questionThatFailed()
        unsentWords()
        signedInElsewhere()
        refusals()
        anotherAccount()
        spoken()
        streamedWords()
        builderLife()
        quietWriter()
        buildFolders()
        print("MacChatHost: ok")
    }

    /// Words added to a reply that had just ended are a message of their own, on the model shown.
    private static func steerRefused() {
        let c = started("steer")
        c.send("SLOW first")
        wait("it is being written") { c.streaming != nil }
        c.send("LATE second")
        wait("asked again") { asked().count == 3 }
        check(c.inTurn, "the reply being written is known")
        same(c.turn.route?.model, sol, "and what it was asked with")
        same(c.lines.filter(\.user).map(\.text), ["SLOW first", "LATE second"], "each message stands once")
        choices.choose(.codex, model: terra, path: .typedChat)
        check(c.decision.notes.first?.contains("is finishing this reply") == true, "the menu says which model still writes")
        c.send("third")
        settle()
        same(c.queued.map(\.text), ["third"], "a message for the new model waits for it")
        same(asked(), ["ada \(sol) SLOW first", "ada steer LATE second", "ada \(sol) LATE second"], "and is not added to the old one's reply")
        c.newChat()
        choices.choose(.codex, model: sol, path: .typedChat)
    }

    /// Two messages added as the reply ended, refused one after the other, are asked in the order they were sent.
    private static func steersRefusedInOrder() {
        let c = started("steers")
        c.send("SLOW first")
        wait("it is being written") { c.streaming != nil }
        c.send("EARLY 1")
        c.send("EARLY 2")
        wait("both are asked") { asked().count == 5 && !c.inTurn }
        same(asked().suffix(2), ["ada \(sol) EARLY 1", "ada \(sol) EARLY 2"], "as sent")
        same(c.lines.filter(\.user).map(\.text), ["SLOW first", "EARLY 1", "EARLY 2"], "and shown so")
        c.newChat()
    }

    /// The same chat goes on after ChatGPT asked for a new sign-in: the new session hears what was said.
    private static func signInLost() {
        let c = started("login")
        say("my name is Ada", to: c)
        let failures = c.failures
        check(c.send("AUTH question"), "it goes")
        wait("the sign-in is lost") { c.status == .signIn }
        same(c.failures, failures + 1, "a message without an answer is counted")
        c.queue("and this")
        clear()
        signIn(c)
        same(c.notice, nil, "signed in, nothing asks for it any more")
        wait("what waited goes") { !c.inTurn && asked().count == 1 }
        check(asked()[0].contains("Me: my name is Ada"), "with what was said before")
        check(asked()[0].contains("Me: AUTH question"), "and the question that got no answer")
        say("again", to: c)
        check(!asked()[1].contains("Earlier"), "said once")
        // with nothing in line to clear it, the old reason does not outlive the sign-in either
        check(c.send("AUTH once more"), "it goes")
        wait("the sign-in is lost") { c.status == .signIn }
        signIn(c)
        same(c.notice, nil, "nor with nothing waiting")
        c.newChat()
    }

    /// Codex ended by itself after it had worked: sending starts it again, as its sentence says.
    private static func codexStops() {
        let c = started("stops")
        say("remember this", to: c)
        c.send("DIE now")
        wait("it stopped") { if case .failed = c.status { return true } else { return false } }
        check(c.notice?.contains("Send again to restart it") == true, "why is said")
        check(c.composer.canCompose, "and it can be done")
        clear()
        say("hello again", to: c)
        check(asked().last?.contains("Me: remember this") == true, "the new one hears the chat")
        // a restart that fails says the same, and can be tried again
        c.send("DIE again")
        wait("it stopped") { if case .failed = c.status { return true } else { return false } }
        account("EXIT")
        check(c.send("not lost"), "it may go")
        wait("the restart fails") { if case .failed = c.status { return !c.inTurn } else { return false } }
        check(c.notice?.contains("Send again to restart it") == true && c.composer.canCompose, "its sentence can be followed")
        same(c.queued.map(\.text), ["not lost"], "the message waits")
        check(!c.lines.contains { $0.text == "not lost" }, "and does not stand as sent")
        account("ada")
        clear()
        c.sendNow(c.queued[0].id)
        wait("it is asked") { asked().count == 1 && !c.inTurn }
        check(asked()[0].hasSuffix("not lost") && c.queued.isEmpty, "once ChatGPT runs again")
        c.newChat()
        // one that never worked has nothing to restart
        account("EXIT")
        let never = chat("never")
        never.start()
        wait("it failed") { if case .failed = never.status { return true } else { return false } }
        check(!never.composer.canCompose, "the composer keeps the words")
        check(never.notice?.contains("Send again") == false, "and nothing asks to send them again")
        account("ada")
    }

    /// A phone's question that was answered with a failure does not go again with a later message.
    private static func questionThatFailed() {
        account("EXIT")
        clear()
        let c = chat("asked")
        var answers: [Bool] = []
        c.ask("phone question") { _, final, failed in if final != nil { answers.append(failed) } }
        wait("it is told") { answers == [true] }
        account("ada")
        c.send("typed later")
        wait("the reply") { !c.inTurn && c.status == .ready }
        settle()
        same(asked().filter { $0.contains(" \(sol) ") }.count, 1, "only the new message goes")
        check(asked()[0].hasSuffix("typed later"), "and not the one that failed")
        c.newChat()
    }

    /// Words ChatGPT never got stay in line when another agent takes over, or until the sign-in.
    private static func unsentWords() {
        account("none")
        clear()
        let c = chat("unsent")
        c.queue("keep me")
        c.queue("and me")
        wait("it needs a sign-in") { c.status == .signIn && !c.inTurn }
        c.pause()
        check(c.lines.isEmpty, "nothing stands in the chat as if it had been sent")
        same(c.takeQueued().map(\.text), ["keep me", "and me"], "they are handed over, in order")
        c.take([QueuedMessage(text: "held elsewhere")], held: true)
        check(c.queueHeld && !c.inTurn && c.lines.isEmpty, "what waited for a choice in the other chat waits here too")
        same(c.takeQueued().map(\.text), ["held elsewhere"], "and is not lost")
        c.newChat()
        c.queue("later")
        wait("it needs a sign-in") { c.status == .signIn && !c.inTurn }
        c.setConversationContext([])
        account("ada")
        signIn(c)
        wait("it goes") { asked().count == 1 && !c.inTurn }
        check(asked()[0].hasSuffix("later"), "once signed in")
        same(c.lines.filter(\.user).map(\.text), ["later"], "and stands once")
        // another account's chat ended elsewhere: what waits here goes only when asked
        c.send("SLOW reply")
        wait("it is being written") { c.streaming != nil }
        c.queue("mine")
        c.forget()
        c.start()
        wait("ready") { c.status == .ready }
        settle()
        same(c.queued.map(\.text), ["mine"], "it waits for an explicit send")
        c.newChat()
        // the same for words put in line while the account had changed, when another phone begins the new chat
        say("as ada", to: c)
        c.signedOut()
        account("bob")
        signIn(c)
        c.queue("not yet")
        clear()
        choices.newChat()
        c.forget()
        c.start()
        wait("ready") { c.status == .ready }
        settle()
        same(c.queued.map(\.text), ["not yet"], "nothing goes to the new account unasked")
        check(asked().isEmpty, "and ChatGPT is asked nothing")
        // nor because the phone asks something, whether ChatGPT is ready or not
        for question in ["phone one", "phone two"] {
            var answer: String?
            if question == "phone two" { c.setConversationContext([]) }
            c.ask(question) { _, final, _ in answer = final ?? answer }
            wait("the phone is answered") { answer != nil && !c.inTurn }
            settle()
            same(c.queued.map(\.text), ["not yet"], "the Mac's words still wait")
        }
        same(asked(), ["bob \(sol) phone one", "bob \(sol) phone two"], "only the phone's go")
        check(c.send("now"), "a message sent here")
        wait("lets them go") { c.queued.isEmpty && !c.inTurn }
        same(asked().count, 4, "after it")
        // back to ada, in a chat of her own
        c.signedOut()
        account("ada")
        signIn(c)
        c.newChat()
        choices.newChat()
    }

    /// Signed in from another chat of this Mac: this one starts with the next message, and what waited for it goes.
    private static func signedInElsewhere() {
        let c = started("elsewhere")
        check(c.send("AUTH question"), "it goes")
        wait("the sign-in is lost") { c.status == .signIn }
        c.queue("waits")
        clear()
        var refused: Bool?
        c.ask("phone") { _, _, failed in refused = failed }
        same(refused, true, "nothing is asked signed out")
        c.signedInElsewhere()
        check(c.decision.canSend, "now it may")
        var answered: Bool?
        c.ask("phone again") { _, final, failed in if final != nil { answered = !failed } }
        wait("all of it goes") { answered == true && c.queued.isEmpty && !c.inTurn }
        check(asked().count == 2 && asked()[1].hasSuffix("waits"), "the phone's, then what waited")
        c.newChat()
    }

    private static func refusals() {
        let c = started("refused")
        _ = choices.refused(.modelUnavailable, route: ModelRoute(model: sol, effort: "high"), client: nil)
        check(!c.send("hello"), "the caller keeps the words")
        check(c.lines.isEmpty && c.queued.isEmpty, "they stand nowhere else")
        same(c.notice, nil, "the reason is the decision's own")
        check(c.decision.refusal != nil && !c.composer.canCompose, "which the composer says")
        choices.choose(.codex, model: sol, path: .typedChat)
        check(c.composer.canCompose, "and which goes when the model can be used")
        c.newChat()
    }

    /// A paired phone with no voice models, as AgentModel keeps it.
    private final class Phone {
        let store: ChatStore, chat: MacChat, source = "physical:k"
        init(_ store: ChatStore, _ chat: MacChat) {
            self.store = store
            self.chat = chat
            chat.onConversationChanged = { [weak self] in self?.sync($0) }
        }
        func sync(_ lines: [MacChat.Line]) { store.syncSource(key: source + ":typed", lines: lines.map { $0.source(source) }) }
        var context: [SavedLine] { DeviceCoexistence.conversationContext(sourceKey: source, lines: store.unifiedLiveLines) }
        func prepare() { sync(chat.lines); chat.setConversationContext(context) }
        func newChat() { store.newChatFromLive(); choices.newChat(); chat.newChat() }
        /// what the sidebar does with an old chat
        func reopen() { chat.resume(store.reopen(store.chats[0].id)!.lines) }
    }

    /// Words said as one person never go to another's ChatGPT, however the chat is put away, taken up and rebuilt.
    private static func anotherAccount() {
        let folder = home.appendingPathComponent("store")
        var c = started("boundary")
        var phone = Phone(ChatStore(folder: folder), c)
        say("ada secret", to: c)
        c.signedOut()
        account("bob")
        signIn(c)
        check(!c.send("hello"), "a new chat comes first")
        phone.newChat()
        phone.reopen()
        wait("ready") { c.status == .ready }
        same(c.lines.first?.text, "ada secret", "the old chat is shown")
        clear()
        say("bob one", to: c)
        // the window appears again
        phone.prepare()
        c.start()
        wait("ready") { c.status == .ready }
        say("bob two", to: c)
        check(asked()[1].contains("Me: bob one"), "this account's own words go on")
        // the app starts again
        c = chat("boundary")
        phone = Phone(ChatStore(folder: folder), c)
        phone.prepare()
        c.start()
        wait("ready") { c.status == .ready }
        say("bob three", to: c)
        // put away and taken up once more, here and in an app that starts with it
        phone.newChat()
        phone.reopen()
        wait("ready") { c.status == .ready }
        say("bob four", to: c)
        c = chat("boundary")
        c.start()
        wait("ready") { c.status == .ready }
        say("bob five", to: c)
        // a reply cut off by the account boundary is the old account's, though its words are kept after it
        c.send("SLOW bob question")
        wait("it is being written") { c.streaming != nil }
        choices.signedIn(ChatGPTAccount(email: "cleo@example.invalid", workspace: nil), client: nil)
        choices.newChat()
        c.forget()
        same(c.lines.last?.text, "writing", "its words are kept")
        check(!choices.mayShare(c.lines.last?.saved.said), "for nobody else")
        c.signedOut()
        account("bob")
        c.signIn()
        wait("ready") { c.status == .ready }
        choices.newChat()
        same(asked().count, 6, "every message went")
        check(asked()[3].contains("Me: bob one"), "with this account's words")
        check(!asked().contains { $0.contains("ada secret") || $0.contains("reply to ada") }, "and never the other's")
        check(phone.context.filter { choices.mayShare($0.said) }.allSatisfy { !$0.text.contains("ada secret") }, "nor to a voice worker")
        c.newChat()
        account("ada")
    }

    /// Voice chat on the Mac: words that cannot go come back, and no one is kept waiting for an answer.
    private static func spoken() {
        let voice = VoiceChat()
        var sent: [String] = [], back: [String] = []
        var takes = false
        voice.send = { sent.append($0); return takes }
        voice.handBack = { back.append($0) }
        voice.start()
        voice.ears.pretend("what is this")
        wait("the pause ends it") { !sent.isEmpty }
        same(back, ["what is this"], "the words come back")
        check(!voice.on, "and the talk ends")
        takes = true
        voice.start()
        voice.ears.pretend("and this")
        wait("it is sent") { sent.count == 2 }
        same(voice.phase, .thinking, "it waits for the answer")
        voice.unanswered()
        check(!voice.on, "until the message fails")
        same(back.count, 1, "and the words stand in the chat")
    }

    /// Words that stream in reach the window a few times a second, not once a word, and none is lost for it.
    private static func streamedWords() {
        let c = started("stream")
        choices.newChat() // (the test before ended as another account)
        var changes = 0
        let watching = c.objectWillChange.sink { changes += 1 }
        defer { watching.cancel() }
        say("plain", to: c)
        settle()
        let plain = changes
        changes = 0
        say("MANY words", to: c)
        settle()
        same(c.lines.last?.text, "many words", "the whole message stands")
        same(c.streaming, nil, "and no flush left over shows the streamed words again")
        check(changes < plain + 10, "sixty pieces of a reply redraw the window a few times, not sixty: \(changes) against \(plain)")
        // a reply that ends without its whole message, sooner than the window was next due: every word is kept
        say("BURST now", to: c)
        same(c.lines.last?.text, "one two three", "to the last word")
        settle()
        same(c.streaming, nil, "and nothing streams on")
        // slower than that, the words show as they come
        c.send("SLOW reply")
        wait("the words show") { c.streaming == "writing" }
        c.newChat()
    }

    /// A build is taken for hung only when its builder says nothing and has nothing under way.
    private static func builderLife() {
        let limit: TimeInterval = 20 * 60, t0 = Date(timeIntervalSince1970: 1_000_000)
        func at(_ minutes: Double) -> Date { t0.addingTimeInterval(minutes * 60) }
        var life = BuilderLife()
        life.note("turn/started", [:], at: t0)
        check(life.left(of: limit, now: at(21)) < 0, "twenty minutes of nothing is a hang")
        // words of its answer, a command's output: it lives, though no step started
        life.note("item/agentMessage/delta", ["delta": "x"], at: at(15))
        life.note("item/commandExecution/outputDelta", ["delta": "Compiling"], at: at(30))
        check(life.left(of: limit, now: at(45)) > 0 && life.left(of: limit, now: at(51)) < 0, "anything it says moves the limit on")
        // one command that takes hours and says nothing is work
        life.note("item/started", ["item": ["type": "commandExecution", "id": "c1", "command": "cargo build --release"]], at: at(60))
        check(life.working && life.left(of: limit, now: at(240)) > 0, "a command under way is not a hang")
        life.note("item/completed", ["item": ["type": "commandExecution", "id": "c1"]], at: at(240))
        check(!life.working && life.left(of: limit, now: at(250)) > 0 && life.left(of: limit, now: at(261)) < 0, "the limit counts from its end")
        // a tool this app runs for it, too
        life.call(began: true, at: at(300))
        check(life.working, "a tool call under way")
        life.call(began: false, at: at(400))
        check(!life.working && life.left(of: limit, now: at(419)) > 0, "until it is answered")
        // a turn that ended leaves nothing under way, and a word from the owner counts like one from the builder
        life.note("item/started", ["item": ["type": "mcpToolCall", "id": "m1"]], at: at(420))
        life.note("turn/completed", [:], at: at(421))
        check(!life.working && life.left(of: limit, now: at(442)) < 0, "nothing outlives its turn")
        check(life.left(of: limit, other: at(440), now: at(442)) > 0, "the owner said more")
        // what a build's watcher asks: the builder's life when there is one, else only when the build was last seen
        life.note("item/started", ["item": ["type": "commandExecution", "id": "c2"]], at: at(450))
        check(BuilderLife.left(life, of: limit, seen: at(450), now: at(600)) > 0, "the watcher leaves a command under way alone")
        life.note("item/completed", ["item": ["type": "commandExecution", "id": "c2"]], at: at(600))
        check(BuilderLife.left(life, of: limit, seen: at(450), now: at(619)) > 0 && BuilderLife.left(life, of: limit, seen: at(450), now: at(621)) < 0,
              "and counts from its end, not from when the build was last seen")
        check(BuilderLife.left(life, of: limit, seen: at(610), now: at(625)) > 0, "or from a later word of the owner's")
        check(BuilderLife.left(nil, of: limit, seen: at(600), now: at(619)) > 0 && BuilderLife.left(nil, of: limit, seen: at(600), now: at(621)) < 0,
              "with no builder yet, from when the build was last seen")

        // as Codex hears it from the app server
        let probe = Codex("probe", workspace: home, instructions: "", tools: [])
        var ready = false, ended = false
        probe.onTurnEnd = { _ in ended = true }
        probe.start(login: CodexLogin(home: home, binary: CommandLine.arguments[0]), account: { _ in }, ready: { _ in ready = true })
        wait("the probe is ready") { ready }
        let before = probe.life.heard
        probe.say("STEP one")
        wait("a command is under way") { probe.life.working }
        check(probe.life.heard > before && probe.life.left(of: 0.001) > 0, "heard, and at work")
        wait("the turn ends") { ended }
        check(!probe.life.working && probe.life.left(of: 0.001, now: Date().addingTimeInterval(1)) < 0, "then only its silence counts")
        // a tool this app runs for it is work until this app answers
        var answer: (([String: Any]) -> Void)?
        probe.onTool = { _, _, done in answer = done }
        ended = false
        probe.say("TOOL look")
        wait("it calls a tool") { answer != nil }
        check(probe.life.working && probe.life.left(of: 0.001, now: Date().addingTimeInterval(60)) > 0, "a tool call this app has not answered is work")
        answer?(["success": true, "contentItems": []])
        check(!probe.life.working, "answered, it is not")
        wait("the turn ends") { ended }
        // word that is not about its thread (the account, another thread) is no sign of life
        var aside = false
        probe.onReroute = { _, _ in aside = true }
        probe.say("ASIDE now")
        wait("its turn starts") { probe.activeTurn != nil }
        let heard = probe.life.heard
        wait("the other word comes") { aside }
        same(probe.life.heard, heard, "only its own thread moves the limit on")
        probe.stop()
        clear()
    }

    /// The watcher of a build in the chat ends it only when its writer is silent with nothing under way.
    private static func quietWriter() {
        let c = chat("quiet")
        let limit = MacChat.quietLimit
        MacChat.quietLimit = 0.2
        defer { MacChat.quietLimit = limit }
        c.build(title: "Quiet one", brief: "a small app")
        func now() -> MacChat.MacBuild? { c.builds.first }
        wait("the writer starts") { now()?.detail == "Thinking it through" }
        // (it looks again 1.2 s on: the writer's command, begun at once, runs for 1.8 s and says nothing)
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))
        same(now()?.status, .running, "a command under way for longer than the limit is not a hang")
        wait("it ends once the command is over and nothing follows") { now()?.status == .failed }
        same(now()?.detail, "The writer stopped responding, so this was ended. Try again.", "and says why")
        clear()
    }

    /// What a build leaves on this Mac: its folder goes when the build is put away or passed by a newer one, and
    /// never a folder this app did not make, or one a send to the phone still installs from.
    private static func buildFolders() {
        let fm = FileManager.default
        let c = chat("made")
        let promotions = AppDelegate.shared.promotionService
        MacAppBuild.result = { name, folder in
            let built = folder.appendingPathComponent("target/python/\(name)")
            try? fm.createDirectory(at: built.deletingLastPathComponent(), withIntermediateDirectories: true)
            fm.createFile(atPath: built.path, contents: Data("built".utf8))
            return MacAppBuild.Built(ok: true, path: built.path)
        }
        defer { MacAppBuild.result = { _, _ in MacAppBuild.Built() }; promotions.activePromotions = [] }
        func build(_ title: String, line: UInt = #line) -> MacChat.MacBuild {
            let known = Set(c.builds.map(\.id))
            c.build(title: title, brief: "a small app")
            guard let id = c.builds.first(where: { !known.contains($0.id) })?.id else { check(false, "it begins", line: line); exit(1) }
            func now() -> MacChat.MacBuild { c.builds.first { $0.id == id }! }
            wait("the build of \(title) ends", line: line) { now().status != .running && now().status != .queued }
            return now()
        }
        func here(_ b: MacChat.MacBuild) -> Bool { fm.fileExists(atPath: b.folder.path) }

        // a build that failed, put away: its folder goes
        let bad = build("Bad one")
        same(bad.status, .failed, "the answer was no app")
        check(here(bad) && bad.folder.deletingLastPathComponent().lastPathComponent == "mac-builds", "written beside the workspace")
        c.discardBuilds([bad.id])
        wait("its folder goes") { !here(bad) }
        // a folder of that name that this app did not make stays
        try! fm.createDirectory(at: bad.folder, withIntermediateDirectories: true)
        c.discardBuilds([bad.id])
        settle()
        check(here(bad), "only a folder made for a build is ever deleted")
        try! fm.removeItem(at: bad.folder)

        // a send to the phone that still installs from the folder keeps it
        let sent = build("Bad two")
        promotions.activePromotions = [.init(artifactPath: sent.folder.appendingPathComponent("target/python/bad").path)]
        c.discardBuilds([sent.id])
        settle()
        check(here(sent), "the phone may still pull the app from it")
        promotions.activePromotions = []
        c.discardBuilds([sent.id])
        wait("then it goes") { !here(sent) }

        // a build that is done keeps its folder when its card is put away: the app is installed from it
        let first = build("Tally")
        same(first.status, .done, "checked on this Mac")
        c.discardBuilds([first.id])
        settle()
        check(here(first), "a finished app is not deleted")
        // until a later build of the same app is done: that one is the app now
        let second = build("Tally")
        wait("the earlier one's folder goes") { !here(first) }
        check(here(second) && c.builds.first { $0.id == first.id }?.superseded == true, "the later one stays")
        var handed: [String] = []
        c.handOff({ _, _, folder, _, done in handed.append(folder.lastPathComponent); done(true, "") }, phoneKey: "k")
        wait("it is on the phone") { c.builds.first { $0.id == second.id }?.installed == true }
        same(handed, [second.folder.lastPathComponent], "only the later one is put on a phone")
        clear()
    }

    // MARK: the fake app server

    private static func serve() {
        let home = URL(fileURLWithPath: ProcessInfo.processInfo.environment["CODEX_HOME"]!)
        let who = (try? String(contentsOf: home.appendingPathComponent("who"), encoding: .utf8)) ?? "none"
        let log = home.appendingPathComponent("turns.log")
        func send(_ o: [String: Any]) { FileHandle.standardOutput.write(try! JSONSerialization.data(withJSONObject: o) + Data("\n".utf8)) }
        func record(_ s: String) {
            let old = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            try! Data((old + "\(who) " + s.replacingOccurrences(of: "\n", with: " / ") + "\n").utf8).write(to: log)
        }
        func model(_ id: String) -> [String: Any] {
            ["id": id, "displayName": id, "supportedReasoningEfforts": [["reasoningEffort": "low"], ["reasoningEffort": "high"]], "defaultReasoningEffort": "low"]
        }
        var n = 0, slow = false
        func note(_ method: String, _ o: [String: Any]) { send(["method": method, "params": o.merging(["threadId": "t"]) { a, _ in a }]) }
        func item(_ text: String) { note("item/completed", ["item": ["type": "agentMessage", "id": "i\(getpid())-\(n)", "text": text]]) }
        func end(_ status: String, _ info: String? = nil) {
            var turn: [String: Any] = ["id": "u\(n)", "status": status]
            if let info { turn["error"] = ["message": "x", "codexErrorInfo": info] }
            note("turn/completed", ["turn": turn])
        }
        while let line = readLine() {
            guard let q = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], let id = q["id"] else { continue }
            // (the app's answer to a tool call: the turn goes on to its end)
            if q["method"] == nil {
                if (id as? String)?.hasPrefix("tool") == true { item("looked"); end("completed") }
                continue
            }
            let p = q["params"] as? [String: Any] ?? [:]
            let whole = (p["input"] as? [[String: Any]])?.first?["text"] as? String ?? ""
            let text = whole.components(separatedBy: "\n\nNow: ").last!
            func reply(_ o: [String: Any]) { send(["id": id, "result": o]) }
            switch q["method"] as? String {
            case "initialize":
                if who == "EXIT" { exit(1) }
                reply(["userAgent": "fake/0.170.2 (test)"])
            case "account/read":
                reply(["account": who == "none" ? NSNull() : ["type": "chatgpt", "email": "\(who)@example.invalid"] as [String: Any]])
            case "model/list": reply(["data": [model(terra), model(sol)]])
            case "thread/start": reply(["thread": ["id": "t"]])
            case "turn/start":
                n += 1
                record("\(p["model"] ?? "") \(whole)")
                reply(["turn": ["id": "u\(n)"]])
                note("turn/started", ["turn": ["id": "u\(n)"]])
                if text.hasPrefix("DIE") { exit(1) }
                if text.hasPrefix("AUTH") { end("failed", "unauthorized"); continue }
                // the writer of an app: the whole file as one message (or an answer that is no app)
                // a writer that runs one long command, then says nothing more
                if text.hasPrefix("Write this app: Quiet") {
                    note("item/started", ["item": ["type": "commandExecution", "id": "c\(n)", "command": "sleep"]])
                    usleep(1_800_000)
                    note("item/completed", ["item": ["type": "commandExecution", "id": "c\(n)"]])
                    continue
                }
                if text.hasPrefix("Write this app: ") {
                    item(text.contains("Bad") ? "I would rather not." : "import violet\n# app \(n)")
                    end("completed")
                    continue
                }
                // a reply in many small pieces, all at once; and one that ends without its whole message
                if text.hasPrefix("MANY") {
                    for _ in 0..<60 { note("item/agentMessage/delta", ["itemId": "i\(getpid())-\(n)", "delta": "w "]) }
                    item("many words")
                    end("completed")
                    continue
                }
                if text.hasPrefix("BURST") {
                    for word in ["one ", "two ", "three"] { note("item/agentMessage/delta", ["itemId": "i\(getpid())-\(n)", "delta": word]) }
                    end("completed")
                    continue
                }
                // a command that runs for a while, with output, before the answer
                if text.hasPrefix("STEP") {
                    note("item/started", ["item": ["type": "commandExecution", "id": "c\(n)", "command": "cargo build"]])
                    usleep(300_000)
                    note("item/commandExecution/outputDelta", ["itemId": "c\(n)", "delta": "Compiling"])
                    usleep(100_000)
                    note("item/completed", ["item": ["type": "commandExecution", "id": "c\(n)"]])
                    item("built")
                    end("completed")
                    continue
                }
                // a tool call the app answers; and word of other things while the turn runs
                if text.hasPrefix("TOOL") {
                    send(["id": "tool\(n)", "method": "item/tool/call", "params": ["threadId": "t", "tool": "look", "arguments": [:] as [String: Any]]])
                    continue
                }
                if text.hasPrefix("ASIDE") {
                    usleep(300_000)
                    send(["method": "model/rerouted", "params": ["fromModel": "a", "toModel": "b"]])
                    note("item/started", ["item": ["type": "commandExecution", "id": "x\(n)"], "threadId": "another"])
                    send(["method": "model/rerouted", "params": ["fromModel": "a", "toModel": "b"]])
                    continue
                }
                note("item/agentMessage/delta", ["itemId": "i\(getpid())-\(n)", "delta": "writing"])
                if text.hasPrefix("SLOW") || text.hasPrefix("LATE") { slow = text.hasPrefix("SLOW"); continue }
                item("reply to \(who) \(n)")
                end("completed")
            case "turn/steer":
                record("steer \(whole)")
                // both are refused before the reply says that it ended
                if text.hasPrefix("EARLY") {
                    send(["id": id, "error": ["code": -32600, "message": "no active turn to steer"]])
                    if text.hasSuffix("2"), slow { slow = false; item("reply to \(who) \(n)"); end("completed") }
                    continue
                }
                guard text.hasPrefix("LATE") else { reply(["turnId": "u\(n)"]); continue }
                item("reply to \(who) \(n)")
                end("completed")
                send(["id": id, "error": ["code": -32600, "message": "no active turn to steer"]])
            default: reply([:])
            }
        }
    }
}
