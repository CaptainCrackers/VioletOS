// Games uses the Apps gallery and launches installed games with Play.
import SwiftUI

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

    private func pictured(_ app: DirectoryApp) -> Bool { !DirectoryArt.shots(for: app.package).isEmpty }
    private var featured: DirectoryApp? {
        AppDirectory.featured(shared: directory.apps, builtIn: AppsPage.builtIn, games: true, pictured: pictured)
    }
    var body: some View {
        let top = featured
        let games = AppDirectory.games(shared: directory.apps, builtIn: AppsPage.builtIn, featured: top, pictured: pictured)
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
        install.label(app, installed: onPhone(app), open: "Play")
    }
    private func busy(_ app: DirectoryApp) -> Bool {
        install.busy(app, installed: onPhone(app))
    }

    private func act(_ app: DirectoryApp) {
        guard onPhone(app) else { return get(app) }
        if canOpenOnPhone, let openApp { openApp(app.package) } else { showPhone() }
    }
}
