// The Mac standing in for a phone on Violet's live voice server (voice/violet_voice/host.py): the same framed link a
// phone's audio takes through the Mac. In: the Mac microphone as 16 kHz s16le mono in 512-sample frames (what a phone
// sends). Out: 24 kHz s16le segments to play, the player's controls (stop, duck, pause), and the player's reports
// back (played, stopped) as the phone's player gives them (apps/open/agent/src/voice.rs). Pure Foundation, so the
// framing and turn routing are checked on the host (Tests/MacAudioLinkHost.swift).
import Foundation

struct MacAudioLink {
    static let micRate = 16000.0
    static let micFrame = 512
    static let playRate = 24000.0

    // MARK: microphone

    private var pending: [Int16] = []
    /// the resampler's position, in input samples after `last`
    private var phase = 1.0
    private var last: Float = 0

    /// Microphone samples at `rate` (mono float) as the phone's frames: 16 kHz s16le, 512 samples each.
    mutating func mic(_ samples: [Float], rate: Double) -> [Data] {
        guard !samples.isEmpty, rate > 0 else { return [] }
        let step = rate / Self.micRate
        var pos = phase
        let count = samples.count + 1  // index 0 is the previous call's last sample
        func at(_ i: Int) -> Float { i == 0 ? last : samples[i - 1] }
        while pos <= Double(count - 1) {
            let i = Int(pos), f = Float(pos - Double(i))
            let v = at(i) * (1 - f) + at(min(i + 1, count - 1)) * f
            pending.append(Int16(max(-32767, min(32767, v * 32767))))
            pos += step
        }
        phase = pos - Double(count - 1)
        last = samples[samples.count - 1]
        var out: [Data] = []
        while pending.count >= Self.micFrame {
            let frame = pending.prefix(Self.micFrame).map(\.littleEndian)
            out.append(frame.withUnsafeBufferPointer { Data(buffer: $0) })
            pending.removeFirst(Self.micFrame)
        }
        return out
    }

    // MARK: playback

    struct Chunk: Equatable { let seg: UInt32; let samples: Int; let start: Int }
    /// what the player holds, oldest first, positioned on its own clock (samples since the last stop)
    private(set) var queued: [Chunk] = []
    private var end = 0

    /// 24 kHz s16le from the server as float samples, and the chunk to account for.
    mutating func enqueue(seg: UInt32, pcm: Data) -> [Float] {
        let n = pcm.count / 2
        var out = [Float](repeating: 0, count: n)
        pcm.withUnsafeBytes { raw in
            for i in 0..<n {
                out[i] = Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) / 32768
            }
        }
        queued.append(Chunk(seg: seg, samples: n, start: end))
        end += n
        return out
    }

    /// The oldest chunk finished playing: the phone's report for it.
    mutating func finished() -> [String: Any]? {
        guard !queued.isEmpty else { return nil }
        let c = queued.removeFirst()
        return ["type": "played", "seg": Int(c.seg), "samples": c.samples, "done": true]
    }

    /// The player stopped having played `played` samples since the last stop: the phone's report, and nothing queued.
    mutating func stopped(played: Int) -> [String: Any] {
        let head = queued.first { $0.start + $0.samples > played }
        queued = []
        end = 0
        guard let head else { return ["type": "stopped", "seg": -1, "samples": 0] }
        return ["type": "stopped", "seg": Int(head.seg), "samples": max(0, played - head.start)]
    }

    enum Player: Equatable { case stop, gain(Float), pause, resume, none }

    /// A control from the voice server, for the Mac's player.
    static func player(_ control: [String: Any]) -> Player {
        switch control["type"] as? String {
        case "stop": return .stop
        case "duck": return .gain(Float((control["gain"] as? NSNumber)?.doubleValue ?? 0.3))
        case "unduck": return .gain(1)
        case "pause": return .pause
        case "resume": return .resume
        default: return .none
        }
    }

    // MARK: turns

    enum Turn: Equatable {
        case ready, listening, heard(String), user(String), speaking, assistant(String), failed(String), none
    }
    private var replies: [String: String] = [:]

    /// One event on the voice server's bus, as the Mac chat takes it: what you said and what Violet said are lines
    /// of the current chat; the rest moves the ring.
    mutating func turn(_ m: [String: Any]) -> Turn {
        let text = (m["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        switch m["kind"] as? String {
        case "ready": return .ready
        case "partial": return .heard(text)
        case "user_turn": return text.isEmpty ? .none : .user(text)
        case "assistant_audio_start": return .speaking
        case "assistant_partial":
            replies["\(m["id"] ?? "")"] = text
            return .none
        case "assistant_turn":
            let full = replies.removeValue(forKey: "\(m["id"] ?? "")") ?? ""
            let shown = full.count > text.count ? full : text
            return shown.isEmpty ? .listening : .assistant(shown)
        case "error": return .failed(m["message"] as? String ?? "")
        default: return .none
        }
    }
}
