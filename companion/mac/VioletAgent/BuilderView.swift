// A builder: one app your agent builds, on a page of its own. While it runs: the ring at work, the app's name and
// time, the last steps it took and the one it is on. When it needs you (it failed, or you stopped it): what went
// wrong in one sentence, the keys to try again or dismiss it, a field to tell the agent what to change, and the
// long error and the steps folded away under them.
import AppKit
import SwiftUI

struct BuilderView: View {
    let builder: BuilderSummary
    var canOpenOnPhone: Bool = true
    var phoneName: String = "your phone"
    var openOnPhone: (() -> Void)? = nil
    var studioWorkspace: URL? = nil
    var canSendToViolet: Bool = false
    let stop: () -> Void
    let retry: () -> Void
    let share: () -> Void
    /// what was written on this page for the agent: it goes to the chat
    var tell: (String) -> Void = { _ in }
    var dismiss: () -> Void = {}

    @State private var sendNotice: String?
    @State private var showingStudio = false
    @State private var stepsOpen = false

    private var build: BuildCardState { builder.build }
    private var running: Bool { build.status == .running || build.status == .queued }
    private var originLabel: String { builder.origin.isEmulator ? "Preview" : builder.origin.displayLabel }
    /// the page moves when the build's state or the count of its steps changes, not for each word of them
    private var motion: String { "\(build.status)|\(build.steps.count)|\(stepsOpen)" }
    @Environment(\.showPhone) private var showPhone
    /// the one width of the page's tiles (the reply, the error, the steps): the chat's card width
    static let measure: CGFloat = 440

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header
                if build.needsYou {
                    whatWentWrong
                } else {
                    progress.padding(.top, 26)
                }
                keys.padding(.top, 18)
                if let sendNotice {
                    Text(sendNotice)
                        .font(Violet.text(13))
                        .foregroundStyle(Violet.inkSoft)
                        .padding(.top, 10)
                }
                // once it has ended, the page is where you say what to change in it
                if !running {
                    BuilderReply(app: build.appName ?? build.name, send: tell).id(build.appName ?? build.name).frame(maxWidth: Self.measure, alignment: .leading).padding(.top, 22)
                }
                if build.needsYou { folded.padding(.top, 22) }
            }
            .padding(.top, 64)
            .padding(.bottom, 64)
            .padding(.horizontal, textInset)
            .frame(maxWidth: Violet.column, alignment: .leading)
            .padding(.horizontal, 32)
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.never)
        .background(Violet.ground)
        .sheet(isPresented: $showingStudio) {
            AppStudioSheet(
                initialWorkspace: studioWorkspace,
                initialAppName: build.appName,
                startInNewAppMode: false,
                close: { showingStudio = false }
            )
        }
    }

    // MARK: its name

    private var header: some View {
        HStack(alignment: .top, spacing: 18) {
            if running {
                AgentRing(mode: .build).frame(width: 84, height: 84)
            } else {
                // ended: its tile as on Your apps, at rest (no ring on a page where nothing is happening)
                Text(String(build.name.prefix(1)).uppercased()).font(Violet.display(22)).foregroundStyle(Violet.onChosenTile)
                    .frame(width: 44, height: 44)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Violet.chosenTile))
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 4) {
                    Caps(builder.stage, color: running ? Violet.live : Violet.inkSoft)
                    Text("· \(originLabel)" + (builder.tries > 1 ? " · \(builder.tries) tries" : ""))
                        .font(Violet.text(12).weight(.medium))
                        .foregroundStyle(Violet.inkSoft)
                }
                .lineLimit(1)
                Text(build.heading).font(Violet.display(28)).foregroundStyle(Violet.ink)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("builder.name")
                if let asked = build.asked { AskedText(text: asked) }
                time
            }
        }
        // the page's one measure: the name and what was asked end where the reply and the steps under them do
        .frame(maxWidth: Self.measure, alignment: .leading)
    }

    @ViewBuilder private var time: some View {
        if running, let started = build.started {
            TimelineView(.periodic(from: .now, by: 1)) { t in
                Text(ThinkingLine.time(t.date.timeIntervalSince(started))).font(Violet.text(13).monospacedDigit()).foregroundStyle(Violet.inkFaint)
            }
        } else if let s = build.seconds {
            // the label and the sentence say whether it failed or was stopped: this only says how long it ran
            Text((build.needsYou ? "Ran for " : "Took ") + ThinkingLine.time(s))
                .font(Violet.text(13).monospacedDigit()).foregroundStyle(Violet.inkFaint)
        }
    }

    // MARK: while it runs, and once it is done

    private var lines: [StepFold.Line] { StepFold.lines(build.steps) }

    /// A long build's steps behind one line: how many so far while it runs, what it did once it has ended.
    @ViewBuilder private func steps(_ lines: [StepFold.Line], failedLast: Bool = false) -> some View {
        FoldKey(title: StepFold.label(steps: build.steps, lines: lines.count, running: running, open: stepsOpen), open: stepsOpen) {
            withAnimation(Violet.spring) { stepsOpen.toggle() }
        }
        .accessibilityIdentifier("builder.steps")
        if stepsOpen {
            // as the chat draws a build's plan: what it did, checked, and the step it failed on when it failed on one
            let shown = lines.suffix(StepFold.most)
            PlanCard(steps: shown.map { PlanStep(id: $0.id, text: $0.shown, state: failedLast && $0.id == shown.last?.id ? .failed : .done) })
                .transition(.resolve)
        }
    }

    private var progress: some View {
        let lines = self.lines
        let folds = StepFold.folds(count: build.steps.count)
        return VStack(alignment: .leading, spacing: 8) {
            if folds { steps(lines) }
            // (a long build's earlier steps are behind the line above: here, the last few while it runs)
            if !folds || running {
                ForEach(folds ? Array(lines.suffix(StepFold.keep)) : lines) { line in
                    StepPill(text: line.shown, done: true).transition(.resolve)
                }
            }
            if running {
                StepPill(text: build.detail.isEmpty ? "Working" : BuildName.firstSentence(StepFold.tidy(build.detail)), done: false).transition(.resolve)
            }
            if build.status == .done {
                if build.installed {
                    StepPill(text: builder.isOfflineCached
                             ? "Installed on \(originLabel) (currently offline)"
                             : (builder.origin.isEmulator ? "Installed in Preview" : "Installed on \(originLabel)"),
                             done: true)
                } else {
                    // written with nowhere to put it yet: that step still waits (as its card in the chat says)
                    StepPill(text: build.superseded ? "A newer build took its place" : "Waiting for Preview", done: false, working: false)
                    // why it waits, in a sentence (the key below does what can be done about it)
                    if build.waitsToInstall { WaitingToInstallReason(size: 13.5).frame(maxWidth: Self.measure, alignment: .leading) }
                }
            }
        }
        .animation(Violet.spring, value: motion)
    }

    // MARK: when it needs you

    /// one sentence, in ink: the long error waits under Details
    @ViewBuilder private var whatWentWrong: some View {
        let summary = BuildName.firstSentence(build.detail)
        Text(summary.isEmpty ? (build.status == .stopped ? "You stopped it before it finished." : "It stopped before it finished.") : summary)
            .font(Violet.text(15)).foregroundStyle(Violet.ink).lineSpacing(2)
            .lineLimit(3).fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .frame(maxWidth: Self.measure, alignment: .leading)
            .padding(.top, 20)
            .accessibilityIdentifier("builder.reason")
    }

    /// The whole error and the steps it took, each folded until asked for.
    private var folded: some View {
        VStack(alignment: .leading, spacing: 8) {
            FailureDetails(detail: build.detail)
            if !build.steps.isEmpty { steps(lines, failedLast: build.status == .failed) }
        }
        .animation(Violet.spring, value: motion)
    }

    // MARK: the keys

    /// The keys at the full 40 of the chat's keys. In one row when they fit the page's measure; else the first on a
    /// row of its own and the rest under it, so no key loses its words.
    private var keys: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { firstKey; otherKeys }
            VStack(alignment: .leading, spacing: 8) { firstKey; HStack(spacing: 8) { otherKeys } }
        }
        .frame(maxWidth: Self.measure, alignment: .leading)
    }

    /// what the page is there for: open it, try again, watch it
    @ViewBuilder private var firstKey: some View {
        switch build.status {
        case .done:
            if build.installed, let openOnPhone {
                Button(action: openOnPhone) {
                    Label(canOpenOnPhone ? (builder.origin.isEmulator ? "Open in Preview" : "Open on phone") : "\(originLabel) is offline", systemImage: builder.origin.isEmulator ? "play.rectangle" : "iphone")
                }
                .buttonStyle(Pill(kind: .dark, height: 40))
                .disabled(!canOpenOnPhone)
                .accessibilityIdentifier("builder.open_on_phone")
                .help("Open on \(originLabel)")
            } else if build.waitsToInstall {
                WaitingToInstallKey()
            } else if !build.superseded {
                ShowPreviewKey()
            }
        case .failed, .stopped:
            // the one key with a tile here: beside it Dismiss is bare words, so in every look this is the first
            if let label = build.retryLabel {
                Button(action: retry) { Label(label.prefix(1).uppercased() + label.dropFirst(), systemImage: "arrow.clockwise") }
                    .buttonStyle(Pill(kind: .dark, height: 40))
                    .accessibilityIdentifier("builder.retry")
            }
        case .running, .queued:
            ShowPreviewKey()
        }
    }

    @ViewBuilder private var otherKeys: some View {
        switch build.status {
        case .done:
            if canSendToViolet, builder.origin.isEmulator, let appName = build.appName {
                PromoteToPhoneButton(appName: appName, title: build.name, fileURL: build.file,
                    accessibilityID: "builder.send_to_violet", onNotice: { sendNotice = $0 })
            }
            Menu {
                if build.appName != nil {
                    Button("Edit & Rebuild…") { showingStudio = true }
                        .accessibilityIdentifier("builderEditRebuildButton")
                }
                Button("Share to the Store", action: share)
                ShareWithFriend(build: build)
            } label: { Label("More", systemImage: "ellipsis") }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityIdentifier("builder.more")
        case .failed, .stopped:
            if build.appName != nil {
                Button { showingStudio = true } label: {
                    Label("Edit & Rebuild…", systemImage: "chevron.left.forwardslash.chevron.right")
                }
                .buttonStyle(Pill(kind: .raised, height: 40))
                .accessibilityLabel("Edit & Rebuild")
                .accessibilityIdentifier("builderEditRebuildButton")
            }
            Button("Dismiss", action: dismiss)
                .buttonStyle(.plain)
                .font(Violet.text(14)).foregroundStyle(Violet.inkSoft)
                .padding(.horizontal, 12).frame(height: 40).contentShape(Rectangle())
                .help("Take it off the sidebar and Your apps. Its card stays in the chat; nothing on your phone changes.")
                .accessibilityIdentifier("builder.dismiss")
        case .running, .queued:
            if build.canStop { Button("Stop", action: stop).buttonStyle(Pill(height: 40)).accessibilityIdentifier("builder.stop") }
        }
    }
}

/// What was asked for, under a build's name: three lines of it, and the rest when you ask.
struct AskedText: View {
    let text: String
    var size: CGFloat = 14
    @State private var whole = false
    /// the heights of the words as drawn and as they would be whole: when they differ, three lines cut them
    @State private var shown: CGFloat = 0
    @State private var full: CGFloat = 0

    var body: some View {
        let words = Text(text).font(Violet.text(size)).lineSpacing(2)
        VStack(alignment: .leading, spacing: 4) {
            words.foregroundStyle(Violet.inkSoft)
                .lineLimit(whole ? nil : 3)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { shown = $0 }
                // the same words cut to four lines, unseen, at the same width: only their height is wanted
                .background(alignment: .top) {
                    words.lineLimit(4).fixedSize(horizontal: false, vertical: true).hidden()
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { full = $0 }
                }
            // the key is there only when three lines cut the words at this width
            if whole || full > shown + 1 {
                Button(whole ? "Show less" : "Show all") { withAnimation(Violet.spring) { whole.toggle() } }
                    .buttonStyle(.plain).font(Violet.text(size - 1.5).weight(.medium)).foregroundStyle(Violet.inkSoft)
                    .accessibilityIdentifier("build.asked.toggle")
            }
        }
    }
}

/// A line that opens what is folded under it: its words and a chevron that turns.
struct FoldKey: View {
    let title: String
    let open: Bool
    let toggle: () -> Void
    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 6) {
                Text(title)
                Image(systemName: "chevron.right").font(.system(size: 8.5, weight: .semibold))
                    .rotationEffect(.degrees(open ? 90 : 0))
            }
            .foregroundStyle(Violet.inkSoft)
        }
        .buttonStyle(Pill())
        .accessibilityAddTraits(open ? .isSelected : [])
    }
}

/// What a build said when it stopped, beyond the one sentence already shown: folded under "Details"; opened, set
/// like code, to select or copy, and never taller than 200. Its lines are not wrapped (a compiler points at a
/// column with them): what does not fit scrolls inside its tile.
struct FailureDetails: View {
    let detail: String
    /// how long the sentence shown above it may be
    var limit = 160
    @State private var open = false
    @State private var copied = false

    var body: some View {
        // (nothing to open when the sentence is all the build said)
        if let more = BuildName.rest(of: detail, limit: limit) {
            VStack(alignment: .leading, spacing: 8) {
                FoldKey(title: "Details", open: open) { withAnimation(Violet.spring) { open.toggle() } }
                    .accessibilityIdentifier("build.details")
                if open { tile(more).transition(.resolve) }
            }
        }
    }

    private func tile(_ more: String) -> some View {
        let words = Text(more).font(.system(size: 12, design: .monospaced)).foregroundStyle(Violet.ink)
            .lineSpacing(2).textSelection(.enabled)
            .fixedSize()
            .padding(.horizontal, 16).padding(.bottom, 4)
        return VStack(alignment: .trailing, spacing: 6) {
            Button(copied ? "Copied" : "Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(detail.trimmingCharacters(in: .whitespacesAndNewlines), forType: .string)
                copied = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { copied = false }
            }
            .buttonStyle(Pill())
            .padding(.top, 10).padding(.trailing, 10)
            ViewThatFits {
                words.frame(maxWidth: .infinity, alignment: .leading)
                ScrollView([.horizontal, .vertical]) { words.padding(.bottom, 16).padding(.trailing, 12) }
                    .scrollIndicators(.automatic)
            }
            .frame(maxHeight: 200)
            .padding(.bottom, 10)
        }
        .frame(maxWidth: BuilderView.measure, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Violet.tile, style: .continuous).fill(Violet.raised))
        .clipShape(RoundedRectangle(cornerRadius: Violet.tile, style: .continuous))
    }
}

/// The field on a build's page: what you want changed, said where you are looking at it. What is typed is this
/// view's own, so a keystroke redraws the field and not the page.
private struct BuilderReply: View {
    let app: String
    let send: (String) -> Void
    @State private var text: String

    /// what was written on each app's page and not sent, while the app runs: it is still there when the page is
    /// left (Try again goes to the chat) and opened again
    private static var kept: [String: String] = [:]

    init(app: String, send: @escaping (String) -> Void) {
        self.app = app
        self.send = send
        _text = State(initialValue: Self.kept[app] ?? "")
    }

    private var empty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField("", text: $text, prompt: Text("Tell your agent what to change…"), axis: .vertical)
                .textFieldStyle(.plain)
                .accessibilityLabel("Tell your agent what to change")
                .accessibilityIdentifier("builder.reply")
                .font(Violet.text(15))
                .foregroundStyle(Violet.ink)
                .lineLimit(1...6)
                // Return sends; Shift-Return starts a new line (as in the chat)
                .onKeyPress(.return, phases: .down) { press in
                    if press.modifiers.contains(.shift) || press.modifiers.contains(.option) {
                        // where the caret is, not at the end
                        if !FieldEditor.newLine(in: text) { text.append("\n") }
                    } else { submit() }
                    return .handled
                }
                .padding(.vertical, 7)
                .onChange(of: text) { _, now in Self.kept[app] = now.isEmpty ? nil : now }
            Button(action: submit) { Image(systemName: "arrow.up") }
                .buttonStyle(ActionKey(tone: .ink))
                .disabled(empty)
                .opacity(empty ? 0.3 : 1)
                .help("Send it to your agent (Return)")
                .accessibilityLabel("Send")
                .accessibilityIdentifier("builder.reply.send")
        }
        .padding(.leading, 18)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: min(Violet.composer, 24), style: .continuous).fill(Violet.raised))
    }

    private func submit() {
        let said = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !said.isEmpty else { return }
        text = ""
        send(said)
    }
}

/// Your apps: everything your agent made or is making for your phone, as tiles; open one for its page.
struct AppsPage: View {
    let builders: [BuilderSummary]
    var emptyState: YourAppsCatalog.EmptyState = .nothingYet
    var isOfflineCached: Bool = false
    var canOpenOnPhone: Bool = true
    var phoneName: String = "your phone"
    var physicalVioletName: String? = nil
    let open: (String) -> Void
    var openApp: ((String) -> Void)? = nil
    var openBuilderApp: ((BuilderSummary) -> Void)? = nil
    var studioWorkspace: URL? = nil
    let missions: () -> Void
    @Environment(\.showPhone) private var showPhone
    @State private var reviewedSend: ReviewedAppSend?
    @State private var showingSendReview = false
    @State private var sendNotice: String?
    private struct StudioRequest: Identifiable {
        let id = UUID()
        var app: String? = nil
        var create = false
    }
    @State private var studioRequest: StudioRequest?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text("Your apps").font(Violet.display(34)).tracking(-0.34).foregroundStyle(Violet.ink)
                Text("Open an app in Preview or on your phone. Choose an app you made to edit or share it.")
                    .font(Violet.text(14.5)).foregroundStyle(Violet.inkSoft).lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 8).padding(.bottom, 16)
                HStack(spacing: 8) {
                    Button {
                        studioRequest = StudioRequest(create: true)
                    } label: {
                        Label("New App…", systemImage: "plus")
                    }
                    .buttonStyle(Pill(kind: .dark, height: 34))
                    .accessibilityLabel("New App")
                    .accessibilityIdentifier("appsPageNewAppButton")

                    Button {
                        studioRequest = StudioRequest(create: false)
                    } label: {
                        Label("App Studio…", systemImage: "hammer")
                    }
                    .buttonStyle(Pill(kind: .raised, height: 34))
                    .accessibilityLabel("App Studio")
                    .accessibilityIdentifier("appsPageAppStudioButton")
                }
                .padding(.bottom, 22)
                if let sendNotice, !sendNotice.isEmpty {
                    Text(sendNotice).font(Violet.text(12)).foregroundStyle(Violet.inkSoft)
                        .fixedSize(horizontal: false, vertical: true).padding(.bottom, 12)
                }
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("Made by your agent").font(Violet.text(12).weight(.medium)).foregroundStyle(Violet.inkSoft)
                    if isOfflineCached && !builders.isEmpty {
                        Text("· Showing last synced apps (\(phoneName) is offline)")
                            .font(Violet.text(12)).foregroundStyle(Violet.inkFaint)
                    }
                }
                .padding(.bottom, 10)
                if builders.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        switch emptyState {
                        case .syncing:
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("Checking apps on \(phoneName)…")
                                    .font(Violet.text(14)).foregroundStyle(Violet.inkSoft)
                            }
                        case .unavailable:
                            Text("Connect \(phoneName) to see the apps installed on it.")
                                .font(Violet.text(14)).foregroundStyle(Violet.inkSoft)
                            Button("See the missions", action: missions).buttonStyle(Pill(kind: .dark, height: 34))
                        case .nothingYet, .none:
                            Text("Nothing yet. Ask your agent for an app, or take on a mission and earn points for it.")
                                .font(Violet.text(14)).foregroundStyle(Violet.inkSoft)
                            Button("See the missions", action: missions).buttonStyle(Pill(kind: .dark, height: 34))
                        }
                    }
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 196), spacing: 12)], alignment: .leading, spacing: 12) {
                        ForEach(builders) { b in
                            Button { open(b.id) } label: { AppCard(builder: b) }
                                .buttonStyle(CardPress())
                                .contextMenu {
                                    if b.build.installed, let pkg = b.build.appName {
                                        if let openBuilderApp {
                                            Button("Open on \(b.origin.displayLabel)") { openBuilderApp(b) }
                                                .disabled(!b.canOpen)
                                        } else if let openApp {
                                            Button("Open on \(phoneName)") { openApp(pkg) }
                                                .disabled(!canOpenOnPhone)
                                        }
                                        if b.origin.isEmulator, physicalVioletName != nil {
                                            Button("Send to phone…") {
                                                reviewedSend = ReviewedAppSend(appName: pkg, title: b.build.name, fileURL: b.build.file)
                                                showingSendReview = reviewedSend != nil
                                            }
                                        }
                                        Button("Edit & Rebuild…") {
                                            studioRequest = StudioRequest(app: pkg)
                                        }
                                    }
                                }
                        }
                    }
                }
                Text("Built-in apps").font(Violet.text(12).weight(.medium)).foregroundStyle(Violet.inkSoft)
                    .padding(.top, 30).padding(.bottom, 12)
                // the phone's apps as its Home draws them: a tile each, the name at top left, the mark at bottom left
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 118), spacing: 6)], spacing: 6) {
                    ForEach(BuiltInApp.all) { app in
                        Button {
                            if canOpenOnPhone, let openApp {
                                openApp(app.packageName)
                            } else {
                                showPhone()
                            }
                        } label: { HomeTile(app: app) }
                            .buttonStyle(PressScale())
                            .accessibilityIdentifier("apps.builtin.\(app.packageName)")
                            .help(canOpenOnPhone ? "Open \(app.name) on \(phoneName)" : "Open the phone to try \(app.name)")
                    }
                }
            }
            .padding(.top, 72)
            .padding(.bottom, 96)
            .padding(.horizontal, textInset)
            .frame(maxWidth: Violet.column, alignment: .leading)
            .padding(.horizontal, 32)
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.never)
        .background(Violet.ground)
        .confirmationDialog(reviewedSend?.titleText ?? "Send to phone?", isPresented: $showingSendReview, titleVisibility: .visible) {
            Button(reviewedSend?.actionTitle ?? "Send") {
                reviewedSend?.send { _, message in sendNotice = message }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(reviewedSend?.detail ?? "Review the app and destination before sending.")
        }
        .sheet(item: $studioRequest) { request in
            AppStudioSheet(
                initialWorkspace: studioWorkspace,
                initialAppName: request.app,
                startInNewAppMode: request.create,
                close: { studioRequest = nil }
            )
        }
    }
}

/// One app as a card: its tile, as it stands on the phone's Home, its name and where it is.
private struct AppCard: View {
    let builder: BuilderSummary
    private var build: BuildCardState { builder.build }
    private var running: Bool { build.status == .running || build.status == .queued }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous).fill(running ? Violet.fill : Violet.chosenTile)
                    if running {
                        AgentRing(mode: .build).frame(width: 30, height: 30)
                    } else {
                        Text(String(build.name.prefix(1)).uppercased()).font(Violet.display(24)).foregroundStyle(Violet.onChosenTile)
                    }
                }
                .frame(width: 48, height: 48)
                Spacer()
                // (while it runs the ring in its tile says so: not a second one in the corner)
                if !running { BuilderGlyph(status: build.status) }
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(build.name).font(Violet.text(15)).foregroundStyle(Violet.ink).lineLimit(1)
                HStack(spacing: 4) {
                    Text(builder.origin.isEmulator ? "Preview" : builder.origin.displayLabel)
                        .font(Violet.text(11.5).weight(.medium))
                        .foregroundStyle(Violet.inkSoft)
                    Text("·")
                        .font(Violet.text(11.5))
                        .foregroundStyle(Violet.inkFaint)
                    Text(running ? builder.stage : (builder.isOfflineCached ? "Offline cache" : builder.line + (builder.tries > 1 ? " · \(builder.tries) tries" : "")))
                        .font(Violet.text(12))
                        .foregroundStyle(Violet.inkSoft)
                        .lineLimit(1)
                }
            }
        }
        // the same space at the top and the sides; at the foot a lane for a build's progress, the same on every card
        // so the grid's rows line up, with the bar in its middle and clear of the words above
        .padding([.top, .horizontal], 18)
        .padding(.bottom, 36)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .overlay(alignment: .bottom) {
            if running { BuildProgress(position: build.position).padding(.horizontal, 18).padding(.bottom, 16) }
        }
        .background(RoundedRectangle(cornerRadius: Violet.card, style: .continuous).fill(Violet.raised))
        .contentShape(RoundedRectangle(cornerRadius: Violet.card, style: .continuous))
    }
}

/// A card that is a key: 0.98 when pressed, a touch lighter under the pointer.
struct CardPress: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { PressBody(configuration: configuration) }
    private struct PressBody: View {
        let configuration: Configuration
        @State private var hover = false
        var body: some View {
            configuration.label
                .overlay(RoundedRectangle(cornerRadius: Violet.card, style: .continuous)
                    .fill(Look.current == .studio && hover ? Violet.hoverTint : .clear)
                    .animation(Violet.hover, value: hover))
                .overlay(RoundedRectangle(cornerRadius: Violet.card, style: .continuous)
                    .strokeBorder(Look.current == .studio ? .clear : Violet.line.opacity(hover ? 2 : 0), lineWidth: 1)
                    .animation(Violet.hover, value: hover))
                .scaleEffect(configuration.isPressed ? 0.98 : 1)
                .animation(Violet.press, value: configuration.isPressed)
                .onHover { hover = $0 }
        }
    }
}


/// The apps Violet comes with (apps/open), as they stand on the phone's Home.
struct BuiltInApp: Identifiable {
    let name: String
    let symbol: String
    var id: String { name }
    var packageName: String { name == "Browser" ? "ladybird" : name.lowercased() }

    static let all: [BuiltInApp] = [
        // (the agent is not a tile: it is the Ask the agent bar on Home)
        BuiltInApp(name: "Music", symbol: "music.note"),
        BuiltInApp(name: "Recorder", symbol: "waveform"), BuiltInApp(name: "Compass", symbol: "location.north.circle"),
        BuiltInApp(name: "Calculator", symbol: "plus.forwardslash.minus"), BuiltInApp(name: "Notes", symbol: "note.text"),
        BuiltInApp(name: "Maps", symbol: "map"), BuiltInApp(name: "Health", symbol: "heart"),
        BuiltInApp(name: "Chess", symbol: "checkerboard.rectangle"), BuiltInApp(name: "Arcade", symbol: "gamecontroller"),
        BuiltInApp(name: "Browser", symbol: "globe"), BuiltInApp(name: "Pixels", symbol: "square.grid.3x3"),
        BuiltInApp(name: "Store", symbol: "bag"), BuiltInApp(name: "Missions", symbol: "flag"),
        BuiltInApp(name: "Settings", symbol: "gearshape"),
    ]
}


/// One app as the phone's Home tile: its name at the top, its mark at the bottom, on a flat tile that darkens a
/// little under the pointer.
private struct HomeTile: View {
    let app: BuiltInApp
    @State private var hover = false
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(app.name).font(Violet.text(14)).foregroundStyle(Violet.ink).lineLimit(1)
            Spacer(minLength: 18)
            Image(systemName: app.symbol).font(.system(size: 20, weight: .light)).foregroundStyle(Violet.inkSoft)
        }
        .padding(16)
        .frame(maxWidth: .infinity, minHeight: 104, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: Violet.tile, style: .continuous).fill(Violet.raised))
        .overlay(RoundedRectangle(cornerRadius: Violet.tile, style: .continuous).fill(hover ? Violet.hoverTint : .clear)
            .animation(Violet.hover, value: hover))
        .contentShape(RoundedRectangle(cornerRadius: Violet.tile, style: .continuous))
        .onHover { hover = $0 }
    }
}

/// Studio App Editor sheet: create a Rust app or edit an existing workspace app's `src/main.rs`,
/// build it with the hermetic toolchain via `tools/agent_build.py`, install it onto the running
/// emulator via `Emulator.shared.installApp(...)`, and open it directly on the emulator.
struct AppStudioSheet: View {
    let initialWorkspace: URL?
    let initialAppName: String?
    let startInNewAppMode: Bool
    let close: () -> Void

    @ObservedObject private var emulator = Emulator.shared
    @Environment(\.showPhone) private var showPhone

    @State private var workspaceURL: URL?
    @State private var preparingWorkspace = true
    @State private var apps: [StudioUserApp] = []
    @State private var selectedAppName: String = ""
    @State private var creatingNewApp = false
    @State private var newAppName = ""
    @State private var newAppTitle = ""
    @State private var sourceText = ""
    @State private var loadedSourceText = ""
    @State private var busy = false
    @State private var statusMessage: String?
    @State private var statusIsError = false
    @State private var installedOnEmulator = false

    private var helper: UserAppWorkspaceHelper { HermeticToolchain.shared.userAppStudio }
    private var selectedApp: StudioUserApp? { apps.first { $0.name == selectedAppName } }
    private var isDirty: Bool { sourceText != loadedSourceText }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("App Studio")
                        .font(Violet.display(22))
                        .foregroundStyle(Violet.ink)
                    Text(HermeticToolchain.shared.statusLine)
                        .font(Violet.text(11.5))
                        .foregroundStyle(Violet.inkSoft)
                }
                Spacer()
                if busy || preparingWorkspace {
                    ProgressView().controlSize(.small)
                }
                Button("Done", action: close)
                    .buttonStyle(Pill(kind: .dark, height: 30))
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("appStudioDoneButton")
            }

            if preparingWorkspace {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Preparing Rust app workspace…")
                        .font(Violet.text(13))
                        .foregroundStyle(Violet.inkSoft)
                }
                .padding(.vertical, 12)
            } else {
                HStack(spacing: 10) {
                    if !apps.isEmpty {
                        Picker("App", selection: $selectedAppName) {
                            ForEach(apps) { app in
                                Text("\(app.title) (\(app.name))").tag(app.name)
                            }
                        }
                        .frame(maxWidth: 320)
                        .accessibilityLabel("Workspace App")
                        .accessibilityIdentifier("appStudioAppPicker")
                    } else {
                        Text("No Rust apps in workspace yet.")
                            .font(Violet.text(12.5))
                            .foregroundStyle(Violet.inkSoft)
                    }

                    Spacer()

                    Button(creatingNewApp ? "Cancel" : "New App…") {
                        creatingNewApp.toggle()
                    }
                    .buttonStyle(Pill(kind: .raised, height: 28))
                    .disabled(busy)
                    .accessibilityLabel(creatingNewApp ? "Cancel New App" : "New App")
                    .accessibilityIdentifier("appStudioToggleNewAppButton")
                }

                if creatingNewApp {
                    VStack(alignment: .leading, spacing: 8) {
                        Caps("NEW RUST APP")
                        HStack(spacing: 8) {
                            TextField("Folder name (e.g. counter)", text: $newAppName)
                                .textFieldStyle(.roundedBorder)
                                .frame(maxWidth: 210)
                                .accessibilityLabel("App Folder Name")
                                .accessibilityIdentifier("appStudioNewNameField")

                            TextField("Title (e.g. Counter)", text: $newAppTitle)
                                .textFieldStyle(.roundedBorder)
                                .frame(maxWidth: 220)
                                .accessibilityLabel("App Title")
                                .accessibilityIdentifier("appStudioNewTitleField")

                            Button("Create") { createNewApp() }
                                .buttonStyle(Pill(kind: .dark, height: 28))
                                .disabled(busy || newAppName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                .accessibilityLabel("Create Rust App")
                                .accessibilityIdentifier("appStudioCreateButton")
                        }
                        Text("Lowercase a–z, 0–9, _ or - (up to 12 chars). Uses the Violet Stopwatch Rust template.")
                            .font(Violet.text(11))
                            .foregroundStyle(Violet.inkSoft)
                    }
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Violet.fill))
                }

                if let app = selectedApp {
                    HStack(spacing: 6) {
                        Text("\(app.name)/src/main.rs")
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(Violet.inkSoft)
                        if isDirty {
                            Text("· Edited")
                                .font(Violet.text(11).weight(.medium))
                                .foregroundStyle(Violet.live)
                        }
                        Spacer()
                    }

                    TextEditor(text: $sourceText)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(Violet.ink)
                        .scrollContentBackground(.hidden)
                        .padding(8)
                        .frame(height: 240)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Violet.fill))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Violet.edge, lineWidth: 1))
                        .accessibilityLabel("App Source Editor")
                        .accessibilityIdentifier("appStudioSourceEditor")
                }
            }

            if let statusMessage {
                HStack(spacing: 8) {
                    Image(systemName: statusIsError ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(statusIsError ? Violet.problemInk : Violet.live)
                    Text(statusMessage)
                        .font(Violet.text(12.5))
                        .foregroundStyle(statusIsError ? Violet.problemInk : Violet.ink)
                        .lineLimit(3)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(statusIsError ? Violet.problemTile : Violet.fill)
                )
                .accessibilityIdentifier("appStudioStatusBanner")
            }

            HStack(spacing: 8) {
                Button { buildAndInstall() } label: {
                    Label(busy ? "Building…" : "Build & Install on Emulator", systemImage: "hammer.fill")
                }
                .buttonStyle(Pill(kind: .dark, height: 34))
                .disabled(busy || preparingWorkspace || selectedApp == nil)
                .accessibilityLabel("Build & Install on Emulator")
                .accessibilityIdentifier("appStudioBuildInstallButton")

                Button("Save") { saveCurrentSource() }
                    .buttonStyle(Pill(kind: .plain, height: 34))
                    .disabled(busy || selectedApp == nil || !isDirty)
                    .accessibilityLabel("Save App Source")
                    .accessibilityIdentifier("appStudioSaveButton")

                Spacer()

                Button { openOnEmulator() } label: {
                    Label("Open on Emulator", systemImage: "iphone")
                }
                .buttonStyle(Pill(kind: .raised, height: 34))
                .disabled(busy || selectedApp == nil || !emulator.on)
                .accessibilityLabel("Open on Emulator")
                .accessibilityIdentifier("appStudioOpenButton")
            }
        }
        .padding(22)
        .frame(width: 660)
        .background(Violet.ground)
        .onAppear {
            creatingNewApp = startInNewAppMode
            loadWorkspace()
        }
        .onChange(of: selectedAppName) { _, _ in
            loadSelectedSource()
        }
    }

    private func loadWorkspace() {
        preparingWorkspace = true
        let preferred = initialWorkspace
            ?? AppDelegate.shared.emulatorTenant?.workspace
            ?? AppDelegate.shared.tenants.values.first?.workspace
        Task { @MainActor in
            let resolved: (ok: Bool, workspace: URL, output: String) = await Task.detached(priority: .userInitiated) {
                if let preferred, UserAppWorkspaceHelper.isWorkspace(preferred) {
                    return (true, preferred, "")
                }
                return HermeticToolchain.shared.userAppStudio.ensureStudioWorkspace()
            }.value
            preparingWorkspace = false
            workspaceURL = resolved.workspace
            guard resolved.ok else {
                statusMessage = "Could not prepare app workspace: \(resolved.output.split(separator: "\n").last.map(String.init) ?? "unknown error")"
                statusIsError = true
                return
            }
            reloadApps(selecting: initialAppName)
        }
    }

    private func reloadApps(selecting target: String? = nil) {
        guard let ws = workspaceURL else { return }
        let found = UserAppWorkspaceHelper.apps(in: ws)
        apps = found
        if let target, found.contains(where: { $0.name == target }) {
            selectedAppName = target
        } else if !found.contains(where: { $0.name == selectedAppName }) {
            selectedAppName = found.first?.name ?? ""
        }
        loadSelectedSource()
    }

    private func loadSelectedSource() {
        guard let app = selectedApp else {
            sourceText = ""
            loadedSourceText = ""
            return
        }
        do {
            let text = try helper.readMain(app)
            loadedSourceText = text
            sourceText = text
        } catch {
            loadedSourceText = ""
            sourceText = ""
            statusMessage = error.localizedDescription
            statusIsError = true
        }
    }

    private func saveCurrentSource() {
        guard let app = selectedApp else { return }
        do {
            try helper.writeMain(app, contents: sourceText)
            loadedSourceText = sourceText
            statusMessage = "Saved \(app.name)/src/main.rs."
            statusIsError = false
        } catch {
            statusMessage = error.localizedDescription
            statusIsError = true
        }
    }

    private func createNewApp() {
        guard let ws = workspaceURL else { return }
        let rawName = newAppName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let rawTitle = newAppTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let created = try helper.createApp(name: rawName, title: rawTitle, in: ws)
            creatingNewApp = false
            newAppName = ""
            newAppTitle = ""
            reloadApps(selecting: created.name)
            statusMessage = "Created \(created.title) (\(created.name)) from template."
            statusIsError = false
        } catch {
            statusMessage = error.localizedDescription
            statusIsError = true
        }
    }

    private func buildAndInstall() {
        guard let ws = workspaceURL, let app = selectedApp else { return }
        busy = true
        statusMessage = nil
        statusIsError = false
        let currentSource = sourceText
        Task { @MainActor in
            defer { busy = false }
            do {
                if currentSource != loadedSourceText {
                    try helper.writeMain(app, contents: currentSource)
                    loadedSourceText = currentSource
                }
                let result = await Task.detached(priority: .userInitiated) {
                    HermeticToolchain.shared.userAppStudio.build(name: app.name, in: ws)
                }.value
                let secs = String(format: "%.1fs", result.seconds)
                guard result.ok, let builtPath = result.path else {
                    statusMessage = "Build failed (\(secs)): \(result.tail)"
                    statusIsError = true
                    return
                }
                let binaryData = try Data(contentsOf: URL(fileURLWithPath: builtPath))
                if emulator.ramInspector.isAttached {
                    let res = try await emulator.installApp(
                        name: app.name,
                        title: app.title,
                        bundleData: nil,
                        binaryData: binaryData,
                        manifestText: nil,
                        launch: false
                    )
                    installedOnEmulator = true
                    statusMessage = "Built \(app.title) in \(secs) and installed on emulator (\(res.method))."
                    statusIsError = false
                } else {
                    installedOnEmulator = false
                    statusMessage = "Built \(app.title) in \(secs). Start the emulator to install it."
                    statusIsError = false
                }
            } catch {
                statusMessage = error.localizedDescription
                statusIsError = true
            }
        }
    }

    private func openOnEmulator() {
        guard let app = selectedApp else { return }
        busy = true
        statusMessage = nil
        statusIsError = false
        showPhone()
        Task { @MainActor in
            defer { busy = false }
            do {
                _ = try await emulator.launchApp(name: app.name)
                statusMessage = "Opened \(app.title) on emulator."
                statusIsError = false
            } catch {
                statusMessage = error.localizedDescription
                statusIsError = true
            }
        }
    }
}
