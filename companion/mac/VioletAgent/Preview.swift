// `--preview SCREEN`: the window with made-up data, to try and photograph without a phone. Nothing here reaches a
// phone or an agent; sending gets a made-up reply, voice chat speaks it. With `--snapshot DIR --snapshot-screens
// a,b,c` it visits each screen and writes it as a PNG.
import SwiftUI

enum PreviewScreen: String, CaseIterable {
    case unpaired, home, working, done, pair, builder, built, chat, phone, missions, mission, pairing, apps, menus, models, buy

    static var requested: PreviewScreen? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--preview") else { return nil }
        return i + 1 < args.count ? PreviewScreen(rawValue: args[i + 1]) ?? .working : .working
    }
}

struct PreviewRoot: View {
    let host: HostModel
    let first: PreviewScreen
    @State private var screen: PreviewScreen?
    @State private var draft = ""
    @State private var state = PreviewRoot.working
    @State private var model = "codex"
    // the current chat began an hour ago; what the agent built before that stays in Builders
    @StateObject private var chats = ChatStore(preview: PreviewRoot.oldChats, since: Date().addingTimeInterval(-3600))
    @State private var addingModel = false

    private var shown: PreviewScreen { screen ?? first }

    var body: some View {
        ZStack {
            switch shown {
            case .unpaired, .pairing, .buy:
                AgentShell(state: AgentWindow.unpaired, actions: ConversationActions(), chats: ChatStore(preview: []),
                           draft: $draft, phone: nil, pair: { screen = .pair },
                           start: shown == .buy ? .buyViolet : .current,
                           startTab: shown == .pairing ? .phone : .agent,
                           showBuyVioletOverride: true) { EmptyView() }
            case .menus:
                MenusPreview()
            case .pair:
                AgentShell(state: AgentWindow.unpaired, actions: ConversationActions(), chats: ChatStore(preview: []),
                           draft: $draft, phone: nil, pair: {}, showBuyVioletOverride: true) { EmptyView() }
                Color.black.opacity(0.08).ignoresSafeArea()
                PairSheet(host: host, close: { screen = .unpaired }, preview: true)
                    .clipShape(RoundedRectangle(cornerRadius: Violet.card, style: .continuous))
            default:
                AgentShell(state: withModels(state), actions: actions, chats: chats, draft: $draft,
                           phone: SidebarPhone(name: "Violet phone", online: true, state: shown == .working ? "building" : "here",
                                               working: shown == .working),
                           pair: {}, start: start, startTab: shown == .phone ? .phone : .agent,
                           showBuyVioletOverride: false) {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach([("Connection", "Direct, on this Wi-Fi"), ("System", "AArch64"), ("On this Mac", "2 models running"), ("ChatGPT", "Signed in")], id: \.0) { row in
                            HStack { Text(row.0).foregroundStyle(Violet.inkSoft); Spacer(); Text(row.1) }.font(Violet.text(13.5))
                        }
                    }
                    .padding(18)
                    .frame(maxWidth: 440, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: Violet.card, style: .continuous).fill(Violet.raised))
                    .padding(.top, 10)
                }
                .sheet(isPresented: $addingModel) {
                    VStack(alignment: .leading, spacing: 14) {
                        Text("Add a model").font(Violet.display(28))
                        Text("In the app this lists the models to download or import on this Mac, and ChatGPT sign-in.")
                            .font(Violet.text(13.5)).foregroundStyle(Violet.inkSoft)
                        HStack { Spacer(); Button("Done") { addingModel = false }.buttonStyle(Pill(kind: .dark)) }
                    }
                    .padding(24).frame(width: 520).background(Violet.ground)
                }
            }
        }
        .id(shown)
        .frame(minWidth: 760, minHeight: 560)
        .ignoresSafeArea()
        .onAppear { state = Self.state(for: first); if first == .mission { chats.takeOn("A camera app") } }
        .onReceive(NotificationCenter.default.publisher(for: Snapshot.show)) { note in
            guard let name = note.object as? String, let s = PreviewScreen(rawValue: name) else { return }
            state = Self.state(for: s)
            if s == .mission { chats.takeOn("A camera app") }
            screen = s
        }
    }

    private var start: AgentPlace {
        switch shown {
        case .builder: return .builder("4")
        case .built: return .builder("8")
        case .chat: return .chat(Self.oldChats[0].id)
        case .missions: return .missions
        case .apps: return .apps
        case .models: return .settings
        default: return .current
        }
    }

    private static func state(for s: PreviewScreen) -> ConversationState {
        switch s {
        case .home: return ready
        case .done: return done
        case .mission: return mission
        default: return working
        }
    }

    private func withModels(_ s: ConversationState) -> ConversationState {
        var s = s
        let hasBro = BroAgent.hasPairToken()
        let effectiveModel = (model == "bro" && !hasBro) ? "local" : model
        var choices = [
            ModelChoice(id: "local", name: "Violet", line: "Inkling 2 Mini on this Mac. Private and quick; no account.", selected: effectiveModel == "local"),
            ModelChoice(id: "codex", name: "ChatGPT", line: "Answers on your ChatGPT plan.", selected: effectiveModel == "codex"),
        ]
        if hasBro {
            choices.append(
                ModelChoice(id: "bro", name: "Bro", line: "The Pixel Voice server on this Mac: audio straight through, no local model.", selected: effectiveModel == "bro")
            )
        }
        s.models = choices
        return s
    }

    /// In the preview, sending adds your message and a made-up reply, so the motion can be tried.
    private var actions: ConversationActions {
        var a = ConversationActions()
        let send: (String) -> Void = { text in
            state.items.append(ConversationItem(id: UUID().uuidString, at: Date(), kind: .message(user: true, text: text, linkURL: nil, linkLabel: nil)))
            state.live = LiveRun(detail: "Thinking", started: Date(), steps: [])
            if let m = Mission.all.first(where: { text.hasPrefix("Mission: \($0.name).") }) {
                Task { @MainActor in await takeOn(m) }
                return
            }
            // a real answer from ChatGPT on this Mac when it can (not while photographing)
            if Snapshot.directory == nil && MacChat.available && !CommandLine.arguments.contains("--offline-preview") {
                Task { @MainActor in
                    _ = await chatGPT(text)
                    if !state.queued.isEmpty { _ = actions.send(state.queued.removeFirst().text) }
                }
                return
            }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1.4))
                state.live = nil
                await say(Self.answer(to: text))
                // what waited in line goes now
                if !state.queued.isEmpty {
                    let next = state.queued.removeFirst()
                    _ = actions.send(next.text)
                }
            }
        }
        a.send = { send($0); return true }
        a.queue = { text in
            if state.live != nil || state.streaming != nil { state.queued.append(QueuedMessage(text: text)) } else { send(text) }
        }
        // the preview's builds are made up, step by step
        a.build = { title, _ in Task { @MainActor in await runBuild(title: title) } }
        a.startAppMission = { mission in
            state.items.append(ConversationItem(id: UUID().uuidString, at: Date(),
                kind: .message(user: true, text: mission.request, linkURL: nil, linkLabel: nil)))
            Task { @MainActor in await runBuild(title: mission.appTitle) }
            return true
        }
        a.retryBuild = { id in
            guard let card = build(id) else { return false }
            state.items.removeAll { $0.id == id }
            Task { @MainActor in await runBuild(title: card.title) }
            return true
        }
        a.stopBuild = { id in
            update(id) { $0.status = .stopped; $0.canStop = false; $0.detail = "Stopped. Try again when you like."; $0.retryLabel = "try again" }
        }
        a.approve = { id, _ in state.items.removeAll { $0.id == id } }
        a.deny = { id in state.items.removeAll { $0.id == id } }
        a.pickModel = { picked in
            model = (picked == "bro" && !BroAgent.hasPairToken()) ? "local" : picked
        }
        a.addModel = { addingModel = true }
        // the made-up reply that was running belongs to the old chat: the new one starts empty
        a.newChat = { state.streaming = nil; state.live = nil; state.queued = [] }
        a.sendNow = { id in state.queued.removeAll { $0.id == id } }
        a.removeQueued = { id in state.queued.removeAll { $0.id == id } }
        return a
    }

    /// A made-up answer that at least follows what you said; nothing in the preview reaches an agent.
    static func answer(to text: String) -> String {
        let said = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = said.lowercased()
        if lower.hasPrefix("help me create a new app") { return "What would you like your app to do?" }
        let quoted = said.count > 70 ? String(said.prefix(68)) + "…" : said
        if ["make", "build", "app", "game"].contains(where: lower.contains) {
            return "I’d start with one screen for “\(quoted)”, then build it for your phone and put it on Home. This is the preview, so nothing is built; paired with your phone, I would make it now."
        }
        if ["hello", "hi ", "hey"].contains(where: { lower.hasPrefix($0) || lower == $0.trimmingCharacters(in: .whitespaces) }) {
            return "Hi. I can hear you. In this preview no agent is behind me, so my answers are made up, but the talk works as it will with your phone."
        }
        return "You said “\(quoted)”. This preview has no agent behind it, so this answer is made up; with your phone paired, Violet answers here and says it aloud."
    }

    /// ChatGPT's answer, streamed into the conversation as it comes, then settled in place.
    @MainActor private func chatGPT(_ text: String) async -> String {
        await withCheckedContinuation { done in
            MacChat.shared.ask(text) { partial, final, _ in
                if let partial {
                    state.live = nil
                    state.streaming = partial
                } else {
                    let (reply, proposal) = MacChat.split(final ?? "")
                    let id = UUID().uuidString
                    state.live = nil
                    state.settledID = id
                    state.streaming = nil
                    if !reply.isEmpty {
                        state.items.append(ConversationItem(id: id, at: Date(), kind: .message(user: false, text: reply, linkURL: nil, linkLabel: nil)))
                    }
                    if let proposal {
                        state.items.append(ConversationItem(id: id + "-build", at: Date(), kind: .proposal(title: proposal.title, brief: proposal.brief)))
                    }
                    done.resume(returning: reply)
                }
            }
        }
    }

    /// The made-up reply, word by word, then settled in place.
    @MainActor private func say(_ reply: String) async {
        var shown = ""
        for word in reply.split(separator: " ") {
            shown += (shown.isEmpty ? "" : " ") + word
            state.streaming = shown
            try? await Task.sleep(for: .milliseconds(55))
        }
        let id = UUID().uuidString
        state.settledID = id
        state.streaming = nil
        state.items.append(ConversationItem(id: id, at: Date(), kind: .message(user: false, text: reply, linkURL: nil, linkLabel: nil)))
    }

    private func update(_ id: String, _ change: (inout BuildCardState) -> Void) {
        guard let i = state.items.firstIndex(where: { $0.id == id }), case .build(var b) = state.items[i].kind else { return }
        change(&b)
        state.items[i] = ConversationItem(id: id, at: state.items[i].at, kind: .build(b))
    }

    private func build(_ id: String) -> BuildCardState? {
        if let item = state.items.first(where: { $0.id == id }), case .build(let b) = item.kind { return b }
        return nil
    }

    /// A mission taken on in the preview: an app is planned, built step by step and comes up on the phone; the
    /// others get a plan and the prompt.
    @MainActor private func takeOn(_ m: Mission) async {
        let real = Snapshot.directory == nil && MacChat.available && !CommandLine.arguments.contains("--offline-preview")
        if real {
            // ChatGPT answers the mission itself; the build that follows is made up (no phone builds in the preview)
            // (the build itself starts from the shell's Build: a made-up one here)
            _ = await chatGPT(m.brief + " Answer in two or three sentences: what you will make, then that you start now. No BUILD line: it is already building.")
            return
        }
        try? await Task.sleep(for: .seconds(1.2))
        state.live = nil
        guard m.kind == .apps else {
            await say("Here is the plan for \(m.name.prefix(1).lowercased() + m.name.dropFirst()): read how the board brings it up today, write the driver as its own service, and prove it on the handset with one test. The prompt for Claude or Codex is in the mission; when the change is merged, the \(m.points) points are yours.")
            return
        }
        var title = m.name
        for p in ["A ", "An "] where title.hasPrefix(p) { title = String(title.dropFirst(p.count)) }
        if title.hasSuffix(" app") { title = String(title.dropLast(4)) }
        if m.name == "Whatever you want on it" { title = "Your app" }
        title = title.prefix(1).uppercased() + title.dropFirst()
        await say("Taking it on. Nothing in the store does this yet, so I’m making \(title): \(m.text.prefix(1).lowercased() + m.text.dropFirst()) Watch it come up on your phone.")
    }

    private static func appTitle(_ m: Mission) -> String {
        var title = m.name
        for p in ["A ", "An "] where title.hasPrefix(p) { title = String(title.dropFirst(p.count)) }
        if title.hasSuffix(" app") { title = String(title.dropLast(4)) }
        if m.name == "Whatever you want on it" { title = "Your app" }
        return title.prefix(1).uppercased() + title.dropFirst()
    }

    /// What a builder writes for a small Violet app (made up, for the preview).
    static func sampleSource(_ title: String) -> String {
        """
        //! \(title): one screen for the Violet phone.
        use violet::{App, Canvas, Color, Touch, Ui};

        struct \(title.filter { $0.isLetter }) {
            count: u32,
            pressed: bool,
        }

        impl App for \(title.filter { $0.isLetter }) {
            fn name(&self) -> &str { "\(title)" }

            fn touch(&mut self, t: Touch) {
                match t {
                    Touch::Down(_) => self.pressed = true,
                    Touch::Up(_) => {
                        self.pressed = false;
                        self.count += 1;
                    }
                    Touch::Hold(_) => self.count = self.count.saturating_sub(1),
                }
            }

            fn draw(&self, c: &mut Canvas, ui: &Ui) {
                c.fill(Color::GROUND);
                c.title(ui, "\(title)");
                let size = if self.pressed { 220.0 } else { 200.0 };
                c.number(ui, self.count, size, c.center());
                c.caption(ui, "Tap to add, hold to take away", c.bottom(120.0));
            }
        }

        fn main() {
            violet::run(\(title.filter { $0.isLetter }) { count: 0, pressed: false });
        }
        """
    }

    /// A made-up build of the mission's app, step by step, until it is on the phone.
    @MainActor private func runBuild(title: String) async {
        let id = UUID().uuidString
        let started = Date()
        state.items.append(ConversationItem(id: id, at: Date(), kind: .build(BuildCardState(
            title: title, status: .running, position: 1, detail: "Looking in the store", steps: [], seconds: nil,
            started: started, canStop: true))))
        let stages: [(String, String?)] = [("Looking in the store", nil), ("Writing it", "Looked in the store: nothing like it"),
                                           ("Building it", "Wrote it: 286 lines of Rust"), ("Putting it on your phone", "Built it in 8s")]
        for (i, stage) in stages.enumerated() {
            guard build(id)?.status == .running else { return }
            update(id) { b in
                b.position = Double(i + 1)
                b.detail = stage.0
                if let done = stage.1 { b.steps.append(done) }
            }
            if i == 1 {
                // the source arrives line by line, as a builder writes it
                let lines = Self.sampleSource(title).split(separator: "\n", omittingEmptySubsequences: false)
                for n in 1...lines.count {
                    guard build(id)?.status == .running else { return }
                    update(id) { $0.code = "// src/main.rs\n" + lines.prefix(n).joined(separator: "\n") }
                    try? await Task.sleep(for: .milliseconds(90))
                }
            } else {
                try? await Task.sleep(for: .seconds(1.8))
            }
        }
        guard build(id)?.status == .running else { return }
        update(id) { b in
            b.status = .done; b.position = 4; b.detail = ""; b.canStop = false
            b.steps.append("On your phone in 2s"); b.seconds = Date().timeIntervalSince(started)
        }
        try? await Task.sleep(for: .seconds(0.8))
        let points = Mission.all.first { $0.appTitle == title }.map { " and the \($0.points) points are yours" } ?? ""
        await say("\(title) is on your phone, with its own tile on Home. Try it; when you like it, share it to the store\(points).")
    }

    static var ready: ConversationState {
        var s = ConversationState()
        s.phoneName = "Violet phone"
        s.online = true
        s.canCompose = true
        s.chatGPT = true
        s.items = history
        return s
    }

    /// what the agent built before this chat: not in the chat, still in Builders
    static var history: [ConversationItem] {
        [ConversationItem(id: "8", at: Date().addingTimeInterval(-86400), kind: .build(BuildCardState(
            title: "Moon lander", status: .done, position: 4, detail: "",
            steps: ["Wrote it: 340 lines of Rust", "Built it in 11s"], seconds: 52, started: nil, file: URL(fileURLWithPath: "/tmp/moonlander")))),
         ConversationItem(id: "9", at: Date().addingTimeInterval(-3 * 86400), kind: .build(BuildCardState(
            title: "Habit tracker", status: .failed, position: 3, detail: "The build stopped: a missing font. Try again and I’ll use the system one.",
            steps: ["Wrote it: 180 lines of Python"], seconds: 31, started: nil, retryLabel: "try again")))]
    }

    static func at(_ seconds: Double) -> Date { Date().addingTimeInterval(-400 + seconds) }

    static let oldChats: [ChatRecord] = [
        ChatRecord(id: UUID(), title: "A moon lander with real gravity", started: Date().addingTimeInterval(-86400), ended: Date().addingTimeInterval(-86000), lines: [
            SavedLine(user: true, text: "Make me a moon lander with real gravity"),
            SavedLine(user: false, text: "It’s on your phone: tilt to steer, hold to burn. The moon pulls at 1.62 m/s², as it does."),
            SavedLine(user: true, text: "Make the fuel run out faster"),
            SavedLine(user: false, text: "Done. You now have twelve seconds of burn; the gauge turns orange at three."),
        ]),
        ChatRecord(id: UUID(), title: "Habit tracker colours", started: Date().addingTimeInterval(-3 * 86400), ended: Date().addingTimeInterval(-3 * 86400 + 600), lines: [
            SavedLine(user: true, text: "Can the habit tracker use softer colours?"),
            SavedLine(user: false, text: "It uses three greys now, and one orange for today."),
        ]),
        ChatRecord(id: UUID(), title: "What can my phone run", started: Date().addingTimeInterval(-6 * 86400), ended: Date().addingTimeInterval(-6 * 86400 + 300), lines: [
            SavedLine(user: true, text: "What can my phone run?"),
            SavedLine(user: false, text: "Rust and Python apps, with the screen, touch, sound and the network. I build them on this Mac."),
        ]),
    ]

    /// Mid-way: a build running, a yes it needs, a reply being written, a follow-up waiting.
    static var working: ConversationState {
        var s = ready
        s.items = [
            ConversationItem(id: "1", at: at(0), kind: .message(user: true, text: "Make me a scorekeeper for two teams", linkURL: nil, linkLabel: nil)),
            ConversationItem(id: "2", at: at(2), kind: .message(user: false, text: "Nothing in the store fits, so I’m making one: two big numbers, a tap adds a point, a long press takes one away.", linkURL: nil, linkLabel: nil)),
            ConversationItem(id: "3", at: at(3), kind: .run(seconds: 6, steps: ["Looked in the store", "Planned one screen with two scores"], stopped: false)),
            ConversationItem(id: "4", at: at(10), kind: .build(BuildCardState(
                title: "Scorekeeper", status: .running, position: 3, detail: "Building it for your phone",
                steps: ["Looked in the store", "Wrote it: 212 lines of Rust"],
                seconds: nil, started: Date().addingTimeInterval(-19), canStop: true, code: sampleSource("Scorekeeper")))),
            ConversationItem(id: "5", at: at(20), kind: .approval(ApprovalState(
                title: "Share Scorekeeper to the store?",
                detail: "It becomes a public repository on your GitHub, tagged for the Violet store. Anyone can install it.",
                reason: ""))),
            ConversationItem(id: "8", at: Date().addingTimeInterval(-86400), kind: .build(BuildCardState(
                title: "Moon lander", status: .done, position: 4, detail: "",
                steps: ["Wrote it: 340 lines of Rust", "Built it in 11s"], seconds: 52, started: nil, file: URL(fileURLWithPath: "/tmp/moonlander")))),
            ConversationItem(id: "9", at: Date().addingTimeInterval(-3 * 86400), kind: .build(BuildCardState(
                title: "Habit tracker", status: .failed, position: 3, detail: "The build stopped: a missing font. Try again and I’ll use the system one.",
                steps: ["Wrote it: 180 lines of Python"], seconds: 31, started: nil, retryLabel: "try again"))),
        ]
        s.streaming = "While it builds: the scores are kept on the phone, so a game survives"
        s.queued = [QueuedMessage(text: "Make the numbers bigger too")]
        return s
    }

    /// A mission taken on: the camera app half built, coming up on the phone.
    static var mission: ConversationState {
        var s = ready
        let m = Mission.named("A camera app")!
        s.items = history + [
            ConversationItem(id: "m1", at: Date().addingTimeInterval(-40), kind: .message(user: true, text: m.brief, linkURL: nil, linkLabel: nil)),
            ConversationItem(id: "m2", at: Date().addingTimeInterval(-38), kind: .message(user: false, text: "Taking it on. Nothing in the store does this yet, so I’m making Camera: an app to take, keep and show pictures. Watch it come up on your phone.", linkURL: nil, linkLabel: nil)),
            ConversationItem(id: "m3", at: Date().addingTimeInterval(-30), kind: .build(BuildCardState(
                title: "Camera", status: .running, position: 2, detail: "Writing it",
                steps: ["Looked in the store: nothing like it"], seconds: nil, started: Date().addingTimeInterval(-30), canStop: true))),
        ]
        return s
    }

    /// Done: built, on the phone, and the ring at rest beside the last reply.
    static var done: ConversationState {
        var s = ready
        s.items = history + [
            ConversationItem(id: "1", at: at(0), kind: .message(user: true, text: "Make me a scorekeeper for two teams", linkURL: nil, linkLabel: nil)),
            ConversationItem(id: "2", at: at(2), kind: .message(user: false, text: "Nothing in the store fits, so I’m making one: two big numbers, a tap adds a point, a long press takes one away.", linkURL: nil, linkLabel: nil)),
            ConversationItem(id: "4", at: at(10), kind: .build(BuildCardState(
                title: "Scorekeeper", status: .done, position: 4, detail: "",
                steps: ["Looked in the store", "Wrote it: 212 lines of Rust", "Built it in 9s"],
                seconds: 48, started: nil))),
            ConversationItem(id: "6", at: at(60), kind: .message(user: false, text: "It’s on your phone. Tap a side to score; hold to take a point back. Want team names?", linkURL: nil, linkLabel: nil)),
        ]
        return s
    }
}


/// `--preview menus`: the composer's two menus drawn in place, as their popovers show them, to look at and photograph.
private struct MenusPreview: View {
    @State private var folded = false
    @State private var effort = "high"
    @State private var model = "gpt-6.2-sol"
    private let names: [(String, String, String)] = [
        ("gpt-6.2-sol", "GPT-6.2 Sol", "Fast, go-to model for coding and everyday work."),
        ("gpt-6.2-astra", "GPT-6.2 Astra", "Our most capable model for complex coding and professional work."),
        ("gpt-6.1-terra", "GPT-6.1 Terra", "Efficient model that excels at visual understanding and computer use."),
        ("gpt-6.1-sol", "GPT-6.1 Sol", "Previous generation model for coding and everyday work."),
        ("gpt-6-astra", "GPT-6 Astra", "Previous generation model for complex coding and professional work."),
        ("gpt-6-sol", "GPT-6 Sol", "Legacy model for coding and everyday work."),
        ("gpt-6-luna", "GPT-6 Luna", "Fast and affordable model for easier tasks."),
        ("gpt-5.6-luna", "GPT-5.6 Luna", "Legacy fast model for simpler tasks."),
    ]

    private var providers: [ModelChoice] {
        var list = [
            ModelChoice(id: "local", name: "Violet", line: "On this Mac. Private, no account."),
            ModelChoice(id: "codex", name: "ChatGPT", line: "Answers on your ChatGPT plan.", selected: true),
        ]
        if BroAgent.hasPairToken() {
            list.append(ModelChoice(id: "bro", name: "Bro", line: "The Pixel Voice server on this Mac."))
        }
        return list
    }

    var body: some View {
        let providers = self.providers
        let options = ModelOptions(models: names.map { ModelChoice(id: $0.0, name: $0.1, line: $0.2, selected: $0.0 == model, unavailable: $0.0 == "gpt-5.6-luna") },
                                   keyLabel: names.first { $0.0 == model }.map { CatalogModel.displayName($0.1) },
                                   notes: [ModelDecision.buildsNote], status: "Last checked 9:41 AM.", refresh: {}, pick: { model = $0 })
        let thinking = ThinkingChoice(levels: ModelEffort.known.map { .init(id: $0, name: ModelEffort.name($0), line: ModelEffort.line($0)) },
                                      selected: effort, pick: { effort = $0 })
        VStack(spacing: 28) {
            HStack(alignment: .bottom, spacing: 40) {
                panel { ModelMenu(models: providers, choices: options, inChat: true, pick: { _ in }, folded: $folded) }
                panel { ThinkingMenu(thinking: thinking) }
            }
            // the key back to the latest, while the agent works and once it is done
            HStack(spacing: 24) {
                BackToLatestKey(working: true) {}
                BackToLatestKey(working: false) {}
            }
            // the composer's row, as it reads under them
            HStack(spacing: 6) {
                Spacer()
                ModelPill(models: providers, choices: options, pick: { _ in })
                ThinkingKey(thinking: thinking)
                Image(systemName: "mic").frame(width: 32, height: 32).foregroundStyle(Violet.inkSoft)
                    .background(Violet.round.fill(Violet.fill))
            }
            .padding(10)
            .frame(width: 620)
            .background(RoundedRectangle(cornerRadius: Violet.composer, style: .continuous).fill(Violet.raised))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Violet.ground)
    }

    /// a popover's face: the system draws it near white, with a soft edge
    private func panel<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        content()
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(nsColor: .windowBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.black.opacity(0.08), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.12), radius: 18, y: 8)
    }
}
