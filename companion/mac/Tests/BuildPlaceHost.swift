// Where a finished build goes (VioletAgent/BuildPlace.swift): the four rules, and the one sentence each card shows.
// Pure Foundation, no app, no phone. Run by `make test-unit`.
import Foundation

var failures = 0
func check(_ ok: @autoclosure () -> Bool, _ what: String, line: Int = #line) {
    if !ok() { failures += 1; print("FAIL (line \(line)): \(what)") }
}

@main
enum BuildPlaceHost {
    typealias F = BuildPlace.Facts
    typealias P = BuildPlace.Places

    static func main() {
        rules()
        words()
        if failures > 0 { print("\(failures) failed"); exit(1) }
        print("BuildPlaceHost: ok")
    }

    static func facts(_ change: (inout F) -> Void) -> F {
        var f = F()
        change(&f)
        return f
    }

    static func rules() {
        let decide = BuildPlace.decide
        // 1. asked on a handset: it goes there alone, installed or as a card as that handset says
        check(decide(facts { $0.asker = .handset("h"); $0.handset = "h" }) == P(preview: false, handset: "h", delivery: .install),
              "asked on the handset: installed there")
        check(decide(facts { $0.asker = .handset("h"); $0.autoApps = false }) == P(preview: false, handset: "h", delivery: .card),
              "with Install apps when ready off: a card")
        check(decide(facts { $0.asker = .handset("h"); $0.system = true }) == P(preview: false, handset: "h", delivery: .card),
              "a system change is always a card")
        // 2. a mission asked on the Mac: Preview only, whatever the switch
        check(decide(facts { $0.mission = true; $0.handset = "h"; $0.alsoHandset = true; $0.once = true })
              == P(preview: true, handset: nil, delivery: nil), "a mission ignores the switch")
        // 3. a system change asked on the Mac: Preview, and a card on the handset only by the switch or Once
        check(decide(facts { $0.system = true; $0.handset = "h" }) == P(preview: true, handset: nil, delivery: nil),
              "a system change stays in Preview with the switch off")
        check(decide(facts { $0.system = true; $0.handset = "h"; $0.alsoHandset = true }) == P(preview: true, handset: "h", delivery: .card),
              "with the switch on: a card on the handset")
        check(decide(facts { $0.system = true; $0.handset = "h"; $0.once = true }) == P(preview: true, handset: "h", delivery: .card),
              "with Once: a card on the handset")
        // 4. an app asked on the Mac: Preview; the handset only by the switch or Once (no exception for an app
        //    already on the handset: it stays in Preview and its card asks)
        check(decide(facts { $0.handset = "h" }) == P(preview: true, handset: nil, delivery: nil),
              "an app stays in Preview with the switch off, also one that is on the handset")
        check(decide(facts { $0.handset = "h"; $0.alsoHandset = true }) == P(preview: true, handset: "h", delivery: .install),
              "with the switch on: Preview and the handset")
        check(decide(facts { $0.handset = "h"; $0.once = true }) == P(preview: true, handset: "h", delivery: .install),
              "with Once: Preview and the handset")
        check(decide(facts { $0.handset = "h"; $0.alsoHandset = true; $0.autoApps = false }) == P(preview: true, handset: "h", delivery: .card),
              "a handset with Install apps when ready off gets a card")
        check(decide(facts { $0.handset = "h"; $0.hasPreview = false }) == P(preview: false, handset: "h", delivery: .install),
              "a Mac without Preview puts it on the handset, the only place there is")
        check(decide(facts { $0.hasPreview = false }) == P(preview: false, handset: nil, delivery: nil),
              "no Preview and no handset: nowhere yet")
        // none or two handsets (nil): never delivered from the Mac's side
        for change in [{ (f: inout F) in f.alsoHandset = true }, { $0.once = true }, { $0.hasPreview = false }, { $0.system = true; $0.once = true }] {
            check(decide(facts(change)).handset == nil, "with no one handset nothing goes to a handset")
        }
    }

    static func words() {
        typealias C = BuildPlace.Card
        func card(_ change: (inout C) -> Void) -> C {
            var c = C()
            change(&c)
            return c
        }
        let rows: [(C, String, [BuildPlace.Key])] = [
            (card { $0.preview = .installed; $0.handsetPaired = true }, "Ready in Preview. Install on your handset?", [.once, .always]),
            (card { $0.preview = .installed }, "Ready in Preview.", []),
            (card { $0.preview = .installed; $0.handsetPaired = true; $0.mission = true }, "Ready in Preview.", []),
            (card { $0.preview = .installed; $0.handset = .installing; $0.handsetPaired = true }, "In Preview. Installing on your handset…", []),
            (card { $0.preview = .installed; $0.handset = .installed; $0.handsetPaired = true }, "In Preview and on your handset.", []),
            (card { $0.preview = .installed; $0.handset = .sent; $0.handsetPaired = true }, "In Preview. Sent to your handset: tap Install there.", []),
            (card { $0.preview = .installed; $0.handset = .waiting; $0.handsetPaired = true }, "In Preview. Waits for your handset.", []),
            (card { $0.asked = .handset("h"); $0.handset = .installing }, "Installing on your handset…", []),
            (card { $0.asked = .handset("h"); $0.handset = .installed }, "On your handset.", []),
            (card { $0.asked = .handset("h"); $0.handset = .sent }, "Ready. Tap Install on your handset.", []),
            (card { $0.preview = .installed; $0.handset = .failed; $0.reason = "It is away." }, "Couldn't install on your handset: It is away.", [.tryAgain]),
            (card { $0.preview = .waiting; $0.previewWait = "Preview isn't set up on this Mac yet." }, "Preview isn't set up on this Mac yet.", []),
            (card { _ in }, "", []),
        ]
        for (c, words, keys) in rows {
            check(BuildPlace.words(c) == words, "words: \(words) (got \(BuildPlace.words(c)))")
            check(BuildPlace.keys(c) == keys, "keys of: \(words)")
        }
        check(BuildPlace.Asker(saved: BuildPlace.Asker.handset("k").saved) == .handset("k") && BuildPlace.Asker(saved: "mac") == .mac,
              "who asked is kept on a card and read back")
    }
}
