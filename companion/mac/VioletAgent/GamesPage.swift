// Games: the games people have shared for Violet and the ones it comes with, on a page of their own. Where Apps
// is a tidy list on the window's ground, Games is a wall of posters on black: each game is shown by its own screen,
// and the page is dark whatever the window's appearance, so the games' colours carry it. The list and its order
// are AppDirectory's (the same directory as Apps, games only); the measures are Apps' golden-ratio scale.
import AVFoundation
import SwiftUI

struct GamesPage: View {
    @ObservedObject var directory: AppDirectoryStore
    /// the names of the apps on the phone, to say Play in place of Get
    var installed: Set<String> = []
    var canOpenOnPhone = true
    var openApp: ((String) -> Void)? = nil
    /// asks the agent for a game from the directory
    var get: (DirectoryApp) -> Void = { _ in }
    @Environment(\.showPhone) private var showPhone
    @State private var shown: DirectoryApp?

    // the page's own tones: black, one raised step, white ink and a soft ink that reads on both
    static let ground = Color(white: 0.043)
    static let tile = Color(white: 0.11)
    static let ink = Color(white: 0.94)
    static let soft = Color(white: 0.72)

    private func pictured(_ app: DirectoryApp) -> Bool { !DirectoryArt.shots(for: app.package).isEmpty }
    private var featured: DirectoryApp? {
        // a game the page has a film of comes first, then one it has pictures of
        let filmed = AppDirectory.featured(shared: directory.apps, builtIn: AppsPage.builtIn, games: true,
                                           pictured: { DirectoryArt.clip(for: $0.package) != nil })
        if let filmed, DirectoryArt.clip(for: filmed.package) != nil { return filmed }
        return AppDirectory.featured(shared: directory.apps, builtIn: AppsPage.builtIn, games: true, pictured: pictured)
    }
    private let columns = Array(repeating: GridItem(.flexible(), spacing: Phi.s8), count: 4)

    var body: some View {
        let top = featured
        let games = AppDirectory.games(shared: directory.apps, builtIn: AppsPage.builtIn, featured: top, pictured: pictured)
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text("Games").font(Violet.display(34)).tracking(-0.34).foregroundStyle(Self.ink)
                    .accessibilityAddTraits(.isHeader)
                if let top {
                    GameHero(app: top, action: actionLabel(top), open: { shown = top }, act: { act(top) })
                        .padding(.top, Phi.s21)
                }
                if case .failed(let message) = directory.status {
                    HStack(spacing: Phi.s13) {
                        Text(message).font(Violet.text(12)).foregroundStyle(Self.soft).fixedSize(horizontal: false, vertical: true)
                        Button("Try again") { Task { await directory.refresh(force: true) } }.buttonStyle(Pill(height: 30))
                    }
                    .padding(.top, Phi.s21)
                }
                Text("All games").font(Violet.text(15).weight(.medium)).foregroundStyle(Self.ink)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.top, Phi.s34).padding(.bottom, Phi.s13)
                LazyVGrid(columns: columns, alignment: .leading, spacing: Phi.s8) {
                    ForEach(games) { game in
                        Button { shown = game } label: { GamePoster(app: game) }
                            .buttonStyle(PosterPress())
                            .accessibilityLabel(game.title + ", " + AppDirectory.genre(for: game))
                            .accessibilityIdentifier("games.poster.\(game.id)")
                    }
                }
            }
            .padding(.top, Phi.s89)
            .padding(.bottom, Phi.s89)
            .padding(.horizontal, textInset)
            .frame(maxWidth: Violet.column, alignment: .leading)
            .padding(.horizontal, 32)
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.never)
        .background(Self.ground)
        .task { await directory.refresh() }
        // a game's box stands over the page; a click anywhere outside it, or Escape, puts it away
        .overlay {
            if let game = shown {
                ZStack {
                    Color.black.opacity(0.55)
                        .contentShape(Rectangle())
                        .onTapGesture { shown = nil }
                        .accessibilityLabel("Close")
                        .accessibilityAddTraits(.isButton)
                    DirectoryAppSheet(app: game, action: actionLabel(game), act: { shown = nil; act(game) }, close: { shown = nil })
                        .clipShape(RoundedRectangle(cornerRadius: Violet.card, style: .continuous))
                        .padding(Phi.s34)
                }
                .transition(.opacity)
            }
        }
        .animation(Violet.hover, value: shown != nil)
        // dark whatever the window is: the keys and the box on this page take their dark tones too
        .environment(\.colorScheme, .dark)
    }

    private func onPhone(_ app: DirectoryApp) -> Bool { app.builtIn || installed.contains(app.package) }
    private func actionLabel(_ app: DirectoryApp) -> String { onPhone(app) ? "Play" : "Get" }

    private func act(_ app: DirectoryApp) {
        guard onPhone(app) else { return get(app) }
        if canOpenOnPhone, let openApp { openApp(app.package) } else { showPhone() }
    }
}

/// The game at the top: its screens standing upright on the right, its first screen out of focus behind it all.
private struct GameHero: View {
    let app: DirectoryApp
    let action: String
    let open: () -> Void
    let act: () -> Void
    /// the column (700 less its insets) over φ²
    private static let height: CGFloat = 254
    /// with a film the card is taller by φ, so the film is seen whole
    private func height(filmed: Bool) -> CGFloat { filmed ? 411 : Self.height }

    var body: some View {
        let shots = DirectoryArt.shots(for: app.package)
        HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                Text("Featured").font(.system(size: 12, weight: .medium)).foregroundStyle(GamesPage.soft)
                Button(action: open) {
                    Text(app.title).font(Violet.display(34)).tracking(-0.34).foregroundStyle(GamesPage.ink)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.top, Phi.s8)
                Text(AppDirectory.line(for: app)).font(Violet.text(14.5)).foregroundStyle(GamesPage.soft).lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, Phi.s8)
                Spacer(minLength: Phi.s21)
                Button(action, action: act).buttonStyle(Pill(kind: .dark, height: Phi.s34))
                    .accessibilityLabel(action + " " + app.title)
            }
            .padding(.vertical, Phi.s21)
            .padding(.leading, Phi.s34)
            .frame(maxWidth: .infinity, alignment: .leading)
            if shots.isEmpty {
                AppMark(package: app.package, size: 144).frame(width: 254).frame(maxHeight: .infinity)
            } else {
                // a film of the game being played stands large, one still beside it; without a film, three stills
                HStack(alignment: .top, spacing: Phi.s13) {
                    if let clip = DirectoryArt.clip(for: app.package), let first = shots.first {
                        ClipView(url: clip).aspectRatio(first.size.width / first.size.height, contentMode: .fit)
                            .frame(width: 165)
                            .clipShape(RoundedRectangle(cornerRadius: Phi.s13, style: .continuous))
                            .padding(.top, Phi.s21)
                            .accessibilityHidden(true)
                        ShotView(image: first, width: 109).padding(.top, Phi.s55)
                    } else {
                        ForEach(Array(shots.prefix(3).enumerated()), id: \.offset) { i, shot in
                            ShotView(image: shot, width: 109).padding(.top, i == 1 ? Phi.s21 : Phi.s34)
                        }
                    }
                }
                .frame(height: height(filmed: DirectoryArt.clip(for: app.package) != nil), alignment: .top)
                .padding(.horizontal, Phi.s34)
            }
        }
        .frame(minHeight: height(filmed: !shots.isEmpty && DirectoryArt.clip(for: app.package) != nil))
        .background {
            ZStack {
                GamesPage.tile
                if let first = shots.first {
                    Image(nsImage: first).resizable().aspectRatio(contentMode: .fill)
                        .blur(radius: Phi.s55).opacity(0.5)
                        .accessibilityHidden(true)
                }
                Color.black.opacity(0.34)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: Violet.card, style: .continuous))
    }
}

/// One game as a poster in the golden ratio: its own screen, then a foot with its name and what kind of game it is.
private struct GamePoster: View {
    let app: DirectoryApp
    /// under the pointer, a game the page has a film of plays it
    @State private var hover = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.clear
                .aspectRatio(1 / 1.618, contentMode: .fit)
                .overlay(alignment: .top) {
                    if let shot = DirectoryArt.shots(for: app.package).first {
                        Image(nsImage: shot).resizable().aspectRatio(contentMode: .fill)
                            .overlay(alignment: .top) {
                                if hover, let clip = DirectoryArt.clip(for: app.package) {
                                    ClipView(url: clip).aspectRatio(shot.size.width / shot.size.height, contentMode: .fill)
                                        .transition(.opacity)
                                }
                            }
                    } else {
                        AppMark(package: app.package, size: Phi.s55).frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .clipped()
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(app.title).font(Violet.text(14)).foregroundStyle(GamesPage.ink)
                Text(AppDirectory.genre(for: app)).font(Violet.text(12)).foregroundStyle(GamesPage.soft)
            }
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(Phi.s13)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(GamesPage.tile)
        .clipShape(RoundedRectangle(cornerRadius: Phi.s13, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: Phi.s13, style: .continuous))
        .onHover { hover = $0 }
        .animation(Violet.hover, value: hover)
    }
}

/// A poster under the pointer lifts a little; pressed, it settles.
private struct PosterPress: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { PressBody(configuration: configuration) }
    private struct PressBody: View {
        let configuration: Configuration
        @State private var hover = false
        var body: some View {
            configuration.label
                .scaleEffect(configuration.isPressed ? 0.98 : (hover ? 1.02 : 1))
                .animation(Violet.hover, value: hover)
                .animation(Violet.press, value: configuration.isPressed)
                .onHover { hover = $0 }
        }
    }
}

extension DirectoryArt {
    /// A short silent film of the game being played, recorded from the game itself (DirectoryArt/); nil when
    /// the page has none of it.
    static func clip(for package: String) -> URL? {
        Bundle.main.url(forResource: "directory-\(package)", withExtension: "mp4")
    }
}

/// A film that plays over and over without sound, and rests while its page is not on screen.
private struct ClipView: NSViewRepresentable {
    let url: URL

    final class Screen: NSView {
        let player = AVQueuePlayer()
        private var looper: AVPlayerLooper?
        private let film = AVPlayerLayer()

        init(url: URL) {
            super.init(frame: .zero)
            wantsLayer = true
            player.isMuted = true
            player.preventsDisplaySleepDuringVideoPlayback = false
            looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url))
            film.player = player
            film.videoGravity = .resizeAspectFill
            layer?.addSublayer(film)
        }
        required init?(coder: NSCoder) { nil }

        override func layout() {
            super.layout()
            film.frame = bounds
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { player.pause() } else { player.play() }
        }
    }

    func makeNSView(context: Context) -> Screen { Screen(url: url) }
    func updateNSView(_ view: Screen, context: Context) {}
}
