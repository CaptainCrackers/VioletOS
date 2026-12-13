// Host test for Mac-origin typed message audio gating in BroAgent:
// verifies default-off silence, opt-in speech, text sync, delayed buildDone,
// toggling opt-in off mid-speech, and mixed Mac/phone turns.
import Foundation

@main
enum MacTypedAudioHost {
    private static func fail(_ message: String) -> Never {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }

    private static func assertTrue(_ cond: @autoclosure () -> Bool, _ message: String) {
        if !cond() { fail(message) }
    }

    private static func loudPCM24kBase64(samples: Int = 8000) -> String {
        var data = Data(count: samples * 2)
        data.withUnsafeMutableBytes { dst in
            let ptr = dst.bindMemory(to: Int16.self)
            for i in 0..<samples {
                let v = Int16(sin(Double(i) * 0.15) * 14000.0)
                ptr[i] = v.littleEndian
            }
        }
        return data.base64EncodedString()
    }

    private static func jsonString(_ obj: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: obj)
        return String(data: data, encoding: .utf8)!
    }

    static func main() {
        let receipt = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("bro-mac-typed-audio-\(UUID().uuidString).json")
        let bro = BroAgent(buildReceipt: receipt)

        var busEvents: [[String: Any]] = []
        var pcmChunks: [(UInt32, Int)] = []
        var controls: [[String: Any]] = []

        bro.onBus = { busEvents.append($0) }
        bro.onPCM = { seg, data in pcmChunks.append((seg, data.count)) }
        bro.onControl = { controls.append($0) }

        let loudAudio = loudPCM24kBase64()

        // 1. Mac-typed turn with default-off opt-in: audio is suppressed, text sync works.
        bro.text("Build a daily quote app", origin: .macText)
        bro.handleMessage(jsonString(["type": "violet.build", "id": 7, "request": "Daily Quote"]))
        bro.handleMessage(jsonString(["type": "session.output_audio.delta", "delta": loudAudio]))
        bro.handleMessage(jsonString(["type": "watch.result", "delivery": "text", "requestId": "r1", "text": "Starting your daily quote app build."]))

        assertTrue(pcmChunks.isEmpty, "default-off Mac-typed turn must not emit phone PCM")
        assertTrue(!busEvents.contains { ($0["kind"] as? String) == "assistant_audio_start" },
                   "default-off Mac-typed turn must not emit assistant_audio_start")
        assertTrue(busEvents.contains { ($0["kind"] as? String) == "user_turn" && ($0["text"] as? String) == "Build a daily quote app" },
                   "Mac-typed user_turn must sync")
        assertTrue(busEvents.contains { ($0["kind"] as? String) == "assistant_turn" && ($0["text"] as? String) == "Starting your daily quote app build." },
                   "Mac-typed assistant_turn must sync")

        // 2. Mixed phone-spoken turn while Mac build #7 is running: must speak on phone.
        bro.handleMessage(jsonString(["type": "session.input_transcript.delta", "delta": "What time is it?"]))
        bro.handleMessage(jsonString(["type": "session.output_transcript.delta", "delta": "It is noon."]))
        bro.handleMessage(jsonString(["type": "session.output_audio.delta", "delta": loudAudio]))
        assertTrue(!pcmChunks.isEmpty, "phone-spoken turn must still play phone PCM while opt-in is off")
        let pcmAfterPhone = pcmChunks.count

        // 3. Delayed buildDone for Mac build #7 after a phone turn: must stay silent on phone.
        bro.buildDone(7, status: "done", result: "Installed Daily Quote on your phone.")
        bro.handleMessage(jsonString(["type": "session.output_audio.delta", "delta": loudAudio]))
        assertTrue(pcmChunks.count == pcmAfterPhone, "delayed Mac-origin buildDone must stay silent while opt-in is off")

        // 4. Opt-in enabled: Mac-typed turn routes speech to phone, and turning it off mid-speech stops playback.
        bro.setSpeakMacReplies(true)
        bro.text("Say hello on the phone", origin: .macText)
        bro.handleMessage(jsonString(["type": "session.output_audio.delta", "delta": loudAudio]))
        assertTrue(pcmChunks.count > pcmAfterPhone, "opt-in enabled must route Mac-typed speech to phone")

        let controlsBeforeOff = controls.count
        bro.setSpeakMacReplies(false)
        assertTrue(controls.dropFirst(controlsBeforeOff).contains { ($0["type"] as? String) == "stop" },
                   "disabling opt-in mid-speech must stop phone playback")

        // Handset composer turns retain a distinct origin for receipt routing,
        // and keep phone speech enabled when Mac reply speech is disabled.
        let beforeHandsetText = pcmChunks.count
        bro.text("Receipt origin probe", origin: .phoneText)
        bro.handleMessage(jsonString(["type": "session.output_audio.delta", "delta": loudAudio]))
        assertTrue(busEvents.contains { ($0["kind"] as? String) == "user_turn" && ($0["origin"] as? String) == "phone_text" },
                   "handset typed turn must retain its origin for receipt binding")
        assertTrue(pcmChunks.count > beforeHandsetText, "handset typed replies must still play phone speech")

        bro.terminate()
        print("MacTypedAudioHost: ok")
    }
}
