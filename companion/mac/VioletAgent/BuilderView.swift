// A builder: one app your agent builds, on a page of its own: where it stands, its plan, its code and what it said,
// the one thing to do next, and once it has ended a field to tell the agent what to change.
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

    private var build: BuildCardState { builder.build }
    private var running: Bool { build.status == .running || build.status == .queued }
    private var originLabel: String { builder.origin.isEmulator ? "Preview" : builder.origin.displayLabel }
    /// ready to be installed, or why not: what a build that waits says here comes from this one decision
    @Environment(\.buildHandOff) private var handOff
    /// the one width of the page's tiles (the reply, the error, the steps): the chat's card width
    static let measure: CGFloat = 440

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        if build.status == .queued || build.status == .running {
                            AgentRing(mode: build.status == .queued ? .load : .build)
                                .frame(width: 28, height: 28)
                        }
                        Text(handOff.stage(builder)).foregroundStyle(build.status == .failed ? Violet.problemInk : Violet.ink)
                        Text("·").foregroundStyle(Violet.inkFaint)
                        Text(originLabel + (builder.tries > 1 ? " · \(builder.tries) tries" : "")).foregroundStyle(Violet.inkSoft)
                        Spacer(minLength: 0)
                        time
                    }.font(Violet.text(13).weight(.medium))
                    Text(build.displayTitle).font(Violet.display(30)).foregroundStyle(Violet.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.bottom, 20)
                // checked and not installed yet: why, in a sentence (the key below does what can be done about it)
                if build.waitsToInstall {
                    WaitingToInstallReason(size: 13.5).environment(\.buildHandOff, handOff.about(build))
                        .frame(maxWidth: Self.measure, alignment: .leading).padding(.bottom, 14)
                }
                BuildPanel(build: build, workspace: builder.sourceWorkspace)
                if builder.isOfflineCached { Text("Currently offline").foregroundStyle(Violet.inkSoft) }
                StudioActions {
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
                            // installs it, or changes what stands in the way; no key when neither can be done
                            WaitingToInstallKey().environment(\.buildHandOff, handOff.about(build))
                        } else if !build.superseded {
                            ShowPreviewKey()
                        }
                        if canSendToViolet, builder.origin.isEmulator, let appName = build.appName {
                            PromoteToPhoneButton(appName: appName, title: build.name, fileURL: build.file,
                                accessibilityID: "builder.send_to_violet", onNotice: { sendNotice = $0 })
                        }
                        Menu {
                            if build.appName != nil {
                                Button("Edit & Rebuild") { showingStudio = true }
                                    .accessibilityIdentifier("builderEditRebuildButton")
                            }
                            GitHubPublicationActions(build: build, share: share)
                            ShareWithFriend(build: build)
                        } label: { Label("More", systemImage: "ellipsis") }
                        .menuStyle(.button).menuIndicator(.hidden).buttonStyle(Pill(height: 40))
                        .accessibilityIdentifier("builder.more")
                    case .failed, .stopped:
                        if let label = build.retryLabel {
                            Button(label.prefix(1).uppercased() + label.dropFirst(), action: retry).buttonStyle(Pill(kind: .dark, height: 40))
                                .accessibilityIdentifier("builder.retry")
                        }
                        if build.appName != nil {
                            Button { showingStudio = true } label: {
                                Label("Edit & Rebuild", systemImage: "chevron.left.forwardslash.chevron.right")
                            }
                            .buttonStyle(Pill(kind: .raised, height: 40))
                            .accessibilityLabel("Edit & Rebuild")
                            .accessibilityIdentifier("builderEditRebuildButton")
                        }
                        Button("Dismiss", action: dismiss).buttonStyle(Pill(height: 40))
                            .help("Take it off the sidebar and Your apps. Its card stays in the chat; nothing on your phone changes.")
                            .accessibilityIdentifier("builder.dismiss")
                    case .running, .queued:
                        ShowPreviewKey()
                        if build.canStop { Button("Stop", action: stop).buttonStyle(Pill(height: 40)).accessibilityIdentifier("builder.stop") }
                    }
                }
                .padding(.top, 18)
                GitHubShareLine(build: build).padding(.top, 10)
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

/// The page's measures: one scale in the golden ratio (each step the sum of the two before it), so every gap
/// and size on the page is a step of it. The app's own corner radii and text sizes stay as they are elsewhere.
enum Phi {
    static let s8: CGFloat = 8
    static let s13: CGFloat = 13
    static let s21: CGFloat = 21
    static let s34: CGFloat = 34
    static let s55: CGFloat = 55
    static let s89: CGFloat = 89
    /// an app's mark in a row: the row is 68 tall, and 68 / φ is 42
    static let mark: CGFloat = 42
}

/// Keep a single install alive when switching pages. Both pages read the same
/// progress and the actual Preview inventory remains the source of Open/Play.
@MainActor final class DirectoryInstall: ObservableObject {
    static let shared = DirectoryInstall()
    @Published private(set) var active: DirectoryApp?
    @Published private(set) var installing = false
    @Published var notice: String?

    @Published private var livePackages: Set<String>?
    private var receipts = CatalogReceipts(directory: Emulator.shared.supportDirectory)
    private var revision = 0

    func update(_ app: DirectoryApp, get: (DirectoryApp) -> Void) -> Bool {
        guard receipts.offersUpdate(app) else { return false }
        let alert = NSAlert()
        alert.messageText = "Update " + app.title + "?"
        alert.informativeText = "Install the current release from " + app.repo + " in Preview. This replaces the installed app. Your separate Mods stay in place."
        alert.addButton(withTitle: "Update")
        alert.addButton(withTitle: "Open Installed Version")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn: get(app)
        case .alertSecondButtonReturn: return false
        default: break
        }
        return true
    }

    // Stale Home icons can outlive an uninstall. Read actual packages outside
    // the UI thread, once on entry and whenever the inventory changes.
    func refreshInventory() async {
        revision += 1
        let stamp = revision
        let ring = Emulator.shared.ramInspector.shmRing
        let current = await Task.detached(priority: .userInitiated) { () -> Set<String>? in
            guard ring.isGuestReady else { return nil }
            let result = ring.listApps()
            guard result.ok, let rows = result.json?["apps"] as? [[String: Any]] else { return nil }
            return Set(rows.compactMap { $0["name"] as? String })
        }.value
        guard stamp == revision, !Task.isCancelled else { return }
        livePackages = current
    }

    func present(_ app: DirectoryApp, fallback: Set<String>) -> Bool {
        app.builtIn || (livePackages ?? fallback).contains(app.package)
    }

    func start(_ app: DirectoryApp) {
        guard active == nil else { return }
        active = app
        installing = false
        notice = nil
        AppDelegate.shared.installDirectoryApp(app, onInstalling: { [weak self] in
            self?.installing = true
        }) { [weak self] ok, message in
            if ok {
                do { try self?.receipts.record(app) }
                catch {
                    self?.active = nil
                    self?.notice = "Installed, but Violet couldn’t save the update history."
                    return
                }
                self?.revision += 1
                self?.livePackages?.insert(app.package)
            }
            self?.active = nil
            self?.notice = message.isEmpty ? (ok ? "\(app.title) installed in Preview." : "Couldn’t install \(app.title).") : message
        }
    }

    func label(_ app: DirectoryApp, installed: Bool, open: String) -> String {
        if active?.id == app.id { return installing ? "Installing…" : "Getting…" }
        if installed && receipts.offersUpdate(app) { return "Update" }
        return installed ? open : "Get"
    }

    func busy(_ app: DirectoryApp, installed: Bool) -> Bool {
        active != nil && (active?.id == app.id || !installed || receipts.offersUpdate(app))
    }
}

struct DirectoryInstallNotice: View {
    @ObservedObject var install: DirectoryInstall

    var body: some View {
        if let app = install.active {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(install.installing ? "Installing \(app.title)…" : "Downloading \(app.title)…")
            }
            .font(Violet.text(14))
            .padding(14).background(.regularMaterial, in: Capsule()).padding()
        } else if let notice = install.notice {
            HStack(spacing: 12) {
                Text(notice).font(Violet.text(14)).fixedSize(horizontal: false, vertical: true)
                CloseKey { install.notice = nil }
            }
            .padding(14).frame(maxWidth: Violet.column)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            .padding()
        }
    }
}

/// Apps: the directory of everything people have shared for Violet, with the apps you made at the top. Open an
/// app for its sheet; Get downloads its published release.
struct AppsPage: View {
    @ObservedObject private var publications = GitHubShares.shared
    @ObservedObject private var publishingAccount = GitHubAccount.shared
    let builders: [BuilderSummary]
    var emptyState: YourAppsCatalog.EmptyState = .nothingYet
    var isOfflineCached: Bool = false
    var canOpenOnPhone: Bool = true
    var phoneName: String = "your phone"
    var physicalVioletName: String? = nil
    @ObservedObject var directory: AppDirectoryStore
    /// the names of the apps on the phone, to say Open in place of Get
    var installed: Set<String> = []
    let open: (String) -> Void
    var openApp: ((String) -> Void)? = nil
    var openBuilderApp: ((BuilderSummary) -> Void)? = nil
    @ObservedObject private var install = DirectoryInstall.shared
    var get: (DirectoryApp) -> Void = { _ in }
    /// asks the agent to share one of your apps to the directory
    var share: (BuilderSummary) -> Void = { _ in }
    var studioWorkspace: URL? = nil
    let missions: () -> Void
    var newApp: () -> Void = {}
    var mod: (ModRequest) -> Void = { _ in }
    var canMod = true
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
    @State private var showingAllMine = false
    @State private var personalApps = false
    @State private var shownApp: DirectoryApp?
    @State private var shownMine: BuilderSummary?
    private var boxShown: Bool { shownApp != nil || shownMine != nil }

    /// how many of your apps stand on the page before See all
    private static let mineShown = 4
    static var builtIn: [DirectoryApp] {
        let defaults = BuiltInApp.all.map {
            DirectoryApp(repo: "", owner: "", package: $0.packageName, title: $0.name, blurb: "",
                         kind: $0.packageName == "arcade" ? .tools : AppDirectory.classify(repoName: $0.packageName, package: $0.packageName, blurb: "", topics: []),
                         updated: nil, builtIn: true, symbol: $0.symbol)
        }
        let cache = Emulator.shared.supportDirectory.appendingPathComponent("app-directory.json")
        guard let selection = DirectorySelection.load(beside: cache), selection.builtIns != nil else { return defaults }
        let system = defaults + [
            DirectoryApp(repo: "", owner: "", package: "home", title: "Home", blurb: "", kind: .tools, updated: nil, builtIn: true, symbol: "house"),
            DirectoryApp(repo: "", owner: "", package: "agent", title: "Agent", blurb: "", kind: .tools, updated: nil, builtIn: true, symbol: "waveform"),
            DirectoryApp(repo: "", owner: "", package: "myviolet", title: "My Violet", blurb: "", kind: .tools, updated: nil, builtIn: true, symbol: "iphone")
        ]
        return selection.applyBuiltIns(system)
    }
    private var featured: DirectoryApp? {
        AppDirectory.featured(shared: directory.apps, builtIn: Self.builtIn, pictured: { !DirectoryArt.shots(for: $0).isEmpty })
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .center, spacing: Phi.s21) {
                    Text("Apps").font(Violet.display(34)).tracking(-0.34).foregroundStyle(Violet.ink)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: Phi.s13)
                    Picker("Apps", selection: $personalApps) {
                        Text("All apps").tag(false)
                        Text("Your apps").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 210)
                    .accessibilityIdentifier("apps.section")
                }
                if personalApps {
                    mine.padding(.top, Phi.s34)
                } else {
                    if let featured {
                        FeaturedApp(app: featured, action: actionLabel(featured), busy: busy(featured), open: { shownApp = featured }, act: { act(featured) })
                            .padding(.top, Phi.s21)
                    }
                    everyone.padding(.top, Phi.s34)
                }
            }
            .padding(.top, Phi.s55)
            .padding(.bottom, Phi.s89)
            .padding(.horizontal, textInset)
            .frame(maxWidth: Violet.column, alignment: .leading)
            .padding(.horizontal, 32)
            .frame(maxWidth: .infinity)
        }
        .id(personalApps)
        .scrollIndicators(.never)
        .background(Violet.ground)
        .safeAreaInset(edge: .bottom, spacing: 0) { DirectoryInstallNotice(install: install) }
        .task(id: installed) { await install.refreshInventory() }
        .task { await directory.refreshWhileVisible() }
        .task(id: builders.map(\.id).joined(separator: "|") + (publishingAccount.name ?? "") + String(describing: directory.status)) {
            if publishingAccount.name == nil { publishingAccount.refresh() }
            for b in builders { publications.adoptCatalogRelease(b.build, workspace: b.sourceWorkspace) }
        }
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
        // an app's box stands over the page; a click anywhere outside it, or Escape, puts it away
        .overlay {
            if boxShown {
                ZStack {
                    Color.black.opacity(0.34)
                        .contentShape(Rectangle())
                        .onTapGesture(perform: closeBox)
                        .accessibilityLabel("Close")
                        .accessibilityAddTraits(.isButton)
                    Group {
                        if let app = shownApp {
                            DirectoryAppSheet(app: app, action: actionLabel(app), busy: busy(app), act: { closeBox(); act(app) }, close: closeBox)
                        } else if let b = shownMine {
                            YourAppSheet(builder: b,
                                         openLabel: b.build.installed && b.build.appName != nil ? "Open" : nil,
                                         canOpen: b.canOpen,
                                         open: { closeBox(); openMine(b) },
                                         keepBuilding: { closeBox(); open(b.id) },
                                         share: { closeBox(); share(b) },
                                         close: closeBox)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: Violet.card, style: .continuous))
                    .padding(Phi.s34)
                }
                .transition(.opacity)
            }
        }
        .animation(Violet.hover, value: boxShown)
        .environment(\.modApp, ModAction(enabled: canMod, run: mod))
        // `--preview apps --preview-box PACKAGE`: the page with that app's box open, to photograph it
        .onAppear {
            let args = CommandLine.arguments
            guard PreviewScreen.requested != nil, let i = args.firstIndex(of: "--preview-box"), i + 1 < args.count else { return }
            shownApp = (directory.apps + Self.builtIn).first { $0.package == args[i + 1] }
        }
    }

    private func closeBox() {
        shownApp = nil
        shownMine = nil
    }

    private let posterColumns = Array(repeating: GridItem(.flexible(), spacing: Phi.s8), count: 4)

    // MARK: your apps

    @ViewBuilder private var mine: some View {
        let shown = showingAllMine ? builders : Array(builders.prefix(Self.mineShown))
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Phi.s13) {
                Text("Your apps").font(Violet.text(15).weight(.medium)).foregroundStyle(Violet.ink)
                    .accessibilityAddTraits(.isHeader)
                if builders.count > Self.mineShown {
                    Button(showingAllMine ? "Show fewer" : "See all \(builders.count)") { showingAllMine.toggle() }
                    .buttonStyle(.plain)
                    .font(Violet.text(13)).foregroundStyle(Violet.inkSoft).underline()
                    .accessibilityIdentifier("apps.mine.seeAll")
                }
                Spacer(minLength: 0)
                Button(action: newApp) { Label("New app", systemImage: "plus") }
                    .buttonStyle(Pill(height: 30))
                    .accessibilityLabel("New App")
                    .accessibilityIdentifier("appsPageNewAppButton")
            }
            .padding(.bottom, Phi.s13)
            if let sendNotice, !sendNotice.isEmpty {
                Text(sendNotice).font(Violet.text(12)).foregroundStyle(Violet.inkSoft)
                    .fixedSize(horizontal: false, vertical: true).padding(.bottom, Phi.s13)
            }
            if isOfflineCached && !builders.isEmpty {
                Text("Showing last synced apps (\(phoneName) is offline)")
                    .font(Violet.text(12)).foregroundStyle(Violet.inkSoft).padding(.bottom, Phi.s13)
            }
            if builders.isEmpty {
                mineEmpty
            } else {
                LazyVGrid(columns: posterColumns, alignment: .leading, spacing: Phi.s8) {
                    ForEach(shown) { b in
                        AppPoster(title: b.build.name, subtitle: b.stage, package: b.build.appName ?? b.build.title,
                                  screenshot: DirectoryArt.projectShot(b), action: mineAction(b).label,
                                  open: { shownMine = b }, act: { mineAction(b).run() }, modRequest: ModRequest(b))
                            .contextMenu { mineMenu(b) }
                    }
                }
            }
        }
    }

    @ViewBuilder private var mineEmpty: some View {
        VStack(alignment: .leading, spacing: Phi.s13) {
            switch emptyState {
            case .syncing:
                HStack(spacing: Phi.s8) {
                    ProgressView().controlSize(.small)
                    Text("Checking apps on \(phoneName)").font(Violet.text(14)).foregroundStyle(Violet.inkSoft)
                }
            case .unavailable:
                Text("Connect \(phoneName) to see the apps installed on it.").font(Violet.text(14)).foregroundStyle(Violet.inkSoft)
                Button("See the missions", action: missions).buttonStyle(Pill(kind: .dark, height: 34))
            case .nothingYet, .none:
                Text("Nothing yet. Ask your agent for an app, or take on a mission and earn points for it.")
                    .font(Violet.text(14)).foregroundStyle(Violet.inkSoft)
                Button("See the missions", action: missions).buttonStyle(Pill(kind: .dark, height: 34))
            }
        }
    }

    private func running(_ b: BuilderSummary) -> Bool { b.build.status == .running || b.build.status == .queued }

    private func mineLine(_ b: BuilderSummary) -> String {
        let place = b.origin.isEmulator ? "Preview" : b.origin.displayLabel
        return place + " · " + (running(b) ? b.stage : (b.isOfflineCached ? "Offline cache" : b.line))
    }

    /// The one key on a row of yours: follow a build that is not finished, else share what is on the phone.
    private func mineAction(_ b: BuilderSummary) -> (label: String, run: () -> Void) {
        if running(b) { return ("Follow", { open(b.id) }) }
        if b.build.status == .failed || b.build.status == .stopped { return ("Continue", { open(b.id) }) }
        if b.build.installed, b.build.appName != nil {
            let request = GitHubShares.shared.request(for: b.build, workspace: b.sourceWorkspace)
            if let release = GitHubShares.shared.publication(request)?.release {
                return ("View release", { NSWorkspace.shared.open(release) })
            }
            return ("Share app", { share(b) })
        }
        return ("Open", { open(b.id) })
    }

    private func openMine(_ b: BuilderSummary) {
        guard let pkg = b.build.appName else { return }
        if let openBuilderApp { openBuilderApp(b) } else if let openApp { openApp(pkg) }
    }

    @ViewBuilder private func mineMenu(_ b: BuilderSummary) -> some View {
        if b.build.installed, let pkg = b.build.appName {
            if let openBuilderApp {
                Button("Open on \(b.origin.displayLabel)") { openBuilderApp(b) }.disabled(!b.canOpen)
            } else if let openApp {
                Button("Open on \(phoneName)") { openApp(pkg) }.disabled(!canOpenOnPhone)
            }
            if b.origin.isEmulator, physicalVioletName != nil {
                Button("Send to phone") {
                    reviewedSend = ReviewedAppSend(appName: pkg, title: b.build.title, fileURL: b.build.file)
                    showingSendReview = reviewedSend != nil
                }
            }
            Button("Edit and rebuild") { studioRequest = StudioRequest(app: pkg) }
            GitHubPublicationActions(build: b.build, workspace: b.sourceWorkspace, share: { share(b) })
        }
    }

    // MARK: from everyone

    @ViewBuilder private var everyone: some View {
        let apps = AppDirectory.listing(shared: directory.apps, builtIn: Self.builtIn, featured: featured)
        VStack(alignment: .leading, spacing: 0) {
            Text("From everyone").font(Violet.text(15).weight(.medium)).foregroundStyle(Violet.ink)
                .accessibilityAddTraits(.isHeader)
                .padding(.bottom, Phi.s13)
            if case .failed(let message) = directory.status {
                HStack(spacing: Phi.s13) {
                    Text(message).font(Violet.text(12)).foregroundStyle(Violet.inkSoft).fixedSize(horizontal: false, vertical: true)
                    Button("Try again") { Task { await directory.refresh(force: true) } }.buttonStyle(Pill(height: 30))
                }
                .padding(.bottom, Phi.s13)
            }
            if apps.isEmpty {
                if directory.status == .loading {
                    HStack(spacing: Phi.s8) {
                        ProgressView().controlSize(.small)
                        Text("Loading the directory").font(Violet.text(14)).foregroundStyle(Violet.inkSoft)
                    }
                } else if directory.status == .idle {
                    Text("No apps here yet.").font(Violet.text(14)).foregroundStyle(Violet.inkSoft)
                }
            } else {
                DirectoryPosterGrid(items: apps, identifier: "apps.directory", actionLabel: actionLabel,
                                    busy: busy, open: { shownApp = $0 }, act: act)
            }
        }
    }

    private func actionLabel(_ app: DirectoryApp) -> String {
        install.label(app, installed: install.present(app, fallback: installed), open: "Open")
    }
    private func busy(_ app: DirectoryApp) -> Bool {
        install.busy(app, installed: install.present(app, fallback: installed))
    }

    private func act(_ app: DirectoryApp) {
        guard install.present(app, fallback: installed) else { return get(app) }
        if install.update(app, get: get) { return }
        if canOpenOnPhone, let openApp { openApp(app.package) } else { showPhone() }
    }
}

/// An app's icon, as it stands on the phone's Home (VioletAppArtwork.swift); the agent's ring while it is being built.
struct AppMark: View {
    /// the app's name on the phone
    let package: String
    var size: CGFloat = Phi.mark
    var running = false

    var body: some View {
        ZStack {
            if running {
                RoundedRectangle(cornerRadius: size * (30.0 / 128.0), style: .continuous).fill(Violet.fill)
                AgentRing(mode: .build).frame(width: size * 0.62, height: size * 0.62)
            } else {
                VioletAppIconView(app: PhoneApp(name: package, title: package, bytes: nil, builtIn: false, runningOnPhone: false),
                                  iconDirectory: DirectoryArt.icons, size: size)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// The pictures the page has of an app: screenshots of the app itself, kept in the app (DirectoryArt/).
enum DirectoryArt {
    /// where a phone's own app pictures are kept; an app's drawn icon is used when it has none there
    static let icons = Emulator.shared.supportDirectory.appendingPathComponent("app-icons", isDirectory: true)
    private static var cache: [String: [NSImage]] = [:]

    /// Prefer an app-specific capture from its own workspace, then the catalog's verified screens.
    static func projectShot(_ builder: BuilderSummary) -> NSImage? {
        let package = builder.build.appName ?? builder.build.name
        if let workspace = builder.sourceWorkspace {
            for path in ["target/python/\(package).ppm", "target/rust/\(package).png", "screenshots/\(package).png"] {
                if let image = NSImage(contentsOf: workspace.appendingPathComponent(path)) { return image }
            }
        }
        if let shot = shots(for: package).first { return shot }
        let matches = DirectorySelection.load(beside: nil)?.entries.filter { $0.package == package }
        guard matches?.count == 1, let artwork = matches?.first?.artwork else { return nil }
        return shots(for: artwork).first
    }

    /// The app's screenshots, in the order to show them; empty when the page has none of it.
    /// Approved galleries use image 1 for the card crop and image 2 for the full screen.
    static func detailShots(for app: DirectoryApp) -> [NSImage] {
        let shots = shots(for: app)
        let approved = DirectorySelection.load(beside: nil)?.entries.contains { $0.matches(app) && $0.artwork != nil } ?? false
        return approved ? Array(shots.dropFirst()) : shots
    }

    static func shots(for app: DirectoryApp) -> [NSImage] {
        let selection = DirectorySelection.load(beside: nil)
        let artwork = selection?.entries.first(where: { $0.matches(app) })?.artwork
        return shots(for: artwork ?? app.package)
    }

    static func shots(for package: String) -> [NSImage] {
        if let known = cache[package] { return known }
        let found = (1...3).compactMap { n in
            Bundle.main.url(forResource: "directory-\(package)-\(n)", withExtension: "jpg").flatMap { NSImage(contentsOf: $0) }
        }
        cache[package] = found
        return found
    }
}

/// A screenshot as a small phone screen: the whole picture, at a given width.
struct ShotView: View {
    let image: NSImage
    let width: CGFloat
    var body: some View {
        Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
            .frame(width: width)
            .clipShape(RoundedRectangle(cornerRadius: Phi.s13, style: .continuous))
            .accessibilityHidden(true)
    }
}

struct DirectoryPosterGrid: View {
    let items: [DirectoryApp]
    let identifier: String
    let actionLabel: (DirectoryApp) -> String
    let busy: (DirectoryApp) -> Bool
    let open: (DirectoryApp) -> Void
    let act: (DirectoryApp) -> Void

    var body: some View {
        // 126 points for both actions plus the caption's 26 points of padding.
        // Keep four posters at the normal column width, fewer when the window is narrow.
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 152), spacing: Phi.s8)],
                  alignment: .leading, spacing: Phi.s8) {
            ForEach(items) { app in
                AppPoster(title: app.title, subtitle: app.builtIn ? "Built in" : app.maker, package: app.package,
                          screenshot: DirectoryArt.shots(for: app).first,
                          action: actionLabel(app), busy: busy(app), open: { open(app) }, act: { act(app) }, modRequest: app.isMacGame ? nil : ModRequest(app))
                    .accessibilityIdentifier("\(identifier).\(app.id)")
            }
        }
    }
}

/// Real app screens with a compact caption and a separate, always-visible install/open key.
private struct AppPoster: View {
    let title: String
    let subtitle: String
    let package: String
    let screenshot: NSImage?
    let action: String
    var busy = false
    let open: () -> Void
    let act: () -> Void
    var modRequest: ModRequest? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: open) {
                Color.clear.aspectRatio(1 / 1.618, contentMode: .fit)
                    .overlay(alignment: .top) {
                        if let screenshot {
                            Image(nsImage: screenshot).resizable().aspectRatio(contentMode: .fill)
                        } else {
                            VStack(spacing: Phi.s13) {
                                AppMark(package: package, size: Phi.s55)
                                Text("Preview coming soon").font(Violet.text(12)).foregroundStyle(Violet.inkSoft)
                            }
                        }
                    }
                    .clipped()
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Details for " + title)
            VStack(alignment: .leading, spacing: Phi.s8) {
                Button(action: open) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title).font(Violet.text(14).weight(.medium)).foregroundStyle(Violet.ink).lineLimit(2, reservesSpace: true)
                        Text(subtitle).font(Violet.text(12)).foregroundStyle(Violet.inkSoft).lineLimit(1)
                    }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain)
                CatalogActions(action: action, busy: busy, request: modRequest, compact: true, act: act)
            }.padding(Phi.s13)
        }
        .background(Violet.raised)
        .clipShape(RoundedRectangle(cornerRadius: Phi.s13, style: .continuous))
    }
}

/// A kind of app to show: a small tile, a tone darker when it is the chosen one.
private struct Chip: ButtonStyle {
    let chosen: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Violet.text(13))
            .foregroundStyle(chosen ? Violet.onChosenTile : Violet.ink)
            .padding(.horizontal, Phi.s13)
            .frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(chosen ? Violet.chosenTile : Violet.fill))
            .contentShape(Rectangle())
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(Violet.press, value: configuration.isPressed)
    }
}

/// The app at the top of the directory, on a card split in the golden ratio: the words take the long part, the
/// app's own screens the short one.
struct FeaturedApp: View {
    let app: DirectoryApp
    let action: String
    var busy = false
    let open: () -> Void
    let act: () -> Void
    @State private var screenCount = 0
    private static let height: CGFloat = 233

    var body: some View {
        let shots = Array(DirectoryArt.shots(for: app).prefix(screenCount))
        HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                Caps("Featured")
                Button(action: open) {
                    HStack(spacing: Phi.s13) {
                        AppMark(package: app.package, size: Phi.s55)
                        Text(app.title).font(Violet.display(26)).tracking(-0.26).foregroundStyle(Violet.ink)
                            .lineLimit(2)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.top, Phi.s13)
                Text(AppDirectory.line(for: app)).font(Violet.text(14.5)).foregroundStyle(Violet.inkSoft).lineSpacing(3)
                    .lineLimit(2)
                    .padding(.top, Phi.s13)
                Spacer(minLength: Phi.s21)
                CatalogActions(action: action, busy: busy, request: app.isMacGame ? nil : ModRequest(app), height: Phi.s34, act: act)
            }
            .padding(.vertical, Phi.s21)
            .padding(.leading, Phi.s34)
            .frame(maxWidth: .infinity, alignment: .leading)
            if !shots.isEmpty {
                HStack(alignment: .top, spacing: Phi.s13) {
                    ForEach(Array(shots.enumerated()), id: \.offset) { i, shot in
                        ShotView(image: shot, width: 89).padding(.top, i == 0 ? Phi.s34 : Phi.s13)
                    }
                }
                .frame(height: Self.height, alignment: .top)
                .frame(width: shots.count == 2 ? 254 : 144)
            } else if screenCount == 2 {
                AppMark(package: app.package, size: 144).frame(width: 254)
            }
        }
        .padding(.trailing, screenCount == 0 ? Phi.s21 : 0)
        .frame(maxWidth: .infinity, minHeight: Self.height)
        // Reserve 300 points for the icon, title, description and action before adding artwork.
        .onGeometryChange(for: Int.self) { geometry in
            let width = geometry.size.width
            return width >= 554 ? 2 : width >= 444 ? 1 : 0
        } action: { screenCount = $0 }
        .background(RoundedRectangle(cornerRadius: Violet.card, style: .continuous).fill(Violet.raised))
        .clipShape(RoundedRectangle(cornerRadius: Violet.card, style: .continuous))
    }
}

/// A sheet's close key.
private struct CloseKey: View {
    let close: () -> Void
    var body: some View {
        Button(action: close) { Image(systemName: "xmark") }
            .buttonStyle(RoundKey(dark: false, size: 30))
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel("Close")
    }
}

/// An app from the directory, over the page: what it is, who made it, and the one key that gets or opens it.
struct DirectoryAppSheet: View {
    let app: DirectoryApp
    let action: String
    var busy = false
    let act: () -> Void
    let close: () -> Void

    var body: some View {
        // the name and the keys stay put; in a short window the rest scrolls under them, so nothing is out of reach
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Phi.s13) {
                AppMark(package: app.package, size: Phi.s55)
                VStack(alignment: .leading, spacing: 1) {
                    Text(app.title).font(Violet.display(26)).tracking(-0.26).foregroundStyle(Violet.ink)
                    Text(app.maker).font(Violet.text(13)).foregroundStyle(Violet.inkSoft)
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                CloseKey(close: close)
            }
            CatalogActions(action: action, busy: busy, request: app.isMacGame ? nil : ModRequest(app), height: Phi.s34, beforeMod: close, actionIdentifier: "apps.sheet.action", act: act)
                .accessibilityIdentifier("apps.sheet.actions")
                .padding(.top, Phi.s21)
            ViewThatFits(in: .vertical) {
                about
                ScrollView { about }.scrollIndicators(.never)
            }
        }
        .padding(Phi.s34)
        .frame(width: 544)
        .background(Violet.ground)
    }

    private var about: some View {
        VStack(alignment: .leading, spacing: 0) {
            let shots = DirectoryArt.detailShots(for: app)
            if !shots.isEmpty {
                HStack(alignment: .top, spacing: Phi.s13) {
                    // three across the box: its 476 inside, less two gaps, over three
                    ForEach(Array(shots.enumerated()), id: \.offset) { _, shot in ShotView(image: shot, width: 150) }
                }
                .padding(.top, Phi.s21)
            }
            Text(app.builtIn ? "\(app.title) comes with Violet. It is already on your phone."
                 : (app.blurb.isEmpty ? "Its maker has not described it yet." : app.blurb))
                .font(Violet.text(14.5)).foregroundStyle(Violet.ink).lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .padding(.top, Phi.s21)
            if !app.builtIn {
                Caps("How you get it").padding(.top, Phi.s34).padding(.bottom, Phi.s13)
                VStack(spacing: 2) {
                    SheetLine(name: "Get", value: "Installs the published release in Preview. Enable Auto install on Violet to also receive a request on your phone.")
                    SheetLine(name: "Shared from", value: "github.com/" + app.repo)
                }
                .clipShape(RoundedRectangle(cornerRadius: Violet.tile, style: .continuous))
            }
            HStack(spacing: Phi.s13) {
                Text(app.builtIn ? "Built in" : AppDirectory.detail(for: app)).font(Violet.text(12)).foregroundStyle(Violet.inkSoft)
                Spacer(minLength: 0)
                if let page = app.page {
                    Link("View on GitHub", destination: page).font(Violet.text(12)).foregroundStyle(Violet.inkSoft).underline()
                }
            }
            .padding(.top, Phi.s21)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One of your apps, over the page: where it is, and the keys to open it, keep building it or share it.
struct YourAppSheet: View {
    let builder: BuilderSummary
    /// nil when it is not on a phone to open
    let openLabel: String?
    let canOpen: Bool
    let open: () -> Void
    let keepBuilding: () -> Void
    let share: () -> Void
    let close: () -> Void
    private var build: BuildCardState { builder.build }
    private var running: Bool { build.status == .running || build.status == .queued }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Phi.s13) {
                AppMark(package: build.appName ?? build.title, size: Phi.s55, running: running)
                VStack(alignment: .leading, spacing: 1) {
                    Text(build.title).font(Violet.display(26)).tracking(-0.26).foregroundStyle(Violet.ink)
                    Text("Made by you").font(Violet.text(13)).foregroundStyle(Violet.inkSoft)
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                CloseKey(close: close)
            }
            VStack(alignment: .leading, spacing: Phi.s8) {
              HStack(spacing: Phi.s8) {
                if let openLabel {
                    Button(openLabel, action: open).buttonStyle(Pill(height: Phi.s34)).disabled(!canOpen)
                        .accessibilityIdentifier("apps.mine.open")
                }
                ModButton(request: ModRequest(builder), before: close)
                Button(running ? "Follow the build" : "Keep building", action: keepBuilding).buttonStyle(Pill(height: Phi.s34))
                    .accessibilityIdentifier("apps.mine.keepBuilding")
              }
                if build.installed, build.appName != nil, !running {
                    GitHubPublicationActions(build: build, share: share).buttonStyle(Pill(height: Phi.s34))
                        .accessibilityIdentifier("apps.mine.share")
                }
            }
            .padding(.top, Phi.s21)
            Caps("Where it is").padding(.top, Phi.s34).padding(.bottom, Phi.s13)
            VStack(spacing: 2) {
                SheetLine(name: builder.origin.isEmulator ? "Preview" : builder.origin.displayLabel,
                          value: running ? builder.stage : (builder.isOfflineCached ? "Offline cache" : builder.line))
                SheetLine(name: "The directory", value: "Publish a downloadable release to make this app eligible for the Store.")
            }
            .clipShape(RoundedRectangle(cornerRadius: Violet.tile, style: .continuous))
        }
        .padding(Phi.s34)
        .frame(width: 544)
        .background(Violet.ground)
    }
}

/// One line of a sheet's stack of tiles: what it is on the left, its value on the right.
private struct SheetLine: View {
    let name: String
    let value: String
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Phi.s21) {
            Text(name).font(Violet.text(14)).foregroundStyle(Violet.ink).fixedSize()
            Spacer(minLength: 0)
            Text(value).font(Violet.text(14)).foregroundStyle(Violet.inkSoft).multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, Phi.s13)
        .padding(.horizontal, Phi.s21)
        .frame(maxWidth: .infinity)
        .background(Violet.raised)
    }
}

extension AppDirectoryStore {
    /// The one directory the window reads. A preview (`--preview`) shows a made-up one and reaches no network.
    static let shared: AppDirectoryStore = PreviewScreen.requested != nil
        ? AppDirectoryStore(cache: nil, fetch: { previewAnswer })
        : AppDirectoryStore(cache: Emulator.shared.supportDirectory.appendingPathComponent("app-directory.json"),
                            hosted: { try await HostedDirectory.request() })

    private static var previewAnswer: Data {
        // a few of the apps that are really shared, so the preview shows their real icons and screens
        let apps: [(String, String)] = [
            ("wonderdawg/violetos-moonlander", "Neon-violet direct-touch lunar descent arcade game for VioletOS"),
            ("wonderdawg/violetos-meld", "Tactile ceramic and blown-glass physics merge puzzle game for VioletOS"),
            ("wonderdawg/focus-timer", "A minimal focus timer with breaks and daily streaks for VioletOS."),
            ("wonderdawg/violetos-hypernova", "Native Rust neon-violet bullet-hell arcade shooter for VioletOS"),
            ("nskpaun/sketch", "Sketch Feed, a Python app for VioletOS"),
            ("wonderdawg/violetos-bastion", "Minimalist architectural tower defense game for VioletOS"),
            ("wonderdawg/violetos-pluck", "Interactive ukulele lessons for VioletOS."),
            ("ConProgramming/violet-converter", "Native VioletOS unit and currency converter"),
            ("wonderdawg/violetos-stack", "Swiss architectural timing and tower-stacking arcade game for VioletOS"),
        ]
        let items: [[String: Any]] = apps.map { repo, about in
            let parts = repo.split(separator: "/").map(String.init)
            return ["full_name": repo, "name": parts[1], "owner": ["login": parts[0]], "description": about,
                    "topics": ["violetos"], "pushed_at": "2026-12-12T09:30:00Z"]
        }
        return (try? JSONSerialization.data(withJSONObject: ["items": items])) ?? Data()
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

/// An explicit edit request must never open a different app's source.
enum AppStudioSelection {
    static func choose(available: [String], requested: String?, current: String) -> String {
        if let requested {
            return available.contains(requested) ? requested : ""
        }
        return available.contains(current) ? current : (available.first ?? "")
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
            if creatingNewApp {
                createForm
            } else {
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
                                if selectedAppName.isEmpty {
                                    Text("Select a project").tag("")
                                }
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

                        Button("New Rust project") {
                            creatingNewApp.toggle()
                        }
                        .buttonStyle(Pill(kind: .raised, height: 28))
                        .disabled(busy)
                        .accessibilityLabel("New Rust project")
                        .accessibilityIdentifier("appStudioToggleNewAppButton")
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
                        Label(busy ? "Building" : "Build in Preview", systemImage: "hammer.fill")
                    }
                    .buttonStyle(Pill(kind: .dark, height: 34))
                    .disabled(busy || preparingWorkspace || selectedApp == nil)
                    .accessibilityLabel("Build in Preview")
                    .accessibilityIdentifier("appStudioBuildInstallButton")

                    Button("Save") { saveCurrentSource() }
                        .buttonStyle(Pill(kind: .plain, height: 34))
                        .disabled(busy || selectedApp == nil || !isDirty)
                        .accessibilityLabel("Save App Source")
                        .accessibilityIdentifier("appStudioSaveButton")

                    Spacer()

                    Button { openOnEmulator() } label: {
                        Label("Open in Preview", systemImage: "iphone")
                    }
                    .buttonStyle(Pill(kind: .raised, height: 34))
                    .disabled(busy || selectedApp == nil || !emulator.on)
                    .accessibilityLabel("Open in Preview")
                    .accessibilityIdentifier("appStudioOpenButton")
                }
            }
        }
        .padding(22)
        .frame(width: creatingNewApp ? 440 : 660)
        .background(Violet.ground)
        .onAppear {
            creatingNewApp = startInNewAppMode
            loadWorkspace()
        }
        .onChange(of: selectedAppName) { _, name in
            if !name.isEmpty {
                statusMessage = nil
                statusIsError = false
            }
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
        selectedAppName = AppStudioSelection.choose(
            available: found.map(\.name), requested: target, current: selectedAppName)
        if let target, selectedAppName.isEmpty {
            statusMessage = "Source for \(target) isn't in this workspace. Choose its source workspace before editing."
            statusIsError = true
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

    private var folderName: String {
        let custom = newAppName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty { return custom.lowercased() }
        return String(newAppTitle.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }.prefix(12))
    }

    private var createForm: some View {
        let valid = UserAppWorkspaceHelper.isValidName(folderName)
        let duplicate = apps.contains { $0.name == folderName }
        return VStack(alignment: .leading, spacing: 16) {
            Text("New Rust project").font(Violet.display(26))
            Text("Start with a working stopwatch. You can edit and run it in Preview next.")
                .font(Violet.text(14)).foregroundStyle(Violet.inkSoft).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 6) {
                Text("App name")
                TextField("Counter", text: $newAppTitle)
                    .accessibilityIdentifier("appStudioNewTitleField")
                Text("Project folder").padding(.top, 6)
                TextField(folderName.isEmpty ? "counter" : folderName, text: $newAppName)
                    .accessibilityIdentifier("appStudioNewNameField")
                Text(duplicate ? "That project already exists. Choose another folder." :
                        "Up to 12 characters using a–z, 0–9, _ or -.")
                    .font(Violet.text(12)).foregroundStyle(duplicate || (!valid && !newAppTitle.isEmpty) ? Violet.problemInk : Violet.inkSoft)
            }.font(Violet.text(13.5)).textFieldStyle(.roundedBorder).controlSize(.large)
            if preparingWorkspace { ProgressView("Preparing workspace…").controlSize(.small) }
            if statusIsError, let statusMessage { Text(statusMessage).foregroundStyle(Violet.problemInk) }
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") {
                    if startInNewAppMode { close() } else { creatingNewApp = false }
                }.buttonStyle(Pill(height: 38)).keyboardShortcut(.cancelAction)
                Button("Create app") { createNewApp() }
                    .buttonStyle(Pill(kind: .dark, height: 38)).keyboardShortcut(.defaultAction)
                    .disabled(!valid || duplicate || busy || preparingWorkspace || workspaceURL == nil ||
                              newAppTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("appStudioCreateButton")
            }
        }
    }

    private func createNewApp() {
        guard let ws = workspaceURL else { return }
        let rawName = folderName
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
