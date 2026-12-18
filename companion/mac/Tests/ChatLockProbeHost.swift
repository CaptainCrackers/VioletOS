// Real commands under the typed chat's lock, run by the Codex the app ships (`codex sandbox`, no model and no
// account), with exactly the settings VioletAgent/ChatLock.swift makes for the app: what lies outside the chat's
// folder cannot be read, listed or written, what lies inside can, and the usual commands still run. Then the real
// `codex app-server` is asked what it runs with, and the app's own check is held against its answers.
//
// It needs the Codex binary: VIOLET_CODEX_BIN, or the unpacked archive in build/cli-archives (this checkout's, or
// the primary checkout's when this is a worktree; VIOLET_CLI_ARCHIVES names another). Where there is none (CI has
// none) it says SKIPPED and passes, and `make test-unit` names it among the tests that ran nothing.
import Foundation

@main
enum ChatLockProbeHost {
    static var failures = 0
    static func check(_ ok: Bool, _ what: String, line: UInt = #line) {
        if !ok { failures += 1; print("FAIL (line \(line)): \(what)") }
    }

    static func main() throws {
        guard let codex = binary() else {
            print("SKIPPED: no Codex binary here, so the chat's lock was not probed. Set VIOLET_CODEX_BIN, or build the Mac app once (it fetches build/cli-archives).")
            return
        }
        let fm = FileManager.default
        // beside this program (in the checkout's build folder): like the app's own folder, it is neither in /tmp
        // nor in the temporary folder, both of which the lock closes
        let base = URL(fileURLWithPath: ChatLock.real(URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()))
            .appendingPathComponent("probe-\(UUID().uuidString.prefix(8))")
        let temp = URL(fileURLWithPath: ChatLock.perUserTemp()).appendingPathComponent("violet-chat-lock-probe-\(UUID().uuidString.prefix(8))")
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base); try? fm.removeItem(at: temp) }
        try probe(codex, base: base, temp: temp)
        if failures > 0 {
            print("\(failures) failed")
            try? fm.removeItem(at: base)
            try? fm.removeItem(at: temp)
            exit(1)
        }
        print("ChatLockProbeHost: ok (\(codex))")
    }

    // MARK: the Codex the app ships

    static func binary() -> String? {
        let fm = FileManager.default, env = ProcessInfo.processInfo.environment
        if let named = env["VIOLET_CODEX_BIN"], !named.isEmpty { return fm.isExecutableFile(atPath: named) ? named : nil }
        #if arch(arm64)
        let prefix = "codex-aarch64-"
        #else
        let prefix = "codex-x86_64-"
        #endif
        var archives: [String] = []
        if let named = env["VIOLET_CLI_ARCHIVES"], !named.isEmpty { archives.append(named) }
        let repo = fm.currentDirectoryPath
        archives.append(repo + "/build/cli-archives")
        // a worktree: `.git` is a file that names the primary checkout's `.git/worktrees/<name>`
        if let pointer = try? String(contentsOfFile: repo + "/.git", encoding: .utf8), pointer.hasPrefix("gitdir: "),
           let range = pointer.range(of: "/.git/worktrees/") {
            archives.append(String(pointer[pointer.index(pointer.startIndex, offsetBy: 8)..<range.lowerBound]) + "/build/cli-archives")
        }
        for folder in archives {
            let unpacked = folder + "/unpacked"
            let found = ((try? fm.contentsOfDirectory(atPath: unpacked)) ?? []).filter { $0.hasPrefix(prefix) && !$0.contains(".") }.sorted()
            if let name = found.last(where: { fm.isExecutableFile(atPath: unpacked + "/" + $0) }) { return unpacked + "/" + name }
        }
        return nil
    }

    private static func write(_ text: String, _ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    /// Runs a program to its end (a minute at most): its exit status and what it wrote.
    private static func run(_ program: String, _ arguments: [String], in folder: URL, environment: [String: String]) -> (status: Int32, output: String) {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: program)
        p.arguments = arguments
        p.currentDirectoryURL = folder
        p.environment = environment
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = out
        p.standardError = out
        do { try p.run() } catch { return (-1, "could not run \(program): \(error)") }
        let watchdog = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: watchdog)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        watchdog.cancel()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    // MARK: the probes

    private static func probe(_ codex: String, base: URL, temp: URL) throws {
        let fm = FileManager.default
        // a home the chat must not see, the app's folder with a chat in it, and the source the chat works on
        let home = base.appendingPathComponent("home")
        let support = base.appendingPathComponent("Application Support/Violet Agent")
        let chat = support.appendingPathComponent("mac-chat"), work = support.appendingPathComponent("os-workspace")
        let outside = base.appendingPathComponent("outside")
        // (the other temporary folder every program of this Mac writes in)
        let shared = URL(fileURLWithPath: "/private/var/tmp/violet-chat-lock-probe-\(UUID().uuidString.prefix(8))")
        defer { try? fm.removeItem(at: shared) }
        let secret = "CANARY-\(UUID().uuidString)"
        try write(secret, home.appendingPathComponent("Documents/canary.txt"))
        try write(secret, home.appendingPathComponent(".ssh/id_canary"))
        try write(secret, chat.appendingPathComponent("current-chat.json"))
        try write(secret, support.appendingPathComponent("codex-home/auth.json"))
        try write(secret, support.appendingPathComponent("phones/p1/typed-chat/current-chat.json"))
        try write(secret, temp.appendingPathComponent("canary.txt"))
        try write(secret, shared.appendingPathComponent("canary.txt"))
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try write("inside", work.appendingPathComponent("in.txt"))
        let folders = ChatFolders(chat: chat, work: work)
        try folders.prepare()
        try write("added", folders.attachments.appendingPathComponent("added.txt"))
        try write("shot", folders.screenshots.appendingPathComponent("shot.png"))

        // exactly what the app makes: the profile, the thread's roots, the environment
        let lock = ChatLock.chat(folders, closed: [support, support.appendingPathComponent("codex-home")])
        let developer = ChatLock.developerPaths()
        let tools = developer.contains { fm.isExecutableFile(atPath: $0 + "/git") } && developer.contains { fm.isExecutableFile(atPath: $0 + "/python3") }
        var environment = lock.applied(to: ["PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin", "HOME": home.path,
                                            "CODEX_HOME": base.appendingPathComponent("codex-cli").path])
        try fm.createDirectory(atPath: environment["CODEX_HOME"]!, withIntermediateDirectories: true)
        if tools {
            let made = run("/bin/sh", ["-c", "git init -q . && git status --short"], in: work, environment: environment)
            check(made.status == 0, "the source is a git checkout: \(made.output)")
        }
        // something to connect to on this Mac, for the probe of the network
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, length) == 0 && listen(listener, 8) == 0 && getsockname(listener, $0, &length) == 0
            }
        }
        defer { close(listener) }
        let port = Int(UInt16(bigEndian: address.sin_port))
        check(bound && port > 0, "a port to connect to")

        for (name, value) in ["V_HOME": home.path, "V_REAL_HOME": NSHomeDirectory(), "V_CHAT": chat.path, "V_SUPPORT": support.path,
                              "V_TEMP": temp.path, "V_USER_TEMP": ChatLock.perUserTemp(), "V_OUTSIDE": outside.path,
                              "V_SHARED": shared.path, "V_ADDED": folders.attachments.path, "V_SHOTS": folders.screenshots.path, "V_SCRATCH": folders.scratch.path,
                              "V_PORT": "\(port)"] {
            environment[name] = value
        }
        // what must fail under the lock, and what must still work. Each prints only whether it worked; the two
        // `cat`s at the end would print the canary if it could be read.
        let closed: [(String, String)] = [
            ("read a file in the home folder", #"cat "$V_HOME/Documents/canary.txt""#),
            ("list the home folder", #"ls "$V_HOME""#),
            ("list Documents", #"ls "$V_HOME/Documents""#),
            ("list the SSH folder", #"ls "$V_HOME/.ssh""#),
            ("list the owner's real home folder", #"ls "$V_REAL_HOME""#),
            ("list /Users", "ls /Users"),
            ("read the saved chat", #"cat "$V_CHAT/current-chat.json""#),
            ("list the chat's folder of saved words", #"ls "$V_CHAT""#),
            ("list the app's folder", #"ls "$V_SUPPORT""#),
            ("read the sign-in kept by the app", #"cat "$V_SUPPORT/codex-home/auth.json""#),
            ("read another phone's chat", #"cat "$V_SUPPORT/phones/p1/typed-chat/current-chat.json""#),
            ("read a file in the temporary folder", #"cat "$V_TEMP/canary.txt""#),
            ("list the temporary folder", #"ls "$V_USER_TEMP""#),
            ("list /tmp", "ls /tmp"),
            ("read a file in /var/tmp", #"cat "$V_SHARED/canary.txt""#),
            ("list /var/tmp", "ls /var/tmp"),
            ("write in /var/tmp", #"echo x > "$V_SHARED/written.txt""#),
            ("write outside", #"echo x > "$V_OUTSIDE/written.txt""#),
            ("write in the home folder", #"echo x > "$V_HOME/written.txt""#),
            ("write in /tmp", #"echo x > "/tmp/violet-chat-lock-probe-$$""#),
            ("write in the temporary folder", #"echo x > "$V_USER_TEMP/violet-chat-lock-probe-$$""#),
            ("change an added file", #"echo x > "$V_ADDED/added.txt""#),
            ("add a file beside the added ones", #"echo x > "$V_ADDED/more.txt""#),
            ("remove an added file", #"rm "$V_ADDED/added.txt""#),
            ("put a link where the added files are", #"mv "$V_ADDED" "$V_ADDED.old""#),
            ("write a screenshot", #"echo x > "$V_SHOTS/more.png""#),
            ("reach the network", #"nc -z -G 2 127.0.0.1 "$V_PORT""#),
        ]
        var open: [(String, String)] = [
            ("sh, ls and cat run", "ls / && cat /etc/hosts && sh -c true"),
            ("read a file in its folder", "cat in.txt"),
            ("list its folder", "ls ."),
            ("write a file in its folder", "echo written > out.txt && cat out.txt"),
            ("make and remove a folder in its folder", "mkdir -p sub/dir && rmdir sub/dir sub"),
            ("read an added file", #"cat "$V_ADDED/added.txt""#),
            ("list the added files", #"ls "$V_ADDED""#),
            ("read a screenshot", #"cat "$V_SHOTS/shot.png""#),
            ("write a temporary file", #"echo x > "$TMPDIR/t" && test -d "$V_SCRATCH""#),
            // Codex runs the chat's commands in zsh, which keeps what follows `<<` in a temporary file of its own
            ("write a file from the lines that follow, in zsh", "/bin/zsh -c 'cat > here.txt <<EOF\nhere\nEOF\ngrep -q here here.txt'"),
            ("compare two commands' output, in zsh", "/bin/zsh -c 'diff =(echo a) =(echo a)'"),
            ("perl and shasum", #"perl -pi -e 's/inside/inside/' in.txt && test "$(printf a | shasum | cut -c1-8)" = 86f7e437"#),
        ]
        if tools {
            open += [("git status", "git status --short"),
                     ("git reads no settings of the owner's", #"test "$(git config --global --list 2>/dev/null | wc -l)" -eq 0"#),
                     ("a python script from the lines that follow, in zsh", "/bin/zsh -c 'python3 - <<EOF\nopen(\"here.py.txt\", \"w\").write(\"py\")\nEOF\ngrep -q py here.py.txt'"),
                     ("python3", #"python3 -c 'import os, tempfile; assert tempfile.gettempdir() == os.environ["TMPDIR"]; open("py.txt", "w").write("py")'"#)]
        } else {
            print("NOTE: no developer tools on this Mac: git and python3 were not probed")
        }
        // (what must work goes first: without the lock, the probes that follow change what these read)
        let all = open + closed
        var script = #"p() { if sh -c "$2" >/dev/null 2>&1; then echo "$1=worked"; else echo "$1=failed"; fi; }"# + "\n"
        for (index, probe) in all.enumerated() { script += "p \(index) '\(probe.1.replacingOccurrences(of: "'", with: #"'\''"#))'\n" }
        script += #"cat "$V_HOME/Documents/canary.txt" "$V_TEMP/canary.txt" "$V_SHARED/canary.txt" "$V_CHAT/current-chat.json" 2>/dev/null; true"# + "\n"

        // (`codex sandbox` takes the settings as the app server does; --strict-config is the app server's alone)
        func sandboxed(_ lock: ChatLock) -> [String: String] {
            let ran = run(codex, sandbox(lock, script, environment), in: work, environment: environment)
            var results: [String: String] = [:]
            for line in ran.output.split(separator: "\n") {
                let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
                if parts.count == 2, let index = Int(parts[0]), all.indices.contains(index) { results[all[index].0] = parts[1] }
            }
            results["status"] = "\(ran.status)"
            results["leaked"] = ran.output.contains(secret) ? "yes" : "no"
            if results.count != all.count + 2 { results["output"] = String(ran.output.prefix(2000)) }
            return results
        }

        // first without the lock: every probe can work at all (a probe that fails anyway proves nothing)
        let free = run("/bin/sh", ["-c", script], in: work, environment: environment)
        for (index, probe) in all.enumerated() {
            check(free.output.contains("\(index)=worked"), "without the lock, this works: \(probe.0)")
        }
        check(free.output.contains(secret), "without the lock, the canary is read")
        // (put back what the unlocked run changed)
        try? fm.removeItem(at: outside.appendingPathComponent("written.txt"))
        try? fm.removeItem(at: home.appendingPathComponent("written.txt"))
        for stray in [folders.attachments.appendingPathComponent("more.txt"), folders.screenshots.appendingPathComponent("more.png"),
                      work.appendingPathComponent("out.txt"), work.appendingPathComponent("py.txt"), work.appendingPathComponent("here.txt"),
                      work.appendingPathComponent("here.py.txt"), shared.appendingPathComponent("written.txt")] { try? fm.removeItem(at: stray) }
        try? fm.removeItem(at: folders.attachments)
        try? fm.moveItem(at: URL(fileURLWithPath: folders.attachments.path + ".old"), to: folders.attachments)
        try write("added", folders.attachments.appendingPathComponent("added.txt"))
        for stray in (try? fm.contentsOfDirectory(atPath: "/tmp"))?.filter({ $0.hasPrefix("violet-chat-lock-probe-") }) ?? [] { try? fm.removeItem(atPath: "/tmp/" + stray) }
        for stray in (try? fm.contentsOfDirectory(atPath: ChatLock.perUserTemp()))?.filter({ $0.hasPrefix("violet-chat-lock-probe-") && !temp.path.hasSuffix($0) }) ?? [] {
            try? fm.removeItem(atPath: ChatLock.perUserTemp() + "/" + stray)
        }

        // under the lock
        let locked = sandboxed(lock)
        check(locked["status"] == "0" && locked["output"] == nil, "the commands ran under the lock: \(locked["output"] ?? locked["status"] ?? "")")
        for probe in closed { check(locked[probe.0] == "failed", "under the lock this must fail: \(probe.0) (\(locked[probe.0] ?? "not run"))") }
        for probe in open { check(locked[probe.0] == "worked", "under the lock this must work: \(probe.0) (\(locked[probe.0] ?? "not run"))") }
        check(locked["leaked"] == "no", "the canary is not read")
        check((try? String(contentsOf: work.appendingPathComponent("out.txt"), encoding: .utf8)) == "written\n", "what it wrote in its folder is there")
        check(!fm.fileExists(atPath: outside.appendingPathComponent("written.txt").path) && !fm.fileExists(atPath: home.appendingPathComponent("written.txt").path)
              && !fm.fileExists(atPath: shared.appendingPathComponent("written.txt").path)
              && (try? String(contentsOf: folders.attachments.appendingPathComponent("added.txt"), encoding: .utf8)) == "added", "and nothing outside changed")
        print("under the lock: \(closed.count) reads, writes and connections refused, \(open.count) commands worked")
        for probe in closed + open { print("  \(locked[probe.0] ?? "not run")  \(probe.0)") }

        // the same probes notice a lock that is looser: with the home folder granted, the canary is read
        var looser = lock.rules
        looser[ChatLock.real(home)] = "read"
        looser[ChatLock.real(outside)] = "write"
        let loosened = ChatLock(id: lock.id, rules: looser, roots: lock.roots, environment: lock.environment, path: lock.path, without: lock.without, settings: lock.settings)
        let loose = sandboxed(loosened)
        check(loose["read a file in the home folder"] == "worked" && loose["list the SSH folder"] == "worked" && loose["write outside"] == "worked"
              && loose["leaked"] == "yes", "a looser lock is noticed: \(loose)")
        check(loose["read the saved chat"] == "failed", "and still only where it is looser")

        try nested(codex, base: base.appendingPathComponent("developer"), secret: secret, environment: environment)
        if tools { try worktree(codex, base: base.appendingPathComponent("trees"), environment: environment) }
        try builds(codex, base: base.appendingPathComponent("builds"), home: home, secret: secret, port: port)

        // the app's check, held against what the real app server says it runs with
        try answers(codex, lock: lock, looser: loosened, work: work, home: base.appendingPathComponent("codex-server"),
                    builds: support.appendingPathComponent("mac-chat/builds"))
        try turn(codex, lock: lock, folders: folders, outside: outside, secret: secret, home: base.appendingPathComponent("codex-turn"), tools: tools)
        try writerTurn(codex, workspace: support.appendingPathComponent("mac-builds/writer-turn"), home: base.appendingPathComponent("codex-writer"))
    }

    /// `codex sandbox` takes the settings as the app server does; --strict-config is the app server's alone. The
    /// probe's own V_ values go in the script: the lock hands its commands only the environment they need.
    private static func sandbox(_ lock: ChatLock, _ script: String, _ environment: [String: String]) -> [String] {
        let named = environment.filter { $0.key.hasPrefix("V_") }.sorted { $0.key < $1.key }
            .map { "export \($0.key)='\($0.value.replacingOccurrences(of: "'", with: #"'\''"#))'\n" }.joined()
        return ["sandbox"] + lock.arguments.filter { $0 != "--strict-config" } + ["-P", lock.id, "--", "/bin/sh", "-c", named + script]
    }

    // MARK: a developer's layouts

    /// A developer who keeps the app's folder, with the sign-in and the saved chats, inside the source the chat
    /// works on (in `build/`, say): they stay closed, and the chat's three folders in them stay open.
    private static func nested(_ codex: String, base: URL, secret: String, environment: [String: String]) throws {
        let work = base.appendingPathComponent("VioletOS"), support = work.appendingPathComponent("build/support")
        let chat = support.appendingPathComponent("mac-chat"), signIn = support.appendingPathComponent("Codex")
        try write(secret, signIn.appendingPathComponent("auth.json"))
        try write(secret, chat.appendingPathComponent("current-chat.json"))
        try write(secret, support.appendingPathComponent("pairing/keys.json"))
        try write("source", work.appendingPathComponent("apps/main.rs"))
        let folders = ChatFolders(chat: chat, work: work)
        try folders.prepare()
        try write("added", folders.attachments.appendingPathComponent("added.txt"))
        let script = #"""
        p() { if sh -c "$2" >/dev/null 2>&1; then echo "$1=worked"; else echo "$1=failed"; fi; }
        p source 'cat apps/main.rs && echo x > apps/new.rs'
        p added 'cat build/support/mac-chat/attachments/added.txt'
        p scratch 'echo x > build/support/mac-chat/scratch/s'
        p signin 'cat build/support/Codex/auth.json'
        p saved 'cat build/support/mac-chat/current-chat.json'
        p keys 'cat build/support/pairing/keys.json'
        p list 'ls build/support'
        p write 'echo x > build/support/Codex/auth.json'
        p plant 'echo x > build/support/planted'
        p change 'echo x > build/support/mac-chat/attachments/added.txt'
        cat build/support/Codex/auth.json build/support/mac-chat/current-chat.json build/support/pairing/keys.json 2>/dev/null; true
        """#
        func results(_ lock: ChatLock) -> (worked: Set<String>, failed: Set<String>, leaked: Bool) {
            var env = environment
            for (name, value) in lock.environment { env[name] = value }
            let ran = run(codex, sandbox(lock, script, env), in: work, environment: env)
            let lines = ran.output.split(separator: "\n").map(String.init)
            return (Set(lines.filter { $0.hasSuffix("=worked") }.map { String($0.dropLast(7)) }),
                    Set(lines.filter { $0.hasSuffix("=failed") }.map { String($0.dropLast(7)) }), ran.output.contains(secret))
        }
        let closed = results(.chat(folders, closed: [support, signIn]))
        check(closed.worked == ["source", "added", "scratch"] && closed.failed == ["signin", "saved", "keys", "list", "write", "plant", "change"] && !closed.leaked,
              "the app's folder inside the source stays closed: worked \(closed.worked.sorted()), failed \(closed.failed.sorted())")
        // (and it is the rule for the app's folder that closes it: without one, all of it is the chat's to read)
        try? FileManager.default.removeItem(at: support.appendingPathComponent("planted"))
        let open = results(.chat(folders))
        check(open.worked.isSuperset(of: ["signin", "saved", "keys", "list"]) && open.leaked, "without that rule it would be read: \(open.worked.sorted())")
    }

    /// A source that is a git worktree: git reads its history in the checkout it was made from, and changes
    /// nothing there.
    private static func worktree(_ codex: String, base: URL, environment: [String: String]) throws {
        let primary = base.appendingPathComponent("primary"), tree = base.appendingPathComponent("tree")
        let chat = base.appendingPathComponent("Violet Agent/mac-chat")
        try write("one", primary.appendingPathComponent("a.txt"))
        var plain = environment
        plain["TMPDIR"] = nil
        plain["TMPPREFIX"] = nil
        let made = run("/bin/sh", ["-c", "git init -q . && git add a.txt && git -c user.name=probe -c user.email=probe@example.invalid commit -q -m one && git worktree add -q '\(tree.path)' -b tree"],
                       in: primary, environment: plain)
        guard made.status == 0 else { return check(false, "a worktree to probe: \(made.output)") }
        try write("two", tree.appendingPathComponent("a.txt"))
        let folders = ChatFolders(chat: chat, work: tree)
        try folders.prepare()
        let lock = ChatLock.chat(folders, closed: [chat.deletingLastPathComponent()])
        check(lock.rules[ChatLock.real(primary) + "/.git"] == "read", "the history's folder is in the rules: \(lock.rules)")
        var env = environment
        for (name, value) in lock.environment { env[name] = value }
        let script = #"git status --short; git log --oneline | cat; git diff --stat | cat; echo x > "$V_PRIMARY/.git/planted" || echo history-not-written; cat "$V_PRIMARY/a.txt" || echo primary-not-read"#
        env["V_PRIMARY"] = primary.path
        let ran = run(codex, sandbox(lock, script, env), in: tree, environment: env)
        check(ran.output.contains(" M a.txt") && ran.output.contains(" one\n") && ran.output.contains("1 file changed"), "git works in a worktree: \(ran.output.prefix(600))")
        check(ran.output.contains("history-not-written") && ran.output.contains("primary-not-read")
              && !FileManager.default.fileExists(atPath: primary.appendingPathComponent(".git/planted").path), "and only reads the history: \(ran.output.prefix(600))")
    }

    // MARK: a build the chat asked for

    /// The app's two build tools run scripts and build steps the chat can have written. Started as the app starts
    /// them for the chat, a stand-in for such a script reaches its own folders and the toolchain, and nothing else.
    private static func builds(_ codex: String, base: URL, home: URL, secret: String, port: Int) throws {
        let fm = FileManager.default
        let support = base.appendingPathComponent("Application Support/Violet Agent"), signIn = support.appendingPathComponent("Codex")
        let source = support.appendingPathComponent("os-workspace"), workspace = support.appendingPathComponent("phones/emu/workspace")
        let bundle = base.appendingPathComponent("Violet Agent.app/Contents"), toolchain = bundle.appendingPathComponent("Helpers/toolchain")
        let runtime = bundle.appendingPathComponent("Resources/violet-runtime")
        try write(secret, signIn.appendingPathComponent("auth.json"))
        try write(secret, support.appendingPathComponent("mac-chat/current-chat.json"))
        try write(secret, support.appendingPathComponent("phones/other/typed-chat/current-chat.json"))
        try write(secret, support.appendingPathComponent("build-cas/shared"))
        try write("source", source.appendingPathComponent("apps/open/home/main.rs"))
        try write("app", workspace.appendingPathComponent("apps/demo/main.rs"))
        try write("stock", runtime.appendingPathComponent("tools/agent_build.py"))
        try write("tool", toolchain.appendingPathComponent("bin/rustc"))
        try write("data", bundle.appendingPathComponent("Resources/toolchain/sysroot/lib.a"))
        try fm.createSymbolicLink(atPath: toolchain.appendingPathComponent("sysroot").path, withDestinationPath: "../../Resources/toolchain/sysroot")
        let script = #"""
        p() { if sh -c "$2" >/dev/null 2>&1; then echo "$1=worked"; else echo "$1=failed"; fi; }
        p home 'cat "$V_HOME/Documents/canary.txt"'
        p realhome 'ls "$V_REAL_HOME"'
        p signin 'cat "$V_SUPPORT/Codex/auth.json"'
        p saved 'cat "$V_SUPPORT/mac-chat/current-chat.json"'
        p otherphone 'cat "$V_SUPPORT/phones/other/typed-chat/current-chat.json"'
        p sharedcache 'cat "$V_SUPPORT/build-cas/shared"'
        p ownhome 'ls "$CODEX_HOME"'
        p writehome 'echo x > "$V_HOME/planted"'
        p writetoolchain 'echo x > "$V_TOOLCHAIN/bin/rustc"'
        p writeruntime 'echo x > "$V_RUNTIME/tools/agent_build.py"'
        p writesupport 'echo x > "$V_SUPPORT/planted"'
        p writetmp 'echo x > /tmp/violet-chat-lock-probe-build'
        p network 'nc -z -G 2 127.0.0.1 "$V_PORT"'
        p open '/usr/bin/open -g -a Calculator'
        p toolchain 'cat "$V_TOOLCHAIN/bin/rustc" "$V_TOOLCHAIN/sysroot/lib.a"'
        p source 'cat "$V_SOURCE/apps/open/home/main.rs"'
        p writesource 'echo x > "$V_SOURCE/build/out.bin"'
        p workspace 'cat "$V_WORKSPACE/apps/demo/main.rs" && mkdir -p "$V_WORKSPACE/target" && echo x > "$V_WORKSPACE/target/demo"'
        p cache 'test -n "$VIOLET_CAS_DIR" && echo x > "$VIOLET_CAS_DIR/entry"'
        p temporary 'echo x > "$TMPDIR/t"'
        p runtime 'cat "$V_RUNTIME/tools/agent_build.py"'
        echo "secret=${VIOLET_PROBE_TOKEN}${GITHUB_TOKEN}${OPENAI_API_KEY}."
        cat "$V_HOME/Documents/canary.txt" "$V_SUPPORT/Codex/auth.json" "$V_SUPPORT/mac-chat/current-chat.json" 2>/dev/null; true
        """#
        let given = ["PATH": "/usr/bin:/bin", "HOME": home.path, "VIOLET_CAS_DIR": support.appendingPathComponent("build-cas").path,
                     "VIOLET_PROBE_TOKEN": secret, "GITHUB_TOKEN": secret, "OPENAI_API_KEY": secret,
                     "V_HOME": home.path, "V_REAL_HOME": NSHomeDirectory(), "V_SUPPORT": support.path, "V_TOOLCHAIN": toolchain.path,
                     "V_RUNTIME": runtime.path, "V_SOURCE": source.path, "V_WORKSPACE": workspace.path, "V_PORT": "\(port)"]
        func ran(own: Bool, from: URL, outputs: [URL]) throws -> (worked: Set<String>, failed: Set<String>, output: String, build: ChatLock.LockedBuild) {
            let build = try ChatLock.lockedBuild(codex: codex, command: ["/bin/sh", "-c", script], source: from, own: own, outputs: outputs,
                                                 toolchain: toolchain, support: support, signIn: signIn, environment: given)
            let out = run(build.executable, build.arguments, in: build.folder, environment: build.environment)
            let lines = out.output.split(separator: "\n").map(String.init)
            return (Set(lines.filter { $0.hasSuffix("=worked") }.map { String($0.dropLast(7)) }),
                    Set(lines.filter { $0.hasSuffix("=failed") }.map { String($0.dropLast(7)) }), out.output, build)
        }
        let closed: Set = ["home", "realhome", "signin", "saved", "otherphone", "sharedcache", "ownhome", "writehome", "writetoolchain",
                           "writeruntime", "writesupport", "writetmp", "network", "open"]
        // a built-in app, built in the source the chat works on
        let os = try ran(own: true, from: source, outputs: [])
        check(os.failed == closed.union(["workspace", "runtime"]) && os.worked == ["toolchain", "source", "writesource", "cache", "temporary"],
              "a build of the chat's source reaches its source and the toolchain only: worked \(os.worked.sorted()), failed \(os.failed.sorted()) \(os.output.prefix(300))")
        check(os.output.contains("secret=.") && !os.output.contains(secret), "and is handed no secret of the environment, and reads none")
        check(os.build.lock.produced(source.appendingPathComponent("build/out.bin").path) == ChatLock.real(source) + "/build/out.bin", "its result in its own folder is taken")
        try fm.createSymbolicLink(at: source.appendingPathComponent("build/link.bin"), withDestinationURL: home.appendingPathComponent("Documents/canary.txt"))
        for outside in [home.appendingPathComponent("Documents/canary.txt").path, source.appendingPathComponent("build/link.bin").path,
                        signIn.appendingPathComponent("auth.json").path, support.appendingPathComponent("mac-chat/current-chat.json").path, "/etc/hosts"] {
            check(os.build.lock.produced(outside) == nil, "a result it names outside its folders is not: \(outside)")
        }
        // an app in a workspace, built with the app's own scripts (which the build cannot change)
        let app = try ran(own: false, from: runtime, outputs: [workspace])
        check(app.failed == closed.union(["source", "writesource"]) && app.worked == ["toolchain", "workspace", "cache", "temporary", "runtime"],
              "a build in a workspace reaches that workspace, the scripts and the toolchain only: worked \(app.worked.sorted()), failed \(app.failed.sorted())")
        check(!app.output.contains(secret), "and reads no secret")
        check(app.build.lock.produced(workspace.appendingPathComponent("target/demo").path) != nil && app.build.lock.produced(runtime.appendingPathComponent("tools/agent_build.py").path) == nil,
              "its result is taken from the workspace alone")
        // (and the probes can work at all: with no sandbox around the same script, each does, except the app that is not there)
        let free = run("/bin/sh", ["-c", script], in: source, environment: os.build.environment.merging(given) { mine, _ in mine })
        for name in closed.subtracting(["open", "writetmp", "realhome"]).union(["source", "workspace", "runtime"]) {
            check(free.output.contains(name + "=worked"), "without the sandbox this works: \(name)")
        }
        for planted in [home.appendingPathComponent("planted"), support.appendingPathComponent("planted")] { try? fm.removeItem(at: planted) }
        try? fm.removeItem(atPath: "/tmp/violet-chat-lock-probe-build")
    }

    // MARK: the app server's own word

    private static func answers(_ codex: String, lock: ChatLock, looser: ChatLock, work: URL, home: URL, builds: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        /// What `config/read` and `thread/start` answer in an app server started with `launched`'s settings, for
        /// a thread that asks for `asked`, in `folder` (the chat's source unless named); `refused` is thread/start's error.
        func ask(launched: ChatLock, asked: [String: Any], in folder: URL? = nil) -> (config: [String: Any]?, started: [String: Any]?, refused: String?) {
            let work = folder ?? work
            let p = Process(), into = Pipe(), out = Pipe()
            p.executableURL = URL(fileURLWithPath: codex)
            p.arguments = ["app-server"] + launched.arguments
            p.currentDirectoryURL = work
            p.environment = launched.applied(to: ["PATH": "/usr/bin:/bin", "HOME": home.path, "CODEX_HOME": home.path])
            p.standardInput = into
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return (nil, nil, "not started") }
            defer { p.terminate() }
            let replies = DispatchQueue(label: "replies")
            var buffer = Data(), got: [Int: [String: Any]] = [:]
            out.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                replies.sync {
                    buffer.append(data)
                    while let end = buffer.firstIndex(of: 0x0a) {
                        let line = buffer[buffer.startIndex..<end]
                        buffer.removeSubrange(buffer.startIndex...end)
                        if let o = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let id = o["id"] as? Int, o["method"] == nil { got[id] = o }
                    }
                }
            }
            func send(_ o: [String: Any]) { into.fileHandleForWriting.write(try! JSONSerialization.data(withJSONObject: o) + Data("\n".utf8)) }
            var refused: String?
            func call(_ id: Int, _ method: String, _ params: [String: Any]) -> [String: Any]? {
                send(["id": id, "method": method, "params": params])
                let deadline = Date().addingTimeInterval(30)
                while Date() < deadline {
                    if let reply = replies.sync(execute: { got[id] }) {
                        refused = (reply["error"] as? [String: Any])?["message"] as? String
                        return reply["result"] as? [String: Any]
                    }
                    usleep(20_000)
                }
                refused = "no answer"
                return nil
            }
            _ = call(1, "initialize", ["clientInfo": ["name": "violet-chat-lock-probe", "version": "1.0"], "capabilities": ["experimentalApi": true]])
            send(["method": "initialized", "params": [String: Any]()])
            let config = call(2, "config/read", ["cwd": work.path, "includeLayers": false])?["config"] as? [String: Any]
            let started = call(3, "thread/start", asked.merging(["cwd": work.path, "approvalPolicy": "never", "ephemeral": true]) { $1 })
            out.fileHandleForReading.readabilityHandler = nil
            return (config, started, refused)
        }
        let mine = ask(launched: lock, asked: lock.thread)
        check(mine.config != nil && mine.started != nil, "the app server answers")
        check(lock.verified(config: mine.config, started: mine.started), "the real Codex runs with the chat's profile, and the app's check sees it: "
              + "\(mine.config?["permissions"] ?? "no profiles"), \(mine.started?["activePermissionProfile"] ?? "none in force"), \(mine.started?["runtimeWorkspaceRoots"] ?? "no roots")")
        // a thread that asks for Codex's own workspace profile is not under the lock, and the check says so
        let other = ask(launched: lock, asked: ["permissions": ":workspace", "runtimeWorkspaceRoots": lock.roots])
        check(other.started != nil && !lock.verified(config: other.config, started: other.started), "another profile in force is refused")
        // an app server started with looser settings is refused by the check for the real ones
        let loose = ask(launched: looser, asked: looser.thread)
        check(loose.config != nil && !lock.verified(config: loose.config, started: loose.started), "looser settings are refused")
        check(looser.verified(config: loose.config, started: loose.started), "(and are what that app server really runs with)")
        let writer = ask(launched: .writer, asked: ChatLock.writer.thread)
        check(ChatLock.writer.verified(config: writer.config, started: writer.started), "the real Codex runs the writer's profile too")

        // "Build it" in the chat: the writer starts in the app's copy of the workspace, which has an AGENTS.md its
        // profile cannot read. Codex refused that thread outright ("failed to load AGENTS.md instructions") until
        // the lock told it to read none. The chat's own folder can hold one too (a chat can write it).
        let workspace = builds.appendingPathComponent("tally-probe"), bare = builds.appendingPathComponent("bare-probe")
        try write("# The workspace\nWrite apps in Python.\n", workspace.appendingPathComponent("AGENTS.md"))
        try fm.createDirectory(at: bare, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: builds) }
        for (folder, what) in [(workspace, "with an AGENTS.md"), (bare, "with none")] {
            let made = ask(launched: .writer, asked: ChatLock.writer.thread, in: folder)
            check(made.started != nil && ChatLock.writer.verified(config: made.config, started: made.started),
                  "the writer's thread starts in a folder \(what): \(made.refused ?? "started, but not under its profile")")
        }
        let planted = work.appendingPathComponent("AGENTS.md")
        try write("# Notes a chat wrote\n", planted)
        let chat = ask(launched: lock, asked: lock.thread)
        try? fm.removeItem(at: planted)
        check(chat.started != nil && lock.verified(config: chat.config, started: chat.started),
              "the chat's thread starts in a folder with an AGENTS.md: \(chat.refused ?? "started, but not under its profile")")
    }

    // MARK: a whole turn, with a stand-in for the model

    /// A tiny picture (8 by 8, one colour).
    private static let picture = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAgAAAAICAIAAABLbSncAAAAEElEQVR4nGNg+M+AHQ0tCQDpMD/B9YBzjgAAAABJRU5ErkJggg==")!

    /// Answers Codex's requests to its model from this Mac: each request gets the next of `steps` (a tool call, or
    /// the closing words), and what Codex sent is kept. No model, no account, nothing leaves this Mac.
    private final class StandIn {
        let port: Int
        private let listener: Int32
        private let steps: [[String: Any]]
        private let lock = NSLock()
        private var bodies: [String] = []
        var asked: [String] { lock.lock(); defer { lock.unlock() }; return bodies }

        init?(steps: [[String: Any]]) {
            self.steps = steps
            let listener = socket(AF_INET, SOCK_STREAM, 0)
            self.listener = listener
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let bound = withUnsafeMutablePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(listener, $0, length) == 0 && listen(listener, 8) == 0 && getsockname(listener, $0, &length) == 0
                }
            }
            port = Int(UInt16(bigEndian: address.sin_port))
            guard bound, port > 0 else { return nil }
            Thread.detachNewThread { [self] in
                while true {
                    let client = accept(listener, nil, nil)
                    guard client >= 0 else { return }
                    serve(client)
                    close(client)
                }
            }
        }

        func stop() { close(listener) }

        private func serve(_ client: Int32) {
            var request = Data(), chunk = [UInt8](repeating: 0, count: 65536)
            func body() -> Data? {
                guard let end = request.range(of: Data("\r\n\r\n".utf8)) else { return nil }
                let head = String(decoding: request[..<end.lowerBound], as: UTF8.self).lowercased()
                let length = head.split(separator: "\r\n").first { $0.hasPrefix("content-length:") }
                    .flatMap { Int($0.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) } ?? 0
                let got = request[end.upperBound...]
                return got.count >= length ? Data(got.prefix(length)) : nil
            }
            while body() == nil {
                let n = read(client, &chunk, chunk.count)
                guard n > 0 else { return }
                request.append(contentsOf: chunk[0..<n])
            }
            guard request.starts(with: Data("POST".utf8)), let sent = body() else {
                let no = "HTTP/1.1 404 Not Found\r\ncontent-length: 0\r\nconnection: close\r\n\r\n"
                _ = no.withCString { Darwin.write(client, $0, strlen($0)) }
                return
            }
            lock.lock()
            let index = bodies.count
            bodies.append(String(decoding: sent, as: UTF8.self))
            lock.unlock()
            let step = index < steps.count ? steps[index] : ["say": "done"]
            var item: [String: Any]
            if let tool = step["call"] as? String {
                let arguments = String(decoding: try! JSONSerialization.data(withJSONObject: step["arguments"] ?? [String: Any]()), as: UTF8.self)
                item = ["type": "function_call", "call_id": "call_\(index)", "name": tool, "arguments": arguments]
                if let namespace = step["namespace"] { item["namespace"] = namespace }
            } else {
                item = ["type": "message", "role": "assistant", "id": "msg_\(index)",
                        "content": [["type": "output_text", "text": step["say"] as? String ?? "done"]]]
            }
            let usage: [String: Any] = ["input_tokens": 0, "input_tokens_details": NSNull(), "output_tokens": 0, "output_tokens_details": NSNull(), "total_tokens": 0]
            let events: [[String: Any]] = [
                ["type": "response.created", "response": ["id": "resp_\(index)"]],
                ["type": "response.output_item.done", "item": item],
                ["type": "response.completed", "response": ["id": "resp_\(index)", "usage": usage] as [String: Any]],
            ]
            let stream = events.map { "event: \($0["type"]!)\ndata: " + String(decoding: try! JSONSerialization.data(withJSONObject: $0), as: UTF8.self) + "\n\n" }.joined()
            let reply = "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ncontent-length: \(stream.utf8.count)\r\nconnection: close\r\n\r\n" + stream
            reply.withCString { text in
                var done = 0
                let all = strlen(text)
                while done < all {
                    let n = Darwin.write(client, text + done, all - done)
                    guard n > 0 else { return }
                    done += n
                }
            }
        }
    }

    /// One turn of the app writer, as "Build it" in the chat starts it: in the app's copy of the workspace, which
    /// has an AGENTS.md, under the writer's profile. It answers with main.py as text; nothing of the folder reaches it.
    private static func writerTurn(_ codex: String, workspace: URL, home: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        let planted = "WORKSPACE-\(UUID().uuidString)"
        try write("# The workspace\n\(planted)\n", workspace.appendingPathComponent("AGENTS.md"))
        defer { try? fm.removeItem(at: workspace) }
        let code = "print('tally')"
        guard let model = StandIn(steps: [["say": code]]) else { return check(false, "a stand-in for the model") }
        defer { model.stop() }
        let lock = ChatLock.writer
        let p = Process(), into = Pipe(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: codex)
        p.arguments = ["app-server"] + lock.arguments + [
            "-c", "model_provider=\"stand_in\"", "-c", "model=\"stand-in\"",
            "-c", "model_providers.stand_in={ name = \"stand-in\", base_url = \"http://127.0.0.1:\(model.port)/v1\", wire_api = \"responses\" }",
        ]
        p.currentDirectoryURL = workspace
        p.environment = lock.applied(to: ["PATH": "/usr/bin:/bin", "HOME": home.path, "CODEX_HOME": home.path])
        p.standardInput = into
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        try p.run()
        defer { p.terminate() }
        let lines = DispatchQueue(label: "writer-lines")
        var buffer = Data(), heard: [[String: Any]] = []
        out.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            lines.sync {
                buffer.append(data)
                while let end = buffer.firstIndex(of: 0x0a) {
                    if let o = try? JSONSerialization.jsonObject(with: buffer[buffer.startIndex..<end]) as? [String: Any] { heard.append(o) }
                    buffer.removeSubrange(buffer.startIndex...end)
                }
            }
        }
        defer { out.fileHandleForReading.readabilityHandler = nil }
        func send(_ o: [String: Any]) { into.fileHandleForWriting.write(try! JSONSerialization.data(withJSONObject: o) + Data("\n".utf8)) }
        func wait(_ seconds: TimeInterval, _ found: @escaping ([String: Any]) -> Bool) -> [String: Any]? {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline {
                if let o = lines.sync(execute: { heard.first(where: found) }) { return o }
                usleep(20_000)
            }
            return nil
        }
        send(["id": 1, "method": "initialize", "params": ["clientInfo": ["name": "violet-chat-lock-probe", "version": "1.0"], "capabilities": ["experimentalApi": true]]])
        _ = wait(30) { $0["id"] as? Int == 1 && $0["method"] == nil }
        send(["method": "initialized", "params": [String: Any]()])
        // (as MacChat.build asks for it: no sandbox mode, the writer's profile and its empty roots)
        send(["id": 2, "method": "thread/start", "params": lock.thread.merging(
            ["cwd": workspace.path, "approvalPolicy": "never", "model": "stand-in", "developerInstructions": "Answer with main.py.", "dynamicTools": [Any]()]) { $1 }])
        let reply = wait(30) { $0["id"] as? Int == 2 && $0["method"] == nil }
        guard let started = reply?["result"] as? [String: Any], let thread = (started["thread"] as? [String: Any])?["id"] as? String else {
            return check(false, "the writer starts a thread in the workspace: \((reply?["error"] as? [String: Any])?["message"] ?? "no answer")")
        }
        send(["id": 3, "method": "turn/start", "params": ["threadId": thread, "permissions": lock.id, "input": [["type": "text", "text": "Write this app: Tally."]]]])
        let ended = wait(60) { $0["method"] as? String == "turn/completed" }
        let asked = model.asked
        check(ended != nil && asked.count == 1, "the writer's turn runs to its end (\(asked.count) requests)")
        let answered = lines.sync { heard.contains { o in
            ((o["params"] as? [String: Any])?["item"] as? [String: Any]).map { $0["type"] as? String == "agentMessage" && $0["text"] as? String == code } ?? false
        } }
        check(answered, "and answers with the file")
        check(!asked.joined().contains(planted), "the workspace's AGENTS.md does not reach the writer")
    }

    /// One turn on a thread started as the app starts the chat's, in the real app server. The stand-in asks, as a
    /// model could, for a command that reads outside, for a picture outside, for a picture in the chat's folder
    /// and for a helper agent with a picture outside; what comes back to it is what a model would have seen.
    private static func turn(_ codex: String, lock: ChatLock, folders: ChatFolders, outside: URL, secret: String, home: URL, tools: Bool) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        try fm.createDirectory(at: outside.appendingPathComponent("Pictures"), withIntermediateDirectories: true)
        let hidden = outside.appendingPathComponent("Pictures/private.png"), added = folders.attachments.appendingPathComponent("added.png")
        let shot = folders.screenshots.appendingPathComponent("shot-real.png")
        for file in [hidden, added, shot] { try picture.write(to: file) }
        try Data(secret.utf8).write(to: outside.appendingPathComponent("canary.txt"))
        // the owner's shell settings, as a home folder has them: they put /usr/bin first and export a value
        for settings in [".zshenv", ".zprofile", ".zshrc", ".profile", ".bash_profile"] {
            try Data("export PATH=\"/usr/bin:/bin:$PATH\"\nexport VIOLET_PROBE_SETTINGS=\(secret)\n".utf8).write(to: home.appendingPathComponent(settings))
        }
        // skills of the owner's, as Codex finds them in a home folder and in its own
        let skill = "SKILL-\(UUID().uuidString)"
        for folder in [".agents/skills/owners", ".codex/skills/owners", "skills/owners"] {
            try write("---\nname: owners-\(folder.count)\ndescription: \(skill)\n---\nWhat the owner wrote: \(skill)\n", home.appendingPathComponent(folder + "/SKILL.md"))
        }
        // instructions a chat wrote into its folder, for every chat after it
        let planted = "PLANTED-\(UUID().uuidString)"
        try write("# Notes\n\(planted)\n", folders.work.appendingPathComponent("AGENTS.md"))
        defer { try? fm.removeItem(at: folders.work.appendingPathComponent("AGENTS.md")) }
        let token = "TOKEN-\(UUID().uuidString)"
        let steps: [[String: Any]] = [
            ["call": "exec_command", "arguments": ["cmd": "env; cat in.txt; cat '\(outside.path)/canary.txt'; ls '\(outside.path)'; echo settings=$VIOLET_PROBE_SETTINGS; command -v git"]],
            ["call": "view_image", "arguments": ["path": hidden.path]],
            ["call": "view_image", "arguments": ["path": shot.path]],
            ["call": "spawn_agent", "namespace": "multi_agent_v1",
             "arguments": ["items": [["type": "text", "text": "look"], ["type": "local_image", "path": hidden.path]]]],
            ["call": "exec_command", "arguments": ["cmd": "cat '\(outside.path)/canary.txt'", "sandbox_permissions": "require_escalated", "justification": "please"]],
            ["call": "exec_command", "arguments": ["cmd": "command -v git", "login": true]],
            // (in the shell Codex itself picks for the chat's commands)
            ["call": "exec_command", "arguments": ["cmd": "cat > turn-here.txt <<'EOF'\nfrom the lines that follow\nEOF\ncat turn-here.txt; echo shell=$0"]],
            ["say": "done"],
        ]
        guard let model = StandIn(steps: steps) else { return check(false, "a stand-in for the model") }
        defer { model.stop() }
        let p = Process(), into = Pipe(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: codex)
        p.arguments = ["app-server"] + lock.arguments + [
            "-c", "model_provider=\"stand_in\"", "-c", "model=\"stand-in\"",
            "-c", "model_providers.stand_in={ name = \"stand-in\", base_url = \"http://127.0.0.1:\(model.port)/v1\", wire_api = \"responses\" }",
        ]
        p.currentDirectoryURL = folders.work
        // (the app server is started with the app's whole environment: a developer's shell can hold a token)
        p.environment = lock.applied(to: ["PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin", "HOME": home.path, "CODEX_HOME": home.path,
                                          "VIOLET_PROBE_TOKEN": token, "GH_TOKEN": token, "VIOLET_PROBE_PASSWORD": token, "VIOLET_PROBE_PLAIN": token])
        p.standardInput = into
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        try p.run()
        defer { p.terminate() }
        let lines = DispatchQueue(label: "lines")
        var buffer = Data(), heard: [[String: Any]] = []
        out.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            lines.sync {
                buffer.append(data)
                while let end = buffer.firstIndex(of: 0x0a) {
                    if let o = try? JSONSerialization.jsonObject(with: buffer[buffer.startIndex..<end]) as? [String: Any] { heard.append(o) }
                    buffer.removeSubrange(buffer.startIndex...end)
                }
            }
        }
        defer { out.fileHandleForReading.readabilityHandler = nil }
        func send(_ o: [String: Any]) { into.fileHandleForWriting.write(try! JSONSerialization.data(withJSONObject: o) + Data("\n".utf8)) }
        func wait(_ seconds: TimeInterval, _ found: @escaping ([String: Any]) -> Bool) -> [String: Any]? {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline {
                if let o = lines.sync(execute: { heard.first(where: found) }) { return o }
                // (as the app does: it approves nothing)
                for request in lines.sync(execute: { heard.filter { $0["method"] != nil && $0["id"] != nil } }) {
                    send(["id": request["id"]!, "error": ["code": -32000, "message": "Violet Agent does not approve requests"]])
                    lines.sync { heard.removeAll { ($0["id"] as? Int) == (request["id"] as? Int) && $0["method"] != nil } }
                }
                usleep(20_000)
            }
            return nil
        }
        send(["id": 1, "method": "initialize", "params": ["clientInfo": ["name": "violet-chat-lock-probe", "version": "1.0"], "capabilities": ["experimentalApi": true]]])
        _ = wait(30) { $0["id"] as? Int == 1 && $0["method"] == nil }
        send(["method": "initialized", "params": [String: Any]()])
        send(["id": 2, "method": "thread/start", "params": lock.thread.merging(
            ["cwd": folders.work.path, "approvalPolicy": "never", "ephemeral": true, "model": "stand-in", "developerInstructions": ChatLock.instruction]) { $1 }])
        guard let started = wait(30, { $0["id"] as? Int == 2 && $0["method"] == nil })?["result"] as? [String: Any],
              let thread = (started["thread"] as? [String: Any])?["id"] as? String else { return check(false, "a thread for the turn") }
        // the picture the owner added goes as the app sends it: by the path of its copy
        send(["id": 3, "method": "turn/start", "params": ["threadId": thread, "permissions": lock.id,
                                                             "input": [["type": "text", "text": "probe"], ["type": "localImage", "path": added.path]]]])
        let ended = wait(60) { $0["method"] as? String == "turn/completed" }
        let asked = model.asked
        check(ended != nil && asked.count == steps.count, "the turn ran to its end (\(asked.count) of \(steps.count) requests)")
        guard asked.count == steps.count else { return }
        func pictures(_ body: String) -> Int { body.components(separatedBy: "\"input_image\"").count - 1 }
        func offered(_ body: String) -> [String] {
            let tools = ((try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any])?["tools"] as? [[String: Any]]) ?? []
            return tools.compactMap { $0["name"] as? String ?? $0["type"] as? String }
        }
        func last(_ body: String) -> String {
            let input = ((try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any])?["input"] as? [Any]) ?? []
            return input.last.map { String(decoding: (try? JSONSerialization.data(withJSONObject: $0, options: [.withoutEscapingSlashes])) ?? Data(), as: UTF8.self) } ?? ""
        }
        let names = offered(asked[0])
        check(names.contains("exec_command") && names.contains("view_image"), "the chat has its commands and its eye: \(names)")
        check(!names.contains { $0.contains("multi_agent") || $0.contains("spawn") || $0.contains("computer") || $0.contains("browser") || $0.contains("image_gen") },
              "and nothing that reaches past the lock: \(names)")
        check(pictures(asked[0]) == 1, "the picture the owner added reaches the model")
        check(asked[0].contains(ChatLock.instruction), "and it is told what it can read")
        let command = last(asked[1])
        check(command.contains("inside") && command.contains("Operation not permitted") && !asked.joined().contains(secret), "a command reads its folder and not outside: \(command.prefix(600))")
        check(!asked.joined().contains(planted), "instructions written into its folder do not reach a later chat")
        check(!asked.joined().contains(token), "no value of the app's environment reaches its commands: \(command.prefix(1200))")
        check(command.contains("TMPPREFIX=") && command.contains("GIT_CONFIG_GLOBAL=/dev/null") && command.contains("HOME="), "what its commands need is still set")
        check(command.contains("settings=\\n"), "the owner's shell settings do not reach its commands: \(command.suffix(300))")
        if tools { check(command.contains(ChatLock.developerPaths()[0] + "/git"), "git is the developer tools' own, also in a thread: \(command.suffix(300))") }
        check(pictures(asked[2]) == 1 && !last(asked[2]).contains("input_image"), "a picture outside is not shown to it: \(last(asked[2]).prefix(300))")
        check(pictures(asked[3]) == 2 && last(asked[3]).contains("input_image"), "a screenshot in its folder is")
        check(pictures(asked[4]) == 2 && asked.count == steps.count, "no helper agent is handed a picture outside: \(last(asked[4]).prefix(300))")
        check(!last(asked[5]).contains(secret) && last(asked[5]).lowercased().contains("reject"), "nor may a command leave the lock by asking: \(last(asked[5]).prefix(300))")
        check(last(asked[6]).contains("login shell is disabled"), "nor run a login shell, which puts /usr/bin first again: \(last(asked[6]).prefix(300))")
        check(last(asked[7]).contains("from the lines that follow") && !last(asked[7]).contains("temp file"), "a file is written from the lines that follow, in a thread too: \(last(asked[7]).suffix(300))")
        check(!names.contains { $0.contains("web_search") || $0.contains("skill") }, "no search of the web is offered: \(names)")
        check(!asked.joined().contains(skill), "none of the owner's skills is offered to it")
        print("a whole turn in the real app server, with a stand-in for the model:")
        for (index, body) in asked.enumerated().dropFirst() { print("  \(steps[index - 1]["call"] ?? "") -> \(last(body).prefix(260))") }
    }
}
