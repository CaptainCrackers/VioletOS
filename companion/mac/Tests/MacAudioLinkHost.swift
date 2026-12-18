// The Mac standing in for a phone on the live voice server (VioletAgent/MacAudioLink.swift): microphone framing,
// the player's reports, its controls, and which bus events become lines of the chat. Run by `make test-unit`.
import Foundation

var failures = 0
func check(_ ok: @autoclosure () -> Bool, _ what: String, line: Int = #line) {
    if !ok() { failures += 1; print("FAIL (line \(line)): \(what)") }
}

@main
enum MacAudioLinkHost {
    static func main() {
        framing()
        playback()
        turns()
        if failures > 0 { print("\(failures) failed"); exit(1) }
        print("MacAudioLinkHost: ok")
    }

    static func framing() {
        // 48 kHz in, 16 kHz out in the phone's 512-sample frames, nothing lost across calls
        var link = MacAudioLink()
        var frames: [Data] = []
        for _ in 0..<10 { frames += link.mic([Float](repeating: 0.5, count: 480), rate: 48000) }  // 100 ms
        check(frames.count == 3, "1600 samples at 16 kHz are 3 whole frames, got \(frames.count)")
        check(frames.allSatisfy { $0.count == 1024 }, "each frame is 512 s16le samples")
        let first = frames[1].withUnsafeBytes { Int16(littleEndian: $0.loadUnaligned(fromByteOffset: 0, as: Int16.self)) }
        check(abs(Int(first) - 16383) <= 1, "level kept: \(first)")
        // 16 kHz in is passed through sample for sample
        var same = MacAudioLink()
        let ramp = (0..<512).map { Float($0) / 1024 }
        let out = same.mic(ramp, rate: 16000)
        check(out.count == 1, "512 samples at 16 kHz are one frame")
        let s = out[0].withUnsafeBytes { raw in (0..<512).map { Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self)) } }
        check(s[0] == 0 && abs(Int(s[511]) - Int(511.0 / 1024 * 32767)) <= 1, "no sample added or dropped")
    }

    static func playback() {
        var link = MacAudioLink()
        var pcm = Data(); for v: Int16 in [16384, -16384, 0, 0] { withUnsafeBytes(of: v.littleEndian) { pcm.append(contentsOf: $0) } }
        let f = link.enqueue(seg: 7, pcm: pcm)
        check(f == [0.5, -0.5, 0, 0], "24 kHz s16le becomes the player's floats")
        _ = link.enqueue(seg: 8, pcm: pcm)
        let r = link.finished()
        check(r?["type"] as? String == "played" && r?["seg"] as? Int == 7 && r?["samples"] as? Int == 4 && r?["done"] as? Bool == true,
              "a finished chunk is reported played, as the phone does")
        let stop = link.stopped(played: 5)
        check(stop["type"] as? String == "stopped" && stop["seg"] as? Int == 8 && stop["samples"] as? Int == 1, "barge-in: stopped in seg 8 after 1 sample")
        check(link.queued.isEmpty, "a stop clears the player")
        check(link.stopped(played: 0)["seg"] as? Int == -1, "a stop with nothing playing names no segment")
        check(MacAudioLink.player(["type": "stop"]) == .stop, "stop")
        check(MacAudioLink.player(["type": "duck", "gain": 0.2]) == .gain(0.2), "duck")
        check(MacAudioLink.player(["type": "unduck"]) == .gain(1), "unduck")
        check(MacAudioLink.player(["type": "end", "seg": 3]) == .none, "end of a reply needs nothing of the player")
    }

    static func turns() {
        var link = MacAudioLink()
        check(link.turn(["kind": "ready"]) == .ready, "ready starts the microphone")
        check(link.turn(["kind": "partial", "text": "what's the"]) == .heard("what's the"), "words as they are heard")
        check(link.turn(["kind": "user_turn", "text": " what's the time "]) == .user("what's the time"), "your turn is a line")
        check(link.turn(["kind": "user_turn", "text": ""]) == .none, "an empty turn is no line")
        check(link.turn(["kind": "assistant_audio_start"]) == .speaking, "speaking")
        check(link.turn(["kind": "assistant_partial", "id": "r1", "text": "It's three"]) == .none, "partials wait")
        check(link.turn(["kind": "assistant_partial", "id": "r1", "text": "It's three o'clock."]) == .none, "partials wait")
        check(link.turn(["kind": "assistant_turn", "id": "r1", "text": "It's three"]) == .assistant("It's three o'clock."),
              "the reply line is the whole reply, not only what was heard before a barge-in")
        check(link.turn(["kind": "assistant_turn", "id": "r2", "text": ""]) == .listening, "an empty reply adds no line")
        check(link.turn(["kind": "level"]) == .none, "levels move nothing")
    }
}
