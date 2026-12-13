// Voice chat on the Mac: talk, and the agent answers aloud, hands-free. It listens through this Mac's microphone
// (Dictation), sends what you said when you pause, speaks the reply with the Mac's voice, then listens again. The
// ring above the composer is its face: listening to your real level, thinking with its comet, speaking word by word.
// (On the phone the agent already talks; this is the same conversation from the Mac.)
import AVFoundation
import Combine
import SwiftUI

final class VoiceChat: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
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

    func start() {
        guard phase == .off else { return }
        muted = false
        problem = nil
        restarts = []
        listen()
    }

    func end() {
        phase = .off
        pause?.cancel()
        waiting?.cancel()
        ears.cancel()
        mouth.stopSpeaking(at: .immediate)
    }

    /// Stops the agent mid-sentence and listens to you.
    func interrupt() {
        guard phase == .speaking else { return }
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
    func unanswered() { if phase == .thinking { end() } }

    /// The agent's reply to what was said: spoken aloud, then it listens again.
    func reply(_ text: String) {
        guard phase == .thinking else { return }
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
