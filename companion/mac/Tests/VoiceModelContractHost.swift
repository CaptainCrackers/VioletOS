// The model choice over the real wire: the app's own VoiceAgent starts the real voice server (host.py, conductor and
// Codex bridge, through tests/contract_worker.py), whose Codex is a fake that records every request. What is checked
// is what Codex was asked, and that the app's own parsers read what comes back.
import AppKit
import Foundation

enum AgentSetupTool {
    static let githubCLI = "/usr/bin/false"
    static func withoutChariot(_ environment: [String: String]) -> [String: String] { environment }
}

@main
enum VoiceModelContractHost {
    private static func fail(_ message: String, _ line: UInt) -> Never {
        fputs("FAIL (line \(line)): \(message)\n", stderr)
        if let log = try? String(contentsOf: home.appendingPathComponent("voice.log"), encoding: .utf8) { fputs(String(log.suffix(3000)), stderr) }
        try? FileManager.default.removeItem(at: home)
        exit(1)
    }
    private static func check(_ ok: Bool, _ message: String, line: UInt = #line) { if !ok { fail(message, line) } }
    private static func same<T: Equatable>(_ a: T, _ b: T, _ message: String, line: UInt = #line) {
        if a != b { fail("\(message) (expected \(b), got \(a))", line) }
    }
    private static func wait(_ what: String, line: UInt = #line, _ ready: () -> Bool) {
        let deadline = Date().addingTimeInterval(30)
        while !ready(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        check(ready(), what, line: line)
    }

    private static let home = FileManager.default.temporaryDirectory.appendingPathComponent("violet-voice-contract-\(UUID().uuidString)")
    private static let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    private static let sol = ModelRoute(model: "gpt-6.2-sol", effort: "high")
    private static let astra = ModelRoute(model: "gpt-6.2-astra", effort: "low")
    private static let bare = ModelRoute(model: "gpt-bare", effort: nil)

    private static func run(_ arguments: [String]) -> String? {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = arguments
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let said = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return p.terminationStatus == 0 ? said.trimmingCharacters(in: .whitespacesAndNewlines) : nil
    }

    /// What a failing voice server makes the app say, with no process: the events and the exit are fed in.
    /// The owner reads one plain sentence; a status code or the system's error goes to the diagnostic only.
    private static func speechFailures() throws {
        let dir = home.appendingPathComponent("failures")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func log(_ name: String, _ text: String) throws -> URL {
            let url = dir.appendingPathComponent(name)
            try Data(text.utf8).write(to: url)
            return url
        }
        final class Heard {
            var failed: [String] = [], bus: [[String: Any]] = [], diagnostics: [String] = []
            let agent = VoiceAgent()
            init() {
                agent.onFailed = { [unowned self] in failed.append($0) }
                agent.onBus = { [unowned self] in bus.append($0) }
                agent.onDiagnostic = { [unowned self] in diagnostics.append($0) }
            }
            func error(_ message: String, code: String? = "startup_failed") {
                var m: [String: Any] = ["kind": "error", "message": message]
                if let code { m["code"] = code }
                agent.event(["ev": "bus", "msg": m])
            }
        }
        let oldMemoryLine = "warning: allocator reported out of memory once, an hour ago\n"

        // While starting, a memory failure is said once, and the event goes no further: nothing can replace the sentence.
        var h = Heard()
        h.error("The voice models ran out of memory.")
        h.error("The voice models ran out of memory.")
        same(h.failed, ["Speech ran out of memory."], "said once")
        check(h.bus.isEmpty, "and not forwarded, so no general message overwrites it")
        h.agent.ended(status: 1)
        same(h.failed, ["Speech ran out of memory."], "the exit after it adds nothing")
        same(h.diagnostics.last, "voice server stopped (status 1)", "the status code is for the log")

        // Another error is judged by its own words. An old line in the log is not evidence about it.
        h = Heard()
        h.agent.voiceLog = try log("voice.log", oldMemoryLine)
        h.agent.daemonLog = try log("speech-models.log", oldMemoryLine)
        h.error("The voice models could not start. Try again.")
        check(h.failed.isEmpty, "no memory failure is made of it")
        same(h.bus.count, 1, "it is forwarded")
        same(h.bus.first?["code"] as? String, "startup_failed", "as it came")

        // Once ready, an error that mentions memory is an ordinary failed turn: nothing is torn down.
        h = Heard()
        h.agent.voiceLog = try log("voice.log", oldMemoryLine)
        h.agent.event(["ev": "bus", "msg": ["kind": "ready", "seconds": 1]])
        // (the words are ones that count as memory evidence before ready, or this would test nothing)
        let turnError = "tts: RuntimeError: Metal: Insufficient Memory (out of memory)"
        check(LocalModelFailure.speechMemoryEvidence(turnError), "the turn error reads as a memory failure")
        h.error(turnError, code: nil)
        check(h.failed.isEmpty, "a ready agent does not fail on a turn error")
        check(h.agent.ready, "and stays ready")
        same(h.bus.compactMap { $0["kind"] as? String }, ["ready", "error"], "the error is forwarded")

        // The exit reads the logs, once. The voice server's own log:
        h = Heard()
        h.agent.voiceLog = try log("voice.log", "Traceback (most recent call last):\nRuntimeError: std::bad_alloc: out of memory\n")
        h.agent.ended(status: 1)
        same(h.failed, ["Speech ran out of memory."], "memory, from voice.log")
        // The speech daemon's log, from where this start began: it is where a model that ran out of memory says so.
        let before = "libc++abi: [METAL] Insufficient Memory (kIOGPUCommandBufferCallbackErrorOutOfMemory)\n"
        h = Heard()
        h.agent.voiceLog = try log("voice.log", "ConnectionResetError: [Errno 54] Connection reset by peer\n")
        h.agent.daemonLog = try log("speech-models.log", before + "loaded\n" + before)
        h.agent.daemonLogStart = UInt64(before.utf8.count)
        h.agent.ended(status: 1)
        same(h.failed, ["Speech ran out of memory."], "memory, from the daemon's log")
        // What the daemon said before this start is not about this start.
        h = Heard()
        h.agent.voiceLog = try log("voice.log", "ConnectionResetError: [Errno 54] Connection reset by peer\n")
        h.agent.daemonLog = try log("speech-models.log", before + "loaded\n")
        h.agent.daemonLogStart = UInt64(before.utf8.count)
        h.agent.ended(status: 9)
        same(h.failed, ["Speech stopped unexpectedly. Try starting it again."], "an exit with no evidence")
        same(h.diagnostics, ["voice server stopped (status 9)"], "its status is logged")
        // Inkling's memory failure, which the voice server also logs, is not Speech's.
        h = Heard()
        h.agent.voiceLog = try log("voice.log", "[violet] Inkling unavailable (out_of_memory): Inkling ran out of GPU memory (Metal: Insufficient Memory).\n")
        h.agent.ended(status: 0)
        same(h.failed, ["Speech stopped unexpectedly. Try starting it again."], "Inkling's line is not evidence")
        // Only the end of a long log is read.
        same(VoiceAgent.tail(of: try log("long.log", String(repeating: "x", count: 70_000) + "end")).utf8.count, 65536, "the last 64 KB")
        same(VoiceAgent.tail(of: dir.appendingPathComponent("missing.log")), "", "a missing log")

        for sentence in [VoiceAgent.ranOutOfMemory, VoiceAgent.stoppedUnexpectedly, VoiceAgent.couldNotStart] {
            check(LocalModelFailure.isPlainSentence(sentence), "plain words: \(sentence)")
            for word in ["status", "log", "server", "Error"] { check(!sentence.contains(word), "\(word) in \(sentence)") }
        }
    }

    static func main() throws {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try speechFailures()
        guard let node = run(["node", "-p", "process.execPath"]), let python = run(["python3", "-c", "import sys; print(sys.executable)"]) else {
            print("VoiceModelContractHost: skipped (needs node and python3)")
            return
        }
        signal(SIGPIPE, SIG_IGN)
        let tests = repo.appendingPathComponent("companion/mac/voice/violet_voice/tests").path
        func program(_ path: String, _ body: String) throws -> URL {
            let url = home.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("#!/bin/sh\n\(body)\n".utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return url
        }
        // the voice environment: the shared speech process only waits, host.py is the contract worker
        _ = try program("env/bin/python", "if [ \"$1\" = -m ]; then exec cat; fi\nshift\nexec '\(python)' '\(tests)/contract_worker.py' \"$@\"")
        let codex = try program("codex", "exec '\(python)' '\(tests)/fake_codex_voice.py' \"$@\"")
        setenv("VOICE_ENV", home.appendingPathComponent("env").path, 1)
        setenv("VIOLET_NODE_BIN", node, 1)
        setenv("FAKE_CODEX_DIR", home.path, 1)
        let login = CodexLogin(home: home.appendingPathComponent("codex-home"), binary: codex.path)
        defer { try? FileManager.default.removeItem(at: home) }

        try chatGPT(login)
        try violetFirst(login)
        print("VoiceModelContractHost: ok")
    }

    // MARK: what Codex has and was asked

    private static func state(turns: [[String: Any]], account: String = "ada") throws {
        func model(_ id: String, _ efforts: [String], _ tiers: [String], _ normal: String) -> [String: Any] {
            ["id": id, "model": id, "hidden": false, "isDefault": id == "gpt-6.2-sol", "defaultReasoningEffort": normal,
             "supportedReasoningEfforts": efforts.map { ["reasoningEffort": $0] }, "serviceTiers": tiers.map { ["id": $0] },
             "inputModalities": ["text", "image"]]
        }
        let files = [":root": "deny", ":minimal": "read", ":tmpdir": "deny", ":slash_tmp": "deny", "/private/var/tmp": "deny"]
        let o: [String: Any] = [
            "account": ["account": ["type": "chatgpt", "email": "\(account)@example.invalid"], "workspaceRouting": NSNull()] as [String: Any],
            "pages": [[model("gpt-6.1-terra", ["medium"], ["priority"], "medium"), model("gpt-6.2-sol", ["medium", "high"], ["priority"], "medium")],
                      [model("gpt-6.2-astra", ["low", "high"], [], "high"), model("gpt-bare", [], [], "none")]],
            "config": ["default_permissions": "violet_voice",
                       "permissions": ["violet_voice": ["filesystem": files, "network": ["enabled": false]] as [String: Any]]] as [String: Any],
            "turns": turns,
        ]
        try JSONSerialization.data(withJSONObject: o).write(to: home.appendingPathComponent("state.json"), options: .atomic)
    }

    /// model, level and speed of every turn/start so far, in order
    private static func turns() -> [[String?]] {
        let log = (try? String(contentsOf: home.appendingPathComponent("calls.jsonl"), encoding: .utf8)) ?? ""
        return log.split(separator: "\n").compactMap { line in
            guard let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], o["method"] as? String == "turn/start",
                  let p = o["params"] as? [String: Any] else { return nil }
            return [p["model"] as? String, p["effort"] as? String, p["serviceTierForTurn"] as? String]
        }
    }

    // MARK: the app's side

    private final class Bench {
        let agent = VoiceAgent()
        var bus: [[String: Any]] = []
        init(_ login: CodexLogin, _ kind: AgentBackendKind, _ route: ModelRoute?) {
            agent.onBus = { self.bus.append($0) }
            // as AgentModel starts a worker: the choice, then the conversation, then the phone
            check(agent.start(repo: repo, workspace: home, profile: home.appendingPathComponent("profile"), name: "Violet", voice: nil,
                              log: home.appendingPathComponent("voice.log"), login: login, assistant: kind, nanoPort: 1,
                              accountSince: Date()), "the server starts")
            if let route { agent.setChatModel(route) }
            agent.setConversation([["user": true, "text": "Before."]])
            agent.phone(online: true)
            wait("the server is ready") { !self.all("ready").isEmpty }
        }
        func all(_ kind: String) -> [[String: Any]] { bus.filter { $0["kind"] as? String == kind } }
        /// Does something, and gives the events up to the end of the turn it starts.
        func turn(_ what: String, line: UInt = #line, _ go: () -> Void) -> [[String: Any]] {
            let from = bus.count
            go()
            wait("\(what) ends", line: line) { self.bus.dropFirst(from).contains { $0["kind"] as? String == "assistant_turn" } }
            return Array(bus.dropFirst(from))
        }
    }
    private static func one(_ events: [[String: Any]], _ kind: String) -> [String: Any] { events.last { $0["kind"] as? String == kind } ?? [:] }

    private static func chatGPT(_ login: CodexLogin) throws {
        // each Codex process counts its own turns: the conversation's, then again from the first for the phone task
        try state(turns: [["reroute": "gpt-6.1-terra", "configured": "gpt-6.2-sol"], [:],
                          ["tool": ["tool": "phone_task", "arguments": ["app": "Maps", "goal": "find lunch"]]],
                          ["error": "usageLimitExceeded", "text": "Half an answer"]])
        var b = Bench(login, .codex, sol)
        let ack = b.all("chat_model").first ?? [:]
        same(ack["seq"] as? Int, b.agent.chatModelSeq, "the worker says it has the choice")
        same(ModelRoute(json: ack), sol, "which it was given before the conversation")
        check((b.bus.firstIndex { $0["kind"] as? String == "chat_model" } ?? .max) < (b.bus.firstIndex { $0["kind"] as? String == "ready" } ?? 0),
              "and before it was ready")

        // typed on the Mac
        var got = b.turn("a message typed on the Mac") { b.agent.text("one", origin: .macText) }
        same(turns().last, ["gpt-6.2-sol", "high", "priority"], "Codex is asked for the choice")
        same(one(got, "user_turn")["origin"] as? String, TurnOrigin.macText.rawValue, "told where it was typed")
        same(ModelRoute(json: one(got, "model_route")), sol, "the route is read back")
        same(one(got, "model_route")["rerouted"] as? String, "gpt-6.1-terra", "and the model OpenAI moved it to")
        same(one(got, "model_route")["configured"] as? String, "gpt-6.2-sol", "apart from the one it accepted")

        // typed on the phone, on a model without levels
        b.agent.setChatModel(bare)
        b.agent.setChatModel(bare)
        got = b.turn("a message typed on the phone") { b.agent.text("two", origin: .phoneText) }
        same(b.agent.chatModelSeq, 2, "the same choice is sent once")
        same(one(b.bus, "chat_model")["seq"] as? Int, 2, "and acknowledged")
        same(ModelRoute(json: one(b.bus, "chat_model")), bare, "with no level")
        same(turns().last, ["gpt-bare", "none", "default"], "Codex is told the model's own level, not the last turn's")
        same(ModelRoute(json: one(got, "model_route")), bare, "which the app still reads as none")
        check(one(got, "model_route")["rerouted"] is NSNull, "nothing was moved")

        // spoken, and the phone task it starts
        b.agent.setChatModel(sol)
        got = b.turn("a spoken message") { b.agent.feed(Data(repeating: 1, count: 640)) }
        wait("its phone task is asked") { turns().count == 4 }
        same(turns().suffix(2), [["gpt-6.2-sol", "high", "priority"], ["gpt-6.2-sol", "high", "priority"]], "both on the choice")
        same(one(got, "user_turn")["text"] as? String, "spoken words", "it was the spoken turn")
        // the fake reports no outcome, so it counts as failed; the owner is told with a turn of its own
        func told() -> [String: Any]? { b.all("assistant_turn").first { ($0["text"] as? String)?.contains("No verified task outcome") == true } }
        wait("the phone task's end is told") { told() != nil }
        check((told()?["text"] as? String)?.contains("GPT-6.1 Terra instead of GPT-6.2 Sol") == true, "with the model that answered it")

        // a turn that fails
        b.agent.setChatModel(astra)
        got = b.turn("a turn over the limit") { b.agent.text("three", origin: .macText) }
        let limit = VoiceTurnFailure(bus: one(got, "error"))
        same(limit?.why, .usageLimit, "why it failed")
        same(limit?.route, astra, "what it was asked with")
        same(limit?.phoneTask, false, "it was the reply")
        same(ModelChoices.version(limit?.client), "0.169.0", "which Codex refused it")
        same(VoiceTurnFailure.words(one(got, "assistant_turn")), "Half an answer", "the words before it failed, without the server's sentence")

        // a refusal before any turn
        try state(turns: [[:]])
        let before = turns().count
        b.agent.setChatModel(ModelRoute(model: "gpt-6.2-astra", effort: "max"))
        got = b.turn("a level the model does not have") { b.agent.text("four", origin: .macText) }
        let level = VoiceTurnFailure(bus: one(got, "error"))
        same(level?.why, .effortUnavailable, "refused")
        same(level?.route, ModelRoute(model: "gpt-6.2-astra", effort: "max"), "for that level, which the menu then marks")
        same(VoiceTurnFailure.words(one(got, "assistant_turn")), "", "nothing was answered")
        b.agent.setChatModel(sol)
        try state(turns: [[:]], account: "bob")
        got = b.turn("another account") { b.agent.text("five", origin: .macText) }
        same(VoiceTurnFailure(bus: one(got, "error"))?.why, .accountChanged, "the chat does not go on under another account")
        same(turns().count, before, "nothing was asked")
        // a new chat begins under it, in the same worker
        b.agent.setConversation([])
        _ = b.turn("a new chat") { b.agent.text("six", origin: .macText) }
        same(turns().last, ["gpt-6.2-sol", "high", "priority"], "which answers")
        b.agent.terminate()

        // another worker: told before its first message
        b = Bench(login, .codex, astra)
        _ = b.turn("the first message of a new worker") { b.agent.text("seven", origin: .macText) }
        same(turns().last, ["gpt-6.2-astra", "low", "default"], "it has the choice at once")
        b.agent.terminate()
    }

    /// Violet on this Mac asks GPT-6.1 Terra when it needs to, whatever is chosen for ChatGPT.
    private static func violetFirst(_ login: CodexLogin) throws {
        try state(turns: [[:], ["error": "serverOverloaded"]])
        let b = Bench(login, .local, sol)
        var got = b.turn("a question handed over") { b.agent.text("hard question", origin: .macText) }
        same(turns().last, ["gpt-6.1-terra", "medium", "priority"], "on its own model")
        check(b.all("chat_model").isEmpty, "the choice is not taken")
        same(ModelRoute(json: one(got, "model_route"))?.model, "gpt-6.1-terra", "and it is said")
        got = b.turn("one that fails") { b.agent.text("another", origin: .macText) }
        same(VoiceTurnFailure(bus: one(got, "error"))?.route, ModelRoute(model: "gpt-6.1-terra", effort: nil), "its failure names Terra, not the choice")
        b.agent.terminate()
    }
}
