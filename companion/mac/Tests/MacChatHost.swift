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
        turnHandoff()
        missionWriter()
        missionPlan()
        imageAndPlan()
        buildWaits()
        handOffOnce()
        handOffFails()
        cardSurvivesSwap()
        triedAgainInTheDevicesChat()
        deviceNotReadyWaits()
        handOverFollowsTheDecision()
        anotherDevicesBuildStays()
        madeForPreviewAlone()
        checkedInTheDevicesChat()
        onlyTheNewerIsInstalled()
        listedBeforePreviewConnects()
        waitingIsKept()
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

    // MARK: an app written with no device to put it on, and its hand-over (BuildHandOff)

    /// Writes and checks an app in this chat (the fake ChatGPT answers with a source, the check passes) and
    /// returns the build's id once it has ended.
    private static func built(_ title: String, in c: MacChat, for phoneKey: String? = nil, previewOnly: Bool = false,
                              install: MacChat.Installer? = nil, ready: (() -> Bool)? = nil, replacing: String? = nil,
                              until: (() -> Bool)? = nil, line: UInt = #line) -> String {
        let program = home.appendingPathComponent("built-\(UUID().uuidString)")
        try! Data("program".utf8).write(to: program)
        MacAppBuild.next = MacAppBuild.Built(ok: true, path: program.path, error: "")
        let before = Set(c.builds.map(\.id))
        c.build(title: title, brief: "A small app for the test.", phoneKey: phoneKey, install: install, ready: ready,
                previewOnly: previewOnly, replacing: replacing)
        guard let id = c.builds.map(\.id).first(where: { !before.contains($0) }) else {
            check(false, "the build begins", line: line)
            return ""
        }
        wait("it is written and checked", line: line) {
            // (`until`: one that is installed at once still runs when its device is asked)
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
        let c = chat("once"), installs = Installs(), key = String(repeating: "ab", count: 32)
        let id = built("Tally Two", in: c)
        c.handOff(installs.installer, phoneKey: key)
        c.handOff(installs.installer, phoneKey: key)
        same(installs.asked, ["tallytwo"], "asked twice before the answer, it is installed once")
        same(build(id, in: c).status, .running, "it is on its way")
        check(card(id, in: c.unifiedItems)?.waitsToInstall == false, "and waits no more")
        installs.answer(true)
        wait("it is installed") { build(id, in: c).installed }
        same(build(id, in: c).status, .done, "it ends done")
        same(build(id, in: c).phoneKey, key, "on the device it was handed to")
        let shown = card(id, in: c.unifiedItems)
        check(shown?.installed == true && shown?.deviceID == key && shown?.waitsToInstall == false, "and its card says where")
        c.handOff(installs.installer, phoneKey: key)
        settle()
        same(installs.asked.count, 1, "it is not installed a second time")
    }

    /// An install that fails ends the build with why, and nothing sends it again by itself.
    private static func handOffFails() {
        let c = chat("fails"), installs = Installs(), key = String(repeating: "cd", count: 32)
        let id = built("Dice", in: c)
        c.handOff(installs.installer, phoneKey: key)
        installs.answer(false, "why")
        wait("it failed") { build(id, in: c).status == .failed }
        same(build(id, in: c).detail, "why", "with the reason")
        check(card(id, in: c.unifiedItems)?.waitsToInstall == false, "it does not say it waits")
        c.handOff(installs.installer, phoneKey: key)
        settle()
        same(installs.asked.count, 1, "and it is not tried again unasked")
    }

    /// The window changes from "no device" to the device's own when Preview registers: the card stays, once.
    private static func cardSurvivesSwap() {
        let shared = started("shared"), device = started("device"), installs = Installs()
        let key = String(repeating: "ef", count: 32)
        say("build me something", to: shared)
        say("said to the device", to: device)
        let id = built("Counter", in: shared)
        func deviceWindow() -> [ConversationItem] {
            BuildHandOff.deviceWindowItems(own: device.unifiedItems, shared: shared.unifiedItems)
        }
        func messages(_ items: [ConversationItem]) -> [String] {
            items.compactMap { if case .message(_, let text, _, _) = $0.kind { return text } else { return nil } }
        }
        check(card(id, in: shared.unifiedItems)?.waitsToInstall == true, "the window with no device shows it waiting")
        same(deviceWindow().filter { $0.id == id }.count, 1, "the device's window shows the same card, once")
        check(card(id, in: deviceWindow())?.waitsToInstall == true, "still waiting")
        check(!messages(deviceWindow()).contains("build me something"), "the other chat's words are not said twice")
        check(messages(deviceWindow()).contains("said to the device"), "the device's own are there")
        shared.handOff(installs.installer, phoneKey: key)
        same(card(id, in: deviceWindow())?.status, .running, "it shows the install")
        installs.answer(true)
        wait("it is installed") { build(id, in: shared).installed }
        same(deviceWindow().filter { $0.id == id }.count, 1, "the same card, once")
        let shown = card(id, in: deviceWindow())
        check(shown?.installed == true && shown?.deviceID == key, "now installed, on that device")
        same(device.builds.count, 0, "the build was not copied to the device's chat")
        let twice = BuildHandOff.deviceWindowItems(own: shared.unifiedItems, shared: shared.unifiedItems)
        same(twice.filter { $0.id == id }.count, 1, "a card that is in both lists is shown once")
        shared.newChat()
        device.newChat()
    }

    /// Try again, pressed in the device's window on a build that stopped in the chat with no device: the new try is
    /// the device's, and the old card leaves the window (it counts as a try of the new one).
    private static func triedAgainInTheDevicesChat() {
        let shared = chat("again-shared"), device = chat("again-device"), installs = Installs()
        let key = String(repeating: "7e", count: 32)
        func deviceWindow() -> [ConversationItem] {
            BuildHandOff.deviceWindowItems(own: device.unifiedItems, shared: shared.unifiedItems)
        }
        func cards() -> [String] {
            deviceWindow().compactMap { if case .build = $0.kind { return $0.id } else { return nil } }
        }
        check(shared.build(title: "Stopwatch", brief: "A small app for the test."), "it begins with no device")
        let old = shared.builds.last!.id
        shared.stopBuild(old)
        same(build(old, in: shared).status, .stopped, "and is stopped")
        same(cards(), [old], "the device's window shows its card")
        // a waiting app is not a try that failed: it keeps its card
        let waits = built("Sundial", in: shared)
        shared.triedElsewhere(waits)
        check(card(waits, in: shared.unifiedItems)?.waitsToInstall == true, "an app that waits is not taken away")
        let new = built("Stopwatch", in: device, for: key, install: installs.installer, replacing: old) { installs.asked == ["stopwatch"] }
        shared.triedElsewhere(old)
        same(cards().sorted(), [new, waits].sorted(), "the old card is gone: the new try stands in its place")
        check(card(old, in: shared.unifiedItems) == nil, "also in the chat it was begun in")
        same(card(new, in: deviceWindow())?.earlier, [old], "it still counts as a try of the new one")
        installs.answer(true)
        wait("the new try is installed") { build(new, in: device).installed }
        same(cards().sorted(), [new, waits].sorted(), "and nothing comes back")
        shared.handOff(installs.installer, phoneKey: key)
        same(installs.asked, ["stopwatch", "sundial"], "the app that waited is still handed over")
        installs.answer(true)
        settle()
    }

    /// A build begun in a device's window while that device is not ready (Preview off, or failed to start) does
    /// not fail when it is checked: it waits like one made with no device, and the hand-off installs it.
    private static func deviceNotReadyWaits() {
        let c = chat("not-ready"), installs = Installs()
        let key = String(repeating: "9f", count: 32)
        var told = 0, ready = false
        c.onBuildWaiting = { told += 1 }
        let id = built("Metronome", in: c, for: key, install: installs.installer, ready: { ready })
        same(installs.asked, [], "the device is not asked while it is not ready")
        same(build(id, in: c).status, .done, "it is checked, not failed")
        check(card(id, in: c.unifiedItems)?.waitsToInstall == true, "and its card says that it waits")
        same(told, 1, "whoever hands it over is told once")
        MacChat.handOver(.wait(.previewOff), shared: c) { _ in (c, installs.installer) }
        same(installs.asked, [], "Preview is off: nothing is installed")
        ready = true
        MacChat.handOver(.ready(key), shared: c, isPreview: true) { _ in (c, installs.installer) }
        same(installs.asked, ["metronome"], "ready: the hand-off installs it")
        installs.answer(true)
        wait("it is installed") { build(id, in: c).installed }
        // a device that is ready when the app is checked gets it at once, as before
        let direct = built("Tuner", in: c, for: key, install: installs.installer, ready: { true }) { installs.asked.count == 2 }
        same(installs.asked, ["metronome", "tuner"], "a ready device is asked directly")
        installs.answer(true)
        wait("it is installed") { build(direct, in: c).installed }
        same(told, 1, "and nothing waited for it")
    }

    /// What HostModel does with a decision: ready installs what waits in the chat with no device and in the
    /// device's own chat, once, on that device; any wait installs nothing.
    private static func handOverFollowsTheDecision() {
        let shared = chat("over-shared"), device = chat("over-device"), installs = Installs()
        let key = String(repeating: "0a", count: 32)
        let first = built("Lamp", in: shared), second = built("Kettle", in: device)
        var lookedUp: [String] = []
        func found(_ k: String) -> (chat: MacChat, install: MacChat.Installer)? { lookedUp.append(k); return (device, installs.installer) }
        for wait in [BuildHandOff.Wait.starting, .connecting, .previewOff, .keysUnreadable(nil), .linkNotSaved("")] {
            MacChat.handOver(.wait(wait), shared: shared, device: found)
        }
        same(installs.asked, [], "a decision to wait installs nothing")
        same(lookedUp, [], "and asks for no device")
        MacChat.handOver(.ready(key), shared: shared) { _ in nil }
        same(installs.asked, [], "nor does a device this Mac does not hold")
        check(card(first, in: shared.unifiedItems)?.waitsToInstall == true, "it still waits")
        MacChat.handOver(.ready(key), shared: shared, device: found)
        same(lookedUp, [key], "ready: the device the decision named")
        same(installs.asked.sorted(), ["kettle", "lamp"], "what waited in both chats is installed")
        MacChat.handOver(.ready(key), shared: shared, device: found)
        same(installs.asked.count, 2, "once each, however often it is decided")
        installs.answer(true)
        wait("both are installed") { build(first, in: shared).installed && build(second, in: device).installed }
        same(build(first, in: shared).phoneKey, key, "on that device")
        same(build(second, in: device).phoneKey, key, "both")
        // the window with no device and the device's can be one chat: its apps are still installed once
        let one = chat("over-one")
        _ = built("Abacus", in: one)
        MacChat.handOver(.ready(key), shared: one) { _ in (one, installs.installer) }
        same(installs.asked.filter { $0 == "abacus" }.count, 1, "one chat given twice installs once")
        installs.answer(true)
        settle()
    }

    /// A mission's app started in a device's own chat (the window shows Preview, which is registered as a phone:
    /// AgentModel.typedChat) is written and checked like one started with no device. The check here answers as the
    /// real one does for a folder (MacAppBuild.run asks CapabilityPathValidator.validateWorkspacePath with no phone
    /// named: only the app's `mac-builds` passes, and nothing under `phones/`); CapabilityRuntimeHost holds the
    /// real validator to the same folder rule. And a check that cannot run says a plain sentence, at once.
    private static func checkedInTheDevicesChat() {
        let fm = FileManager.default
        let key = String(repeating: "df", count: 32)
        let support = AppDelegate.shared.support
        let device = support.appendingPathComponent("phones/\(key)")
        try! fm.createDirectory(at: device, withIntermediateDirectories: true)
        let refusal = "Access to paired phone directories is forbidden for workspacePath."
        var checked: [URL] = []
        MacAppBuild.result = { name, folder in
            checked.append(folder)
            let path = folder.standardizedFileURL.path
            guard path.hasPrefix(AgentIsolation.macBuildsDirectory(support: support).standardizedFileURL.path + "/"),
                  !path.hasPrefix(support.appendingPathComponent("phones").standardizedFileURL.path + "/") else {
                return MacAppBuild.Built(ok: false, error: refusal, couldNotRun: true)
            }
            let built = folder.appendingPathComponent("target/python/\(name)")
            try? fm.createDirectory(at: built.deletingLastPathComponent(), withIntermediateDirectories: true)
            fm.createFile(atPath: built.path, contents: Data("built".utf8))
            return MacAppBuild.Built(ok: true, path: built.path)
        }
        defer { MacAppBuild.result = { _, _ in MacAppBuild.next } }
        func ended(_ c: MacChat, line: UInt = #line) -> MacChat.MacBuild {
            wait("the build ends", line: line) { c.builds.last.map { $0.status != .running && $0.status != .queued } == true }
            return c.builds.last!
        }

        // the device's chat, made as AgentModel makes it, with Preview there to take the app (not ready yet)
        let c = MacChat.forDevice(codexHome: home, deviceSupport: device, appSupport: support), installs = Installs()
        c.start()
        wait("ChatGPT is ready") { c.status == .ready }
        clear()
        check(c.build(title: "Pixel Studio", brief: "Draw with pixels.", phoneKey: key, install: installs.installer,
                      ready: { false }, previewOnly: true, missionRequest: "Build Pixel Studio in Preview (mission #188)."),
              "the mission starts in the device's chat")
        let done = ended(c)
        same(checked.map { $0.deletingLastPathComponent().path },
             [AgentIsolation.macBuildsDirectory(support: support).path], "it is checked in the app's mac-builds, not in the phone's folder")
        same(done.status, .done, "it passes its check")
        check(card(done.id, in: c.unifiedItems)?.waitsToInstall == true, "and waits for Preview")
        same(asked().filter { $0.contains("The build failed with this") }.count, 0, "the writer is not asked to fix anything")
        MacChat.handOver(.ready(key), shared: c, isPreview: true) { _ in (c, installs.installer) }
        same(installs.asked, ["pixelstudio"], "Preview gets it")
        installs.answer(true)
        wait("it is installed in Preview") { c.builds.last?.installed == true }

        // a check that cannot run (here: a folder it refuses) is not the app's fault: the writer is not sent the
        // refusal to fix, and the owner reads a plain sentence, never the refusal's own words
        clear()
        checked = []
        let wrong = MacChat(codexHome: home, workspace: device.appendingPathComponent("typed-chat"))
        wrong.start()
        wait("ChatGPT is ready") { wrong.status == .ready }
        clear()
        check(wrong.build(title: "Pixel Studio", brief: "Draw with pixels.", previewOnly: true), "it starts")
        let failed = ended(wrong)
        same(checked.count, 1, "it is checked once")
        same(failed.status, .failed, "it could not be checked")
        same(failed.detail, MacChat.checkCouldNotRun, "it says so plainly")
        same(failed.detail, "Violet couldn’t check this app on your Mac. Try again.", "in these words")
        check(!(card(failed.id, in: wrong.unifiedItems)?.detail.contains("workspacePath") ?? true), "the refusal's words are not shown")
        same(asked().filter { $0.contains("The build failed with this") }.count, 0, "and the writer is not asked to fix it")
        same(failed.fixes, 0, "no fix was tried")
    }

    /// An app made for Preview alone (a mission's) is handed to Preview, never to a phone, and stays so when the
    /// app is opened again.
    private static func madeForPreviewAlone() {
        let c = chat("preview-only"), installs = Installs()
        let key = String(repeating: "3d", count: 32)
        let id = built("Compass", in: c, previewOnly: true)
        check(card(id, in: c.unifiedItems)?.waitsToInstall == true, "it waits")
        MacChat.handOver(.ready(key), shared: c) { _ in (c, installs.installer) }
        same(installs.asked, [], "a phone that is ready does not get it")
        let again = chat("preview-only")
        same(again.builds.map(\.id), [id], "opened again it still waits")
        MacChat.handOver(.ready(key), shared: again) { _ in (again, installs.installer) }
        same(installs.asked, [], "and is still not a phone's")
        MacChat.handOver(.ready(key), shared: again, isPreview: true) { _ in (again, installs.installer) }
        same(installs.asked, ["compass"], "Preview gets it")
        installs.answer(true)
        wait("it is installed in Preview") { build(id, in: again).installed }
        check(card(id, in: again.unifiedItems)?.previewOnly == true, "its card knows it is for Preview alone")
        // while a phone is the device shown, such an app is answered by Preview's state, never by the phone's
        var phone = BuildHandOff.Facts()
        phone.target = key
        phone.targetIsEmulator = false
        phone.online = true
        phone.preview = .none
        same(BuildHandOff.decide(phone), .ready(key), "the phone is ready for its own apps")
        same(BuildHandOff.decidePreviewOnly(phone), .wait(.noPreview), "an app for Preview alone waits for Preview")
        same(BuildHandOff.label(BuildHandOff.remedy(.wait(.noPreview), panelOpen: true)), nil, "with no key that would do nothing")
        phone.preview = .off
        same(BuildHandOff.decidePreviewOnly(phone), .wait(.previewOff), "Preview is off: that is why")
        same(BuildHandOff.label(BuildHandOff.remedy(BuildHandOff.decidePreviewOnly(phone), panelOpen: true)), "Start Preview", "and the key starts it")
        phone.online = false
        same(BuildHandOff.decidePreviewOnly(phone), .wait(.previewOff), "never \"waiting for your phone\"")
        var preview = phone
        preview.targetIsEmulator = true
        preview.online = true
        same(BuildHandOff.decidePreviewOnly(preview), .ready(key), "with Preview shown it is the same decision")
        // the words a row, a status line and a plan's last step use come from the same decision
        same(BuildHandOff.waiting(.wait(.starting)), "Waiting for Preview", "it waits for Preview")
        same(BuildHandOff.waiting(.wait(.phoneAway), onPhone: true), "Waiting for your phone", "or for the phone, when that is the device")
        same(BuildHandOff.waiting(.ready(key)), "Ready to install in Preview", "ready is not waiting")
        same(BuildHandOff.waiting(nil), "Waiting for Preview", "with nothing known it waits for Preview")
    }

    /// An app that waits for one device is not put on another that happens to be ready.
    private static func anotherDevicesBuildStays() {
        let c = chat("keyed"), installs = Installs()
        let mine = String(repeating: "1b", count: 32), other = String(repeating: "2c", count: 32)
        let id = built("Ledger", in: c, for: mine)
        same(build(id, in: c).phoneKey, mine, "it was written for one device")
        check(card(id, in: c.unifiedItems)?.waitsToInstall == true, "and waits for it")
        c.handOff(installs.installer, phoneKey: other)
        c.handOff(installs.installer)
        same(installs.asked, [], "another device does not get it")
        same(build(id, in: c).status, .done, "it still waits")
        same(build(id, in: c).phoneKey, mine, "for its own")
        c.handOff(installs.installer, phoneKey: mine)
        same(installs.asked, ["ledger"], "its own device does")
        installs.answer(true)
        wait("it is installed") { build(id, in: c).installed }
    }

    /// Two builds of one app that both wait: only the newer is installed, and the older says it was passed.
    private static func onlyTheNewerIsInstalled() {
        let c = chat("newer"), installs = Installs(), key = String(repeating: "3d", count: 32)
        let older = built("Stopwatch", in: c), newer = built("Stopwatch", in: c)
        check(older != newer, "two builds")
        let was = card(older, in: c.unifiedItems)
        check(was?.superseded == true, "the older card says a newer one took its place")
        check(was?.waitsToInstall == false, "and does not say it waits")
        check(card(newer, in: c.unifiedItems)?.waitsToInstall == true, "the newer one waits")
        c.handOff(installs.installer, phoneKey: key)
        same(installs.asked, ["stopwatch"], "one install")
        same(build(newer, in: c).status, .running, "of the newer")
        same(build(older, in: c).status, .done, "the older is left as it ended")
        installs.answer(true)
        wait("it is installed") { build(newer, in: c).installed }
        check(!build(older, in: c).installed, "the older is on no device")
        c.handOff(installs.installer, phoneKey: key)
        settle()
        same(installs.asked.count, 1, "and is not sent after it")
    }

    /// With a phone paired and Preview not connected yet, an app that is being written or waits is listed under
    /// Preview from its start: it has a row in the sidebar, and a page.
    private static func listedBeforePreviewConnects() {
        let c = chat("listed"), phone = String(repeating: "4e", count: 32), preview = String(repeating: "5f", count: 32)
        let id = built("Metronome", in: c), onPhone = built("Tuner", in: c, for: phone)
        let items = c.unifiedItems
        func ids(_ list: [ConversationItem]) -> [String] { list.map(\.id) }
        var split = BuildHandOff.listedByDevice(items, previewKey: nil, hasPreview: true, phoneKey: phone)
        same(ids(split.preview), [id], "Preview not connected yet: the app with no device is Preview's")
        same(ids(split.phone), [onPhone], "the phone's is the phone's")
        split = BuildHandOff.listedByDevice(items, previewKey: preview, hasPreview: true, phoneKey: phone)
        same(ids(split.preview), [id], "and it stays there when Preview connects")
        same(ids(split.phone), [onPhone], "the phone's unchanged")
        split = BuildHandOff.listedByDevice(items, previewKey: nil, hasPreview: false, phoneKey: phone)
        same(ids(split.preview), [], "a Mac with no Preview lists nothing under it")
        split = BuildHandOff.listedByDevice(items, previewKey: preview, hasPreview: true, phoneKey: nil)
        same(ids(split.phone), [], "nor under a phone that is not here")
        // the list the sidebar draws from: the waiting app is in it though Preview has told this Mac nothing yet
        let waiting = YourAppsCatalog.BuildInput(id: id, title: "Metronome", appName: "metronome", status: .done, installed: false)
        let catalog = CoexistingAppsCatalog.reconcile(
            emulator: .init(origin: .emulator, builds: [waiting], inventory: .unpaired, workspace: nil),
            physical: .init(origin: .physical(deviceID: phone, name: "Violet"), builds: [], inventory: .unpaired, workspace: nil))
        same(catalog.items.filter { $0.rawEntryID == id && $0.origin == .emulator }.count, 1, "it has its row")
    }

    /// An app that waits is still there after the app is quit and opened again, and is installed once.
    private static func waitingIsKept() {
        let installs = Installs(), key = String(repeating: "6a", count: 32)
        let before = chat("kept")
        let id = built("Planner", in: before)
        let gone = built("Vanished", in: before)
        try? FileManager.default.removeItem(at: build(gone, in: before).builtBinary!)
        let again = chat("kept")
        same(again.builds.map(\.id), [id], "opened again: the app that waited is there (not one whose file is gone)")
        same(build(id, in: again).status, .done, "written and checked")
        check(!build(id, in: again).installed, "on no device yet")
        let shown = card(id, in: again.unifiedItems)
        check(shown?.title == "Planner" && shown?.waitsToInstall == true, "its card waits as before")
        again.handOff(installs.installer, phoneKey: key)
        same(installs.asked, ["planner"], "the hand-over installs it")
        same(chat("kept").builds.map(\.id), [id], "quit before the device answered: it still waits")
        installs.answer(true)
        wait("it is installed") { build(id, in: again).installed }
        same(chat("kept").builds.count, 0, "once installed it is not brought back, or installed again")
        // one that failed to install ends there, as in one sitting
        let failing = chat("kept-failed")
        let bad = built("Atlas", in: failing)
        failing.handOff(installs.installer, phoneKey: key)
        installs.answer(false, "why")
        wait("it failed") { build(bad, in: failing).status == .failed }
        same(chat("kept-failed").builds.count, 0, "a failed install is not sent again at the next start")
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

    /// The chat with no phone, answered by Inkling on this Mac: the same chat and the same kept words, a reply that
    /// streams, Stop, what waits in line, and one plain sentence when Inkling cannot answer. ChatGPT is never asked.
    private static func answeredByInkling() {
        clear()
        let server = FakeInkling()
        defer { server.stop() }
        var local = true
        let c = chat("inkling")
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
        let again = chat("inkling")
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

        // a mission's plan and an app are ChatGPT's to write: with Inkling neither is started, and one sentence says why
        let mission = QueuedMessage(text: "Build File Safety (mission #42).", missionContext: "Reference only")
        check(!c.send(mission), "a mission is not sent to Inkling")
        check(c.lines.isEmpty && !c.inTurn, "nothing of it is in the chat")
        same(c.notice, MacLocalChatCopy.needsChatGPT, "it says why")
        check(!c.build(title: "Sample Chopper", brief: "Slice audio", previewOnly: true, missionRequest: "Build Sample Chopper."),
              "an app is not written while Inkling answers")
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
        let catalog = MissionPage(category: .apps, page: 2).id("test")
        chat.resume([SavedLine(user: false, text: "Open missions", lineID: catalog)])
        check(chat.lines.first?.id == catalog, "reopening preserves visual cards and their page")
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
            case "config/read": reply(["config": FakeLockedCodex.config()])
            case "thread/start": reply(FakeLockedCodex.started(p).merging(["thread": ["id": "t"]]) { $1 })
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
