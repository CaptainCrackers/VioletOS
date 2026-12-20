// Compile alongside GitHubConnect.swift and run the resulting host executable.
//
// GitHub for sharing apps, against a fake gh (a shell script this test writes; no network, no GitHub): connecting
// from the app (the code gh prints, the browser, the ending when gh leaves well, badly or is cancelled), the card's
// words in each state, disconnecting, and sharing, which happens only after the question was put and confirmed.
// The last part runs the real scripts/share.py through the app's entry with the fake gh and the Mac's git.
//
// What this establishes: Violet's side (which gh commands it runs, that it reads the code, stops gh on Cancel, never
// shares without the press, and what it says). What it does not: that the real gh prints its code the same way
// when it is not in a terminal, that GitHub's page takes the code, or that the Keychain lets the app's gh read a
// sign-in another gh made.
import Foundation

@main
enum GitHubConnectHostTest {
    static let fm = FileManager.default
    static let mac = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

    /// gh, as far as Violet uses it. Files in $FAKE_GH say how it behaves: `signed-in` (the account is owner),
    /// `agree` (GitHub said yes to the code), `refuse` (sign-in ends badly), `logout-fails`.
    static let script = """
    #!/bin/sh
    D="$FAKE_GH"
    echo "$*" >> "$D/calls"
    [ -t 0 ] && { echo "stdin is a terminal" >> "$D/calls"; exit 97; }
    [ "$GH_PROMPT_DISABLED" = 1 ] || exit 98
    case "$1 $2" in
    "auth login")
        [ "$*" = "auth login --hostname github.com --git-protocol https --web" ] || exit 96
        echo "! First copy your one-time code: 1A2B-3C4D" >&2
        echo "Open this URL to continue in your web browser: https://github.com/login/device" >&2
        trap 'touch "$D/stopped"; exit 143' TERM
        [ -e "$D/refuse" ] && { echo "error: device code expired" >&2; exit 1; }
        while [ ! -e "$D/agree" ]; do sleep 0.02; done
        touch "$D/signed-in"
        echo "Authentication complete." >&2
        exit 0 ;;
    "auth logout")
        [ "$*" = "auth logout --hostname github.com --user owner" ] || exit 96
        [ -e "$D/logout-fails" ] && exit 1
        rm -f "$D/signed-in"; exit 0 ;;
    "api --hostname")
        [ "$*" = "api --hostname github.com user --jq .login" ] || exit 96
        [ -e "$D/offline" ] && { echo "error connecting to api.github.com" >&2; exit 1; }
        [ -e "$D/signed-in" ] && { echo owner; exit 0; }
        echo "To get started with GitHub CLI, please run:  gh auth login" >&2; exit 4 ;;
    "repo view") exit 1 ;;
    "repo create") exit 0 ;;
    "repo edit") exit 0 ;;
    esac
    exit 95

    """

    final class Sharer: GitHubSharing {
        var asked: [(URL, String, String)] = []
        var done: ((GitHubShareResult) -> Void)?
        func share(workspace: URL, name: String, namespace: String, done: @escaping (GitHubShareResult) -> Void) {
            asked.append((workspace, name, namespace))
            self.done = done
        }
    }

    static func main() throws {
        let root = fm.temporaryDirectory.appendingPathComponent("Violet Agent's GitHub test \(UUID())")
        defer { try? fm.removeItem(at: root) }
        let state = root.appendingPathComponent("fake state")
        try fm.createDirectory(at: state, withIntermediateDirectories: true)
        // (a path with a space and a quote, as the app's own is: "Violet Agent.app/Contents/Helpers")
        let gh = root.appendingPathComponent("gh")
        precondition(fm.createFile(atPath: gh.path, contents: Data(script.utf8), attributes: [.posixPermissions: 0o755]))
        func set(_ name: String, _ on: Bool = true) {
            let file = state.appendingPathComponent(name)
            if on { fm.createFile(atPath: file.path, contents: nil) } else { try? fm.removeItem(at: file) }
        }
        func has(_ name: String) -> Bool { fm.fileExists(atPath: state.appendingPathComponent(name).path) }
        func calls() -> [String] {
            ((try? String(contentsOf: state.appendingPathComponent("calls"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }
        var environment = ProcessInfo.processInfo.environment
        environment["FAKE_GH"] = state.path
        let cli = GitHubCLIProcess(path: gh.path, environment: environment)

        var opened: [URL] = [], copied: [String] = [], browserWorks = true
        func account(_ cli: GitHubCLI?) -> GitHubAccount {
            GitHubAccount(cli: cli, openBrowser: { opened.append($0); return browserWorks }, copy: { copied.append($0) })
        }

        // what gh says, read: the account, and the one-time code
        precondition(GitHubAccount.account(exit: 0, said: "owner\n") == .connected("owner"))
        precondition(GitHubAccount.account(exit: 4, said: "") == .notConnected)
        precondition(GitHubAccount.account(exit: 1, said: "HTTP 401: Bad credentials") == .notConnected)
        precondition(GitHubAccount.account(exit: 1, said: "error connecting to api.github.com") == .unreachable)
        precondition(GitHubAccount.account(exit: 0, said: "not a login!") == .unreachable)
        precondition(GitHubAccount.code(in: "! First copy your one-time code: 1A2B-3C4D\nOpen this URL") == "1A2B-3C4D")
        precondition(GitHubAccount.code(in: "Open this URL to continue: https://github.com/login/device") == nil)
        precondition(GitHubAccount.code(in: "gh-arm64 9f8e7d6c-1234-4abc") == nil)
        // only gh's own scopes are asked for, and the sign-in is the Mac's (no host or config of Violet's own)
        precondition(!GitHubAccount.signInArguments.contains("--scopes") && !GitHubAccount.signInArguments.contains("-s"))

        // no gh in the app: the card says so and offers nothing
        let none = account(nil)
        precondition(none.card == GitHubCard(state: "Unavailable", line: "This copy of Violet Agent can’t connect to GitHub."))
        none.connect(); none.press()
        precondition(none.signIn == nil)

        // not connected: "Not connected", the grey line, Connect
        let a = account(cli)
        precondition(a.card == GitHubCard(state: "Checking…", line: "Lets you share apps you make."))
        a.refresh()
        wait { a.status != .checking }
        precondition(a.status == .notConnected)
        precondition(a.card == GitHubCard(state: "Not connected", line: "Lets you share apps you make.", button: "Connect"))

        // Connect, and GitHub refuses (the code ran out): the sheet closes, the card says why and offers Try again
        set("refuse")
        a.press()
        precondition(a.signIn == .starting && a.card == GitHubCard(state: "Waiting for GitHub", line: "Lets you share apps you make."))
        wait { a.signIn == nil }
        precondition(a.status == .notConnected)
        precondition(a.card == GitHubCard(state: "Not connected", line: "GitHub sign-in didn’t finish. Try again.", button: "Try again"))
        precondition(opened.isEmpty && copied.isEmpty, "nothing opens before the key is pressed")
        set("refuse", false)

        // Try again, then Cancel while gh waits: gh is stopped, nothing is said about it
        a.press()
        wait { a.signIn == .code("1A2B-3C4D") }
        precondition(a.signIn == .code("1A2B-3C4D"), "the code gh printed shows")
        a.cancelSignIn()
        precondition(a.signIn == nil && a.problem == nil)
        wait { has("stopped") }
        precondition(has("stopped"), "Cancel ends gh")
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        precondition(a.status == .notConnected && a.problem == nil && !has("signed-in"))
        precondition(a.card.button == "Connect")

        // Connect: the code, "Copy code and open GitHub", then GitHub agrees and gh leaves: connected
        a.press()
        a.connect()   // (a second press while one is under way starts nothing)
        wait { a.signIn == .code("1A2B-3C4D") }
        a.copyCodeAndOpen()
        precondition(copied == ["1A2B-3C4D"] && opened == [URL(string: "https://github.com/login/device")!])
        precondition(a.problem == nil && a.signIn == .code("1A2B-3C4D"), "it waits for gh, not for the browser")
        set("agree")
        wait { a.name != nil }
        precondition(a.status == .connected("owner") && a.signIn == nil)
        precondition(a.card == GitHubCard(state: "Connected as owner", ready: true, line: "Lets you share apps you make.", button: "Disconnect"))
        precondition(calls().filter { $0.hasPrefix("auth login") }.count == 3, "three sign-ins were started, each by a press")
        precondition(!calls().contains("stdin is a terminal"))

        // a browser that will not open: the code stays, with where to go
        set("signed-in", false); set("agree", false)
        let b = account(cli)
        b.refresh(); wait { b.status == .notConnected }
        b.connect(); wait { b.signIn == .code("1A2B-3C4D") }
        browserWorks = false
        b.copyCodeAndOpen()
        precondition(b.problem == "Couldn’t open your browser. Go to github.com/login/device." && b.signIn != nil)
        browserWorks = true
        set("agree"); wait { b.name != nil }
        precondition(b.status == .connected("owner"))

        // GitHub cannot be reached: not "Not connected" (the sign-in may be there), and Try again asks again
        set("offline")
        let c = account(cli)
        c.refresh(); wait { c.status != .checking }
        precondition(c.card == GitHubCard(state: "Can’t reach GitHub", line: "Check your internet connection, then try again.", button: "Try again"))
        set("offline", false)
        c.press(); wait { c.name != nil }
        precondition(c.status == .connected("owner"))

        // Disconnect signs this Mac's gh out of that account; when gh cannot, the card says so and stays connected
        precondition(GitHubWords.disconnectQuestion == "Disconnect GitHub?")
        precondition(GitHubWords.disconnectDetail == "This also signs out gh and git for GitHub on this Mac. Apps you shared stay on GitHub.")
        set("logout-fails")
        c.press()   // (the key itself disconnects nothing: the confirmation does)
        precondition(!c.disconnecting)
        c.disconnect()
        precondition(c.card == GitHubCard(state: "Disconnecting…", line: "Lets you share apps you make."))
        wait { !c.disconnecting && c.problem != nil }
        wait { c.card.line == "Couldn’t disconnect. Try again." && c.name != nil }
        precondition(c.status == .connected("owner") && c.card.line == "Couldn’t disconnect. Try again.")
        set("logout-fails", false)
        c.disconnect(); wait { c.status == .notConnected }
        precondition(c.status == .notConnected && !has("signed-in"))
        precondition(c.card == GitHubCard(state: "Not connected", line: "Lets you share apps you make.", button: "Connect"))
        precondition(calls().last { $0.hasPrefix("auth logout") } == "auth logout --hostname github.com --user owner")

        // ---- sharing

        // the question's words
        precondition(GitHubWords.shareQuestion("Scorekeeper") == "Share Scorekeeper publicly?")
        precondition(GitHubWords.shareDetail("owner") == "This puts the app’s code on GitHub under owner. Anyone can see and download the code. You can delete it on GitHub later.")
        precondition(GitHubWords.shareDetail("owner").filter { $0 == "." }.count == 3, "at most three sentences")
        precondition(GitHubWords.sharePublicly == "Share publicly" && GitHubWords.connectToShare == "Connect GitHub to share apps")

        let workspace = root.appendingPathComponent("workspace")
        let request = GitHubShareRequest(id: GitHubShares.key(device: "aabbcc001122", app: "game"), title: "Game",
                                         appName: "game", workspace: workspace, namespace: "aabbcc001122")
        let sharer = Sharer()
        // not connected: the question can be put, and confirming shares nothing
        let prompt = GitHubShares.releasePrompt(request, repository: URL(string: "https://github.com/owner/game")!)
        precondition(prompt.contains(workspace.path) && prompt.contains("python/game") && prompt.contains("apps/game"))
        precondition(prompt.contains("game-violet-aarch64.elf") && prompt.contains("Keep Python apps in Python") && prompt.contains("game-violet.py") && prompt.contains("non-draft"))
        let shares = GitHubShares(sharer: sharer, account: c)
        precondition(!shares.takesRelease(prompt), "arbitrary pasted instructions cannot publish")
        let remembered = shares.rememberHandoff(request, repository: URL(string: "https://github.com/owner/game")!)
        precondition(!shares.takesRelease(remembered + " changed"), "only the exact locally issued handoff is accepted")
        precondition(shares.takesRelease(remembered), "the real copied prompt opens native release confirmation")
        precondition(shares.asking?.releaseRepository?.absoluteString == "https://github.com/owner/game")
        precondition(sharer.asked.isEmpty, "pasting never publishes without confirmation")
        shares.cancel()
        precondition(!shares.confirm(), "nothing asked, nothing shared")
        shares.ask(request)
        precondition(shares.asking == request)
        precondition(!shares.confirm() && sharer.asked.isEmpty && shares.asking == request, "not connected: nothing is shared")
        // connecting from the question's sheet, then the question stands and waits for the press
        c.connect(); wait { c.name != nil }
        precondition(c.name == "owner" && shares.asking == request && sharer.asked.isEmpty, "connecting shares nothing")
        let receiptFile = root.appendingPathComponent("published-apps.json")
        let receipts = GitHubShares(sharer: sharer, account: c, receiptURL: receiptFile)
        let repo = URL(string: "https://github.com/owner/game-aabbcc001122")!
        let release = URL(string: "https://github.com/owner/game-aabbcc001122/releases/tag/v1")!
        precondition(receipts.rememberPublication(request, repository: repo))
        precondition(receipts.publication(request)?.release == nil, "source publication is distinct from a release")
        precondition(receipts.rememberPublication(request, repository: repo, release: release))
        let reopened = GitHubShares(sharer: sharer, account: c, receiptURL: receiptFile)
        precondition(reopened.publication(request)?.release == release, "verified release survives relaunch")
        var otherProject = request
        otherProject.workspace = root.appendingPathComponent("other-workspace")
        precondition(reopened.publication(otherProject) == nil, "same app in another workspace has its own receipt")
        precondition(!reopened.rememberPublication(request, repository: URL(string: "https://github.com/another/game-aabbcc001122")!, release: release))
        precondition(!reopened.rememberPublication(request, repository: repo, release: URL(string: "https://example.com/release")!))
        precondition(!reopened.rememberPublication(request, repository: repo, release: URL(string: "https://github.com/owner/another/releases/tag/v1")!))
        precondition(reopened.rememberPublication(request, repository: repo))
        precondition(reopened.publication(request)?.release == release, "updating source retains the previous release link")
        let disconnected = GitHubAccount(cli: nil, openBrowser: { _ in false }, copy: { _ in })
        let otherAccount = GitHubShares(sharer: sharer, account: disconnected, receiptURL: receiptFile)
        precondition(otherAccount.publication(request) == nil, "receipts never appear for an unverified account")
        // Cancel
        shares.cancel()
        precondition(shares.asking == nil && !shares.confirm() && sharer.asked.isEmpty && shares.states.isEmpty)
        // an app that cannot be shared is never shared
        var blocked = request
        blocked.blocked = GitHubWords.sharingOff
        shares.ask(blocked)
        precondition(!shares.confirm() && sharer.asked.isEmpty)
        var nameless = request
        nameless.appName = nil
        shares.ask(nameless)
        precondition(!shares.confirm() && sharer.asked.isEmpty)
        // "Share publicly": it is shared once, the card says "Sharing…", then "Shared." and the link
        shares.ask(request)
        precondition(shares.confirm())
        precondition(sharer.asked.count == 1 && sharer.asked[0] == (workspace, "game", "aabbcc001122"))
        precondition(shares.asking == nil && shares.states[request.id] == .sharing && shares.states[request.id]?.words == "Sharing…")
        shares.ask(request)
        precondition(shares.asking == nil && !shares.confirm() && sharer.asked.count == 1, "one share of an app at a time")
        sharer.done?(GitHubShareResult(ok: true, url: URL(string: "https://github.com/owner/game-aabbcc001122")))
        precondition(shares.states[request.id] == .shared(URL(string: "https://github.com/owner/game-aabbcc001122")!))
        precondition(shares.states[request.id]?.words == "Shared. github.com/owner/game-aabbcc001122")
        precondition(shares.presented == request, "success stays visible with the repository link")
        shares.cancel()
        precondition(shares.presented == nil)
        // and when it fails, why; it can be asked again
        shares.ask(request)
        precondition(shares.confirm())
        sharer.done?(GitHubShareResult(ok: false, reason: "gh repo create failed: name already exists"))
        precondition(shares.states[request.id]?.words == "Couldn’t share. gh repo create failed: name already exists")
        precondition(sharer.asked.count == 2)

        // share.py's answer, read: only a github.com link counts as shared
        precondition(GitHubShareResult.read(Data(#"{"ok": true, "url": "https://github.com/owner/game"}"#.utf8))
            == GitHubShareResult(ok: true, url: URL(string: "https://github.com/owner/game")))
        precondition(!GitHubShareResult.read(Data(#"{"ok": true, "url": "https://example.com/owner/game"}"#.utf8)).ok)
        precondition(GitHubShareResult.read(Data(#"{"ok": false, "reason": "There is no app named game in the workspace."}"#.utf8))
            == GitHubShareResult(ok: false, reason: "There is no app named game in the workspace."))
        precondition(GitHubShareResult.read(Data()) == GitHubShareResult(ok: false, reason: "The share didn’t finish."))

        // public, but the store's topic could not be put on it: the card says both, and never "Couldn’t share"
        precondition(GitHubShareResult.read(Data(#"{"ok": true, "url": "https://github.com/owner/game", "listed": false}"#.utf8))
            == GitHubShareResult(ok: true, url: URL(string: "https://github.com/owner/game"), listed: false))
        shares.ask(request)
        precondition(shares.confirm())
        sharer.done?(GitHubShareResult(ok: true, url: URL(string: "https://github.com/owner/game-aabbcc001122"), listed: false))
        precondition(shares.states[request.id]?.words
            == "Shared. github.com/owner/game-aabbcc001122 A compatible downloadable release is needed before this app appears in the Store.")

        // "Share X to the store", typed: the latest app of that name; anything else is a message for the chat
        let built = ["Scorekeeper", "Plant Diary", "Scorekeeper"]
        precondition(GitHubShareIntent.match("Share Scorekeeper to the store", names: built) == 2)
        precondition(GitHubShareIntent.match("  share plant diary to the Store. ", names: built) == 1)
        precondition(GitHubShareIntent.match("Share Chess to the store", names: ["Scorekeeper"]) == nil)
        precondition(GitHubShareIntent.match("Can you share Scorekeeper with my sister?", names: built) == nil)
        precondition(GitHubShareIntent.match("Share to the store", names: built) == nil)
        // the words the app itself suggests ("when you like it, share it to the store"), and "publish"
        for words in ["share it to the store", "Share it to the Store!", "please share this app to the app store",
                      "publish it", "Can you publish it?", "share it publicly", "share it on GitHub, please"] {
            precondition(GitHubShareIntent.match(words, names: ["Scorekeeper", "Plant Diary"]) == 1, words)
        }
        precondition(GitHubShareIntent.match("publish Scorekeeper", names: built) == 2)
        precondition(GitHubShareIntent.match("Share Plant Diary", names: built) == 1)
        precondition(GitHubShareIntent.match("share it to the store", names: []) == nil, "nothing built here")
        for words in ["share it", "share it with my sister", "what does share it to the store do", "don't share it to the store",
                      "publish a blog post", "share"] {
            precondition(GitHubShareIntent.match(words, names: built) == nil, words)
        }

        // a Mac without Apple's developer tools: /usr/bin/python3 would only put up the system's install offer, so it
        // is not started, and the card says what is needed
        let stub = root.appendingPathComponent("ran")
        let bare = GitHubShares(sharer: GitHubShareScript(directory: { mac }, gh: gh.path, python: { "/usr/bin/python3" },
                                                          environment: environment, developerTools: { false }), account: c)
        bare.ask(request)
        let made = calls().filter { $0.hasPrefix("repo ") }.count
        precondition(bare.confirm())
        wait { bare.states[request.id] != .sharing }
        precondition(bare.states[request.id]?.words
            == "Couldn’t share. Sharing needs Apple’s developer tools. In Terminal, run xcode-select --install, then share again.")
        precondition(calls().filter { $0.hasPrefix("repo ") }.count == made && !fm.fileExists(atPath: stub.path))
        // the app's own Python is used when it has one, whatever the Mac has
        let own = root.appendingPathComponent("own python3")
        precondition(fm.createFile(atPath: own.path, contents: Data("""
        #!/bin/sh
        touch "\(stub.path)"
        echo '{"ok": true, "url": "https://github.com/owner/own"}'

        """.utf8), attributes: [.posixPermissions: 0o755]))
        let carried = GitHubShares(sharer: GitHubShareScript(directory: { mac }, gh: gh.path, python: { own.path },
                                                             environment: environment, developerTools: { false }), account: c)
        carried.ask(request)
        precondition(carried.confirm())
        wait { carried.states[request.id] != .sharing }
        precondition(carried.states[request.id]?.words == "Shared. github.com/owner/own" && fm.fileExists(atPath: stub.path))

        // the whole way, as the app does it: the real share.py through its entry, with the fake gh and the Mac's git
        let app = workspace.appendingPathComponent("python/game")
        try fm.createDirectory(at: app, withIntermediateDirectories: true)
        try Data("print('hi')\n".utf8).write(to: app.appendingPathComponent("main.py"))
        try Data("Game\n".utf8).write(to: app.appendingPathComponent("app.txt"))
        let real = GitHubShares(sharer: GitHubShareScript(directory: { mac }, gh: gh.path, environment: environment), account: c)
        real.ask(request)
        precondition(real.confirm())
        wait(30) { real.states[request.id] != .sharing }
        precondition(real.states[request.id]?.words == "Shared. github.com/owner/game-aabbcc001122",
                     "share.py with the fake gh: \(String(describing: real.states[request.id]))")
        let created = calls().first { $0.hasPrefix("repo create") } ?? ""
        precondition(created.hasPrefix("repo create owner/game-aabbcc001122 --public "), created)
        precondition(calls().contains("repo edit owner/game-aabbcc001122 --add-topic violetos"))
        // and signed out, it says to connect (the app asks to connect first; this is the script's own refusal)
        set("signed-in", false)
        c.refresh(); wait { c.name == nil }
        precondition(c.status == .notConnected)
        let before = calls().count
        real.ask(request)
        precondition(!real.confirm() && calls().filter { $0.hasPrefix("repo create") }.count == 1, "not connected: no repository")
        precondition(calls().dropFirst(before).allSatisfy { $0.hasPrefix("api ") })

        print("GitHubConnectHost: ok")
    }

    static func wait(_ seconds: TimeInterval = 10, until done: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while !done(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }
}
