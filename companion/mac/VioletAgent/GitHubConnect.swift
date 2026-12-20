// GitHub, for sharing apps: which account this Mac is connected as, connecting and disconnecting it from the app
// (no Terminal), and sharing an app publicly, which happens only after the owner pressed "Share publicly".
//
// Everything goes through the gh the app carries (Contents/Helpers/gh-*). No GH_CONFIG_DIR is set, here or for the
// voice server, so the sign-in is the Mac's own gh sign-in: an owner who ran `gh auth login` in Terminal is already
// connected, and Disconnect signs that gh out as well (the confirmation says so).
//
// Foundation only, so a host test drives it with a fake gh (Tests/GitHubConnectHost.swift). The views are in
// GitHubConnectView.swift.
import Combine
import Foundation

/// Every word the owner reads about GitHub.
enum GitHubWords {
    static let title = "GitHub"
    static let purpose = "Lets you share apps you make."
    static let checking = "Checking…"
    static let notConnected = "Not connected"
    static let waiting = "Waiting for GitHub"
    static let disconnecting = "Disconnecting…"
    static let unreachable = "Can’t reach GitHub"
    static let unavailable = "Unavailable"
    static func connected(_ name: String) -> String { "Connected as \(name)" }

    static let connect = "Connect"
    static let disconnect = "Disconnect"
    static let tryAgain = "Try again"
    static let cancel = "Cancel"

    // connecting
    static let connectTitle = "Connect GitHub"
    static let gettingCode = "Getting a code…"
    static let enterCode = "Enter this code on GitHub."
    static let copyAndOpen = "Copy code and open GitHub"
    static let finishInBrowser = "Finish in your browser, then come back here."
    static let signInFailed = "GitHub sign-in didn’t finish. Try again."
    static let noBrowser = "Couldn’t open your browser. Go to github.com/login/device."
    static let missing = "This copy of Violet Agent can’t connect to GitHub."
    static let unreachableLine = "Check your internet connection, then try again."

    // disconnecting
    static let disconnectQuestion = "Disconnect GitHub?"
    static let disconnectDetail = "This also signs out gh and git for GitHub on this Mac. Apps you shared stay on GitHub."
    static let disconnectFailed = "Couldn’t disconnect. Try again."

    // sharing
    static let shareMenu = "Share to the Store"
    static let connectToShare = "Connect GitHub to share apps"
    static func shareQuestion(_ app: String) -> String { "Share \(app) publicly?" }
    static func shareDetail(_ name: String) -> String {
        "This puts the app’s code on GitHub under \(name). Anyone can see and download the code. You can delete it on GitHub later."
    }
    static let sharePublicly = "Share publicly"
    static let sharing = "Sharing…"
    static let shared = "Shared."
    static let notListed = "A compatible downloadable release is needed before this app appears in the Store."
    static let needsDeveloperTools = "Sharing needs Apple’s developer tools. In Terminal, run xcode-select --install, then share again."
    static func shareFailed(_ reason: String) -> String { "Couldn’t share. \(reason)" }
    static let notAnApp = "This app can’t be shared from here."
    static let sharingOff = "Sharing is turned off for this phone."
}

/// One run of gh, which can be stopped.
protocol GitHubRun: AnyObject {
    func cancel()
}

/// The gh the app carries. `output` gets what it prints (both streams) as it comes, then `exit` its status, once;
/// both on the main queue. Nil when it could not be started.
protocol GitHubCLI {
    func run(_ arguments: [String], output: @escaping (String) -> Void, exit: @escaping (Int32) -> Void) -> GitHubRun?
}

/// gh as a child of the app: nothing to type into, no colour, and what it prints read as it comes.
struct GitHubCLIProcess: GitHubCLI {
    let path: String
    var support: () -> URL? = { nil }
    var environment = ProcessInfo.processInfo.environment

    private final class Run: GitHubRun {
        let process: Process
        init(_ process: Process) { self.process = process }
        func cancel() { if process.isRunning { process.terminate() } }
    }

    func run(_ arguments: [String], output: @escaping (String) -> Void, exit: @escaping (Int32) -> Void) -> GitHubRun? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        var environment = environment
        environment["NO_COLOR"] = "1"
        environment["GH_PROMPT_DISABLED"] = "1"
        environment["GH_NO_UPDATE_NOTIFIER"] = "1"
        process.environment = environment
        let pipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = pipe
        do { try process.run() } catch { return nil }
        let reading = pipe.fileHandleForReading
        DispatchQueue.global(qos: .userInitiated).async {
            while true {
                let data = reading.availableData
                if data.isEmpty { break }
                let text = String(decoding: data, as: UTF8.self)
                DispatchQueue.main.async { output(text) }
            }
            process.waitUntilExit()
            let status = process.terminationStatus
            DispatchQueue.main.async { exit(status) }
        }
        return Run(process)
    }
}

/// What the GitHub card on Settings > Models says.
struct GitHubCard: Equatable {
    var state: String
    /// the green dot: sharing can be done now
    var ready = false
    var line: String
    /// the one key, or none while something is under way
    var button: String?
}

/// The GitHub account this Mac is connected as. Used on the main queue.
final class GitHubAccount: ObservableObject {
    enum Status: Equatable {
        case checking
        case connected(String)
        case notConnected
        /// gh could not ask GitHub (offline, or GitHub is down): the sign-in may well be there
        case unreachable
        /// the app has no gh
        case missing
    }

    /// Connecting: gh is running its sign-in.
    enum SignIn: Equatable {
        case starting
        /// the one-time code to enter on GitHub
        case code(String)
    }

    static let host = "github.com"
    static let device = URL(string: "https://github.com/login/device")!
    /// gh's web sign-in, as a child with nothing to type into: it prints a one-time code and the page to enter it
    /// on, then waits until GitHub says the owner agreed. It asks for gh's own scopes (repo, read:org, gist), which
    /// cannot be narrowed; nothing is added to them, since making a public repository needs only `repo`.
    static let signInArguments = ["auth", "login", "--hostname", host, "--git-protocol", "https", "--web"]
    static let accountArguments = ["api", "--hostname", host, "user", "--jq", ".login"]
    static func signOutArguments(_ name: String) -> [String] { ["auth", "logout", "--hostname", host, "--user", name] }

    @Published private(set) var status: Status
    @Published private(set) var signIn: SignIn?
    @Published private(set) var disconnecting = false
    /// why the last thing asked for did not happen
    @Published private(set) var problem: String?

    private let cli: GitHubCLI?
    private let openBrowser: (URL) -> Bool
    private let copy: (String) -> Void
    private var signInRun: GitHubRun?
    /// tells a run that was cancelled or overtaken from the one in hand
    private var serial = 0
    private var checking = false
    /// asked again while gh was still answering: that answer may be from before a sign-in, so it is asked afresh
    private var checkAgain = false

    init(cli: GitHubCLI?, openBrowser: @escaping (URL) -> Bool, copy: @escaping (String) -> Void) {
        self.cli = cli
        self.openBrowser = openBrowser
        self.copy = copy
        status = cli == nil ? .missing : .checking
    }

    var name: String? {
        if case .connected(let name) = status { return name }
        return nil
    }

    var card: GitHubCard {
        if disconnecting { return GitHubCard(state: GitHubWords.disconnecting, line: GitHubWords.purpose) }
        if signIn != nil { return GitHubCard(state: GitHubWords.waiting, line: GitHubWords.purpose) }
        switch status {
        case .checking:
            return GitHubCard(state: GitHubWords.checking, line: GitHubWords.purpose)
        case .connected(let name):
            return GitHubCard(state: GitHubWords.connected(name), ready: true, line: problem ?? GitHubWords.purpose,
                              button: GitHubWords.disconnect)
        case .notConnected:
            return GitHubCard(state: GitHubWords.notConnected, line: problem ?? GitHubWords.purpose,
                              button: problem == nil ? GitHubWords.connect : GitHubWords.tryAgain)
        case .unreachable:
            return GitHubCard(state: GitHubWords.unreachable, line: GitHubWords.unreachableLine, button: GitHubWords.tryAgain)
        case .missing:
            return GitHubCard(state: GitHubWords.unavailable, line: GitHubWords.missing)
        }
    }

    /// The card's key.
    func press() {
        switch status {
        case .connected: break   // Disconnect asks first: the view calls disconnect() after the confirmation
        case .notConnected: connect()
        case .unreachable: refresh()
        case .checking, .missing: break
        }
    }

    /// Asks gh which account it is signed in as.
    func refresh() {
        guard let cli, signIn == nil, !disconnecting else { return }
        if checking { checkAgain = true; return }
        checking = true
        checkAgain = false
        var said = ""
        let started = cli.run(Self.accountArguments, output: { said += $0 }) { [weak self] code in
            guard let self else { return }
            self.checking = false
            guard self.signIn == nil, !self.disconnecting else { return }
            if self.checkAgain { return self.refresh() }
            let was = self.name
            self.status = Self.account(exit: code, said: said)
            // (connected since: whatever went wrong with connecting no longer matters)
            if was == nil, self.name != nil { self.problem = nil }
        }
        if started == nil { checking = false; status = .missing }
    }

    /// What gh's answer about the account means. gh leaves with 4 when it has no sign-in.
    static func account(exit code: Int32, said: String) -> Status {
        let text = said.trimmingCharacters(in: .whitespacesAndNewlines)
        if code == 0, text.range(of: "^[A-Za-z0-9][A-Za-z0-9-]{0,38}$", options: .regularExpression) != nil {
            return .connected(text)
        }
        let low = text.lowercased()
        if code == 4 || ["http 401", "bad credentials", "gh auth login", "not logged in"].contains(where: low.contains) {
            return .notConnected
        }
        return .unreachable
    }

    /// The one-time code in what gh printed ("First copy your one-time code: 1A2B-3C4D").
    static func code(in said: String) -> String? {
        guard let found = said.range(of: "(?<![A-Z0-9-])[A-Z0-9]{4}-[A-Z0-9]{4}(?![A-Z0-9-])", options: .regularExpression) else { return nil }
        return String(said[found])
    }

    /// Starts gh's sign-in. The code shows when gh prints it; the account is read again when gh leaves.
    func connect() {
        guard let cli, signIn == nil, !disconnecting else { return }
        problem = nil
        serial += 1
        let mine = serial
        var said = ""
        signIn = .starting
        signInRun = cli.run(Self.signInArguments, output: { [weak self] text in
            guard let self, self.serial == mine, self.signIn != nil else { return }
            said += text
            if let code = Self.code(in: said) { self.signIn = .code(code) }
        }) { [weak self] code in
            guard let self, self.serial == mine else { return }
            self.signInRun = nil
            self.signIn = nil
            if code == 0 {
                self.status = .checking
                self.refresh()
            } else {
                self.problem = GitHubWords.signInFailed
            }
        }
        if signInRun == nil {
            signIn = nil
            problem = GitHubWords.signInFailed
        }
    }

    /// "Copy code and open GitHub": the code goes to the clipboard and the page to enter it on opens.
    func copyCodeAndOpen() {
        guard case .code(let code) = signIn else { return }
        copy(code)
        problem = openBrowser(Self.device) ? nil : GitHubWords.noBrowser
    }

    /// Cancel: gh is stopped, and nothing it says afterwards counts.
    func cancelSignIn() {
        guard signIn != nil else { return }
        serial += 1
        signInRun?.cancel()
        signInRun = nil
        signIn = nil
        problem = nil
    }

    /// Signs gh out of github.com on this Mac. Only after the owner agreed to the confirmation. gh (2.106.0) revokes
    /// its token, so copies of it stop working too, and takes github.com's saved sign-in out of git's credential
    /// helpers: the confirmation says gh and git. Offline it cannot revoke, keeps the sign-in and leaves with an error.
    func disconnect() {
        guard let cli, case .connected(let name) = status, !disconnecting else { return }
        problem = nil
        disconnecting = true
        let started = cli.run(Self.signOutArguments(name), output: { _ in }) { [weak self] code in
            guard let self else { return }
            self.disconnecting = false
            if code == 0 {
                self.status = .notConnected
            } else {
                self.problem = GitHubWords.disconnectFailed
                self.refresh()
            }
        }
        if started == nil { disconnecting = false; problem = GitHubWords.disconnectFailed }
    }
}

// MARK: - Sharing

/// An app the owner asked to share, as the question is put to them.
struct GitHubShareRequest: Identifiable, Equatable, Codable {
    var releaseRepository: URL? = nil
    /// the build's card: `GitHubShares.key`
    let id: String
    /// the app's name as the owner reads it
    let title: String
    /// its folder in the workspace (python/NAME or apps/NAME)
    var appName: String?
    var workspace: URL?
    /// the phone's part of the repository's name ("" for the first phone), as the voice side has it
    var namespace = ""
    /// why it cannot be shared at all, when it cannot
    var blocked: String?
}

struct GitHubShareResult: Equatable {
    var ok: Bool
    var url: URL?
    var reason: String?
    /// false when the app is public but the store's topic could not be put on it
    var listed = true

    /// share.py's one line of JSON.
    static func read(_ data: Data) -> GitHubShareResult {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return GitHubShareResult(ok: false, reason: "The share didn’t finish.")
        }
        if object["ok"] as? Bool == true, let text = object["url"] as? String, let url = URL(string: text),
           url.scheme == "https", url.host == GitHubAccount.host {
            return GitHubShareResult(ok: true, url: url, listed: object["listed"] as? Bool ?? true)
        }
        return GitHubShareResult(ok: false, reason: (object["reason"] as? String) ?? "The share didn’t finish.")
    }
}

/// Makes the public repository. `done` is called once, on the main queue.
protocol GitHubSharing {
    func publish(workspace: URL, name: String, namespace: String, repository: URL, done: @escaping (GitHubShareResult) -> Void)
    func share(workspace: URL, name: String, namespace: String, done: @escaping (GitHubShareResult) -> Void)
}

extension GitHubSharing {
    func publish(workspace: URL, name: String, namespace: String, repository: URL, done: @escaping (GitHubShareResult) -> Void) {
        done(GitHubShareResult(ok: false, reason: "Release publishing is unavailable."))
    }
}

/// share.py, run as the voice side runs it (scripts.share's share_app), with the gh the app carries.
struct GitHubShareScript: GitHubSharing {
    /// companion/mac, which holds scripts/ (asked for when an app is shared, not when this is made)
    let directory: () -> URL
    let gh: String?
    /// the Python that runs it, asked for when an app is shared: the app's own when it has one
    var python: () -> String = { "/usr/bin/python3" }
    var support: () -> URL? = { nil }
    var environment = ProcessInfo.processInfo.environment
    /// whether Apple's developer tools are installed. Without them /usr/bin/python3 is a stub that only puts up the
    /// system's offer to install them, so it is not started (share.py checks the same for git)
    var developerTools: () -> Bool = GitHubShareScript.developerToolsInstalled

    static func developerToolsInstalled() -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        process.arguments = ["-p"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    func share(workspace: URL, name: String, namespace: String, done: @escaping (GitHubShareResult) -> Void) {
        perform(workspace: workspace, name: name, namespace: namespace, repository: nil, done: done)
    }
    func publish(workspace: URL, name: String, namespace: String, repository: URL, done: @escaping (GitHubShareResult) -> Void) {
        perform(workspace: workspace, name: name, namespace: namespace, repository: repository, done: done)
    }
    private func perform(workspace: URL, name: String, namespace: String, repository: URL?, done: @escaping (GitHubShareResult) -> Void) {
        let python = python()
        if python.hasPrefix("/usr/bin/"), !developerTools() {
            return DispatchQueue.main.async { done(GitHubShareResult(ok: false, reason: GitHubWords.needsDeveloperTools)) }
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: python)
        // --owner-confirmed: the entry refuses without it, and only GitHubShares.confirm() gets here
        process.arguments = ["-E", "-s", "-B", "-m", "scripts.share", "--workspace", workspace.path, "--name", name,
                             "--namespace", namespace, "--owner-confirmed"]
        if let repository {
            process.arguments = ["-E", "-s", "-B", "-m", "scripts.publish_release", "--workspace", workspace.path,
                                 "--name", name, "--namespace", namespace, "--repository", repository.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")), "--owner-confirmed"]
        }
        process.currentDirectoryURL = directory()
        var environment = environment
        environment["VIOLET_GH_BIN"] = gh
        if let support = support() { environment["VIOLET_AGENT_SUPPORT_DIR"] = support.path }
        process.environment = environment
        let pipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch {
            return DispatchQueue.main.async { done(GitHubShareResult(ok: false, reason: "The share couldn’t start.")) }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let result = GitHubShareResult.read(data)
            DispatchQueue.main.async { done(result) }
        }
    }
}

/// The apps being shared and how each went, for the cards. Nothing is shared except by `confirm()`, which is what
/// the "Share publicly" key calls. Used on the main queue.
final class GitHubShares: ObservableObject {
    enum State: Equatable {
        case sharing
        case shared(URL)
        /// public on GitHub, without the topic the store finds it by
        case sharedUnlisted(URL)
        case failed(String)

        /// What the card says under the app.
        var words: String {
            switch self {
            case .sharing: return GitHubWords.sharing
            case .shared(let url): return GitHubWords.shared + " " + (url.host ?? "") + url.path
            case .sharedUnlisted(let url): return GitHubWords.shared + " " + (url.host ?? "") + url.path + " " + GitHubWords.notListed
            case .failed(let reason): return GitHubWords.shareFailed(reason)
            }
        }
    }

    struct Publication: Codable, Equatable {
        let owner: String
        let workspace: String
        let app: String
        let namespace: String
        let repository: URL
        var release: URL?
    }
    @Published private(set) var publications: [Publication] = []
    private var receiptURL: URL?

    private func identity(_ request: GitHubShareRequest, owner: String) -> String? {
        guard let app = request.appName, let workspace = request.workspace else { return nil }
        return owner.lowercased() + "|" + workspace.standardizedFileURL.path + "|" + app + "|" + request.namespace
    }
    func publication(_ request: GitHubShareRequest) -> Publication? {
        guard let owner = account.name, let key = identity(request, owner: owner) else { return nil }
        return publications.first { record in
            let path = "/" + record.owner + "/" + record.app + (record.namespace.isEmpty ? "" : "-" + record.namespace)
            guard record.repository.scheme == "https", record.repository.host == GitHubAccount.host,
                  record.repository.user == nil, record.repository.password == nil, record.repository.query == nil,
                  record.repository.fragment == nil, record.repository.path.lowercased() == path.lowercased() else { return false }
            if let release = record.release {
                guard release.scheme == "https", release.host == GitHubAccount.host,
                      release.user == nil, release.password == nil, release.query == nil, release.fragment == nil,
                      release.path.lowercased().hasPrefix(path.lowercased() + "/releases/tag/") else { return false }
            }
            return identity(GitHubShareRequest(id: request.id, title: request.title, appName: record.app,
                                      workspace: URL(fileURLWithPath: record.workspace), namespace: record.namespace),
                     owner: record.owner) == key
        }
    }
    @discardableResult
    func rememberPublication(_ request: GitHubShareRequest, repository: URL, release: URL? = nil, owner: String? = nil) -> Bool {
        guard let owner = owner ?? account.name, let app = request.appName, let workspace = request.workspace,
              let key = identity(request, owner: owner) else { return false }
        let repoPath = "/" + owner + "/" + app + (request.namespace.isEmpty ? "" : "-" + request.namespace)
        guard repository.scheme == "https", repository.host == GitHubAccount.host,
              repository.user == nil, repository.password == nil, repository.query == nil, repository.fragment == nil,
              repository.path.lowercased() == repoPath.lowercased() else { return false }
        if let release {
            guard release.scheme == "https", release.host == GitHubAccount.host, release.user == nil,
                  release.password == nil, release.query == nil, release.fragment == nil,
                  release.path.lowercased().hasPrefix(repoPath.lowercased() + "/releases/tag/"),
                  release.path.count > repoPath.count + "/releases/tag/".count else { return false }
        }
        let old = publication(request)
        publications.removeAll { record in
            identity(GitHubShareRequest(id: request.id, title: request.title, appName: record.app,
                                      workspace: URL(fileURLWithPath: record.workspace), namespace: record.namespace),
                     owner: record.owner) == key
        }
        publications.append(Publication(owner: owner, workspace: workspace.standardizedFileURL.path,
                                        app: app, namespace: request.namespace, repository: repository,
                                        release: release ?? old?.release))
        if let receiptURL, let data = try? JSONEncoder().encode(publications) {
            try? FileManager.default.createDirectory(at: receiptURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: receiptURL, options: .atomic)
        }
        return true
    }

    static func releasePrompt(_ request: GitHubShareRequest, repository: URL) -> String {
        let root = request.workspace?.path ?? "the Violet workspace"
        let app = request.appName ?? request.title
        return """
        Prepare an installable VioletOS release for \(request.title).
        Sources are in \(root), app directory apps/\(app) (Rust) or python/\(app) (Python).
        Public repository: \(repository.absoluteString).
        Inspect the project and Violet's bundled build instructions. Preserve the current app and unrelated files.
        Use Violet’s supported build command, which detects Rust or Python automatically. For Rust, build a native Linux AArch64 VioletOS program. For Python, build a phone-ready script using Violet’s built-in Python runtime.
        Keep Python apps in Python. Preserve the build output’s interpreter header and capability manifest. If a dependency cannot run on Violet, report the specific dependency and help resolve it.
        Test the exact artifact in Violet Agent Preview through install, launch and real interaction. For Rust, inspect its ELF format and AArch64 architecture. For Python, verify the interpreter header and successful execution on Violet.
        Publish a non-draft GitHub release in the repository above with the tested program named \(app)-violet-aarch64.elf for Rust or \(app)-violet.py for Python, executable permissions, checksums, and clear release notes. Keep the violetos topic.
        Verify the public download and confirm Violet's Apps/Games release filter accepts it. Report the repository, release link and test result. Ask before changes with material ramifications. Do not claim success until the downloadable release is available.
        """
    }

    /// the question on screen now ("Share X publicly?")
    @Published var asking: GitHubShareRequest?
    @Published var presented: GitHubShareRequest?
    @Published private(set) var states: [String: State] = [:]

    private(set) var releaseHandoffs: [String: GitHubShareRequest] = [:]
    func rememberHandoff(_ request: GitHubShareRequest, repository: URL) -> String {
        let prompt = Self.releasePrompt(request, repository: repository)
        var bound = request
        bound.releaseRepository = repository
        releaseHandoffs[prompt] = bound
        return prompt
    }
    func askRelease(_ request: GitHubShareRequest, repository: URL) {
        var bound = request
        bound.releaseRepository = repository
        ask(bound)
    }
    func takesRelease(_ text: String) -> Bool {
        guard let request = releaseHandoffs[text.trimmingCharacters(in: .whitespacesAndNewlines)] else { return false }
        ask(request)
        return true
    }
    private let sharer: GitHubSharing
    private let account: GitHubAccount

    init(sharer: GitHubSharing, account: GitHubAccount, receiptURL: URL? = nil) {
        self.sharer = sharer
        self.account = account
        self.receiptURL = receiptURL
        if let receiptURL, let data = try? Data(contentsOf: receiptURL),
           data.count <= 1024 * 1024, let saved = try? JSONDecoder().decode([Publication].self, from: data) {
            publications = saved
        }
    }

    /// One app on one device (the same app made for two phones is two repositories).
    static func key(device: String?, app: String) -> String { (device ?? "") + "/" + app }

    /// Puts the question. Sharing is not started.
    func ask(_ request: GitHubShareRequest) {
        presented = request
        guard states[request.id] != .sharing else { return }
        states.removeValue(forKey: request.id)
        asking = request
        account.refresh()
    }

    func cancel() { asking = nil; presented = nil }

    /// "Share publicly" was pressed for the question on screen. False when there is nothing that may be shared:
    /// no question, an app that cannot be shared, or no GitHub account connected.
    @discardableResult
    func confirm() -> Bool {
        guard let request = asking, request.blocked == nil, let name = request.appName, let workspace = request.workspace,
              let owner = account.name, states[request.id] != .sharing else { return false }
        asking = nil
        states[request.id] = .sharing
        let finished: (GitHubShareResult) -> Void = { [weak self] result in
            guard let self else { return }
            if result.ok, let url = result.url {
                let repository = request.releaseRepository ?? url
                _ = self.rememberPublication(request, repository: repository,
                                             release: request.releaseRepository == nil ? nil : url, owner: owner)
                self.states[request.id] = result.listed ? .shared(url) : .sharedUnlisted(url)
            } else {
                self.states[request.id] = .failed(result.reason ?? "Try again.")
            }
        }
        if let repository = request.releaseRepository {
            sharer.publish(workspace: workspace, name: name, namespace: request.namespace, repository: repository, done: finished)
        } else {
            sharer.share(workspace: workspace, name: name, namespace: request.namespace, done: finished)
        }
        return true
    }
}

/// "Share Scorekeeper to the store", typed: which app is meant. Also "share it to the store" and "publish
/// Scorekeeper", so the words the app itself suggests put the question; anything else goes to the chat, where
/// share_app shares nothing from the Mac and says where the key is.
enum GitHubShareIntent {
    private static let it: Set<String> = ["it", "this", "that", "the app", "this app", "that app", "my app"]

    /// What the sentence asks to share, lowercased, and whether it says where to (the store, GitHub, publicly) or
    /// says "publish". Nil when it is not that sentence.
    static func asked(in text: String) -> (what: String, plainly: Bool)? {
        let pattern = "^\\s*(?:please\\s+)?(?:(?:can|could)\\s+you\\s+)?(share|publish)\\s+(.+?)"
            + "(\\s+(?:(?:to|on|in)\\s+the\\s+(?:app\\s+)?store|publicly|(?:to|on)\\s+github))?"
            + "(?:,?\\s+please)?\\s*[.!?]?\\s*$"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let verb = Range(match.range(at: 1), in: text), let what = Range(match.range(at: 2), in: text) else { return nil }
        return (text[what].lowercased(), text[verb].lowercased() == "publish" || match.range(at: 3).location != NSNotFound)
    }

    /// The latest of `names` the sentence means (they are in the chat's order), or nil: the words then go to the chat.
    /// "It" is the latest app, and only when the sentence plainly means the store.
    static func match(_ text: String, names: [String]) -> Int? {
        guard let asked = asked(in: text) else { return nil }
        if it.contains(asked.what) { return asked.plainly ? names.indices.last : nil }
        return names.lastIndex { $0.lowercased() == asked.what }
    }
}
