// GitHub on screen: its card on Settings > Models, the sheet that connects it (a one-time code and the browser, no
// Terminal), the question before an app is made public, and the line a build's card carries once it is shared.
// What they say and do is in GitHubConnect.swift.
import AppKit
import SwiftUI

extension GitHubAccount {
    static let shared = GitHubAccount(
        cli: AgentSetupTool.githubCLI.map { GitHubCLIProcess(path: $0) },
        openBrowser: { NSWorkspace.shared.open($0) },
        copy: { code in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(code, forType: .string)
        })
}

extension GitHubShareScript {
    /// The scripts the app carries, found when an app is shared (the host model is not read before then).
    static func inApp() -> URL { AppDelegate.shared.repo.appendingPathComponent("companion/mac") }
}

extension GitHubShares {
    static let shared = GitHubShares(
        sharer: GitHubShareScript(directory: GitHubShareScript.inApp, gh: AgentSetupTool.githubCLI,
                                  python: { HermeticToolchain.shared.python() ?? "/usr/bin/python3" },
                                  support: { AgentIsolation.effectiveSupportDirectory() }),
        account: .shared, receiptURL: AgentIsolation.effectiveSupportDirectory().appendingPathComponent("published-apps.json"))

    /// "Share to the Store" on a build: puts the question for that app. The workspace and the repository's name are
    /// the ones the voice side's share_app uses for the same phone.
    func request(for build: BuildCardState, workspace: URL? = nil) -> GitHubShareRequest {
        let host = AppDelegate.shared
        let tenant = build.deviceID.flatMap { host.tenants[$0] } ?? (build.deviceID == nil ? host.emulatorTenant : nil)
        var request = GitHubShareRequest(id: Self.key(device: build.deviceID, app: build.appName ?? build.title),
                                         title: build.name, appName: build.appName, workspace: build.sourceWorkspace ?? workspace ?? tenant?.workspace)
        if let phone = tenant?.phone {
            request.namespace = phone.key == host.legacyWorkspaceOwner ? "" : String(phone.key.prefix(12))
            if phone.allowPublishing == false { request.blocked = GitHubWords.sharingOff }
        }
        if request.appName == nil || request.workspace == nil { request.blocked = GitHubWords.notAnApp }
        return request
    }

    func ask(_ build: BuildCardState, workspace: URL? = nil) {
        let request = request(for: build, workspace: workspace)
        if let known = publication(request) {
            askRelease(request, repository: known.repository)
        } else { ask(request) }
    }

    /// "Share X to the store" (or "share it to the store", "publish X"), typed in a chat that has X built: the
    /// question is put and the words are not sent.
    /// False for anything else, which goes to the chat as before.
    func takes(_ text: String, items: [ConversationItem]) -> Bool {
        if takesRelease(text) { return true }
        let builds = items.compactMap { item -> BuildCardState? in
            guard case .build(let build) = item.kind, build.isApp, build.status == .done, build.appName != nil else { return nil }
            return build
        }
        guard let found = GitHubShareIntent.match(text, names: builds.map(\.name)) else { return false }
        ask(builds[found])
        return true
    }
}

/// Only the normal catalog cache can supply prior verified-release evidence.
private struct CachedPublicationCatalog: Decodable { let apps: [DirectoryApp] }

extension GitHubShares {
    func adoptCatalogRelease(_ build: BuildCardState, workspace: URL? = nil) {
        let request = request(for: build, workspace: workspace)
        guard publication(request)?.release == nil, let owner = GitHubAccount.shared.name,
              let app = request.appName else { return }
        let repo = owner + "/" + app + (request.namespace.isEmpty ? "" : "-" + request.namespace)
        let cache = AppDelegate.shared.support.appendingPathComponent("app-directory.json")
        guard let data = try? Data(contentsOf: cache), data.count <= 4 * 1024 * 1024,
              let saved = try? JSONDecoder().decode(CachedPublicationCatalog.self, from: data),
              let found = saved.apps.first(where: { $0.repo.caseInsensitiveCompare(repo) == .orderedSame }),
              let release = found.release,
              AppDirectory.isCompatibleRelease(release, repo: found.repo, package: app),
              let repository = URL(string: "https://github.com/" + found.repo) else { return }
        let releaseURL = release.url.deletingLastPathComponent().absoluteString
            .replacingOccurrences(of: "/releases/download/", with: "/releases/tag/")
        guard let page = URL(string: releaseURL) else { return }
        _ = rememberPublication(request, repository: repository, release: page)
    }
}

/// Shared by the builder, chat and app details so published apps keep a direct release link.
struct GitHubPublicationActions: View {
    let build: BuildCardState
    var workspace: URL? = nil
    let share: () -> Void
    @ObservedObject private var shares = GitHubShares.shared
    @ObservedObject private var account = GitHubAccount.shared
    @ObservedObject private var directory = AppDirectoryStore.shared
    var body: some View {
        let request = shares.request(for: build, workspace: workspace)
        let published = shares.publication(request)
        Group {
            if let release = published?.release {
                Link("View release", destination: release)
                    .buttonStyle(Pill(height: 34))
                    .accessibilityIdentifier("share.view_release")
                Button("Update published app", action: share)
                    .accessibilityIdentifier("share.update")
            } else {
                Button(published == nil ? "Share app" : "Create downloadable release", action: share)
                    .accessibilityIdentifier("share.start")
            }
        }
        .task(id: (account.name ?? "") + String(describing: directory.status)) {
            if account.name == nil { account.refresh() }
            shares.adoptCatalogRelease(build, workspace: workspace)
        }
    }
}

/// GitHub on Settings > Models, under the ChatGPT account: connected as someone, or the key that connects it.
struct ModelsGitHubRow: View {
    @ObservedObject private var account = GitHubAccount.shared
    @ObservedObject private var shares = GitHubShares.shared
    @State private var confirming = false

    private var preview: Bool { PreviewScreen.requested != nil }
    private var card: GitHubCard {
        preview ? GitHubCard(state: GitHubWords.notConnected, line: GitHubWords.purpose, button: GitHubWords.connect) : account.card
    }

    var body: some View {
        let card = card
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        Text(GitHubWords.title).font(Violet.text(15).weight(.medium)).foregroundStyle(Violet.ink)
                        ModelsStateWord(text: card.state, ready: card.ready)
                    }
                    Text(card.line).font(Violet.text(13)).foregroundStyle(Violet.inkSoft)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                if card.button == GitHubWords.disconnect {
                    Button(GitHubWords.disconnect) { confirming = true }
                        .buttonStyle(Pill(height: 34)).fixedSize()
                        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Violet.line).allowsHitTesting(false))
                        .accessibilityIdentifier("github.disconnect")
                        .confirmationDialog(GitHubWords.disconnectQuestion, isPresented: $confirming, titleVisibility: .visible) {
                            Button(GitHubWords.disconnect, role: .destructive, action: account.disconnect)
                            Button(GitHubWords.cancel, role: .cancel) {}
                        } message: {
                            Text(GitHubWords.disconnectDetail)
                        }
                } else if let button = card.button {
                    // on the right, where Disconnect sits, so the key does not jump when the state changes
                    Button(button, action: account.press).buttonStyle(Pill(kind: .dark, height: 34)).fixedSize()
                        .disabled(preview)
                        .accessibilityIdentifier("models.connect_github")
                }
            }
        }
        .padding(.horizontal, ModelsLayout.inset)
        .padding(.vertical, 14)
        .modelsTile()
        .onAppear { if !preview { account.refresh() } }
        // (the question before sharing connects in its own sheet)
        .sheet(isPresented: Binding(get: { account.signIn != nil && shares.asking == nil },
                                    set: { if !$0 { account.cancelSignIn() } })) {
            GitHubSheet(heading: GitHubWords.connectTitle) {
                GitHubCodeBox(account: account)
            } keys: {
                Button(GitHubWords.cancel, action: account.cancelSignIn).buttonStyle(Pill(height: 34))
                    .keyboardShortcut(.cancelAction)
            }
        }
    }
}

/// A sheet about GitHub: a heading, what it says, its keys at the trailing edge.
private struct GitHubSheet<Content: View, Keys: View>: View {
    let heading: String
    @ViewBuilder var content: () -> Content
    @ViewBuilder var keys: () -> Keys

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(heading).font(Violet.display(24)).foregroundStyle(Violet.ink)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            content()
            HStack(spacing: 8) {
                Spacer()
                keys()
            }
            .padding(.top, 4)
        }
        .padding(26)
        .frame(width: 400)
        .background(Violet.ground)
    }
}

/// Connecting, once gh has started: the one-time code and the key that copies it and opens GitHub.
private struct GitHubCodeBox: View {
    @ObservedObject var account: GitHubAccount
    @State private var opened = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if case .code(let code) = account.signIn {
                Text(GitHubWords.enterCode).font(Violet.text(14)).foregroundStyle(Violet.inkSoft)
                Text(code).font(.system(size: 28, weight: .medium, design: .monospaced)).foregroundStyle(Violet.ink)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("github.code")
                Button(GitHubWords.copyAndOpen) {
                    account.copyCodeAndOpen()
                    opened = true
                }
                .buttonStyle(Pill(kind: .dark, height: 34))
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("github.copy_and_open")
                if opened, account.problem == nil {
                    Text(GitHubWords.finishInBrowser).font(Violet.text(13)).foregroundStyle(Violet.inkSoft)
                }
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(GitHubWords.gettingCode).font(Violet.text(14)).foregroundStyle(Violet.inkSoft)
                }
            }
            if let problem = account.problem {
                Text(problem).font(Violet.text(13)).foregroundStyle(Violet.inkSoft)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// The question before an app is made public, and before that the way to connect GitHub when it is not.
private struct GitHubShareSheet: View {
    let request: GitHubShareRequest
    @ObservedObject var account: GitHubAccount
    @ObservedObject var shares: GitHubShares
    @State private var releaseCopied = false

    private var cancel: some View {
        Button(GitHubWords.cancel) {
            account.cancelSignIn()
            shares.cancel()
        }
        .buttonStyle(Pill(height: 34))
        .keyboardShortcut(.cancelAction)
        .accessibilityIdentifier("share.cancel")
    }

    private func words(_ text: String) -> some View {
        Text(text).font(Violet.text(14)).foregroundStyle(Violet.inkSoft)
            .fixedSize(horizontal: false, vertical: true)
    }

    var body: some View {
        if let state = shares.states[request.id] {
            GitHubSheet(heading: request.title) {
                switch state {
                case .sharing:
                    HStack(spacing: 12) {
                        ProgressView().controlSize(.small)
                        words(request.releaseRepository == nil ? "Sharing on GitHub…" : "Building and publishing release…")
                    }
                case .shared(let url), .sharedUnlisted(let url):
                    words(request.releaseRepository == nil ? "Your app’s code is public on GitHub." : "Your downloadable release is ready.")
                    Link("View on GitHub", destination: url)
                        .font(Violet.text(15).weight(.medium)).foregroundStyle(Violet.ink)
                        .accessibilityIdentifier("share.result.github")
                    if request.releaseRepository == nil {
                        Button("Create downloadable release") { shares.askRelease(request, repository: url) }
                            .buttonStyle(Pill(kind: .dark, height: 34))
                            .accessibilityIdentifier("share.result.create_release")
                        words(GitHubWords.notListed)
                    Button(releaseCopied ? "Instructions copied" : "Copy release instructions") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(shares.rememberHandoff(request, repository: url), forType: .string)
                        releaseCopied = true
                    }
                    .buttonStyle(Pill(height: 34))
                    .accessibilityIdentifier("share.result.release_instructions")
                    words("Paste these into your coding agent to prepare and test an installable release.")
                    }
                case .failed(let reason):
                    words("Couldn’t share your app.")
                    words(reason)
                }
            } keys: {
                Button(state == .sharing ? "Close" : "Done") { shares.cancel() }
                    .buttonStyle(Pill(height: 34))
                    .accessibilityIdentifier("share.result.close")
                if case .failed = state {
                    Button("Try again") { shares.ask(request) }
                        .buttonStyle(Pill(kind: .dark, height: 34))
                        .accessibilityIdentifier("share.result.retry")
                }
            }
            .interactiveDismissDisabled(state == .sharing)
        } else if let blocked = request.blocked {
            GitHubSheet(heading: request.title) { words(blocked) } keys: { cancel }
        } else if let name = account.name {
            GitHubSheet(heading: request.releaseRepository == nil ? GitHubWords.shareQuestion(request.title) : "Publish a release of \(request.title)?") {
                words(request.releaseRepository == nil ? GitHubWords.shareDetail(name) : "Build this project, open it in Preview, and publish its source and installable download under \(name).")
            } keys: {
                cancel
                Button(request.releaseRepository == nil ? GitHubWords.sharePublicly : "Build and publish") { shares.confirm() }
                    .buttonStyle(Pill(kind: .dark, height: 34))
                    .accessibilityIdentifier("share.publicly")
            }
        } else if account.signIn != nil {
            GitHubSheet(heading: GitHubWords.connectTitle) { GitHubCodeBox(account: account) } keys: { cancel }
        } else {
            let card = account.card
            GitHubSheet(heading: GitHubWords.connectToShare) {
                if account.status == .checking {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        words(GitHubWords.checking)
                    }
                } else if card.line != GitHubWords.purpose {
                    words(card.line)
                }
            } keys: {
                cancel
                if let button = card.button {
                    Button(button, action: account.press).buttonStyle(Pill(kind: .dark, height: 34))
                        .accessibilityIdentifier("share.connect_github")
                }
            }
        }
    }
}

private struct GitHubShareSheetHost: ViewModifier {
    let scheme: ColorScheme?
    @ObservedObject private var shares = GitHubShares.shared

    func body(content: Content) -> some View {
        content.sheet(item: $shares.presented, onDismiss: GitHubAccount.shared.cancelSignIn) { request in
            GitHubShareSheet(request: request, account: .shared, shares: shares)
                .preferredColorScheme(scheme)
        }
    }
}

extension View {
    /// Where "Share X publicly?" comes up, for the whole window.
    func githubShareSheet(scheme: ColorScheme?) -> some View { modifier(GitHubShareSheetHost(scheme: scheme)) }
}

/// Under a build once sharing it was confirmed: "Sharing…", then "Shared." and the repository's link, or why not.
struct GitHubShareLine: View {
    let build: BuildCardState
    @ObservedObject private var shares = GitHubShares.shared
    @ObservedObject private var account = GitHubAccount.shared
    @ObservedObject private var directory = AppDirectoryStore.shared

    var body: some View {
        let request = shares.request(for: build)
        let published = shares.publication(request)
        VStack(alignment: .leading, spacing: 5) {
            if let state = shares.states[request.id] {
                if case .sharing = state {
                    HStack { ProgressView().controlSize(.small); Text(state.words) }
                } else if case .failed = state {
                    Text(state.words).foregroundStyle(Violet.problemInk)
                }
            }
            if let published {
                if let release = published.release {
                    Link("View release", destination: release).foregroundStyle(Violet.ink).underline()
                        .accessibilityIdentifier("share.view_release")
                    let visible = directory.apps.contains { published.repository.path.lowercased() == "/" + $0.repo.lowercased() }
                    Text(visible ? "Available in the Store." : "Release published. Not in this Store catalog.")
                } else {
                    Link("View source", destination: published.repository).foregroundStyle(Violet.ink).underline()
                    Text("Source published. Create a downloadable release for the Store.")
                }
            }
        }
        .font(Violet.text(13).weight(.medium)).foregroundStyle(Violet.inkSoft)
        .accessibilityIdentifier("build.share_state")
        .task(id: (account.name ?? "") + String(describing: directory.status)) {
            if account.name == nil { account.refresh() }
            shares.adoptCatalogRelease(build)
        }
    }
}
