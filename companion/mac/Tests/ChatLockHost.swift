// The typed chat reads only its own folder and the files added to a message (VioletAgent/ChatLock.swift): the
// copies of added files, the profile and its check, and a chat that does not start when the profile is not in
// force. The stand-in for `codex app-server` is this program itself; Tests/ChatLockProbeHost.swift runs the real one.
import Foundation

// No Chariot credentials are used by the synthetic child.
enum AgentSetupTool {
    static func withoutChariot(_ environment: [String: String]) -> [String: String] { environment }
}

@main
enum ChatLockHost {
    static var failures = 0
    static func check(_ ok: @autoclosure () throws -> Bool, _ what: String, line: UInt = #line) {
        if (try? ok()) != true { failures += 1; print("FAIL (line \(line)): \(what)") }
    }

    static func main() throws {
        if CommandLine.arguments.dropFirst().first == "app-server" { return FakeCodex.serve() }
        let fm = FileManager.default
        let base = URL(fileURLWithPath: ChatLock.real(fm.temporaryDirectory)).appendingPathComponent("violet-chat-lock-\(UUID().uuidString)")
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        try files(base.appendingPathComponent("files"))
        try profile(base.appendingPathComponent("profile"))
        try threads(base.appendingPathComponent("threads"))
        if failures > 0 {
            print("\(failures) failed")
            try? fm.removeItem(at: base)
            exit(1)
        }
        print("ChatLockHost: ok")
    }

    private static func write(_ text: String, _ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }
    private static func read(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }

    // MARK: the copies of added files

    private static func files(_ base: URL) throws {
        let fm = FileManager.default
        let chat = base.appendingPathComponent("mac-chat"), outside = base.appendingPathComponent("outside")
        let folders = ChatFolders(chat: chat, work: nil)
        let files = ChatFiles(folder: folders.attachments)
        try write("saved", chat.appendingPathComponent("current-chat.json"))
        try write("one", outside.appendingPathComponent("a/notes.txt"))
        try write("two", outside.appendingPathComponent("b/notes.txt"))
        try write("three", outside.appendingPathComponent("c/notes.txt"))

        // two files of one name: both are kept, under names of their own, and the message names the copies
        let copies = try files.add(["a", "b", "c"].map { outside.appendingPathComponent($0 + "/notes.txt") }).get()
        check(copies.map(\.lastPathComponent) == ["notes.txt", "notes 2.txt", "notes 3.txt"], "same names get numbers: \(copies.map(\.lastPathComponent))")
        check(copies.compactMap(read) == ["one", "two", "three"], "each copy holds its own file")
        check(copies.allSatisfy { $0.deletingLastPathComponent().path == ChatLock.real(folders.attachments) }, "the copies lie in the chat's folder")
        check(read(outside.appendingPathComponent("a/notes.txt")) == "one", "the owner's file stays where it was")
        // a copy named again (Try again) is the same copy
        check((try? files.add([copies[1]]).get()) == [copies[1]], "a copy is not copied again")
        check((try fm.contentsOfDirectory(atPath: folders.attachments.path)).count == 3, "three files, three copies")

        // names that try to leave the folder
        for (name, safe) in [("..", "File"), (".", "File"), ("", "File"), ("../../etc/passwd", "-..-etc-passwd"), (".ssh", "ssh"),
                             ("..hidden.txt", "hidden.txt"), ("a/b:c\\d.txt", "a-b-c-d.txt"), ("tab\there\n.txt", "tab-here-.txt"),
                             ("  spaced.txt ", "spaced.txt"), (".txt", "txt"), ("report.pdf", "report.pdf")] {
            check(ChatFiles.safeName(name) == safe, "safeName(\(name.debugDescription)) is \(ChatFiles.safeName(name).debugDescription), not \(safe.debugDescription)")
        }
        for name in ["..", "../x", "/etc/passwd", ".", "a/../../b", String(repeating: "x", count: 400) + ".txt"] {
            let safe = ChatFiles.safeName(name)
            check(!safe.contains("/") && !safe.hasPrefix(".") && !safe.isEmpty && safe.utf8.count < 240, "one plain component: \(safe.prefix(40))")
        }
        // a path through `..`, and a link, are the file they lead to, copied under its own name into the folder
        try write("secret", outside.appendingPathComponent("deep/secret.txt"))
        let dotted = URL(fileURLWithPath: outside.path + "/a/../deep/../deep/secret.txt")
        let link = outside.appendingPathComponent("link.txt")
        try fm.createSymbolicLink(at: link, withDestinationURL: outside.appendingPathComponent("deep/secret.txt"))
        let odd = try files.add([dotted, link]).get()
        check(odd.map(\.lastPathComponent) == ["secret.txt", "link.txt"] && odd.compactMap(read) == ["secret", "secret"], "what the path leads to is copied")
        check(odd.allSatisfy { (try? fm.attributesOfItem(atPath: $0.path)[.type] as? FileAttributeType) == .typeRegular }, "as plain files, not links")
        check(odd.allSatisfy { $0.deletingLastPathComponent().path == ChatLock.real(folders.attachments) }, "inside the folder")

        // a link put where the folder was leads nowhere else: the folder is made again, and the copy lies in it
        files.clear()
        let elsewhere = base.appendingPathComponent("elsewhere")
        try fm.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: folders.attachments, withDestinationURL: elsewhere)
        let after = try files.add([outside.appendingPathComponent("a/notes.txt")]).get()
        check((try fm.contentsOfDirectory(atPath: elsewhere.path)).isEmpty, "nothing is copied through a link")
        check((try? fm.attributesOfItem(atPath: folders.attachments.path)[.type] as? FileAttributeType) == .typeDirectory, "the folder is a folder again")
        check(after.first.flatMap(read) == "one", "and holds the copy")
        // a name taken by a link that leads nowhere is not written through
        try fm.createSymbolicLink(atPath: folders.attachments.appendingPathComponent("plan.txt").path,
                                  withDestinationPath: elsewhere.appendingPathComponent("planted.txt").path)
        try write("plan", outside.appendingPathComponent("plan.txt"))
        let beside = try files.add([outside.appendingPathComponent("plan.txt")]).get()
        check(beside.map(\.lastPathComponent) == ["plan 2.txt"] && !fm.fileExists(atPath: elsewhere.appendingPathComponent("planted.txt").path),
              "a link in the folder is not followed")

        // what cannot be added: all of the message's files, or none
        let before = try fm.contentsOfDirectory(atPath: folders.attachments.path).sorted()
        check(files.add([outside.appendingPathComponent("b/notes.txt"), outside.appendingPathComponent("deep")]) == .failure(.unreadable("deep")), "a folder is not a file")
        check(files.add([outside.appendingPathComponent("b/notes.txt"), outside.appendingPathComponent("gone.txt")]) == .failure(.unreadable("gone.txt")), "nor is a missing one")
        check(files.add([outside.appendingPathComponent("b/notes.txt"), outside.appendingPathComponent("c/notes.txt")], limit: 4) == .failure(.tooLarge("notes.txt")), "too large")
        check(try fm.contentsOfDirectory(atPath: folders.attachments.path).sorted() == before, "a message that did not go leaves no copy")
        check(ChatFiles.Failure.tooLarge("a.mov").sentence == "“a.mov” is too large to add. Files up to 500 MB can be added.", "said plainly")

        // taking copies back touches only the folder
        files.remove([outside.appendingPathComponent("a/notes.txt"), beside[0]])
        check(read(outside.appendingPathComponent("a/notes.txt")) == "one" && !fm.fileExists(atPath: beside[0].path), "only copies are removed")

        // a chat that is cleared keeps its words and loses its copies, screenshots and temporary files
        try folders.prepare()
        try write("png", folders.screenshots.appendingPathComponent("s.png"))
        try write("tmp", folders.temporary.appendingPathComponent("t"))
        folders.clear()
        check(!fm.fileExists(atPath: folders.attachments.path) && !fm.fileExists(atPath: folders.screenshots.path)
              && !fm.fileExists(atPath: folders.scratch.path), "cleared")
        check(read(chat.appendingPathComponent("current-chat.json")) == "saved" && read(outside.appendingPathComponent("b/notes.txt")) == "two",
              "and nothing else")
        try folders.prepare()
        check(fm.fileExists(atPath: folders.temporary.path), "ready for the next chat")
    }

    // MARK: the profile and its check

    private static func profile(_ base: URL) throws {
        let chat = base.appendingPathComponent("Violet Agent/mac-chat"), work = base.appendingPathComponent("os-workspace")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let folders = ChatFolders(chat: chat, work: work)
        try folders.prepare()
        let lock = ChatLock.chat(folders, temp: "/var/folders/xx/T", developer: ["/Developer/usr/bin"])
        // exactly this, and nothing more: a rule added here is a folder the chat can read
        check(lock.rules == [":minimal": "read", ":project_roots": "write", ":slash_tmp": "deny", "/var/folders/xx/T": "deny",
                             folders.attachments.path: "read", folders.screenshots.path: "read", folders.scratch.path: "write"],
              "the chat's rules: \(lock.rules)")
        check(lock.id == "violet_chat" && lock.roots == [work.path], "its one root is where it works")
        check(lock.rules[chat.path] == nil && lock.rules[":root"] == nil && lock.rules[":tmpdir"] == nil, "not the saved chats, not everything, not the temporary folder")
        let arguments = lock.arguments
        check(arguments[0] == "--strict-config" && arguments[1] == "-c" && arguments[3] == "-c", "the profile first")
        check(Array(arguments.suffix(2)) == ["-c", "allow_login_shell=false"], "no login shell: it would put /usr/bin before the developer tools again")
        // what Codex runs outside the profile on the model's word is off: a helper agent can be handed any picture by its path
        for feature in ["multi_agent", "apps", "plugins", "browser_use", "computer_use", "image_generation", "code_mode"] {
            check(arguments.contains("features.\(feature)=false") && ChatLock.writer.arguments.contains("features.\(feature)=false"), "\(feature) is off")
        }
        check(!arguments.contains("features.shell_tool=false") && !arguments.contains("features.view_image=false"), "the chat keeps its commands and looks at pictures in its folder")
        check(ChatLock.writer.arguments.contains("features.shell_tool=false") && ChatLock.writer.arguments.contains("features.view_image=false"), "the writer has neither")
        check(arguments[2] == "default_permissions=\"violet_chat\"", "the profile is the default too")
        check(arguments[4].hasPrefix("permissions.violet_chat={ filesystem = { ") && arguments[4].hasSuffix(" }, network = { enabled = false } }"), "no network: \(arguments[4])")
        check(arguments[4].contains("\"\(folders.attachments.path)\" = \"read\"") && !arguments[4].contains("extends"), "paths with spaces are quoted whole")
        check(lock.thread["permissions"] as? String == "violet_chat" && lock.thread["runtimeWorkspaceRoots"] as? [String] == [work.path]
              && lock.thread["sandbox"] == nil, "the thread names the profile and no sandbox mode")
        let env = lock.applied(to: ["PATH": "/usr/bin:/bin", "HOME": "/Users/x", "TMPDIR": "/var/folders/xx/T/"])
        check(env == ["PATH": "/Developer/usr/bin:/usr/bin:/bin", "HOME": "/Users/x", "TMPDIR": folders.temporary.path, "GIT_CONFIG_GLOBAL": "/dev/null"],
              "what commands need under the lock: \(env)")
        check(ChatLock.chat(folders, temp: "/t", developer: []).applied(to: ["PATH": "/bin"])["PATH"] == "/bin", "no developer tools: PATH as it was")
        // with no source to work on, it works in its own temporary folder, never in the folder of the saved chats
        let alone = ChatLock.chat(ChatFolders(chat: chat, work: nil), temp: "/t", developer: [])
        check(alone.roots == [folders.scratch.path] && alone.rules[chat.path] == nil, "alone, it works in scratch")
        check(ChatLock.writer.rules == [":root": "deny"] && ChatLock.writer.roots.isEmpty && ChatLock.writer.id == "violet_writer", "the writer reads nothing")
        check(!ChatLock.perUserTemp().isEmpty && !ChatLock.perUserTemp().hasSuffix("/"), "this user's temporary folder is known")

        // the check: what Codex says it runs with must be this profile and no other
        let config = FakeLockedCodex.config(["codex", "app-server"] + arguments)
        let started = FakeLockedCodex.started(lock.thread, ["codex"] + arguments)
        check(lock.verified(config: config, started: started), "its own profile, read back")
        func changed(_ what: String, config edit: ((inout [String: Any]) -> Void)? = nil, started other: ((inout [String: Any]) -> Void)? = nil) {
            var c = config, s = started
            edit?(&c); other?(&s)
            check(!lock.verified(config: c, started: s), "refused: " + what)
        }
        func profile(_ c: inout [String: Any], _ edit: (inout [String: Any]) -> Void) {
            var all = c["permissions"] as! [String: Any], mine = all["violet_chat"] as! [String: Any]
            edit(&mine); all["violet_chat"] = mine; c["permissions"] = all
        }
        func filesystem(_ c: inout [String: Any], _ edit: (inout [String: String]) -> Void) {
            profile(&c) { var fs = $0["filesystem"] as! [String: String]; edit(&fs); $0["filesystem"] = fs }
        }
        check(!lock.verified(config: nil, started: started) && !lock.verified(config: config, started: nil) && !lock.verified(config: [:], started: [:]),
              "refused: a Codex that does not say")
        changed("another default profile", config: { $0["default_permissions"] = ":workspace" })
        changed("a sandbox mode beside it", config: { $0["sandbox_mode"] = "workspace-write" })
        changed("a settings profile", config: { $0["profile"] = "mine" })
        changed("one more folder to read", config: { filesystem(&$0) { $0["/Users"] = "read" } })
        changed("the home folder", config: { filesystem(&$0) { $0[NSHomeDirectory()] = "read" } })
        changed("the temporary folder open", config: { filesystem(&$0) { $0["/var/folders/xx/T"] = nil } })
        changed("/tmp open", config: { filesystem(&$0) { $0[":slash_tmp"] = nil } })
        changed("everything readable", config: { filesystem(&$0) { $0[":minimal"] = nil; $0[":root"] = "read" } })
        changed("added files writable", config: { filesystem(&$0) { $0[folders.attachments.path] = "write" } })
        changed("the network on", config: { profile(&$0) { $0["network"] = ["enabled": true] } })
        changed("the network unsaid", config: { profile(&$0) { $0["network"] = nil } })
        changed("built on another profile", config: { profile(&$0) { $0["extends"] = ":workspace" } })
        changed("no such profile", config: { $0["permissions"] = [String: Any]() })
        changed("helper agents on", config: { var f = $0["features"] as! [String: Any]; f["multi_agent"] = true; $0["features"] = f })
        changed("features unsaid", config: { $0["features"] = nil })
        changed("a tool server of the owner's", config: { $0["mcp_servers"] = ["mine": ["enabled": true]] })
        check(lock.verified(config: config.merging(["mcp_servers": ["mine": ["enabled": false]]]) { $1 }, started: started), "a tool server that is off is no matter")
        changed("another profile in force", started: { $0["activePermissionProfile"] = ["id": ":workspace"] })
        changed("a profile built on another in force", started: { $0["activePermissionProfile"] = ["id": "violet_chat", "extends": ":workspace"] })
        changed("no profile in force", started: { $0["activePermissionProfile"] = nil })
        changed("another root", started: { $0["runtimeWorkspaceRoots"] = [work.path, NSHomeDirectory()] })
        changed("no roots said", started: { $0["runtimeWorkspaceRoots"] = nil })
        check(!ChatLock.writer.verified(config: config, started: started), "refused: the chat's profile for the writer")
        let writer = ChatLock.writer
        check(writer.verified(config: FakeLockedCodex.config(["codex"] + writer.arguments), started: FakeLockedCodex.started(writer.thread, ["codex"] + writer.arguments)),
              "the writer's own")

        // what the owner reads
        check(ChatLock.rule == "Violet can only read its own folder and the files you add to a message.", "the rule")
        check(ChatLock.hint == "Violet can read only the files you add here.", "the line by the added files")
        check(ChatLock.instruction == "You can read only your own folder. If you need another file, ask the owner to add it with the + button.", "what the chat is told")
    }

    // MARK: a thread starts only under the lock

    private static func threads(_ base: URL) throws {
        let fm = FileManager.default
        func wait(_ what: String, _ ready: () -> Bool) {
            let deadline = Date().addingTimeInterval(10)
            while !ready(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            check(ready(), what)
        }
        /// Starts a thread against a stand-in that behaves as `mode` says: the error, and what the stand-in was asked.
        func start(_ label: String, _ mode: String, lock: (ChatFolders) -> ChatLock?) throws -> (error: String?, asked: [[String: Any]], codex: Codex, folders: ChatFolders) {
            let home = base.appendingPathComponent(UUID().uuidString)
            try fm.createDirectory(at: home, withIntermediateDirectories: true)
            try write(mode, home.appendingPathComponent("mode"))
            let folders = ChatFolders(chat: home.appendingPathComponent("mac-chat"), work: nil)
            try folders.prepare()
            let codex = Codex(label, workspace: folders.work, instructions: "", tools: [], lock: lock(folders))
            var ended: String??
            codex.start(login: CodexLogin(home: home, binary: URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path),
                        account: { _ in }, ready: { ended = .some($0) })
            wait("\(label) \(mode): the start ends") { ended != nil }
            if codex.thread != nil {
                codex.say("hello")
                wait("\(label) \(mode): the turn is asked") { (read(home.appendingPathComponent("asked.log")) ?? "").contains("turn/start") }
            }
            codex.stop()
            let asked = (read(home.appendingPathComponent("asked.log")) ?? "").split(separator: "\n").compactMap {
                try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
            }
            return (ended ?? "never ended", asked, codex, folders)
        }
        func params(_ asked: [[String: Any]], _ method: String) -> [String: Any]? {
            asked.first { $0["method"] as? String == method }?["params"] as? [String: Any]
        }

        // the chat, under its lock
        let chat = try start("chat", "honest") { .chat($0) }
        check(chat.error == nil, "the chat starts: \(chat.error ?? "")")
        let lock = ChatLock.chat(chat.folders)
        let launched = chat.asked.first { $0["method"] as? String == "launch" }
        check((launched?["arguments"] as? [String]) == ["app-server"] + lock.arguments, "Codex is started with the profile")
        let env = launched?["environment"] as? [String: String] ?? [:]
        check(env["TMPDIR"] == chat.folders.temporary.path && env["GIT_CONFIG_GLOBAL"] == "/dev/null", "and with what commands need under it")
        check((env["PATH"] ?? "").hasPrefix((ChatLock.developerPaths() + ["/opt/homebrew/bin"]).joined(separator: ":")), "the developer tools first: \(env["PATH"] ?? "")")
        let thread = params(chat.asked, "thread/start") ?? [:]
        check(thread["permissions"] as? String == "violet_chat" && thread["sandbox"] == nil && thread["approvalPolicy"] as? String == "never",
              "the thread asks for the profile, and for no sandbox mode")
        check(thread["runtimeWorkspaceRoots"] as? [String] == lock.roots && thread["cwd"] as? String == chat.folders.work.path, "in its own folder")
        check(params(chat.asked, "turn/start")?["permissions"] as? String == "violet_chat", "and so does every turn")
        check(chat.asked.contains { $0["method"] as? String == "config/read" }, "the settings in force are read back")

        // the lock not in force: no thread, so nothing is ever said to ChatGPT
        for mode in ["other-profile", "extends", "more-roots", "loose-config", "other-default", "old-codex"] {
            let refused = try start("chat", mode) { .chat($0) }
            check(refused.error == ChatLock.failure, "\(mode): the chat does not start (\(refused.error ?? "started"))")
            check(!refused.asked.contains { $0["method"] as? String == "turn/start" }, "\(mode): and no turn is asked")
        }
        // a chat or a writer made without a lock never starts Codex at all
        for label in ["chat", "writer"] {
            let bare = try start(label, "honest") { _ in nil }
            check(bare.error == ChatLock.failure && bare.asked.isEmpty, "\(label) without a lock: Codex is not started")
        }
        // the writer, under the strictest
        let writer = try start("writer", "honest") { _ in .writer }
        check(writer.error == nil, "the writer starts: \(writer.error ?? "")")
        check(params(writer.asked, "thread/start")?["permissions"] as? String == "violet_writer"
              && params(writer.asked, "thread/start")?["runtimeWorkspaceRoots"] as? [String] == []
              && params(writer.asked, "thread/start")?["sandbox"] == nil, "it asks for the profile that reads nothing")
        let wrong = try start("writer", "other-profile") { _ in .writer }
        check(wrong.error == ChatLock.failure, "the writer does not start without it")
        // threads that are not the chat's are as they were
        let other = try start("models", "honest") { _ in nil }
        check(other.error == nil && params(other.asked, "thread/start")?["sandbox"] as? String == "workspace-write"
              && params(other.asked, "thread/start")?["permissions"] == nil, "another thread keeps its sandbox mode")
    }
}

/// The parts of `codex app-server` a thread's start uses. `mode` (a file in its home) says how it answers about
/// the permission profile: honestly, or as a Codex in which the lock is not in force.
private enum FakeCodex {
    static func serve() {
        let home = URL(fileURLWithPath: ProcessInfo.processInfo.environment["CODEX_HOME"]!)
        let mode = (try? String(contentsOf: home.appendingPathComponent("mode"), encoding: .utf8)) ?? "honest"
        var log = ""
        func note(_ o: [String: Any]) {
            log += String(decoding: try! JSONSerialization.data(withJSONObject: o, options: [.withoutEscapingSlashes]), as: UTF8.self) + "\n"
            try! Data(log.utf8).write(to: home.appendingPathComponent("asked.log"))
        }
        func send(_ o: [String: Any]) { FileHandle.standardOutput.write(try! JSONSerialization.data(withJSONObject: o) + Data("\n".utf8)) }
        // (only what the lock sets: nothing else of the environment is written down)
        let environment = ProcessInfo.processInfo.environment.filter { ["TMPDIR", "GIT_CONFIG_GLOBAL", "PATH"].contains($0.key) }
        note(["method": "launch", "arguments": Array(CommandLine.arguments.dropFirst()), "environment": environment])
        while let line = readLine(), let request = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] {
            guard let id = request["id"] else { continue }
            let p = request["params"] as? [String: Any] ?? [:]
            note(["method": request["method"] ?? "", "params": p])
            func reply(_ o: [String: Any]) { send(["id": id, "result": o]) }
            switch request["method"] as? String {
            case "initialize": reply(["userAgent": "fake/0.167.1 (test)"])
            case "account/read": reply(["account": ["type": "chatgpt", "email": "ada@example.invalid"]])
            case "model/list": reply(["data": [["id": "gpt-fake", "displayName": "Fake", "isDefault": true]]])
            case "config/read":
                var config = FakeLockedCodex.config()
                if mode == "loose-config", var all = config["permissions"] as? [String: Any] {
                    for (name, value) in all {
                        guard var profile = value as? [String: Any], var fs = profile["filesystem"] as? [String: String] else { continue }
                        fs[NSHomeDirectory()] = "read"
                        profile["filesystem"] = fs
                        all[name] = profile
                    }
                    config["permissions"] = all
                }
                if mode == "other-default" { config["default_permissions"] = ":workspace" }
                reply(mode == "old-codex" ? [:] : ["config": config])
            case "thread/start":
                var started = FakeLockedCodex.started(p)
                switch mode {
                case "other-profile": started["activePermissionProfile"] = ["id": ":workspace", "extends": NSNull()] as [String: Any]
                case "extends": started["activePermissionProfile"] = ["id": p["permissions"] ?? "", "extends": ":workspace"]
                case "more-roots": started["runtimeWorkspaceRoots"] = (p["runtimeWorkspaceRoots"] as? [String] ?? []) + [NSHomeDirectory()]
                case "old-codex": started = [:]
                default: break
                }
                reply(started.merging(["thread": ["id": "t"]]) { $1 })
            case "turn/start": reply(["turn": ["id": "u"]])
            default: reply([:])
            }
        }
    }
}
