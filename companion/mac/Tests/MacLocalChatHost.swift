// The chat with no phone, answered by Inkling on this Mac (VioletAgent/MacLocalChat.swift), against a made-up
// Inkling server on a loopback port: a streamed reply, Stop in the middle, no server, out of memory, a server that
// goes away, a busy one, and a chat too long to send whole. No model, no account, no phone. Run by `make test-unit`.
// The made-up server is Tests/FakeInklingServer.swift; MacChatHost uses it too, for the chat that keeps the words.
import Foundation

var failures = 0
func check(_ ok: @autoclosure () -> Bool, _ what: String, line: Int = #line) {
    if !ok() { failures += 1; print("FAIL (line \(line)): \(what)") }
}
func wait(_ what: String, seconds: TimeInterval = 10, line: Int = #line, _ ready: () -> Bool) {
    let end = Date().addingTimeInterval(seconds)
    while !ready(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
    check(ready(), "waited for: " + what, line: line)
}

/// One reply asked of the made-up server, and everything it reported.
final class Asked {
    var shown: [String] = []
    var result: Result<String, LocalChatRequest.Failure>?
    var request: LocalChatRequest!
    init(port: Int, turns: [LocalChatHistory.Turn] = [.init(user: true, text: "Hello")], budget: Int = LocalChatHistory.budget, warmingVoice: @escaping () -> Bool = { false }) {
        request = LocalChatRequest(port: port, model: "flint", system: "Be Violet.", turns: turns, budget: budget, warmingVoice: warmingVoice,
                                   onDelta: { [unowned self] in self.shown.append($0) },
                                   onEnd: { [unowned self] in self.result = $0 })
        request.start()
    }
    var failure: LocalChatRequest.Failure? { if case .failure(let f)? = result { return f } else { return nil } }
    var said: String? { if case .success(let s)? = result { return s } else { return nil } }
}

@main
struct MacLocalChatHost {
    static func main() {
        signal(SIGPIPE, SIG_IGN)
        // the same few tries, without the seconds between them
        LocalChatRequest.busyWaits = LocalChatRequest.busyWaits.map { _ in 0.02 }
        history()
        cleaner()
        let server = FakeInkling()
        streams(server)
        stopsMidStream(server)
        serverDown()
        outOfMemory(server)
        serverGoesAway(server)
        busy(server)
        tooLong(server)
        gate()
        rules()
        server.stop()
        if failures > 0 { print("\(failures) failed"); exit(1) }
        print("MacLocalChatHost: ok")
    }

    // MARK: what is sent

    static func history() {
        typealias Turn = LocalChatHistory.Turn
        func roles(_ m: [[String: String]]) -> String { m.map { String($0["role"]!.prefix(1)) }.joined() }
        let short = LocalChatHistory.messages(system: "S", turns: [Turn(user: true, text: "a"), Turn(user: false, text: "b"), Turn(user: true, text: "c")])
        check(roles(short) == "suau" && short[0]["content"] == "S" && short[3]["content"] == "c", "a short chat goes whole, instructions first")

        // a long chat: the oldest turns go, the newest stay, and it never fails for its length
        var long: [Turn] = []
        for i in 0..<200 { long.append(Turn(user: i % 2 == 0, text: "turn \(i) " + String(repeating: "x", count: 90))) }
        long.append(Turn(user: true, text: "the question"))
        let trimmed = LocalChatHistory.messages(system: "S", turns: long, budget: 1_000)
        let sent = trimmed.dropFirst().reduce(0) { $0 + $1["content"]!.count }
        check(sent <= 1_000, "what is sent fits the budget (\(sent))")
        check(trimmed.last?["content"] == "the question", "the message being asked always goes")
        check(trimmed.count > 3 && trimmed.count < 20, "the newest turns go with it, the oldest are left out (\(trimmed.count))")
        check(trimmed[1]["role"] == "user", "what is left starts with something the owner said")
        check(!trimmed.contains { $0["content"]!.hasPrefix("turn 0 ") }, "the beginning of the chat is what is forgotten")
        check(trimmed.contains { $0["content"]!.hasPrefix("turn 199 ") }, "the turn just before the question is kept")

        // a message longer than everything keeps its beginning and still goes
        let huge = LocalChatHistory.messages(system: "S", turns: [Turn(user: false, text: "old"), Turn(user: true, text: String(repeating: "y", count: 5_000))], budget: 1_000)
        check(huge.count == 2 && huge[1]["content"]!.count == 1_000, "one huge message: cut to fit, alone")

        // two lines by the same side (a reply that failed between them) are one turn; empty lines are not sent
        let joined = LocalChatHistory.messages(system: "S", turns: [Turn(user: true, text: "one"), Turn(user: true, text: "two"), Turn(user: false, text: " "), Turn(user: true, text: "three")])
        check(roles(joined) == "su" && joined[1]["content"] == "one\n\ntwo\n\nthree", "the same side's lines are joined")
    }

    static func cleaner() {
        var c = InklingStreamCleaner()
        var out = ""
        for piece in ["<|content_th", "inking|>secret plan", "<|end_message|>Hel", "lo <", "b> there<|end_", "message|>again"] { out += c.feed(piece) }
        out += c.finish()
        check(out == "Hello <b> there", "thinking and control marks never reach the chat (got \(out))")
    }

    // MARK: against the made-up server

    static func streams(_ server: FakeInkling) {
        let gate = DispatchSemaphore(value: 0)
        server.on { call in
            call.head()
            call.piece("<|content_thinking|>hm<|end_message|>")
            call.piece("Hello")
            gate.wait()
            call.piece(" from this Mac.")
            call.chunk("data: [DONE]\n\n")
            call.end()
        }
        let asked = Asked(port: server.port, turns: [.init(user: true, text: "Hi"), .init(user: false, text: "Hey."), .init(user: true, text: "Who answers?")])
        wait("the first words") { asked.shown.last == "Hello" }
        check(asked.result == nil, "the reply is shown while it is still being written")
        gate.signal()
        wait("the reply ends") { asked.result != nil }
        check(asked.said == "Hello from this Mac.", "the whole reply (got \(String(describing: asked.result)))")
        check(asked.shown.last == "Hello from this Mac.", "the window had it all before it ended")
        let body = server.calls.first?.body ?? [:]
        check(body["stream"] as? Bool == true && body["model"] as? String == "flint", "a streamed request to the Inkling model")
        let messages = body["messages"] as? [[String: String]] ?? []
        check(messages.map { $0["role"]! } == ["system", "user", "assistant", "user"], "the chat so far goes along")
        check(messages.last?["content"] == "Who answers?" && messages.first?["content"] == "Be Violet.", "instructions first, the question last")
    }

    static func stopsMidStream(_ server: FakeInkling) {
        let hold = DispatchSemaphore(value: 0)
        var closed = false
        server.on { call in
            call.head()
            call.piece("One two")
            // the model would go on writing: the test only waits to see the Mac hang up
            var byte: UInt8 = 0
            _ = recv(call.fd, &byte, 1, 0)
            closed = true
            call.drop()
            hold.signal()
        }
        let asked = Asked(port: server.port)
        wait("words arrive") { asked.shown.last == "One two" }
        asked.request.cancel()
        check(asked.request.words == "One two", "Stop keeps the words that had come")
        check(hold.wait(timeout: .now() + 5) == .success && closed, "Stop hangs up on the server, so it stops writing")
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        check(asked.result == nil, "Stop is not a failure and reports none")
        let count = asked.shown.count
        asked.request.cancel()
        check(asked.shown.count == count && asked.result == nil, "Stop twice is Stop once")
    }

    static func serverDown() {
        // a port nothing listens on: taken, then let go
        let gone = FakeInkling()
        let port = gone.port
        gone.stop()
        let asked = Asked(port: port)
        wait("it is told") { asked.result != nil }
        check(asked.failure == .notRunning, "nothing answers on the port: not running (got \(String(describing: asked.result)))")
        check(MacLocalChatCopy.sentence(.notRunning) == "Inkling 2 Mini is not running on this Mac. Start it in Settings → Models, then send again.", "the sentence")
        check(asked.shown.isEmpty, "nothing was shown")
    }

    static func outOfMemory(_ server: FakeInkling) {
        // the request itself says so
        server.on { $0.json(502, ["error": ["message": "worker failed: [metal] Metal: Insufficient Memory"]]) }
        var asked = Asked(port: server.port)
        wait("it is told") { asked.result != nil }
        check(asked.failure == .outOfMemory, "a 502 that says so (got \(String(describing: asked.result)))")

        // the reply breaks off, and the server's own record says why
        server.on { call in
            if call.path.hasSuffix("/violet/runtime-error") {
                return call.json(200, ["code": "metal_out_of_memory", "error": "Inkling ran out of GPU memory (Metal: Insufficient Memory)."])
            }
            call.head()
            call.piece("Part")
            usleep(50_000)
            call.drop()
        }
        asked = Asked(port: server.port)
        wait("it is told") { asked.result != nil }
        check(asked.failure == .outOfMemory, "a reply cut off by it (got \(String(describing: asked.result)))")
        check(asked.request.words == "Part", "what had come is still there to keep")

        // a streamed error
        server.on { call in
            call.head()
            call.chunk("data: {\"error\": {\"message\": \"Metal: Insufficient Memory\"}}\n\n")
            call.end()
        }
        asked = Asked(port: server.port)
        wait("it is told") { asked.result != nil }
        check(asked.failure == .outOfMemory, "an error in the stream (got \(String(describing: asked.result)))")
        check(MacLocalChatCopy.sentence(.outOfMemory) == "Inkling ran out of memory on this Mac. Start it again in Settings → Models, then send again.", "the sentence")
        check(MacLocalChatCopy.sentence(.outOfMemory, macTooSmall: true) == "Inkling ran out of memory: this Mac has less than the local models need. Use ChatGPT here.",
              "under the memory floor, starting it again is not offered")
    }

    static func serverGoesAway(_ server: FakeInkling) {
        // it is gone: the reply breaks off, and nothing answers when asked why
        server.on { call in
            if call.path.hasSuffix("/violet/runtime-error") { return call.drop() }
            call.head()
            call.piece("Half a")
            usleep(50_000)
            call.drop()
        }
        let asked = Asked(port: server.port)
        wait("it is told") { asked.result != nil }
        check(asked.failure == .stopped, "the server went away mid-reply: stopped (got \(String(describing: asked.result)))")
        check(asked.request.words == "Half a", "the words that came are kept")

        // a server that ends a reply without its end mark, and is still there, had simply finished
        server.on { call in
            if call.path.hasSuffix("/violet/runtime-error") { return call.json(200, ["code": NSNull(), "error": NSNull()]) }
            call.head()
            call.piece("All of it.")
            call.end()
        }
        let unmarked = Asked(port: server.port)
        wait("the reply ends") { unmarked.result != nil }
        check(unmarked.said == "All of it.", "no end mark, server alive: the reply stands (got \(String(describing: unmarked.result)))")

        // a reason for finishing is an end mark too
        server.on { call in
            call.head()
            call.piece("Done")
            call.chunk("data: {\"choices\": [{\"delta\": {}, \"finish_reason\": \"stop\"}]}\n\n")
            call.end()
        }
        let reasoned = Asked(port: server.port)
        wait("the reply ends") { reasoned.result != nil }
        check(reasoned.said == "Done" && server.calls.count == 1, "finish_reason ends it (got \(String(describing: reasoned.result)))")
        check(MacLocalChatCopy.sentence(.stopped) == "Inkling stopped before it finished. Send again.", "the sentence")

        // a reply with nothing to read in it is not passed off as an answer
        server.on { call in
            if call.path.hasSuffix("/violet/runtime-error") { return call.json(404, [:]) }
            call.head()
            call.piece("<|content_thinking|>only thought")
            call.chunk("data: [DONE]\n\n")
            call.end()
        }
        let empty = Asked(port: server.port)
        wait("it is told") { empty.result != nil }
        check(empty.failure == .other("empty reply"), "an empty reply (got \(String(describing: empty.result)))")
        check(MacLocalChatCopy.sentence(.other("x")) == "Inkling did not answer. Send again.", "the sentence")
    }

    static func busy(_ server: FakeInkling) {
        // its one slot is taken for a moment (a phone's agent is being answered): it waits a little and goes
        var tries = 0
        server.on { call in
            if call.path.hasSuffix("/violet/runtime-error") { return call.json(404, [:]) }
            tries += 1
            if tries == 1 { return call.json(503, ["error": "busy"]) }
            call.head()
            call.piece("Now I can.")
            call.chunk("data: [DONE]\n\n")
            call.end()
        }
        let asked = Asked(port: server.port)
        wait("the reply ends") { asked.result != nil }
        check(asked.said == "Now I can." && tries == 2, "busy once, then answered (got \(String(describing: asked.result)))")

        // The initial voice probe can outlast the ordinary three retries.
        var probes = 0
        server.on { call in
            probes += 1
            if probes <= 4 { return call.json(429, ["error": "slot taken"]) }
            call.head()
            call.piece("Just once.")
            call.chunk("data: [DONE]\n\n")
            call.end()
        }
        let warming = Asked(port: server.port, warmingVoice: { true })
        wait("voice lets go") { warming.result != nil }
        check(warming.said == "Just once." && probes == 5, "text survives a long voice warmup")
        probes = 0
        let stopped = Asked(port: server.port, warmingVoice: { true })
        wait("the slot is busy") { probes == 1 }
        stopped.request.cancel()
        RunLoop.main.run(until: Date().addingTimeInterval(0.65))
        check(probes == 1 && stopped.result == nil, "Stop cancels the warmup retry")

        // taken and staying taken: a few tries over a few seconds, then the owner is told; it does not go on asking
        server.on { call in
            if call.path.hasSuffix("/violet/runtime-error") { return call.json(404, [:]) }
            call.json(429, ["error": "busy"])
        }
        let stuck = Asked(port: server.port)
        wait("it is told") { stuck.result != nil }
        check(stuck.failure == .busy, "still busy: said so (got \(String(describing: stuck.result)))")
        let asks = server.calls.count
        check(asks == LocalChatRequest.waits(status: 429).count + 1, "a fixed few tries (\(asks))")
        check(LocalChatRequest.waits(status: 429).count == 3 && LocalChatRequest.waits(status: 503).count == LocalChatRequest.busyWaits.count,
              "429 (slot taken) keeps the short waits; 503 (still loading) waits it out")
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        check(server.calls.count == asks, "and then no more")
    }

    static func tooLong(_ server: FakeInkling) {
        // the server finds the chat too long after all: it is asked once more with a quarter of it, and answers
        var turns: [LocalChatHistory.Turn] = []
        for i in 0..<40 { turns.append(.init(user: i % 2 == 0, text: "turn \(i) " + String(repeating: "z", count: 92))) }
        turns.append(.init(user: true, text: "and now?"))
        server.on { call in
            if call.path.hasSuffix("/violet/runtime-error") { return call.json(404, [:]) }
            let count = (call.body["messages"] as? [[String: String]])?.count ?? 0
            if count > 12 { return call.json(400, ["error": ["message": "prompt exceeds the context window"]]) }
            call.head()
            call.piece("Shorter worked.")
            call.chunk("data: [DONE]\n\n")
            call.end()
        }
        let asked = Asked(port: server.port, turns: turns, budget: 4_000)
        wait("the reply ends") { asked.result != nil }
        check(asked.said == "Shorter worked.", "old turns are left out instead of failing (got \(String(describing: asked.result)))")
        let sizes = server.calls.map { ($0.body["messages"] as? [[String: String]])?.count ?? 0 }
        check(sizes.count == 2 && sizes[1] < sizes[0], "asked twice, the second time with less (\(sizes))")
        check((server.calls.last?.body["messages"] as? [[String: String]])?.last?["content"] == "and now?", "the question itself still goes")

        // even alone it does not fit: one plain sentence, and no third try
        server.on { call in
            if call.path.hasSuffix("/violet/runtime-error") { return call.json(404, [:]) }
            call.json(400, ["error": ["message": "prompt exceeds the context window"]])
        }
        let never = Asked(port: server.port, turns: turns, budget: 4_000)
        wait("it is told") { never.result != nil }
        check(never.failure == .tooLong && server.calls.count == 2, "too long even alone (got \(String(describing: never.result)))")
    }

    // MARK: the composer

    static func gate() {
        typealias Gate = MacLocalChatGate
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let ws = root.appendingPathComponent("mac-builds/preview", isDirectory: true)
        check(MacLocalBuildSteps.previewFolder(support: root, active: nil, phoneKey: nil, macChat: true) == ws,
              "no-device chat gets its own managed Preview folder")
        check(MacLocalBuildSteps.previewFolder(support: root, active: nil, phoneKey: "paired", macChat: true) == nil,
              "a missing phone must not switch to the Mac's folder")
        check(MacLocalBuildSteps.previewFolder(support: root, active: nil, phoneKey: nil, macChat: false) == nil,
              "no implicit workspace for external callers")
        let active = root.appendingPathComponent("device")
        check(MacLocalBuildSteps.previewFolder(support: root, active: active, phoneKey: "paired", macChat: true) == active,
              "keep the existing device's workspace")
        check(!MacLocalBuildSteps.ready(ws), "fresh user needs workspace setup")
        try! FileManager.default.createDirectory(at: ws.appendingPathComponent("pylib"), withIntermediateDirectories: true)
        check(!MacLocalBuildSteps.ready(ws), "an empty folder is not an SDK")
        for name in ["build", "pylib/violet.py", "Cargo.toml"] { try! Data("sdk".utf8).write(to: ws.appendingPathComponent(name)) }
        check(MacLocalBuildSteps.ready(ws), "reuse a prepared workspace")
        check(Gate.inkling(macReady: false, macStarting: false, serverReady: true, serverStarting: false) == .ready,
              "the Mac's own start failed but the server came up since (the emulator's agent): the chat answers")
        check(Gate.inkling(macReady: false, macStarting: false, serverReady: false, serverStarting: true) == .starting, "server starting")
        check(Gate.inkling(macReady: false, macStarting: false, serverReady: false, serverStarting: false) == .off, "nothing running")
        check(!Gate.waitsForInstall(inklingInstalled: true), "Voice off, Speech not here: the chat does not wait for it")
        check(Gate.composer(install: nil, inkling: .ready) == Gate.Answer(canCompose: true, chatReady: true, hint: "", fix: nil), "Inkling running: it answers")
        let starting = Gate.composer(install: nil, inkling: .starting)
        check(!starting.canCompose && starting.fix == nil && starting.hint == MacLocalChatCopy.starting, "starting: it says so and asks nothing")
        let off = Gate.composer(install: nil, inkling: .off)
        check(!off.canCompose && off.fix == .startInkling && off.hint == "Inkling 2 Mini is not running on this Mac.", "not started: one key starts it here")
        let waiting = Gate.composer(install: ("Local models are still downloading.", "See progress"), inkling: .off)
        check(!waiting.canCompose && waiting.fix == .openModels("See progress") && waiting.hint == "Local models are still downloading.", "still downloading")
        check(MacLocalChatCopy.under(local: true) == "Inkling answers from this Mac.", "the line under the chat names Inkling")
        check(!MacLocalChatCopy.under(local: true).contains("phone") && !MacLocalChatCopy.under(local: false).contains("phone"),
              "and asks for no phone")
        check(MacLocalChatCopy.under(local: false).contains("ChatGPT answers from this Mac"), "or ChatGPT, when it answers")
    }

    // MARK: whose chat, and an app asked for in plain words

    static func rules() {
        typealias Rule = MacLocalChatRule
        // the chat's own model, once picked, decides whatever the setup was
        check(Rule.localAnswers(picked: true, wantsLocal: false, wantsChatGPT: true, chatGPTConnected: true, localInstalled: false),
              "a chat picked Local stays Local")
        check(!Rule.localAnswers(picked: false, wantsLocal: true, wantsChatGPT: false, chatGPTConnected: false, localInstalled: true),
              "a chat picked ChatGPT stays ChatGPT")
        check(Rule.localAnswers(picked: nil, wantsLocal: true, wantsChatGPT: false, chatGPTConnected: false, localInstalled: true)
              && !Rule.localAnswers(picked: nil, wantsLocal: false, wantsChatGPT: true, chatGPTConnected: true, localInstalled: true),
              "nothing picked yet: as this Mac was set up")
        // a Local chat is not given to a voice assistant on ChatGPT; one on this Mac hears it
        check(!Rule.voiceHearsChat(chatLocal: true, voiceOnMac: false), "a Local chat never reaches ChatGPT by voice")
        check(Rule.voiceHearsChat(chatLocal: true, voiceOnMac: true) && Rule.voiceHearsChat(chatLocal: false, voiceOnMac: false)
              && Rule.voiceHearsChat(chatLocal: false, voiceOnMac: true), "otherwise it is heard")

        let ask = LocalBuildAsk.proposal
        check(ask("make me a tip calculator app")?.title == "Tip Calculator", "make me a … app")
        check(ask("make me a tip calculator app")?.brief == "make me a tip calculator app", "the whole message is the brief")
        check(ask("Please build an egg timer app for the kitchen")?.title == "Egg Timer", "please build an … app")
        check(ask("can you create a really big shiny bouncing ball app")?.title == "Big Shiny Bouncing Ball", "four words at most, those before app")
        check(ask("Can you please write a notes app?")?.title == "Notes", "can you please write a … app?")
        check(ask("what makes a good app?") == nil, "a question about apps is not a request")
        check(ask("make a list of apps") == nil && ask("make an app") == nil && ask("build me the timer app") == nil,
              "nothing named, or no a/an: no card")
        check(MacLocalChatCopy.instructions.contains("BUILD: <short app name> | ") && !MacLocalChatCopy.instructions.contains("you cannot build apps"),
              "Inkling is told how to propose an app, and that it can")
        check(MacLocalChatCopy.needsChatGPT.hasPrefix("Missions need ChatGPT"), "only missions still need ChatGPT")
    }
}
