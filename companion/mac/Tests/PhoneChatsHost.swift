// The Mac's chats on a phone (VioletAgent/PhoneChats.swift, docs/agent-protocol.md "The Mac's chats on the
// phone"): the messages the Mac makes, held against the samples the phone's own tests parse
// (apps/open/agent/src/chats.rs), their limits, and what the Mac does with a `chat_say`. Pure Foundation, no app,
// no phone. Run by `make test-unit`.
import Foundation

var failures = 0
func check(_ ok: @autoclosure () -> Bool, _ what: String, line: Int = #line) {
    if !ok() { failures += 1; print("FAIL (line \(line)): \(what)") }
}

func json(_ text: String) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
}

/// The same fields with the same values, whatever their order.
func same(_ a: [String: Any], _ b: [String: Any]) -> Bool {
    NSDictionary(dictionary: a).isEqual(to: b)
}

@main
enum PhoneChatsHost {
    static let id = "0a0a0a0a-0000-4000-8000-000000000001"
    static let mid = "00112233445566778899aabbccddeeff"

    static func main() {
        samples()
        limits()
        sayInOrder()
        peers()
        if failures > 0 { print("\(failures) failed"); exit(1) }
        print("PhoneChatsHost: ok")
    }

    static func at(_ seconds: Double) -> Date { Date(timeIntervalSince1970: seconds) }

    static func chat(_ id: String = id, lines: [ChatFile.Line] = [], cards: [ChatFile.Card] = [], updated: Double = 1734400300) -> ChatFile {
        ChatFile(id: id, title: "Focus timer", started: at(1734400000), updated: at(updated), lines: lines, cards: cards, cardsRev: 3)
    }

    // MARK: the samples of section 3, as the phone parses them

    static func samples() {
        let list = PhoneChats.list([chat(lines: (0..<14).map { ChatFile.Line(id: "l\($0)", user: true, text: "x", at: at(1734400000)) })],
                                   current: id, model: { _ in "ChatGPT" })
        check(same(list, json(#"{"t":"chat_list","v":1,"current":"0a0a0a0a-0000-4000-8000-000000000001","chats":[{"id":"0a0a0a0a-0000-4000-8000-000000000001","title":"Focus timer","n":14,"c":3,"at":1734400300,"model":"ChatGPT"}]}"#)),
              "chat_list as the sample: \(list)")

        var lines = (0..<14).map { ChatFile.Line(id: "l\($0)", user: false, text: "x", at: at(1734400000)) }
        lines[10] = ChatFile.Line(id: "l10", user: true, text: "…", at: at(1734400000), via: "phone", from: "key", mid: mid)
        let card = ChatFile.Card(id: "…", title: "Focus Timer", stage: "installed", asked: "key", handset: .installed,
                                 words: "On your handset.", at: at(1734400200))
        var part = PhoneChats.part(chat(lines: lines, cards: [card]), from: 10)
        part["lines"] = (part["lines"] as? [[String: Any]])?.prefix(1).map { $0 }
        check(same(part, json(#"{"t":"chat_part","v":1,"id":"0a0a0a0a-0000-4000-8000-000000000001","from":10,"n":14,"c":3,"lines":[{"u":true,"text":"…","at":1734400000,"via":"phone","mid":"00112233445566778899aabbccddeeff"}],"cards":[{"id":"…","title":"Focus Timer","stage":"installed","words":"On your handset."}]}"#)),
              "chat_part as the sample: \(part)")
        check((PhoneChats.part(chat(lines: lines), from: 10)["lines"] as? [[String: Any]])?[1]["mid"] == nil, "mid only on a line typed on a phone")

        check(same(PhoneChats.live(id, .thinking), json(#"{"t":"chat_live","id":"0a0a0a0a-0000-4000-8000-000000000001","state":"thinking"}"#)), "chat_live thinking")
        check(same(PhoneChats.live(id, .writing("…")), json(#"{"t":"chat_live","id":"0a0a0a0a-0000-4000-8000-000000000001","state":"writing","text":"…"}"#)), "chat_live writing")
        check(same(PhoneChats.live(id, .idle), json(#"{"t":"chat_live","id":"0a0a0a0a-0000-4000-8000-000000000001","state":"idle"}"#)), "chat_live idle")
        check(same(PhoneChats.said(id: id, mid: mid), json(#"{"t":"chat_said","id":"0a0a0a0a-0000-4000-8000-000000000001","mid":"00112233445566778899aabbccddeeff","status":"ok"}"#)), "chat_said ok")
        check(same(PhoneChats.said(id: id, mid: mid, error: PhoneChats.busyElsewhere),
                   json(#"{"t":"chat_said","id":"0a0a0a0a-0000-4000-8000-000000000001","mid":"00112233445566778899aabbccddeeff","status":"error","error":"Your Mac is answering in another chat. Try again in a moment."}"#)),
              "chat_said error")

        // phone to Mac
        let need = PhoneChats.need(json(#"{"t":"chat_need","id":"0a0a0a0a-0000-4000-8000-000000000001","from":10}"#))
        check(need?.id == id && need?.from == 10, "chat_need")
        let say = PhoneChats.Say(json(#"{"t":"chat_say","id":"0a0a0a0a-0000-4000-8000-000000000001","mid":"00112233445566778899aabbccddeeff","text":"…","new":true}"#))
        check(say?.id == id && say?.mid == mid && say?.text == "…" && say?.new == true, "chat_say")
        var peer = PhoneChats.Peer(hello: json(#"{"t":"hello","chats":1,"auto_apps":false,"auto_system":true}"#))
        check(peer.chats && !peer.autoApps && peer.autoSystem, "a phone's hello")
        peer.take(prefs: json(#"{"t":"install_prefs","apps":true,"system":false}"#))
        check(peer.autoApps && !peer.autoSystem, "install_prefs")
    }

    // MARK: limits

    static func limits() {
        // a chat_part never passes 12,000 bytes and always carries a line
        let many = (0..<400).map { ChatFile.Line(id: "l\($0)", user: $0 % 2 == 0, text: String(repeating: "word ", count: 200), at: at(1)) }
        var from = 0
        var parts = 0
        while from < many.count {
            let part = PhoneChats.part(chat(lines: many), from: from)
            let got = (part["lines"] as? [[String: Any]])?.count ?? 0
            check(PhoneChats.size(part) <= PhoneChats.mostPart, "a part is at most 12,000 bytes (\(PhoneChats.size(part)))")
            check(got >= 1, "and carries a line")
            guard got > 0 else { break }
            from += got
            parts += 1
        }
        check(from == many.count && parts > 1, "every line is reached, a part at a time")

        // one line of 20,000 bytes is cut on a character boundary and ends with "…"
        let wide = String(repeating: "é", count: 10_000)
        let part = PhoneChats.part(chat(lines: [ChatFile.Line(id: "w", user: true, text: wide, at: at(1))]), from: 0)
        let text = ((part["lines"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        check(text.utf8.count <= PhoneChats.mostLine && text.hasSuffix("…") && text.dropLast().allSatisfy { $0 == "é" },
              "a long line is cut whole characters at a time (\(text.utf8.count) bytes)")
        // one of quotes, which double when written as JSON, still fits
        let quotes = PhoneChats.part(chat(lines: [ChatFile.Line(id: "q", user: true, text: String(repeating: "\"", count: 20_000), at: at(1))]), from: 0)
        check(PhoneChats.size(quotes) <= PhoneChats.mostPart && (quotes["lines"] as? [[String: Any]])?.count == 1, "a line of quotes still fits")

        // the list: 24 at most, newest first, titles and models cut, empty chats left out
        var chats = (0..<30).map { i in
            chat(String(format: "0a0a0a0a-0000-4000-8000-%012d", i), lines: [ChatFile.Line(id: "l", user: true, text: "x", at: at(1))],
                 updated: 1000 + Double(i))
        }
        chats[0].title = String(repeating: "t", count: 80)
        chats.append(chat("0a0a0a0a-0000-4000-8000-999999999999", updated: 9999))
        let list = PhoneChats.list(chats.shuffled(), current: chats[29].id, model: { _ in String(repeating: "m", count: 40) })
        let rows = list["chats"] as? [[String: Any]] ?? []
        check(rows.count == 24, "at most 24 chats")
        check(rows.map { $0["at"] as? Int ?? 0 } == (6..<30).reversed().map { 1000 + $0 }, "newest first, the empty one left out")
        check(rows.allSatisfy { ($0["model"] as? String)?.count == 24 }, "a model is at most 24 characters")
        check(list["current"] as? String == chats[29].id, "the current chat is named")
        let old = PhoneChats.list([chats[0]], current: chats[0].id, model: { _ in "Inkling" })
        check(((old["chats"] as? [[String: Any]])?.first?["title"] as? String)?.count == 60, "a title is at most 60 characters")
        check(PhoneChats.list(chats, current: "0a0a0a0a-0000-4000-8000-999999999999", model: { _ in "" })["current"] is NSNull,
              "a current chat with nothing in it is not named")
    }

    // MARK: chat_say, step by step

    static func sayInOrder() {
        func say(_ text: String = "hello", id: String = id, mid: String = mid, new: Bool = false) -> PhoneChats.Say {
            PhoneChats.Say(["id": id, "mid": mid, "text": text, "new": new])!
        }
        let other = "0a0a0a0a-0000-4000-8000-000000000002"
        let here = chat(lines: [ChatFile.Line(id: "1", user: true, text: "earlier", at: at(1))])
        // 1. too long, or empty
        check(PhoneChats.check(say(String(repeating: "a", count: 4097)), chat: here, current: id, refusal: nil, busy: false) == .error(PhoneChats.tooLong),
              "over 4,096 bytes")
        check(PhoneChats.check(say(""), chat: here, current: id, refusal: "Sign in", busy: true) == .error(PhoneChats.tooLong), "empty, first of all")
        check(PhoneChats.check(say(String(repeating: "a", count: 4096)), chat: here, current: id, refusal: nil, busy: false) == .accept(new: false),
              "4,096 bytes go")
        // 2. a line of that chat already has this mid: ok again, nothing else (also before a refusal or a busy Mac)
        var sent = here
        sent.lines.append(ChatFile.Line(id: "2", user: true, text: "hello", at: at(2), via: "phone", from: "key", mid: mid))
        check(PhoneChats.check(say(), chat: sent, current: other, refusal: "Sign in", busy: true) == .again, "a repeated mid: ok again")
        check(PhoneChats.check(say(), chat: here, current: other, waiting: [mid], refusal: nil, busy: true) == .again,
              "one waiting in line here: ok again, not added twice")
        // 3. unknown chat without new
        check(PhoneChats.check(say(), chat: nil, current: id, refusal: "Sign in", busy: true) == .error(PhoneChats.gone), "no longer on the Mac")
        // 4. the chat's model cannot answer
        check(PhoneChats.check(say(), chat: here, current: id, refusal: "Sign in to ChatGPT on your Mac.", busy: true)
              == .error("Sign in to ChatGPT on your Mac."), "the engine's own refusal")
        check(PhoneChats.check(say(new: true), chat: nil, current: id, refusal: "Inkling is off.", busy: false) == .error("Inkling is off."),
              "a new chat on a model that cannot answer")
        // 5. another chat while the Mac answers
        check(PhoneChats.check(say(id: other), chat: chat(other), current: id, refusal: nil, busy: true) == .error(PhoneChats.busyElsewhere),
              "busy in another chat")
        check(PhoneChats.check(say(), chat: here, current: id, refusal: nil, busy: true) == .accept(new: false), "busy in this chat: it waits behind")
        // 6. otherwise it goes, made first when new
        check(PhoneChats.check(say(id: other), chat: chat(other), current: id, refusal: nil, busy: false) == .accept(new: false), "another chat, idle")
        check(PhoneChats.check(say(id: other, new: true), chat: nil, current: id, refusal: nil, busy: false) == .accept(new: true), "a chat the phone made")
        // what cannot be a phone's id is refused
        check(PhoneChats.check(say(mid: "XYZ"), chat: here, current: id, refusal: nil, busy: false) == .error(PhoneChats.unidentified), "a bad mid")
        check(PhoneChats.check(say(id: "Chat"), chat: nil, current: id, refusal: nil, busy: false) == .error(PhoneChats.unidentified), "a bad chat id")

        // the same line sent twice is answered ok both times and is one line: once added, the second is `again`
        var store = here
        var added = 0
        for _ in 0..<2 {
            switch PhoneChats.check(say(), chat: store, current: id, refusal: nil, busy: false) {
            case .accept:
                added += 1
                store.lines.append(ChatFile.Line(id: "n\(added)", user: true, text: "hello", at: at(3), via: "phone", mid: mid))
            case .again: break
            case .error(let why): check(false, "refused: \(why)")
            }
        }
        check(added == 1 && store.lines.count == 2, "a repeated mid is added once")
    }

    static func peers() {
        let old = PhoneChats.Peer(hello: json(#"{"t":"hello","typed_status":true,"conversation_id":"abc"}"#))
        check(!old.chats && old.autoApps && !old.autoSystem, "a phone on 20: no chats, auto apps on, system off")
        check(old.outgoing(PhoneChats.live(id, .idle)) == nil, "nothing is built for a phone without chats")
        check(PhoneChats.Peer(hello: json(#"{"t":"hello","chats":2}"#)).chats == false, "another version of chats is not this one")
        check(PhoneChats.Peer(hello: json(#"{"t":"hello","chats":1}"#)).outgoing(PhoneChats.live(id, .idle)) != nil, "a phone with chats gets them")
    }
}
