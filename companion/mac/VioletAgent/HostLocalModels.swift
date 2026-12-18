// The Mac's own hold on the local models, with no phone and no emulator: one place among the Inkling server's
// users, and one loading of the shared speech models. The processes themselves stay where they were (NanoServer,
// VoiceAgent's speech process); a phone's agent is one more user of both. MacLocalModels.swift has the rules.
import Foundation

final class HostLocalModels {
    /// The Mac's own loading of the speech models.
    enum Speech: Equatable {
        case off, starting, ready
        case failed(LocalModelFailure.Kind)
    }

    private let repo: URL
    private let support: URL
    private var inkling: NanoServer?
    private var warm: Process?
    private(set) var speech: Speech = .off
    /// why the Mac's last Inkling start ended, until the next one
    private(set) var inklingFailure: LocalModelFailure.Kind?

    var onChange: () -> Void = {}
    var log: (String) -> Void = { _ in }
    /// a phone's own voice is using the speech process right now
    var phoneUsingSpeech: () -> Bool = { false }

    init(repo: URL, support: URL) {
        self.repo = repo
        self.support = support
    }

    var holdsInkling: Bool { inkling != nil }
    var inklingReady: Bool { inkling?.ready == true }
    var inklingStarting: Bool { inkling?.starting == true }
    var port: Int { inkling?.port ?? NanoServer.defaultPort }
    /// loaded by the Mac, and the process that holds them is still there
    var speechLoaded: Bool { speech == .ready && VoiceAgent.speechDaemonRunning }
    /// something of the Mac's own is running or loading (what a removal would stop)
    func running(_ unit: ModelInstallUnit) -> Bool {
        switch unit {
        case .inkling: return holdsInkling
        case .speechStack: return speech == .starting || speech == .ready
        }
    }

    // MARK: Inkling

    /// the Mac's last speech load failed, and nothing has been started since
    var speechFailed: Bool { if case .failed = speech { return true } else { return false } }

    func startInkling() {
        if let inkling, inkling.ready || inkling.starting { return }
        inkling?.stop()
        inklingFailure = nil
        let server = NanoServer()
        inkling = server
        server.onLog = { [weak self] in self?.log($0) }
        server.onStateChange = { [weak self, weak server] in
            guard let self, let server, self.inkling === server else { return }
            self.onChange()
        }
        server.onReady = { [weak self, weak server] ready in
            guard let self, let server, self.inkling === server else { return }
            if MacLocalModels.afterInklingReport(ready: ready) == .release {
                // read why before leaving: the last user's leaving ends the process and what it knew
                let cause = server.snapshot(probe: InklingAssetProbe.inspect()).lastError
                self.inklingFailure = cause.map(LocalModelFailure.kind) ?? .other
                self.log("Inkling on this Mac is not ready: \(cause ?? "no cause recorded")")
                self.inkling = nil
                server.stop()
            }
            self.onChange()
        }
        server.start(repo: repo, support: support)
        onChange()
    }

    // MARK: Speech

    func startSpeech() {
        guard speech != .starting, !speechLoaded else { return }
        guard let environment = VoiceAgent.environment(repo: repo, support: support) else {
            return failSpeech(.other, why: "no voice environment")
        }
        let socket: URL
        do { socket = try VoiceAgent.startSharedModels(repo: repo, support: support) }
        catch { return failSpeech(.other, why: "the speech process did not start: \(error.localizedDescription)") }
        let process = Process()
        process.executableURL = environment.appendingPathComponent("bin/python")
        process.arguments = ["-m", "violet_voice.warm", socket.path]
        process.currentDirectoryURL = repo.appendingPathComponent("companion/mac/voice")
        var env = ProcessInfo.processInfo.environment
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        process.environment = env
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let said = Pipe()
        process.standardError = said
        process.terminationHandler = { [weak self] ended in
            let words = String(data: said.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            DispatchQueue.main.async {
                guard let self, self.warm === ended else { return }
                self.warm = nil
                if ended.terminationStatus == 0 {
                    self.speech = .ready
                    self.log("speech models loaded on this Mac")
                    self.onChange()
                } else {
                    self.failSpeech(self.speechFailureKind(words), why: words.isEmpty ? "status \(ended.terminationStatus)" : words)
                }
            }
        }
        do { try process.run() } catch {
            return failSpeech(.other, why: "the loader did not run: \(error.localizedDescription)")
        }
        warm = process
        speech = .starting
        onChange()
    }

    /// The loader's own words, or what the speech process wrote as it failed (it says "out of memory" only there).
    private func speechFailureKind(_ words: String) -> LocalModelFailure.Kind {
        let kind = LocalModelFailure.kind(words)
        if kind != .other { return kind }
        let file = support.appendingPathComponent("speech-models.log")
        guard let handle = try? FileHandle(forReadingFrom: file) else { return .other }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > 16_384 ? size - 16_384 : 0)
        let tail = String(data: handle.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return LocalModelFailure.kind(tail)
    }

    private func failSpeech(_ kind: LocalModelFailure.Kind, why: String) {
        log("speech models did not load on this Mac: \(why)")
        SpeechInstalled.forgetIfWeightsMissing(environment: VoiceAgent.environment(repo: repo, support: support), loadError: why)
        speech = .failed(kind)
        // a process that failed to load may hold half of it: the next Start gets a fresh one, unless a phone is
        // talking through this one
        if MacLocalModels.endsSpeechProcessAfterFailedLoad(phoneUsingSpeech: phoneUsingSpeech()) {
            VoiceAgent.stopSharedModels()
        }
        onChange()
    }

    // MARK: stopping

    /// The Mac's own part only. A removal calls this before anything is deleted; the speech process itself is
    /// ended by the removal's next step.
    func stop(_ unit: ModelInstallUnit) {
        switch unit {
        case .inkling:
            let server = inkling
            inkling = nil
            inklingFailure = nil
            server?.stop()
        case .speechStack:
            let loader = warm
            warm = nil
            if loader?.isRunning == true { loader?.terminate() }
            speech = .off
        }
        onChange()
    }

    /// The app is quitting: what stops from here on is not reported to anyone.
    func goQuiet() { onChange = {} }
}
