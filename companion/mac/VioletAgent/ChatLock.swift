// What the typed chat's Codex may read on this Mac: its own folder and the files the owner adds to a message.
// Foundation only, so Tests/ChatLockHost.swift checks it directly and Tests/ChatLockProbeHost.swift runs real
// commands under exactly the settings made here.
import Foundation

/// The folders of one typed chat. The chat works in `work` (the VioletOS source the app keeps for it, or a
/// developer's checkout) and reads what the app puts in `attachments` and `screenshots`; it writes its temporary
/// files in `scratch`. Nothing else of the chat's folder is its to read: not the saved words, not the builds.
struct ChatFolders: Equatable {
    /// where the chat runs its commands: it reads and writes here
    let work: URL
    /// the files the owner added to a message, copied here by the app: the chat reads them
    let attachments: URL
    /// the pictures of Preview the chat asked for, saved here by the app: the chat reads them
    let screenshots: URL
    /// the chat's temporary files
    let scratch: URL

    /// `chat`: the chat's own folder in the app's. `work`: the source it works on (nil: it works in `scratch`).
    init(chat: URL, work: URL?) {
        let chat = chat.standardizedFileURL
        attachments = chat.appendingPathComponent("attachments", isDirectory: true)
        screenshots = chat.appendingPathComponent("screenshots", isDirectory: true)
        scratch = chat.appendingPathComponent("scratch", isDirectory: true)
        self.work = work?.standardizedFileURL ?? scratch
    }

    var temporary: URL { scratch.appendingPathComponent(".tmp", isDirectory: true) }

    /// Makes the folders the app owns. One that is not a plain folder (a link put in its place) is removed first.
    func prepare() throws {
        for folder in [attachments, screenshots, scratch, temporary] { try Self.makePlain(folder) }
    }

    /// What the app kept for the chat that ended: the added files, the screenshots, the temporary files.
    func clear() {
        for folder in [attachments, screenshots, scratch] { try? FileManager.default.removeItem(at: folder) }
    }

    static func makePlain(_ folder: URL) throws {
        let fm = FileManager.default
        if let type = try? fm.attributesOfItem(atPath: folder.path)[.type] as? FileAttributeType, type != .typeDirectory {
            try fm.removeItem(at: folder)
        }
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
}

/// The permission profile a typed chat's Codex runs under, and the check that it is in force.
struct ChatLock: Equatable {
    /// What the owner is told when the lock is not in force: the chat does not answer.
    static let failure = "Violet couldn’t limit this chat to its own folder, so it won’t answer here. Quit Violet Agent and open it again."
    /// The rule, as the owner reads it.
    static let rule = "Violet can only read its own folder and the files you add to a message."
    /// Beside the files added to a message.
    static let hint = "Violet can read only the files you add here."
    /// What the chat is told, so that it asks for a file instead of failing to read it.
    static let instruction = "You can read only your own folder. If you need another file, ask the owner to add it with the + button."

    /// A setting of Codex's with the value it must read back with.
    enum Setting: Equatable {
        case flag(Bool)
        case word(String)
        case number(Int)
        case table([String: String])

        var written: String {
            switch self {
            case .flag(let on): return on ? "true" : "false"
            case .word(let word): return ChatLock.quoted(word)
            case .number(let n): return String(n)
            case .table(let values):
                return "{ " + values.keys.sorted().map { "\($0) = \(ChatLock.quoted(values[$0]!))" }.joined(separator: ", ") + " }"
            }
        }

        func holds(_ value: Any?) -> Bool {
            switch self {
            case .flag(let on): return value as? Bool == on
            case .word(let word): return value as? String == word
            case .number(let n): return (value as? NSNumber).map { CFGetTypeID($0) != CFBooleanGetTypeID() && $0.intValue == n } ?? false
            case .table(let values): return value as? [String: String] == values
            }
        }
    }

    /// What the chat is told of the commands it has, so that it does not reach for ones that are not there.
    static let commands = "Your commands run without the network and with the system's own tools only: grep, sed, awk, perl, python3 and git are there; rg, node, cargo, Homebrew and xcrun are not. Search with grep, script with python3, keep temporary files under $TMPDIR, and build only with the emulator tools."

    let id: String
    /// what a rule names, and what it grants: "read", "write" or "deny"
    let rules: [String: String]
    /// the thread's workspace roots (`:project_roots` in the rules)
    let roots: [String]
    /// set for every command the thread runs
    let environment: [String: String]
    /// put before the rest of PATH
    let path: [String]
    /// features of Codex's that are turned off
    var without: [String] = []
    /// other settings of Codex's, by name (`features.x` for one of the features), each read back when a thread starts
    var settings: [String: Setting] = [:]

    /// Tools Codex itself runs, outside the profile, on what the model names: a helper agent is handed any
    /// picture on this Mac by its path, and apps, plugins, a browser or the screen reach further still. Hooks,
    /// memories, skills and goals are read from the owner's own Codex folders. A locked thread has none of them.
    static let reaching = ["multi_agent", "apps", "plugins", "browser_use", "browser_use_external", "in_app_browser",
                           "in_app_local_automation", "computer_use", "image_generation", "code_mode", "code_mode_host",
                           "hooks", "memories", "skill_search", "goals"]

    /// Settings every locked thread has: no search of the web (a way out for what it read, and a way in for
    /// words that steer it), and no skills. Codex lists the skills it finds in the owner's home and in its own
    /// folder to the model by name and description whatever the features say, unless that list is left out.
    /// No AGENTS.md of its folder is read either: one a chat wrote there would steer every chat after it, and
    /// under a profile that cannot read the folder (the writer's) Codex refuses to start the thread at all
    /// ("failed to load AGENTS.md instructions"), as it did for every "Build it" in the chat.
    static let closedSettings: [String: Setting] = ["web_search": .word("disabled"), "features.skip_host_skill_discovery": .flag(true),
                                                    "skills.include_instructions": .flag(false), "project_doc_max_bytes": .number(0)]

    /// Parts of the system a few everyday commands load (perl and shasum, ruby), which the least Codex allows
    /// leaves out. Nothing of the owner's is in them.
    static let systemLibraries = ["/System/Library/Perl", "/System/Library/Frameworks/Ruby.framework", "/Library/Ruby"]

    /// The typed chat: its own folders, the system files a command needs to start, no network. `closed` are
    /// the app's own folder and the one that holds the sign-in: they stay closed even when a developer keeps
    /// them inside the source the chat works on, and only the chat's three folders in them are opened again.
    /// `temp` is this user's temporary folder, which stays closed to it too.
    static func chat(_ folders: ChatFolders, closed: [URL] = [], temp: String = perUserTemp(), developer: [String] = developerPaths()) -> ChatLock {
        let work = real(folders.work)
        let own = [real(folders.attachments), real(folders.screenshots), real(folders.scratch)]
        var rules = [":minimal": "read", ":slash_tmp": "deny", "/private/var/tmp": "deny"]
        if !temp.isEmpty { rules[temp] = "deny" }
        for library in systemLibraries where FileManager.default.fileExists(atPath: library) { rules[real(library)] = "read" }
        // (the history of a source that is a git worktree lies in the checkout it was made from)
        if let history = history(of: work, own: own) { rules[history] = "read" }
        for folder in closed { rules[real(folder)] = "deny" }
        // (a rule for a folder is stronger than one for a folder around it: these are set last)
        rules[":project_roots"] = "write"
        rules[own[0]] = "read"
        rules[own[1]] = "read"
        rules[own[2]] = "write"
        let temporary = real(folders.temporary)
        var settings = closedSettings
        // a login shell would put /usr/bin first again, and has no settings of the owner's to read here anyway
        settings["allow_login_shell"] = .flag(false)
        // git reads no settings of the owner's, and temporary files stay in the chat's folder: zsh, which runs the
        // chat's commands, keeps those of `<<` and `=(...)` by TMPPREFIX
        let environment = ["TMPDIR": temporary, "TMPPREFIX": temporary + "/zsh", "GIT_CONFIG_GLOBAL": "/dev/null"]
        // its commands are handed only what a command needs (PATH, HOME, the user, the temporary folder) and these,
        // not the app's whole environment, which a developer's shell can have filled with tokens
        settings["shell_environment_policy.inherit"] = .word("core")
        settings["shell_environment_policy.set"] = .table(environment)
        return ChatLock(id: "violet_chat", rules: rules, roots: [work],
                        environment: environment,
                        // /usr/bin/git and python3 only forward to the developer tools, and need the temporary
                        // folder to do it: the tools themselves come first
                        path: developer,
                        without: reaching,
                        settings: settings)
    }

    /// The app writer answers with one file as text and reads nothing.
    static let writer = ChatLock(id: "violet_writer", rules: [":root": "deny"], roots: [], environment: [:], path: [],
                                 without: reaching + ["shell_tool", "view_image"], settings: closedSettings)

    /// A build the app runs when the chat asks for one. The chat wrote what is built, and can have written the
    /// build's own scripts too, so the build runs under the chat's rules: it works in `source`, writes there and
    /// in `outputs`, and reads the `toolchain` besides. Nothing of the owner's, no network.
    static func build(source: URL, outputs: [URL], toolchain: [String], temporary: URL, closed: [URL], temp: String = perUserTemp()) -> ChatLock {
        var rules = [":minimal": "read", ":slash_tmp": "deny", "/private/var/tmp": "deny"]
        if !temp.isEmpty { rules[temp] = "deny" }
        for library in systemLibraries where FileManager.default.fileExists(atPath: library) { rules[real(library)] = "read" }
        for folder in toolchain { rules[folder] = "read" }
        for folder in closed { rules[real(folder)] = "deny" }
        rules[":project_roots"] = "write"
        for folder in outputs + [temporary] { rules[real(folder)] = "write" }
        let kept = real(temporary)
        return ChatLock(id: "violet_build", rules: rules, roots: [real(source)],
                        environment: ["TMPDIR": kept, "TMPPREFIX": kept + "/zsh", "GIT_CONFIG_GLOBAL": "/dev/null"], path: [])
    }

    /// What the app starts for a build the chat asked for: Codex's own sandbox around the build's command.
    struct LockedBuild {
        let executable: String
        let arguments: [String]
        let environment: [String: String]
        /// where it is started
        let folder: URL
        let lock: ChatLock
    }

    /// What the chat is told when a build cannot be run under its lock.
    static let buildUnavailable = "Building from the chat needs the toolchain Violet Agent ships with, and this copy has none. The build was not run."
    static let buildOutside = "The build named a result outside its own folders, so it was not used."

    /// Names of environment values that are never handed to a build the chat asked for.
    static func secret(_ name: String) -> Bool {
        let upper = name.uppercased()
        return ["KEY", "SECRET", "TOKEN", "PASSWORD", "CREDENTIAL", "AUTH"].contains { upper.contains($0) }
    }

    /// `command` (the build script and its arguments) as it runs for the chat: in `source`, which it may write
    /// when it is the chat's own (otherwise it is only read, and the build is started in its first output folder),
    /// writing in `outputs`, reading `toolchain` and `sources`. `support` and `signIn` stay closed. The compile cache and Codex's
    /// own settings are folders of this kind of build alone, in `support`: a build the chat steers shares
    /// neither with the app's other builds.
    static func lockedBuild(codex: String, command: [String], source: URL, own: Bool, outputs: [URL], sources: [URL] = [], toolchain: URL,
                            support: URL, signIn: URL, environment: [String: String], temp: String = perUserTemp()) throws -> LockedBuild {
        let kept = support.appendingPathComponent("chat-build", isDirectory: true)
        let home = kept.appendingPathComponent("codex-home", isDirectory: true), cache = kept.appendingPathComponent("cas", isDirectory: true)
        let folder = own ? source : (outputs.first ?? source)
        let temporary = folder.appendingPathComponent(own ? "build/chat-build-tmp" : "target/chat-build-tmp", isDirectory: true)
        for made in [home, cache, temporary] { try ChatFolders.makePlain(made) }
        var written = outputs
        var passed = environment.filter { !secret($0.key) }
        if passed["VIOLET_CAS_DIR"] != nil {
            passed["VIOLET_CAS_DIR"] = cache.path
            written.append(cache)
        }
        var read = toolchainFolders(toolchain)
        // (other copies of the VioletOS source the build may name, as an app's workspace names the one it was set up from)
        for folder in (own ? [] : [source]) + sources where real(folder) != real(source) || !own { read.append(real(folder)) }
        let lock = build(source: folder, outputs: written, toolchain: read, temporary: temporary, closed: [support, signIn], temp: temp)
        passed.merge(lock.environment) { _, mine in mine }
        passed["CODEX_HOME"] = home.path
        return LockedBuild(executable: codex, arguments: lock.sandboxed(command), environment: passed, folder: folder, lock: lock)
    }

    /// The folders of a toolchain the app keeps: the folder itself and, where its parts are links into another
    /// folder of the same name (in the app, Helpers/toolchain into Resources/toolchain), that one too.
    static func toolchainFolders(_ root: URL) -> [String] {
        let fm = FileManager.default
        var folders = [real(root)]
        for name in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] {
            let entry = root.appendingPathComponent(name)
            guard (try? fm.destinationOfSymbolicLink(atPath: entry.path)) != nil else { continue }
            let behind = URL(fileURLWithPath: real(entry)).deletingLastPathComponent()
            if behind.lastPathComponent == root.lastPathComponent, !folders.contains(behind.path) { folders.append(behind.path) }
        }
        return folders
    }

    /// `command` as Codex's own sandbox runs it under this lock (`codex sandbox`, no model and no account): the
    /// arguments for the Codex binary. It is started in the lock's root.
    func sandboxed(_ command: [String]) -> [String] {
        // (--strict-config is the app server's alone)
        ["sandbox"] + arguments.filter { $0 != "--strict-config" } + ["-P", id, "--"] + command
    }

    /// Whether a file a locked build names as its result lies where the build could write: its path with links
    /// followed, or nil.
    func produced(_ path: String) -> String? {
        let actual = Self.real(path)
        let written = roots + rules.filter { $0.value == "write" && $0.key.hasPrefix("/") }.keys
        let closed = rules.filter { $0.value == "deny" && $0.key.hasPrefix("/") }.keys
        func deepest(_ folders: [String]) -> Int { folders.filter { actual.hasPrefix($0 + "/") }.map(\.count).max() ?? -1 }
        // (as in the rules: the innermost folder around it decides)
        return deepest(written) > deepest(Array(closed)) ? actual : nil
    }

    /// Whether what is closed can be kept from the chat: the source it works on is not itself a closed folder.
    static func separable(_ folders: ChatFolders, closed: [URL]) -> Bool {
        !closed.contains { real($0) == real(folders.work) }
    }

    /// Where git keeps the history of a source that is a worktree of another checkout: that checkout's `.git`.
    /// Only a worktree git itself made counts: its folder there names this source back, and lies neither in the
    /// source nor in the chat's folders, where the chat could have written one that names any folder at all.
    static func history(of work: String, own: [String]) -> String? {
        let pointer = work + "/.git"
        guard let values = try? URL(fileURLWithPath: pointer).resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, (values.fileSize ?? 0) < 4096,
              let text = try? String(contentsOfFile: pointer, encoding: .utf8), text.hasPrefix("gitdir: ") else { return nil }
        var named = text.dropFirst("gitdir: ".count).trimmingCharacters(in: .whitespacesAndNewlines)
        if !named.hasPrefix("/") { named = work + "/" + named }
        let folder = URL(fileURLWithPath: real(named))
        guard folder.deletingLastPathComponent().lastPathComponent == "worktrees" else { return nil }
        let common = folder.deletingLastPathComponent().deletingLastPathComponent().path
        func within(_ path: String, _ around: String) -> Bool { path == around || path.hasPrefix(around + "/") }
        guard common.count > 1, !([work] + own).contains(where: { within(common, $0) || within($0, common) }),
              let back = try? String(contentsOfFile: folder.path + "/gitdir", encoding: .utf8),
              real(back.trimmingCharacters(in: .whitespacesAndNewlines)) == real(pointer),
              FileManager.default.fileExists(atPath: common + "/HEAD"), FileManager.default.fileExists(atPath: common + "/objects") else { return nil }
        return common
    }

    /// Added to `codex app-server`. The profile is named as the default too: a Codex whose settings hold
    /// profiles starts only with one.
    var arguments: [String] {
        let listed = rules.keys.sorted().map { "\(Self.quoted($0)) = \(Self.quoted(rules[$0]!))" }.joined(separator: ", ")
        return ["--strict-config", "-c", "default_permissions=\(Self.quoted(id))",
                "-c", "permissions.\(id)={ filesystem = { \(listed) }, network = { enabled = false } }"]
            + without.flatMap { ["-c", "features.\($0)=false"] }
            + settings.keys.sorted().flatMap { ["-c", "\($0)=\(settings[$0]!.written)"] }
    }

    /// Added to `thread/start` and `turn/start`, in place of a sandbox mode.
    var thread: [String: Any] { ["permissions": id, "runtimeWorkspaceRoots": roots] }

    /// The process environment with what commands need under the lock.
    func applied(to environment: [String: String]) -> [String: String] {
        var out = environment.merging(self.environment) { _, mine in mine }
        if !path.isEmpty {
            out["PATH"] = (path + [environment["PATH"] ?? ""]).filter { !$0.isEmpty }.joined(separator: ":")
        }
        return out
    }

    /// Whether Codex runs with this profile and no other: `config` as `config/read` gives it, `started` as
    /// `thread/start` answers.
    func verified(config: [String: Any]?, started: [String: Any]?) -> Bool {
        func set(_ value: Any?) -> [String: Any] { ((value as? [String: Any]) ?? [:]).filter { !($0.value is NSNull) } }
        let fields = set(config)
        let profile = set(set(fields["permissions"])[id])
        let active = set(started?["activePermissionProfile"])
        let features = set(fields["features"])
        let actualRoots = (started?["runtimeWorkspaceRoots"] as? [String]) ?? ["?"]
        return fields["default_permissions"] as? String == id
            && fields["sandbox_mode"] == nil && fields["sandbox_workspace_write"] == nil && fields["profile"] == nil
            && Set(profile.keys) == ["filesystem", "network"]
            && set(profile["filesystem"]) as? [String: String] == rules
            && set(profile["network"]) as? [String: Bool] == ["enabled": false]
            && without.allSatisfy { features[$0] as? Bool == false }
            && settings.allSatisfy { name, setting in
                var value: Any? = fields
                for part in name.split(separator: ".") { value = set(value)[String(part)] }
                return setting.holds(value)
            }
            // (a server of tools set up in Codex's own settings would run outside the profile)
            && set(fields["mcp_servers"]).values.allSatisfy { set($0)["enabled"] as? Bool == false }
            && active["id"] as? String == id && active["extends"] == nil
            && Set(actualRoots.map(Self.real)) == Set(roots)
    }

    fileprivate static func quoted(_ value: String) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return String(decoding: (try? encoder.encode(value)) ?? Data("\"\"".utf8), as: UTF8.self)
    }

    /// The path with its links followed, as the system names it (a folder that is not there yet keeps its name).
    static func real(_ url: URL) -> String { real(url.standardizedFileURL.path) }
    static func real(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// This user's temporary folder, whatever TMPDIR says.
    static func perUserTemp() -> String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count) > 0 else { return "" }
        var path = String(cString: buffer)
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }

    /// Where the developer tools this Mac has chosen keep git and python3 themselves.
    static func developerPaths() -> [String] {
        let fm = FileManager.default
        let chosen = (try? fm.destinationOfSymbolicLink(atPath: "/var/db/xcode_select_link")) ?? "/Library/Developer/CommandLineTools"
        return [chosen + "/usr/bin", chosen + "/Toolchains/XcodeDefault.xctoolchain/usr/bin"].filter {
            var folder: ObjCBool = false
            return fm.fileExists(atPath: $0, isDirectory: &folder) && folder.boolValue
        }
    }
}

/// The files the owner adds to a message, copied into the chat's own folder: the message names the copy.
struct ChatFiles {
    enum Failure: Error, Equatable {
        case unreadable(String)
        case tooLarge(String)
        case folder

        /// What the owner reads under the composer.
        var sentence: String {
            switch self {
            case .unreadable(let name): return "“\(name)” couldn’t be added. Choose a file this Mac can read."
            case .tooLarge(let name): return "“\(name)” is too large to add. Files up to 500 MB can be added."
            case .folder: return "Violet couldn’t add files to this chat. Start a new chat and try again."
            }
        }
    }

    static let limit: Int64 = 500 * 1024 * 1024

    let folder: URL

    /// Copies each file into the folder under its own name (a second file of the same name gets a number) and
    /// answers with the copies, in order. All of them, or none.
    func add(_ urls: [URL], limit: Int64 = ChatFiles.limit) -> Result<[URL], Failure> {
        let fm = FileManager.default
        do { try ChatFolders.makePlain(folder) } catch { return .failure(.folder) }
        let home = ChatLock.real(folder)
        var copies: [URL] = [], made: [URL] = []
        for url in urls {
            let name = url.lastPathComponent
            let source = URL(fileURLWithPath: ChatLock.real(url))
            // a file added before is already here: the message names it again
            if source.deletingLastPathComponent().path == home, fm.isReadableFile(atPath: source.path) {
                copies.append(source)
                continue
            }
            let failure: Failure?
            if let values = try? source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
               values.isRegularFile == true, fm.isReadableFile(atPath: source.path) {
                failure = Int64(values.fileSize ?? 0) > limit ? .tooLarge(name) : nil
            } else {
                failure = .unreadable(name)
            }
            let target = failure == nil ? unused(Self.safeName(name), in: home) : nil
            if let target, (try? fm.copyItem(at: source, to: target)) != nil {
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
                copies.append(target)
                made.append(target)
                continue
            }
            for copy in made { try? fm.removeItem(at: copy) }
            return .failure(failure ?? .unreadable(name))
        }
        return .success(copies)
    }

    /// Takes back copies whose message did not go. Only what lies in the folder is removed.
    func remove(_ urls: [URL]) {
        let home = ChatLock.real(folder)
        for url in urls where ChatLock.real(url.deletingLastPathComponent()) == home {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// The copies a message names: its lines "- <path>" of a file in the folder.
    func named(in text: String) -> [URL] {
        let home = ChatLock.real(folder)
        return text.split(separator: "\n").compactMap { line -> URL? in
            guard line.hasPrefix("- /") else { return nil }
            let url = URL(fileURLWithPath: String(line.dropFirst(2)))
            return ChatLock.real(url.deletingLastPathComponent()) == home ? url : nil
        }
    }

    /// Messages that will not go: the copies they name go too, but for those another message still names.
    func forgo(_ gone: [String], keeping kept: [String]) {
        let still = Set(kept.flatMap(named(in:)).map(\.path))
        remove(gone.flatMap(named(in:)).filter { !still.contains($0.path) })
    }

    /// The chat was cleared or deleted: its copies go.
    func clear() { try? FileManager.default.removeItem(at: folder) }

    /// A name no file in the folder has yet, directly in the folder.
    private func unused(_ name: String, in home: String) -> URL? {
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        for n in 1...10_000 {
            let candidate = n == 1 ? name : base + " \(n)" + (ext.isEmpty ? "" : "." + ext)
            // (one component, directly in the folder)
            guard !candidate.contains("/"), candidate != ".", candidate != ".." else { return nil }
            let url = URL(fileURLWithPath: home + "/" + candidate)
            // (a link that leads nowhere is a name taken too)
            if (try? FileManager.default.attributesOfItem(atPath: url.path)) == nil { return url }
        }
        return nil
    }

    /// The file's own name as one plain path component: no folder in it, not hidden, not `..`, not too long.
    static func safeName(_ name: String) -> String {
        var clean = String(name.unicodeScalars.map { scalar -> Character in
            scalar == "/" || scalar == ":" || scalar == "\\" || scalar.value < 0x20 || scalar.value == 0x7f ? "-" : Character(scalar)
        })
        clean = clean.trimmingCharacters(in: .whitespacesAndNewlines)
        while clean.hasPrefix(".") { clean.removeFirst() }
        clean = clean.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.isEmpty { return "File" }
        let ext = (clean as NSString).pathExtension
        var base = ext.isEmpty ? clean : (clean as NSString).deletingPathExtension
        if base.isEmpty { base = "File" }
        // (a numbered copy and the extension still fit in a file name of 255 bytes)
        while base.utf8.count > 180 { base.removeLast() }
        return ext.isEmpty || ext.utf8.count > 40 ? base : base + "." + ext
    }
}
