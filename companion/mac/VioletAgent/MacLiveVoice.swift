// Voice chat on the Mac through the same live voice server a phone uses (VoiceAgent, voice/violet_voice/host.py):
// streaming speech recognition, end of turn, Violet's own voice and barge-in all run there. This Mac is the "phone":
// its microphone goes in as the phone's frames and the server's speech plays on its speakers (MacAudioLink).
// Voice processing on the microphone takes Violet's own voice out of what it hears, so you can talk over her.
import AVFoundation
import AppKit
import Combine
import Foundation

final class MacLiveVoice: LiveVoice {
    typealias Phase = VoiceChat.Phase

    /// Only take a server whose speech process and chat route are still current.
    static func make() -> LiveVoice? {
        let host = AppDelegate.shared
        guard let w = warm, w.matches(host), w.canJoin else {
            prewarm(host)
            return nil
        }
        warm = nil
        return w
    }

    /// A voice server started ahead of the waveform key, idle (no microphone, not "online") until it is pressed:
    /// its start, Inkling check included, is done by then, so pressing the key listens at once.
    private static var warm: MacLiveVoice?
    /// the voice the key runs now: one server at a time uses mac-voice/profile
    private static weak var active: MacLiveVoice?

    // An existing conversation may move while the mic is already on.
    // Keep that explicit handoff separate from a new press of the waveform.
    static func continuation(_ host: HostModel) -> LiveVoice? {
        guard host.wantsMacSpeech, host.macModels.speechLoaded else { return nil }
        if let w = warm {
            warm = nil
            if w.matches(host) { return w }
            w.shutDown()
        }
        return MacLiveVoice(host: host)
    }

    static func invalidate() {
        let old = warm
        warm = nil
        old?.shutDown()
        active?.stop()
        VoiceChat.shared.show(.off)
    }

    static func refreshWarmup(_ host: HostModel, failed: Bool = false) {
        guard let models = host.macModels else { return }
        guard host.wantsMacSpeech else { VoiceChat.shared.show(.off); return }
        let snapshot = host.modelInstallSnapshot
        let phases = ModelInstallUnit.speechStack.modelIDs.compactMap { snapshot.state(for: $0)?.phase }
        let key = VoiceChat.shared
        if let progress = VoiceChat.Availability.installation(previous: key.availability,
                active: snapshot.activeUnit == .speechStack, queued: snapshot.queuedUnits.contains(.speechStack), phases: phases) {
            key.show(progress)
        } else if models.speechFailed {
            key.show(.unavailable)
        } else if models.speech == .starting || (models.speech == .off && key.availability.busy &&
            !phases.isEmpty && phases.allSatisfy(\.isTerminalReady)) {
            key.show(.warming)
        } else if !models.speechLoaded {
            key.show(.off)
        } else if host.macChatAnswersLocally && !models.inklingReady {
            key.show(models.inklingStarting ? .warming : .off)
        } else if let w = warm, w.matches(host) {
            key.show(w.canJoin ? .ready : .warming)
        } else if active == nil {
            // A model snapshot can arrive just before the corresponding prewarm.
            // Only a real launch failure, timeout or worker exit warrants Retry.
            key.show(failed || key.availability == .retry ? .retry : .warming)
        }
    }

    // Only a replacement for a just-ended session accepts a press before ready.
    // start() keeps the joining spinner up until the server and mic are live.
    private var rejoining = false
    private var canJoin: Bool { serverReady || rejoining }

    static func prewarm(_ host: HostModel) { prewarm(host, afterHangup: false) }

    private static func prewarm(_ host: HostModel, afterHangup: Bool) {
        guard active == nil else { return }
        var failed = false
        defer { refreshWarmup(host, failed: failed) }
        if let w = warm, !w.matches(host) {
            warm = nil
            w.shutDown()
        }
        guard host.wantsMacSpeech, warm == nil, host.macModels.speechLoaded, !host.hostDownloadingVoiceModels,
              !host.macChatAnswersLocally || host.macModels.inklingReady else { return }
        guard VoiceAgent.environment(repo: host.repo, support: host.support) != nil else { failed = true; return }
        let v = MacLiveVoice(host: host)
        if v.boot() {
            v.rejoining = afterHangup
            warm = v
            DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak v] in
                guard let v, !v.serverReady else { return }
                if active === v, v.running, v.rejoining {
                    v.end()
                    v.onFailed("Voice took too long to connect. Try again.")
                    return
                }
                guard warm === v else { return }
                warm = nil
                v.shutDown()
                refreshWarmup(v.host, failed: true)
            }
        } else { failed = true }
    }

    private let host: HostModel
    init(host: HostModel) { self.host = host }

    var onPhase: (Phase) -> Void = { _ in }
    var onHeard: (String) -> Void = { _ in }
    var onSpoken: () -> Void = {}
    /// the talk could not go on: why, in a sentence
    var onFailed: (String) -> Void = { _ in }
    var onLevel: (Double) -> Void = { _ in }
    var onEnded: () -> Void = {}
    /// the chat and brain this talk was started for: its lines go there and nowhere else
    private var chatID: String?
    private var watch: [NSObjectProtocol] = []
    private var chatWatch: AnyCancellable?
    private var smoothed: Float = 0

    private let voice = VoiceAgent()
    private var voiceBuild: MacVoiceBuild?
    private var link = MacAudioLink()
    // Device negotiation can block for seconds. Serialize startup and teardown
    // across chat switches, leaving the main thread free to draw and cancel.
    private static let devices = DispatchQueue(label: "violet.voice.devices", qos: .userInitiated)
    private var openingAudio = false
    private var listening = false
    private var engine = AVAudioEngine()
    private var player = AVAudioPlayerNode()
    private let playFormat = AVAudioFormat(standardFormatWithSampleRate: MacAudioLink.playRate, channels: 1)!
    /// player samples since the last stop, as scheduled buffers complete (main queue)
    private var playedSamples = 0
    /// a stop's generation: buffers scheduled before it report nothing
    private var generation = 0
    private var muted = false
    private var running = false
    /// the server process is up (waiting or in use)
    private var booted = false
    /// the server said "ready": it listens as soon as the microphone runs
    private var serverReady = false
    private var bootedLocal = false
    private var bootedPort = 0
    private var speechPID: pid_t?

    private func matches(_ host: HostModel) -> Bool {
        booted && host.wantsMacSpeech && host.macModels.speechLoaded && speechPID == VoiceAgent.speechDaemonPID
            && bootedLocal == host.macChatAnswersLocally
            && (!bootedLocal || (host.macModels.inklingReady && bootedPort == host.macModels.port))
    }

    /// Starts the voice server for this Mac (unless one is waiting) and its microphone, on the chat's brain.
    func start() -> Bool {
        if !booted && !boot() { VoiceChat.log("live: server did not start"); return false }
        VoiceChat.log("live: online, ready=\(serverReady) chat=\(MacChat.shared.chatID ?? "none") local=\(host.macChatAnswersLocally)")
        voice.setConversation(MacChat.shared.lines.suffix(40).map { ["user": $0.user, "text": $0.text] })
        if !bootedLocal { voice.setChatModel(host.modelChoices.route(.voiceWorker)) }
        voice.phone(online: true)
        running = true
        MacLiveVoice.active = self
        chatID = MacChat.shared.chatID
        bootedLocal = host.macChatAnswersLocally
        // another chat or another brain ends the talk: its lines would land in the wrong chat
        chatWatch = MacChat.shared.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.checkChat() }
        }
        watch = [NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.stop() }]
        onPhase(.off)
        // warm: listen now, once VoiceChat has taken this voice as its own
        if serverReady { DispatchQueue.main.async { [weak self] in self?.listen() } }
        return true
    }

    /// The server process alone: no microphone and not online, so it stays idle.
    private func boot() -> Bool {
        let local = host.macChatAnswersLocally
        let context: [[String: Any]] = MacChat.shared.lines.suffix(40).map { ["user": $0.user, "text": $0.text] }
        let support = host.support.appendingPathComponent("mac-voice")
        let workspace = support.appendingPathComponent("workspace")
        try? FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let login = local ? nil : Codex.cloudBinary().map { CodexLogin(home: host.codexHome, binary: $0) }
        if !local && login == nil { VoiceChat.log("boot: no ChatGPT login for a ChatGPT chat"); return false }
        try? login?.prepare()
        wire()
        guard voice.start(repo: host.repo, support: host.support, workspace: workspace,
                          profile: support.appendingPathComponent("profile"), name: "Violet", voice: nil,
                          log: support.appendingPathComponent("voice.log"), login: login,
                          assistant: local ? .local : .codex, nanoPort: host.macModels.port)
        else { VoiceChat.log("boot: voice server did not launch"); return false }
        if !local { voice.setChatModel(host.modelChoices.route(.voiceWorker)) }
        voice.setConversation(context)
        speechPID = VoiceAgent.speechDaemonPID
        booted = true
        bootedLocal = local
        bootedPort = host.macModels.port
        return true
    }

    func end() {
        guard running else { return }
        VoiceChat.log("live: end")
        running = false
        if MacLiveVoice.active === self { MacLiveVoice.active = nil }
        chatWatch = nil
        watch.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        watch = []
        listening = false
        if openingAudio {
            Self.devices.async { [self] in
                engine.inputNode.removeTap(onBus: 0)
                player.stop()
                engine.stop()
            }
        }
        shutDown()
        // Prepare quietly. A rapid second press can join the pending server.
        MacLiveVoice.prewarm(host, afterHangup: true)
    }

    /// Ends without a fault.
    private func stop() {
        guard running else { return }
        VoiceChat.log("live: ended (chat \(MacChat.shared.chatID ?? "none"), local \(host.macChatAnswersLocally))")
        end()
        onEnded()
    }

    private func checkChat() {
        guard running else { return }
        let chat = MacChat.shared.chatID
        // a chat made for the first line said is this talk's own chat
        if chatID == nil, chat != nil { chatID = chat; return }
        if chat != chatID || host.macChatAnswersLocally != bootedLocal { stop() }
    }

    private func shutDown() {
        booted = false
        serverReady = false
        voice.phone(online: false)
        voiceBuild = nil
        voice.terminate()
    }

    func setMuted(_ on: Bool) { muted = on }

    /// Stops Violet mid-sentence (the key on the ring), as a tap on the phone does.
    func interrupt() { voice.interrupt() }

    private func wire() {
        voice.onBus = { [weak self] m in self?.bus(m) }
        voice.onControl = { [weak self] m in self?.control(m) }
        voice.onPCM = { [weak self] seg, pcm in self?.play(seg, pcm) }
        // Both conductors emit build_app separately from device RPCs. Only pass the
        // brief to the Mac writer. No phone access, model-supplied paths or shell.
        voiceBuild = MacVoiceBuild(chat: .shared, progress: { [weak self] task, detail in
            self?.voice.buildProgress(task, detail)
        }, finish: { [weak self] task, status, result in
            self?.voice.buildDone(task, status: status, result: result)
        })
        voice.onBuild = { [weak self] task, request in
            guard let self, self.running else { return }
            self.checkChat()
            guard self.running, self.bootedLocal == MacChat.shared.answersLocally else {
                self.voice.buildDone(task, status: "failed", result: "The active chat changed. Ask again in the new chat.")
                return
            }
            self.voiceBuild?.start(task, request: request)
        }
        voice.onBuildCancel = { [weak self] task in self?.voiceBuild?.cancel(task) }
        voice.onCall = { [weak self] id, _, _ in
            self?.voice.answer(id, ["ok": false, "error": "No phone is connected to this voice chat."])
        }
        voice.onFailed = { [weak self] why in
            guard let self else { return }
            guard self.running else {
                // a waiting server that died: the next press starts its own
                if MacLiveVoice.warm === self {
                    MacLiveVoice.warm = nil
                    MacLiveVoice.refreshWarmup(self.host, failed: true)
                }
                self.booted = false
                self.serverReady = false
                return
            }
            self.end()
            self.onFailed(why)
        }
    }

    private func bus(_ m: [String: Any]) {
        switch link.turn(m) {
        case .ready:
            VoiceChat.log("server ready, running=\(running)")
            serverReady = true
            if MacLiveVoice.warm === self { MacLiveVoice.refreshWarmup(host) }
            if running { listen() }
        case .heard(let t): onHeard(t)
        case .user(let t):
            onHeard("")
            MacChat.shared.appendHeard(user: true, text: t, from: nil)
            onPhase(.thinking)
        case .speaking: onPhase(.speaking)
        case .assistant(let t):
            MacChat.shared.appendHeard(user: false, text: t, from: nil)
            onPhase(.listening)
        case .listening: if listening { onPhase(.listening) }
        case .failed, .none: break
        }
    }

    /// Privacy & Security is named only when the owner turned the microphone off there; a first ask still
    /// waiting (.notDetermined) or a device fault is not that.
    static func micFailure(_ status: AVAuthorizationStatus) -> String {
        switch status {
        case .denied, .restricted: return "This Mac’s microphone could not start. Check Privacy & Security → Microphone."
        default: return "This Mac’s microphone could not start. Try again, or pick another input in Sound settings."
        }
    }

    private func listen() {
        guard running, serverReady else { return }
        guard !openingAudio else { return }
        openingAudio = true
        Self.devices.async { [self] in
            let result = Result { try startAudio() }
            DispatchQueue.main.async { [self] in
                guard running else { return }
                switch result {
                case .success:
                    listening = true
                    onPhase(.listening)
                case .failure(let error):
                    host.log("live voice: microphone did not start: \(error)")
                    end()
                    onFailed(MacLiveVoice.micFailure(AVCaptureDevice.authorizationStatus(for: .audio)))
                }
            }
        }
    }

    /// With echo cancellation first; if voice-processing IO will not start (another app holding it, an odd device),
    /// plain input without it rather than no voice chat.
    private func startAudio() throws {
        do { try startAudio(echoCancel: true) } catch {
            DispatchQueue.main.async { [self] in host.log("live voice: voice processing did not start (\(error)); using the plain microphone") }
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            engine = AVAudioEngine()
            player = AVAudioPlayerNode()
            try startAudio(echoCancel: false)
        }
    }

    private func startAudio(echoCancel: Bool) throws {
        // The output side must exist before voice processing is switched on, or the output unit fails to
        // initialize at start (-10875).
        _ = engine.mainMixerNode
        _ = engine.outputNode
        let input = engine.inputNode
        // echo cancellation: what the speakers play is taken out of what the microphone hears
        if echoCancel { try input.setVoiceProcessingEnabled(true) }
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: playFormat)
        let format = input.outputFormat(forBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            guard let self, let ch = buffer.floatChannelData else { return }
            let samples = Array(UnsafeBufferPointer(start: ch[0], count: Int(buffer.frameLength)))
            DispatchQueue.main.async {
                guard self.running, self.listening else { return }
                self.measure(samples)
                let frames = self.link.mic(self.muted ? [Float](repeating: 0, count: samples.count) : samples, rate: format.sampleRate)
                for f in frames { self.voice.feed(f) }
            }
        }
        engine.prepare()
        try engine.start()
        player.play()
    }

    /// Loudness for the ring: −80…−10 dB mapped to 0…1 and smoothed, as Dictation does.
    private func measure(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        let sum = samples.reduce(Float(0)) { $0 + $1 * $1 }
        let db = 20 * log10(max(sqrt(sum / Float(samples.count)), 0.000_01))
        smoothed = 0.8 * smoothed + 0.2 * max(0, min(1, (db + 80) / 70))
        onLevel(muted ? 0 : Double(smoothed))
    }

    private func play(_ seg: UInt32, _ pcm: Data) {
        guard running, listening else { return }
        let samples = link.enqueue(seg: seg, pcm: pcm)
        guard !samples.isEmpty, let buf = AVAudioPCMBuffer(pcmFormat: playFormat, frameCapacity: AVAudioFrameCount(samples.count)) else {
            if let r = link.finished() { voice.client(r) }
            return
        }
        buf.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { buf.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        let gen = generation
        player.scheduleBuffer(buf, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.generation == gen else { return }
                self.playedSamples += samples.count
                if let r = self.link.finished() { self.voice.client(r) }
                self.onSpoken()
            }
        }
        if !player.isPlaying { player.play() }
    }

    private func control(_ m: [String: Any]) {
        guard running, listening else { return }
        switch MacAudioLink.player(m) {
        case .stop:
            generation += 1
            let played = playedSamples
            player.stop()
            player.volume = 1
            playedSamples = 0
            voice.client(link.stopped(played: played))
            player.play()
        case .gain(let g): player.volume = g
        case .pause: player.pause()
        case .resume: player.volume = 1; player.play()
        case .none: break
        }
    }
}
