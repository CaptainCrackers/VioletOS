// Games uses the Apps gallery and launches installed games with Play.
import SwiftUI
import WebKit

struct GamesPage: View {
    @ObservedObject var directory: AppDirectoryStore
    /// the names of the apps on the phone, to say Play in place of Get
    var installed: Set<String> = []
    var canOpenOnPhone = true
    var openApp: ((String) -> Void)? = nil
    @ObservedObject private var install = DirectoryInstall.shared
    var get: (DirectoryApp) -> Void = { _ in }
    var mod: (ModRequest) -> Void = { _ in }
    var canMod = true
    @Environment(\.showPhone) private var showPhone
    @State private var shown: DirectoryApp?

    private func pictured(_ app: DirectoryApp) -> Bool { !DirectoryArt.shots(for: app).isEmpty }
    private var available: [DirectoryApp] {
        let titles = directory.apps
        return titles + MacGame.bundled.filter { game in
            !titles.contains { $0.owner == game.owner && $0.package == game.package }
        }
    }
    private var featured: DirectoryApp? {
        AppDirectory.featured(shared: available, builtIn: AppsPage.builtIn, games: true, pictured: pictured)
    }
    var body: some View {
        let top = featured
        let games = AppDirectory.games(shared: available, builtIn: AppsPage.builtIn, featured: top, pictured: pictured)
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text("Games").font(Violet.display(34)).tracking(-0.34).foregroundStyle(Violet.ink)
                    .accessibilityAddTraits(.isHeader)
                if let top {
                    FeaturedApp(app: top, action: actionLabel(top), busy: busy(top), open: { shown = top }, act: { act(top) })
                        .padding(.top, Phi.s21)
                }
                if case .failed(let message) = directory.status {
                    HStack(spacing: Phi.s13) {
                        Text(message).font(Violet.text(12)).foregroundStyle(Violet.inkSoft).fixedSize(horizontal: false, vertical: true)
                        Button("Try again") { Task { await directory.refresh(force: true) } }.buttonStyle(Pill(height: 30))
                    }
                    .padding(.top, Phi.s21)
                }
                if directory.status == .loading && directory.apps.isEmpty {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Checking game releases…").font(Violet.text(14)).foregroundStyle(Violet.inkSoft)
                    }.padding(.top, Phi.s21)
                }
                Text("All games").font(Violet.text(15).weight(.medium)).foregroundStyle(Violet.ink)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.top, Phi.s34).padding(.bottom, Phi.s13)
                DirectoryPosterGrid(items: games, identifier: "games.poster", actionLabel: actionLabel,
                                    busy: busy, open: { shown = $0 }, act: act)
            }
            .padding(.top, Phi.s55)
            .padding(.bottom, Phi.s89)
            .padding(.horizontal, textInset)
            .frame(maxWidth: Violet.column, alignment: .leading)
            .padding(.horizontal, 32)
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.never)
        .background(Violet.ground)
        .safeAreaInset(edge: .bottom, spacing: 0) { DirectoryInstallNotice(install: install) }
        .task(id: installed) { await install.refreshInventory() }
        .task { await directory.refreshWhileVisible() }
        // a game's box stands over the page; a click anywhere outside it, or Escape, puts it away
        .overlay {
            if let game = shown {
                ZStack {
                    Color.black.opacity(0.55)
                        .contentShape(Rectangle())
                        .onTapGesture { shown = nil }
                        .accessibilityLabel("Close")
                        .accessibilityAddTraits(.isButton)
                    DirectoryAppSheet(app: game, action: actionLabel(game), busy: busy(game), act: { shown = nil; act(game) }, close: { shown = nil })
                        .clipShape(RoundedRectangle(cornerRadius: Violet.card, style: .continuous))
                        .padding(Phi.s34)
                }
                .transition(.opacity)
            }
        }
        .animation(Violet.hover, value: shown != nil)
        .environment(\.modApp, ModAction(enabled: canMod, run: mod))
    }

    private func onPhone(_ app: DirectoryApp) -> Bool { install.present(app, fallback: installed) }
    private func actionLabel(_ app: DirectoryApp) -> String {
        if app.isMacGame && !onPhone(app) { return "Play on Mac" }
        return install.label(app, installed: onPhone(app), open: "Play")
    }
    private func busy(_ app: DirectoryApp) -> Bool {
        install.busy(app, installed: onPhone(app))
    }

    private func act(_ app: DirectoryApp) {
        if app.isMacGame && !onPhone(app) { MacGamePlayer.play(app); return }
        guard onPhone(app) else { return get(app) }
        if install.update(app, get: get) { return }
        if canOpenOnPhone, let openApp { openApp(app.package) } else { showPhone() }
    }
}

private enum MacGame {
    static let files = ["madmax":"MAD-MAX",
                        "mulholland":"Mulholland-Drive", "roadkill":"Roadkill"]
    static func file(_ package: String) -> URL? {
        guard let name = files[package] else { return nil }
        return Bundle.main.url(forResource: name, withExtension: "html", subdirectory: "MacGames")
    }
    static let bundled: [DirectoryApp] = (DirectorySelection.load(beside: nil)?.entries ?? []).compactMap { item in
        guard item.owner == "Leanderlorenzo", file(item.package) != nil else { return nil }
        return DirectoryApp(repo: "Leanderlorenzo/Violet-Apps", owner: "Leanderlorenzo", package: item.package,
                            title: item.title, blurb: "Original Mac browser edition by Leander Lorenzo. Plays offline on this Mac.",
                            kind: .games, updated: nil)
    }
}

@MainActor private final class MacGamePlayer: NSObject, NSWindowDelegate, WKNavigationDelegate {
    private static var active: MacGamePlayer?
    private let window: NSWindow
    private let web: WKWebView
    private let file: URL
    private let package: String

    static func play(_ app: DirectoryApp) {
        guard let file = MacGame.file(app.package) else { return }
        if active?.package != app.package {
            active?.window.close()
            active = MacGamePlayer(app, file)
        }
        active?.window.makeKeyAndOrderFront(nil)
        if let active { active.window.makeFirstResponder(active.web) }
    }

    private init(_ app: DirectoryApp, _ file: URL) {
        self.file = file
        package = app.package
        let config = WKWebViewConfiguration()
        config.websiteDataStore = WKWebsiteDataStore(forIdentifier: UUID(uuidString: "686EF229-61AB-4331-AC33-1456EE00252B")!)
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        let h = min(840, (NSScreen.main?.visibleFrame.height ?? 820) - 70)
        let frame = NSRect(x: 0, y: 0, width: h * 0.5, height: h)
        web = WKWebView(frame: frame, configuration: config)
        window = NSWindow(contentRect: frame, styleMask: [.titled,.closable,.miniaturizable,.resizable],
                          backing: .buffered, defer: false)
        super.init()
        window.isReleasedWhenClosed = false
        window.title = app.title
        window.contentMinSize = NSSize(width: 320, height: 480)
        window.contentView = web
        window.delegate = self
        window.center()
        web.navigationDelegate = self
        web.loadFileURL(file, allowingReadAccessTo: file)
    }

    func webView(_ view: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let url = action.request.url
        decisionHandler(url?.isFileURL == true && url?.path == file.path ? .allow : .cancel)
    }
    func windowWillClose(_ notification: Notification) {
        web.stopLoading()
        web.navigationDelegate = nil
        window.contentView = nil
        if Self.active === self { Self.active = nil }
    }
}
