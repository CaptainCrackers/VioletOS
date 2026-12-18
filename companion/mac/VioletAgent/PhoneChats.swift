// The Mac's chats on a phone (docs/agent-protocol.md, "The Mac's chats on the phone"). The chats live on the Mac
// (UnifiedChatStore.swift); a phone's Agent app is a window onto them through the pairing it already has. The Mac
// publishes the list, the phone pulls the lines it lacks and sends lines into a chat. Every message can be applied
// twice, and nothing is sent on a timer.
//
// This file only makes and checks the messages. Pure Foundation, so a host test calls it (Tests/PhoneChatsHost.swift).
import Foundation

enum PhoneChats {
    static let version = 1
    static let mostChats = 24, mostTitle = 60, mostModel = 24
    static let mostPart = 12_000, mostLine = 6_000, mostCards = 8, mostWords = 160
    static let mostSay = 4_096
    static let busyElsewhere = "Your Mac is answering in another chat. Try again in a moment."
    static let gone = "This chat is no longer on your Mac."
    /// a line that waited on the Mac, which moved to another chat before sending it
    static let notSent = "Not sent: your Mac moved to another chat."
    static let tooLong = "Message is too long."
    static let unidentified = "The message could not be identified."

    /// What a phone said of itself in its hello.
    struct Peer: Equatable {
        /// it shows the Mac's chats (`"chats": 1`); a phone that does not gets none of these messages
        var chats = false
        /// "Install apps when ready" on that phone (absent: on)
        var autoApps = true
        /// "Install system changes without asking" on that phone (absent: off)
        var autoSystem = false

        init() {}
        init(hello: [String: Any]) {
            chats = (hello["chats"] as? Int) == version
            autoApps = hello["auto_apps"] as? Bool ?? true
            autoSystem = hello["auto_system"] as? Bool ?? false
        }

        /// `install_prefs`, sent when either switch changes while connected.
        mutating func take(prefs: [String: Any]) {
            if let apps = prefs["apps"] as? Bool { autoApps = apps }
            if let system = prefs["system"] as? Bool { autoSystem = system }
        }

        /// A chat message for this phone, or nothing for a phone that does not show the Mac's chats.
        func outgoing(_ message: @autoclosure () -> [String: Any]) -> [String: Any]? { chats ? message() : nil }
    }

    // MARK: Mac to phone

    /// `chat_list`: newest first, at most 24. `model`: who answers a chat, as its row says ("ChatGPT", "Inkling").
    static func list(_ chats: [ChatFile], current: String?, model: (ChatFile) -> String) -> [String: Any] {
        let shown = chats.filter { !$0.lines.isEmpty || !$0.cards.isEmpty }
            .sorted { a, b in a.updated != b.updated ? a.updated > b.updated : a.id < b.id }
            .prefix(mostChats)
        let rows: [[String: Any]] = shown.map {
            ["id": $0.id, "title": String($0.title.prefix(mostTitle)), "n": $0.lines.count, "c": $0.cardsRev,
             "at": Int($0.updated.timeIntervalSince1970), "model": String(model($0).prefix(mostModel))]
        }
        let now: Any = current.flatMap { id in shown.contains { $0.id == id } ? id : nil } ?? NSNull()
        return ["t": "chat_list", "v": version, "current": now, "chats": rows]
    }

    /// `chat_part`: the lines of a chat from index `from`, as many as fit in 12,000 bytes of JSON (always one, when
    /// there is one), and the chat's newest 8 cards.
    static func part(_ chat: ChatFile, from asked: Int) -> [String: Any] {
        let from = min(max(0, asked), chat.lines.count)
        let cards: [[String: Any]] = chat.cards.sorted { $0.at < $1.at }.suffix(mostCards).map {
            ["id": $0.id, "title": String($0.title.prefix(mostTitle)), "stage": $0.stage, "words": String($0.words.prefix(mostWords))]
        }
        var message: [String: Any] = ["t": "chat_part", "v": version, "id": chat.id, "from": from, "n": chat.lines.count,
                                      "c": chat.cardsRev, "lines": [[String: Any]](), "cards": cards]
        var lines: [[String: Any]] = []
        for line in chat.lines[from...] {
            var limit = mostLine
            var next = wire(line, limit: limit)
            message["lines"] = lines + [next]
            // (a line of quotes or control characters doubles when written as JSON: it is cut until it fits)
            while lines.isEmpty, size(message) > mostPart, limit > 64 {
                limit /= 2
                next = wire(line, limit: limit)
                message["lines"] = [next]
            }
            if !lines.isEmpty, size(message) > mostPart { break }
            lines.append(next)
        }
        message["lines"] = lines
        return message
    }

    private static func wire(_ line: ChatFile.Line, limit: Int) -> [String: Any] {
        var out: [String: Any] = ["u": line.user, "text": cut(line.text, to: limit), "at": Int(line.at.timeIntervalSince1970),
                                  "via": ["mac", "phone", "voice"].contains(line.via) ? line.via : "mac"]
        if line.via == "phone", let mid = line.mid { out["mid"] = mid }
        return out
    }

    /// The bytes a message takes on the link.
    static func size(_ message: [String: Any]) -> Int {
        (try? JSONSerialization.data(withJSONObject: message, options: [.sortedKeys]))?.count ?? .max
    }

    /// `text` in at most `limit` bytes: cut on a character boundary, ending with "…" when it was cut.
    static func cut(_ text: String, to limit: Int) -> String {
        guard text.utf8.count > limit else { return text }
        var out = "", used = 3
        for character in text {
            let bytes = String(character).utf8.count
            if used + bytes > limit { break }
            out.append(character)
            used += bytes
        }
        return out + "…"
    }

    /// The last `limit` bytes of `text`, from a character boundary.
    static func tail(_ text: String, limit: Int = mostLine) -> String {
        guard text.utf8.count > limit else { return text }
        var kept: [Character] = [], used = 0
        for character in text.reversed() {
            let bytes = String(character).utf8.count
            if used + bytes > limit { break }
            kept.append(character)
            used += bytes
        }
        return String(kept.reversed())
    }

    enum Live: Equatable { case thinking, writing(String), idle }

    /// `chat_live`: the reply being written in the current chat. Never stored.
    static func live(_ id: String, _ state: Live) -> [String: Any] {
        switch state {
        case .thinking: return ["t": "chat_live", "id": id, "state": "thinking"]
        case .writing(let text): return ["t": "chat_live", "id": id, "state": "writing", "text": tail(text)]
        case .idle: return ["t": "chat_live", "id": id, "state": "idle"]
        }
    }

    /// `chat_said`: the answer to a `chat_say`.
    static func said(id: String, mid: String, error: String? = nil) -> [String: Any] {
        var out: [String: Any] = ["t": "chat_said", "id": id, "mid": mid, "status": error == nil ? "ok" : "error"]
        if let error { out["error"] = error }
        return out
    }

    // MARK: phone to Mac

    struct Say: Equatable {
        var id: String, mid: String, text: String
        var new = false

        init?(_ message: [String: Any]) {
            guard let id = message["id"] as? String, let mid = message["mid"] as? String, let text = message["text"] as? String else { return nil }
            self.id = id
            self.mid = mid
            self.text = text
            new = message["new"] as? Bool ?? false
        }
    }

    /// 32 lowercase hex characters: a phone's id for a line it typed.
    static func validMid(_ mid: String) -> Bool {
        mid.utf8.count == 32 && mid.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
    }

    /// `chat_need`: which chat, and from which line.
    static func need(_ message: [String: Any]) -> (id: String, from: Int)? {
        guard let id = message["id"] as? String else { return nil }
        return (id, message["from"] as? Int ?? 0)
    }

    enum Verdict: Equatable {
        /// refused, with the sentence the phone shows
        case error(String)
        /// this line is already here: `ok` again, and nothing else
        case again
        /// the chat becomes the current one (made first when `new`) and the line is sent
        case accept(new: Bool)
    }

    /// What the Mac does with a `chat_say`, decided in this order.
    /// - `chat`: the chat it names, when this Mac holds it
    /// - `waiting`: the phone lines that wait in the engine's queue (they are not lines of the chat yet)
    /// - `refusal`: why that chat's model cannot answer now, in the engine's own words (nil: it can)
    /// - `busy`: the engine is in a turn or has messages waiting
    static func check(_ say: Say, chat: ChatFile?, current: String?, waiting: Set<String> = [],
                      refusal: String?, busy: Bool) -> Verdict {
        guard validMid(say.mid), ChatStore.validID(say.id) else { return .error(unidentified) }
        if say.text.isEmpty || say.text.utf8.count > mostSay { return .error(tooLong) }
        if waiting.contains(say.mid) { return .again }
        if let chat, chat.lines.filter(\.user).suffix(64).contains(where: { $0.mid == say.mid }) { return .again }
        if chat == nil, !say.new { return .error(gone) }
        if let refusal { return .error(refusal) }
        if say.id != current, busy { return .error(busyElsewhere) }
        return .accept(new: chat == nil)
    }
}
