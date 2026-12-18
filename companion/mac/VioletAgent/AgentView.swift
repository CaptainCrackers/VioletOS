// The conversation with your agent. Home is the ring and a greeting with the composer in the middle; the first
// message sends the composer gliding to the bottom as the conversation opens. Everything the agent says sits on the
// composer's text edge, and your messages end on its right edge. The agent's ring stays: it stands at the right of
// its latest reply, thinks and speaks there, and glides down to the next one. In voice chat it rises above the
// composer as the face of the conversation. Every move is a spring from where things are.
import AppKit
import AVFoundation
import SwiftUI

struct AgentScreen: View {
    let state: ConversationState
    let actions: ConversationActions
    /// what is being written: held, not observed, so a keystroke redraws the composer and not the conversation
    let draft: DraftStore
    var newChat: (() -> Void)? = nil
    /// take a mission on: a chat starts with it
    var takeOn: (Mission) -> Void = { _ in }

    var composerFocusRequest = 0
    /// the paired phones, for a build's card to say where its app is
    var phones: [PairedPhone] = []

    /// what the rows' keys do, as it stands now (the rows hold it and are compared without it)
    @State private var hands = RowHands()
    /// the first item drawn while you read back up a long chat: it stays, so nothing you are reading leaves when a
    /// new item arrives (nil: at the end, where the chat is drawn from its latest page)
    @State private var top: Int?
    /// folds the chat back to its latest page, a moment after you are back at its end
    @State private var folding: DispatchWorkItem?
    @Namespace private var space
    @FocusState private var focused: Bool
    @State private var lastSuggestedDraft: String?
    @State private var suggestedMissionKind: MissionStarterKind?
    @State private var missionOffset = 0
    @State private var sendFeedback: String?
    @State private var revealed: String?
    @StateObject private var dictation = Dictation()
    @StateObject private var voice = VoiceChat()
    /// the agent's one ring: thinking, speaking and resting are the same ring
    @State private var presence = RingEngine()
    @State private var dictationBase = ""
    /// said in voice chat when nothing could answer: it goes back to the composer
    @State private var handedBack: String?
    @State private var files: [URL] = []
    @Environment(\.ringPlace) private var ringPlace
    /// whether the end of the conversation is in view; when it is not, a key brings it back
    @State private var atEnd = true

    private var home: Bool { state.items.isEmpty && state.streaming == nil && state.live == nil }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if home {
                    homeView(width: geo.size.width, height: geo.size.height).transition(.opacity)
                } else {
                    threadView(width: geo.size.width).transition(.opacity)
                }
            }
            .animation(Violet.glide, value: home)
        }
        .background(Violet.ground)
        .onAppear {
            focused = true
            voice.send = { actions.send($0) }
            voice.handBack = { handedBack = $0 }
            if PreviewScreen.requested != nil {
                let args = CommandLine.arguments
                if args.contains("--voice") { voice.pretend() }
                if let i = args.firstIndex(of: "--voice-say"), i + 1 < args.count { voice.rehearse(args[i + 1]) }
            }
        }
        .defaultFocus($focused, true)
        .onChange(of: state.canCompose) { _, ready in
            if ready {
                sendFeedback = nil
                if home && !voice.on {
                    DispatchQueue.main.async { focused = true }
                }
            }
        }
        .onChange(of: composerFocusRequest) { _, _ in focused = true }
        .onChange(of: dictation.text) { _, said in
            guard dictation.listening || !said.isEmpty else { return }
            draft.text = dictationBase.isEmpty ? said : dictationBase + " " + said
        }
        // each sentence goes to whoever answers when it is said
        .onChange(of: voice.phase) { _, now in if now == .listening { voice.send = { actions.send($0) } } }
        .onChange(of: handedBack) { _, said in
            guard let said else { return }
            handedBack = nil
            draft.text = draft.text.isEmpty ? said : draft.text + " " + said
            withAnimation(Violet.spring) { sendFeedback = refusal }
        }
        .onChange(of: state.failures) { _, _ in voice.unanswered() }
        // in voice chat, the agent's reply is spoken (its words, not its id)
        .onChange(of: lastReply?.id) { _, _ in
            if let reply = lastReply, voice.phase == .thinking { voice.reply(reply.text) }
        }
    }

    private var lastReply: (id: String, text: String)? {
        for item in state.items.reversed() {
            if case .message(let user, let text, _, _) = item.kind, !user { return (item.id, text) }
        }
        return nil
    }

    // MARK: home

    /// A narrow column gives its margins to the composer, whose key names the model.
    private static func composerMargin(_ width: CGFloat) -> CGFloat { width < 500 ? 20 : 60 }

    private func homeView(width: CGFloat, height: CGFloat) -> some View {
        let side = Self.composerMargin(width)
        let contentWidth = max(0, min(width, Violet.column + 2 * side) - 2 * side)
        let greetingSize: CGFloat = contentWidth >= 460 ? 42 : contentWidth >= 375 ? 34 : contentWidth >= 310 ? 28 : 23
        return VStack(spacing: 0) {
            Spacer().frame(height: suggestedMissionKind == nil ? max(60, height * 0.15) : 62)
            if let kind = suggestedMissionKind {
                missionSuggestions(kind)
                    .padding(.bottom, 18)
            } else {
                VStack(spacing: 6) {
                    HomeRing(draft: draft, voiceMode: voice.on ? ringMode : nil,
                             listening: dictation.listening || !state.heard.isEmpty,
                             pulse: state.heard.count + voice.spoken,
                             level: voice.on && voice.phase == .listening ? voice.ears.level : (dictation.listening ? dictation.level : nil),
                             engine: presence)
                        .frame(width: 176, height: 176)
                    // O(1) width breakpoint instead of ViewThatFits re-measuring 4 font sizes on every glide frame
                    Text("What should we build?")
                        .font(Violet.display(greetingSize))
                        .tracking(-greetingSize * 0.01)
                        .foregroundStyle(Violet.ink)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .padding(.bottom, 26)
            }
            composer
            Group {
                if contentWidth >= 470 {
                    HStack(spacing: 6) { chatSuggestions }
                } else {
                    VStack(spacing: 6) { chatSuggestions }
                }
            }
            .padding(.top, 16)
            if let feedback = sendFeedback {
                Text(feedback)
                    .font(Violet.text(13).weight(.medium))
                    .foregroundStyle(Violet.ink)
                    .multilineTextAlignment(.center)
                    .padding(.top, 14)
                    .transition(.resolve)
            } else if let line = state.canCompose ? state.notice : state.composeHint {
                Text(line).font(Violet.text(12.5)).foregroundStyle(Violet.inkSoft)
                    .multilineTextAlignment(.center).padding(.top, 18)
            }
            if let fix = actions.fix {
                Button(fix.label, action: fix.run).buttonStyle(Pill(kind: .dark, height: 34)).padding(.top, 10)
            }
            if let trouble = voice.problem ?? dictation.problem {
                Text(trouble).font(Violet.text(12.5)).foregroundStyle(Violet.inkSoft).padding(.top, 12).transition(.resolve)
            }
            Spacer()
        }
        .padding(.horizontal, side)
        .frame(maxWidth: Violet.column + 2 * side)
        .frame(maxWidth: .infinity)
    }

    private var starterItems: [MissionStarterItem] {
        Mission.all.compactMap { m in
            guard !m.done && !m.openEnded else { return nil }
            let kind: MissionStarterKind
            switch m.kind {
            case .apps: kind = .apps
            case .os: kind = .os
            case .security: kind = .security
            }
            return MissionStarterItem(id: m.id, name: m.name, text: m.text, brief: m.brief, points: m.points, kind: kind)
        }
    }

    @ViewBuilder private var chatSuggestions: some View {
        ForEach(MissionStarterKind.allCases) { kind in
            Button {
                suggestedMissionKind = kind
                missionOffset = 0
            } label: {
                Label(kind.title, systemImage: kind.icon)
                    .font(Violet.text(14))
                    .padding(.horizontal, 3)
            }
            .buttonStyle(Pill(height: 36))
            .fixedSize()
            .disabled(state.readOnly || voice.on)
        }
    }

    private func missionSuggestions(_ kind: MissionStarterKind) -> some View {
        let page = MissionStarterCatalog.page(for: kind, offset: missionOffset, from: starterItems)
        return VStack(alignment: .leading, spacing: 10) {
            Text("Here are real \(kind.title.lowercased()) missions. Pick one or enter your own idea.")
                .font(Violet.text(15.5))
                .foregroundStyle(Violet.ink)
            ForEach(page.choices) { mission in
                Button {
                    let applied = MissionStarterCatalog.applySelection(
                        mission,
                        currentDraft: draft.text,
                        lastSuggestedDraft: lastSuggestedDraft
                    )
                    draft.text = applied.draft
                    lastSuggestedDraft = applied.lastSuggested
                    focused = true
                } label: {
                    HStack(alignment: .top, spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(mission.name).font(Violet.text(14).weight(.medium)).foregroundStyle(Violet.ink)
                            Text(mission.text).font(Violet.text(12)).foregroundStyle(Violet.inkSoft)
                        }
                        Spacer(minLength: 8)
                        Text("\(mission.points) pt")
                            .font(Violet.text(12).monospacedDigit())
                            .foregroundStyle(Violet.inkFaint)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Violet.raised))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            HStack(spacing: 12) {
                if page.hasMore {
                    Button("More choices") {
                        missionOffset = page.nextOffset
                    }
                    .buttonStyle(Pill(height: 30))
                }
                Button("My own idea") {
                    draft.text = MissionStarterCatalog.applyCustomIdea(currentDraft: draft.text, lastSuggestedDraft: lastSuggestedDraft)
                    lastSuggestedDraft = nil
                    suggestedMissionKind = nil
                    focused = true
                }
                .buttonStyle(Pill(height: 30))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: thread

    private var speaking: Bool { state.live != nil || state.streaming != nil }

    /// where the ring stands: over the composer in voice chat, with the agent at work, else with its latest reply
    private var ringAt: String? {
        if voice.on { return "voice" }
        if speaking { return "presence" }
        for item in state.items.reversed() {
            if case .message(let user, _, _, _) = item.kind, !user { return item.id }
        }
        return nil
    }

    private var ringMode: RingEngine.Mode {
        if state.streaming != nil { return .speak }
        if state.live != nil { return .think }
        // while an app is being built the ring keeps working, its comet going round
        if building { return .think }
        switch voice.phase {
        case .listening: return .listen
        case .thinking: return .think
        case .speaking: return .speak
        case .off: return .idle
        }
    }

    private func threadView(width: CGFloat) -> some View {
        // worked out once for this pass, not again for every row
        let ringAt = self.ringAt
        let lastID = state.items.last?.id
        let chapters = self.chapters
        let hands = current(self.hands)
        // a long chat is drawn from its latest items; the earlier ones come when asked for (or when a chapter is)
        let first = ChatWindow.first(held: top, count: state.items.count)
        return VStack(spacing: 0) {
            // a mission's card stays at the top, under the bar, while the conversation scrolls under it
            if let mission = state.mission {
                MissionBanner(mission: mission, builds: state.items.compactMap {
                    if case .build(let b) = $0.kind { return b } else { return nil }
                })
                .padding(.top, 58)
                .padding(.bottom, 4)
                .frame(maxWidth: Violet.column)
                .padding(.horizontal, 60)
                .frame(maxWidth: .infinity)
                .zIndex(1)
                // under the card the conversation dissolves: a progressive blur that fades out downwards
                .overlay(alignment: .bottom) {
                    // the ground itself, fading out: no material, so nothing lighter than the page shows (studio: no glass)
                    LinearGradient(stops: [.init(color: Violet.ground, location: 0), .init(color: Violet.ground.opacity(0), location: 1)],
                                   startPoint: .top, endPoint: .bottom)
                    .frame(height: 28)
                    .offset(y: 28)
                    .allowsHitTesting(false)
                }
            }
            ScrollViewReader { proxy in
                let _ = hands.jump = { id in jump(to: id, proxy) }
                let _ = hands.end = { withAnimation(Violet.glide) { proxy.scrollTo("end", anchor: .bottom) } }
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        if first > 0 {
                            Button("Show earlier") { showEarlier(above: state.items[first].id, proxy) }
                                .buttonStyle(Pill())
                                .frame(maxWidth: .infinity)
                                .help("Earlier messages of this chat")
                                .accessibilityIdentifier("chat.earlier")
                        }
                        ForEach(Array(Array(state.items.enumerated())[first...]), id: \.element.id) { i, item in
                            // a row whose item and place did not change is not made again (a long chat has hundreds)
                            ItemRow(item: item, firstOfTurn: i == 0 || !Self.isAgentMessage(state.items[i - 1]),
                                    anchor: ringAt == item.id, hidden: state.discreet && revealed != item.id,
                                    canRetry: !state.readOnly && item.id == lastID, settled: item.id == state.settledID,
                                    ringPlace: ringPlace, device: device(of: item), canBuild: actions.build != nil, hands: hands)
                                .equatable()
                                // each item moves as one when the ones above it grow (its words never travel apart)
                                .geometryGroup()
                                .id(item.id)
                        }
                        if speaking {
                            turn(anchor: ringAt == "presence", named: !Self.isAgentMessage(state.items.last)) {
                                PresenceRow(live: state.live, streaming: state.streaming, thinkingAbove: ringPlace == .named)
                                    .accessibilityIdentifier("chat.presence")
                            }
                            .transition(.asymmetric(insertion: .resolve, removal: .identity))
                        }
                        if !state.heard.isEmpty && !state.discreet {
                            HeardRow(text: state.heard).transition(.resolve)
                        }
                        // in voice chat, what you are saying stands in the chat as you say it, and lifts into your
                        // message when you pause
                        if voice.phase == .listening && !saying.isEmpty {
                            SayingRow(text: saying).transition(.resolve)
                        }
                        Color.clear.frame(height: 4).id("end")
                    }
                    .animation(Violet.lift, value: state.items.count)
                    .animation(Violet.spring, value: state.live)
                    .padding(.top, state.mission == nil ? 60 : 22)
                    .padding(.bottom, 24)
                    .frame(maxWidth: Violet.column)
                    // room for the ring, which stands out to the left of the words, so it never meets the edge
                    .padding(.horizontal, 60)
                    .frame(maxWidth: .infinity)
                }
                .scrollIndicators(.never)
                .accessibilityIdentifier("chat.history")
                // new words keep the end in view without a jump
                .defaultScrollAnchor(.bottom, for: .sizeChanges)
                // a chat that is already long when it is first drawn opens at its latest words
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .modifier(SoftEdges())
                .onScrollGeometryChange(for: ChatEnd.self) { g in
                    ChatEnd(inView: g.contentOffset.y + g.containerSize.height >= g.contentSize.height - 60,
                            room: g.containerSize)
                } action: { was, now in
                    // the window resized while you are at the end: the end stays in view, it does not slide under
                    // the composer
                    if was.inView, now.room != was.room {
                        proxy.scrollTo("end", anchor: .bottom)
                        if !now.inView { return }
                    }
                    guard now.inView != atEnd || now.inView != was.inView else { return }
                    withAnimation(Violet.spring) { atEnd = now.inView }
                    hold(away: !now.inView)
                }
                // the chapters of the chat: a line for each thing you asked; hover to read them, click to go there
                .overlay(alignment: .trailing) {
                    ChapterRail(chapters: chapters) { hands.jump($0) }
                        .equatable()
                    .padding(.trailing, 14)
                }
                // scrolled up: one key over the bar that brings you back to the latest. While the agent is at work it
                // carries the ring at work; when it is done the ring gives way to an arrow.
                .overlay(alignment: .bottom) {
                    if !atEnd {
                        BackToLatestKey(working: agentWorking) {
                            withAnimation(Violet.glide) { proxy.scrollTo("end", anchor: .bottom) }
                        }
                            .padding(.bottom, 12)
                            .transition(.scale(scale: 0.7).combined(with: .opacity))
                    }
                }
                // the chat follows new words only while you are at the end: scrolled up to read, it stays where you
                // are (the key above says there is more); your own message always brings you down to it
                .onChange(of: state.items.count) { was, now in
                    // (a chat that arrives whole, not item by item, is another chat: nothing of the last one is held)
                    if top != nil, abs(now - was) >= ChatWindow.step { top = atEnd ? nil : ChatWindow.start(count: now, pages: 1) }
                    guard atEnd || Self.isUserMessage(state.items.last) else { return }
                    if abs(now - was) >= ChatWindow.step {
                        // another chat, there whole: it opens at its latest words, with no travel down its length
                        // (again once it is laid out, when the first is too early to land)
                        proxy.scrollTo("end", anchor: .bottom)
                        DispatchQueue.main.async { proxy.scrollTo("end", anchor: .bottom) }
                    } else {
                        withAnimation(Violet.spring) { proxy.scrollTo("end", anchor: .bottom) }
                    }
                }
                .onChange(of: state.streaming) { _, _ in if atEnd { proxy.scrollTo("end", anchor: .bottom) } }
                .onChange(of: saying) { _, _ in if atEnd { proxy.scrollTo("end", anchor: .bottom) } }
                .onChange(of: state.live) { _, _ in if atEnd { withAnimation(Violet.spring) { proxy.scrollTo("end", anchor: .bottom) } } }
                .onAppear { proxy.scrollTo("end", anchor: .bottom) }
            }
            VStack(spacing: 10) {
                // in voice chat the ring comes down from the reply and sits over the composer, the face of the talk
                if voice.on {
                    // it grows where it stands (Codex's orb: from 12% on a spring), it does not fly in
                    AgentRing(mode: ringMode, pulse: (state.streaming?.count ?? 0) + voice.spoken,
                              level: voice.phase == .listening ? voice.ears.level : nil, engine: presence)
                        .frame(width: 112, height: 112)
                        .frame(maxWidth: .infinity)
                        .transition(.scale(scale: 0.12).combined(with: .opacity)
                            .animation(.spring(response: 0.48, dampingFraction: 0.65)))
                }
                if state.readOnly {
                    HStack(spacing: 10) {
                        Text("An earlier chat. Your agent still remembers it.").font(Violet.text(13)).foregroundStyle(Violet.inkSoft)
                        Spacer()
                        if let newChat { Button("New chat", action: newChat).buttonStyle(Pill(kind: .dark)) }
                    }
                    .padding(.horizontal, textInset)
                    .frame(height: 52)
                } else {
                    // what waits in line sits on top of the composer, joined to it
                    VStack(spacing: 0) {
                        if !state.queued.isEmpty {
                            QueueTray(queued: state.queued, sendNow: actions.sendNow, remove: actions.removeQueued)
                                .padding(.horizontal, 14)
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                        composer.zIndex(1)
                    }
                }
                if let notice = sendFeedback ?? state.notice ?? voice.problem ?? dictation.problem {
                    Text(notice).font(Violet.text(12)).foregroundStyle(sendFeedback != nil ? Violet.ink : Violet.inkSoft).transition(.resolve)
                }
            }
            .animation(Violet.lift, value: state.queued)
            .animation(Violet.glide, value: voice.on)
            .padding(.bottom, 18)
            .frame(maxWidth: Violet.column)
            .padding(.horizontal, Self.composerMargin(width))
            .frame(maxWidth: .infinity)
        }
    }

    /// an app being built now
    private var building: Bool {
        state.items.contains { item in
            if case .build(let b) = item.kind { return b.status == .running || b.status == .queued }
            return false
        }
    }

    /// your messages, the chapters of the chat, each with how its answer began
    private var chapters: [ChapterRail.Chapter] {
        var out: [ChapterRail.Chapter] = []
        // from the end, so each message is looked at once: the reply to an ask is the agent's first words after it
        var reply = ""
        for item in state.items.reversed() {
            guard case .message(let user, let text, _, _) = item.kind else { continue }
            if user { out.append(.init(id: item.id, ask: text, reply: reply)) } else { reply = text }
        }
        return out.reversed()
    }

    /// Draws a page more of the chat above what is drawn. What was at the top stays where it is: the earlier items
    /// come in above it, to scroll up into.
    private func showEarlier(above id: String, _ proxy: ScrollViewProxy) {
        folding?.cancel()
        top = ChatWindow.earlier(than: ChatWindow.first(held: top, count: state.items.count))
        // (a little down from the top edge, where it stood under the key)
        DispatchQueue.main.async { proxy.scrollTo(id, anchor: UnitPoint(x: 0.5, y: 0.17)) }
    }

    /// Goes to one of your messages. One from before what is drawn is drawn first, with all that came after it.
    private func jump(to id: String, _ proxy: ScrollViewProxy) {
        let go = { withAnimation(Violet.glide) { proxy.scrollTo(id, anchor: .top) } }
        guard let i = state.items.firstIndex(where: { $0.id == id }),
              i < ChatWindow.first(held: top, count: state.items.count) else { return go() }
        folding?.cancel()
        top = ChatWindow.start(count: state.items.count, pages: ChatWindow.pages(toShow: i, count: state.items.count))
        // (its row exists after this pass)
        DispatchQueue.main.async(execute: go)
    }

    /// Scrolled away from the end: what is drawn stays drawn, however many items arrive. Back at the end: the chat
    /// folds to its latest page again (a moment later, when the scroll has come to rest), so a chat read once from
    /// its start is not laid out whole for every word after.
    private func hold(away: Bool) {
        folding?.cancel()
        folding = nil
        if away {
            if top == nil { top = ChatWindow.start(count: state.items.count, pages: 1) }
        } else if top != nil {
            let fold = DispatchWorkItem { if atEnd { top = nil } }
            folding = fold
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: fold)
        }
    }

    /// the phone a build's card is about
    private func device(of item: ConversationItem) -> PairedPhone? {
        guard case .build(let build) = item.kind, let key = build.deviceID else { return nil }
        return phones.first { $0.key == key }
    }

    /// The rows' keys, pointed at what this pass has: the actions, the ring and the composer as they are now.
    private func current(_ hands: RowHands) -> RowHands {
        hands.actions = actions
        hands.ring = { AnyView(ring($0)) }
        hands.reveal = { id in withAnimation(Violet.spring) { revealed = id } }
        hands.tryAgain = { tryAgain() }
        // (under what was being written there, which is kept)
        hands.share = { title in draft.add("Share \(title) to the store"); focused = true }
        hands.keep = { draft.text = $0 }
        hands.retry = { [hands] id in
            // (Try again always does something you can see: the build starts, or its ask stands in the composer)
            if !actions.retryBuild(id) { focused = true; hands.end() }
        }
        return hands
    }

    /// what you are saying in voice chat, before it is sent
    private var saying: String { voice.on ? voice.ears.text.trimmingCharacters(in: .whitespaces) : "" }

    private func ring(_ size: CGFloat) -> some View {
        AgentRing(mode: ringMode, pulse: (state.streaming?.count ?? 0) + voice.spoken,
                  level: voice.phase == .listening ? voice.ears.level : nil, engine: presence)
            .frame(width: size, height: size)
            // it appears where the newest reply is (one engine, so its motion carries on), never travelling there
            .transition(.opacity.animation(.easeOut(duration: 0.2)))
    }

    static func isAgentMessage(_ item: ConversationItem?) -> Bool {
        if case .message(let user, _, _, _)? = item?.kind { return !user }
        return false
    }

    static func isUserMessage(_ item: ConversationItem?) -> Bool {
        if case .message(let user, _, _, _)? = item?.kind { return user }
        return false
    }

    /// the agent is thinking, answering or building: the key back to the latest carries the ring at work
    private var agentWorking: Bool { state.live != nil || state.streaming != nil || building }

    /// One of the agent's turns, with the ring where the chosen placement puts it (when it stands here).
    private func turn<C: View>(anchor: Bool, named: Bool, @ViewBuilder _ content: () -> C) -> some View {
        TurnFrame(place: ringPlace, anchor: anchor, named: named, thinking: state.streaming == nil ? state.live : nil,
                  ring: { AnyView(ring($0)) }, content: content())
    }

    // MARK: composer

    private var composer: some View {
        Composer(state: state, acceptsDraftWhileStarting: !state.readOnly, draft: draft, focused: $focused, dictation: dictation, voice: voice, files: $files,
                 send: send, queue: queueIt, pickModel: actions.pickModel, addModel: actions.addModel, toggleDictation: {
                     withAnimation(Violet.spring) {
                         if dictation.listening {
                             dictation.stop()
                         } else {
                             dictationBase = draft.text.trimmingCharacters(in: .whitespaces)
                             dictation.start()
                         }
                     }
                 })
            .matchedGeometryEffect(id: "composer", in: space)
    }

    /// the latest reply, which can be tried again
    private var lastReplyID: String? {
        state.items.last { Self.isAgentMessage($0) }?.id
    }

    /// Asks again what you last asked.
    private func tryAgain() {
        for item in state.items.reversed() {
            if case .message(let user, let text, _, _) = item.kind, user {
                if !actions.send(text) { withAnimation(Violet.spring) { sendFeedback = refusal } }
                return
            }
        }
    }

    private func send() { deliver(actions.send) }
    private func queueIt() { deliver { actions.queue($0); return true } }

    /// why a message did not go
    private var refusal: String {
        let why = state.canCompose ? state.notice ?? "" : state.composeHint
        return why.isEmpty ? ChatSendRouter.defaultBlockedReason : why
    }

    /// `go`: false when the message could not go after all, so it stays in the composer.
    private func deliver(_ go: (String) -> Bool) {
        switch ChatSendRouter.decide(
            draft: draft.text,
            filePaths: files.map(\.path),
            canCompose: state.canCompose,
            composeHint: state.composeHint
        ) {
        case .ignoreEmpty:
            return
        case .blocked(let reason, _):
            // Preserve the user's draft and visibly explain what is needed.
            withAnimation(Violet.spring) { sendFeedback = reason }
        case .send(let text):
            sendFeedback = nil
            suggestedMissionKind = nil
            lastSuggestedDraft = nil
            if dictation.listening { dictation.stop() }
            let kept = (draft.text, files)
            withAnimation(Violet.lift) { draft.text = ""; files = [] }
            dictationBase = ""
            if !go(text) {
                (draft.text, files) = kept
                withAnimation(Violet.spring) { sendFeedback = refusal }
            }
        }
    }
}

/// One of the agent's turns with the ring where the chosen placement puts it: beside the words, above them, or above
/// with what it is doing beside it.
private struct TurnFrame<Content: View>: View {
    let place: RingPlace
    /// the ring stands with this turn
    let anchor: Bool
    /// the first of the agent's turns in a row: it carries the mark of who speaks
    let named: Bool
    /// what the agent is doing, while it thinks here
    let thinking: LiveRun?
    let ring: (CGFloat) -> AnyView
    let content: Content

    var body: some View {
        switch place {
        case .beside:
            content.overlay(alignment: .topLeading) {
                if anchor { ring(34).offset(x: textInset - 34 - 8, y: -6) }
            }
        case .above:
            VStack(alignment: .leading, spacing: 4) {
                if anchor { ring(32).padding(.leading, textInset - 7) }
                content
            }
        case .named:
            VStack(alignment: .leading, spacing: 6) {
                if named || anchor {
                    HStack(spacing: 7) {
                        ZStack {
                            if anchor { ring(24) } else {
                                Image(systemName: "circle.dotted").font(.system(size: 15, weight: .light)).foregroundStyle(Violet.inkFaint)
                            }
                        }
                        .frame(width: 24, height: 24)
                        // beside the ring, what it is doing while it thinks ("Thinking 4s"); no name: the ring is Violet
                        if anchor, let thinking {
                            ThinkingLine(run: thinking).padding(.top, -2).transition(.opacity)
                        }
                    }
                    .frame(height: 24)
                    .padding(.leading, textInset - 5)
                }
                content
            }
        }
    }
}

/// Where the chat's scroll stands: whether its end is in view, and the room there is for it.
private struct ChatEnd: Equatable {
    let inView: Bool
    let room: CGSize
}

/// What the rows' keys do. The conversation points it at its newest actions each time it is drawn; a row holds this
/// one object and is compared without it, so a row that was not made again still acts on what is there now.
private final class RowHands {
    var actions = ConversationActions()
    /// the agent's ring at a size, for the row it stands with
    var ring: (CGFloat) -> AnyView = { _ in AnyView(EmptyView()) }
    var reveal: (String) -> Void = { _ in }
    var tryAgain: () -> Void = {}
    /// puts "Share … to the store" in the composer
    var share: (String) -> Void = { _ in }
    /// words that could not go stay in the composer
    var keep: (String) -> Void = { _ in }
    /// goes to one of your messages (a chapter of the chat)
    var jump: (String) -> Void = { _ in }
    /// goes to the latest
    var end: () -> Void = {}
    /// tries a build again; when it can only be asked for again, the ask is in the composer and the caret with it
    var retry: (String) -> Void = { _ in }
}

/// One item of the conversation. It is compared by what it shows, so when the conversation is drawn again (a word of
/// a reply arriving, a build's step) only the rows that changed are made again. The row the ring stands with is
/// always made again: the ring is the conversation's own.
private struct ItemRow: View, Equatable {
    let item: ConversationItem
    let firstOfTurn: Bool
    let anchor: Bool
    /// hidden on this Mac until revealed
    let hidden: Bool
    /// the latest reply of a chat that can be written in: it can be asked again
    let canRetry: Bool
    /// the reply that just finished streaming: it takes the streamed words' place without a transition
    let settled: Bool
    let ringPlace: RingPlace
    /// the phone a build is for
    let device: PairedPhone?
    /// a phone (or the emulator) can build what is proposed
    let canBuild: Bool
    let hands: RowHands

    static func == (a: Self, b: Self) -> Bool {
        !a.anchor && !b.anchor && a.item == b.item && a.firstOfTurn == b.firstOfTurn && a.hidden == b.hidden
            && a.canRetry == b.canRetry && a.settled == b.settled && a.ringPlace == b.ringPlace && a.device == b.device
            && a.canBuild == b.canBuild
    }

    var body: some View {
        let id = item.id
        switch item.kind {
        case .message(let user, let text, let url, let label):
            if hidden {
                HiddenRow(user: user) { hands.reveal(id) }
            } else if user {
                YourMessage(text: text).transition(.lift)
            } else {
                TurnFrame(place: ringPlace, anchor: anchor, named: firstOfTurn, thinking: nil, ring: hands.ring,
                          content: AgentMessage(text: text, linkURL: url, linkLabel: label, id: id,
                                                retry: canRetry ? { hands.tryAgain() } : nil))
                // the streamed words become this message in place
                .transition(settled ? .identity : .resolve)
            }
        case .run(let seconds, let steps, let stopped):
            WorkedRow(seconds: seconds, steps: steps, stopped: stopped).padding(.leading, textInset).transition(.resolve)
        case .build(let build):
            BuildRow(id: id, build: build, device: device,
                     stop: { hands.actions.stopBuild(id) },
                     retry: { hands.retry(id) },
                     share: { hands.share(build.name) },
                     open: build.appName.map { name in { hands.actions.openApp(name, build.deviceID) } })
                .padding(.leading, textInset)
                .transition(.resolve)
        case .plan(let steps):
            PlanCard(steps: steps.enumerated().map { PlanStep(id: $0.offset, text: $0.element, state: .next) }, title: "Plan")
                .padding(.leading, textInset)
                .transition(.resolve)
        case .proposal(let title, let brief):
            ProposalCard(title: title, brief: brief, build: canBuild ? { hands.actions.build?($0, $1) } : nil,
                         pair: { hands.actions.pair() }, ask: { if !hands.actions.send($0) { hands.keep($0) } })
                .padding(.leading, textInset)
                .transition(.resolve)
        case .approval(let approval):
            ApprovalCard(approval: approval,
                         once: { hands.actions.approve(id, false) },
                         always: { hands.actions.approve(id, true) },
                         deny: { hands.actions.deny(id) })
                .transition(.lift)
        }
    }
}

/// The ring on home. It watches the draft itself, so a keystroke redraws this and the composer and nothing else.
/// It listens for dictation and voice; typed words are a pulse each, and it leans in for about a second after the
/// last one, then rests (a draft left standing does not keep it drawing at full rate).
private struct HomeRing: View {
    @ObservedObject var draft: DraftStore
    /// in voice chat, what the conversation's ring is doing
    let voiceMode: RingEngine.Mode?
    /// dictating, or the phone is hearing you
    let listening: Bool
    let pulse: Int
    let level: Double?
    let engine: RingEngine
    @State private var typing = false
    @State private var rest: Task<Void, Never>?

    var body: some View {
        AgentRing(mode: voiceMode ?? (listening || typing ? .listen : .idle),
                  pulse: draft.text.count + pulse, level: level, engine: engine)
            .onChange(of: draft.text) { _, text in
                rest?.cancel()
                // cleared (sent, or a new chat): nothing is being typed
                guard !text.isEmpty else { typing = false; return }
                typing = true
                rest = Task {
                    try? await Task.sleep(for: .seconds(1))
                    if !Task.isCancelled { typing = false }
                }
            }
            .onDisappear { rest?.cancel() }
    }
}

/// The agent at work: what it is doing, or the reply as it is written, on the text edge.
private struct PresenceRow: View {
    let live: LiveRun?
    let streaming: String?
    /// the thinking line stands beside the ring above, so not here as well
    var thinkingAbove = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let streaming {
                VStack(alignment: .leading, spacing: 10) {
                    StreamingWords(text: streaming)
                    // where copy, read aloud and try again come when it is done
                    Color.clear.frame(height: 26)
                }
                .transition(.opacity)
            } else if let live, !thinkingAbove {
                ThinkingLine(run: live).transition(.resolve)
            }
        }
        .padding(.leading, textInset)
        .padding(.trailing, 24)
        .frame(maxWidth: .infinity, minHeight: thinkingAbove && streaming == nil ? 0 : 22, alignment: .topLeading)
        .animation(Violet.resolve, value: streaming == nil)
    }
}

// MARK: words

private struct YourMessage: View {
    let text: String
    var body: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 120)
            Text(text)
                .font(Violet.text(15))
                .foregroundStyle(Violet.ink)
                .lineSpacing(3)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 15)
                .padding(.vertical, 10)
                .background(RoundedRectangle(cornerRadius: Violet.bubble, style: .continuous).fill(Violet.fill))
        }
    }
}

private struct AgentMessage: View {
    let text: String
    var linkURL: String?
    var linkLabel: String?
    var id: String = ""
    /// for the latest reply: ask again
    var retry: (() -> Void)? = nil
    @State private var hover = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(text)
                .font(Violet.text(15.5))
                .foregroundStyle(Violet.ink)
                .lineSpacing(5)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if let linkURL, let url = URL(string: linkURL) {
                Link(destination: url) {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.up.right").font(.system(size: 10, weight: .semibold))
                        Text(linkLabel ?? url.host ?? linkURL)
                    }
                }
                .buttonStyle(Pill())
            }
            // under the latest reply: copy, read aloud, try again
            if retry != nil { ReplyActions(text: text, id: id, retry: retry).transition(.opacity) }
        }
        .padding(.leading, textInset)
        .padding(.trailing, 24)
        .frame(maxWidth: .infinity, alignment: .leading)
        // under an earlier one they come on hover, in the space between messages, so they take no room
        .overlay(alignment: .bottomLeading) {
            if retry == nil {
                ReplyActions(text: text, id: id, retry: nil)
                    .padding(.leading, textInset)
                    .offset(y: 24)
                    .opacity(hover ? 1 : 0)
                    .animation(Violet.hover, value: hover)
            }
        }
        .contentShape(Rectangle())
        .onHover { hover = $0 }
    }
}

/// Copy, read aloud, try again: small quiet keys under a reply (as ChatGPT and Claude keep theirs).
private struct ReplyActions: View {
    let text: String
    let id: String
    let retry: (() -> Void)?
    @ObservedObject private var speaker = Speaker.shared
    @State private var copied = false

    var body: some View {
        HStack(spacing: 2) {
            key(copied ? "checkmark" : "doc.on.doc", copied ? "Copied" : "Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                withAnimation(Violet.spring) { copied = true }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { withAnimation(Violet.spring) { copied = false } }
            }
            key(speaker.speaking == id ? "stop.fill" : "speaker.wave.2", speaker.speaking == id ? "Stop reading" : "Read aloud") {
                speaker.toggle(text, id: id)
            }
            if let retry { key("arrow.counterclockwise", "Try again", retry) }
        }
        .padding(.leading, -7)
    }

    private func key(_ symbol: String, _ help: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 11.5)).contentTransition(.symbolEffect(.replace))
                .frame(width: 26, height: 26)
        }
        .buttonStyle(QuietKey())
        .help(help)
        .accessibilityLabel(help)
    }
}

/// A key with nothing around it at rest: its glyph in faint ink, a fill under the pointer.
private struct QuietKey: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { KeyBody(configuration: configuration) }
    private struct KeyBody: View {
        let configuration: Configuration
        @State private var hover = false
        var body: some View {
            configuration.label
                .foregroundStyle(hover ? Violet.ink : Violet.inkSoft)
                .background(Violet.round.fill(hover ? Violet.fill : .clear))
                .scaleEffect(configuration.isPressed ? 0.92 : 1)
                .animation(Violet.press, value: configuration.isPressed)
                .animation(Violet.hover, value: hover)
                .onHover { hover = $0 }
        }
    }
}

/// Reads a reply aloud with the Mac's voice; one at a time.
final class Speaker: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    static let shared = Speaker()
    @Published private(set) var speaking: String?
    private let synth = AVSpeechSynthesizer()
    override init() { super.init(); synth.delegate = self }

    func toggle(_ text: String, id: String) {
        if speaking == id { synth.stopSpeaking(at: .immediate); speaking = nil; return }
        synth.stopSpeaking(at: .immediate)
        speaking = id
        synth.speak(AVSpeechUtterance(string: text))
    }

    func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) { DispatchQueue.main.async { self.speaking = nil } }
    func speechSynthesizer(_ s: AVSpeechSynthesizer, didCancel u: AVSpeechUtterance) { DispatchQueue.main.async { self.speaking = nil } }
}

/// A reply as it is written: each new word resolves out of a blur (neo's text swap), nothing moves.
/// The reply being written: one text, set exactly as the finished reply is (same face, size, spacing and width), so
/// it lines up word for word and nothing re-flows when it is done. The newest words fade in out of a light blur,
/// drawn by a text renderer, so the text never moves while it appears.
private struct StreamingWords: View {
    let text: String
    @State private var settled = ""
    @State private var fade: Double = 1

    var body: some View {
        let fresh = text.hasPrefix(settled) ? String(text.dropFirst(settled.count)) : text
        let old = text.hasPrefix(settled) ? settled : ""
        (Text(old) + Text(fresh).customAttribute(FreshWords()))
            .font(Violet.text(15.5))
            .foregroundStyle(Violet.ink)
            .lineSpacing(5)
            .fixedSize(horizontal: false, vertical: true)
            .textRenderer(FreshWordsRenderer(progress: fade))
            .frame(maxWidth: .infinity, alignment: .leading)
            .onChange(of: text) { previous, _ in
                // what was there before is settled; what came now fades in
                settled = previous.count <= text.count && text.hasPrefix(previous) ? previous : ""
                fade = 0
                withAnimation(.easeOut(duration: 0.32)) { fade = 1 }
            }
            .accessibilityLabel(text)
    }
}

private struct FreshWords: TextAttribute {}

private struct FreshWordsRenderer: TextRenderer {
    var progress: Double
    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    func draw(layout: Text.Layout, in ctx: inout GraphicsContext) {
        for line in layout {
            for run in line {
                if run[FreshWords.self] != nil && progress < 1 {
                    var c = ctx
                    c.opacity = progress
                    c.addFilter(.blur(radius: (1 - progress) * 2.5))
                    c.draw(run)
                } else {
                    ctx.draw(run)
                }
            }
        }
    }
}

private struct HiddenRow: View {
    let user: Bool
    let reveal: () -> Void
    var body: some View {
        HStack {
            if user { Spacer() }
            Button("Hidden on this Mac · Reveal", action: reveal).buttonStyle(Pill())
            if !user { Spacer() }
        }
    }
}

/// Your words in voice chat while you are still saying them: your message forming, soft and in italics.
private struct SayingRow: View {
    let text: String
    var body: some View {
        HStack {
            Spacer(minLength: 120)
            Text(text).font(Violet.text(15.5)).italic().foregroundStyle(Violet.inkSoft)
                .lineSpacing(3)
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(RoundedRectangle(cornerRadius: Violet.bubble, style: .continuous).strokeBorder(Violet.edge, lineWidth: 1))
                .animation(Violet.spring, value: text)
        }
        .accessibilityLabel("You are saying: \(text)")
    }
}

private struct HeardRow: View {
    let text: String
    var body: some View {
        HStack(spacing: 8) {
            Spacer(minLength: 120)
            Image(systemName: "waveform").font(.system(size: 11)).foregroundStyle(Violet.inkFaint)
            Text(text).font(Violet.text(15)).foregroundStyle(Violet.inkSoft)
        }
        .accessibilityLabel("Heard on the phone: \(text)")
    }
}

// MARK: work

/// While it thinks: what it is doing, with a light band passing across the words (ChatGPT's 2 s shimmer), and the time.
struct ThinkingLine: View {
    let run: LiveRun
    var body: some View {
        HStack(spacing: 10) {
            Shimmer(text: run.detail.isEmpty || run.detail == "working" ? "Thinking" : run.detail.prefix(1).uppercased() + run.detail.dropFirst())
            TimelineView(.periodic(from: .now, by: 1)) { t in
                Text(Self.time(t.date.timeIntervalSince(run.started)))
                    .font(Violet.text(12.5).monospacedDigit())
                    .foregroundStyle(Violet.inkFaint)
            }
        }
        .padding(.top, 2)
    }

    static func time(_ s: Double) -> String {
        let n = max(0, Int(s.rounded()))
        return n < 60 ? "\(n)s" : "\(n / 60)m \(n % 60)s"
    }
}

/// The orange dot of something live, breathing 1 → 1.25 over 1.25 s (ChatGPT's pulsing dot).
struct LiveDot: View {
    @State private var big = false
    @Environment(\.accessibilityReduceMotion) private var still
    var body: some View {
        Circle().fill(Violet.live).frame(width: 7, height: 7)
            .scaleEffect(big ? 1.25 : 1)
            .onAppear {
                guard !still else { return }
                withAnimation(.easeInOut(duration: 0.625).repeatForever(autoreverses: true)) { big = true }
            }
    }
}

private struct Shimmer: View {
    let text: String
    @Environment(\.accessibilityReduceMotion) private var still
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: still)) { t in
            let phase = still ? 0.5 : (t.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2.0)) / 2.0
            let x = phase * 2.2 - 0.6
            Text(text)
                .font(Violet.text(14))
                .foregroundStyle(LinearGradient(stops: [
                    .init(color: Violet.inkFaint, location: 0),
                    .init(color: Violet.ink, location: 0.5),
                    .init(color: Violet.inkFaint, location: 1)],
                    startPoint: UnitPoint(x: x - 0.35, y: 0.5), endPoint: UnitPoint(x: x + 0.35, y: 0.5)))
                .lineLimit(1)
        }
    }
}

/// When it is done: one pill, "Worked for 6s", that opens to the steps.
private struct WorkedRow: View {
    let seconds: Double
    let steps: [String]
    let stopped: Bool
    @State private var open = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(Violet.spring) { open.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Text((stopped ? "Stopped after " : "Worked for ") + ThinkingLine.time(seconds))
                    if !steps.isEmpty {
                        Image(systemName: "chevron.right").font(.system(size: 8.5, weight: .semibold))
                            .rotationEffect(.degrees(open ? 90 : 0))
                    }
                }
                .foregroundStyle(Violet.inkSoft)
            }
            .buttonStyle(Pill())
            .disabled(steps.isEmpty)
            if open {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(steps.enumerated()), id: \.offset) { _, step in StepPill(text: step, done: true) }
                }
                .transition(.resolve)
            }
        }
    }
}

/// One step as a pill: done steps quiet with a check, the live one raised with the orange dot (gentle.systems).
struct StepPill: View {
    let text: String
    var done = true
    /// a step that wrote code: a small code mark before the check, to say it opens the code
    var opensCode = false
    var codeOpen = false
    /// drawn inside a tile that is already there (the code step)
    var bare = false
    /// false: a step that waits for you (no check, no ring)
    var working = true
    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Text(text).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(done ? Violet.inkSoft : Violet.ink)
            Spacer(minLength: 8)
            if opensCode {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.left.forwardslash.chevron.right")
                    Image(systemName: "chevron.down").rotationEffect(.degrees(codeOpen ? 180 : 0))
                }
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Violet.inkSoft)
            }
            if done {
                Image(systemName: "checkmark").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(Violet.inkFaint)
            } else if working {
                // the step being worked on: the ring building, where the check will be
                AgentRing(mode: .build).frame(width: 18, height: 18)
            }
        }
        .font(Violet.text(14))
        .padding(.horizontal, Look.current == .studio ? 20 : 16)
        .padding(.vertical, 12)
        .frame(minHeight: Look.current == .studio ? 52 : 44)
        .background(RoundedRectangle(cornerRadius: Look.current == .violet ? 6 : (Look.current == .studio ? 18 : 14), style: .continuous)
            .fill(bare ? .clear : (done ? Violet.fill : Violet.raised)))
        .frame(maxWidth: 440, alignment: .leading)
        .contentShape(Rectangle())
    }
}

/// A plan: the agent's steps in one tile, as it works through them. Done ones carry a check, the one it is on the
/// ring at work, the ones to come a dashed circle; the words go from soft to full ink as they become current. A step
/// that opens (the one that writes the code) holds what it made inside the same tile.
enum PlanState: Equatable { case done, now, next, failed }
struct PlanStep: Identifiable, Equatable { let id: Int; var text: String; var state: PlanState; var opens = false }
/// The earlier steps of a long plan, folded into one line that opens them: what the line says, and its key.
struct PlanFold { let label: String; let open: Bool; let toggle: () -> Void }

struct PlanCard<Detail: View>: View {
    typealias State = PlanState
    typealias Step = PlanStep
    let steps: [Step]
    var title: String? = nil
    var open: Binding<Bool>? = nil
    /// the height of what a step opens (the code: 240, with its margin)
    var detailHeight: CGFloat = 246
    /// a long plan's earlier steps, folded: only the steps given are drawn
    var fold: PlanFold? = nil
    @ViewBuilder var detail: () -> Detail

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let title {
                Text(title).font(Violet.text(12).weight(.medium)).foregroundStyle(Violet.inkSoft)
                    .padding(.horizontal, 18).padding(.top, 14).padding(.bottom, 2)
            }
            if let fold {
                Button(action: fold.toggle) {
                    HStack(alignment: .center, spacing: 12) {
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                            .rotationEffect(.degrees(fold.open ? 90 : 0)).frame(width: 18, height: 18)
                        Text(fold.label).font(Violet.text(14))
                        Spacer(minLength: 8)
                    }
                    .foregroundStyle(Violet.inkSoft)
                    .padding(.horizontal, 18)
                    .frame(minHeight: 40)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .geometryGroup()
            }
            ForEach(steps) { step in
                // each step, and the code it opens, moves as one when the code opens above it (as the missions do)
                row(step).geometryGroup()
                if step.opens, let open {
                    // The code's own space opens and the code is clipped to it: as it fades in it never lies over
                    // the steps or the keys below, it is uncovered from the top as the space grows.
                    Color.clear
                        .frame(height: open.wrappedValue ? detailHeight : 0)
                        .frame(maxWidth: .infinity)
                        .overlay(alignment: .top) {
                            if open.wrappedValue {
                                detail().padding(.horizontal, 6).padding(.bottom, 6)
                                    .frame(height: detailHeight, alignment: .top)
                                    .transition(.opacity)
                            }
                        }
                        .clipped()
                        .geometryGroup()
                }
            }
        }
        .padding(.vertical, 6)
        .frame(maxWidth: 440, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Look.current == .violet ? 6 : 18, style: .continuous).fill(Violet.raised))
    }

    @ViewBuilder private func row(_ step: Step) -> some View {
        let line = HStack(alignment: .center, spacing: 12) {
            mark(step.state).frame(width: 18, height: 18)
            Text(step.text)
                .font(Violet.text(14))
                // the step it is on in full ink; what is done and what comes, softer
                .foregroundStyle(step.state == .now || step.state == .failed ? Violet.ink : Violet.inkSoft)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if step.opens, let open {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.left.forwardslash.chevron.right")
                    Image(systemName: "chevron.down").rotationEffect(.degrees(open.wrappedValue ? 180 : 0))
                }
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Violet.inkSoft)
            }
        }
        .padding(.horizontal, 18)
        .frame(minHeight: 40)
        .contentShape(Rectangle())
        if step.opens, let open {
            Button { withAnimation(.spring(response: 0.36 * Violet.slow, dampingFraction: 1)) { open.wrappedValue.toggle() } } label: { line }
                .buttonStyle(.plain)
                .help(open.wrappedValue ? "Hide the code" : "Show the code")
        } else {
            line
        }
    }

    @ViewBuilder private func mark(_ state: State) -> some View {
        switch state {
        case .done:
            Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(Violet.inkSoft)
        case .now:
            AgentRing(mode: .build)
        case .next:
            Circle().strokeBorder(Violet.inkFaint, style: StrokeStyle(lineWidth: 1.3, dash: [2.2, 2.2])).padding(2)
        case .failed:
            Image(systemName: "exclamationmark").font(.system(size: 11, weight: .bold)).foregroundStyle(Violet.ink)
        }
    }
}

extension PlanCard where Detail == EmptyView {
    init(steps: [Step], title: String? = nil) {
        self.init(steps: steps, title: title, open: nil, fold: nil, detail: { EmptyView() })
    }
}

/// A build: its name, the steps it has taken as pills, the one it is on live, and the one thing to do next.
/// The key over the bar when you have scrolled up: the ring at work while the agent works, an arrow once it is
/// done; either way a tap glides back to the latest.
struct BackToLatestKey: View {
    let working: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            ZStack {
                if working {
                    AgentRing(mode: .think).frame(width: 22, height: 22).transition(.opacity.combined(with: .scale(scale: 0.6)))
                } else {
                    Image(systemName: "arrow.down").transition(.opacity.combined(with: .scale(scale: 0.6)))
                }
            }
            .animation(Violet.spring, value: working)
        }
        .buttonStyle(RoundKey(dark: false, size: 36))
        .background(Violet.round.fill(Violet.raised))
        .shadow(color: .black.opacity(Look.current == .liquid ? 0.08 : 0), radius: 6, y: 2)
        .help(working ? "Your agent is working: back to the latest" : "Back to the latest")
        .accessibilityLabel(working ? "Agent working. Back to the latest" : "Back to the latest")
    }
}

/// "Share with a friend": the app itself (the file the Mac built) through the Mac's share sheet, with a line saying
/// what it is. Shown only when there is a file to send.
struct ShareWithFriend: View {
    let build: BuildCardState
    var height: CGFloat = 40
    var body: some View {
        if let file = build.file {
            ShareLink(item: file, subject: Text(build.name),
                      message: Text("I made \(build.name) for my Violet phone with my agent. Open it with Violet to try it.")) {
                Label("Share with a friend", systemImage: "square.and.arrow.up")
            }
            .buttonStyle(Pill(kind: .raised, height: height))
        }
    }
}

/// Captures the app and destination shown in a review, then rejects a changed selection.
@MainActor
struct ReviewedAppSend {
    let appName: String
    let title: String
    let fileURL: URL?
    let phoneKey: String
    let phoneName: String
    let online: Bool
    private let candidate: StagedPromotion?
    private let fileSize: Int?
    private let fileDate: Date?

    init?(appName: String, title: String, fileURL: URL?, promotionID: String? = nil) {
        let host = AppDelegate.shared
        guard let phone = host.physicalPhone else { return nil }
        let service = host.promotionService
        let current = promotionID.flatMap { service.promotion(id: $0) }
            ?? service.latestPromotion(kind: .app, targetName: appName)
        guard current == nil || (current?.kind == .app && current?.targetName == appName) else { return nil }
        self.candidate = current
        self.appName = appName
        let active = current.flatMap { $0.state.isActive ? $0 : nil }
        self.title = active?.title ?? title
        self.fileURL = active?.artifactPath.map { URL(fileURLWithPath: $0) } ?? fileURL
        self.phoneKey = phone.key
        self.phoneName = phone.displayName
        self.online = host.physicalTenant?.online ?? false
        let values = try? self.fileURL?.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        self.fileSize = values?.fileSize
        self.fileDate = values?.contentModificationDate
    }

    var titleText: String { "Send \(title) to \(phoneName)?" }
    var actionTitle: String { online ? "Send" : "Send when connected" }
    var detail: String {
        online ? "Your phone will show this app for installation." : "This app will be sent when \(phoneName) reconnects."
    }

    func send(done: @escaping (Bool, String) -> Void) {
        let host = AppDelegate.shared
        guard host.physicalPhone?.key == phoneKey else {
            done(false, "The selected phone changed. Review the destination again.")
            return
        }
        let service = host.promotionService
        guard online == (host.physicalTenant?.online ?? false) else {
            done(false, "The connection changed. Review the app again.")
            return
        }
        guard !service.activePromotions.contains(where: { $0.state == .queued || $0.state == .promoting }) else {
            done(false, "Finish the previous send on your phone or check its progress in Preview.")
            return
        }
        let latest = service.latestPromotion(kind: .app, targetName: appName)
        guard latest?.id == candidate?.id, latest?.revision == candidate?.revision,
              latest?.localSeq == candidate?.localSeq, latest?.state == candidate?.state else {
            done(false, "This app changed while the review was open. Review the latest version again.")
            return
        }
        if let candidate, candidate.targetPhoneKey != nil && candidate.targetPhoneKey != phoneKey {
            done(false, "This change belongs to another phone. Review it with that phone selected.")
            return
        }
        if let candidate, ![PromotionState.staged, .failed, .dismissed].contains(candidate.state) {
            done(false, "This version has already been sent or replaced. Check its current status before sending again.")
            return
        }
        let values = try? fileURL?.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        guard values?.fileSize == fileSize, values?.contentModificationDate == fileDate else {
            done(false, "The app was rebuilt while the review was open. Review the latest version again.")
            return
        }
        let promo: StagedPromotion
        if let candidate, candidate.state.isActive {
            promo = candidate
        } else {
            promo = service.stage(kind: .app, targetName: appName, title: title,
                summary: "Built on this Mac", artifactPath: fileURL?.path,
                workspacePath: host.emulatorTenant?.workspace.path)
        }
        host.promoteDraftToPhysicalPhone(id: promo.id, done: done)
    }
}

/// Reusable promotion button for BuildRow and other surfaces.
/// Review names the app and selected phone before sending.
struct PromoteToPhoneButton: View {
    let appName: String
    let title: String
    let fileURL: URL?
    var promotionID: String? = nil
    var accessibilityID: String = "chat.build.review"
    var onNotice: ((String) -> Void)? = nil

    @ObservedObject private var host = AppDelegate.shared
    @ObservedObject private var promotions = AppDelegate.shared.promotionService
    @State private var sending = false
    @State private var review: ReviewedAppSend?
    @State private var reviewing = false

    private var matchedPromotion: StagedPromotion? {
        if let promotionID, let exact = promotions.promotion(id: promotionID) { return exact }
        return promotions.latestPromotion(kind: .app, targetName: appName)
    }

    var body: some View {
        if let physical = host.physicalPhone {
            let online = host.physicalTenant?.online ?? false
            let state = matchedPromotion?.state
            let canSend = (state == nil || state == .staged || state == .failed || state == .dismissed)
                && (matchedPromotion?.targetPhoneKey == nil || matchedPromotion?.targetPhoneKey == physical.key)
            Button {
                review = ReviewedAppSend(appName: appName, title: title, fileURL: fileURL, promotionID: promotionID)
                reviewing = review != nil
            } label: {
                Label(buttonTitle(state, online: online), systemImage: state == .promoted ? "checkmark.circle" : "paperplane")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(sending || !canSend)
            .accessibilityIdentifier(accessibilityID)
            .help("Review sending \(title) to \(physical.displayName)")
            .confirmationDialog(review?.titleText ?? "Send to phone?", isPresented: $reviewing, titleVisibility: .visible) {
                Button(review?.actionTitle ?? "Send") { send() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(review?.detail ?? "Review the app and destination before sending.")
            }
        }
    }

    private func send() {
        guard let review else { return }
        sending = true
        onNotice?("")
        review.send { _, message in
            sending = false
            onNotice?(message)
        }
    }

    private func buttonTitle(_ state: PromotionState?, online: Bool) -> String {
        if sending { return "Sending…" }
        if let key = matchedPromotion?.targetPhoneKey, key != host.physicalPhone?.key { return "For another phone" }
        switch state {
        case .queued: return "Queued for phone"
        case .offered: return "Continue on phone"
        case .promoting: return "Sending…"
        case .promoted: return "Installed on phone"
        case .superseded: return "Newer version available"
        case .failed: return "Retry Send"
        default: return online ? "Send to phone" : "Send when connected"
        }
    }
}

private struct BuildRow: View {
    let id: String
    let build: BuildCardState
    /// the phone it is for, as a value: the row does not watch the host
    var device: PairedPhone? = nil
    let stop: () -> Void
    let retry: () -> Void
    let share: () -> Void
    /// opens the app on the phone, when the Mac knows its name there
    var open: (() -> Void)? = nil
    @Environment(\.showPhone) private var showPhone
    /// the code inside the step that wrote it: closed until you open it
    @State private var codeOpen = false
    /// a long build shows its last few steps; this opens the earlier ones
    @State private var allSteps = false
    @State private var sendToVioletNotice: String?
    @State private var showingStudio = false

    var body: some View {
        steps.frame(maxWidth: 440, alignment: .leading)
    }

    private var steps: some View {
        VStack(alignment: .leading, spacing: 8) {
            // no ring here: the plan's step shows the ring at work, once
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Caps(label, color: build.status == .running ? Violet.live : Violet.inkSoft)
                // the app's name, never the brief it was built from
                Text(build.heading).font(Violet.text(15)).foregroundStyle(Violet.ink)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                time
            }
            // what was asked, when the agent handed over a brief: three lines of it
            if let asked = build.asked { AskedText(text: asked, size: 13) }
            // the work as one plan: what is done, what it is on, what comes; the code opens inside its step
            PlanCard(steps: plan, open: $codeOpen, fold: fold) { CodeBlock(code: build.code ?? "", live: running) }
                .padding(.top, 4)
            // checked and not installed yet: why, in a sentence (nothing when it is about to be)
            if build.waitsToInstall { WaitingToInstallReason().padding(.top, 2) }
            // what went wrong is said once, in a sentence (without a Mac plan the last step above is that sentence);
            // the rest of what the build said is folded under Details
            if build.needsYou, !build.detail.isEmpty {
                if build.macPlan {
                    Text(BuildName.firstSentence(build.detail, limit: Self.sentence)).font(Violet.text(13)).foregroundStyle(Violet.inkSoft)
                        .lineLimit(3).fixedSize(horizontal: false, vertical: true).textSelection(.enabled).padding(.top, 2)
                }
                FailureDetails(detail: build.detail, limit: Self.sentence)
            }
            HStack(spacing: 6) {
                switch build.status {
                case .done:
                    if build.installed {
                        Button {
                            // (the panel is the emulator's: opening on a phone must not start it)
                            if buildDevice?.isEmulator != false { showPhone() }
                            open?()
                        } label: { Label(openLabel, systemImage: buildDevice?.isEmulator == true ? "play.rectangle" : "iphone") }.buttonStyle(Pill(kind: .dark, height: 40))
                            .help(buildDevice.map { $0.isEmulator ? "Open in Preview" : "Open on \($0.displayName)" } ?? "Open this app")
                        if buildDevice?.isEmulator != false, let appName = build.appName {
                            PromoteToPhoneButton(
                                appName: appName,
                                title: build.name,
                                fileURL: build.file,
                                accessibilityID: "chat.build.\(id).review",
                                onNotice: { msg in
                                    sendToVioletNotice = msg.isEmpty ? nil : msg
                                }
                            )
                        }
                        Menu {
                            if build.appName != nil {
                                Button("Edit & Rebuild…") { showingStudio = true }
                                    .accessibilityIdentifier("chatBuildEditRebuildButton")
                            }
                            Button("Share to the Store", action: share)
                            ShareWithFriend(build: build)
                        } label: { Label("More", systemImage: "ellipsis") }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .accessibilityIdentifier("chat.build.\(id).more")
                    } else if build.waitsToInstall {
                        // installs it, or changes what stands in the way; no key when neither can be done
                        WaitingToInstallKey()
                    } else if build.isApp, !build.superseded {
                        ShowPreviewKey()
                    }
                case .failed, .stopped:
                    if let label = build.retryLabel {
                        Button(label.prefix(1).uppercased() + label.dropFirst(), action: retry).buttonStyle(Pill(kind: .dark, height: 40))
                            .accessibilityIdentifier("chat.build.\(id).retry")
                    }
                    if build.appName != nil {
                        Button { showingStudio = true } label: {
                            Label("Edit & Rebuild…", systemImage: "chevron.left.forwardslash.chevron.right")
                        }
                        .buttonStyle(Pill(kind: .raised, height: 40))
                        .accessibilityLabel("Edit & Rebuild")
                        .accessibilityIdentifier("chatBuildEditRebuildButton")
                    }
                case .running, .queued:
                    ShowPreviewKey()
                    if build.canStop { Button("Stop", action: stop).buttonStyle(Pill(kind: .raised, height: 40)) }
                }

            }
            .padding(.top, 2)
            .geometryGroup()
            if let sendToVioletNotice {
                Text(sendToVioletNotice).font(Violet.text(12.5)).foregroundStyle(Violet.inkSoft)
            }
        }
        // the card moves when a step comes or goes, never for each letter of code that arrives
        .animation(Violet.spring, value: motion)
        .sheet(isPresented: $showingStudio) {
            AppStudioSheet(
                initialWorkspace: AppDelegate.shared.emulatorTenant?.studioWorkspaceURL,
                initialAppName: build.appName,
                startInNewAppMode: false,
                close: { showingStudio = false }
            )
        }
    }

    private var buildDevice: PairedPhone? { device }

    /// the steps it reported as lines: each short, the same call in a row as one
    private var lines: [StepFold.Line] { StepFold.lines(build.steps) }

    /// the line that opens (or folds again) a long build's steps: how many so far, or what it did in all
    private var fold: PlanFold? {
        guard !build.macPlan, StepFold.folds(count: build.steps.count) else { return nil }
        let label = StepFold.label(steps: build.steps, lines: allSteps ? lines.count : 0, running: running, open: allSteps)
        return PlanFold(label: label, open: allSteps) { withAnimation(Violet.spring) { allSteps.toggle() } }
    }

    private var openLabel: String {
        guard let device = buildDevice else { return "Open app" }
        return device.isEmulator ? "Open in Preview" : "Open on phone"
    }

    private var installedLabel: String {
        guard let device = buildDevice else { return "Installed and ready to open" }
        return device.isEmulator ? "Installed in Preview" : "Installed on \(device.displayName)"
    }

    private var running: Bool { build.status == .running || build.status == .queued }

    /// The build as a plan. A build written on this Mac has four steps that are always the same; a build on the
    /// phone shows the steps it reported, then the one it is on.
    private var plan: [PlanStep] {
        let failed = build.status == .failed || build.status == .stopped
        func state(done: Bool, now: Bool) -> PlanState { done ? .done : now ? (failed ? .failed : .now) : .next }
        guard build.macPlan else {
            // (a folded build makes no views for the steps it hides: none of them once it has ended)
            var out = StepFold.shown(lines, steps: build.steps.count, running: running, open: allSteps)
                .map { PlanStep(id: $0.id, text: $0.shown, state: .done, opens: Self.writes($0.text) && build.code != nil) }
            let next = build.steps.count
            if running { out.append(PlanStep(id: next, text: liveStep, state: .now, opens: Self.writes(liveStep) && build.code != nil)) }
            // what went wrong, once, in one sentence
            if failed { out.append(PlanStep(id: next, text: reason, state: .failed)) }
            if build.status == .done {
                if build.isApp {
                    out.append(PlanStep(id: next, text: build.installed ? installedLabel : "Waiting to install in Preview", state: build.installed ? .done : .next))
                } else if !build.detail.isEmpty {
                    // something the agent did on the phone: how it ended, and nothing to install
                    out.append(PlanStep(id: next, text: BuildName.firstSentence(build.detail), state: .done))
                }
            }
            return out
        }
        let wrote = build.steps.first { $0.hasPrefix("Wrote it") }
        let checked = build.steps.contains("Checked it on this Mac")
        let fixing = build.steps.contains { $0.hasPrefix("Fixing") } && !checked
        let onPhone = build.installed && build.status == .done
        return [
            PlanStep(id: 0, text: wrote ?? (build.code == nil ? (running ? liveStep : "Write it") : liveStep),
                          state: state(done: wrote != nil && !fixing, now: wrote == nil || fixing), opens: build.code != nil),
            PlanStep(id: 1, text: checked ? "Checked it on this Mac" : fixing ? "Fixing what the check found" : "Check it on this Mac",
                          state: state(done: checked, now: wrote != nil && !checked && !fixing)),
            PlanStep(id: 2, text: onPhone ? installedLabel : build.superseded ? "A newer build took its place"
                          : build.status == .done ? "Waiting for Preview" : "Install in Preview",
                          state: state(done: onPhone, now: checked && !onPhone && running)),
        ]
    }
    private var motion: String { "\(build.status)|\(build.steps.count)|\(build.installed)|\(build.waitsToInstall)|\(codeOpen)|\(build.code == nil)|\(allSteps)" }
    private static func writes(_ step: String) -> Bool { step.lowercased().hasPrefix("wrote") || step.lowercased().hasPrefix("writ") }

    /// A step that writes code is one tile that opens: closed it says what it is doing, open it holds the code,
    /// live while it is written. Not a box of its own.
    @ViewBuilder private func codeOr(_ text: String, done: Bool, writes: Bool) -> some View {
        if writes, let code = build.code {
            let shape = RoundedRectangle(cornerRadius: Look.current == .violet ? 6 : (Look.current == .studio ? 18 : 14), style: .continuous)
            VStack(alignment: .leading, spacing: 0) {
                Button { withAnimation(Violet.spring) { codeOpen.toggle() } } label: {
                    StepPill(text: text, done: done, opensCode: true, codeOpen: codeOpen, bare: true)
                }
                .buttonStyle(.plain)
                .help(codeOpen ? "Hide the code" : "Show the code")
                if codeOpen {
                    CodeBlock(code: code, live: !done).padding(.bottom, 10)
                }
            }
            .frame(maxWidth: 440, alignment: .leading)
            .background(shape.fill(done ? Violet.fill : Violet.raised))
            .clipShape(shape)
        } else {
            StepPill(text: text, done: done)
        }
    }

    private var label: String {
        switch build.status {
        case .queued: return "Waiting"
        case .running where build.position == 3.5: return "Ready"
        case .running where build.position > 3.5 && build.position < 4: return "Installing"
        // (the Mac's own four steps write, then build; a builder's steps say what it is at)
        case .running: return !build.isApp ? "Working" : build.installed || !build.macPlan ? "Building" : "Writing"
        case .done: return build.installed ? "Built" : build.isApp ? "Written" : "Done"
        case .failed: return "Needs you"
        case .stopped: return "Stopped"
        }
    }

    /// what fits the two lines a step has
    private static let sentence = 110

    /// why it ended, in one sentence
    private var reason: String {
        let said = BuildName.firstSentence(build.detail, limit: Self.sentence)
        if !said.isEmpty { return said }
        return build.status == .stopped ? "Stopped before it finished" : "It stopped before it finished"
    }

    private var liveStep: String {
        if let code = build.code, build.detail.hasPrefix("Writing") {
            let n = code.split(separator: "\n", omittingEmptySubsequences: false).count
            return "Writing main.py · \(n) line\(n == 1 ? "" : "s")"
        }
        return liveWords
    }

    private var liveWords: String {
        if build.status == .queued { return "Waiting for the builder" }
        let stage = Int(build.position.rounded())
        let words = ["Listening", "Looking in the store", "Writing it", "Building it", "Putting it on your phone", "Sharing it"]
        let said = StepFold.tidy(build.detail, limit: 120)
        return said.isEmpty ? words[min(max(stage, 0), words.count - 1)] : said
    }

    @ViewBuilder private var time: some View {
        if build.status == .running, let started = build.started {
            TimelineView(.periodic(from: .now, by: 1)) { t in
                Text(ThinkingLine.time(t.date.timeIntervalSince(started))).font(Violet.text(12.5).monospacedDigit()).foregroundStyle(Violet.inkFaint)
            }
        } else if let s = build.seconds {
            Text(ThinkingLine.time(s)).font(Violet.text(12.5).monospacedDigit()).foregroundStyle(Violet.inkFaint)
        }
    }
}

/// A yes the agent needs before it acts: the exact action and three answers.
private struct ApprovalCard: View {
    let approval: ApprovalState
    let once: () -> Void
    let always: () -> Void
    let deny: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Caps("Needs your yes", color: Violet.live)
            Text(approval.title).font(Violet.text(16)).foregroundStyle(Violet.ink)
            Text(approval.detail).font(Violet.text(13.5)).foregroundStyle(Violet.inkSoft)
                .lineSpacing(2).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                Spacer()
                Button("Not now", action: deny).buttonStyle(Pill())
                    .accessibilityIdentifier("chat.approval.deny")
                Button("Always on this phone", action: always).buttonStyle(Pill())
                    .accessibilityIdentifier("chat.approval.always")
                Button("Allow", action: once).buttonStyle(Pill(kind: .dark)).keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("chat.approval.allow")
            }
            .padding(.top, 6)
        }
        .padding(18)
        .background(RoundedRectangle(cornerRadius: Violet.card, style: .continuous).fill(Violet.raised))
    }
}

/// The queue: messages waiting for the agent to finish (Cmd-Return), on a tray joined to the composer's top. Each
/// can go now or be taken out.
private struct QueueTray: View {
    let queued: [QueuedMessage]
    let sendNow: (UUID) -> Void
    let remove: (UUID) -> Void

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(queued.enumerated()), id: \.element.id) { i, q in
                if i > 0 { Rectangle().fill(Violet.line).frame(height: 1).padding(.horizontal, 12) }
                HStack(spacing: 10) {
                    Image(systemName: "arrow.turn.down.right").font(.system(size: 10, weight: .medium)).foregroundStyle(Violet.inkFaint)
                    Text(q.text).foregroundStyle(Violet.inkSoft).lineLimit(1)
                    Spacer(minLength: 8)
                    Button("Send now") { sendNow(q.id) }
                        .buttonStyle(.plain)
                        .foregroundStyle(Violet.ink)
                    Button { remove(q.id) } label: {
                        Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)).frame(width: 18, height: 18)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Violet.inkFaint)
                    .accessibilityLabel("Take it out of the queue")
                }
                .font(Violet.text(13))
                .padding(.horizontal, 14)
                .frame(height: 34)
                .transition(.opacity)
            }
        }
        .padding(.bottom, 6)
        .background(
            UnevenRoundedRectangle(topLeadingRadius: Look.current == .violet ? 6 : 14, bottomLeadingRadius: 0,
                                   bottomTrailingRadius: 0, topTrailingRadius: Look.current == .violet ? 6 : 14, style: .continuous)
                .fill(Violet.fill)
        )
        .padding(.bottom, -6)
        .animation(Violet.spring, value: queued)
    }
}

/// Content fades under the top of the window instead of a line (Apple's scroll edge, where the system has it).
private struct SoftEdges: ViewModifier {
    func body(content: Content) -> some View {
        // a plain fade into the ground at the top edge; the system's soft edge is a blur, and studio has no glass
        content.mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.05),
                                            .init(color: .black, location: 1)], startPoint: .top, endPoint: .bottom))
    }
}

/// The mission a chat took on, at the top of it: a flag, what it is and what it is worth, and where it stands.
private struct MissionBanner: View {
    let mission: Mission
    let builds: [BuildCardState]

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "flag").font(.system(size: 16, weight: .regular)).foregroundStyle(Violet.ink)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 3) {
                Text("Mission taken on · \(mission.kind.rawValue)").font(Violet.text(12.5)).foregroundStyle(Violet.inkSoft)
                Text(mission.name).font(Violet.text(17)).foregroundStyle(Violet.ink).lineLimit(1)
            }
            Spacer(minLength: 8)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text("\(mission.points)").font(Violet.display(26)).monospacedDigit()
                Text("pt").font(Violet.text(12)).foregroundStyle(Violet.inkSoft)
            }
            .foregroundStyle(Violet.ink)
            HStack(spacing: 7) {
                if stage == "Building" { LiveDot() }
                Text(stage).contentTransition(.opacity)
            }
            .font(Violet.text(13))
            .foregroundStyle(Violet.ink)
            .padding(.horizontal, 12)
            .frame(height: 30)
            .background(Violet.pill.fill(Violet.fill))
            .animation(Violet.spring, value: stage)
        }
        .padding(.leading, 18)
        .padding(.trailing, 12)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: Violet.card, style: .continuous).fill(Violet.raised))
        .overlay(RoundedRectangle(cornerRadius: Violet.card, style: .continuous).strokeBorder(Violet.edge, lineWidth: 1))
    }

    private var stage: String {
        if builds.contains(where: { $0.status == .running || $0.status == .queued }) { return "Building" }
        if builds.contains(where: { $0.status == .done }) { return "Built · share it to earn" }
        if builds.contains(where: { $0.status == .failed }) { return "Needs you" }
        if mission.openEnded { return "Choosing the idea" }
        return mission.kind == .apps ? "Starting" : "Planning"
    }
}



/// The chat's chapters on its right edge, as ChatGPT marks a long conversation: a short line for each thing you
/// asked. The lines swell under the pointer like a magnifier; the one you are on is ink, and one card beside it says
/// what you asked and how the answer began. The card glides from line to line. Click to go there.
private struct ChapterRail: View, Equatable {
    struct Chapter: Identifiable, Equatable { let id: String; let ask: String; let reply: String }
    let chapters: [Chapter]
    let jump: (String) -> Void
    /// the same asks draw the same lines (the jump goes through the conversation's own keys, which stay current)
    static func == (a: Self, b: Self) -> Bool { a.chapters == b.chapters }
    @State private var open = false
    @State private var over: String?
    /// the pointer on the lines or the list, and in the margin around them while the list is open
    @State private var inRail = false
    @State private var inMargin = false
    @State private var closing: DispatchWorkItem?

    /// Open while the pointer is on the rail, the list or a small margin round them; closed a fifth of a second after
    /// it leaves (coming back cancels that), so an overshoot is forgiven but leaving on purpose closes it at once.
    private func follow() {
        if inRail || inMargin {
            closing?.cancel()
            closing = nil
            if !open { withAnimation(.easeOut(duration: 0.14)) { open = true } }
        } else if closing == nil {
            let close = DispatchWorkItem {
                withAnimation(.easeOut(duration: 0.14)) { open = false }
                over = nil
                closing = nil
            }
            closing = close
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: close)
        }
    }

    /// the most lines drawn: a long chat keeps a line for each of its latest asks, under one short line for the rest
    static let most = 12

    /// The lines for the latest `count` asks, with how many earlier ones there are over them.
    private func lines(_ count: Int) -> some View {
        let shown = chapters.suffix(count)
        return VStack(alignment: .trailing, spacing: 7) {
            if chapters.count > shown.count {
                // the earlier asks, as one shorter line (hover lists them all)
                Capsule().fill(Violet.inkFaint.opacity(0.5))
                    .frame(width: 7, height: 2)
                    .accessibilityLabel("\(chapters.count - shown.count) earlier asks")
            }
            ForEach(shown) { c in
                Capsule().fill(over == c.id ? Violet.ink : Violet.inkFaint)
                    .frame(width: 14, height: 2)
            }
        }
        .padding(.vertical, 8).padding(.horizontal, 4)
        .contentShape(Rectangle())
    }

    // Hovering the lines opens every question asked, as a list beside them; the one under the pointer is tinted and
    // its line darkens. Nothing moves but the list fading in, and the hovered row's tint. A long chat's list
    // scrolls inside its card, from the latest ask up, and its lines never run past the conversation's height.
    var body: some View {
        if chapters.count >= 2 {
            HStack(alignment: .center, spacing: 10) {
                if open {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(chapters) { c in
                                Button { jump(c.id) } label: {
                                    Text(c.ask.prefix(120).replacingOccurrences(of: "\n", with: " "))
                                        .font(Violet.text(13)).lineLimit(1)
                                        .foregroundStyle(over == c.id ? Violet.ink : Violet.inkSoft)
                                        .frame(width: 240, alignment: .leading)
                                        .padding(.horizontal, 12).frame(height: 32)
                                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .fill(over == c.id ? Violet.hoverTint : .clear))
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .onHover { if $0 { over = c.id } }
                                .accessibilityIdentifier("chat.chapter")
                            }
                        }
                        .padding(6)
                    }
                    .scrollIndicators(.never)
                    .defaultScrollAnchor(.bottom)
                    // nine asks tall at most; a shorter list is as tall as it is
                    .frame(width: 276, height: min(CGFloat(chapters.count), 9) * 34 + 10)
                    .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Violet.raised))
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Violet.edge, lineWidth: 1))
                    .transition(.opacity)
                }
                // as many lines as the height has room for
                ViewThatFits(in: .vertical) {
                    lines(Self.most)
                    lines(Self.most / 2)
                    lines(Self.most / 4)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Chapters: \(chapters.count) asks")
                // without a pointer (VoiceOver, a test): pressing the lines opens and closes the list
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { withAnimation(.easeOut(duration: 0.14)) { open.toggle() } }
                .accessibilityIdentifier("chat.chapters")
            }
            // the gap between the lines and the list belongs to them, so crossing it never counts as leaving
            .contentShape(Rectangle())
            .onHover { inside in inRail = inside; follow() }
            // While open, a small margin forgives an overshoot (hover intent, not a trap): 10 above, below and on the
            // list's side, 18 towards the window's edge, where the pointer tends to run past the lines.
            .background {
                if open {
                    Color.clear
                        .contentShape(Rectangle())
                        .padding(EdgeInsets(top: -10, leading: -10, bottom: -10, trailing: -18))
                        .onHover { inside in inMargin = inside; follow() }
                }
            }
            .animation(.easeOut(duration: 0.1), value: over)
        }
    }
}


/// An app the agent proposes: its name, what it is, and the one next step. With a phone (or the emulator) paired
/// it builds there; without one it offers the emulator or your phone. Nothing else.
private struct ProposalCard: View {
    let title: String
    let brief: String
    let build: ((String, String) -> Void)?
    let pair: () -> Void
    let ask: (String) -> Void
    @Environment(\.showPhone) private var showPhone
    @State private var started = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(Violet.text(18)).foregroundStyle(Violet.ink)
                Text(brief).font(Violet.text(14)).foregroundStyle(Violet.inkSoft).lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                if started {
                    AgentRing(mode: .load).frame(width: 18, height: 18)
                    Text("Building it").font(Violet.text(13.5)).foregroundStyle(Violet.ink)
                } else if let build {
                    Button { withAnimation(Violet.spring) { started = true }; build(title, brief); showPhone() } label: {
                        Label("Build it", systemImage: "hammer")
                    }
                    .buttonStyle(Pill(kind: .dark, height: 34))
                } else {
                    Button(action: showPhone) { Label("Build it on the emulator", systemImage: "iphone") }
                        .buttonStyle(Pill(kind: .dark, height: 34))
                        .help("The emulator is a Violet phone on this Mac. Start it, connect it once, and it builds there.")
                    Button("Pair your phone", action: pair).buttonStyle(Pill(kind: .raised, height: 34))
                }
            }
            .animation(Violet.spring, value: started)
        }
        .padding(20)
        .frame(maxWidth: 520, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Violet.card, style: .continuous).fill(Violet.raised))
        .overlay(RoundedRectangle(cornerRadius: Violet.card, style: .continuous).strokeBorder(Violet.edge, lineWidth: 1))
    }
}


/// The source a build is writing, as it is written: monospaced, the newest lines in view.
private struct CodeView: View {
    let code: String
    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                Text(code)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(Violet.ink)
                    .lineSpacing(2)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                Color.clear.frame(height: 1).id("end")
            }
            .onAppear { proxy.scrollTo("end", anchor: .bottom) }
            .onChange(of: code) { _, _ in withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("end", anchor: .bottom) } }
        }
        .frame(width: 520, height: 420)
        .background(Violet.raised)
    }
}


/// The code, as an editor shows it: numbered lines in a box of one height. While it is written the newest line stays
/// in view and each line simply arrives below the last; nothing fades or slides, so what you see is what came in.
/// Written, it can be scrolled and selected.
private struct CodeBlock: View {
    let code: String
    let live: Bool
    var body: some View {
        let lines = code.split(separator: "\n", omittingEmptySubsequences: false)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 3) {
                ForEach(lines.indices, id: \.self) { i in
                    HStack(alignment: .firstTextBaseline, spacing: 14) {
                        Text("\(i + 1)").foregroundStyle(Violet.inkFaint).frame(width: 24, alignment: .trailing)
                        Text(lines[i].isEmpty ? " " : String(lines[i])).foregroundStyle(Violet.ink)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .font(.system(size: 11.5, design: .monospaced))
            .padding(.vertical, 8).padding(.trailing, 18).padding(.leading, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .defaultScrollAnchor(live ? .bottom : .top)
        .defaultScrollAnchor(live ? .bottom : .top, for: .sizeChanges)
        .frame(height: 240)
        .frame(maxWidth: .infinity)
        // the lines that scroll under the step's own words fade there, inside the one tile
        .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.06),
                                     .init(color: .black, location: 1)], startPoint: .top, endPoint: .bottom))
        .transaction { $0.animation = nil }
    }
}
