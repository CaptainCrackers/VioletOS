// The model for Bro's tasks, against a fake Bro on 127.0.0.1 (a WebSocket and one HTTP path, test token only):
// what BroAgent sends and in which order, what it refuses to send, and how a task's news is told.
import Foundation
import Network

@main
enum BroTaskModelHost {
    private static func fail(_ message: String, _ line: UInt) -> Never {
        fputs("FAIL (line \(line)): \(message)\n", stderr)
        exit(1)
    }
    private static func check(_ ok: Bool, _ message: String, line: UInt = #line) { if !ok { fail(message, line) } }
    private static func same<T: Equatable>(_ a: T, _ b: T, _ message: String, line: UInt = #line) {
        if a != b { fail("\(message) (expected \(b), got \(a))", line) }
    }
    private static func wait(_ what: String, line: UInt = #line, _ ready: () -> Bool) {
        let deadline = Date().addingTimeInterval(20)
        while !ready(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        check(ready(), what, line: line)
    }
    private static func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.15)) }

    private static let astra = ModelRoute(model: "gpt-6-astra", effort: "high")
    private static let sol = ModelRoute(model: "gpt-6-sol", effort: "low")

    static func main() throws {
        signal(SIGPIPE, SIG_IGN)
        let token = FileManager.default.temporaryDirectory.appendingPathComponent("violet-bro-token-\(UUID().uuidString)")
        try Data("fake-token".utf8).write(to: token)
        defer { try? FileManager.default.removeItem(at: token) }
        setenv("BRO_PAIR_TOKEN_PATH", token.path, 1)
        let server = try FakeBro()
        setenv("BRO_VOICE_URL", "ws://127.0.0.1:\(server.port)/violet/voice", 1)
        routeComesFirst(server)
        unsupportedServerGetsNothing(server)
        ownSettingWorksAnywhere(server)
        news(server)
        failures(server)
        answersGoToTheirMessage(server)
        try list(token)
        try realServer(server)
        print("BroTaskModelHost: ok")
    }

    private final class Bench {
        let bro = BroAgent(buildReceipt: URL(fileURLWithPath: "/nonexistent/receipt"))
        var bus: [[String: Any]] = [], revisions: [String?] = [], rejected: [(ModelRoute, String)] = []
        init() {
            bro.onBus = { self.bus.append($0) }
            bro.onTaskModels = { self.revisions.append($0) }
            bro.onRouteRejected = { self.rejected.append(($0, $1)) }
            _ = bro.start()
        }
        func told(_ kind: String) -> [String] { bus.filter { $0["kind"] as? String == kind }.compactMap { $0["text"] as? String } }
    }
    private static let able: [String: Any] = ["type": "watch.ready", "model": "Bro", "taskModels": ["v": 1, "revision": "r7"]]

    private static func routeComesFirst(_ server: FakeBro) {
        server.reset(ready: able)
        let b = Bench()
        b.bro.setTaskRoute(astra)
        b.bro.text("what is on my calendar", origin: .macText)
        wait("both arrive") { server.got.count >= 2 }
        same(server.types, ["violet.task_route", "violet.text"], "the route goes before the words")
        same(ModelRoute(json: server.got[0]["route"]), astra, "with its model and level")
        same(server.got[0]["v"] as? Int, 1, "in the version both know")
        same(b.revisions, ["r7"], "the server says which list it has")

        // changed while a task runs: told at once, and for the next one
        server.send(["type": "violet.task_started", "requestId": "q1", "source": "violet", "route": astra.json.merging(["serviceTier": "default"]) { a, _ in a }])
        settle()
        b.bro.setTaskRoute(sol)
        wait("the new route arrives") { server.got.count >= 3 }
        same(ModelRoute(json: server.got[2]["route"]), sol, "the new choice")
        same(b.told("model_notice").last, "Bro is finishing a task with GPT-6 Astra. GPT-6 Sol takes the next one.", "and it is said")
        b.bro.setTaskRoute(sol)
        b.bro.setTaskRoute(nil)
        wait("Bro's own setting arrives") { server.got.count >= 4 }
        check(server.got[3]["route"] is NSNull, "Bro's own setting is null")
        settle()
        same(server.got.count, 4, "the same choice is not sent twice")

        // a new session is told again
        b.bro.setTaskRoute(sol)
        b.bro.setListening(false, explicitToggle: true, endSession: true)
        server.reset(ready: able)
        b.bro.text("again", origin: .macText)
        wait("a second session") { server.got.count >= 2 }
        same(server.types, ["violet.task_route", "violet.text"], "every session starts with the route")
        b.bro.terminate()
    }

    private static func unsupportedServerGetsNothing(_ server: FakeBro) {
        for ready in [["type": "watch.ready"], ["type": "watch.ready", "taskModels": ["v": 2, "revision": "x"]]] as [[String: Any]] {
            server.reset(ready: ready)
            let b = Bench()
            b.bro.setTaskRoute(astra)
            b.bro.text("do something", origin: .macText)
            b.bro.text("from the phone", origin: .phoneText)
            b.bro.text("and this", origin: .macText)
            wait("it is refused") { !b.told("refused").isEmpty }
            same(b.bus.first { $0["kind"] as? String == "refused" }?["unsent"] as? [String], ["do something", "and this"],
                 "what was typed on the Mac is handed back; the phone keeps its own")
            settle()
            check(!server.types.contains("violet.text"), "the words never go to the shared model")
            same(b.told("refused"), ["This Bro server can’t use the model you chose. Choose Bro’s own setting or update the server."], "and why is said once")
            same(b.revisions, [nil], "the menu learns it too")
            check(!b.bro.hasActiveCall, "the session is closed")
            check(!b.bus.contains { $0["kind"] as? String == "text_status" && $0["state"] as? String == "interrupted" }, "it did not just disconnect")
            b.bro.terminate()
        }
        // chosen while such a session is open
        server.reset(ready: ["type": "watch.ready"])
        let b = Bench()
        b.bro.text("hello", origin: .macText)
        wait("the words arrive") { server.types == ["violet.text"] }
        b.bro.setTaskRoute(astra)
        same(b.told("refused").count, 1, "refused at once")
        check(!b.bro.hasActiveCall, "and closed")
        b.bro.terminate()
    }

    private static func ownSettingWorksAnywhere(_ server: FakeBro) {
        server.reset(ready: ["type": "watch.ready"])
        let b = Bench()
        b.bro.text("hello", origin: .macText)
        wait("the words arrive") { !server.got.isEmpty }
        settle()
        same(server.types, ["violet.text"], "an older server is asked as before")
        check(b.told("refused").isEmpty, "nothing is refused")
        b.bro.terminate()
    }

    private static func news(_ server: FakeBro) {
        server.reset(ready: able)
        let b = Bench()
        b.bro.setTaskRoute(astra)
        b.bro.text("one", origin: .macText)
        b.bro.text("two", origin: .macText)
        wait("both arrive") { server.got.count >= 3 }
        func news(_ o: [String: Any], _ said: String, line: UInt = #line) {
            let n = b.told("model_notice").count
            server.send(o)
            wait("told of \(o["type"]!)", line: line) { b.told("model_notice").count > n }
            same(b.told("model_notice").last, said, "\(o["type"]!)", line: line)
        }
        news(["type": "violet.task_waiting", "requestId": "q1"], "Bro is busy with another task. Yours starts when it ends.")
        news(["type": "violet.task_started", "requestId": "q1", "source": "violet", "route": astra.json], "")
        news(["type": "violet.task_rerouted", "requestId": "q1", "from": "gpt-6-astra", "to": "gpt-6-sol"], "Bro’s task ran on GPT-6 Sol instead of GPT-6 Astra.")
        news(["type": "violet.task_started", "requestId": "q2", "source": "running-task", "route": sol.json], "This was added to the task already running on GPT-6 Sol.")
        news(["type": "violet.task_failed", "requestId": "q1", "reason": "busy_timeout"], "Bro was busy with another task, so this didn’t run. Send it again when Bro is free.")
        check(b.told("assistant_turn").isEmpty, "the reply is its result, which follows")
        func idle() -> Int { b.bus.filter { $0["kind"] as? String == "text_status" && $0["state"] as? String == "idle" }.count }
        same(idle(), 0, "the second message still waits")
        server.send(["type": "watch.result", "requestId": "q1", "delivery": "text", "state": "failed", "text": "It did not run."])
        settle()
        same(idle(), 0, "a failure and its result count once")
        same(b.told("assistant_turn"), ["It did not run."], "and are said once")
        same(b.bus.last { $0["kind"] as? String == "assistant_turn" }?["retryable"] as? Bool, true, "as something to send again")
        server.send(["type": "watch.result", "requestId": "q2", "delivery": "text", "state": "completed", "text": "done"])
        wait("the second ends") { idle() == 1 }

        news(["type": "violet.task_route", "v": 1, "status": "rejected", "route": astra.json, "reason": "unavailable"], "Bro can’t use GPT-6 Astra right now. Choose another model.")
        same(b.rejected.count, 1, "the menu learns it")
        same(b.rejected[0].0, astra, "for that choice")
        server.send(["type": "violet.task_route", "v": 1, "status": "rejected", "route": sol.json, "reason": "unavailable"])
        settle()
        same(b.rejected.count, 1, "an answer about an earlier choice changes nothing")
        b.bro.terminate()
    }

    private static func failures(_ server: FakeBro) {
        // a spoken request that did not run takes nothing from a typed one that still waits
        server.reset(ready: able)
        let b = Bench()
        b.bro.setTaskRoute(astra)
        b.bro.text("typed", origin: .phoneText)
        wait("it arrives") { server.got.count >= 2 }
        server.send(["type": "watch.progress", "requestId": "spoken", "text": "Working"])
        settle()
        b.bro.setTaskRoute(sol)
        server.send(["type": "violet.task_failed", "requestId": "spoken", "reason": "unavailable"])
        server.send(["type": "watch.result", "requestId": "spoken", "state": "failed", "text": "It did not run."])
        wait("it is told") { !b.told("warning").isEmpty }
        same(b.told("model_notice").last, "Bro can’t use GPT-6 Astra right now. Choose another model.", "for the model it was asked with, not the new choice")
        check(b.told("assistant_turn").isEmpty, "the typed one is not answered with it")
        check(!b.bus.contains { $0["kind"] as? String == "text_status" && $0["state"] as? String == "idle" }, "and still waits")

        // Bro holds a refused route for the whole session: the same choice has to be told again
        let n = server.got.count
        server.send(["type": "violet.task_route", "v": 1, "status": "rejected", "route": sol.json, "reason": "unavailable"])
        wait("it is refused") { b.rejected.count == 1 }
        b.bro.setTaskRoute(sol)
        wait("picked again, it is told again") { server.got.count == n + 1 }
        b.bro.setTaskRoute(sol)
        b.bro.retryTaskRoute()
        settle()
        same(server.got.count, n + 1, "and once")
        server.send(["type": "violet.task_route", "v": 1, "status": "rejected", "route": sol.json, "reason": "unchecked"])
        wait("Bro could not check") { b.rejected.count == 2 }
        same(b.told("model_notice").last, "Couldn’t check Bro’s models. Refresh to try again.", "which says nothing about the model")
        b.bro.text("after", origin: .macText)
        wait("the next words arrive") { server.types.last == "violet.text" }
        same(Array(server.types.suffix(2)), ["violet.task_route", "violet.text"], "with the choice told again first")
        b.bro.terminate()
    }

    /// Bro may answer a later message first: each answer carries the id of the message it is for.
    private static func answersGoToTheirMessage(_ server: FakeBro) {
        server.reset(ready: able)
        let b = Bench()
        b.bro.setTaskRoute(astra)
        b.bro.text("from the Mac", origin: .macText)
        b.bro.text("from the phone", origin: .phoneText)
        wait("both arrive") { server.got.count >= 3 }
        let asked = b.bus.filter { $0["kind"] as? String == "user_turn" }.map { $0["id"] as? String ?? "" }
        check(asked.count == 2 && asked[0] != asked[1] && !asked.contains(""), "each message has an id")
        func progress(_ id: String) { server.send(["type": "watch.progress", "requestId": id, "delivery": "text", "text": "Working"]) }
        func result(_ id: String, _ text: String) { server.send(["type": "watch.result", "requestId": id, "delivery": "text", "state": "completed", "text": text]) }
        func answers() -> [String] { b.bus.filter { $0["kind"] as? String == "assistant_turn" }.map { "\($0["id"] ?? "") \($0["text"] ?? "")" } }
        server.send(["type": "watch.progress", "requestId": "spoken", "text": "Working"])
        progress("q1")
        progress("q2")
        progress("q1")
        result("q2", "for the phone")
        result("q1", "for the Mac")
        wait("both are answered") { answers().count == 2 }
        same(answers(), [asked[1] + " for the phone", asked[0] + " for the Mac"], "whichever ends first")
        // news of one already answered takes no other message's place
        b.bro.text("one more", origin: .phoneText)
        wait("it arrives") { server.got.count >= 4 }
        progress("q1")
        progress("q3")
        server.send(["type": "violet.task_failed", "requestId": "q3", "reason": "start_failed"])
        result("q3", "It did not run.")
        wait("it is answered") { answers().count == 3 }
        let last = b.bus.last { $0["kind"] as? String == "user_turn" }?["id"] as? String ?? ""
        same(answers().last, last + " It did not run.", "as the message it is")
        same(b.told("model_notice").last, "Bro couldn’t start this task. Send it again.", "a task that did not start says nothing about the model")
        server.send(["type": "violet.task_failed", "requestId": "q4", "reason": "unchecked"])
        wait("told") { b.told("model_notice").last == "Couldn’t check Bro’s models. Refresh to try again." }
        b.bro.terminate()
    }

    /// The same messages against the code the Bro patch adds to its server, byte for byte both ways.
    private static func realServer(_ server: FakeBro) throws {
        guard let real = RealBro(server) else { return print("BroTaskModelHost: no node, so Bro's own code was not run") }
        defer { real.stop() }
        func started() -> [[String: Any]] { real.ask(["test": "started"], "started") as? [[String: Any]] ?? [] }
        func list(refresh: Bool = false) -> BroTaskModels? {
            let body = try! JSONSerialization.data(withJSONObject: real.ask(["test": "list", "refresh": refresh], "list") ?? [:])
            return try? BroListProblem.read(status: 200, body: body).get()
        }
        let models = list()
        same(models?.options.map(\.id), ["gpt-6-astra", "gpt-6-sol"], "the list is read")
        same(models?.options.first?.name, "GPT-6 Astra", "with its names")
        same(models?.options.first?.efforts, ["low", "medium", "high"], "and levels")
        same(models?.options.first?.defaultEffort, "medium", "and usual level")
        same(models?.shared, .init(model: "gpt-6-luna", effort: "low", label: "GPT-6 Luna · low"), "and Bro's own setting")
        check(models?.reason == nil, "nothing is wrong")

        let b = Bench()
        server.reset(ready: [:])
        server.relay = real
        b.bro.setTaskRoute(astra)
        b.bro.text("typed task", origin: .macText)
        wait("it starts") { b.told("model_notice") == [""] }
        same(b.revisions, [models?.revision], "the same list as the session names")
        same(ModelRoute(json: started().last?["route"]), astra, "typed: on the choice")
        real.say(["test": "reroute", "from": "gpt-6-astra", "to": "gpt-6-sol"])
        wait("a reroute is told") { b.told("model_notice").last == "Bro’s task ran on GPT-6 Sol instead of GPT-6 Astra." }

        // spoken while that one runs, on another choice: it waits, then takes its own
        b.bro.setTaskRoute(sol)
        wait("the change is told") { b.told("model_notice").last?.contains("GPT-6 Sol takes the next one.") == true }
        wait("and Bro has it") { ModelRoute(json: server.got.last?["route"]) == sol }
        real.say(["test": "speak", "text": "spoken task"])
        wait("it waits") { b.told("model_notice").last == "Bro is busy with another task. Yours starts when it ends." }
        same(started().count, 1, "and has not started")
        real.say(["test": "finish"])
        wait("the typed one is answered") { b.told("assistant_turn") == ["Done."] }
        wait("then the spoken one starts") { b.told("model_notice").last == "" }
        same(ModelRoute(json: started().last?["route"]), sol, "spoken: on its own choice")
        real.say(["test": "finish"])

        // another device's task does not end in time
        real.say(["test": "set", "deadline": 200])
        real.say(["test": "other"])
        b.bro.text("too late", origin: .phoneText)
        wait("it gives up") { b.told("assistant_turn").count == 2 }
        same(b.told("assistant_turn").last, "Bro was busy with another task, so this did not run. Send it again when Bro is free.", "and says so")
        same(b.bus.last { $0["kind"] as? String == "assistant_turn" }?["retryable"] as? Bool, true, "as something to send again")
        real.say(["test": "finish"])

        // Bro's own setting
        b.bro.setTaskRoute(nil)
        b.bro.text("as Bro likes", origin: .macText)
        wait("it starts at once") { started().last?["text"] as? String == "as Bro likes" }
        check(started().last?["route"] is NSNull, "with no model of ours")
        real.say(["test": "finish"])
        wait("and ends") { b.told("assistant_turn").count == 3 }

        // a model the key no longer lists, and the same one once it does again
        real.say(["test": "set", "account": ["gpt-6-sol"], "later": 31000])
        same(list(refresh: true)?.options.map(\.id), ["gpt-6-sol"], "the list changed")
        b.bro.setTaskRoute(astra)
        wait("it is refused") { b.rejected.count == 1 }
        same(b.rejected.last?.0, astra, "for that choice")
        same(b.rejected.last?.1, "unavailable", "and why")
        real.say(["test": "set", "account": ["gpt-6-astra"], "later": 31000])
        _ = list(refresh: true)
        let before = started().count
        b.bro.setTaskRoute(astra)
        b.bro.text("again", origin: .macText)
        wait("picked again it runs") { started().count == before + 1 }
        same(ModelRoute(json: started().last?["route"]), astra, "on that choice")
        real.say(["test": "finish"])

        // Bro's own setting moved to another provider
        real.say(["test": "set", "shared": ["model": "local", "effort": "low", "serviceTier": "default"]])
        let other = list()
        check(other?.options.isEmpty == true && other?.reason == "provider_conflict", "nothing is offered")
        let replies = b.told("assistant_turn").count
        b.bro.text("cannot run", origin: .macText)
        wait("the task fails") { b.told("assistant_turn").count == replies + 1 }
        check(b.told("model_notice").last?.contains("isn’t from OpenAI") == true, "and why is said")
        same(started().count, before + 1, "nothing ran in its place")
        b.bro.terminate()
    }

    private static func list(_ token: URL) throws {
        same(BroAgent.taskModelsURL(endpoint: "wss://127.0.0.1:9443/violet/voice", refresh: false)?.absoluteString,
             "https://127.0.0.1:9443/violet/task-models", "the same server")
        same(BroAgent.taskModelsURL(endpoint: "wss://127.0.0.1:9443/violet/voice", refresh: true)?.query, "refresh=1", "asked to check again")
        let body = #"{"v":1,"revision":"r1","checkedAt":"x","shared":{"model":"gpt-6-astra","effort":"high","label":"GPT-6 Astra"},"options":[{"id":"gpt-6-sol","name":"GPT-6-Sol","efforts":["low"],"defaultEffort":"low"}],"reason":null}"#
        let http = try FakeHTTP(body: body)
        func fetch(_ path: URL?) -> Result<BroTaskModels, BroListProblem> {
            var got: Result<BroTaskModels, BroListProblem>?
            BroAgent.fetchTaskModels(refresh: true, endpoint: "ws://127.0.0.1:\(http.port)/violet/voice", tokenPath: path) { got = $0 }
            wait("the list answers") { got != nil }
            return got!
        }
        guard case .success(let models) = fetch(token) else { return check(false, "a list") }
        same(models.options.map(\.name), ["GPT-6 Sol"], "its models")
        check(http.request.hasPrefix("GET /violet/task-models?refresh=1 "), "asked for by its path")
        check(http.request.lowercased().contains("authorization: bearer fake-token"), "with the pairing token")
        http.status = "404 Not Found"
        same(try? fetch(token).get(), nil, "an older server has no list")
        http.request = ""
        if case .failure(let why) = fetch(nil) { same(why, .refused, "without a pairing") }
        same(http.request, "", "nothing is asked")
    }
}

/// A WebSocket that says `watch.ready` and records what it is sent.
private final class FakeBro {
    let listener: NWListener
    var port: UInt16 { listener.port!.rawValue }
    private(set) var got: [[String: Any]] = []
    private var ready: [String: Any] = [:]
    private var open: NWConnection?
    /// Bro's own code answers instead of the test
    weak var relay: RealBro?
    var types: [String] { got.compactMap { $0["type"] as? String } }

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        parameters.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        listener = try NWListener(using: parameters)
        var up = false
        listener.stateUpdateHandler = { if case .ready = $0 { up = true } }
        listener.newConnectionHandler = { [weak self] c in
            guard let self else { return }
            self.open = c
            c.stateUpdateHandler = { [weak self] in if case .ready = $0, let self {
                if let relay = self.relay { relay.say(["test": "connect"]) } else { self.send(self.ready) }
            } }
            c.start(queue: .main)
            self.read(c)
        }
        listener.start(queue: .main)
        let deadline = Date().addingTimeInterval(5)
        while !up, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        if !up { throw CocoaError(.fileReadUnknown) }
    }

    func reset(ready: [String: Any]) { open?.cancel(); open = nil; got = []; self.ready = ready; relay = nil }

    func send(_ o: [String: Any]) { send(try! JSONSerialization.data(withJSONObject: o)) }

    func send(_ bytes: Data) {
        let text = NWConnection.ContentContext(identifier: "text", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
        open?.send(content: bytes, contentContext: text, completion: .contentProcessed { _ in })
    }

    private func read(_ c: NWConnection) {
        c.receiveMessage { [weak self] data, _, _, error in
            guard let self, error == nil else { return }
            if c === self.open, let data, let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               (o["type"] as? String)?.hasPrefix("violet.") == true {
                self.got.append(o)
                self.relay?.write(data)
            }
            if data != nil { self.read(c) }
        }
    }
}

/// The code that voice/bro-task-models.patch adds, in Node (bro_task_contract.mjs). What it says goes to the app as it is.
private final class RealBro {
    private let process = Process(), input = Pipe(), output = Pipe()
    private var buffer = Data()
    private var answers: [String: Any] = [:]
    private weak var server: FakeBro?

    init?(_ server: FakeBro) {
        self.server = server
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["node", tests.appendingPathComponent("bro_task_contract.mjs").path,
                             tests.deletingLastPathComponent().appendingPathComponent("voice/bro-task-models.patch").path]
        process.standardInput = input
        process.standardOutput = output
        output.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            DispatchQueue.main.async { self?.received(data) }
        }
        guard (try? process.run()) != nil else { return nil }
        // env ends at once when there is no node
        if ask(["test": "started"], "started") == nil { return nil }
    }

    func stop() { output.fileHandleForReading.readabilityHandler = nil; process.terminate() }
    func write(_ bytes: Data) { input.fileHandleForWriting.write(bytes + Data("\n".utf8)) }
    func say(_ o: [String: Any]) { write(try! JSONSerialization.data(withJSONObject: o)) }

    func ask(_ o: [String: Any], _ answer: String) -> Any? {
        answers[answer] = nil
        say(o)
        let deadline = Date().addingTimeInterval(10)
        while answers[answer] == nil, process.isRunning, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        return answers[answer]
    }

    private func received(_ data: Data) {
        buffer.append(data)
        while let end = buffer.firstIndex(of: 0x0a) {
            let line = Data(buffer[buffer.startIndex..<end])
            buffer.removeSubrange(buffer.startIndex...end)
            guard let o = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            if o["type"] != nil { server?.send(line) } else { answers.merge(o) { _, new in new } }
        }
    }
}

/// One HTTP answer, over and over.
private final class FakeHTTP {
    let listener: NWListener
    var port: UInt16 { listener.port!.rawValue }
    var request = ""
    var status = "200 OK"

    init(body: String) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        var up = false
        listener.stateUpdateHandler = { if case .ready = $0 { up = true } }
        listener.newConnectionHandler = { [weak self] c in
            c.start(queue: .main)
            c.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
                guard let self else { return }
                self.request = String(decoding: data ?? Data(), as: UTF8.self)
                let reply = "HTTP/1.1 \(self.status)\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                c.send(content: Data(reply.utf8), completion: .contentProcessed { _ in c.cancel() })
            }
        }
        listener.start(queue: .main)
        let deadline = Date().addingTimeInterval(5)
        while !up, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        if !up { throw CocoaError(.fileReadUnknown) }
    }
}
