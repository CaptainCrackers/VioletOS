// Host test for first-run setup's rules (VioletAgent/Onboarding.swift): who sees it, what this Mac can run, what the
// choice screen offers, what the sidebar says about the local models, and who was here before (old chat files or new ones).
// Run by `make test-unit` on a Mac.
import Foundation

var failures = 0
func check(_ ok: @autoclosure () -> Bool, _ what: String, line: Int = #line) {
    if !ok() { failures += 1; print("FAIL (line \(line)): \(what)") }
}

@main
struct OnboardingHost {
    static let gb: UInt64 = 1 << 30

    static func snapshot(_ mode: ModelInstallFixtureMode) -> ModelInstallSnapshot {
        let installed: Set<ModelInstallUnit>
        switch mode {
        case .ready, .stopped: installed = [.inkling, .speechStack]
        case .failed, .resumable, .cancelled: installed = [.speechStack]
        case .idle, .downloading: installed = []
        }
        let coordinator = ModelInstallCoordinator(executor: FixtureModelInstallExecutor(installedUnits: installed))
        coordinator.applyFixture(mode)
        return coordinator.snapshot
    }

    static func main() throws {
        check(SetupWorkflow.initial == .violet, "new setup keeps Violet as the default workspace")
        check(SetupWorkflow.allCases.count == 2, "both workspace choices are available")
        check(SetupWorkflow.externalAgent.subtitle.contains("Codex"), "external choice identifies coding tools")

        // who sees setup
        let nobody = ExistingSignals()
        var done = OnboardingRecord(); done.done = true
        check(OnboardingLaunch.decide(record: nil, signals: nobody, arguments: [], fresh: false) == .show, "a new Mac sees setup")
        check(OnboardingLaunch.decide(record: OnboardingRecord(), signals: nobody, arguments: [], fresh: false) == .show, "a relaunch before choosing sees it again")
        check(OnboardingLaunch.decide(record: OnboardingRecord(), signals: ExistingSignals(chatGPTSignedIn: true), arguments: [], fresh: false) == .show,
              "signing in and quitting before setup ends still shows it")
        check(OnboardingLaunch.decide(record: done, signals: nobody, arguments: [], fresh: false) == .skip, "set up once, never again")
        check(OnboardingLaunch.decide(record: nil, signals: ExistingSignals(savedPhones: 1), arguments: [], fresh: false) == .migrate, "a saved pairing is an existing user")
        check(OnboardingLaunch.decide(record: nil, signals: ExistingSignals(macChat: true), arguments: [], fresh: false) == .migrate, "an earlier chat is an existing user")
        check(OnboardingLaunch.decide(record: nil, signals: ExistingSignals(chatGPTSignedIn: true), arguments: [], fresh: false) == .migrate, "a ChatGPT sign-in is an existing user")
        check(OnboardingLaunch.decide(record: nil, signals: nobody, arguments: ["app", "--preview", "home"], fresh: false) == .skip, "previews skip setup")
        check(OnboardingLaunch.decide(record: done, signals: ExistingSignals(savedPhones: 2), arguments: [], fresh: true) == .show, "the fixture shows it whatever is on disk")
        check(OnboardingRecord.existingUser.path == nil && OnboardingRecord.existingUser.done, "an existing user has nothing chosen and nothing gated")

        // the record survives a round trip, and an unknown path reads as none
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("violet-onboarding-\(UUID().uuidString)")
        let store = OnboardingStore(file: folder.appendingPathComponent("onboarding.json"))
        var kept = OnboardingRecord(); kept.done = true; kept.path = .both
        store.save(kept)
        check(store.load() == kept, "the record is kept between launches")
        try? Data(#"{"done":true,"path":"something-new"}"#.utf8).write(to: store.file!)
        check(store.load()?.done == true && store.load()?.path == nil, "an unknown choice reads as no choice")
        check(OnboardingStore(file: nil).load() == nil, "a fixture's store keeps nothing")
        try? FileManager.default.removeItem(at: folder)

        // what this Mac can run
        check(LocalSupport.check(MacFacts(appleSilicon: true, memoryBytes: 64 * gb, freeBytes: 400_000_000_000)) == .supported, "a large Mac is supported")
        check(LocalSupport.check(MacFacts(appleSilicon: true, memoryBytes: 32 * gb, freeBytes: nil)) == .supported, "32 GB is enough; unknown space does not block")
        check(LocalSupport.check(MacFacts(appleSilicon: false, memoryBytes: 64 * gb)) == .needsAppleSilicon, "Intel is not supported")
        check(LocalSupport.check(MacFacts(appleSilicon: true, memoryBytes: 16 * gb)) == .needsMemory(haveGB: 16), "16 GB is too little")
        check(LocalSupport.check(MacFacts(appleSilicon: true, memoryBytes: 64 * gb, freeBytes: 9_000_000_000)) == .needsSpace(freeGB: 9), "9 GB free is too little")
        check(LocalSupport.check(MacFacts(appleSilicon: true, memoryBytes: 64 * gb, freeBytes: 9_000_000_000, localInstalled: true)) == .supported,
              "models already here need no more room")
        check(LocalSupport.spaceGB == 24 && LocalSupport.downloadSize == "21.2 GB", "fresh install includes current speech models and reserve")
        for free in [19_000_000_000, 23_999_999_999] as [Int64] {
            check(!LocalSupport.check(MacFacts(appleSilicon: true, memoryBytes: 64 * gb, freeBytes: free)).canInstall,
                  "actual free bytes below 24 decimal GB must block a fresh install")
        }
        check(LocalSupport.check(MacFacts(appleSilicon: true, memoryBytes: 64 * gb, freeBytes: 24_000_000_000)).canInstall,
              "24 decimal GB admits a fresh install")
        check(LocalSupport.check(MacFacts(appleSilicon: true, memoryBytes: 64 * gb, freeBytes: 0, localInstalled: true)).canInstall,
              "existing model paths and retries stay usable on a full disk")
        // Compare the live onboarding measurement with the installer's actual convention.
        let diskProbe = Process()
        let diskOutput = Pipe()
        diskProbe.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        diskProbe.arguments = ["-c", "import shutil,sys;print(shutil.disk_usage(sys.argv[1]).free)", NSHomeDirectory()]
        diskProbe.standardOutput = diskOutput
        try diskProbe.run()
        let output = diskOutput.fileHandleForReading.readDataToEndOfFile()
        diskProbe.waitUntilExit()
        let pythonFree = Int64(String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        let live = MacFacts.live(installed: false, volume: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("missing-\(UUID())/models"))
        check(diskProbe.terminationStatus == 0 && pythonFree != nil && live.freeBytes != nil, "actual disk probe succeeds")
        if let pythonFree, let actualFree = live.freeBytes {
            check(abs(actualFree - pythonFree) < 256 * 1_024 * 1_024,
                  "live onboarding uses actual free bytes, excluding purgeable capacity (allow concurrent writes)")
        }
        check(LocalSupport.supported.canRun && LocalSupport.needsSpace(freeGB: 9).canRun
              && !LocalSupport.needsMemory(haveGB: 16).canRun && !LocalSupport.needsAppleSilicon.canRun,
              "a full disk does not make a Mac unable to run the local models")
        check(MacFacts.fixture(["VIOLET_MAC_FIXTURE": "memory32"]).map(LocalSupport.check) == .supported, "the 32 GB fixture")
        check(MacFacts.fixture(["VIOLET_MAC_FIXTURE": "memory16"]).map(LocalSupport.check) == .needsMemory(haveGB: 16), "the unsupported-Mac fixture")
        check(MacFacts.fixture([:]) == nil, "no fixture, the real Mac")

        // the choice screen
        check(OnboardingScreen.resolve(nil, support: .supported, chatGPT: .signedOut) == .both, "Both is offered first")
        check(OnboardingScreen.resolve(nil, support: .needsMemory(haveGB: 16), chatGPT: .signedOut) == .chatGPT, "an unsupported Mac starts on ChatGPT")
        check(OnboardingScreen.resolve(.local, support: .needsMemory(haveGB: 16), chatGPT: .signedOut) == .chatGPT, "a choice this Mac cannot have gives way")
        check(OnboardingScreen.resolve(nil, support: .supported, chatGPT: .unavailable) == .local, "no Codex, local only")
        check(OnboardingScreen.resolve(nil, support: .needsAppleSilicon, chatGPT: .unavailable) == nil, "nothing to choose from")
        check(OnboardingScreen.resolve(.local, support: .supported, chatGPT: .waiting) == .local, "the choice stands while signing in")
        var screen = OnboardingScreen(support: .needsMemory(haveGB: 16), chatGPT: .signedOut, pick: .chatGPT)
        check(!screen.enabled(.local) && !screen.enabled(.both) && screen.enabled(.chatGPT), "unsupported: ChatGPT is the path")
        check(screen.primary == .connect && screen.offersLater && !screen.message.problem
              && screen.line(for: .local).contains("32 GB of memory") && screen.line(for: .local).contains("16 GB of memory")
              && screen.message.text == "You get text and voice chat, answered by ChatGPT.",
              "unsupported: connect, or later; the tile has the reason and the line says what you get")
        screen = OnboardingScreen(support: .supported, chatGPT: .signedOut, pick: .local)
        check(screen.primary == .go && !screen.offersLater && screen.primaryTitle == "Continue"
              && screen.message == .init(text: "You get text and voice chat, answered here by Inkling 2 Mini."),
              "local needs no account, and the line says what you get")
        check(screen.installList == ["Inkling 2 Mini · 17.3 GB · answers", "Speech · 3.9 GB · hears and speaks"],
              "the local choice lists what it downloads")
        check(screen.downloadsList, "and Local downloads it")
        screen.pick = .chatGPT
        check(!screen.installList.isEmpty && !screen.downloadsList, "the list keeps its room when ChatGPT alone is chosen, and is not its download")
        check(OnboardingScreen(support: .needsAppleSilicon, chatGPT: .unavailable, pick: nil).primaryTitle == "Continue anyway",
              "nothing to choose: the app still opens")
        screen.pick = .both
        check(screen.primary == .connect, "Both connects ChatGPT first")
        screen.chatGPT = .waiting
        check(screen.primary == .cancel && screen.message.busy && !screen.enabled(.local) && !screen.offersLater, "signing in: only cancel")
        screen.chatGPT = .didNotFinish
        check(screen.primary == .connect && screen.message.problem && screen.offersLater && screen.enabled(.local), "a failed sign-in can be retried, changed or left")
        screen.chatGPT = .signedIn("me@example.com")
        check(screen.primary == .go && screen.line(for: .chatGPT).contains("me@example.com") && !screen.offersLater, "signed in: continue")
        check(ModelPath.both.wantsLocal && ModelPath.both.wantsChatGPT && !ModelPath.local.wantsChatGPT && !ModelPath.chatGPT.wantsLocal, "what each choice wants")

        // the sidebar's word
        var local = OnboardingRecord(); local.done = true; local.path = .local
        var cloud = local; cloud.path = .chatGPT
        let legacy = OnboardingRecord.existingUser
        func badge(_ mode: ModelInstallFixtureMode, _ record: OnboardingRecord, inkling: LocalModelState = .off, failed: Bool = false) -> LocalModelsBadge {
            .from(snapshot: snapshot(mode), record: record, inkling: inkling, startFailed: failed)
        }
        if case .working(let percent, _) = badge(.downloading, local) {
            check(percent != nil && percent! > 0 && percent! < 100, "downloading shows how far in all")
        } else { check(false, "downloading shows progress") }
        if case .working = badge(.downloading, legacy) {} else { check(false, "a download shows for an existing user too") }
        check(badge(.failed, local) == .failed && badge(.failed, legacy) == .failed, "a failed download needs the user, whoever they are")
        check(badge(.cancelled, local) == .paused, "a cancelled download is paused")
        check(badge(.idle, local) == .paused, "chosen but not arriving reads as paused")
        check(badge(.idle, legacy) == .hidden && badge(.idle, cloud) == .hidden, "nothing chosen locally, nothing shown")
        check(badge(.ready, legacy) == .hidden, "an existing user is told nothing new")
        check(badge(.ready, local) == .installed, "installed with no phone is not yet chat")
        check(badge(.ready, local, inkling: .running) == .ready, "ready when the local chat runs for a phone")
        check(badge(.stopped, local, failed: true) == .inklingFailed, "failed launch ends the spinner")
        check(badge(.stopped, local) == .installed, "idle is not starting")
        check(badge(.stopped, local, inkling: .starting, failed: true) == .starting, "real retry takes priority over past failure")
        check(badge(.ready, local, inkling: .running, failed: true) == .ready, "recovery clears the failure")
        check(badge(.downloading, local, failed: true) == badge(.downloading, local), "download keeps progress")
        check(badge(.stopped, local, inkling: .starting) == .starting, "loading on this Mac with no phone: Starting…, not Installed")
        check(LocalModelsBadge.installed.help == "Local models are installed on this Mac",
              "Installed shows only while nothing runs here, so it does not say running")
        var seen = local; seen.acknowledged = 1
        check(badge(.ready, seen) == .hidden && badge(.ready, seen, inkling: .running) == .ready, "installed is said once; ready still to come")
        seen.acknowledged = 2
        check(badge(.ready, seen, inkling: .running) == .hidden, "ready is said once")
        check(LocalModelsBadge.ready.title == "Local chat is ready" && LocalModelsBadge.failed.trailing == "Needs you", "the words")
        check(LocalModelsBadge.overall(snapshot(.idle)) == nil, "nothing to measure before it starts")
        check(LocalModelsBadge.overall(snapshot(.ready)) == 1, "all here is all of it")
        if let part = LocalModelsBadge.overall(snapshot(.resumable)) {
            check(abs(part - 3.9 / (17.335 + 3.9)) < 0.001, "the voice models alone are their share of the whole")
        } else { check(false, "the voice models alone are measured") }

        // taking the download up again at launch
        check(LocalWait.resumes(record: local, snapshot: snapshot(.idle), support: .supported, fixture: false), "a launch carries the download on")
        check(!LocalWait.resumes(record: local, snapshot: snapshot(.idle), support: .supported, fixture: true), "never under a fixture")
        check(!LocalWait.resumes(record: cloud, snapshot: snapshot(.idle), support: .supported, fixture: false), "not when ChatGPT alone was chosen")
        check(!LocalWait.resumes(record: legacy, snapshot: snapshot(.idle), support: .supported, fixture: false), "not for an existing user")
        var paused = local; paused.localPaused = true
        check(!LocalWait.resumes(record: paused, snapshot: snapshot(.idle), support: .supported, fixture: false), "not after the user stopped it")
        check(!LocalWait.resumes(record: local, snapshot: snapshot(.ready), support: .supported, fixture: false), "not when all is here")
        check(LocalWait.resumes(record: local, snapshot: snapshot(.resumable), support: .needsSpace(freeGB: 18), fixture: false),
              "little room left by a partial download does not stop it being taken up")
        check(!LocalWait.resumes(record: local, snapshot: snapshot(.idle), support: .needsMemory(haveGB: 16), fixture: false), "not on a Mac that cannot run them")
        // a phone on the local backend with no speech models (every launch asks)
        check(LocalWait.downloadsForPhone(record: local, setupEnabled: true, bro: false), "a phone's missing speech models download")
        check(LocalWait.downloadsForPhone(record: nil, setupEnabled: true, bro: false), "with no setup record too")
        var voiceOff = local; voiceOff.voice = false
        var retried = voiceOff; retried.requestedLocal([.inkling], tooSmall: false)
        check(retried.voice == false, "Retry on a failed Inkling download with Voice off keeps Voice off")
        retried.requestedLocal([.speechStack], tooSmall: false)
        check(retried.voice == true, "installing Speech from Settings turns Voice on")
        check(!LocalWait.downloadsForPhone(record: voiceOff, setupEnabled: true, bro: false),
              "Voice off at setup: the emulator's local backend does not download Speech at launch")
        check(!LocalWait.startsLocalVoice(record: voiceOff, chatGPTVoice: false) && LocalWait.startsLocalVoice(record: local, chatGPTVoice: false),
              "Voice off: Inkling starts without a voice server or speech daemon")
        check(!LocalWait.downloadsForPhone(record: paused, setupEnabled: true, bro: false),
              "not after the user stopped the download or removed Speech: the next launch downloads nothing")
        check(!LocalWait.downloadsForPhone(record: cloud, setupEnabled: true, bro: false), "not when ChatGPT alone was chosen")
        check(!LocalWait.downloadsForPhone(record: local, setupEnabled: true, bro: true), "not for Bro")
        check(!LocalWait.downloadsForPhone(record: local, setupEnabled: false, bro: false), "not with model setup off")
        check(LocalWait.waiting(snapshot(.downloading)).hint == LocalWait.downloading, "downloading says so")
        check(LocalWait.waiting(snapshot(.failed)).hint == LocalWait.stopped, "a failed download is not said to be downloading")
        check(LocalWait.waiting(snapshot(.cancelled)).hint == LocalWait.paused && LocalWait.waiting(snapshot(.idle)).hint == LocalWait.paused, "nor a paused one")
        var later = OnboardingScreen(support: .supported, chatGPT: .didNotFinish, pick: .both)
        check(later.offersLater && later.laterPath == .chatGPT, "set up later never starts the download by itself")
        later.pick = .local
        check(!later.offersLater, "Continue is already the way in for Local")
        later = OnboardingScreen(support: .supported, chatGPT: .unknown, pick: .both)
        check(!later.primaryEnabled, "no connecting before it is known whether ChatGPT is signed in")
        later.pick = .local
        check(later.primaryEnabled, "Local can continue at once")
        var voices = snapshot(.downloading)
        voices.activeUnit = .speechStack
        voices.localVoiceGroup.progress = ModelInstallProgress(downloadedBytes: 50, totalBytes: 100, completedItems: 2, totalItems: 5)
        if let part = LocalModelsBadge.overall(voices) { check(abs(part - 3.9 * 0.5 / (17.335 + 3.9)) < 0.001, "the voice models count the ones done, not one file") }
        else { check(false, "the voice models are measured as they arrive") }

        // who was here before: chat files of an earlier version (no longer read as chats) or of this one
        func signals(_ files: [String: String]) -> ExistingSignals {
            let support = FileManager.default.temporaryDirectory.appendingPathComponent("violet-signals-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: support) }
            for (name, body) in files {
                let file = support.appendingPathComponent(name)
                try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? Data(body.utf8).write(to: file)
            }
            return ExistingSignals.gather(support: support, codexHome: support.appendingPathComponent("codex"), savedPhones: 0)
        }
        let old = #"[{"id":"a","user":true,"text":"hello","at":0}]"#
        for name in ["chats.json", "mac-chat/current-chat.json", "mac-chat/chats.json"] {
            check(OnboardingLaunch.decide(record: nil, signals: signals([name: old]), arguments: [], fresh: false) == .migrate,
                  "an owner with only \(name) of an earlier version is an existing owner")
        }
        check(OnboardingLaunch.decide(record: nil, signals: signals(["chats/0a0a0a0a-0000-4000-8000-000000000001.json": #"{"version":1}"#]),
                                      arguments: [], fresh: false) == .migrate,
              "an owner with only this version's chats is an existing owner")
        check(OnboardingLaunch.decide(record: nil, signals: signals(["chats/state.json": #"{"version":1}"#]), arguments: [], fresh: false) == .show,
              "which chat is current, with no chat, is nobody")
        // a new Mac: the chats are read (the app does this before setup looks) and setup is still shown
        do {
            let support = FileManager.default.temporaryDirectory.appendingPathComponent("violet-fresh-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: support) }
            try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
            let store = ChatStore(folder: support)
            store.takeEarlierBuilds(previewKey: nil)
            let signals = ExistingSignals.gather(support: support, codexHome: support.appendingPathComponent("codex"), savedPhones: 0)
            check(!signals.macChat && OnboardingLaunch.decide(record: nil, signals: signals, arguments: [], fresh: false) == .show,
                  "reading the chats of a new Mac does not make its owner an existing one")
            let id = store.newChat()
            store.setLines([ChatFile.Line(id: "1", user: true, text: "hello", at: Date())], chat: id)
            check(ExistingSignals.gather(support: support, codexHome: support.appendingPathComponent("codex"), savedPhones: 0).macChat,
                  "a chat with words in it does")
        }
        check(OnboardingLaunch.decide(record: nil, signals: signals(["chats.json": "[]", "chats/.DS_Store": ""]), arguments: [], fresh: false) == .show,
              "an empty list and a hidden file are nobody")

        check(ChatGPTFixture.from(["VIOLET_CHATGPT_FIXTURE": "succeeds"]) == .succeeds && ChatGPTFixture.from([:]) == nil, "the ChatGPT fixture")
        check(OnboardingFixture.from(["VIOLET_ONBOARDING": "fresh", "VIOLET_ONBOARDING_PICK": "local"]) == OnboardingFixture(fresh: true, pick: .local), "the first-run fixture")

        // A failure message's memory advice is judged against the same floor, and the same count of this Mac's memory.
        let small = LocalModelFailure.Mac.here(chatGPTConnected: true, memoryBytes: 16 * gb)
        check(small == LocalModelFailure.Mac(memoryGB: 16, floorGB: LocalSupport.memoryGB, chatGPTConnected: true), "the floor is LocalSupport's")
        check(small.belowFloor && LocalSupport.check(MacFacts(memoryBytes: 16 * gb)) == .needsMemory(haveGB: 16), "a Mac below it, both ways")
        let enough = LocalModelFailure.Mac.here(chatGPTConnected: false, memoryBytes: UInt64(LocalSupport.memoryGB) * gb)
        check(!enough.belowFloor && !enough.chatGPTConnected && enough.memoryGB == LocalSupport.memoryGB, "a Mac at the floor")
        check(LocalModelFailure.Mac.here(chatGPTConnected: false).memoryGB > 0, "this Mac's memory is read")

        // after setup: a new chat (with Preview), and the connect banner until a handset is paired or it is closed
        check(OnboardingRecord.firstPage == .newChat, "setup ends on a new chat, not the pairing page")
        check(FirstPage.newChatOpensPreview(madeUp: false), "every new chat opens Preview")
        check(!FirstPage.newChatOpensPreview(madeUp: true), "made-up screens leave Preview as it is")
        for path in [ModelPath.local, .chatGPT, .both] {
            var r = OnboardingRecord(); r.done = true; r.path = path
            check(r.showsConnectBanner(pairedHandsets: 0), "after setup (\(path)) with no handset: the banner")
            check(!r.showsConnectBanner(pairedHandsets: 1), "a paired handset (\(path)): no banner")
        }
        check(!OnboardingRecord().showsConnectBanner(pairedHandsets: 0), "not during setup")
        check(!OnboardingRecord.existingUser.showsConnectBanner(pairedHandsets: 1), "an owner updating with a handset: no banner")
        check(OnboardingRecord.existingUser.showsConnectBanner(pairedHandsets: 0), "an owner updating with none: shown")
        let bannerDir = FileManager.default.temporaryDirectory.appendingPathComponent("onboarding-banner-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: bannerDir) }
        let bannerStore = OnboardingStore(file: bannerDir.appendingPathComponent("onboarding.json"))
        var closed = done; closed.connectBannerDismissed = true
        bannerStore.save(closed)
        let reloaded = bannerStore.load()
        check(reloaded?.connectBannerDismissed == true && reloaded?.showsConnectBanner(pairedHandsets: 0) == false, "closed stays closed after reload")
        let from139 = try JSONDecoder().decode(OnboardingRecord.self, from: Data(#"{"version":1,"done":true,"acknowledged":2}"#.utf8))
        check(!from139.connectBannerDismissed, "a record from 1.3.9 reads with the banner not yet closed")
        check(from139.voice == nil && OnboardingLaunch.decide(record: from139, signals: nobody, arguments: [], fresh: false) == .skip,
              "an owner updating from 1.3.9 does not see setup again")

        // the Voice and Brain screen
        let big = MacFacts(appleSilicon: true, memoryBytes: 64 * gb, freeBytes: 400_000_000_000)
        let mac16 = MacFacts(appleSilicon: true, memoryBytes: 16 * gb, freeBytes: 400_000_000_000)
        var plan = SetupPlan.defaults(mac: big, chatGPT: .signedOut)
        check(plan.voiceOn && plan.inklingOn && plan.installs == [.speechStack, .inkling] && plan.path == .local
              && plan.totalLine == "Total download: 21.2 GB" && plan.canContinue
              && plan.brain == .inkling && plan.chatGPTButtonTitle == "Connect ChatGPT"
              && plan.fitProblem(plan.voiceFit) == nil && plan.fitProblem(plan.inklingFit) == nil
              && SetupPlan.subtitle == "Violet uses your Mac to power its voice and chat.",
              "a big Mac: Voice and Inkling on, both download, Continue open")
        plan.chatGPT = .signedIn("me@example.com")
        check(plan.path == .local, "signed in but Inkling picked: Inkling answers")
        plan.pick(.both)
        check(plan.path == .both && plan.installs == [.speechStack, .inkling], "Inkling and ChatGPT: both answer")
        plan.inkling = false
        check(plan.path == .chatGPT && plan.installs == [.speechStack] && plan.totalLine == "Total download: 3.9 GB" && plan.canContinue,
              "Voice with ChatGPT as the brain installs only the speech models")
        plan.voice = false
        check(plan.installs.isEmpty && plan.totalLine == "Nothing to download" && plan.path == .chatGPT && plan.canContinue,
              "ChatGPT alone, Voice off: nothing installs")
        plan.chatGPT = .signedOut
        check(plan.next == .signIn && plan.path == nil, "signed-out ChatGPT starts sign-in")
        plan.pick(.unselected)
        check(!plan.canContinue && plan.path == nil, "no brain: Continue waits")
        plan.chatGPT = .signedIn(nil)
        check(!plan.canContinue && plan.path == nil, "an account alone does not select a brain")
        plan.pick(.both)
        check(plan.next == .finish && plan.path == .both, "both after sign-in completes")
        for state in [ChatGPTState.unknown, .signedOut, .didNotFinish] {
            plan.chatGPT = state
            check(plan.next == .signIn && plan.path == nil, "both signs in before starting downloads")
        }
        plan.pick(.inkling)
        plan.chatGPT = .signedOut
        check(plan.next == .finish && plan.path == .local, "Inkling skips ChatGPT")
        plan.inkling = true
        check(!plan.voiceOn && plan.installs == [.inkling] && plan.totalLine == "Total download: 17.9 GB",
              "Inkling alone: the environment and Inkling, no speech weights")
        check(SetupPlan.installRequest(plan.installs) == .one("inkling-llm")
              && ModelInstallUnit.unit(for: "inkling-llm") == .inkling,
              "Voice unticked, Inkling kept: only Inkling is asked for, never the speech queue")
        check(SetupPlan.installRequest([.speechStack, .inkling]) == .both && SetupPlan.installRequest([.speechStack]) == .one("voice-vad")
              && SetupPlan.installRequest([]) == .none, "both: one queue; Voice alone: Speech; ChatGPT alone: nothing")
        do {
            var draft = OnboardingRecord(); draft.draftVoice = false; draft.draftBrain = .both
            let back = try? JSONDecoder().decode(OnboardingRecord.self, from: JSONEncoder().encode(draft))
            check(back?.draftVoice == false && back?.draftBrain == .both, "setup ticks survive a quit and relaunch")
            var small = SetupPlan.defaults(mac: MacFacts(appleSilicon: true, memoryBytes: 16 * gb, freeBytes: 400_000_000_000), chatGPT: .unknown)
            check(small.chatGPTButton == .signIn, "ChatGPT not yet known: sign-in still offered")
            small.chatGPT = .unavailable
            check(!small.canContinue && small.setupLater && small.path == nil, "no Inkling and no ChatGPT: continue with no brain, never a dead end")
            var inklingOnly = OnboardingRecord(); inklingOnly.done = true; inklingOnly.path = .local; inklingOnly.voice = false
            check(LocalWait.resumeUnits(record: inklingOnly, snapshot: ModelInstallSnapshot()) == [.inkling],
                  "relaunch mid-install with Voice off: only Inkling resumes, never Speech")
            var inklingHere = ModelInstallSnapshot()
            inklingHere.byModelID["inkling-llm"] = ModelInstallState(modelID: "inkling-llm", phase: .readyToStart)
            check(!LocalWait.resumes(record: inklingOnly, snapshot: inklingHere, support: .supported, fixture: false),
                  "Inkling here, Voice off: nothing resumes")
            var removed = inklingOnly
            removed.voice = true
            removed.localPaused = true
            check(LocalModelsBadge.from(snapshot: inklingHere, record: removed, inkling: .running) == .ready,
                  "legacy speech removal leaves running Inkling available")
            removed.voice = false
            removed.acknowledged = 2
            check(LocalModelsBadge.from(snapshot: inklingHere, record: removed, inkling: .running) == .hidden,
                  "removing speech leaves acknowledged Inkling quiet")
            removed.requestedLocal([.speechStack], tooSmall: false)
            check(removed.voice == true && !removed.localPaused, "reinstall restores speech")
            check(LocalModelsBadge.from(snapshot: inklingHere, record: inklingOnly, inkling: .running) == .ready,
                  "Voice off, Inkling running: the sidebar says ready, not paused")
        }
        plan.voice = true
        check(plan.voiceOn && plan.installs == [.speechStack, .inkling] && plan.totalLine == "Total download: 21.2 GB",
              "Voice and Inkling: the environment counted once")
        plan.inkling = false
        check(plan.installs == [.speechStack] && plan.totalLine == "Total download: 3.9 GB" && SetupPlan.voiceSize == "3.3 GB",
              "Voice alone: environment and weights; the card shows the weights")
        plan.inkling = true

        // the environment is its own step: an environment with no speech weights reads as Speech not installed
        do {
            let fm = FileManager.default
            let made = fm.temporaryDirectory.appendingPathComponent("onboarding-env-\(UUID().uuidString)")
            try fm.createDirectory(at: made, withIntermediateDirectories: true)
            let root = URL(fileURLWithPath: String(cString: realpath(made.path, nil)), isDirectory: true)
            defer { try? fm.removeItem(at: root) }
            let support = root.appendingPathComponent("support"), env = support.appendingPathComponent("voice-env")
            let inkling = support.appendingPathComponent("inkling")
            try fm.createDirectory(at: env.appendingPathComponent("bin"), withIntermediateDirectories: true)
            try fm.createDirectory(at: inkling.appendingPathComponent("checkpoint"), withIntermediateDirectories: true)
            let python = env.appendingPathComponent("bin/python")
            try Data("#!/bin/sh\n".utf8).write(to: python)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: python.path)
            try Data().write(to: env.appendingPathComponent(ModelAssetRemover.keptForInklingRecord))
            let executor = LiveModelInstallExecutor(config: .init(repo: root.appendingPathComponent("repo"), support: support,
                voiceEnvironmentTarget: env, inklingAssetsDirectory: inkling, environment: [:]))
            check(!executor.verifyInstalled(unit: .speechStack), "environment only: Speech not installed, Install offered")
            let realRepo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../..").standardizedFileURL
            let hub = root.appendingPathComponent("hub")
            try Data().write(to: env.appendingPathComponent(ModelAssetRemover.speechMarker))
            check(!SpeechInstalled.here(environment: env, repo: realRepo, env: ["HF_HUB_CACHE": hub.path]),
                  "marker there, shared speech weights deleted: Speech not installed, Install offered")
            for download in try SpeechModelDownloads.load(SpeechModelDownloads.listFile(repo: realRepo)) {
                try fm.createDirectory(at: hub.appendingPathComponent(download.cacheFolderName).appendingPathComponent("snapshots/abc"),
                                       withIntermediateDirectories: true)
            }
            check(SpeechInstalled.here(environment: env, repo: realRepo, env: ["HF_HUB_CACHE": hub.path]),
                  "marker and every speech weight cached: Speech installed")
            SpeechInstalled.forgetIfWeightsMissing(environment: env, loadError: "Cannot find an appropriate cached snapshot folder (HF_HUB_OFFLINE)")
            check(!fm.fileExists(atPath: env.appendingPathComponent(ModelAssetRemover.speechMarker).path),
                  "a load that found no cached weights clears the marker")
            check(!InklingInstalled.counts(weights: true, environment: false) && InklingInstalled.counts(weights: true, environment: true),
                  "Inkling weights shared, no environment in this profile: not installed, so the environment installs")
            try Data("{}".utf8).write(to: inkling.appendingPathComponent("checkpoint/config.json"))
            let runtime = inkling.appendingPathComponent(InklingAssetProbe.runtimeDirectoryName)
            try fm.createDirectory(at: runtime.appendingPathComponent("tools"), withIntermediateDirectories: true)
            try Data().write(to: runtime.appendingPathComponent("tools/inkling_adapter.py"))
            try Data("#!/bin/sh\n".utf8).write(to: runtime.appendingPathComponent("nano"))
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: runtime.appendingPathComponent("nano").path)
            check(executor.verifyInstalled(unit: .inkling), "weights and environment (an owner from 1.3.9): Inkling installed")
            let noEnv = LiveModelInstallExecutor(config: .init(repo: root.appendingPathComponent("repo"), support: support,
                voiceEnvironmentTarget: root.appendingPathComponent("none"), inklingAssetsDirectory: inkling, environment: [:]))
            check(!noEnv.verifyInstalled(unit: .inkling), "weights here, environment missing: Inkling not installed")
            let list = root.appendingPathComponent("speech_models.json")
            try Data(#"{"models":[]}"#.utf8).write(to: list)
            let remover = ModelAssetRemover(support: support, inklingAssets: inkling, voiceEnvironment: env,
                                            hubCache: root.appendingPathComponent("hub"), speechModelList: list)
            let removal = try remover.plan(.inkling, holdingLock: false)
            check(removal.removesEnvironment, "an environment made for Inkling alone goes with Inkling")
            let setup = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .appendingPathComponent("../voice/setup.sh"), encoding: .utf8)
            let envOnly = setup.range(of: "VIOLET_ENVIRONMENT_ONLY:-}\" == \"1\" ]]; then")
            check(envOnly != nil && setup.range(of: "download_models.py")!.lowerBound > envOnly!.lowerBound,
                  "the environment-only setup stops before any speech weight")
        } catch {
            check(false, "environment-only fixture: \(error)")
        }
        plan.chatGPT = .waiting
        check(!plan.canContinue && plan.chatGPTButton == .cancel, "while signing in, Continue waits")

        var cant = SetupPlan.defaults(mac: mac16, chatGPT: .signedOut)
        check(!cant.inklingOn && cant.voiceOn && cant.installs == [.speechStack] && cant.next == .signIn
              && cant.fitProblem(cant.inklingFit) == "Needs 32 GB of memory. This Mac has 16 GB."
              && cant.brain == .chatGPT && cant.chatGPTButton == .signIn,
              "16 GB: Inkling off with the reason, Continue begins ChatGPT sign-in")
        cant.inkling = true
        check(!cant.inklingOn && cant.path == nil && cant.brain == .chatGPT, "Inkling cannot be ticked on where it does not fit")
        cant.chatGPT = .signedIn(nil)
        check(cant.canContinue && cant.path == .chatGPT && cant.installs == [.speechStack], "16 GB with ChatGPT: voice installs, ChatGPT answers")
        let intel = SetupPlan.defaults(mac: MacFacts(appleSilicon: false, memoryBytes: 64 * gb), chatGPT: .signedOut)
        check(!intel.voiceOn && !intel.inklingOn && intel.installs.isEmpty, "Intel: neither")
        let tight = SetupPlan.defaults(mac: MacFacts(appleSilicon: true, memoryBytes: 64 * gb, freeBytes: 9_000_000_000), chatGPT: .signedOut)
        check(tight.voiceOn && !tight.inklingOn && tight.installs == [.speechStack], "9 GB free: Voice fits, Inkling does not")
        let have = SetupPlan.defaults(mac: MacFacts(appleSilicon: true, memoryBytes: 64 * gb, freeBytes: 0, localInstalled: true), chatGPT: .signedOut)
        check(have.inklingOn && have.installs.isEmpty && have.canContinue, "already installed: nothing to download")
        let guidance = MacGuidance(support: .needsMemory(haveGB: 16), memoryGB: 16, chatGPT: .signedIn(nil))
        check(guidance.installRefusal([.speechStack], snapshot: snapshot(.idle), freeBytes: 400_000_000_000) == nil
              && guidance.installRefusal([.inkling], snapshot: snapshot(.idle), freeBytes: 400_000_000_000) != nil,
              "under the memory floor Speech alone still installs; Inkling does not")

        if failures > 0 { print("\(failures) onboarding checks failed"); exit(1) }
        print("onboarding host: ok")
    }
}
