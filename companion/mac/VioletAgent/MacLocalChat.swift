// A chat answered by Inkling on this Mac: who answers, what is sent, how the reply streams in, what is said when
// it cannot, and which message asks for an app to be written. It talks to the Inkling server's own loopback endpoint
// (127.0.0.1:<port>/v1/chat/completions), the one a phone's agent and phone apps use. Foundation only, so
// Tests/MacLocalChatHost.swift runs it against a made-up server. MacChat.swift keeps the words; this only answers.
import Foundation

/// Who answers a chat on this Mac.
enum MacLocalChatRule {
    /// The chat's own model decides once the owner has picked one (`picked`: true for Inkling, false for ChatGPT).
    /// Until then it is answered as this Mac was set up.
    static func localAnswers(picked: Bool?, wantsLocal: Bool, wantsChatGPT: Bool, chatGPTConnected: Bool, localInstalled: Bool) -> Bool {
        picked ?? localAnswers(wantsLocal: wantsLocal, wantsChatGPT: wantsChatGPT, chatGPTConnected: chatGPTConnected,
                               localInstalled: localInstalled)
    }

    /// A chat Inkling answers keeps everything on this Mac: a device's voice assistant that runs on ChatGPT is not
    /// given its words (one on this Mac is). A chat on ChatGPT is given to either.
    static func voiceHearsChat(chatLocal: Bool, voiceOnMac: Bool) -> Bool { !chatLocal || voiceOnMac }

    /// Inkling answers when the owner chose Local, or chose Both and ChatGPT is not connected while the local models
    /// are here. Someone who chose ChatGPT alone, or was here before the choice existed, keeps ChatGPT.
    static func localAnswers(wantsLocal: Bool, wantsChatGPT: Bool, chatGPTConnected: Bool, localInstalled: Bool) -> Bool {
        guard wantsLocal else { return false }
        if !wantsChatGPT { return true }
        return !chatGPTConnected && localInstalled
    }
}

/// A build asked for in the Mac's chat: the workspace is made first when it is not here.
enum MacLocalBuildSteps {
    // A directory alone can be left by chat or an interrupted setup.
    static func ready(_ folder: URL) -> Bool {
        let fm = FileManager.default
        return ["build", "pylib/violet.py", "Cargo.toml"].allSatisfy {
            fm.isReadableFile(atPath: folder.appendingPathComponent($0).path)
        }
    }

    // A session without a paired device gets an app-owned workspace. Never
    // create a folder chosen by a model, or redirect an existing device session.
    static func previewFolder(support: URL, active: URL?, phoneKey: String?, macChat: Bool) -> URL? {
        if let active { return active }
        guard macChat, phoneKey == nil else { return nil }
        return support.appendingPathComponent("mac-builds/preview", isDirectory: true)
    }
}

/// What the owner reads. A phone is named nowhere here: none is needed to chat.
enum MacLocalChatCopy {
    static let answersHere = "Inkling answers from this Mac."
    static let chatGPTAnswersHere = "ChatGPT answers from this Mac, on your plan."
    static func under(local: Bool) -> String { local ? answersHere : chatGPTAnswersHere }

    static let notStarted = "Inkling 2 Mini is not running on this Mac."
    static let start = "Start Inkling"
    static let starting = "Inkling 2 Mini is starting on this Mac. You can type now and send when it’s ready."
    static let notRunning = "Inkling 2 Mini is not running on this Mac. Start it in Settings → Models, then send again."
    static let outOfMemory = "Inkling ran out of memory on this Mac. Start it again in Settings → Models, then send again."
    /// on a Mac under the local models' memory floor, starting Inkling again cannot help and is not offered
    static let outOfMemoryTooSmall = "Inkling ran out of memory: this Mac has less than the local models need. Use ChatGPT here."
    static let stopped = "Inkling stopped before it finished. Send again."
    static let busy = "Inkling is busy with something else. Send again in a moment."
    static let noAnswer = "Inkling did not answer. Send again."
    static let tooLong = "That message is too long for Inkling. Send a shorter one."
    static let pictureLeftOut = "Inkling on this Mac reads words, not pictures. The picture was left out."
    static let wordsOnly = "Inkling on this Mac reads words, not pictures. Take the picture out and send again."
    /// a mission's plan is ChatGPT's to make (an app is written by Inkling too)
    static let needsChatGPT = "Missions need ChatGPT. Pick ChatGPT in the model menu to start one."

    static func sentence(_ failure: LocalChatRequest.Failure, macTooSmall: Bool = false) -> String {
        switch failure {
        case .notRunning: return notRunning
        case .outOfMemory: return macTooSmall ? outOfMemoryTooSmall : outOfMemory
        case .stopped: return stopped
        case .busy: return busy
        case .tooLong: return tooLong
        case .other: return noAnswer
        }
    }

    static let instructions = """
    You are Violet, the agent of the Violet phone (VioletOS, an open phone system). You are talking in the Violet \
    app on the user's Mac, and you run on this Mac itself, with no account and no network. Answer in a few plain \
    sentences, as you would say them aloud: no headings, no tables, no markdown. Be warm and direct.

    Building apps: the app shows a card with a Build button only for a line of exactly this form, as the last line \
    of your answer: BUILD: <short app name> | <one sentence: what it does and how it is used>. Without that line \
    there is no button, so never say "tap Build" or offer to build without it. Write it ONLY when you are proposing \
    an app that has not been built yet: when you propose a new app for their phone (one screen, what a tap does), \
    when they change what an app you proposed should be (with the new description), or when they ask you to build \
    one. Do not write it in answers that only discuss, ask or chat, and never explain the line. The app is written \
    on this Mac and opens in Preview, so never say you cannot build.
    """
}

/// The composer of the local chat: whether a message may go, and what stands under it.
enum MacLocalChatGate {
    enum Inkling: Equatable { case ready, starting, off }
    enum Fix: Equatable { case startInkling, openModels(String) }
    struct Answer: Equatable {
        var canCompose: Bool
        var chatReady: Bool
        var hint: String
        var fix: Fix?
    }

    /// Inkling as the chat finds it: the server on this Mac's port, whoever started it (the Mac itself, or a
    /// phone's or the emulator's agent). A start of the Mac's own that failed earlier does not hide a server that
    /// came up since.
    static func inkling(macReady: Bool, macStarting: Bool, serverReady: Bool, serverStarting: Bool) -> Inkling {
        if macReady || serverReady { return .ready }
        if macStarting || serverStarting { return .starting }
        return .off
    }

    /// The chat waits only for Inkling's own download: Speech is Voice's, and Voice may be off.
    static func waitsForInstall(inklingInstalled: Bool) -> Bool { !inklingInstalled }

    /// `install`: what LocalWait says while the models are not all here (nil: they are).
    static func composer(install: (hint: String, label: String)?, inkling: Inkling) -> Answer {
        if let install { return Answer(canCompose: false, chatReady: false, hint: install.hint, fix: .openModels(install.label)) }
        switch inkling {
        case .ready: return Answer(canCompose: true, chatReady: true, hint: "", fix: nil)
        // typing is let in; sending waits
        case .starting: return Answer(canCompose: false, chatReady: false, hint: MacLocalChatCopy.starting, fix: nil)
        case .off: return Answer(canCompose: false, chatReady: false, hint: MacLocalChatCopy.notStarted, fix: .startInkling)
        }
    }
}

/// What goes to Inkling with a message: the instructions, then as much of the chat as fits, newest last.
enum LocalChatHistory {
    struct Turn: Equatable { var user: Bool; var text: String }

    /// Characters of chat sent along. Inkling reads 32,768 tokens and the reply needs its share; a token is
    /// rarely under three characters, so this leaves room. Older turns go first: a long chat never fails for
    /// its length, it only forgets its beginning.
    static let budget = 48_000

    static func messages(system: String, turns: [Turn], budget: Int = LocalChatHistory.budget) -> [[String: String]] {
        // Inkling's chat form takes user and assistant in turn: lines by the same side are joined
        var joined: [Turn] = []
        for turn in turns where !turn.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let last = joined.last, last.user == turn.user {
                joined[joined.count - 1].text += "\n\n" + turn.text
            } else {
                joined.append(turn)
            }
        }
        var kept: [Turn] = []
        var used = 0
        for turn in joined.reversed() {
            if kept.isEmpty {
                // the message being asked always goes; one longer than everything keeps its beginning
                kept.append(Turn(user: turn.user, text: String(turn.text.prefix(max(1, budget)))))
                used = kept[0].text.count
                continue
            }
            guard used + turn.text.count <= budget else { break }
            used += turn.text.count
            kept.append(turn)
        }
        kept.reverse()
        // what is left starts with something the owner said
        while let first = kept.first, !first.user, kept.count > 1 { kept.removeFirst() }
        return [["role": "system", "content": system]]
            + kept.map { ["role": $0.user ? "user" : "assistant", "content": $0.text] }
    }
}

/// Takes Inkling's own marks out of a reply as it streams: its thinking, and its control tokens.
struct InklingStreamCleaner {
    private var buffer = ""
    private var thinking = false
    private var said = false
    private var done = false
    private static let endMessage = "<|end_message|>"

    /// The readable words in this piece (often none).
    mutating func feed(_ piece: String) -> String {
        guard !piece.isEmpty, !done else { return "" }
        var out = ""
        buffer += piece
        while !buffer.isEmpty, !done {
            if thinking {
                if let end = buffer.range(of: Self.endMessage) {
                    buffer = String(buffer[end.upperBound...])
                    thinking = false
                    continue
                }
                let keep = String(buffer.suffix(Self.endMessage.count))
                buffer = keep.contains("<") ? keep : ""
                break
            }
            guard let tag = buffer.range(of: "<|") else {
                if buffer.hasSuffix("<") { out += buffer.dropLast(); buffer = "<" } else { out += buffer; buffer = "" }
                break
            }
            out += buffer[..<tag.lowerBound]
            buffer = String(buffer[tag.lowerBound...])
            guard let close = buffer.range(of: "|>") else { break }
            let mark = String(buffer[..<close.upperBound])
            buffer = String(buffer[close.upperBound...])
            if !out.isEmpty { said = true }
            if mark == "<|content_thinking|>" {
                thinking = true
            } else if mark == Self.endMessage, said {
                // the end of what it says: a repeated block after it is not shown
                done = true
                buffer = ""
            }
        }
        if !out.isEmpty { said = true }
        return out
    }

    /// What was held back in case it began a mark, at the end.
    mutating func finish() -> String {
        defer { buffer = "" }
        return (done || thinking || buffer.hasPrefix("<|")) ? "" : buffer
    }
}

/// One reply from Inkling, streamed. Everything it reports arrives on the main queue.
final class LocalChatRequest: NSObject, URLSessionDataDelegate {
    enum Failure: Error, Equatable {
        /// nothing answers on the port
        case notRunning
        case outOfMemory
        /// the server went away in the middle of the reply
        case stopped
        /// its one slot is taken (a phone's agent, an app build) and stayed taken
        case busy
        /// the message does not fit even alone
        case tooLong
        case other(String)
    }

    let port: Int
    private let model: String
    private let system: String
    private let turns: [LocalChatHistory.Turn]
    private let maxTokens: Int
    private var budget: Int
    private let onDelta: (String) -> Void
    private let onEnd: (Result<String, Failure>) -> Void

    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var status = 0
    private var pending = Data()
    private var errorBody = Data()
    private var cleaner = InklingStreamCleaner()
    private(set) var words = ""
    private var streamError: String?
    private var sawDone = false
    /// the server said the reply was over (its end mark, or a reason for finishing)
    private var sawEnd = false
    private var ended = false
    private var busyTries = 0
    private var warmupTries = 0
    private let warmingVoice: () -> Bool
    private var shrunk = false
    /// how long a busy server is waited for, in all: a few seconds, then the owner is told
    /// Long enough to wait out a server that is still loading its weights (it answers 503 until then), so a
    /// chat sent just after Start recovers by itself instead of saying busy.
    static var busyWaits: [TimeInterval] = [0.4, 0.8, 1.6, 3, 5, 8, 12]
    /// Waits for one status: 503 (still loading its weights) waits it out; 429 (its one slot is taken by another
    /// request, a phone's agent or a build) keeps the short few, so the owner hears it soon.
    static func waits(status: Int) -> [TimeInterval] { status == 503 ? busyWaits : Array(busyWaits.prefix(3)) }

    /// `onDelta` gets the whole reply so far each time more of it arrives; `onEnd` comes once, unless `cancel` was called.
    init(port: Int, model: String = ProcessInfo.processInfo.environment["VIOLET_NANO_MODEL"] ?? "flint",
         system: String = MacLocalChatCopy.instructions, turns: [LocalChatHistory.Turn], maxTokens: Int = 1024,
         budget: Int = LocalChatHistory.budget, warmingVoice: @escaping () -> Bool = { false },
         onDelta: @escaping (String) -> Void, onEnd: @escaping (Result<String, Failure>) -> Void) {
        self.port = port
        self.model = model
        self.system = system
        self.turns = turns
        self.maxTokens = maxTokens
        self.budget = budget
        self.warmingVoice = warmingVoice
        self.onDelta = onDelta
        self.onEnd = onEnd
    }

    func start() {
        guard !ended, let url = URL(string: "http://127.0.0.1:\(port)/v1/chat/completions") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer local", forHTTPHeaderField: "Authorization")
        let body: [String: Any] = [
            "model": model, "stream": true, "temperature": 0.0, "max_tokens": maxTokens,
            "messages": LocalChatHistory.messages(system: system, turns: turns, budget: budget),
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        status = 0
        pending = Data()
        errorBody = Data()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        let queue = OperationQueue()
        queue.underlyingQueue = .main
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
        self.session = session
        let task = session.dataTask(with: request)
        self.task = task
        task.resume()
    }

    /// Stop: the request ends, nothing more is reported, and `words` is what had come.
    func cancel() {
        guard !ended else { return }
        ended = true
        task?.cancel()
        session?.invalidateAndCancel()
        session = nil
        let rest = cleaner.finish()
        words += rest
    }

    private func finish(_ result: Result<String, Failure>) {
        guard !ended else { return }
        ended = true
        session?.finishTasksAndInvalidate()
        session = nil
        onEnd(result)
    }

    // MARK: URLSessionDataDelegate

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        status = (response as? HTTPURLResponse)?.statusCode ?? 0
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !ended, dataTask === task else { return }
        guard status == 200 else {
            if errorBody.count < 65_536 { errorBody.append(data) }
            return
        }
        pending.append(data)
        var grew = false
        while let newline = pending.firstIndex(of: 0x0A) {
            let line = String(decoding: pending[pending.startIndex..<newline], as: UTF8.self).trimmingCharacters(in: .whitespaces.union(.newlines))
            pending.removeSubrange(pending.startIndex...newline)
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { sawDone = true; sawEnd = true; continue }
            guard let chunk = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any] else { continue }
            if let error = chunk["error"] {
                streamError = (error as? [String: Any])?["message"] as? String ?? String(describing: error)
                continue
            }
            let choice = (chunk["choices"] as? [[String: Any]])?.first
            if let reason = choice?["finish_reason"], !(reason is NSNull) { sawEnd = true }
            let delta = (choice?["delta"] as? [String: Any])?["content"] as? String
            if let delta, !sawDone {
                let readable = cleaner.feed(delta)
                if !readable.isEmpty { words += readable; grew = true }
            }
        }
        if grew { onDelta(words) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !ended, task === self.task else { return }
        if let error = error as? URLError, error.code == .cancelled { return }
        if status == 200, error == nil, streamError == nil {
            let rest = cleaner.finish()
            if !rest.isEmpty { words += rest; onDelta(words) }
            let said = words.trimmingCharacters(in: .whitespacesAndNewlines)
            if said.isEmpty { return settle(.other("empty reply")) }
            // A reply that just ends, with no word from the server that it was over, may be a server that went
            // away: it is asked. One that still answers had simply finished.
            return sawEnd ? finish(.success(said)) : settle(.stopped, aliveMeans: said)
        }
        let detail = streamError ?? Self.detail(errorBody) ?? error?.localizedDescription ?? "status \(status)"
        if status == 429 || status == 503 {
            // The speech probe uses Inkling’s only slot for up to 45 seconds.
            // Only retry rejected requests. Stop invalidates the scheduled start.
            if status == 429, words.isEmpty, warmupTries < 90, warmingVoice() {
                warmupTries += 1
                session.finishTasksAndInvalidate()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.start() }
                return
            }
            // Unrelated contention keeps its existing short retry budget.
            let waits = Self.waits(status: status)
            if busyTries < waits.count {
                let wait = waits[busyTries]
                busyTries += 1
                session.finishTasksAndInvalidate()
                DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in self?.start() }
                return
            }
            return settle(.busy)
        }
        if status == 400 || status == 413, Self.saysTooLong(detail) {
            // the count of characters was too kind to this chat: once more with a quarter of it
            if !shrunk {
                shrunk = true
                budget = max(1, budget / 4)
                session.finishTasksAndInvalidate()
                return start()
            }
            return settle(.tooLong)
        }
        if Self.saysOutOfMemory(detail) { return finish(.failure(.outOfMemory)) }
        if status == 0 {
            // no answer at all: nothing listens on the port, unless it only took too long
            return settle((error as? URLError)?.code == .timedOut ? .other(detail) : .notRunning)
        }
        // a reply that had begun and broke off is the server going away; anything else is its own failure
        settle(status == 200 && streamError == nil ? .stopped : .other(detail))
    }

    /// Before a failure is told: the server keeps a confirmed out-of-memory where it can be asked for, and that
    /// is the truer reason whatever the request itself saw. `aliveMeans`: the reply to report instead when the
    /// server answers at all and names no failure.
    private func settle(_ failure: Failure, aliveMeans reply: String? = nil) {
        guard !ended, let url = URL(string: "http://127.0.0.1:\(port)/violet/runtime-error") else { return finish(.failure(failure)) }
        var request = URLRequest(url: url)
        request.timeoutInterval = 2
        request.setValue("Bearer local", forHTTPHeaderField: "Authorization")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        URLSession(configuration: configuration).dataTask(with: request) { [weak self] data, response, _ in
            let payload = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let memory = payload?["code"] as? String == "metal_out_of_memory"
            let alive = response is HTTPURLResponse
            DispatchQueue.main.async {
                if memory { self?.finish(.failure(.outOfMemory)) }
                else if alive, let reply { self?.finish(.success(reply)) }
                else { self?.finish(.failure(failure)) }
            }
        }.resume()
    }

    private static func detail(_ body: Data) -> String? {
        guard !body.isEmpty else { return nil }
        if let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            if let message = (object["error"] as? [String: Any])?["message"] as? String { return message }
            if let message = object["error"] as? String { return message }
        }
        return String(data: body.prefix(400), encoding: .utf8)
    }

    static func saysOutOfMemory(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("insufficient memory") || lower.contains("out of memory")
    }

    static func saysTooLong(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("context") || lower.contains("too long") || lower.contains("too many tokens")
    }
}

/// A message that plainly asks for an app to be written: its card stands under it whatever Inkling answers.
enum LocalBuildAsk {
    /// "make me a tip calculator app" gives ("Tip Calculator", the whole message). The message begins (after
    /// "please" or "can you") with build, make, create or write, then "me" if it likes, then "a" or "an", and
    /// names an "app"; the title is the words before "app", four at most.
    static func proposal(in message: String) -> (title: String, brief: String)? {
        let brief = message.trimmingCharacters(in: .whitespacesAndNewlines)
        var words = brief.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" && $0 != "-" }).map(String.init)
        if words.first == "please" { words.removeFirst() }
        if words.count >= 2, words[0] == "can", words[1] == "you" { words.removeFirst(2) }
        if words.first == "please" { words.removeFirst() }
        guard let verb = words.first, ["build", "make", "create", "write"].contains(verb) else { return nil }
        words.removeFirst()
        if words.first == "me" { words.removeFirst() }
        guard let article = words.first, article == "a" || article == "an" else { return nil }
        words.removeFirst()
        guard let app = words.firstIndex(of: "app"), app > 0 else { return nil }
        let title = words[..<app].suffix(4).map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
        return title.isEmpty ? nil : (title, brief)
    }
}
