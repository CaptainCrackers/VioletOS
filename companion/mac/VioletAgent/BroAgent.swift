// BroAgent: bridges Violet Agent.app's Moto audio & control stream into the
// local pixel-voice (Bro) server over wss://127.0.0.1:9443/violet/voice.
//
// Lifecycle:
// - Stays in lightweight Standby when idle (no OpenAI Live session running).
// - Wakes automatically when the Moto sends real speech (non-zero gated PCM)
//   or when the user types a message in the Mac window.
// - When a session ends (session.closed / normal close 1000), returns to
//   Standby with a short echo cooldown instead of auto-restarting.
import Foundation

final class BroAgent: NSObject, VoiceBackend, URLSessionDelegate, URLSessionWebSocketDelegate {
    var onBus: ([String: Any]) -> Void = { _ in }
    var onControl: ([String: Any]) -> Void = { _ in }
    var onPCM: (UInt32, Data) -> Void = { _, _ in }
    var onCall: (Int, String, [String: Any]) -> Void = { _, _, _ in }
    var onBuild: (Int, String) -> Void = { _, _ in }
    var onBuildUpdate: (Int, String) -> Void = { _, _ in }
    var onBuildCancel: (Int) -> Void = { _ in }
    var onFailed: (String) -> Void = { _ in }
    var onStateChange: () -> Void = {}
    /// Each session says which list of task models its server has; nil: this server takes no model for its tasks.
    var onTaskModels: (String?) -> Void = { _ in }
    /// Bro refused the model chosen for its tasks, and why.
    var onRouteRejected: (ModelRoute, String) -> Void = { _, _ in }
    private(set) var ready = false

    /// the model chosen for the tasks (nil: Bro's own setting); every session is told before anything is asked of it
    private var taskRoute: ModelRoute?
    private var takesTaskRoute = false
    /// Bro holds the route it was told as refused, for the rest of the session: only telling it again has it looked at anew
    private var routeRefused = false
    /// what each request was sent with, and what each running task runs on
    private var askedRoutes: [String: ModelRoute] = [:], runningTasks: [String: ModelRoute] = [:]
    /// requests that did not run: their result says so, and they can be sent again
    private var notRun = Set<String>()

    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var wsReady = false
    private var connecting = false
    private var isMuted = false
    private var stopped = false
    private var phoneOnline = false
    private var startedAt = Date()
    private var wakeCooldownUntil = Date.distantPast
    private var heartbeatTimer: Timer?
    private var silenceTimer: Timer?
    private var lastAudioSentAt = Date.distantPast
    private var lastFeedAt = Date.distantPast
    private var pendingTexts: [(id: String, text: String, origin: TurnOrigin)] = []
    private var textRepliesPending = 0
    /// typed messages Bro has not yet given a request id, in the order sent: it answers each with one, in that order
    private var sentTexts: [String] = []
    /// whose answer a request is, by its request id; kept when it is answered, so late news takes no other's place
    private var textRequests: [String: String] = [:]
    private var textSeq = 0
    private var lastUplinkSendUptime: TimeInterval = 0
    private var uplinkBackoffUntilUptime: TimeInterval = 0
    private var inFlightUplinkSends = 0
    private var voiceActivityToken: NSObjectProtocol?

    // Audio uplink state: 16 kHz s16le -> AGC -> 24 kHz s16le -> strict 1.00x paced 100 ms chunks
    private var recentPeak: Float = 0.01
    private var gain: Float = 8
    private var lastSample: Float = 0
    private var uplinkBuffer = Data()
    private let uplinkChunkBytes = 4800        // 100 ms at 24 kHz mono s16le
    private let maxUplinkBufferBytes = 4800 * 6 // cap queue at 600 ms to keep latency low & never burst

    // Transcript & playback state
    private var segment: UInt32 = 1
    private var speaking = false
    private var lastRole = ""
    private var userBuffer = ""
    private var assistantBuffer = ""
    private var replySeq = 0
    private var currentReplyId = "bro-0"

    // Downlink audio jitter buffer, silence gate, & loudness boost:
    // OpenAI Live streams 24 kHz PCM continuously (even when silent/comfort-noise).
    // Gate out silent deltas so we never flood Moto's UDP link or keep Moto's
    // speaker/echo-gate locked on when Bro isn't speaking.
    private var downlinkBuffer = Data()
    private var downlinkFlushWork: DispatchWorkItem?
    private var speakerReleaseWork: DispatchWorkItem?
    private var downlinkPrebuffered = false
    private var downlinkHangover = 0            // 100 ms OpenAI Live chunks of natural speech tail
    private let downlinkSpeechThreshold: Float = 0.008 // ~-42 dBFS raw OpenAI Live peak (blocks silence, keeps soft consonants)
    private let downlinkPrebufferBytes = 14400  // 300 ms opening jitter cushion @ 24 kHz s16le
    private let downlinkStreamBytes = 9600      // 200 ms chunks (2 x 4800B OpenAI Live deltas = 5 records/sec, 3x fewer audio_report ACKs)
    // 3-stage Broadcast Speech Chain @ 24 kHz mono (zero static tanh overdrive):
    //   Stage 1: 120 Hz 2nd-order Butterworth HPF + subtle +2.2 dB @ 2.8 kHz presence bell (TDF-II)
    //   Stage 2: True-RMS 4:1 soft-knee vocal compressor (preGain 4.5x / +13.1 dB, -10.3 dBFS target)
    //   Stage 3: Peak-hold brickwall limiter (0.88 / -1.1 dBFS linear ceiling, 0.94 / -0.5 dBFS C1 catch)
    private let downlinkPreGain: Float = 4.5        // +13.1 dB nominal vocal lift (noise-floor guarded)
    private var hpfZ1: Float = 0                    // Stage 1a: 120 Hz Butterworth HPF TDF-II state
    private var hpfZ2: Float = 0
    private var eqZ1: Float = 0                     // Stage 1b: +2.2 dB @ 2.8 kHz presence bell state
    private var eqZ2: Float = 0
    private var compRms2: Float = 0                 // Stage 2: 15 ms true-RMS energy tracker
    private var compGainEnv: Float = 1.0            // Stage 2: smoothed 4:1 compressor gain reduction (<= 1.0)
    private var downlinkEnv: Float = 0              // Stage 3: 24 kHz peak-hold envelope for linear limiting
    private var downlinkHold: Int = 0               // Stage 3: 2 ms hold (48 samples @ 24 kHz) eliminates ripple
    private var lastPartialSentAt = Date.distantPast
    private var lastStatusSent = ""
    private var lastModelLabel = "Bro"
    private var suppressDownlinkUntilNextTurn = false
    private var suppressedSilentChunks = 0
    private var speakMacReplies = false
    private var currentTurnOrigin: TurnOrigin = .phone
    private var suppressDownlinkForMacText = false
    private var buildOrigins: [Int: TurnOrigin] = [:]
    private var silentTranscriptFlushWork: DispatchWorkItem?

    static func defaultEndpointString() -> String {
        ProcessInfo.processInfo.environment["BRO_VOICE_URL"] ?? "wss://127.0.0.1:9443/violet/voice"
    }

    private static let maxPairTokenBytes = 65_536

    private static var fallbackTokenPath: URL {
        URL(fileURLWithPath: NSHomeDirectory() + "/.config/pixel-voice/pair-token")
    }

    static func resolvedTokenPath(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        if let raw = environment["BRO_PAIR_TOKEN_PATH"] {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let expanded = (trimmed as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded)
        }
        return fallbackTokenPath
    }

    static func readPairToken(at url: URL?) -> String? {
        guard let url else { return nil }
        let resolved = url.resolvingSymlinksInPath()
        guard let values = try? resolved.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true,
              (values.fileSize ?? 0) <= maxPairTokenBytes,
              let raw = try? String(contentsOf: resolved, encoding: .utf8) else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func hasPairToken(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        readPairToken(at: resolvedTokenPath(environment: environment)) != nil
    }

    /// GET /violet/task-models on the server the voice socket is on.
    static func taskModelsURL(endpoint: String = defaultEndpointString(), refresh: Bool) -> URL? {
        guard var parts = URLComponents(string: endpoint) else { return nil }
        parts.scheme = parts.scheme == "ws" || parts.scheme == "http" ? "http" : "https"
        parts.path = "/violet/task-models"
        parts.query = refresh ? "refresh=1" : nil
        return parts.url
    }

    /// The models Bro offers for its tasks. Starts no session; answers on the main thread.
    static func fetchTaskModels(refresh: Bool, endpoint: String = defaultEndpointString(), tokenPath: URL? = resolvedTokenPath(),
                                _ done: @escaping (Result<BroTaskModels, BroListProblem>) -> Void) {
        guard let token = readPairToken(at: tokenPath), let url = taskModelsURL(endpoint: endpoint, refresh: refresh) else {
            return DispatchQueue.main.async { done(.failure(.refused)) }
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        let session = URLSession(configuration: cfg, delegate: LoopbackTrust(), delegateQueue: .main)
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        session.dataTask(with: request) { body, response, _ in
            done(BroListProblem.read(status: (response as? HTTPURLResponse)?.statusCode, body: body))
        }.resume()
        session.finishTasksAndInvalidate()
    }

    private let endpointURL: URL = {
        let raw = BroAgent.defaultEndpointString()
        return URL(string: raw) ?? URL(string: "wss://127.0.0.1:9443/violet/voice")!
    }()

    private var tokenPath: URL? { Self.resolvedTokenPath() }

    private let buildReceipt: URL
    var hasActiveCall: Bool { task != nil }

    init(buildReceipt: URL) {
        self.buildReceipt = buildReceipt
    }

    func telemetrySnapshot(selected: Bool, activity: String, error: String? = nil) -> BroRuntimeSnapshot {
        BroRuntimeSnapshot(
            selected: selected,
            hasPairToken: Self.readPairToken(at: tokenPath) != nil,
            endpoint: endpointURL.absoluteString,
            connecting: connecting,
            connected: wsReady,
            ready: ready,
            muted: isMuted,
            speaking: speaking,
            modelLabel: lastModelLabel,
            activity: activity,
            error: error
        )
    }

    func start() -> Bool {
        stopped = false
        ready = true
        enterStandby(cooldown: 0, note: "Standby — tap Violet orb to start")
        return true
    }

    private func enterStandby(cooldown: TimeInterval, note: String) {
        disconnectSocket()
        wakeCooldownUntil = Date().addingTimeInterval(cooldown)
        ready = !stopped
        onBus(["kind": "ready", "seconds": "0", "backend": "bro", "model": note,
               "stateLabel": "Bro is in standby — tap Violet orb to talk"])
        onBus(["kind": "status", "state": "listening"])
        onStateChange()
    }

    private func connect() {
        guard !stopped, !connecting, task == nil else { return }
        let resolvedPath = tokenPath
        guard let token = Self.readPairToken(at: resolvedPath) else {
            finishInterruptedTextTurns()
            let pathNote = resolvedPath?.path ?? "BRO_PAIR_TOKEN_PATH (empty)"
            onFailed("Missing pixel-voice pair token at \(pathNote)")
            return
        }

        connecting = true
        startedAt = Date()
        lastUplinkSendUptime = 0
        uplinkBackoffUntilUptime = 0
        inFlightUplinkSends = 0
        if voiceActivityToken == nil {
            voiceActivityToken = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                reason: "Active Bro voice session"
            )
        }
        onStateChange()
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        let s = URLSession(configuration: cfg, delegate: self, delegateQueue: .main)
        session = s

        var req = URLRequest(url: endpointURL)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let receipt = try? Data(contentsOf: buildReceipt), receipt.count <= 2048 {
            req.setValue(receipt.base64EncodedString(), forHTTPHeaderField: "X-Violet-Build-Receipt")
        }
        let ws = s.webSocketTask(with: req)
        task = ws
        ws.resume()
        receiveNext()
        startHeartbeat()
    }

    private func disconnectSocket() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        silenceTimer?.invalidate()
        silenceTimer = nil
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        session?.invalidateAndCancel()
        session = nil
        wsReady = false
        takesTaskRoute = false
        routeRefused = false
        askedRoutes.removeAll()
        runningTasks.removeAll()
        notRun.removeAll()
        sentTexts.removeAll()
        textRequests.removeAll()
        connecting = false
        isMuted = false
        speaking = false
        lastUplinkSendUptime = 0
        uplinkBackoffUntilUptime = 0
        inFlightUplinkSends = 0
        if let token = voiceActivityToken {
            ProcessInfo.processInfo.endActivity(token)
            voiceActivityToken = nil
        }
        uplinkBuffer.removeAll(keepingCapacity: true)
        downlinkFlushWork?.cancel()
        downlinkFlushWork = nil
        speakerReleaseWork?.cancel()
        speakerReleaseWork = nil
        downlinkBuffer.removeAll(keepingCapacity: true)
        downlinkPrebuffered = false
        downlinkHangover = 0
        resetDownlinkDSP()
        suppressDownlinkUntilNextTurn = false
        suppressedSilentChunks = 0
        suppressDownlinkForMacText = false
        silentTranscriptFlushWork?.cancel()
        silentTranscriptFlushWork = nil
        onStateChange()
    }

    private func startHeartbeat() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 4.5, repeats: true) { [weak self] _ in
            guard let self, !self.stopped, let ws = self.task else { return }
            ws.sendPing { error in
                if error != nil {
                    DispatchQueue.main.async { self.handleEnd("Bro WebSocket ping failed", cooldown: 2.5) }
                }
            }
        }
        // Strict <= 1.00x real-time uplink pacer (max one 100 ms chunk per 100 ms),
        // guarded by monotonic uptime and in-flight WebSocket backpressure so macOS
        // timer coalescing or loopback stalls can never burst > 1.2x real-time into OpenAI Live.
        // Never zero-pads a partial chunk mid-word when Moto audio arrives with jitter;
        // only pads silence after 250 ms without new Moto audio so VAD detects end-of-turn cleanly.
        silenceTimer?.invalidate()
        let pacer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self, self.wsReady, !self.stopped else { return }
            let nowUptime = ProcessInfo.processInfo.systemUptime
            guard nowUptime >= self.uplinkBackoffUntilUptime else {
                // Drop stale queued audio during rate-limit backoff so we never burst on resume.
                if self.uplinkBuffer.count > self.uplinkChunkBytes {
                    self.uplinkBuffer.removeFirst(self.uplinkBuffer.count - self.uplinkChunkBytes)
                }
                return
            }
            guard self.lastUplinkSendUptime == 0 || (nowUptime - self.lastUplinkSendUptime) >= 0.098 else {
                return
            }
            guard self.inFlightUplinkSends < 2 else {
                // Loopback/upstream stalled: drop oldest excess PCM instead of piling up a burst.
                if self.uplinkBuffer.count > self.uplinkChunkBytes {
                    self.uplinkBuffer.removeFirst(self.uplinkBuffer.count - self.uplinkChunkBytes)
                }
                return
            }
            let chunk: Data
            if self.isMuted {
                // Match PixelVoiceWatch.swift: keep OpenAI Live's input audio clock ticking
                // with zeroed silence while muted so VAD never stalls waiting for trailing silence.
                chunk = Data(count: self.uplinkChunkBytes)
            } else if self.uplinkBuffer.count >= self.uplinkChunkBytes {
                chunk = Data(self.uplinkBuffer.prefix(self.uplinkChunkBytes))
                self.uplinkBuffer.removeFirst(self.uplinkChunkBytes)
            } else if Date().timeIntervalSince(self.lastFeedAt) >= 0.25 {
                if !self.uplinkBuffer.isEmpty {
                    var padded = self.uplinkBuffer
                    self.uplinkBuffer.removeAll(keepingCapacity: true)
                    padded.append(Data(count: self.uplinkChunkBytes - padded.count))
                    chunk = padded
                } else {
                    chunk = Data(count: self.uplinkChunkBytes)
                }
            } else {
                // Mid-stream jitter: wait one tick for the rest of the 100 ms frame instead of chopping words
                return
            }
            self.lastUplinkSendUptime = nowUptime
            self.lastAudioSentAt = Date()
            self.sendUplinkAudio(chunk)
        }
        pacer.tolerance = 0.005
        silenceTimer = pacer
    }

    private func sendText(_ id: String, _ text: String) {
        sentTexts.append(id)
        sendJSON(["type": "violet.text", "text": text])
    }

    /// The typed message a request is for.
    private func textID(_ request: String) -> String {
        if textRequests[request] == nil, !sentTexts.isEmpty { textRequests[request] = sentTexts.removeFirst() }
        return textRequests[request] ?? request
    }

    private func textStatus(_ state: String, detail: String = "") {
        onBus(["kind": "text_status", "state": state, "detail": detail])
    }

    private func finishInterruptedTextTurns() {
        guard textRepliesPending > 0 else { return }
        pendingTexts.removeAll()
        textRepliesPending = 0
        textStatus("interrupted")
    }

    // MARK: the model for the tasks

    func setTaskRoute(_ route: ModelRoute?) {
        guard route != taskRoute || routeRefused else { return }
        taskRoute = route
        guard wsReady, sendTaskRoute() else { return }
        if let running = runningTasks.values.first(where: { $0.model != route?.model }) {
            taskNotice("Bro is finishing a task with \(CatalogModel.displayName(running.model)). "
                       + "\(route.map { CatalogModel.displayName($0.model) } ?? "Bro’s own setting") takes the next one.")
        }
    }

    /// Tells Bro a route it refused once more, now that it may be able to take it.
    func retryTaskRoute() {
        if wsReady, routeRefused { _ = sendTaskRoute() }
    }

    /// False when the server cannot take the model that was chosen: the session ends there, with nothing asked of it.
    private func sendTaskRoute() -> Bool {
        routeRefused = false
        if takesTaskRoute {
            sendJSON(["type": "violet.task_route", "v": 1, "route": taskRoute?.json ?? NSNull()])
        } else if taskRoute != nil {
            // what was typed on the Mac goes back in line there; a phone is told, and keeps its own
            let unsent = pendingTexts.filter { $0.origin == .macText }.map(\.text)
            pendingTexts.removeAll()
            textRepliesPending = 0
            onBus(["kind": "refused", "unsent": unsent,
                   "text": "This Bro server can’t use the model you chose. Choose Bro’s own setting or update the server."])
            handleEnd("model not available", cooldown: 0)
            return false
        }
        return true
    }

    private func taskNotice(_ text: String?) { onBus(["kind": "model_notice", "text": text ?? ""]) }

    private static func routeProblem(_ reason: String?, _ route: ModelRoute?) -> String {
        if reason == "busy_timeout" { return "Bro was busy with another task, so this didn’t run. Send it again when Bro is free." }
        if reason == "unchecked" { return "Couldn’t check Bro’s models. Refresh to try again." }
        if reason == "start_failed" { return "Bro couldn’t start this task. Send it again." }
        let name = route.map { CatalogModel.displayName($0.model) } ?? "the model you chose"
        return reason == "provider_conflict"
            ? "Bro is set to a model that isn’t from OpenAI, so it can’t use \(name). Choose Bro’s own setting."
            : "Bro can’t use \(name) right now. Choose another model."
    }

    /// Cleanly ends the active Bro session and returns to Standby (never auto-restarts).
    private func handleEnd(_ why: String, cooldown: TimeInterval) {
        guard !stopped else { return }
        flushUserTurnIfNeeded()
        flushAssistantTurnIfNeeded()
        if speaking {
            speaking = false
            segment &+= 1
            onControl(["type": "stop"])
        }
        finishInterruptedTextTurns()
        enterStandby(cooldown: cooldown, note: "Standby (\(why))")
    }

    private func sendUplinkAudio(_ chunk: Data) {
        guard let ws = task,
              let data = try? JSONSerialization.data(withJSONObject: [
                "type": "session.input_audio.append",
                "audio": chunk.base64EncodedString()
              ]),
              let text = String(data: data, encoding: .utf8) else { return }
        inFlightUplinkSends += 1
        ws.send(.string(text)) { [weak self] error in
            DispatchQueue.main.async {
                guard let self else { return }
                self.inFlightUplinkSends = max(0, self.inFlightUplinkSends - 1)
                if let error, self.task === ws {
                    self.handleEnd(error.localizedDescription, cooldown: 2.5)
                }
            }
        }
    }

    private func sendJSON(_ obj: [String: Any]) {
        guard let ws = task, let data = try? JSONSerialization.data(withJSONObject: obj),
              let text = String(data: data, encoding: .utf8) else { return }
        ws.send(.string(text)) { [weak self] error in
            if let error {
                // a session that already ended says nothing about the one open now
                DispatchQueue.main.async { if let self, self.task === ws { self.handleEnd(error.localizedDescription, cooldown: 2.5) } }
            }
        }
    }

    private func receiveNext() {
        guard let ws = task else { return }
        ws.receive { [weak self] result in
            DispatchQueue.main.async {
                guard let self, !self.stopped, self.task === ws else { return }
                switch result {
                case .success(let message):
                    switch message {
                    case .string(let text): self.handleMessage(text)
                    case .data(let data):
                        if let text = String(data: data, encoding: .utf8) { self.handleMessage(text) }
                    @unknown default: break
                    }
                    self.receiveNext()
                case .failure(let error):
                    if self.task != nil {
                        self.handleEnd(error.localizedDescription, cooldown: 2.5)
                    }
                }
            }
        }
    }

    private func flushUserTurnIfNeeded() {
        let trimmed = userBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        userBuffer = ""
        onBus(["kind": "user_turn", "text": trimmed])
    }

    private func flushAssistantTurnIfNeeded(interrupted: Bool = false) {
        let trimmed = assistantBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        assistantBuffer = ""
        onBus(["kind": "assistant_turn", "id": currentReplyId, "text": trimmed, "interrupted": interrupted])
    }

    private func rawPeakPCM(_ pcm24k: Data) -> Float {
        let count = pcm24k.count / 2
        guard count > 0 else { return 0 }
        var peak: Float = 0
        pcm24k.withUnsafeBytes { raw in
            let s = raw.bindMemory(to: Int16.self)
            for i in 0..<count {
                let v = abs(Float(Int16(littleEndian: s[i]))) / 32768.0
                if v > peak { peak = v }
            }
        }
        return peak
    }

    private func resetDownlinkDSP() {
        hpfZ1 = 0
        hpfZ2 = 0
        eqZ1 = 0
        eqZ2 = 0
        compRms2 = 0
        compGainEnv = 1.0
        downlinkEnv = 0
        downlinkHold = 0
    }

    /// Clean 3-stage Broadcast Speech Chain @ 24 kHz mono (zero static tanh overdrive):
    /// 1) 120 Hz 2nd-order Butterworth HPF + subtle +2.2 dB @ 2.8 kHz presence bell (TDF-II)
    /// 2) True-RMS 4:1 soft-knee vocal compressor (+13.1 dB nominal lift, noise-floor guarded < 0.008)
    /// 3) Peak-hold envelope brickwall limiter targeting -1.1 dBFS (0.88) with C1 catch at -0.5 dBFS (0.94).
    private func boostDownlinkPCM(_ pcm24k: Data) -> Data {
        let count = pcm24k.count / 2
        var out = Data(count: count * 2)

        // Stage 1a: 120 Hz 2nd-order Butterworth HPF @ 24 kHz (Q = 1/sqrt(2), TDF-II)
        let hpfB0: Float =  0.9780305
        let hpfB1: Float = -1.9560610
        let hpfB2: Float =  0.9780305
        let hpfA1: Float = -1.9555782
        let hpfA2: Float =  0.9565437

        // Stage 1b: Subtle +2.2 dB presence bell @ 2.8 kHz (Q = 0.7 @ 24 kHz, TDF-II)
        let eqB0: Float =  1.0854137
        let eqB1: Float = -1.0458744
        let eqB2: Float =  0.3219491
        let eqA1: Float = -1.0458744
        let eqA2: Float =  0.4073628

        // Stage 2: True-RMS 4:1 soft-knee vocal compressor + noise-floor guard
        let preGain = downlinkPreGain        // 4.5x (+13.1 dB) nominal speech lift
        let compThreshDb: Float = -10.3      // ~0.305 linear target loudness
        let compKneeDb: Float = 4.0          // +/-2 dB smooth C1 soft knee
        let compHalfKnee: Float = 2.0
        let compSlope: Float = 0.75          // 4:1 ratio (1 - 1/4)
        let rmsCoeff: Float = 0.002774       // ~15 ms symmetric true-RMS window @ 24 kHz
        let compAtk: Float = 0.003466        // ~12 ms gain-reduction attack @ 24 kHz
        let compRel: Float = 0.0002976       // ~140 ms smooth gain release @ 24 kHz
        let noiseLow: Float = 0.002          // -54 dBFS: 1.0x (zero noise pumping)
        let noiseHigh: Float = 0.008         // -42 dBFS: full preGain

        // Stage 3: Peak-hold brickwall limiter
        let ceilLevel: Float = 0.88          // -1.1 dBFS linear limiter ceiling
        let hardCeil: Float = 0.94           // -0.5 dBFS C1 soft safety catch
        let head = hardCeil - ceilLevel

        var z1 = hpfZ1
        var z2 = hpfZ2
        var ez1 = eqZ1
        var ez2 = eqZ2
        var rms2 = compRms2
        var cGain = compGainEnv
        var env = downlinkEnv
        var hold = downlinkHold

        pcm24k.withUnsafeBytes { raw in
            out.withUnsafeMutableBytes { dst in
                let s = raw.bindMemory(to: Int16.self)
                let d = dst.bindMemory(to: Int16.self)
                for i in 0..<count {
                    var x = Float(Int16(littleEndian: s[i])) / 32768.0

                    // Stage 1a: 120 Hz Butterworth HPF (strips sub-120 Hz plosive breath thumps)
                    let hp = hpfB0 * x + z1
                    z1 = hpfB1 * x - hpfA1 * hp + z2
                    z2 = hpfB2 * x - hpfA2 * hp
                    x = hp

                    // Stage 1b: Gentle +2.2 dB vocal presence bell @ 2.8 kHz
                    let eq = eqB0 * x + ez1
                    ez1 = eqB1 * x - eqA1 * eq + ez2
                    ez2 = eqB2 * x - eqA2 * eq
                    x = eq

                    // Stage 2: True-RMS 4:1 soft-knee compressor + noise-floor guarded makeup
                    let sq = x * x
                    rms2 += (sq - rms2) * rmsCoeff
                    let rmsRaw = sqrtf(max(rms2, 0))

                    let effectivePreGain: Float
                    if rmsRaw <= noiseLow {
                        effectivePreGain = 1.0
                    } else if rmsRaw < noiseHigh {
                        let t = (rmsRaw - noiseLow) / (noiseHigh - noiseLow)
                        let smooth = t * t * (3.0 - 2.0 * t)
                        effectivePreGain = 1.0 + (preGain - 1.0) * smooth
                    } else {
                        effectivePreGain = preGain
                    }

                    let rmsPre = rmsRaw * effectivePreGain
                    var targetComp: Float = 1.0
                    if rmsPre > 1e-6 {
                        let levelDb = 20.0 * log10f(rmsPre)
                        let over = levelDb - compThreshDb
                        if over > -compHalfKnee {
                            let grDb: Float
                            if over < compHalfKnee {
                                let u = over + compHalfKnee
                                grDb = -compSlope * (u * u) / (2.0 * compKneeDb)
                            } else {
                                grDb = -compSlope * over
                            }
                            targetComp = powf(10.0, grDb / 20.0)
                        }
                    }
                    let cCoeff = targetComp < cGain ? compAtk : compRel
                    cGain += (targetComp - cGain) * cCoeff
                    x *= effectivePreGain * cGain

                    // Stage 3: Peak-hold envelope brickwall limiter (pure linear gain, zero ripple)
                    let mag = abs(x)
                    if mag >= env {
                        env += (mag - env) * 0.25   // ~0.17 ms fast attack @ 24 kHz
                        hold = 48                    // 2.0 ms peak-hold eliminates vocal ripple
                    } else if hold > 0 {
                        hold -= 1
                    } else {
                        env += (mag - env) * 0.0005 // ~83 ms smooth release
                    }
                    if env > ceilLevel {
                        x *= ceilLevel / env
                    }
                    // C1 soft safety catch for the first <0.2 ms of an instantaneous transient
                    let ax = abs(x)
                    if ax > ceilLevel {
                        let over = ax - ceilLevel
                        let shaped = ceilLevel + (head * over) / (over + head)
                        x = x < 0 ? -shaped : shaped
                    }
                    if !x.isFinite { x = 0 }
                    d[i] = Int16(max(-32700, min(32700, x * 32767.0))).littleEndian
                }
            }
        }

        hpfZ1 = z1
        hpfZ2 = z2
        eqZ1 = ez1
        eqZ2 = ez2
        compRms2 = rms2
        compGainEnv = cGain
        downlinkEnv = env
        downlinkHold = hold
        return out
    }

    private func emitStatus(_ state: String) {
        guard state != lastStatusSent else { return }
        lastStatusSent = state
        onBus(["kind": "status", "state": state])
    }

    private func finishDownlinkTurn() {
        downlinkFlushWork?.cancel()
        downlinkFlushWork = nil
        if !downlinkBuffer.isEmpty {
            let tail = downlinkBuffer
            downlinkBuffer.removeAll(keepingCapacity: true)
            onPCM(segment, tail)
        }
        downlinkPrebuffered = false
        resetDownlinkDSP()
        if speaking {
            speaking = false
            emitStatus("listening")
            onStateChange()
            // Defer both final bubble flush and speaker release by 650 ms so a brief
            // dramatic breath between sentences never splits one reply into two turns,
            // while releasing /dev/violet/audio promptly once Bro actually stops speaking.
            speakerReleaseWork?.cancel()
            let release = DispatchWorkItem { [weak self] in
                guard let self, !self.speaking, self.downlinkBuffer.isEmpty else { return }
                self.flushAssistantTurnIfNeeded(interrupted: false)
                self.onControl(["type": "stop"])
            }
            speakerReleaseWork = release
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.65, execute: release)
        }
    }

    private func enqueueDownlinkAudio(_ pcm24k: Data) {
        if suppressDownlinkForMacText { return }
        let peak = rawPeakPCM(pcm24k)
        let isAudible = peak >= downlinkSpeechThreshold
        if suppressDownlinkUntilNextTurn {
            if !isAudible {
                suppressedSilentChunks += 1
                if suppressedSilentChunks >= 6 {
                    suppressDownlinkUntilNextTurn = false
                    suppressedSilentChunks = 0
                }
            } else {
                suppressedSilentChunks = 0
            }
            return
        }
        if isAudible {
            downlinkHangover = 8 // 8 x 100 ms = 800 ms bridges natural breaths without splitting turns
        } else if downlinkHangover > 0 {
            downlinkHangover -= 1
        } else {
            // Bro is silent: drop OpenAI Live's continuous comfort-noise stream so we
            // don't flood Moto's UDP link or keep Moto's speaker/echo-gate locked on.
            if speaking || !downlinkBuffer.isEmpty {
                finishDownlinkTurn()
            }
            return
        }

        if !speaking {
            speakerReleaseWork?.cancel()
            speakerReleaseWork = nil
            speaking = true
            onBus(["kind": "assistant_audio_start", "origin": currentTurnOrigin.rawValue])
            onStateChange()
        }

        downlinkBuffer.append(boostDownlinkPCM(pcm24k))
        if !downlinkPrebuffered {
            if downlinkBuffer.count >= downlinkPrebufferBytes {
                downlinkPrebuffered = true
                let burst = downlinkBuffer
                downlinkBuffer.removeAll(keepingCapacity: true)
                onPCM(segment, burst)
            }
        } else {
            while downlinkBuffer.count >= downlinkStreamBytes {
                let chunk = downlinkBuffer.prefix(downlinkStreamBytes)
                downlinkBuffer.removeFirst(downlinkStreamBytes)
                onPCM(segment, Data(chunk))
            }
        }
        downlinkFlushWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.finishDownlinkTurn()
        }
        downlinkFlushWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: work)
    }

    func handleMessage(_ text: String) {
        guard let data = text.data(using: .utf8),
              let e = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = e["type"] as? String else { return }

        switch type {
        case "watch.ready":
            wsReady = true
            connecting = false
            ready = true
            suppressDownlinkUntilNextTurn = false
            suppressedSilentChunks = 0
            let elapsed = String(format: "%.1f", Date().timeIntervalSince(startedAt))
            let modelLabel = e["model"] as? String ?? "Bro"
            lastModelLabel = modelLabel
            let offered = e["taskModels"] as? [String: Any]
            takesTaskRoute = offered?["v"] as? Int == 1
            onTaskModels(takesTaskRoute ? offered?["revision"] as? String ?? "" : nil)
            guard sendTaskRoute() else { return }
            onBus(["kind": "ready", "seconds": elapsed, "backend": "bro", "model": modelLabel])
            onBus(["kind": "status", "state": "listening"])
            onStateChange()
            if isMuted {
                sendJSON(["type": "session.input_audio.mute"])
                onBus(["kind": "ready", "seconds": elapsed, "backend": "bro", "model": "Muted",
                       "stateLabel": "Bro is muted — tap Violet orb to unmute"])
            }
            if !pendingTexts.isEmpty {
                textStatus("sending")
                let queued = pendingTexts
                pendingTexts.removeAll()
                for text in queued { sendText(text.id, text.text) }
            }

        case "session.output_audio.delta":
            guard let encoded = e["delta"] as? String, let pcm24k = Data(base64Encoded: encoded), !pcm24k.isEmpty else { return }
            enqueueDownlinkAudio(pcm24k)

        case "session.input_transcript.delta":
            let delta = e["delta"] as? String ?? ""
            currentTurnOrigin = .phone
            suppressDownlinkForMacText = false
            silentTranscriptFlushWork?.cancel()
            silentTranscriptFlushWork = nil
            if suppressDownlinkUntilNextTurn {
                suppressDownlinkUntilNextTurn = false
                suppressedSilentChunks = 0
            }
            if lastRole != "user" {
                speakerReleaseWork?.cancel()
                speakerReleaseWork = nil
                if speaking || !downlinkBuffer.isEmpty {
                    downlinkFlushWork?.cancel()
                    downlinkFlushWork = nil
                    downlinkBuffer.removeAll(keepingCapacity: true)
                    downlinkPrebuffered = false
                    downlinkHangover = 0
                    resetDownlinkDSP()
                    speaking = false
                    segment &+= 1
                    flushAssistantTurnIfNeeded(interrupted: true)
                    onControl(["type": "stop"])
                } else {
                    flushAssistantTurnIfNeeded()
                }
                lastRole = "user"
                userBuffer = ""
                onBus(["kind": "status", "state": "listening"])
            }
            userBuffer += delta
            onBus(["kind": "partial", "text": userBuffer])

        case "session.output_transcript.delta":
            guard !suppressDownlinkUntilNextTurn else { return }
            let delta = e["delta"] as? String ?? ""
            if lastRole != "assistant" {
                flushUserTurnIfNeeded()
                lastRole = "assistant"
                assistantBuffer = ""
                replySeq += 1
                currentReplyId = "bro-\(replySeq)"
                segment &+= 1
            }
            assistantBuffer += delta
            let now = Date()
            if now.timeIntervalSince(lastPartialSentAt) >= 0.25 {
                lastPartialSentAt = now
                onBus(["kind": "assistant_partial", "id": currentReplyId, "text": assistantBuffer])
            }
            if suppressDownlinkForMacText {
                silentTranscriptFlushWork?.cancel()
                let flush = DispatchWorkItem { [weak self] in
                    guard let self, self.suppressDownlinkForMacText else { return }
                    self.flushAssistantTurnIfNeeded(interrupted: false)
                    self.emitStatus("listening")
                }
                silentTranscriptFlushWork = flush
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: flush)
            }

        case "watch.progress":
            // Bro answers every request with this at once, so the route it goes with is still the one in force
            if let id = e["requestId"] as? String, askedRoutes[id] == nil { askedRoutes[id] = taskRoute }
            if e["delivery"] as? String == "text", let id = e["requestId"] as? String { _ = textID(id) }
            flushUserTurnIfNeeded()
            onBus(["kind": "status", "state": "thinking"])
            if e["delivery"] as? String == "text", textRepliesPending > 0 {
                textStatus("working", detail: e["text"] as? String ?? "")
            }

        case "watch.result":
            silentTranscriptFlushWork?.cancel()
            silentTranscriptFlushWork = nil
            let state = e["state"] as? String ?? "completed"
            let unrun = (e["requestId"] as? String).map { id in
                runningTasks[id] = nil
                askedRoutes[id] = nil
                return notRun.remove(id) != nil
            } ?? false
            if let text = e["text"] as? String, !text.isEmpty {
                if e["delivery"] as? String == "text", let request = e["requestId"] as? String {
                    let id = textID(request)
                    onBus(["kind": "assistant_turn", "id": id, "text": text].merging(unrun ? ["retryable": true] : [:]) { a, _ in a })
                    textRepliesPending = max(0, textRepliesPending - 1)
                    if textRepliesPending == 0 {
                        textStatus("idle")
                        onBus(["kind": "status", "state": "listening"])
                    } else {
                        textStatus("working")
                    }
                } else if state == "failed" {
                    onBus(["kind": "warning", "text": text])
                }
            }

        case "violet.task_route":
            let refused = ModelRoute(json: e["route"]) ?? taskRoute
            guard e["status"] as? String == "rejected", let refused, refused == taskRoute else { return }
            routeRefused = true
            let reason = e["reason"] as? String ?? ""
            onRouteRejected(refused, reason)
            taskNotice(Self.routeProblem(reason, refused))

        case "violet.task_waiting":
            taskNotice("Bro is busy with another task. Yours starts when it ends.")

        case "violet.task_started":
            let route = ModelRoute(json: e["route"])
            if let id = e["requestId"] as? String, let route { runningTasks[id] = route }
            let added = e["source"] as? String == "running-task"
            taskNotice(added ? route.map { "This was added to the task already running on \(CatalogModel.displayName($0.model))." } : nil)

        case "violet.task_rerouted":
            guard let from = e["from"] as? String, let to = e["to"] as? String else { return }
            taskNotice("Bro’s task ran on \(CatalogModel.displayName(to)) instead of \(CatalogModel.displayName(from)).")

        case "violet.task_failed":
            // its `watch.result` follows and ends the request: only that says whether it was typed or spoken
            let id = e["requestId"] as? String ?? ""
            notRun.insert(id)
            taskNotice(Self.routeProblem(e["reason"] as? String, askedRoutes[id] ?? taskRoute))

        case "violet.call":
            let id = e["id"] as? Int ?? 0
            let name = e["name"] as? String ?? ""
            let args = e["args"] as? [String: Any] ?? [:]
            onCall(id, name, args)

        case "violet.build":
            let id = e["id"] as? Int ?? 0
            let request = e["request"] as? String ?? ""
            buildOrigins[id] = currentTurnOrigin
            onBuild(id, request)

        case "watch.error":
            let msg = e["message"] as? String ?? "Bro session error"
            handleEnd(msg, cooldown: 2.5)

        case "error":
            let err = e["error"] as? [String: Any]
            let msg = err?["message"] as? String ?? "OpenAI Live error"
            // OpenAI Live emits a non-fatal rate warning when a momentary jitter burst
            // exceeds 1.2x real-time and drops just that append. Never tear down the
            // active voice session over it; back off briefly and keep listening.
            if msg.localizedCaseInsensitiveContains("Input audio is arriving too quickly")
                || msg.localizedCaseInsensitiveContains("This append was dropped") {
                uplinkBackoffUntilUptime = ProcessInfo.processInfo.systemUptime + 0.6
                if uplinkBuffer.count > uplinkChunkBytes {
                    uplinkBuffer.removeFirst(uplinkBuffer.count - uplinkChunkBytes)
                }
                return
            }
            handleEnd(msg, cooldown: 2.5)

        case "session.closed":
            handleEnd("ended", cooldown: 3.0)

        default:
            break
        }
    }

    // MARK: VoiceBackend

    /// Receives 16 kHz mono s16le PCM from Moto. Strictly session-gated (like Pixel):
    /// only forwards audio while a Bro session is actively open and unmuted; never
    /// auto-wakes from stray or stale mic packets after the user ends the session.
    func feed(_ pcm: Data) {
        guard !stopped, (wsReady || connecting), !isMuted, pcm.count >= 2 else { return }
        let sampleCount = pcm.count / 2
        var peak: Float = 0
        let g = gain
        var scaled = [Float](repeating: 0, count: sampleCount)
        pcm.withUnsafeBytes { raw in
            let s = raw.bindMemory(to: Int16.self)
            for i in 0..<sampleCount {
                let v = Float(Int16(littleEndian: s[i]))
                peak = max(peak, abs(v) / 32768)
                scaled[i] = max(-32767, min(32767, v * g))
            }
        }

        recentPeak = max(peak, recentPeak * 0.97)
        gain = min(20, 0.25 / max(recentPeak, 0.0125))

        // Linear 16 kHz -> 24 kHz upsampling (ratio 3/2).
        let outCount = (sampleCount * 3) / 2
        var out = Data(count: outCount * 2)
        out.withUnsafeMutableBytes { dst in
            let d = dst.bindMemory(to: Int16.self)
            for j in 0..<outCount {
                let srcPos = Float(j) * (2.0 / 3.0)
                let idx = Int(srcPos)
                let frac = srcPos - Float(idx)
                let s0 = idx < sampleCount ? scaled[idx] : (scaled.last ?? lastSample)
                let s1 = (idx + 1) < sampleCount ? scaled[idx + 1] : s0
                let interp = s0 + (s1 - s0) * frac
                d[j] = Int16(max(-32767, min(32767, interp))).littleEndian
            }
        }
        if let last = scaled.last { lastSample = last }

        lastFeedAt = Date()
        uplinkBuffer.append(out)
        if uplinkBuffer.count > maxUplinkBufferBytes {
            uplinkBuffer.removeFirst(uplinkBuffer.count - maxUplinkBufferBytes)
        }
    }

    func phone(online: Bool) {
        phoneOnline = online
        if !online, task != nil {
            handleEnd("phone offline", cooldown: 1.0)
        }
    }

    func setListening(_ listening: Bool, explicitToggle: Bool, endSession: Bool) {
        guard !stopped, explicitToggle else { return }
        if !listening {
            uplinkBuffer.removeAll(keepingCapacity: true)
            if endSession {
                isMuted = false
                if wsReady {
                    sendJSON(["type": "session.close"])
                }
                if task != nil || connecting {
                    handleEnd("ended", cooldown: 0)
                }
            } else {
                // Mute inside an active Bro session (Pixel-style): keep session alive & mute mic.
                isMuted = true
                if wsReady {
                    sendJSON(["type": "session.input_audio.mute"])
                }
                onBus(["kind": "ready", "seconds": "0", "backend": "bro", "model": "Muted",
                       "stateLabel": "Bro is muted — tap Violet orb to unmute"])
                onStateChange()
            }
        } else {
            currentTurnOrigin = .phone
            suppressDownlinkForMacText = false
            let wasMuted = isMuted
            isMuted = false
            if task == nil && !connecting {
                connect()
            } else if wsReady {
                if wasMuted {
                    sendJSON(["type": "session.input_audio.unmute"])
                }
                onBus(["kind": "ready", "seconds": "0", "backend": "bro", "model": lastModelLabel,
                       "stateLabel": "Bro is listening (\(lastModelLabel))"])
                onStateChange()
            }
        }
    }

    func setSpeakMacReplies(_ enabled: Bool) {
        speakMacReplies = enabled
        if currentTurnOrigin == .macText {
            suppressDownlinkForMacText = !enabled
            if !enabled && (speaking || !downlinkBuffer.isEmpty) {
                downlinkFlushWork?.cancel()
                downlinkFlushWork = nil
                speakerReleaseWork?.cancel()
                speakerReleaseWork = nil
                downlinkBuffer.removeAll(keepingCapacity: true)
                downlinkPrebuffered = false
                downlinkHangover = 0
                resetDownlinkDSP()
                speaking = false
                segment &+= 1
                flushAssistantTurnIfNeeded(interrupted: true)
                onControl(["type": "stop"])
                emitStatus("listening")
                onStateChange()
            }
        }
    }

    func client(_ msg: [String: Any]) {
        if msg["type"] as? String == "stopped" || msg["type"] as? String == "drained" {
            if speaking {
                speaking = false
                flushAssistantTurnIfNeeded()
                onBus(["kind": "status", "state": "listening"])
            }
        }
    }

    func text(_ t: String, origin: TurnOrigin) {
        guard !stopped else { return }
        let trimmed = t.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        silentTranscriptFlushWork?.cancel()
        silentTranscriptFlushWork = nil
        flushAssistantTurnIfNeeded()
        lastRole = "user"
        userBuffer = ""
        currentTurnOrigin = origin
        suppressDownlinkForMacText = (origin == .macText && !speakMacReplies)
        suppressDownlinkUntilNextTurn = false
        suppressedSilentChunks = 0
        textSeq += 1
        let id = "text-\(textSeq)"
        onBus(["kind": "user_turn", "id": id, "text": trimmed, "origin": origin.rawValue])
        onBus(["kind": "status", "state": "thinking"])
        onStateChange()
        textRepliesPending += 1
        if wsReady {
            textStatus("sending")
            retryTaskRoute()
            sendText(id, trimmed)
        } else {
            textStatus("connecting")
            pendingTexts.append((id, trimmed, origin))
            connect()
        }
    }

    func interrupt() {
        // Tap-to-barge cuts off Bro's current playback while keeping the Bro session open & listening.
        // Closing the session is handled exclusively by setListening(false, explicitToggle: true, endSession: true).
        downlinkFlushWork?.cancel()
        downlinkFlushWork = nil
        speakerReleaseWork?.cancel()
        speakerReleaseWork = nil
        downlinkBuffer.removeAll(keepingCapacity: true)
        downlinkPrebuffered = false
        downlinkHangover = 0
        resetDownlinkDSP()
        suppressDownlinkUntilNextTurn = true
        suppressedSilentChunks = 0
        speaking = false
        segment &+= 1
        flushAssistantTurnIfNeeded(interrupted: true)
        onControl(["type": "stop"])
        emitStatus("listening")
        onStateChange()
    }

    func rename(_ name: String) {
        onBus(["kind": "assistant_name", "name": name])
    }

    func answer(_ id: Int, _ result: [String: Any]) {
        sendJSON(["type": "violet.answer", "id": id, "result": result])
    }

    func buildProgress(_ task: Int, _ detail: String) {
        sendJSON(["type": "violet.build_progress", "id": task, "detail": detail])
    }

    func buildDone(_ task: Int, status: String, result: String) {
        let origin = buildOrigins.removeValue(forKey: task) ?? currentTurnOrigin
        currentTurnOrigin = origin
        suppressDownlinkForMacText = (origin == .macText && !speakMacReplies)
        sendJSON(["type": "violet.build_done", "id": task, "status": status, "result": result])
    }

    func terminate() {
        finishInterruptedTextTurns()
        stopped = true
        if wsReady {
            sendJSON(["type": "session.close"])
        }
        disconnectSocket()
    }

    // MARK: URLSessionDelegate (allow loopback self-signed cert on 127.0.0.1 / localhost only)

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        LoopbackTrust.answer(challenge, completionHandler)
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.task === webSocketTask else { return }
            self.handleEnd("ended", cooldown: 3.0)
        }
    }
}

/// Bro's own certificate is accepted on this Mac (127.0.0.1, localhost) and nowhere else.
private final class LoopbackTrust: NSObject, URLSessionDelegate {
    static func answer(_ challenge: URLAuthenticationChallenge, _ done: (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        if space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           space.host == "127.0.0.1" || space.host == "localhost", let trust = space.serverTrust {
            done(.useCredential, URLCredential(trust: trust))
        } else { done(.performDefaultHandling, nil) }
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        Self.answer(challenge, completionHandler)
    }
}
