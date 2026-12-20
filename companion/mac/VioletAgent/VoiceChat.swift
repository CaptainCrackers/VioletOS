// Voice chat on the Mac: talk, and the agent answers aloud, hands-free. It listens through this Mac's microphone
// (Dictation), sends what you said when you pause, speaks the reply with the Mac's voice, then listens again. The
// ring above the composer is its face: listening to your real level, thinking with its comet, speaking word by word.
// (On the phone the agent already talks; this is the same conversation from the Mac.)
import AVFoundation
import Combine
import SwiftUI

final class VoiceChat: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    /// the window's voice chat (AgentView): it outlives the page, which a new chat replaces
    static let shared = VoiceChat()
    enum Phase: Equatable { case off, listening, thinking, speaking }

    @Published private(set) var phase: Phase = .off {
        didSet { if rehearsing && phase != oldValue { NSLog("Violet voice: %@", "\(phase)") } }
    }
    /// `--voice-say`: a talk without the microphone or the speaker
    private var rehearsing = false
    @Published private(set) var muted = false
    /// one more for each word spoken, for the ring
    @Published private(set) var spoken = 0
    /// why voice chat stopped, said plainly
    @Published private(set) var problem: String?
    let ears = Dictation()
    /// False when nothing can answer now: the words go to `handBack` and the talk ends.
    var send: (String) -> Bool = { _ in false }
    var handBack: (String) -> Void = { _ in }

    private let mouth = AVSpeechSynthesizer()
    private var watch: AnyCancellable?
    private var relay: AnyCancellable?
    private var trouble: AnyCancellable?
    private var pause: DispatchWorkItem?
    private var stopped: AnyCancellable?
    /// gives up on an answer that never comes, and listens again
    private var waiting: DispatchWorkItem?
    /// when the ears last had to be started again, to stop a loop if recognition keeps failing
    private var restarts: [Date] = []

    override init() {
        super.init()
        mouth.delegate = self
        watch = ears.$text.dropFirst().sink { [weak self] text in self?.heard(text) }
        // what the ears hear redraws whatever shows the voice chat
        relay = ears.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        // recognition ends by itself after a quiet while or an error: what was said goes, or it listens again
        stopped = ears.$listening.dropFirst().removeDuplicates().filter { !$0 }.sink { [weak self] _ in
            DispatchQueue.main.async { self?.earsStopped() }
        }
        // if the microphone or speech recognition is refused, voice chat ends and says why
        trouble = ears.$problem.compactMap { $0 }.sink { [weak self] p in
            guard let self, self.on else { return }
            self.problem = p
            self.end()
        }
    }

    var on: Bool { phase != .off }
    @Published private(set) var joining = false

    enum Availability: String, CaseIterable {
        case off = ""
        case queued = "Voice queued"
        case preparing = "Preparing voice…"
        case downloading = "Downloading voice…"
        case installing = "Installing voice…"
        case warming = "Warming up voice…"
        case paused = "Voice paused"
        case unavailable = "Voice unavailable"
        case retry = "Retry voice"
        case ready = "Voice chat"

        // Preparing the environment installs dependencies before any weights arrive.
        // Keep the transfer label between files as each one is verified.
        static func installation(previous: Self, active: Bool, queued: Bool, phases: [ModelInstallPhase]) -> Self? {
            if active {
                if previous == .installing { return .installing }
                if phases.contains(.downloading) { return .downloading }
                if previous == .downloading {
                    return !phases.isEmpty && phases.allSatisfy({ $0 == .verifying }) ? .installing : .downloading
                }
                return .preparing
            }
            if queued { return .queued }
            if phases.contains(where: { if case .failed = $0 { return true }; return false }) { return .unavailable }
            if phases.contains(.cancelled) { return .paused }
            return nil
        }

        /// A previous transfer or warm-up label cannot keep an explicitly stopped model busy.
        static func speechRuntime(starting: Bool, loaded: Bool) -> Self? {
            if starting { return .warming }
            return loaded ? nil : .off
        }

        var busy: Bool {
            switch self {
            case .preparing, .downloading, .installing, .warming: return true
            default: return false
            }
        }
    }

    @Published private(set) var availability: Availability = .off
    func show(_ value: Availability) {
        guard availability != value else { return }
        availability = value
        Self.log("availability: " + String(describing: value))
    }

    /// the live voice server (the phone's own voice) when its speech models are on this Mac; Dictation otherwise
    private var live: LiveVoice?
    /// what the live voice hears you saying now
    @Published private(set) var liveHeard = ""
    /// what you are saying, as whichever ears are on hear it
    var said: String { live != nil ? liveHeard : ears.text }
    /// the live microphone's loudness, 0…1
    @Published private(set) var liveLevel: Double = 0
    /// how loud you are, as whichever ears are on hear it
    var level: Double { live != nil ? liveLevel : ears.level }

    /// the waveform key's trail in host.log (set by the app)
    static var log: (String) -> Void = { _ in }

    func start(continuing session: LiveVoice? = nil) {
        guard session != nil || availability == .ready || rehearsing else { return }
        guard phase == .off, !joining else { return Self.log("start: already \(phase)") }
        muted = false
        problem = nil
        restarts = []
        if startLive(continuing: session) { return Self.log("start: live voice") }
        guard rehearsing || Self.makeLive == nil else { return }
        Self.log("start: Dictation (no live voice)")
        listen()
    }

    /// A missing live session must never silently switch the user to dictation.
    static var makeLive: (() -> LiveVoice?)?

    private func startLive(continuing session: LiveVoice?) -> Bool {
        guard !rehearsing else { Self.log("live: rehearsing"); return false }
        guard let voice = session ?? Self.makeLive?() else { Self.log("live: none made"); return false }
        voice.onPhase = { [weak self, weak voice] p in
            guard let self, let voice, self.live === voice else { return }
            guard p != .off else { return }
            self.joining = false
            self.phase = p
        }
        voice.onHeard = { [weak self] t in self?.liveHeard = t }
        voice.onLevel = { [weak self, weak voice] l in
            guard let self, let voice, self.live === voice else { return }
            self.liveLevel = l
        }
        voice.onEnded = { [weak self, weak voice] in
            guard let self, let voice, self.live === voice else { return }
            self.end()
        }
        voice.onSpoken = { [weak self] in self?.spoken += 1 }
        voice.onFailed = { [weak self, weak voice] why in
            Self.log("live failed: \(why)")
            guard let self, let voice, self.live === voice else { return }
            self.live = nil
            self.joining = false
            self.problem = why
            self.phase = .off
        }
        live = voice
        joining = true
        guard voice.start() else {
            live = nil
            joining = false
            Self.log("live: did not start")
            return false
        }
        return true
    }

    func end() {
        if on { Self.log("end: from \(Thread.callStackSymbols.dropFirst().prefix(4).map { String($0.split(separator: " ", omittingEmptySubsequences: true).dropFirst(3).prefix(1).joined()) }.joined(separator: " < "))") }
        joining = false
        live?.end()
        live = nil
        liveHeard = ""
        liveLevel = 0
        phase = .off
        pause?.cancel()
        waiting?.cancel()
        ears.cancel()
        mouth.stopSpeaking(at: .immediate)
    }

    /// Stops the agent mid-sentence and listens to you.
    func interrupt() {
        guard phase == .speaking else { return }
        if let live { live.interrupt(); return }
        mouth.stopSpeaking(at: .immediate)
        listen()
    }

    /// For `--preview … --voice`: voice chat on and listening, muted, without the microphone (to photograph it).
    func pretend() {
        muted = true
        phase = .listening
    }

    /// For `--preview … --voice-say TEXT`: says TEXT as if into the microphone and runs the whole talk, silently.
    func rehearse(_ said: String) {
        rehearsing = true
        muted = false
        phase = .listening
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { self.ears.pretend(said) }
    }

    func toggleMute() {
        muted.toggle()
        if let live { live.setMuted(muted); return }
        if muted { pause?.cancel(); ears.cancel() } else if phase == .listening { ears.start() }
    }

    private func listen() {
        phase = .listening
        if !muted && !rehearsing { ears.start() }
    }

    /// The ears stopped while it was listening: send what was said, or start them again.
    private func earsStopped() {
        guard phase == .listening, !muted else { return }
        if !ears.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { finishTurn(); return }
        let now = Date()
        restarts = restarts.filter { now.timeIntervalSince($0) < 10 } + [now]
        guard restarts.count <= 6 else {
            problem = "Speech recognition keeps stopping on this Mac, so voice chat ended. Try again in a moment."
            end()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, self.phase == .listening, !self.muted, !self.ears.listening else { return }
            self.ears.start()
        }
    }

    /// Each new word restarts the wait; 1.1 s of quiet after words means you are done.
    private func heard(_ text: String) {
        guard phase == .listening, !text.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        pause?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.finishTurn() }
        pause = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.1, execute: work)
    }

    private func finishTurn() {
        let said = ears.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard phase == .listening, !said.isEmpty else { return }
        pause?.cancel()
        // thinking first, so the ears stopping is not taken for a pause
        phase = .thinking
        ears.cancel()
        guard send(said) else {
            end()
            handBack(said)
            return
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.phase == .thinking else { return }
            self.problem = "No answer came back, so it’s listening again."
            self.listen()
        }
        waiting = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 90, execute: work)
    }

    /// What was said got no answer: the talk ends, and the chat shows why.
    func unanswered() { if live == nil, phase == .thinking { end() } }

    /// The agent's reply to what was said: spoken aloud, then it listens again.
    func reply(_ text: String) {
        guard live == nil, phase == .thinking else { return }
        waiting?.cancel()
        problem = nil
        phase = .speaking
        // read as words: no markdown marks, no links spelled out
        let plain = text.replacingOccurrences(of: #"[*_`#>]+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"https?://\S+"#, with: "the link", options: .regularExpression)
        let u = AVSpeechUtterance(string: plain)
        u.rate = AVSpeechUtteranceDefaultSpeechRate * 1.02
        if rehearsing { u.volume = 0; NSLog("Violet voice says: %@", plain) }
        mouth.speak(u)
    }

    func speechSynthesizer(_ s: AVSpeechSynthesizer, willSpeakRangeOfSpeechString r: NSRange, utterance: AVSpeechUtterance) {
        DispatchQueue.main.async { self.spoken += 1 }
    }

    func speechSynthesizer(_ s: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {}

    func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        DispatchQueue.main.async { if self.phase == .speaking { self.listen() } }
    }
}

/// The phone's live voice run for this Mac (MacLiveVoice.swift). Phase `.off` while it starts.
protocol LiveVoice: AnyObject {
    var onPhase: (VoiceChat.Phase) -> Void { get set }
    var onHeard: (String) -> Void { get set }
    var onSpoken: () -> Void { get set }
    var onFailed: (String) -> Void { get set }
    /// the microphone's loudness, 0…1, while it listens
    var onLevel: (Double) -> Void { get set }
    /// the talk ended without a fault (another chat, another brain, the Mac went to sleep)
    var onEnded: () -> Void { get set }
    func start() -> Bool
    func end()
    func setMuted(_ on: Bool)
    func interrupt()
}
