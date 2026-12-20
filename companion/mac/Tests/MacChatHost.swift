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
        let sources = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let authored = sources.appendingPathComponent("authored")
        let installed = sources.appendingPathComponent("installed")
        try FileManager.default.createDirectory(at: authored.appendingPathComponent("python/test"), withIntermediateDirectories: true)
        try Data("print(1)".utf8).write(to: authored.appendingPathComponent("python/test/main.py"))
        same(MacChat.toolSourceWorkspace(name: "test", authored: authored, installed: installed), authored,
             "tool build retains authored Python source even when installed elsewhere")
        same(MacChat.toolSourceWorkspace(name: "other", authored: authored, installed: installed), installed,
             "unrelated source is never selected")
        try FileManager.default.removeItem(at: sources)

        if CommandLine.arguments.contains("app-server") { return serve() }
        // the fake Codex: `codex debug models` (CodexDirectTools) answers at once with no catalog
        if CommandLine.arguments.dropFirst().first == "debug" { exit(1) }
        signal(SIGPIPE, SIG_IGN)
        let t0 = Date(timeIntervalSince1970: 1000)
        check(!MacChat.proposalHeld(at: t0.addingTimeInterval(60), builds: [(t0, true)]),
              "Tic Tac Toe built, then 'change the colors': the new proposal offers Build again")
        check(MacChat.proposalHeld(at: t0.addingTimeInterval(-5), builds: [(t0, true)]), "the proposal the build came from stays down")
        check(MacChat.proposalHeld(at: t0.addingTimeInterval(60), builds: [(t0, false)]), "while it builds, no second Build")
        check(!MacChat.proposalHeld(at: t0.addingTimeInterval(60), builds: [(t0, true), (t0.addingTimeInterval(-300), true)]),
              "after a restart, saved cards date the last build: a later change proposal still offers Build")
        check(!MacChat.proposalHeld(at: t0, builds: []), "an app never built: its proposal stands")
        AppDelegate.home = FileManager.default.temporaryDirectory.appendingPathComponent("violet-macchat-\(getpid())")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: home)
        }
        setenv("PIXEL_CODEX_BIN", URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path, 1)
        account("ada")
        turnHandoff()
        voiceBuilds()
        missionWriter()
        retryOneApp()
        missionPlan()
        imageAndPlan()
        buildWaits()
        handOffOnce()
        handOffFails()
        previewNotReadyWaits()
        installOnTheHandset()
        askerDecides()
        onlyTheNewerIsInstalled()
        listedBeforePreviewConnects()
        waitingIsKept()
        builtByTools()
        writtenByInkling()
        eachChatItsOwn()
        eachChatItsModel()
        droppedPhoneLines()
        tryAgainInItsChat()
        decisions()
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
        answeredByInkling()
        streamedWords()
        builderLife()
        quietWriter()
        buildFolders()
        addedFiles()
        print("MacChatHost: ok")
    }

    // MARK: an app written on this Mac, where it goes (BuildPlace), and its hand-over (BuildHandOff)

    /// Writes and checks an app in this chat (the fake ChatGPT answers with a source, the check passes) and
    /// returns the build's id once it has ended.
    private static func built(_ title: String, in c: MacChat, asker: BuildPlace.Asker = .mac, previewOnly: Bool = false,
                              replacing: String? = nil, until: (() -> Bool)? = nil, line: UInt = #line) -> String {
        let program = home.appendingPathComponent("built-\(UUID().uuidString)")
        try! Data("program".utf8).write(to: program)
        MacAppBuild.next = MacAppBuild.Built(ok: true, path: program.path, error: "")
        let before = Set(c.builds.map(\.id))
        c.build(title: title, brief: "A small app for the test.", asker: asker, previewOnly: previewOnly, replacing: replacing)
        guard let id = c.builds.map(\.id).first(where: { !before.contains($0) }) else {
            check(false, "the build begins", line: line)
            return ""
        }
        wait("it is written and checked", line: line) {
            // (`until`: one that is installed at once still runs when its place is asked)
            if let until { return until() }
            let status = c.builds.first { $0.id == id }?.status
            return status != .running && status != .queued
        }
        return id
    }
    private static func build(_ id: String, in c: MacChat) -> MacChat.MacBuild { c.builds.first { $0.id == id }! }
    private static func card(_ id: String, in items: [ConversationItem]) -> BuildCardState? {
        for item in items where item.id == id { if case .build(let card) = item.kind { return card } }
        return nil
    }

    /// An installer that only notes that it was asked, and answers when the test says.
    private final class Installs {
        var asked: [String] = []
        private var answers: [(Bool, String) -> Void] = []
        var installer: MacChat.Installer {
            { [self] name, _, _, _, done in asked.append(name); answers.append(done) }
        }
        func answer(_ ok: Bool, _ text: String = "") {
            let waiting = answers
            answers = []
            waiting.forEach { $0(ok, text) }
        }
    }

    /// The devices of this Mac as HostModel gives them to the engine: Preview, at most one handset, the Mac's
    /// "Auto install on Violet" switch, and Inkling's builder. Each answers as the test sets it.
    private final class Places {
        let preview = Installs(), handset = Installs(), cards = Installs()
        var previewReady = true, handsetHere = true
        var handsetKey: String? = "h"
        var alsoHandset = false, autoApps = true, hasPreview = true
        /// how often BuildPlace's facts were asked for
        var asked = 0
        var always = 0
        var workspace: URL? = nil
        var local: [(request: String, events: MacChat.LocalBuild)] = []
        var cancelled = 0
        var places: MacChat.Places {
            MacChat.Places(
                facts: { [self] asker in
                    asked += 1
                    var f = BuildPlace.Facts()
                    f.asker = asker
                    f.hasPreview = hasPreview
                    f.handset = handsetKey
                    f.alsoHandset = alsoHandset
                    f.autoApps = autoApps
                    return f
                },
                isHandset: { [self] key in key == handsetKey },
                preview: { [self] in previewReady ? preview.installer : nil },
                handset: { [self] key in handsetHere && key == handsetKey ? handset.installer : nil },
                handsetCard: { [self] key in key == handsetKey ? cards.installer : nil },
                previewWait: { "Preview isn’t set up on this Mac yet." },
                always: { [self] in always += 1; alsoHandset = true },
                handsetPaired: { [self] in handsetKey != nil },
                localWorkspace: { [self] in workspace },
                localBuild: { [self] request, events in
                    local.append((request, events))
                    return MacChat.LocalWriter(cancel: { [self] in cancelled += 1 })
                })
        }
    }

    private static func placed(_ name: String, _ places: Places) -> MacChat {
        let c = chat(name)
        c.places = places.places
        return c
    }

    /// The engine as the window has it: its chats kept in a store in `name`, so a new one reads them back.
    private static func keptChat(_ name: String, _ places: Places? = nil) -> MacChat {
        let folder = home.appendingPathComponent(name)
        let c = MacChat(codexHome: home, workspace: folder.appendingPathComponent("mac-chat"), store: ChatStore(folder: folder))
        c.places = places?.places
        return c
    }

    /// With nothing to install it on, a checked app ends done and not installed, and says once that it waits.
    private static func buildWaits() {
        let c = chat("waits")
        var told = 0
        c.onBuildWaiting = { told += 1 }
        let id = built("Focus Timer", in: c)
        same(build(id, in: c).status, .done, "it is written and checked")
        check(!build(id, in: c).installed, "and is on no device")
        let shown = card(id, in: c.unifiedItems)
        check(shown?.installed == false && shown?.waitsToInstall == true, "its card says that it waits")
        settle()
        same(told, 1, "whoever hands it over is told once")
    }

    /// The hand-over installs a waiting app exactly once, however often it is asked for.
    private static func handOffOnce() {
        let c = chat("once"), installs = Installs()
        let id = built("Tally Two", in: c)
        c.handOff(installs.installer)
        c.handOff(installs.installer)
        same(installs.asked, ["tallytwo"], "asked twice before the answer, it is installed once")
        same(build(id, in: c).status, .running, "it is on its way")
        check(card(id, in: c.unifiedItems)?.waitsToInstall == false, "and waits no more")
        installs.answer(true)
        wait("it is installed") { build(id, in: c).installed }
        same(build(id, in: c).status, .done, "it ends done")
        same(build(id, in: c).preview, .installed, "in Preview")
        let shown = card(id, in: c.unifiedItems)
        check(shown?.installed == true && shown?.waitsToInstall == false && shown?.place == "Ready in Preview.", "and its card says where")
        c.handOff(installs.installer)
        settle()
        same(installs.asked.count, 1, "it is not installed a second time")
    }

    /// An install that fails ends the build with why, and nothing sends it again by itself.
    private static func handOffFails() {
        let c = chat("fails"), installs = Installs()
        let id = built("Dice", in: c)
        c.handOff(installs.installer)
        installs.answer(false, "why")
        wait("it failed") { build(id, in: c).status == .failed }
        same(build(id, in: c).detail, "why", "with the reason")
        check(card(id, in: c.unifiedItems)?.waitsToInstall == false, "it does not say it waits")
        c.handOff(installs.installer)
        settle()
        same(installs.asked.count, 1, "and it is not tried again unasked")
    }

    /// Preview not ready when the app is checked (off, or failed to start): it waits, and the hand-off installs it.
    /// What HostModel does with a decision: ready installs what waits, once; any wait installs nothing.
    private static func previewNotReadyWaits() {
        let p = Places()
        p.previewReady = false
        let c = placed("not-ready", p)
        var told = 0
        c.onBuildWaiting = { told += 1 }
        let id = built("Metronome", in: c)
        same(p.preview.asked, [], "Preview is not asked while it is not ready")
        same(build(id, in: c).status, .done, "it is checked, not failed")
        check(card(id, in: c.unifiedItems)?.waitsToInstall == true, "and its card says that it waits")
        same(told, 1, "whoever hands it over is told once")
        var lookedUp: [String] = []
        for wait in [BuildHandOff.Wait.starting, .connecting, .previewOff, .keysUnreadable(nil), .linkNotSaved("")] {
            MacChat.handOver(.wait(wait), shared: c) { lookedUp.append($0); return p.preview.installer }
        }
        same(p.preview.asked, [], "a decision to wait installs nothing")
        same(lookedUp, [], "and asks for no device")
        MacChat.handOver(.ready("preview"), shared: c) { _ in nil }
        same(p.preview.asked, [], "nor does a device this Mac does not hold")
        MacChat.handOver(.ready("preview"), shared: c) { lookedUp.append($0); return p.preview.installer }
        MacChat.handOver(.ready("preview"), shared: c) { _ in p.preview.installer }
        same(lookedUp, ["preview"], "ready: the device the decision named")
        same(p.preview.asked, ["metronome"], "ready: the hand-off installs it, once")
        p.preview.answer(true)
        wait("it is installed") { build(id, in: c).installed }
        // Preview that is ready when the app is checked gets it at once
        p.previewReady = true
        let direct = built("Tuner", in: c) { p.preview.asked.count == 2 }
        same(p.preview.asked, ["metronome", "tuner"], "a ready Preview is asked directly")
        p.preview.answer(true)
        wait("it is installed") { build(direct, in: c).installed }
        same(told, 1, "and nothing waited for it")
    }

    /// Asked on the Mac with one handset paired and the switch off: Preview only, and the card asks. Once puts this
    /// one on the handset; Always turns the switch on, and the next goes to both without a question. An app that is
    /// already on the handset is no exception. With no handset the card only says it is in Preview.
    private static func installOnTheHandset() {
        let p = Places()
        let c = placed("handset", p)
        let first = built("Metronome", in: c) { p.preview.asked.count == 1 }
        same(p.handset.asked, [], "the switch is off: not on the handset")
        p.preview.answer(true)
        wait("in Preview") { build(first, in: c).preview == .installed }
        var shown = card(first, in: c.unifiedItems)
        same(shown?.place, "Ready in Preview. Install on your Violet?", "the card asks")
        same(shown?.placeKeys, ["Once", "Always"], "with Once and Always")
        c.alsoOnHandset(first, always: false)
        same(p.handset.asked, ["metronome"], "Once: this one goes on the handset")
        same(build(first, in: c).handset, .installing, "it is on its way there")
        p.handset.answer(true)
        wait("on the handset") { build(first, in: c).handset == .installed }
        shown = card(first, in: c.unifiedItems)
        check(shown?.place == "In Preview and on your Violet." && shown?.placeKeys == [], "both, and nothing more to ask")
        check(!p.alsoHandset, "Once leaves the switch as it was")
        // the same app again, built in Preview again: still asks (it being on the handset changes nothing)
        let again = built("Metronome", in: c) { p.preview.asked.count == 2 }
        p.preview.answer(true)
        wait("in Preview") { build(again, in: c).preview == .installed }
        same(p.handset.asked, ["metronome"], "not put on the handset by itself")
        same(card(again, in: c.unifiedItems)?.place, BuildPlace.askHandset, "its card asks")
        c.alsoOnHandset(again, always: true)
        same(p.always, 1, "Always turns the switch on")
        same(p.handset.asked, ["metronome", "metronome"], "and puts this one there")
        p.handset.answer(true)
        // with the switch on: both, no question
        let next = built("Tuner", in: c) { p.preview.asked.count == 3 && p.handset.asked.count == 3 }
        same(p.handset.asked.last, "tuner", "the switch on: it goes on the handset too")
        p.preview.answer(true)
        p.handset.answer(true)
        wait("in both") { build(next, in: c).preview == .installed && build(next, in: c).handset == .installed }
        same(card(next, in: c.unifiedItems)?.place, "In Preview and on your Violet.", "and says where it is installed")
        // a handset that does not install by itself gets a card with Install
        p.autoApps = false
        let carded = built("Ledger", in: c) { p.cards.asked == ["ledger"] }
        p.preview.answer(true)
        p.cards.answer(true)
        wait("sent") { build(carded, in: c).handset == .sent }
        same(card(carded, in: c.unifiedItems)?.place, "In Preview. Sent to your Violet: tap Install there.", "it says so")
        p.autoApps = true
        // a handset install that fails says why and offers to try again; Preview keeps it
        p.alsoHandset = false
        let failing = built("Atlas", in: c) { p.preview.asked.count == 5 }
        p.preview.answer(true)
        wait("in Preview") { build(failing, in: c).preview == .installed }
        c.alsoOnHandset(failing, always: false)
        p.handset.answer(false, "It is away.")
        wait("it failed there") { build(failing, in: c).handset == .failed }
        shown = card(failing, in: c.unifiedItems)
        check(shown?.place == "Couldn't install on your Violet: It is away." && shown?.placeKeys == ["Try again"], "with the reason and Try again")
        same(build(failing, in: c).status, .done, "it is still done: Preview has it")
        // no handset (or two): no question and no switch
        p.handsetKey = nil
        let alone = built("Compass", in: c) { p.preview.asked.count == 6 }
        p.preview.answer(true)
        wait("in Preview") { build(alone, in: c).preview == .installed }
        shown = card(alone, in: c.unifiedItems)
        check(shown?.place == "Ready in Preview." && shown?.placeKeys == [], "with no handset: Ready in Preview.")
        c.alsoOnHandset(alone, always: false)
        same(p.handset.asked.count, 4, "and nothing can send it to one")
        // a handset paired since: the cards follow at the next hand-off
        p.handsetKey = "h"
        c.handOff()
        same(card(alone, in: c.unifiedItems)?.place, BuildPlace.askHandset, "now it asks")
    }

    /// Asked on a handset: it goes there alone, never to Preview, and the other handset's or Preview's readiness
    /// changes nothing. A mission asked on the Mac stays in Preview whatever the switch.
    private static func askerDecides() {
        let p = Places()
        p.alsoHandset = true
        let c = placed("asker", p)
        let id = built("Ledger", in: c, asker: .handset("h")) { p.handset.asked == ["ledger"] }
        same(p.preview.asked, [], "Preview does not get it")
        p.handset.answer(true)
        wait("it is on the handset") { build(id, in: c).handset == .installed }
        same(build(id, in: c).phoneKey, "h", "the handset that asked")
        same(card(id, in: c.unifiedItems)?.place, "On your Violet.", "its card says where")
        // a mission: Preview alone, also with the switch on and the handset here
        let mission = built("Compass", in: c, previewOnly: true) { p.preview.asked == ["compass-a"] }
        p.preview.answer(true)
        wait("in Preview") { build(mission, in: c).preview == .installed }
        same(p.handset.asked, ["ledger"], "not on the handset")
        check(card(mission, in: c.unifiedItems)?.previewOnly == true && card(mission, in: c.unifiedItems)?.place == "Ready in Preview.",
              "its card knows it is for Preview alone, and asks nothing")
        // a handset that is away: it waits for it, and the hand-off delivers it once it is back
        p.handsetHere = false
        let away = built("Tuner", in: c, asker: .handset("h"))
        same(build(away, in: c).handset, .waiting, "it waits for the handset")
        p.handsetHere = true
        c.handOff()
        same(p.handset.asked, ["ledger", "tuner"], "and goes when it is back")
        p.handset.answer(true)
        // the decision for Preview alone, and the words for it
        let key = String(repeating: "3d", count: 32)
        var phone = BuildHandOff.Facts()
        phone.target = key
        phone.targetIsEmulator = false
        phone.online = true
        phone.preview = .none
        same(BuildHandOff.decidePreviewOnly(phone), .wait(.noPreview), "an app for Preview alone waits for Preview")
        same(BuildHandOff.label(BuildHandOff.remedy(.wait(.noPreview), panelOpen: true)), nil, "with no key that would do nothing")
        phone.preview = .off
        same(BuildHandOff.decidePreviewOnly(phone), .wait(.previewOff), "Preview is off: that is why")
        same(BuildHandOff.label(BuildHandOff.remedy(BuildHandOff.decidePreviewOnly(phone), panelOpen: true)), "Start Preview", "and the key starts it")
        same(BuildHandOff.waiting(.wait(.starting)), "Waiting for Preview", "it waits for Preview")
        same(BuildHandOff.waiting(.ready(key)), "Ready to install in Preview", "ready is not waiting")
        same(BuildHandOff.waiting(nil), "Waiting for Preview", "with nothing known it waits for Preview")
    }

    /// Two builds of one app that both wait: only the newer is installed, and the older says it was passed.
    private static func onlyTheNewerIsInstalled() {
        let c = chat("newer"), installs = Installs()
        let older = built("Stopwatch", in: c), newer = built("Stopwatch", in: c)
        check(older != newer, "two builds")
        let was = card(older, in: c.unifiedItems)
        check(was?.superseded == true, "the older card says a newer one took its place")
        check(was?.waitsToInstall == false, "and does not say it waits")
        check(card(newer, in: c.unifiedItems)?.waitsToInstall == true, "the newer one waits")
        c.handOff(installs.installer)
        same(installs.asked, ["stopwatch"], "one install")
        same(build(newer, in: c).status, .running, "of the newer")
        same(build(older, in: c).status, .done, "the older is left as it ended")
        installs.answer(true)
        wait("it is installed") { build(newer, in: c).installed }
        check(!build(older, in: c).installed, "the older is on no device")
        c.handOff(installs.installer)
        settle()
        same(installs.asked.count, 1, "and is not sent after it")
    }

    /// With a phone paired and Preview not connected yet, an app that is being written or waits is listed under
    /// Preview from its start: it has a row in the sidebar, and a page.
    private static func listedBeforePreviewConnects() {
        let c = chat("listed"), phone = String(repeating: "4e", count: 32), preview = String(repeating: "5f", count: 32)
        let id = built("Metronome", in: c), onPhone = built("Tuner", in: c, asker: .handset(phone))
        let items = c.unifiedItems
        func ids(_ list: [ConversationItem]) -> [String] { list.map(\.id) }
        var split = BuildHandOff.listedByDevice(items, previewKey: nil, hasPreview: true, phoneKey: phone)
        same(ids(split.preview), [id], "Preview not connected yet: the app asked on the Mac is Preview's")
        same(ids(split.phone), [onPhone], "the phone's is the phone's")
        split = BuildHandOff.listedByDevice(items, previewKey: preview, hasPreview: true, phoneKey: phone)
        same(ids(split.preview), [id], "and it stays there when Preview connects")
        same(ids(split.phone), [onPhone], "the phone's unchanged")
        split = BuildHandOff.listedByDevice(items, previewKey: nil, hasPreview: false, phoneKey: phone)
        same(ids(split.preview), [], "a Mac with no Preview lists nothing under it")
        split = BuildHandOff.listedByDevice(items, previewKey: preview, hasPreview: true, phoneKey: nil)
        same(ids(split.phone), [], "nor under a phone that is not here")
        let waiting = YourAppsCatalog.BuildInput(id: id, title: "Metronome", appName: "metronome", status: .done, installed: false)
        let catalog = CoexistingAppsCatalog.reconcile(
            emulator: .init(origin: .emulator, builds: [waiting], inventory: .unpaired, workspace: nil),
            physical: .init(origin: .physical(deviceID: phone, name: "Violet"), builds: [], inventory: .unpaired, workspace: nil))
        same(catalog.items.filter { $0.rawEntryID == id && $0.origin == .emulator }.count, 1, "it has its row")
    }

    /// An app that waits is still there after the app is quit and opened again, in its chat, and is installed once.
    /// A card that still asks "Install on your Violet?" keeps its keys after a relaunch.
    private static func waitingIsKept() {
        let installs = Installs()
        let before = keptChat("kept")
        let id = built("Planner", in: before)
        let gone = built("Vanished", in: before)
        try? FileManager.default.removeItem(at: build(gone, in: before).builtBinary!)
        let chatID = before.chatID
        let again = keptChat("kept")
        same(again.chatID, chatID, "opened again: the same chat")
        same(again.builds.map(\.id), [id], "the app that waited is there (not one whose file is gone)")
        same(build(id, in: again).status, .done, "written and checked")
        check(!build(id, in: again).installed, "on no device yet")
        let shown = card(id, in: again.unifiedItems)
        check(shown?.title == "Planner" && shown?.waitsToInstall == true && shown?.chat == chatID, "its card waits as before, in its chat")
        same(card(gone, in: again.unifiedItems)?.status, .stopped, "the one whose file is gone is not offered")
        again.handOff(installs.installer)
        same(installs.asked, ["planner"], "the hand-over installs it")
        same(keptChat("kept").builds.map(\.id), [id], "quit before the device answered: it still waits")
        installs.answer(true)
        wait("it is installed") { build(id, in: again).installed }
        same(keptChat("kept").builds.count, 0, "once installed it is not brought back, or installed again")
        // one that failed to install ends there, as in one sitting
        let failing = keptChat("kept-failed")
        let bad = built("Atlas", in: failing)
        failing.handOff(installs.installer)
        installs.answer(false, "why")
        wait("it failed") { build(bad, in: failing).status == .failed }
        same(keptChat("kept-failed").builds.count, 0, "a failed install is not sent again at the next start")
        // in Preview, asking about the handset: after a relaunch the keys still work
        let p = Places()
        let asking = keptChat("kept-asking", p)
        let app = built("Sundial", in: asking) { p.preview.asked == ["sundial"] }
        p.preview.answer(true)
        wait("in Preview") { build(app, in: asking).preview == .installed }
        let relaunched = keptChat("kept-asking", p)
        same(relaunched.builds.count, 0, "nothing waits")
        let kept = card(app, in: relaunched.unifiedItems)
        check(kept?.place == BuildPlace.askHandset && kept?.placeKeys == ["Once", "Always"], "the card still asks, with its keys")
        relaunched.alsoOnHandset(app, always: false)
        same(p.handset.asked, ["sundial"], "Once still puts it on the handset")
        p.handset.answer(true)
        wait("on the handset") { relaunched.builds.first { $0.id == app }?.handset == .installed }
    }

    /// The chat's tools built an app in Preview in a turn: BuildPlace is asked once for it when the turn ends.
    /// The switch off: a card that asks; on: it goes on the handset. No handset: nothing is added.
    private static func builtByTools() {
        let p = Places()
        let c = placed("tools", p)
        let workspace = home.appendingPathComponent("preview-workspace")
        AppDelegate.shared.emulatorTenant = .init(workspace: workspace)
        defer { AppDelegate.shared.emulatorTenant = nil }
        c.recordTurnTool("emulator_apps_build", app: "metronome")
        c.recordTurnTool("emulator_apps_install", app: "metronome")
        c.recordTurnTool("emulator_screenshot", app: "metronome")
        c.placeToolBuilds()
        same(p.asked, 1, "asked once for the app, however many tools named it")
        same(c.builds.count, 1, "one card")
        let id = c.builds[0].id
        same(card(id, in: c.unifiedItems)?.place, BuildPlace.askHandset, "it is in Preview, and the card asks")
        c.alsoOnHandset(id, always: false)
        same(p.handset.asked, ["metronome"], "Once puts it on the handset")
        p.handset.answer(true)
        let before = p.asked
        c.placeToolBuilds()
        same(p.asked, before, "a turn with no app built asks nothing")
        p.alsoHandset = true
        c.recordTurnTool("emulator_apps_hotswap", app: "tuner")
        c.placeToolBuilds()
        same(p.handset.asked, ["metronome", "tuner"], "the switch on: it goes on the handset")
        p.handset.answer(true)
        p.handsetKey = nil
        c.recordTurnTool("emulator_apps_build", app: "ledger")
        c.placeToolBuilds()
        same(c.builds.count, 2, "no handset: no card")
    }

    /// Asked of a chat Inkling answers: Inkling's builder writes it in the workspace it is given, through the same
    /// queue; once it says the app is written and checked, the build goes on from there like any other.
    private static func writtenByInkling() {
        clear()
        let p = Places()
        p.workspace = nil
        let c = placed("inkling-build", p)
        c.local = MacChat.LocalRoute(answers: { true }, port: { 1 })
        var told = 0
        c.onBuildWaiting = { told += 1 }
        check(c.build(title: "Tip Calculator", brief: "make me a tip calculator app"), "a build begins with Inkling")
        let id = c.builds.last!.id
        same(build(id, in: c).status, .queued, "with nowhere to write it yet it waits")
        same(build(id, in: c).detail, "Preview isn’t set up on this Mac yet.", "and says why")
        same(told, 1, "whoever hands it over is told")
        same(p.local.count, 0, "Inkling is not asked yet")
        p.workspace = home.appendingPathComponent("inkling-workspace")
        c.handOff()
        wait("Inkling's builder is asked") { p.local.count == 1 }
        check(p.local[0].request.hasPrefix("Tip Calculator: "), "with the app and what it is for")
        same(asked(), [], "ChatGPT writes nothing")
        p.local[0].events.progress("Writing main.py")
        wait("it shows") { build(id, in: c).detail == "Writing main.py" }
        let program = home.appendingPathComponent("inkling-built")
        try! Data("program".utf8).write(to: program)
        p.local[0].events.installed("tipcalculator", "Tip Calculator", program.path)
        wait("it is checked and goes to Preview") { p.preview.asked == ["tipcalculator"] }
        p.preview.answer(true)
        wait("in Preview") { build(id, in: c).preview == .installed }
        check(build(id, in: c).steps.contains("Inkling wrote it"), "its steps say who wrote it")
        same(card(id, in: c.unifiedItems)?.place, BuildPlace.askHandset, "and the card says where it is")
        // one Inkling gives up on fails with its words; Stop cancels the builder
        check(c.build(title: "Egg Timer", brief: "an egg timer"), "another begins")
        let failing = c.builds.last!.id
        wait("asked") { p.local.count == 2 }
        p.local[1].events.done(false, "Inkling couldn’t make it pass its check.")
        wait("it failed") { build(failing, in: c).status == .failed }
        same(build(failing, in: c).detail, "Inkling couldn’t make it pass its check.", "with Inkling's words")
        check(c.build(title: "Dice", brief: "dice"), "another begins")
        wait("asked") { p.local.count == 3 }
        c.stopBuild(c.builds.last!.id)
        same(p.cancelled, 1, "Stop cancels Inkling's builder")
    }

    /// The window's engine keeps each chat's words, model and files: New chat starts another (in its own folder, on
    /// the model picked last), going back brings the old one whole, and its ChatGPT is locked to its own folders.
    private static func eachChatItsOwn() {
        clear()
        let folder = home.appendingPathComponent("own")
        let c = MacChat(codexHome: home, workspace: folder.appendingPathComponent("mac-chat"), store: ChatStore(folder: folder))
        c.start()
        wait("ChatGPT is ready") { c.status == .ready }
        say("first chat words", to: c)
        guard let first = c.chatID, let store = c.store else { return check(false, "a chat was made") }
        let firstFolder = c.chatFolder
        same(firstFolder.standardizedFileURL.path, store.folder(of: first)!.standardizedFileURL.path, "its files are in chats/<id>/")
        let picture = home.appendingPathComponent("picture.png")
        try! Data("png".utf8).write(to: picture)
        guard case .success(let copies) = c.attach([picture]) else { return check(false, "a file is added") }
        let own = firstFolder.resolvingSymlinksInPath().path + "/"
        check(copies.allSatisfy { $0.resolvingSymlinksInPath().path.hasPrefix(own) }, "a file added is copied into this chat's folder")
        c.newChat()
        guard let second = c.chatID, second != first else { return check(false, "a new chat") }
        check(c.chatFolder != firstFolder && c.lines.isEmpty, "a new chat has its own folder and no words")
        check(FileManager.default.fileExists(atPath: copies[0].path), "New chat clears nothing of the chat before")
        wait("ChatGPT is ready") { c.status == .ready }
        say("second chat words", to: c)
        c.open(first)
        same(c.chatID, first, "back in the first chat")
        same(c.lines.map(\.text).first, "first chat words", "its words are there")
        same(c.chatFolder.path, firstFolder.path, "and its files")
        wait("ChatGPT is ready") { c.status == .ready }
        // each thread is locked to the folders of the chat it was started for, and every chat's folder is closed
        let threads = ((try? String(contentsOf: home.appendingPathComponent("threads.log"), encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
        check(threads.count >= 3, "a thread for each chat taken up (\(threads.count))")
        if let last = threads.last {
            check(last.contains("chats/\(first)/attachments=read") && !last.contains(second), "the last names the first chat's folders alone: \(last)")
            check(last.contains("chats=deny"), "and closes every chat's folder")
        }
        say("first chat again", to: c)
        check(asked().last?.contains("second chat words") == false, "the other chat's words are not sent")
        c.newChat()
        clear()
    }

    /// Ready to install, or the reason in words and the one key that helps.
    private static func decisions() {
        typealias H = BuildHandOff
        let key = String(repeating: "12", count: 32)
        func decide(_ change: (inout H.Facts) -> Void) -> H.Decision {
            var f = H.Facts()
            change(&f)
            return H.decide(f)
        }
        // the keys could not be read: it says so, with the store's own reason, and offers to try again
        let reason = "Unlock your login keychain, then try again."
        let unreadable = decide { $0.keys = .unreadable(reason); $0.preview = .running }
        same(unreadable, .wait(.keysUnreadable(reason)), "unreadable keys are the reason")
        let said = H.sentence(.keysUnreadable(reason))
        check(said.contains("can’t open its saved keys") && said.contains(reason), "said in words, with why")
        same(H.remedy(unreadable, panelOpen: true), .retryKeys, "and can be tried again")
        same(H.label(.retryKeys), "Try again", "by its name")
        check(!H.sentence(.keysUnreadable(nil)).hasSuffix(" "), "with no reason it is still a sentence")
        // Preview's own keys, kept in the app's folder, are enough for Preview
        same(decide { $0.keys = .emulatorOnly; $0.preview = .running; $0.target = key; $0.online = true }, .ready(key),
             "Preview works without the keychain")
        same(decide { $0.keys = .unreadable(nil); $0.preview = .running; $0.target = key; $0.attached = true; $0.helloDone = true },
             .ready(key), "a device that is here is ready whatever the keys")
        // Preview's states
        same(decide { $0.preview = .none }, .wait(.noPreview), "no Preview on this Mac")
        same(decide { $0.preview = .off }, .wait(.previewOff), "off")
        same(decide { $0.preview = .off; $0.target = key }, .wait(.previewOff), "off, though it is known")
        same(decide { $0.preview = .starting }, .wait(.starting), "starting")
        same(decide { $0.preview = .running }, .wait(.starting), "running, not yet known to this Mac")
        same(decide { $0.preview = .setUpFailed }, .wait(.previewSetUpFailed), "its set-up did not finish")
        same(decide { $0.preview = .failed("No disk space.") }, .wait(.previewFailed("No disk space.")), "it could not start")
        same(decide { $0.preview = .running; $0.target = key }, .wait(.connecting), "known, not connected")
        same(decide { $0.preview = .running; $0.target = key; $0.attached = true }, .wait(.connecting), "nor said hello")
        same(decide { $0.preview = .running; $0.target = key; $0.online = true }, .ready(key), "connected")
        // Preview set itself up and this Mac could not save its link to it: said, not "starting" for ever
        let refused = "Unlock your login keychain, then try again."
        let notSaved = decide { $0.preview = .running; $0.linkNotSaved = refused }
        same(notSaved, .wait(.linkNotSaved(refused)), "the link could not be saved")
        check(H.sentence(.linkNotSaved(refused)).contains("couldn’t save its connection")
              && H.sentence(.linkNotSaved(refused)).hasSuffix(refused), "said in words, with why")
        check(!H.sentence(.linkNotSaved("")).hasSuffix(" "), "with no reason it is still a sentence")
        same(H.label(H.remedy(notSaved, panelOpen: true)), "Try again", "and can be tried again, with Preview in view")
        same(H.panelNotice(notSaved, previewRunning: true), .linkNotSaved(refused), "Preview's panel says it too")
        same(decide { $0.preview = .off; $0.linkNotSaved = refused }, .wait(.previewOff), "off comes first: starting it tries again")
        same(decide { $0.preview = .running; $0.linkNotSaved = refused; $0.target = key; $0.online = true }, .ready(key),
             "once it is a device here the old reason is gone")
        same(decide { $0.keys = .unreadable(nil); $0.preview = .running; $0.linkNotSaved = refused }, .wait(.keysUnreadable(nil)),
             "keys that cannot be read are the first reason")
        let damaged = decide { $0.preview = .running; $0.setUpDamaged = true }
        same(damaged, .wait(.previewSetUpDamaged), "a set-up that names no key")
        same(H.label(H.remedy(damaged, panelOpen: true)), nil, "has no key that would do nothing")
        same(H.panelNotice(damaged, previewRunning: true), .previewSetUpDamaged, "and is said in the panel")
        same(decide { $0.preview = .off; $0.target = key; $0.targetIsEmulator = false }, .wait(.phoneAway), "a phone that is away")
        same(decide { $0.target = key; $0.targetIsEmulator = false; $0.online = true }, .ready(key), "a phone that is here")
        // each key does something, or is not there
        same(H.label(H.remedy(.ready(key), panelOpen: true)), "Install in Preview", "ready")
        same(H.label(H.remedy(.wait(.previewOff), panelOpen: true)), "Start Preview", "off")
        for wait in [H.Wait.previewFailed("x"), .previewSetUpFailed, .connecting] {
            same(H.label(H.remedy(.wait(wait), panelOpen: true)), "Restart Preview", "\(wait)")
        }
        same(H.label(H.remedy(.wait(.starting), panelOpen: false)), "Show Preview", "starting, out of view")
        same(H.label(H.remedy(.wait(.starting), panelOpen: true)), nil, "starting, in view: no key that does nothing")
        same(H.label(H.remedy(.wait(.noPreview), panelOpen: true)), nil, "nor with no Preview")
        same(H.label(H.remedy(.wait(.phoneAway), panelOpen: false)), nil, "nor for a phone that is away")
        for wait in [H.Wait.keysUnreadable(nil), .noPreview, .previewOff, .previewFailed("x"), .previewSetUpFailed,
                     .starting, .connecting, .phoneAway, .linkNotSaved(""), .previewSetUpDamaged] {
            check(!H.sentence(wait).isEmpty, "every wait has its sentence")
        }
        // Preview's panel speaks up only when it runs and is not linked
        same(H.panelNotice(.wait(.previewSetUpFailed), previewRunning: true), .previewSetUpFailed, "on and never linked")
        same(H.panelNotice(.wait(.keysUnreadable(nil)), previewRunning: true), .keysUnreadable(nil), "or not allowed to")
        same(H.panelNotice(.wait(.connecting), previewRunning: true), nil, "a link that is coming up needs no notice")
        same(H.panelNotice(.wait(.starting), previewRunning: true), nil, "nor one that is starting")
        same(H.panelNotice(.wait(.keysUnreadable(nil)), previewRunning: false), nil, "nor a Preview that is off")
        same(H.panelNotice(.ready(key), previewRunning: true), nil, "nor one that is ready")
    }

    /// A chat's model: one nobody picked is fixed by its first line, so connecting or losing ChatGPT later never
    /// moves its words to the other; only the owner's pick changes a chat's model or what a new chat starts on, never
    /// a chat taken up again putting its own model back in the picker.
    private static func eachChatItsModel() {
        clear()
        let folder = home.appendingPathComponent("models")
        let store = ChatStore(folder: folder)
        let c = MacChat(codexHome: home, workspace: folder.appendingPathComponent("mac-chat"), store: store)
        // who answers, as HostModel asks it: the chat's own model, else the setup choice (here: ChatGPT until it
        // is "connected" away)
        var setupSaysLocal = false
        c.local = MacChat.LocalRoute(answers: { store.currentModel.map(\.isLocal) ?? setupSaysLocal }, port: { 1 })
        choices.choose(.codex, model: sol, path: .typedChat)
        // the picker reaches the engine as HostModel wires it
        choices.onPick = { provider in if provider == .codex { c.modelPicked() } }
        defer { choices.onPick = { _ in } }
        c.start()
        wait("ChatGPT is ready") { c.status == .ready }
        say("private words", to: c)
        guard let first = c.chatID else { return check(false, "a chat was made") }
        same(store.file(first)?.model?.kind, "chatgpt", "nobody picked: who answered the first line is the chat's model")
        same(store.file(first)?.model?.model, sol, "with its model")
        same(store.modelForNewChat?.model, sol, "and a new chat starts on it")
        setupSaysLocal = true
        check(!c.answersLocally, "what would answer a chat nobody picked for now does not move this one")

        // the owner picks Terra in this chat; a second chat is moved to Inkling
        choices.choose(.codex, model: terra, path: .typedChat)
        same(store.file(first)?.model?.model, terra, "the owner's pick is this chat's")
        c.newChat()
        same(store.currentModel?.model, terra, "a new chat starts on the model picked last")
        store.setModel(.local)
        same(store.modelForNewChat, .local, "Inkling, picked last")
        // the first chat taken up again puts Terra back in the picker (it holds Sol now)
        choices.onPick = { _ in }
        choices.choose(.codex, model: sol, path: .typedChat)
        choices.onPick = { provider in if provider == .codex { c.modelPicked() } }
        c.open(first)
        same(choices.route(.typedChat).model, terra, "the chat taken up again answers on its own model")
        same(store.modelForNewChat, .local, "which the owner did not pick: a new chat still starts on Inkling")
        same(store.file(first)?.model?.model, terra, "and it stays the chat's")
        c.newChat()
        same(store.currentModel, .local, "New chat starts on Inkling")
        setupSaysLocal = false
        choices.onPick = { _ in }
        choices.choose(.codex, model: sol, path: .typedChat)
        clear()
    }

    /// A phone's line that waits on the Mac behind a reply is not dropped without a word when the Mac moves to
    /// another chat: the phone is told, and can send it again.
    private static func droppedPhoneLines() {
        clear()
        let server = FakeInkling()
        defer { server.stop() }
        let go = DispatchSemaphore(value: 0)
        server.on { call in
            call.head()
            call.piece("Thinking")
            go.wait()
            call.chunk("data: [DONE]\n\n")
            call.end()
        }
        let c = keptChat("dropped")
        c.local = MacChat.LocalRoute(answers: { true }, port: { server.port })
        var told: [(String, String)] = []
        c.onDropped = { chat, message in told.append((chat, message.mid ?? "")) }
        check(c.send("first", via: "phone", from: "h", mid: String(repeating: "a", count: 32)), "the phone's first line goes")
        let chat = c.chatID ?? ""
        check(c.send("second", via: "phone", from: "h", mid: String(repeating: "b", count: 32)), "its second waits behind the reply")
        check(c.send("from the Mac"), "and one typed here")
        same(c.queued.count, 2, "both wait")
        c.newChat()
        go.signal()
        same(told.map(\.0), [chat], "the phone is told of its line that waited, in the chat it was typed into")
        same(told.map(\.1), [String(repeating: "b", count: 32)], "by its own id (not of the one that went, nor the Mac's)")
        c.newChat()
    }

    /// Try again on a card of an earlier chat builds in that chat, on its model: it is taken up again first.
    private static func tryAgainInItsChat() {
        clear()
        let c = keptChat("again")
        c.start()
        wait("ChatGPT is ready") { c.status == .ready }
        say("make me a timer", to: c)
        guard let first = c.chatID else { return check(false, "a chat") }
        let id = built("Timer", in: c)
        same(build(id, in: c).chat, first, "the build is the first chat's")
        c.newChat()
        wait("ChatGPT is ready") { c.status == .ready }
        say("something else", to: c)
        check(c.chatID != first, "another chat is current")
        let again = built("Timer", in: c, replacing: id)
        same(c.chatID, first, "Try again took the card's chat up again")
        same(build(again, in: c).chat, first, "and its new card is that chat's")
        c.newChat()
    }

    /// The chat with no phone, answered by Inkling on this Mac: the same chat and the same kept words, a reply that
    /// streams, Stop, what waits in line, and one plain sentence when Inkling cannot answer. ChatGPT is never asked.
    private static func answeredByInkling() {
        clear()
        let server = FakeInkling()
        defer { server.stop() }
        var local = true
        let c = keptChat("inkling")
        c.local = MacChat.LocalRoute(answers: { local }, port: { server.port })
        let go = DispatchSemaphore(value: 0)
        server.on { call in
            call.head()
            call.piece("Hello")
            go.wait()
            call.piece(" from Inkling.")
            call.chunk("data: [DONE]\n\n")
            call.end()
        }
        check(c.send("Who is this?"), "it goes with no ChatGPT and no phone")
        check(c.inTurn && c.canStopReply, "a reply is being written, and can be stopped")
        wait("the first words show") { c.streaming == "Hello" }
        same(c.lines.map(\.text), ["Who is this?"], "the reply is not a line until it ends")
        c.queue("And then?")
        same(c.queued.map(\.text), ["And then?"], "a second message waits for the first reply")
        go.signal(); go.signal()
        wait("both replies end") { !c.inTurn && c.lines.count == 4 }
        same(c.lines.map(\.text), ["Who is this?", "Hello from Inkling.", "And then?", "Hello from Inkling."], "asked one at a time, in order")
        same(c.lines.map(\.user), [true, false, true, false], "who said what")
        check(c.streaming == nil && c.thinking == nil && c.queued.isEmpty && c.problem == nil, "nothing is left over")
        let second = (server.calls.last?.body["messages"] as? [[String: String]] ?? []).map { $0["content"] ?? "" }
        same(Array(second.dropFirst()), ["Who is this?", "Hello from Inkling.", "And then?"], "Inkling is sent the chat so far")
        same(c.status, .off, "ChatGPT was never started")
        same(asked(), [], "and never asked")

        // the words are in the same chat store: a new launch has them
        let again = keptChat("inkling")
        same(again.lines.map(\.text), c.lines.map(\.text), "kept on disk like any chat here")

        // Stop: the reply ends where it is, its words stay, and nothing is called a failure
        server.on { call in
            call.head()
            call.piece("One two")
            var byte: UInt8 = 0
            _ = recv(call.fd, &byte, 1, 0)
            call.drop()
        }
        check(c.send("Count for me"), "it goes")
        wait("words show") { c.streaming == "One two" }
        let failed = c.failures
        c.stopReply()
        check(!c.inTurn && !c.canStopReply && c.streaming == nil, "stopped")
        same(c.lines.last?.text, "One two", "the words that had come are kept")
        check(c.problem == nil && c.failures == failed, "Stop is not a failure")
        settle()
        same(c.lines.last?.text, "One two", "and nothing arrives after it")

        // Inkling is not running: one plain sentence, the message stays in the chat, what waits in line stays there
        let down = FakeInkling()
        let dead = down.port
        down.stop()
        let d = chat("inkling-down")
        d.local = MacChat.LocalRoute(answers: { true }, port: { dead })
        check(d.send("Anyone?"), "it is asked")
        d.queue("Later")
        wait("it is told") { !d.inTurn }
        same(d.problem, "Inkling 2 Mini is not running on this Mac. Start it in Settings → Models, then send again.", "why, in one sentence")
        same(d.notice, d.problem, "and that is what stands under the composer, with nothing about ChatGPT")
        same(d.lines.map(\.text), ["Anyone?"], "no made-up reply")
        same(d.queued.map(\.text), ["Later"], "what waited is not sent into the same failure")
        same(d.failures, 1, "counted once")

        // out of memory in the middle: what had come stays, and the sentence says so
        server.on { call in
            if call.path.hasSuffix("/violet/runtime-error") {
                return call.json(200, ["code": "metal_out_of_memory", "error": "Inkling ran out of GPU memory (Metal: Insufficient Memory)."])
            }
            call.head()
            call.piece("Partly")
            usleep(50_000)
            call.drop()
        }
        check(c.send("A long one"), "it goes")
        wait("it is told") { !c.inTurn }
        same(c.lines.last?.text, "Partly", "the words that came are kept")
        same(c.problem, "Inkling ran out of memory on this Mac. Start it again in Settings → Models, then send again.", "out of memory, plainly")

        // a new chat ends a reply being written and keeps none of it
        server.on { call in
            call.head()
            call.piece("Never kept")
            var byte: UInt8 = 0
            _ = recv(call.fd, &byte, 1, 0)
            call.drop()
        }
        check(c.send("Start"), "it goes")
        wait("words show") { c.streaming == "Never kept" }
        c.newChat()
        check(c.lines.isEmpty && !c.inTurn && c.streaming == nil && c.problem == nil, "a new chat is empty and quiet")
        settle()
        check(c.lines.isEmpty, "and stays so")

        let calls = server.calls.count
        // a picture is not Inkling's to read: the message stays with its writer, and one sentence says why
        check(!c.send("What is in this?", images: ["/tmp/a-picture.png"]), "a message with a picture does not go")
        check(c.lines.isEmpty && !c.inTurn, "nothing of it is in the chat")
        same(c.notice, MacLocalChatCopy.wordsOnly, "it says why")

        // a mission's plan and its app are ChatGPT's to write: with Inkling neither is started, and one sentence says why
        let mission = QueuedMessage(text: "Build File Safety (mission #42).", missionContext: "Reference only")
        check(!c.send(mission), "a mission is not sent to Inkling")
        check(c.lines.isEmpty && !c.inTurn, "nothing of it is in the chat")
        same(c.notice, MacLocalChatCopy.needsChatGPT, "it says why")
        check(!c.build(title: "Sample Chopper", brief: "Slice audio", previewOnly: true, missionRequest: "Build Sample Chopper."),
              "a mission's app is not written while Inkling answers")
        check(c.lines.isEmpty && c.builds.isEmpty, "no request and no card are left in the chat")
        same(c.notice, MacLocalChatCopy.needsChatGPT, "and the same sentence says why")
        same(server.calls.count, calls, "Inkling was asked for neither")
        same(asked(), [], "nor was ChatGPT")

        // the choice changed (ChatGPT connected, for an owner who chose both): the next message is ChatGPT's again
        local = false
        check(!c.answersLocally, "the host is asked each time")
        same(c.status, .off, "still not started by any of this")
    }

    /// Words added to a reply that had just ended are a message of their own, on the model shown.
    private static func turnHandoff() {
        let chat = started("turn-handoff")
        check(chat.send("HANDOFF"), "the first message starts")
        check(chat.activityStarted != nil, "thinking starts before the first server event")
        wait("message completion before turn end") { chat.lines.last?.text == "First reply" }
        check(chat.thinking == nil && chat.streaming == nil, "no second thinking row after the final delta")
        wait("work continues") { chat.thinking != nil }
        wait("turn ends") { !chat.inTurn }
        check(chat.activityStarted == nil && chat.streaming == nil, "all live feedback clears on completion")
        same(chat.lines.map(\.text), ["HANDOFF", "First reply"], "the visible answer settles exactly once")
        chat.newChat()
        clear()
    }

    private static func imageAndPlan() {
        let c = started("image-plan")
        check(c.send("PHOTO", images: ["/tmp/explicit photo.png"]), "accepts an image")
        let line = c.lines.last(where: { $0.user })?.id ?? ""
        same(c.retryImages(for: line), ["/tmp/explicit photo.png"], "retry retains selected images")
        check(c.retryImages(for: "unrelated").isEmpty, "another turn cannot inherit attachments")
        wait("structured plan") { c.activePlan.count == 3 }
        same(c.activePlan.map(\.status), [.completed, .inProgress, .pending], "step statuses stay ordered")
        check(c.thinking != nil, "feedback before first reply")
        c.newChat()
        check(c.activePlan.isEmpty, "clears the active plan on reset")
        check(c.retryImages(for: line).isEmpty, "New chat clears image selections")
    }

    private static func missionPlan() {
        clear()
        let c = chat("mission-plan")
        let request = "Build File Safety (mission #42)."
        let message = QueuedMessage(text: request, missionContext: "Reference only — file checks for issue 42")
        check(c.send(message), "a selected mission starts before the model is ready")
        same(c.activity, "Planning", "immediate planning feedback")
        wait("mission plan steps") { c.activePlan.count == 3 }
        check(c.lines.first?.text == request, "the issue context is not displayed in chat")
        wait("mission plan completion") { !c.inTurn }
        same(asked().count, 1, "the mission is submitted exactly once")
        check(asked().first?.contains("file checks for issue 42") == true, "the model receives the goal")
        same(c.lines.last?.plan, ["Review the issue", "Make the change", "Test in Preview"], "live steps survive the turn")
        check(c.lines.last?.proposal == nil, "system missions never request another Build click")
        same(c.lines.last?.text, "I’ll check file access first.", "no control lines in the answer")
        c.newChat()
        clear()
    }

    private static func voiceBuilds() {
        for local in [false, true] {
            let p = Places()
            p.workspace = home.appendingPathComponent("testVoiceWorkspace")
            p.alsoHandset = true
            let c = placed("voice-build-\(local)", p)
            if local { c.local = MacChat.LocalRoute(answers: { true }, port: { 1 }) }
            var results = [String]()
            let bridge = MacVoiceBuild(chat: c, progress: { _, _ in }, finish: { _, status, _ in results.append(status) })
            let request = local ? "Build a tic-tac-toe app" : "Build a sample chopper app"
            c.appendHeard(user: true, text: request, from: nil)
            bridge.start(7, request: request)
            bridge.start(7, request: request)
            same(c.builds.count, 1, "one card per spoken request")
            same(c.lines.count, 1, "speech is recorded only once")
            check(c.builds[0].previewOnly && c.builds[0].local == local, "current model, Preview only")
            bridge.cancel(8)
            if local {
                wait("local voice writer") { p.local.count == 1 }
                let file = home.appendingPathComponent("voice-program")
                try! Data("program".utf8).write(to: file)
                p.local[0].events.installed("tictactoe", "Tic Tac Toe", file.path)
                wait("voice install") { !p.preview.asked.isEmpty }
                p.preview.answer(true)
                wait("voice completed") { results == ["done"] }
                check(p.handset.asked.isEmpty, "no physical install")
            } else {
                wait("ChatGPT voice writer") { c.builds.first?.code.contains("import violet") == true }
                bridge.cancel(7)
                wait("cancelled") { results == ["cancelled"] }
            }
            clear()
        }
    }

    private static func missionWriter() {
        clear()
        let c = started("mission-writer")
        let request = "Build Sample Chopper in Preview (mission #195)."
        func launch() -> Bool {
            c.build(title: "Sample Chopper", brief: "Slice audio", previewOnly: true, missionRequest: request)
        }
        check(launch(), "the selected mission starts at once")
        check(!launch(), "a second click cannot start a duplicate")
        same(c.lines.map(\.text), [request], "a single message goes into the conversation")
        same(c.builds.count, 1, "a card is available before the writer starts")
        check(c.builds[0].previewOnly, "the mission stays in Preview")
        wait("writer stream") { c.builds.first?.code.contains("import violet") == true }
        check(c.builds[0].position == 2, "writing has its own stage")
        check(asked().count == 1 && asked()[0].contains("Write this app: Sample Chopper. Slice audio"), "only the writer receives a request")
        c.stopBuild(c.builds[0].id)
        let previous = c.builds[0].id
        check(c.build(title: "Sample Chopper", brief: "Slice audio", previewOnly: true, replacing: previous),
              "a stopped job retries directly")
        check(!c.unifiedItems.contains { $0.id == previous }, "a superseded card cannot offer retry again")
        let stands = c.unifiedItems.compactMap { item -> [String]? in
            if case .build(let card) = item.kind { return card.earlier }
            return nil
        }
        check(stands == [[previous]], "the try that took its place carries it: it still counts, and is dismissed with it")
        same(c.lines.map(\.text), [request], "retry leaves the request in place")
        same(c.builds.count, 2, "retry made another build")
        c.stopBuild(c.builds[1].id)
        c.newChat()
        check(c.lines.isEmpty, "New chat clears the current thread")
        clear()
    }

    /// Try again on an app that failed in an earlier run (Your apps, "Needs you"), from another chat: it is built
    /// again in the chat it was asked for in, it takes the failed entry's place (one Calculator, not two, even under
    /// a new slug), and pressing Try again again while it runs starts nothing and says nothing went wrong.
    private static func retryOneApp() {
        clear()
        let folder = home.appendingPathComponent("retry-one")
        let store = ChatStore(folder: folder)
        let a = store.newChat()
        let old = UUID().uuidString
        store.setCards([ChatFile.Card(id: old, title: "Calculator", name: "calculator", stage: "failed",
                                      words: "Couldn't build it.", at: Date().addingTimeInterval(-60), brief: "A calculator")], chat: a)
        let b = store.newChat()
        let c = MacChat(codexHome: home, workspace: folder.appendingPathComponent("mac-chat"), store: store)
        c.start()
        wait("ChatGPT is ready") { c.status == .ready }
        clear()
        same(c.chatID, b, "the owner is in another chat")
        func calculators(_ chat: MacChat) -> [ConversationItem] {
            chat.unifiedItems.filter { if case .build(let card) = $0.kind { return card.title == "Calculator" } else { return false } }
        }
        check(c.retryKept(old), "Try again on the kept card starts it")
        same(c.chatID, a, "it runs in the chat the app was asked for in")
        same(c.builds.last?.chat, a, "and its card is drawn there")
        same(c.builds.last?.name, "calculator-a", "the retry is named again: never the phone's own Calculator's name")
        same(calculators(c).map(\.id), [c.builds.last!.id], "the new try takes the failed entry's place")
        if case .build(let card) = calculators(c).first?.kind { same(card.earlier, [old], "and carries it") }
        check(c.retryKept(old), "Try again while it runs is not a failure")
        same(c.builds.count, 1, "and starts nothing more")
        if let live = c.builds.last?.id { c.stopBuild(live) }
        settle()
        // after a restart the kept cards still say which took whose place
        let again = MacChat(codexHome: home, workspace: folder.appendingPathComponent("mac-chat2"), store: store)
        same(calculators(again).count, 1, "one Calculator after a restart too")
        c.newChat()
        clear()
    }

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

    /// Files added to a message reach ChatGPT as copies in the chat's own folder. A message taken out of line
    /// takes its copies with it, but for those another message names; an unpaired device's chat keeps none. Inkling,
    /// which reads words only, is sent no copies (and the composer says nothing of reading them).
    private static func addedFiles() {
        account("none")
        clear()
        let fm = FileManager.default
        let source = home.appendingPathComponent("owner/report.txt")
        try! fm.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! Data("report".utf8).write(to: source)
        let c = chat("added")
        guard let attach = c.attachFiles else { return check(false, "ChatGPT is sent copies of the files added") }
        let first = try! attach([source]).get(), second = try! attach([source]).get()
        func message(_ words: String, _ copies: [URL]) -> String {
            words + "\n\nFiles added to this chat:\n" + copies.map { "- " + $0.path }.joined(separator: "\n")
        }
        c.queue(message("one", first))
        c.queue(message("two", second))
        c.queue(message("one again", first))
        wait("it needs a sign-in") { c.status == .signIn && !c.inTurn }
        c.pause()
        same(c.queued.map(\.text).map { $0.prefix(3) }, ["one", "two", "one"], "they wait")
        c.remove(c.queued[1].id)
        check(!fm.fileExists(atPath: second[0].path), "a message taken out of line takes its copy with it")
        c.remove(c.queued[0].id)
        check(fm.fileExists(atPath: first[0].path), "but not a copy another message names")
        c.remove(c.queued[0].id)
        check(!fm.fileExists(atPath: first[0].path), "which goes with the last message that names it")
        check(fm.fileExists(atPath: source.path), "the owner's file stays where it was")
        c.local = MacChat.LocalRoute(answers: { true }, port: { 1 })
        check(c.attachFiles == nil, "Inkling is sent no copies")
        c.local = nil
        c.newChat()
        let device = home.appendingPathComponent("phones/p9")
        let d = MacChat.forDevice(codexHome: home, deviceSupport: device, appSupport: home)
        let kept = try! d.attachFiles!([source]).get()
        let saved = device.appendingPathComponent("typed-chat/current-chat.json")
        try! Data("[]".utf8).write(to: saved)
        MacChat.forgetDevice(deviceSupport: device)
        check(!fm.fileExists(atPath: kept[0].path) && fm.fileExists(atPath: saved.path), "an unpaired device's chat keeps no copies")
    }

    /// Words ChatGPT never got stay in line until the sign-in, and never stand in the chat as if sent.
    private static func unsentWords() {
        account("none")
        clear()
        let c = chat("unsent")
        c.queue("keep me")
        c.queue("and me")
        wait("it needs a sign-in") { c.status == .signIn && !c.inTurn }
        c.pause()
        check(c.lines.isEmpty, "nothing stands in the chat as if it had been sent")
        same(c.queued.map(\.text), ["keep me", "and me"], "they wait in line, in order")
        c.newChat()
        check(c.queued.isEmpty, "a new chat begins with nothing in line")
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

    /// The window's chat, kept in a store as AgentModel keeps it: New chat, and an earlier chat taken up again.
    private final class Window {
        let chat: MacChat
        var first: String?
        init(_ chat: MacChat) { self.chat = chat; first = chat.chatID }
        func newChat() { if first == nil { first = chat.chatID }; choices.newChat(); chat.newChat() }
        /// what the sidebar does with an old chat
        func reopen() { if let first { chat.open(first) } }
    }

    /// Words said as one person never go to another's ChatGPT, however the chat is put away, taken up and rebuilt.
    private static func anotherAccount() {
        let folder = home.appendingPathComponent("store")
        func kept() -> MacChat {
            MacChat(codexHome: home, workspace: home.appendingPathComponent("boundary"), store: ChatStore(folder: folder))
        }
        var c = kept()
        c.start()
        wait("ready") { c.status == .ready }
        clear()
        var phone = Window(c)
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
        say("bob two", to: c)
        // the app starts again
        c = kept()
        phone = Window(c)
        c.start()
        wait("ready") { c.status == .ready }
        say("bob three", to: c)
        check(asked()[2].contains("Me: bob one"), "this account's own words go on")
        // put away and taken up once more, here and in an app that starts with it
        phone.newChat()
        phone.reopen()
        wait("ready") { c.status == .ready }
        say("bob four", to: c)
        c = kept()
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
        check(c.lines.map(\.saved).filter { choices.mayShare($0.said) }.allSatisfy { !$0.text.contains("ada secret") }, "nor to a voice worker")
        c.newChat()
        account("ada")
    }

    /// Voice chat on the Mac: words that cannot go come back, and no one is kept waiting for an answer.
    private static func spoken() {
        let voice = VoiceChat()
        voice.show(.ready)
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
        liveVoice()
    }

    /// The live voice belongs to the window, not the page: a first line on New chat makes the chat and a new page,
    /// and the talk goes on. It reports its level and words, and ends (with no fault) when it says so.
    private final class FakeLive: LiveVoice {
        var onPhase: (VoiceChat.Phase) -> Void = { _ in }
        var onHeard: (String) -> Void = { _ in }
        var onSpoken: () -> Void = {}
        var onFailed: (String) -> Void = { _ in }
        var onLevel: (Double) -> Void = { _ in }
        var onEnded: () -> Void = {}
        var ended = false
        func start() -> Bool { true }
        func end() { ended = true }
        func setMuted(_ on: Bool) {}
        func interrupt() {}
    }

    private static func liveVoice() {
        let live = FakeLive()
        let before = VoiceChat.makeLive
        VoiceChat.makeLive = { live }
        defer { VoiceChat.makeLive = before }
        check(VoiceChat.shared === VoiceChat.shared, "one voice chat for the window")
        let voice = VoiceChat.shared
        let original = voice.availability
        defer { voice.show(original) }
        for state in VoiceChat.Availability.allCases where state != .ready {
            voice.show(state)
            voice.start()
            check(!voice.on, "voice does not start in \(state)")
        }
        // Drive the installation stages through retries and per-file transitions.
        typealias Availability = VoiceChat.Availability
        func install(_ previous: Availability, _ phases: [ModelInstallPhase],
                     active: Bool = true, queued: Bool = false) -> Availability? {
            Availability.installation(previous: previous, active: active, queued: queued, phases: phases)
        }
        for previous in Availability.allCases {
            voice.show(previous)
            same(Availability.speechRuntime(starting: false, loaded: false), .off,
                 "stopped speech clears previous " + String(describing: previous))
            same(Availability.speechRuntime(starting: true, loaded: false), .warming,
                 "actual speech startup stays warming")
        }
        same(Availability.speechRuntime(starting: false, loaded: true), nil,
             "loaded speech proceeds to voice server readiness")
        same(install(.off, [], active: false, queued: true), .queued, "queued voice waits for the current installer")
        same(install(.queued, [.preparing]), .preparing, "first preparation names setup")
        same(install(.preparing, [.installing]), .preparing, "environment setup stays preparation before model download")
        same(install(.preparing, [.downloading, .queued]), .downloading, "the first model switches to downloading")
        same(install(.downloading, [.verifying, .queued]), .downloading, "verification of one model keeps the download stage")
        same(install(.downloading, [.preparing, .queued]), .downloading, "preparing another model does not jump back")
        same(install(.downloading, [.verifying, .downloading]), .downloading, "the next file still downloads")
        same(install(.downloading, [.verifying, .verifying]), .installing, "only final stack verification moves to installing")
        same(install(.installing, [.readyToStart], active: false), nil, "verified installation yields to runtime warmup")
        same(install(.warming, [.readyToUse], active: false), nil, "installation does not overwrite runtime readiness")
        same(install(.downloading, [.cancelled], active: false), .paused, "cancelled download explains the pause")
        same(install(.paused, [.preparing]), .preparing, "resuming a paused download clears pause")
        same(install(.paused, [.downloading]), .downloading, "a resumed transfer shows download")
        same(install(.downloading, [.failed("network unavailable")], active: false), .unavailable, "failed download is actionable")
        same(install(.unavailable, [.preparing]), .preparing, "retry clears the previous failure")
        same(install(.ready, [.idle], active: false), nil, "removed or absent models leave no install progress")
        voice.show(.ready)
        voice.start()
        check(voice.joining && !voice.on, "a press connects before listening")
        voice.start()
        check(voice.joining && !voice.on, "a second start cannot launch another session")
        voice.end()
        live.onPhase(.listening)
        check(!voice.on && !voice.joining, "late microphone startup cannot resume a cancelled call")
        voice.start()
        live.onFailed("No input")
        check(!voice.joining && !voice.on && voice.problem == "No input", "failed microphone clears progress")
        voice.start()
        live.onPhase(.listening)
        check(voice.on && !voice.joining, "the live ring follows microphone readiness")
        live.onLevel(0.5)
        live.onHeard("hello there")
        same(voice.level, 0.5, "the ring shows the live microphone")
        same(voice.said, "hello there", "and the words it hears")
        live.onEnded()
        check(!voice.on && live.ended, "another chat or sleep ends it")
        check(voice.problem == nil, "with no fault shown")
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
        c.handOff({ _, _, folder, _, done in handed.append(folder.lastPathComponent); done(true, "") })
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
            case "config/read": reply(["config": FakeLockedCodex.config()])
            case "thread/start":
                // the folders the thread's lock names, one thread a line ("path=read path=deny ...")
                let profiles = FakeLockedCodex.config()["permissions"] as? [String: Any] ?? [:]
                let rules = ((profiles[p["permissions"] as? String ?? ""] as? [String: Any])?["filesystem"] as? [String: String]) ?? [:]
                let threads = home.appendingPathComponent("threads.log")
                let old = (try? String(contentsOf: threads, encoding: .utf8)) ?? ""
                try? Data((old + rules.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: " ") + "\n").utf8).write(to: threads)
                reply(FakeLockedCodex.started(p).merging(["thread": ["id": "t"]]) { $1 })
            case "turn/start":
                n += 1
                record("\(p["model"] ?? "") \(whole)")
                reply(["turn": ["id": "u\(n)"]])
                note("turn/started", ["turn": ["id": "u\(n)"]])
                if text.hasPrefix("Write this app: Sample Chopper.") {
                    note("item/agentMessage/delta", ["itemId": "writer", "delta": "import violet"])
                    continue
                }
                if text == "HANDOFF" {
                    note("item/agentMessage/delta", ["itemId": "i\(getpid())-\(n)", "delta": "First reply"])
                    item("First reply")
                    usleep(700_000)
                    end("completed")
                    continue
                }
                if text.hasPrefix("Build File Safety (mission #42)") {
                    note("turn/plan/updated", ["turnId": "u\(n)", "plan": [
                        ["step": "Review the issue", "status": "inProgress"],
                        ["step": "Make the change", "status": "pending"],
                        ["step": "Test in Preview", "status": "pending"]
                    ]])
                    usleep(250_000)
                    item("I’ll check file access first.\nBUILD: File Safety | irrelevant app")
                    end("completed")
                    continue
                }
                if text == "PHOTO" {
                    let images = (p["input"] as? [[String: Any]])?.filter { $0["type"] as? String == "localImage" }
                    guard images?.count == 1, images?.first?["path"] as? String == "/tmp/explicit photo.png" else { exit(2) }
                    note("turn/plan/updated", ["turnId": "u\(n)", "plan": [
                        ["step": "Review the request", "status": "completed"],
                        ["step": "Write the app", "status": "inProgress"],
                        ["step": "Test the app", "status": "pending"]
                    ]])
                    continue
                }
                if text.hasPrefix("DIE") { exit(1) }
                if text.hasPrefix("AUTH") { end("failed", "unauthorized"); continue }
                // a writer that runs one long command, then says nothing more
                if text.hasPrefix("Write this app: Quiet") {
                    note("item/started", ["item": ["type": "commandExecution", "id": "c\(n)", "command": "sleep"]])
                    usleep(1_800_000)
                    note("item/completed", ["item": ["type": "commandExecution", "id": "c\(n)"]])
                    continue
                }
                // the writer of an app (MacChat.build): a small source that passes for one, the whole file as one
                // message (or an answer that is no app)
                if text.hasPrefix("Write this app:") {
                    item(text.contains("Bad") ? "I would rather not." : "# a test app\nimport violet\n# app \(n)\nviolet.run()\n")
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
