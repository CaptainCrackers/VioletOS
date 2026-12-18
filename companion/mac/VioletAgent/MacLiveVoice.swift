// Voice chat on the Mac through the same live voice server a phone uses (VoiceAgent, voice/violet_voice/host.py):
// streaming speech recognition, end of turn, Violet's own voice and barge-in all run there. This Mac is the "phone":
// its microphone goes in as the phone's frames and the server's speech plays on its speakers (MacAudioLink).
// Voice processing on the microphone takes Violet's own voice out of what it hears, so you can talk over her.
import AVFoundation
import Foundation

final class MacLiveVoice: LiveVoice {
    typealias Phase = VoiceChat.Phase

    /// The live voice for the chat's waveform key, or nil (Dictation) when the speech models are not on this Mac.
    static func make() -> LiveVoice? {
        let host = AppDelegate.shared
        guard VoiceAgent.environment(repo: host.repo, support: host.support) != nil else { return nil }
        return MacLiveVoice(host: host)
    }

    private let host: HostModel
    init(host: HostModel) { self.host = host }

    var onPhase: (Phase) -> Void = { _ in }
    var onHeard: (String) -> Void = { _ in }
    var onSpoken: () -> Void = {}
    /// the talk could not go on: why, in a sentence
    var onFailed: (String) -> Void = { _ in }

    private let voice = VoiceAgent()
    private var link = MacAudioLink()
    private var engine = AVAudioEngine()
    private var player = AVAudioPlayerNode()
    private let playFormat = AVAudioFormat(standardFormatWithSampleRate: MacAudioLink.playRate, channels: 1)!
    /// player samples since the last stop, as scheduled buffers complete (main queue)
    private var playedSamples = 0
    /// a stop's generation: buffers scheduled before it report nothing
    private var generation = 0
    private var muted = false
    private var running = false

    /// Starts the voice server for this Mac and its microphone, on the brain the current chat answers with.
    func start() -> Bool {
        let local = host.macChatAnswersLocally
        let context: [[String: Any]] = MacChat.shared.lines.suffix(40).map { ["user": $0.user, "text": $0.text] }
        let support = host.support.appendingPathComponent("mac-voice")
        let workspace = support.appendingPathComponent("workspace")
        try? FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let login = local ? nil : Codex.cloudBinary().map { CodexLogin(home: host.codexHome, binary: $0) }
        if !local && login == nil { return false }
        try? login?.prepare()
        wire()
        guard voice.start(repo: host.repo, support: host.support, workspace: workspace,
                          profile: support.appendingPathComponent("profile"), name: "Violet", voice: nil,
                          log: support.appendingPathComponent("voice.log"), login: login,
                          assistant: local ? .local : .codex, nanoPort: host.macModels.port)
        else { return false }
        if !local { voice.setChatModel(host.modelChoices.route(.voiceWorker)) }
        voice.setConversation(context)
        voice.phone(online: true)
        running = true
        onPhase(.off)
        return true
    }

    func end() {
        guard running else { return }
        running = false
        engine.inputNode.removeTap(onBus: 0)
        player.stop()
        engine.stop()
        voice.phone(online: false)
        voice.terminate()
    }

    func setMuted(_ on: Bool) { muted = on }

    /// Stops Violet mid-sentence (the key on the ring), as a tap on the phone does.
    func interrupt() { voice.interrupt() }

    private func wire() {
        voice.onBus = { [weak self] m in self?.bus(m) }
        voice.onControl = { [weak self] m in self?.control(m) }
        voice.onPCM = { [weak self] seg, pcm in self?.play(seg, pcm) }
        voice.onCall = { [weak self] id, _, _ in
            self?.voice.answer(id, ["ok": false, "error": "No phone is connected to this voice chat."])
        }
        voice.onFailed = { [weak self] why in
            guard let self, self.running else { return }
            self.end()
            self.onFailed(why)
        }
    }

    private func bus(_ m: [String: Any]) {
        switch link.turn(m) {
        case .ready:
            do { try startAudio() } catch {
                host.log("live voice: microphone did not start: \(error)")
                end()
                onFailed(AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
                    ? "This Mac’s microphone could not start. Try again, or pick another input in Sound settings."
                    : "This Mac’s microphone could not start. Check Privacy & Security → Microphone.")
                return
            }
            onPhase(.listening)
        case .heard(let t): onHeard(t)
        case .user(let t):
            onHeard("")
            MacChat.shared.appendHeard(user: true, text: t, from: nil)
            onPhase(.thinking)
        case .speaking: onPhase(.speaking)
        case .assistant(let t):
            MacChat.shared.appendHeard(user: false, text: t, from: nil)
            onPhase(.listening)
        case .listening: onPhase(.listening)
        case .failed, .none: break
        }
    }

    /// With echo cancellation first; if voice-processing IO will not start (another app holding it, an odd device),
    /// plain input without it rather than no voice chat.
    private func startAudio() throws {
        do { try startAudio(echoCancel: true) } catch {
            host.log("live voice: voice processing did not start (\(error)); using the plain microphone")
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
                guard self.running else { return }
                let frames = self.link.mic(self.muted ? [Float](repeating: 0, count: samples.count) : samples, rate: format.sampleRate)
                for f in frames { self.voice.feed(f) }
            }
        }
        engine.prepare()
        try engine.start()
        player.play()
    }

    private func play(_ seg: UInt32, _ pcm: Data) {
        guard running else { return }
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
