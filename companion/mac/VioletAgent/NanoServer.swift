// Supervises the local nanoattention Inkling 2 Mini + DFlash2 loopback server
// so one resident model instance powers both Violet conversation and app builds.
import AppKit
import Foundation

/// One user's place at the single local inference process on this port: the Mac itself holds one
/// (HostLocalModels), and so does each phone's agent. The process ends when its last user leaves.
final class NanoServer {
    private static var hosts: [Int: NanoProcess] = [:]
    let port: Int
    var onLog: (String) -> Void = { _ in }
    var onReady: (Bool) -> Void = { _ in }
    var onStateChange: () -> Void = {}
    var ready: Bool { host?.ready == true }
    var starting: Bool { host?.starting == true }
    private var host: NanoProcess?

    static var defaultPort: Int {
        if let raw = ProcessInfo.processInfo.environment["VIOLET_NANO_PORT"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           let parsed = Int(raw), parsed > 0 {
            return parsed
        }
        return AgentIsolation.isIsolated ? AgentIsolation.isolatedNanoPort : 8080
    }

    init(port: Int = NanoServer.defaultPort) {
        self.port = port
    }

    static func liveSnapshot(
        port: Int = NanoServer.defaultPort,
        probe: InklingAssetProbe.Inspection
    ) -> InklingRuntimeSnapshot {
        if let host = hosts[port] {
            return host.snapshot(probe: probe)
        }
        return InklingRuntimeSnapshot(
            port: port,
            starting: false,
            ready: false,
            attachedExternal: false,
            servedModels: [],
            configuredModelID: probe.configuredModelID,
            checkpointLabel: probe.checkpointLabel,
            checkpointInstalled: probe.checkpointInstalled,
            runtimeInstalled: probe.runtimeInstalled,
            hasDraft: probe.hasDraft,
            contextLength: probe.contextLength,
            loopPasses: probe.loopPasses,
            lastError: nil
        )
    }

    /// Sidebar state for the shared runtime, including starts requested by a phone.
    static var inklingState: LocalModelState {
        guard let host = hosts[defaultPort] else { return .off }
        return host.ready ? .running : (host.starting ? .starting : .off)
    }

    static func liveProcessID(
        port: Int = NanoServer.defaultPort
    ) -> pid_t? {
        hosts[port]?.processIdentifier
    }

    func snapshot(probe: InklingAssetProbe.Inspection) -> InklingRuntimeSnapshot {
        host?.snapshot(probe: probe) ?? Self.liveSnapshot(port: port, probe: probe)
    }

    func start(repo: URL, support: URL? = nil) {
        let host = Self.hosts[port] ?? NanoProcess(port: port)
        Self.hosts[port] = host
        self.host = host
        host.clients.add(self)
        if host.ready { complete(true) }
        else if !host.starting { host.start(repo: repo, support: support) }
    }

    fileprivate func complete(_ ready: Bool) {
        let callback = onReady
        callback(ready)
    }

    func stop() {
        guard let host else { return }
        self.host = nil
        host.clients.remove(self)
        onLog = { _ in }
        onReady = { _ in }
        onStateChange = {}
        if host.clients.allObjects.isEmpty {
            host.stop()
            Self.hosts.removeValue(forKey: port)
        }
    }

    deinit { stop() }
}

private final class NanoProcess {
    let port: Int
    let clients = NSHashTable<NanoServer>.weakObjects()
    private(set) var starting = false
    private var stopped = false
    private var generation: UInt64 = 0
    private func onLog(_ message: String) {
        for client in clients.allObjects { client.onLog(message) }
    }
    private func notifyStateChange() {
        for client in clients.allObjects { client.onStateChange() }
    }
    private func onReady(_ ready: Bool) {
        starting = false
        let generation = self.generation
        for client in clients.allObjects {
            guard self.generation == generation else { return }
            client.complete(ready)
        }
        guard self.generation == generation else { return }
        notifyStateChange()
    }

    private var process: Process?
    var processIdentifier: pid_t? {
        guard let process, process.isRunning else { return nil }
        return process.processIdentifier
    }
    private var observer: NSObjectProtocol?
    private var diagnosticTimer: Timer?
    private(set) var ready = false
    private(set) var attachedExternal = false
    private(set) var servedModels: [String] = []
    private(set) var lastError: String?

    init(port: Int) {
        self.port = port
    }

    func snapshot(probe: InklingAssetProbe.Inspection) -> InklingRuntimeSnapshot {
        InklingRuntimeSnapshot(
            port: port,
            starting: starting,
            ready: ready,
            attachedExternal: attachedExternal,
            servedModels: servedModels,
            configuredModelID: probe.configuredModelID,
            checkpointLabel: probe.checkpointLabel,
            checkpointInstalled: probe.checkpointInstalled,
            runtimeInstalled: probe.runtimeInstalled,
            hasDraft: probe.hasDraft,
            contextLength: probe.contextLength,
            loopPasses: probe.loopPasses,
            lastError: lastError
        )
    }

    /// Start nanoattention if not already reachable on `port`.
    func start(repo: URL, support: URL? = nil) {
        generation &+= 1
        let generation = self.generation
        diagnosticTimer?.invalidate()
        diagnosticTimer = nil
        starting = true
        stopped = false
        lastError = nil
        notifyStateChange()
        checkHealth { [weak self] alive, models in
            guard let self, !self.stopped, self.generation == generation else { return }
            if alive {
                self.onLog("NanoServer: verifying existing Inkling server on 127.0.0.1:\(self.port)…")
                self.verifyCompletion { [weak self] result in
                    guard let self, !self.stopped, self.generation == generation else { return }
                    switch result {
                    case .success:
                        self.ready = true
                        self.attachedExternal = true
                        self.servedModels = models
                        self.lastError = nil
                        self.onLog("NanoServer: attached to verified Inkling server on 127.0.0.1:\(self.port)")
                        self.monitorRuntimeFailures()
                        self.onReady(true)
                    case .failure(let error):
                        self.ready = false
                        self.attachedExternal = false
                        self.servedModels = []
                        self.lastError = error.localizedDescription
                        self.onLog("NanoServer: existing Inkling server on 127.0.0.1:\(self.port) failed completion check: \(error.localizedDescription)")
                        self.onReady(false)
                    }
                }
                return
            }
            self.launch(repo: repo, support: support)
        }
    }

    private func launch(repo: URL, support: URL? = nil) {
        let env = ProcessInfo.processInfo.environment
        let fm = FileManager.default
        let assets = InklingAssetProbe.assetsDirectory()
        let runtime = assets.appendingPathComponent(InklingAssetProbe.runtimeDirectoryName, isDirectory: true)
        let adapter = env["VIOLET_NANO_ADAPTER"] ?? runtime.appendingPathComponent("tools/inkling_adapter.py").path
        let binary = env["VIOLET_NANO_BINARY"] ?? runtime.appendingPathComponent("nano").path
        let checkpoint = env["VIOLET_INKLING_SNAPSHOT"] ?? assets.appendingPathComponent("checkpoint").path
        guard fm.isReadableFile(atPath: adapter), fm.isExecutableFile(atPath: binary),
              fm.isReadableFile(atPath: URL(fileURLWithPath: checkpoint).appendingPathComponent("config.json").path) else {
            lastError = "Inkling runtime or checkpoint missing"
            onLog("NanoServer: Inkling runtime or checkpoint is missing from \(assets.path)")
            onReady(false)
            return
        }
        let python = env["VIOLET_NANO_PYTHON"]
            ?? VoiceAgent.environment(repo: repo, support: support)?.appendingPathComponent("bin/python").path
            ?? (support ?? repo.appendingPathComponent("build")).appendingPathComponent("voice-env/bin/python").path
        var args = [adapter]
        if env["VIOLET_NANO_ADAPTER"] == nil {
            args.insert(repo.appendingPathComponent("companion/mac/voice/inkling_server.py").path, at: 0)
        }
        args += [
            checkpoint,
            "--engine", "native",
            "--binary", binary,
            "--loop-passes", env["VIOLET_INKLING_LOOP_PASSES"] ?? "3",
            "--loopcd", "off",
            "--context", env["VIOLET_INKLING_CONTEXT"] ?? "32768",
            "--max-tokens", "4096",
            "--port", String(port),
        ]
        let installedDraft = assets.appendingPathComponent("draft", isDirectory: true)
        let draft = env["VIOLET_DFLASH_SNAPSHOT"] ??
            (fm.isReadableFile(atPath: installedDraft.appendingPathComponent("model.safetensors").path) ? installedDraft.path : "")
        if !draft.isEmpty { args += ["--draft", draft] }
        if let knobs = env["VIOLET_NANO_KNOBS"], !knobs.isEmpty {
            args += ["--knobs", knobs]
        }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: python)
        p.arguments = args
        var childEnv = env
        childEnv["HF_HUB_OFFLINE"] = "1"
        childEnv["PYTHONDONTWRITEBYTECODE"] = "1"
        childEnv["TRANSFORMERS_OFFLINE"] = "1"
        childEnv["PYTHONUNBUFFERED"] = "1"
        p.environment = childEnv
        let log = assets.appendingPathComponent("server.log")
        let output = fm.createFile(atPath: log.path, contents: nil) ? try? FileHandle(forWritingTo: log) : nil
        defer { try? output?.close() }
        p.standardOutput = output ?? FileHandle.nullDevice
        p.standardError = output ?? FileHandle.nullDevice
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async {
                guard let self, self.process === proc else { return }
                self.stop()
                self.lastError = "Inkling server stopped (status \(proc.terminationStatus))"
                self.onLog("NanoServer stopped (status \(proc.terminationStatus)). See \(log.path)")
                self.notifyStateChange()
                self.onReady(false)
            }
        }
        do {
            try p.run()
            process = p
            attachedExternal = false
            onLog("NanoServer: starting Inkling 2 Mini on 127.0.0.1:\(port)…")
            notifyStateChange()
            observer = NotificationCenter.default.addObserver(
                forName: NSApplication.willTerminateNotification, object: nil, queue: .main
            ) { [weak self] _ in self?.stop() }
            pollUntilReady(attempts: 90)
        } catch {
            lastError = "Failed to launch Inkling: \(error.localizedDescription)"
            onLog("NanoServer: failed to launch: \(error.localizedDescription)")
            onReady(false)
        }
    }

    private func pollUntilReady(attempts: Int) {
        let generation = self.generation
        guard let process else { return }
        guard attempts > 0 else {
            lastError = "Timed out waiting for 127.0.0.1:\(port)"
            onLog("NanoServer: timed out waiting for 127.0.0.1:\(port)")
            stop()
            onReady(false)
            return
        }
        checkHealth { [weak self] alive, models in
            guard let self, !self.stopped, self.generation == generation, self.process === process else { return }
            if alive {
                self.onLog("NanoServer: verifying Inkling 2 Mini completion on 127.0.0.1:\(self.port)…")
                self.verifyCompletion { [weak self] result in
                    guard let self, !self.stopped, self.generation == generation, self.process === process else { return }
                    switch result {
                    case .success:
                        self.ready = true
                        self.servedModels = models
                        self.lastError = nil
                        self.onLog("NanoServer: Inkling 2 Mini ready on 127.0.0.1:\(self.port)")
                        self.monitorRuntimeFailures()
                        self.onReady(true)
                    case .failure(let error):
                        let message = error.localizedDescription
                        self.onLog("NanoServer: Inkling 2 Mini completion check failed: \(message)")
                        self.stop()
                        self.lastError = message
                        self.notifyStateChange()
                        self.onReady(false)
                    }
                }
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    guard !self.stopped, self.generation == generation, self.process === process else { return }
                    self.pollUntilReady(attempts: attempts - 1)
                }
            }
        }
    }

    // Observe actual worker failures without submitting extra inference requests.
    private func monitorRuntimeFailures() {
        let generation = self.generation
        diagnosticTimer?.invalidate()
        diagnosticTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self, !self.stopped, self.generation == generation,
                  let url = URL(string: "http://127.0.0.1:\(self.port)/violet/runtime-error") else { return }
            var request = URLRequest(url: url)
            request.timeoutInterval = 2
            request.setValue("Bearer local", forHTTPHeaderField: "Authorization")
            URLSession.shared.dataTask(with: request) { [weak self] data, response, _ in
                guard (response as? HTTPURLResponse)?.statusCode == 200,
                      let data,
                      let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      payload["code"] as? String == "metal_out_of_memory",
                      let message = payload["error"] as? String else { return }
                DispatchQueue.main.async {
                    guard let self, !self.stopped, self.generation == generation, self.lastError != message else { return }
                    self.ready = false
                    self.lastError = message
                    self.onLog("NanoServer: \(message)")
                    self.onReady(false)
                }
            }.resume()
        }
    }

    private func checkHealth(_ done: @escaping (Bool, [String]) -> Void) {
        guard let url = URL(string: "http://127.0.0.1:\(port)/v1/models") else { return done(false, []) }
        var req = URLRequest(url: url)
        req.timeoutInterval = 1.5
        req.setValue("Bearer local", forHTTPHeaderField: "Authorization")
        let model = ProcessInfo.processInfo.environment["VIOLET_NANO_MODEL"] ?? "flint"
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            let ids = data.flatMap { try? JSONDecoder().decode(Models.self, from: $0) }?.data.map(\.id) ?? []
            let ok = (resp as? HTTPURLResponse)?.statusCode == 200 && ids.contains(model)
            DispatchQueue.main.async { done(ok, ids) }
        }.resume()
    }

    private func verifyCompletion(_ done: @escaping (Result<Void, Error>) -> Void) {
        let model = ProcessInfo.processInfo.environment["VIOLET_NANO_MODEL"] ?? "flint"
        Self.runCompletionProbe(port: port, model: model, timeout: 60.0, done: done)
    }

    static func runCompletionProbe(
        port: Int,
        model: String,
        timeout: TimeInterval = 60.0,
        attempt: Int = 0,
        done: @escaping (Result<Void, Error>) -> Void
    ) {
        guard let url = URL(string: "http://127.0.0.1:\(port)/v1/chat/completions") else {
            return DispatchQueue.main.async {
                done(.failure(ProbeError("invalid completion URL")))
            }
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = timeout
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer local", forHTTPHeaderField: "Authorization")
        let body: [String: Any] = [
            "model": model,
            "messages": [["role": "user", "content": "Say ok."]],
            "temperature": 0.0,
            "max_tokens": 8,
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        URLSession.shared.dataTask(with: req) { data, resp, error in
            let statusCode = (resp as? HTTPURLResponse)?.statusCode
            let validPayload = data.map(Self.isValidCompletionPayload) ?? false
            let detail = error?.localizedDescription ?? Self.extractErrorDetail(from: data)
            let outcome = NanoProbePolicy.classify(
                statusCode: statusCode,
                validPayload: validPayload,
                errorDetail: detail,
                attempt: attempt
            )
            DispatchQueue.main.async {
                switch outcome {
                case .ready:
                    done(.success(()))
                case .busyButHealthy:
                    // Models/HTTP busy alone cannot overturn a confirmed worker failure.
                    var diagnostic = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/violet/runtime-error")!)
                    diagnostic.timeoutInterval = 2
                    diagnostic.setValue("Bearer local", forHTTPHeaderField: "Authorization")
                    URLSession.shared.dataTask(with: diagnostic) { data, _, _ in
                        let payload = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                        DispatchQueue.main.async {
                            if payload?["code"] as? String == "metal_out_of_memory",
                               let message = payload?["error"] as? String {
                                done(.failure(ProbeError(message)))
                            } else {
                                done(.success(()))
                            }
                        }
                    }.resume()
                case .retryBusy(let delay):
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                        Self.runCompletionProbe(port: port, model: model, timeout: timeout, attempt: attempt + 1, done: done)
                    }
                case .failed(let message):
                    done(.failure(ProbeError(message)))
                }
            }
        }.resume()
    }

    private static func isValidCompletionPayload(_ data: Data) -> Bool {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = obj["choices"] as? [[String: Any]],
              let first = choices.first,
              first["message"] is [String: Any] else {
            return false
        }
        return true
    }

    private static func extractErrorDetail(from data: Data?) -> String? {
        guard let data, !data.isEmpty else { return nil }
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let err = obj["error"] as? [String: Any], let msg = err["message"] as? String, !msg.isEmpty {
                return msg
            }
            if let msg = obj["error"] as? String, !msg.isEmpty {
                return msg
            }
        }
        let raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (raw?.isEmpty == false) ? raw : nil
    }

    private struct ProbeError: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    private struct Models: Decodable {
        struct Model: Decodable { let id: String }
        let data: [Model]
    }

    func stop() {
        stopped = true
        generation &+= 1
        diagnosticTimer?.invalidate()
        diagnosticTimer = nil
        starting = false
        if let observer { NotificationCenter.default.removeObserver(observer); self.observer = nil }
        if process?.isRunning == true { process?.terminate() }
        process = nil
        ready = false
        attachedExternal = false
        servedModels = []
        notifyStateChange()
    }
}
