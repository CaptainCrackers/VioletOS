// The life of a build that a phone asked for: what is remembered, what is retried, and what the phone is told.
import Foundation

@main
enum MissionBuildsHost {
    static var failures = 0

    static func check(_ ok: Bool, _ what: String, line: Int = #line) {
        if !ok { failures += 1; print("FAIL line \(line): \(what)") }
    }

    static func mission(_ number: UInt64, _ title: String = "Focus Timer") -> AppMission {
        AppMission(brief: "VioletOS Mission #\(number): \(title)\nCategory: Apps | Tier: Starter\nIssue: https://example.com/\(number)")!
    }

    static func book(_ numbers: [UInt64]) -> MissionBook {
        var b = MissionBook()
        for n in numbers { _ = b.submit(mission(n), canRepeat: true) }
        return b
    }

    static func stages(_ rows: [[String: Any]], _ key: String = "id") -> [String] {
        rows.map { "\($0[key]!):\($0["stage"]!)" }
    }

    static let app = MissionBuild.Artifact(name: "focus", title: "Focus Timer")

    static func main() throws {
        try aHistoryIsReadByOldAndNew()
        interruptedWork()
        outcomes()
        stopping()
        askingAgain()
        lateReceipts()
        pairingAgain()
        whatThePhoneIsTold()
        oldPhones()
        resending()
        askingForTheHello()
        print(failures == 0 ? "MissionBuildsHost: ok" : "MissionBuildsHost: \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }

    static func aHistoryIsReadByOldAndNew() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mission-builds-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MissionBuildStore(directory: dir)
        var b = book([178])
        b.stop(178)
        b.retry(178)
        b.stop(178)
        try store.save(b.jobs)
        let back = try store.load().jobs
        try store.setAside()
        check(try store.load().jobs.count == 1, "until the next one is saved, the original can be read again")
        try store.save([])
        check(try store.load().jobs.isEmpty && FileManager.default.contentsOfDirectory(atPath: dir.path).count == 2, "a damaged history is kept, and the next one starts")
        try store.save(b.jobs)
        check(back.first?.attempt == 2 && back.first?.stopped == true && back.first?.since != nil, "the new fields survive a restart")
        check(back.first?.stage == .failed, "a stopped build is one an older app can read")
        // jobs.json as 1.3.7 wrote it
        let old = #"[{"id":178,"title":"Focus Timer","brief":"b","created":786000000,"stage":"failed","detail":"why"}]"#
        try Data(old.utf8).write(to: dir.appendingPathComponent("jobs.json"))
        let read = try store.load().jobs
        check(read.first?.tries == 1 && read.first?.stopped == nil && read.first?.detail == "why", "an old history still opens")
        // one row of three is damaged, or from a later app
        let mixed = #"[{"id":1,"title":"A","brief":"b","created":786000000,"stage":"queued","detail":""},{"id":2,"title":"B","brief":"b","created":786000000,"stage":"shipped","detail":""},{"id":3,"title":"C","brief":"b","created":786000000,"stage":"installed","detail":""}]"#
        try Data(mixed.utf8).write(to: dir.appendingPathComponent("jobs.json"))
        let rest = try store.load()
        check(rest.damaged && rest.jobs.map(\.id) == [1, 3], "a damaged build does not cost the others")
        try store.save(rest.jobs)
        check(try !store.load().damaged, "and is not missed again")
        try Data("[{\"id\":".utf8).write(to: dir.appendingPathComponent("jobs.json"))
        do { _ = try store.load(); check(false, "half a file is no history") } catch { check(error is DecodingError, "it is damaged, not locked: \(error)") }
    }

    static func interruptedWork() {
        var b = book([1, 2, 3, 4])
        b.change(1) { $0.stage = .building }
        b.change(2) { $0.stage = .installing; $0.artifact = app }
        b.change(3) { $0.stage = .building; $0.artifact = app }
        b.restore()
        check(b.jobs.map(\.stage) == [.failed, .ready, .ready, .queued], "nothing says it is going on without a worker")
        check(b.job(1)!.detail.contains("interrupted"), "and it says why")
        b.interrupt(4)
        check(b.job(4)!.stage == .queued, "one that had not begun still waits for its turn")
        var late = book([4, 9])
        late.refuse(9, "not read")
        late.recover(b.jobs)
        check(late.jobs.map(\.id) == [1, 2, 3, 4, 9] && late.job(4)!.stage == .queued, "a history read late comes first and loses nothing")
    }

    static func outcomes() {
        var b = book([1, 2])
        b.change(1) { $0.stage = .building }
        b.finish(1, reply: "SyntaxError at line 2")
        check(b.job(1)!.stage == .failed && b.job(1)!.detail.contains("SyntaxError at line 2"), "no app means failed, with the reason")
        b.change(2) { $0.stage = .building; $0.artifact = app }
        b.finish(2, reply: "I could not do it")
        check(b.job(2)!.stage == .ready, "a saved app is delivered whatever the builder says")
        check(b.retry(1) && b.job(1)!.stage == .queued && b.job(1)!.tries == 2 && b.job(1)!.detail.isEmpty, "retry builds again")
        check(!b.retry(1) && b.job(1)!.tries == 2, "a second click does nothing")
        b.change(2) { $0.stage = .failed }
        check(b.retry(2) && b.job(2)!.stage == .ready, "an app that was built is only sent again")
    }

    static func stopping() {
        var b = book([1, 2, 3, 4])
        b.change(1) { $0.stage = .building; $0.artifact = app }
        b.change(3) { $0.stage = .ready; $0.artifact = app }
        b.change(4) { $0.stage = .installing; $0.artifact = app }
        check(b.stop(1), "a build that just saved its app can be stopped")
        b.finish(1, reply: "")
        check(b.job(1)!.stage == .failed && b.job(1)!.stopped == true, "and stays stopped when its worker ends")
        check(b.nextReady?.id == 3, "so it is not installed")
        check(b.job(2)!.stage == .queued, "the next one, with the same title, is untouched")
        check(b.stop(2) && b.stop(3) && b.nextQueued == nil && b.nextReady == nil, "waiting ones can be stopped too")
        check(!b.stop(4) && b.job(4)!.stage == .installing, "an app on its way to the phone cannot be called back")
        check(!b.stop(99), "an unknown one is nobody else's")
        check(b.retry(1) && b.job(1)!.stopped == nil && b.job(1)!.stage == .ready, "the kept app can be installed after all")
    }

    static func askingAgain() {
        var b = book([1, 2])
        check(b.submit(mission(1), canRepeat: true) == .running && b.jobs.count == 2, "a live mission is not started twice")
        b.change(1) { $0.stage = .failed; $0.artifact = app }
        check(b.submit(mission(1), canRepeat: false) == .finished && b.job(1)!.stage == .failed, "a repeated message starts nothing")
        check(b.submit(mission(1), canRepeat: true) == .again, "asking again builds again")
        check(b.job(1)!.tries == 2 && b.job(1)!.artifact == nil && b.jobs.map(\.id) == [2, 1], "from the start, behind what waits")
        b.change(1) { $0.stage = .installed }
        check(b.submit(mission(1), canRepeat: true) == .again && b.job(1)!.tries == 3, "also after it was installed, then removed")
        b.refuse(1, "full")
        check(b.job(1)!.stage == .failed && b.job(1)!.detail == "full", "one that could not be saved is shown as failed")
    }

    static func lateReceipts() {
        var b = book([1])
        b.change(1) { $0.stage = .failed; $0.artifact = app; $0.detail = "The phone did not confirm it." }
        check(b.installed(1, attempt: 1) && b.job(1)!.stage == .installed && b.job(1)!.detail.isEmpty, "installed late is installed")
        check(!b.installed(1, attempt: 1), "twice is once")
        b = book([1])
        b.change(1) { $0.stage = .failed; $0.artifact = app }
        b.retry(1)
        check(!b.installed(1, attempt: 1) && b.job(1)!.stage == .ready, "an earlier try says nothing about this one")
        b = book([1])
        b.change(1) { $0.stage = .building }
        check(!b.installed(1, attempt: 1), "nothing is installed that was never built")
        check(!b.installed(7, attempt: 1), "or never asked for")
    }

    static func pairingAgain() {
        var b = book([1, 2, 3, 4])
        b.change(2) { $0.stage = .ready; $0.artifact = app }
        b.change(3) { $0.stage = .installed }
        b.change(4) { $0.stage = .building }
        b.retire()
        check(b.jobs.map(\.stage) == [.failed, .failed, .installed, .failed], "a new pairing starts with nothing going on")
        check(b.nextQueued == nil && b.nextReady == nil, "and starts and installs nothing")
        check(b.job(2)!.stopped == nil, "nobody stopped them")
        check(b.retry(2) && b.job(2)!.stage == .ready, "until its owner asks")
    }

    static func whatThePhoneIsTold() {
        check(MissionBook().snapshot().isEmpty, "no builds is an answer too")
        var b = book(Array(1...30))
        for n in 2...28 { b.change(UInt64(n)) { $0.stage = n % 2 == 0 ? .failed : .installed } }
        b.change(1) { $0.stage = .building }
        let rows = stages(b.snapshot())
        check(rows.count == 15 && rows.suffix(3) == ["1:building", "29:queued", "30:queued"], "every live build, however old: \(rows)")
        b.change(3) { $0.stage = .queued }
        b.change(3) { $0.stage = .failed }
        check(stages(b.snapshot()).contains("3:failed"), "an old mission that just ended is among the latest outcomes")
        b.stop(29)
        check(b.snapshot().first { $0["id"] as? UInt64 == 29 }?["stopped"] as? Bool == true, "stopped is not called failed")
        check(JSONSerialization.isValidJSONObject(b.snapshot()), "it goes on the wire")
        b = book([])
        _ = b.submit(mission(1, String(repeating: "Long ", count: 200)), canRepeat: true)
        check((b.snapshot()[0]["title"] as! String).count == 80, "a title is cut")
    }

    static func oldPhones() {
        var b = book([1, 2, 3])
        b.change(1) { $0.stage = .building }
        b.change(2) { $0.stage = .failed }
        b.change(3) { $0.stage = .installed }
        check(stages(b.messages(), "number").last == "1:building", "the last word is the live build")
        check(stages(b.messages(after: 2), "number") == ["2:failed", "1:building"], "also after another one failed")
        check(stages(b.messages(after: 1), "number") == ["1:building"], "once is enough")
        b.change(1) { $0.stage = .failed }
        check(stages(b.messages(after: 1), "number") == ["1:failed"], "with nothing live, the outcome")
        check(stages(b.messages(), "number").last == "3:installed", "and after reconnecting, the one that clears its tile")
        check(b.messages().allSatisfy { $0["t"] as? String == "mission_build" && $0["id"] == nil }, "in the old form")
    }

    static func askingForTheHello() {
        var w = HelloWatch()
        let t = Date()
        check(!w.ask(at: t), "nobody is connected")
        w.connected(at: t)
        check(!w.ask(at: t + 4) && w.ask(at: t + 5) && !w.ask(at: t + 14) && w.ask(at: t + 15), "it is asked for again until it comes")
        check(w.heard(), "the first of this connection")
        check(!w.heard(), "not a slow one's second")
        check(!w.ask(at: t + 999), "then no more")
        w.connected(at: t + 1000)
        check(w.heard(), "a new connection has a first of its own")
        w.connected(at: t + 1000)
        check(w.ask(at: t + 1005), "every connection needs its own")
    }

    static func resending() {
        var s = MissionSync()
        let t = Date()
        check(!s.again(at: t), "nothing to send")
        check(s.next(at: t) == 1 && !s.again(at: t + 4), "the phone has time to answer")
        check(s.again(at: t + 5) && !s.again(at: t + 20) && s.again(at: t + 35) && s.again(at: t + 3600), "then it goes again, and does not give up")
        check(s.next(at: t + 3600) == 2, "a change gets its own number")
        s.confirm(1)
        check(s.again(at: t + 3606), "an answer to the older one is not enough")
        s.confirm(9)
        check(s.again(at: t + 3700), "nor a number that was never sent")
        s.confirm(2)
        s.confirm(1)
        check(!s.again(at: t + 9999), "answered")
        check(BuildCardID.mission("ab", 1) != BuildCardID.mission("cd", 1), "two phones' cards differ")
    }
}
