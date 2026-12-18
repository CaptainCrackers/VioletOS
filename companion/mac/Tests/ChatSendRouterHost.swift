// Host tests for New Chat mission starters ("Build an app", "Improve the OS",
// "Strengthen the security"), Send routing/readiness, and unavailable-provider draft preservation.
import Foundation

@main
enum ChatSendRouterHost {
    static func main() throws {
        precondition(AgentActivity.title("Build Podcasts for the owner's VioletOS phone. Follow RSS feeds.") == "Podcasts")
        precondition(AgentActivity.summary("running /bin/zsh -lc 'cargo build'") == "Building the app")
        precondition(AgentActivity.summary("calling emulator_apps_build") == "Building the app")
        precondition(AgentActivity.summary("running /bin/zsh -lc pwd") == "Thinking")
        precondition(AgentActivity.summary("Loading model weights") == "Loading")
        precondition(AppBuildProgress.stage(position: 0, detail: "Queued", mac: true, hasCode: false) == 0)
        precondition(AppBuildProgress.stage(position: 2, detail: "Fixing it", mac: true, hasCode: false) == 1)
        precondition(AppBuildProgress.stage(position: 3, detail: "Checking it on this Mac", mac: true, hasCode: true) == 2)
        precondition(AppBuildProgress.stage(position: 3.6, detail: "", mac: true, hasCode: true) == 3)
        precondition(AppBuildProgress.stage(position: 1, detail: "calling emulator_apps_build", mac: false, hasCode: false) == 2)
        precondition(AgentActivity.header(detail: "Thinking", writing: false, planning: false) == "Thinking")
        precondition(AgentActivity.header(detail: "Thinking", writing: true, planning: true) == "Writing")
        precondition(AgentActivity.header(detail: "calling emulator_apps_build", writing: false, planning: true) == "Building the app")
        precondition(AgentActivity.header(detail: "Loading chat", writing: false, planning: false) == "Loading")
        for suffix in ["\nP", "\nPL", "\nPLA", "\nPLAN", "\nPLAN: Read | Write", "\n   BUI", "\nBUILD: Timer"] {
            precondition(MacChatProposalPolicy.streamingText("Here you go." + suffix) == "Here you go.")
        }
        precondition(MacChatProposalPolicy.streamingText("Build a timer") == "Build a timer")
        let regular = PinnedBuildLayout(height: 430, count: 2, hasProblem: false)
        precondition(regular.visible == 2 && !regular.compact)
        let compact = PinnedBuildLayout(height: 235, count: 2, hasProblem: false)
        precondition(compact.visible == 2 && compact.compact)
        let crowded = PinnedBuildLayout(height: 360, count: 50, hasProblem: true)
        precondition(crowded.visible > 0 && crowded.visible * 38 + 34 + 140 + 32 <= 360)
        precondition(PinnedBuildLayout(height: 120, count: 2, hasProblem: true).visible == 0)
        precondition(MissionSelection.parse("Build mission #195", afterCards: false) == .issue(195))
        precondition(MissionSelection.parse("Please start the File Safety mission.", afterCards: false) == .title("file safety"))
        precondition(MissionSelection.parse("Build Sample Chopper", afterCards: true) == .title("sample chopper"))
        precondition(MissionSelection.parse("Could you build the second one?", afterCards: true) == .visible(1))
        precondition(MissionSelection.parse("Start the third mission", afterCards: true) == .visible(2))
        precondition(MissionSelection.parse("build the first one", afterCards: false) == nil)
        precondition(MissionSelection.parse("How should I build mission #195?", afterCards: true) == nil)
        precondition(MissionSelection.parse("Don't build #195", afterCards: true) == nil)
        precondition(MissionSelection.parse("Show more app missions", afterCards: true) == nil)
        precondition(MissionSelection.parse("What is the status of mission #195?", afterCards: false) == nil)
        precondition(MissionQuery.parse("What missions are available?") == .all)
        precondition(MissionQuery.parse("different missions") == .all)
        precondition(MissionQuery.parse("What missions can I start?") == .all)
        precondition(MissionQuery.parse("Show me different app missions that I could build") == .apps)
        precondition(MissionQuery.parse("Start building this mission") == nil)
        precondition(MissionQuery.parse("Do you have missions?") == .all)
        precondition(MissionQuery.parse("Security missions please") == .security)
        precondition(MissionQuery.parse("Other missions please", following: .apps) == .apps)
        precondition(MissionQuery.parse("What else?", following: .security) == .security)
        precondition(MissionQuery.parse("Can I see more?", following: .apps) == .apps)
        precondition(MissionQuery.parse("What about OS ones?", following: .apps) == .os)
        precondition(MissionQuery.parse("What else?") == nil)
        precondition(MissionQuery.parse("What else can my app do?", following: .apps) == nil)
        precondition(MissionQuery.parse("What's the status of this mission?", following: .apps) == nil)
        precondition(MissionQuery.parse("Build the next mission", following: .apps) == nil)
        let page = MissionPage(category: .apps, page: 1)
        precondition(page.offset(in: 7) == 3 && page.offset(in: 3) == 0)
        precondition(MissionPage(id: page.id("key")) == page)
        precondition(MissionPage(id: "catalog/os/key")?.page == 0)
        precondition(MissionPage(id: "catalog/") == nil)
        // an earlier chat shows the apps that were begun in it, each after the words said before it
        let t0 = Date(timeIntervalSince1970: 1_000)
        func t(_ s: Double) -> Date { t0.addingTimeInterval(s) }
        precondition(EarlierChat.places(said: [t(0), t(30), t(60)], made: [t(0.01), t(45), t(200), t(-50)], started: t(0), ended: t(90))
                     == [1, 2, nil, nil], "after its ask; not one begun after the chat was left, or before it began")
        precondition(EarlierChat.places(said: [nil, nil], made: [t(5)], started: t(0), ended: t(90)) == [0],
                     "lines of unknown time: the app is still shown")
        precondition(EarlierChat.places(said: [], made: [], started: t(0), ended: t(90)).isEmpty)
        // New app pressed again with nothing said since leads back to the chat it started
        precondition(NewAppChat.untouched(said: [NewAppChat.ask], made: false))
        precondition(!NewAppChat.untouched(said: [], made: false), "an empty chat is not one New app started")
        precondition(!NewAppChat.untouched(said: [NewAppChat.ask, "A timer"], made: false), "the owner answered: it is theirs")
        precondition(!NewAppChat.untouched(said: ["Hello", NewAppChat.ask], made: false))
        precondition(!NewAppChat.untouched(said: [NewAppChat.ask], made: true), "something was made in it")
        // a message refused after it was let through: the reason the chat gives now, not the notice drawn before it
        let pictures = "Inkling on this Mac reads words, not pictures. Take the picture out and send again."
        precondition(SendRefusal.says(fresh: pictures, notice: nil, canCompose: true, hint: "") == pictures)
        precondition(SendRefusal.says(fresh: pictures, notice: "An older notice.", canCompose: true, hint: "") == pictures,
                     "what was drawn before the send does not hide why")
        precondition(SendRefusal.says(fresh: nil, notice: "An older notice.", canCompose: true, hint: "") == "An older notice.")
        precondition(SendRefusal.says(fresh: " ", notice: nil, canCompose: false, hint: "Sign in first.") == "Sign in first.")
        precondition(SendRefusal.says(fresh: nil, notice: nil, canCompose: true, hint: "") == ChatSendRouter.defaultBlockedReason,
                     "only with nothing said anywhere is it the general sentence")
        // a mission taken on where it cannot start says why under its name, once the composer is ready
        let talks = "Missions and writing apps need ChatGPT. Inkling on this Mac only talks."
        precondition(FirstTurnBanner.says(blocked: talks, failed: false, canCompose: true, hint: "") == talks)
        precondition(FirstTurnBanner.says(blocked: talks, failed: true, canCompose: true, hint: "") == talks,
                     "it was never tried: it did not fail")
        precondition(FirstTurnBanner.says(blocked: talks, failed: false, canCompose: false, hint: "Inkling is starting.") == "Inkling is starting.",
                     "while the composer waits, its own reason stands")
        precondition(FirstTurnBanner.says(blocked: nil, failed: true, canCompose: true, hint: "") == FirstTurnBanner.couldNotStart)
        precondition(FirstTurnBanner.says(blocked: nil, failed: false, canCompose: false, hint: "Sign in to ChatGPT.") == "Sign in to ChatGPT.")
        // the keys under a page lead somewhere or are not there
        precondition(MissionPage.keys(page: 0, of: 1) == (false, nil), "one page: no keys")
        precondition(MissionPage.keys(page: 0, of: 3) == (false, "More missions"), "the first page has no way back")
        precondition(MissionPage.keys(page: 1, of: 3) == (true, "More missions"))
        precondition(MissionPage.keys(page: 2, of: 3) == (true, "Back to first"), "the last page leads to the first, and says so")
        precondition(MissionPage(id: "catalog/apps/key/-1") == nil)
        precondition(MissionPage(id: "catalog/apps/key/9999999999999999999999") == nil)
        precondition(MissionQuery.parse("Give me some app missions") == .apps)
        precondition(MissionQuery.parse("Start the OS mission") == nil)
        precondition(MissionQuery.parse("Which missions can I build?") == .all)
        precondition(MissionQuery.parse("Build the mission and show me a plan") == nil)
        precondition(MissionQuery.parse("Mission #195 · Sample Chopper. Give me a plan.") == nil)
        precondition(MissionQuery.parse("Mission: A camera app. Show pictures.") == nil)
        precondition(MissionQuery.parse("Please retry the selected app mission") == nil)
        precondition(MissionQuery.parse("What is a good app name?") == nil)
        let json = #"""
        [
          {"number":1,"state":"open","title":"Timer","body":"## Summary\r\nMeasure time.\r\n\r\n## Points\r\n250","labels":[{"name":"mission"},{"name":"mission:app"}]},
          {"number":2,"state":"closed","title":"Old","labels":["mission","mission:os"]},
          {"number":3,"state":"open","title":"PR","pull_request":{},"labels":["mission","mission:app"]},
          {"number":4,"state":"open","title":"Check","labels":["mission","mission:security"]}
        ]
        """#
        let issues = try JSONDecoder().decode([MissionIssue].self, from: Data(json.utf8))
        precondition(issues.compactMap(\.category) == [.apps, .security])
        precondition(issues[0].section("Summary") == "Measure time." && issues[0].points == 250)

        try testSendReadinessAndDraftPreservation()
        testFollowUps()
        testWhoAnswersTyping()
        try testAllThreeMissionStartersMoreChoicesAndCustomIdea()
        try testSharedNanoServerTransient429Policy()
        try testMacChatProposalSuppressionPolicy()
        testStreamCoalescer()
        testChatWindow()
        print("ChatSendRouterHost: all tests passed")
    }

    private static func testSendReadinessAndDraftPreservation() throws {
        // Empty draft is ignored.
        precondition(ChatSendRouter.decide(draft: "   \n ", canCompose: true, composeHint: "") == .ignoreEmpty)

        // Ready provider routes trimmed message + optional file attachments.
        precondition(
            ChatSendRouter.decide(draft: "  Build a tap counter  ", canCompose: true, composeHint: "")
                == .send(text: "Build a tap counter")
        )
        let withFile = ChatSendRouter.decide(
            draft: "Check this",
            filePaths: ["/tmp/spec.txt"],
            canCompose: true,
            composeHint: ""
        )
        precondition(withFile == .send(text: "Check this\n\nFiles on this Mac:\n- /tmp/spec.txt"))
        // a chat that reads only its own folder is sent copies there, and is told that they were added to it
        let added = ChatSendRouter.decide(draft: " ", filePaths: ["/chat/attachments/spec.txt", "/chat/attachments/spec 2.txt"],
                                          added: true, canCompose: true, composeHint: "")
        precondition(added == .send(text: "Files added to this chat:\n- /chat/attachments/spec.txt\n- /chat/attachments/spec 2.txt"))

        // Unavailable/unconfigured provider: visibly explains what is needed AND preserves user's exact draft.
        let originalDraft = "Build an offline timer with lap splits"
        let blocked = ChatSendRouter.decide(
            draft: originalDraft,
            canCompose: false,
            composeHint: "Sign in to ChatGPT to send messages here."
        )
        precondition(blocked == .blocked(reason: "Sign in to ChatGPT to send messages here.", preservedDraft: originalDraft))

        // Empty hint falls back to a clear actionable default reason while still preserving draft.
        let blockedDefault = ChatSendRouter.decide(
            draft: originalDraft,
            canCompose: false,
            composeHint: "   "
        )
        precondition(blockedDefault == .blocked(reason: ChatSendRouter.defaultBlockedReason, preservedDraft: originalDraft))

        // Signed-out / connecting / failed / unavailable ChatGPT MUST block sending and preserve draft (never append orphan bubble).
        for status in [ChatSendRouter.MacProviderStatus.signIn, .off, .starting, .unavailable, .failed("Auth expired")] {
            let r = ChatSendRouter.macReadiness(for: status)
            precondition(!r.canCompose && !r.hint.isEmpty, "Expected \(status) to block compose with hint")
            let d = ChatSendRouter.decide(draft: originalDraft, canCompose: r.canCompose, composeHint: r.hint)
            precondition(d == .blocked(reason: r.hint, preservedDraft: originalDraft))
        }
        // one that ended by itself is started again by the next message, so that message may go
        precondition(ChatSendRouter.macReadiness(for: .stopped).canCompose)
        let ready = ChatSendRouter.macReadiness(for: .ready)
        precondition(ready.canCompose && ChatSendRouter.decide(draft: originalDraft, canCompose: ready.canCompose, composeHint: ready.hint) == .send(text: originalDraft))
    }

    /// What waits in line while a phone's agent works, when that agent's last message did not run.
    private static func testFollowUps() {
        var line = FollowUps()
        line.messages = [QueuedMessage(text: "two"), QueuedMessage(text: "three")]
        precondition(line.next(busy: true) == nil)
        precondition(line.next(busy: false)?.text == "two")
        line.hold()
        precondition(line.next(busy: false) == nil && line.messages.count == 2, "nothing goes by itself and nothing is lost")
        line.putBack(["one"])
        precondition(line.messages.map(\.text) == ["one", "two", "three"], "words never sent go first")
        line.release()
        precondition(line.next(busy: false)?.text == "one", "a new choice lets them go")
        line.hold()
        precondition(line.takeAll().count == 3 && !line.held && line.messages.isEmpty, "another agent takes them, not the hold")
        line.hold()
        precondition(!line.held, "an empty line is not held, so a later message goes")
        line.putBack(["unsent"])
        precondition(line.next(busy: false) == nil, "put back, they wait for a choice")
        line.putBack(["unsent too"])
        precondition(line.messages.map(\.text) == ["unsent", "unsent too"], "one by one, they keep their order")
        line = FollowUps()
        line.take([QueuedMessage(text: "moved")], held: true)
        precondition(line.next(busy: false) == nil, "what waited for a choice in the other chat waits here too")
        line.release()
        line.take([QueuedMessage(text: "more")], held: false)
        precondition(line.next(busy: false)?.text == "moved" && line.messages.count == 2, "after a new choice they go, in order")
    }

    private static func testWhoAnswersTyping() {
        for shown in [true, false] { for chatGPT in [true, false] {
            precondition(ChatSendRouter.newChatEnds(shown: shown, chatGPT: chatGPT, accountChanged: false), "a new chat is every phone's")
        } }
        precondition(!ChatSendRouter.newChatEnds(shown: false, chatGPT: false, accountChanged: true), "one for a new account is not for the others")
        precondition(ChatSendRouter.newChatEnds(shown: true, chatGPT: false, accountChanged: true)
                     && ChatSendRouter.newChatEnds(shown: false, chatGPT: true, accountChanged: true))
        func typed(_ chatGPT: Bool, speech: Bool = true, models: Bool = true, turn: Bool = false) -> Bool {
            ChatSendRouter.usesTypedChat(chatGPT: chatGPT, speech: speech, voiceModels: models, typedTurn: turn)
        }
        precondition(!typed(true), "with a voice worker, what waits in line is the worker's")
        precondition(typed(true, speech: false) && typed(true, models: false) && typed(true, turn: true))
        precondition(!typed(false, speech: false), "only ChatGPT has a typed chat")
    }

    private static func testAllThreeMissionStartersMoreChoicesAndCustomIdea() throws {
        // Mirror the real open non-open-ended missions from Missions.swift across all 3 categories.
        let realMissions: [MissionStarterItem] = [
            // .apps (4)
            MissionStarterItem(id: "apps-camera", name: "A camera app", text: "Take, keep and show pictures.", brief: "Mission: A camera app", points: 450, kind: .apps),
            MissionStarterItem(id: "apps-messages", name: "A messages app", text: "Write and read messages.", brief: "Mission: A messages app", points: 400, kind: .apps),
            MissionStarterItem(id: "apps-maps", name: "Offline maps", text: "Maps kept on the phone.", brief: "Mission: Offline maps", points: 280, kind: .apps),
            MissionStarterItem(id: "apps-podcast", name: "A podcast app", text: "Follow shows and listen.", brief: "Mission: A podcast app", points: 250, kind: .apps),
            // .os (4)
            MissionStarterItem(id: "os-modem", name: "Phone Internet on Violet", text: "The modem.", brief: "Mission: Phone Internet on Violet", points: 800, kind: .os),
            MissionStarterItem(id: "os-smp", name: "All eight cores", text: "Use all eight cores.", brief: "Mission: All eight cores", points: 700, kind: .os),
            MissionStarterItem(id: "os-bt", name: "Bluetooth on Violet", text: "Headphones and keyboards.", brief: "Mission: Bluetooth on Violet", points: 650, kind: .os),
            MissionStarterItem(id: "os-phones", name: "Violet on more phones", text: "Bring it to more handsets.", brief: "Mission: Violet on more phones", points: 500, kind: .os),
            // .security (3)
            MissionStarterItem(id: "sec-vboot", name: "Verified boot on the handset", text: "Start only signed software.", brief: "Mission: Verified boot on the handset", points: 600, kind: .security),
            MissionStarterItem(id: "sec-crypt", name: "Encrypted storage", text: "Encrypted with your key.", brief: "Mission: Encrypted storage", points: 550, kind: .security),
            MissionStarterItem(id: "sec-policy", name: "Rules for what an app may do", text: "Checked by the system.", brief: "Mission: Rules for what an app may do", points: 450, kind: .security),
        ]

        // Every one of the 3 starters must return matching real Missions choices AND have "More choices".
        for kind in MissionStarterKind.allCases {
            let page1 = MissionStarterCatalog.page(for: kind, offset: 0, from: realMissions)
            precondition(!page1.choices.isEmpty, "Starter \(kind) must return matching missions")
            precondition(page1.choices.allSatisfy { $0.kind == kind }, "Starter \(kind) must only return matching kind")
            precondition(page1.hasMore, "Starter \(kind) must offer More choices")

            let page2 = MissionStarterCatalog.page(for: kind, offset: page1.nextOffset, from: realMissions)
            precondition(!page2.choices.isEmpty)
            precondition(page2.choices != page1.choices, "More choices must rotate to additional missions for \(kind)")

            // Selecting a choice populates the draft with its brief, ready to send.
            let first = page1.choices[0]
            let applied = MissionStarterCatalog.applySelection(first, currentDraft: "", lastSuggestedDraft: nil)
            precondition(applied.draft == first.brief && applied.lastSuggested == first.brief)
            precondition(ChatSendRouter.decide(draft: applied.draft, canCompose: true, composeHint: "") == .send(text: first.brief))

            // "My own idea" clears an auto-filled suggestion, but preserves user-typed custom text.
            let cleared = MissionStarterCatalog.applyCustomIdea(currentDraft: applied.draft, lastSuggestedDraft: applied.lastSuggested)
            precondition(cleared.isEmpty)
            let customKept = MissionStarterCatalog.applyCustomIdea(currentDraft: "My custom weather widget", lastSuggestedDraft: applied.lastSuggested)
            precondition(customKept == "My custom weather widget")
        }
    }

    private static func testSharedNanoServerTransient429Policy() throws {
        // 200 with valid payload -> ready
        precondition(NanoProbePolicy.classify(statusCode: 200, validPayload: true, errorDetail: nil, attempt: 0) == .ready)
        // 200 with invalid payload -> failed
        if case .failed = NanoProbePolicy.classify(statusCode: 200, validPayload: false, errorDetail: nil, attempt: 0) {
            // ok
        } else {
            fatalError("Expected invalid 200 payload to fail")
        }
        // HTTP 429 on early attempts -> retryBusy with bounded backoff (NEVER tears down server!)
        for attempt in 0..<NanoProbePolicy.maxBusyRetries {
            if case .retryBusy(let delay) = NanoProbePolicy.classify(statusCode: 429, validPayload: false, errorDetail: "busy", attempt: attempt) {
                precondition(delay >= 0.4 && delay <= 3.0)
            } else {
                fatalError("Expected retryBusy on 429 attempt \(attempt)")
            }
        }
        // HTTP 429 after retries exhausted -> busyButHealthy (NEVER fails or tears down shared NanoServer!)
        precondition(
            NanoProbePolicy.classify(statusCode: 429, validPayload: false, errorDetail: "Too Many Requests", attempt: NanoProbePolicy.maxBusyRetries)
                == .busyButHealthy
        )
        // HTTP 500 -> failed
        precondition(
            NanoProbePolicy.classify(statusCode: 500, validPayload: false, errorDetail: "boom", attempt: 0)
                == .failed("HTTP 500: boom")
        )
    }

    private static func testMacChatProposalSuppressionPolicy() throws {
        let replyWithBuild = """
        I built and installed Tally on your emulator and launched it.
        BUILD: Tally | A simple tap counter with reset.
        """

        // 1. No tools invoked: proposal is preserved and BUILD line is stripped from message text.
        let normal = MacChatProposalPolicy.split(replyWithBuild, invokedTools: [])
        precondition(normal.text == "I built and installed Tally on your emulator and launched it.")
        precondition(normal.proposal?.title == "Tally")
        precondition(normal.proposal?.brief == "A simple tap counter with reset.")

        // 2. Read-only / inspection tools only: proposal is still preserved.
        let readOnly = MacChatProposalPolicy.split(
            replyWithBuild,
            invokedTools: ["emulator_status", "emulator_screenshot", "emulator_apps_list", "emulator_ui_tree"]
        )
        precondition(readOnly.proposal?.title == "Tally")
        precondition(readOnly.text == "I built and installed Tally on your emulator and launched it.")

        // 3. Every build/install/hotswap/OS-patch tool suppresses ProposalCard while still stripping BUILD markup.
        for tool in [
            "emulator_apps_build",
            "emulator_apps_install",
            "emulator_os_build_app",
            "emulator_apps_hotswap",
            "emulator_hotswap",
            "emulator_os_initfs_patch",
            "emulator_os_patch_initfs",
            "emulator_os_apply",
            "  EMULATOR_APPS_INSTALL  ",
        ] {
            precondition(MacChatProposalPolicy.shouldSuppressProposal(forInvokedTools: [tool]), "Expected \(tool) to suppress proposal")
            let filtered = MacChatProposalPolicy.split(replyWithBuild, invokedTools: ["emulator_status", tool])
            precondition(filtered.proposal == nil, "Expected nil proposal when \(tool) ran in the turn")
            precondition(filtered.text == "I built and installed Tally on your emulator and launched it.")
        }

        // 4. Explicit suppressProposal flag also strips BUILD and PLAN lines and returns nil proposal.
        let withPlanAndBuild = "Done!\nPLAN: Build | Install | Verify\nbuild: Notes | Quick notes."
        let suppressed = MacChatProposalPolicy.split(withPlanAndBuild, suppressProposal: true)
        precondition(suppressed.text == "Done!")
        precondition(suppressed.proposal == nil)
    }

    /// Streamed words reach the window once per interval, however many arrive; the whole message drops the flush owed.
    private static func testStreamCoalescer() {
        var flush = StreamCoalescer()
        precondition(!flush.pending)
        // the first words ask for one flush; the hundred that follow ride on it
        precondition(flush.changed(), "The first words must schedule a flush")
        for _ in 0..<100 { precondition(!flush.changed(), "Words arriving before the flush must not schedule another") }
        precondition(flush.fire(), "The flush has words to publish")
        precondition(!flush.pending)
        // a timer left over fires with nothing to publish
        precondition(!flush.fire(), "A second fire has nothing to publish")
        // words after a flush schedule the next one
        precondition(flush.changed())
        // the message arrived whole and was published at once: the flush still owed publishes nothing
        flush.finish()
        precondition(!flush.fire(), "A flush owed for a finished message must not publish stale words")
        // and the next message streams again
        precondition(flush.changed())
        precondition(StreamCoalescer.interval > 0 && StreamCoalescer.interval <= 0.1, "Streaming must stay at ten or more updates a second")
    }

    /// A long chat is drawn from its latest items, whatever its length; a short one whole.
    private static func testChatWindow() {
        // a chat that fits in a page, or runs a few items over, is drawn whole
        for count in [0, 1, 40, 59] { precondition(ChatWindow.start(count: count, pages: 1) == 0, "\(count) items must be drawn whole") }
        // a long one from its latest items: never more than a page and a step, never less than a page
        for count in 60...600 {
            let drawn = count - ChatWindow.start(count: count, pages: 1)
            precondition(drawn >= ChatWindow.page && drawn < ChatWindow.page + ChatWindow.step, "\(count) items drew \(drawn)")
        }
        // the owner's day: 203 items, 43 of them drawn
        precondition(ChatWindow.start(count: 203, pages: 1) == 160)
        // rows leave the top in groups as new items arrive, not one for each
        precondition(ChatWindow.start(count: 204, pages: 1) == 160 && ChatWindow.start(count: 219, pages: 1) == 160)
        precondition(ChatWindow.start(count: 220, pages: 1) == 180)
        // each "Show earlier" draws a page more, down to the first item
        precondition(ChatWindow.start(count: 203, pages: 2) == 120)
        precondition(ChatWindow.start(count: 203, pages: 5) == 0 && ChatWindow.start(count: 203, pages: 99) == 0)
        precondition(ChatWindow.start(count: 203, pages: 0) == 160, "No pages means the first page")
        // read back up, the first item drawn stays while items arrive: nothing being read leaves
        precondition(ChatWindow.first(held: nil, count: 79) == 20 && ChatWindow.first(held: nil, count: 80) == 40)
        precondition(ChatWindow.first(held: 20, count: 80) == 20 && ChatWindow.first(held: 20, count: 400) == 20)
        // a chat drawn whole when the reader went up stays whole
        precondition(ChatWindow.first(held: 0, count: 60) == 0)
        // what is held is never past the latest page (a chat that was cleared and began again)
        precondition(ChatWindow.first(held: 160, count: 12) == 0 && ChatWindow.first(held: -3, count: 203) == 0)
        // "Show earlier" draws a page more above what is held, down to the first item
        precondition(ChatWindow.earlier(than: 160) == 120 && ChatWindow.earlier(than: 20) == 0)
        // back at the end nothing is held: the latest page again, however far up the reader had gone
        precondition(ChatWindow.first(held: nil, count: 203) == 160)
        // going to an earlier chapter draws it and everything after it
        for index in [0, 1, 39, 100, 159, 160, 202] {
            let pages = ChatWindow.pages(toShow: index, count: 203)
            precondition(ChatWindow.start(count: 203, pages: pages) <= index, "Item \(index) must be drawn with \(pages) pages")
            precondition(pages == 1 || ChatWindow.start(count: 203, pages: pages - 1) > index, "No more pages than needed for \(index)")
        }
        precondition(ChatWindow.pages(toShow: 500, count: 203) == 1)
    }
}
