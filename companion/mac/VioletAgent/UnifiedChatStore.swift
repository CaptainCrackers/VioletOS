// The Mac's chats. A chat is words between the owner and one model, plus the build cards it started. It lives on
// this Mac and belongs to no device: Preview and a paired phone are places an app installs, and a phone's Agent
// app is a window onto these same chats (PhoneChats.swift).
//
// On disk, under the app's support folder:
//   chats/<id>.json    one chat (ChatFile), written whole on each change
//   chats/<id>/        that chat's own files (ChatFolders: what was added to its messages, its screenshots, its
//                      temporary files), kept as long as the chat is; its ChatGPT reads this folder and no other's
//   chats/state.json   which chat is the current one, and the model the last new chat was started on (written
//                      with the first change, never by reading: a Mac where nothing was said has none)
// The list is made at launch by reading chats/*.json. A file that does not decode is skipped and left alone.
//
// One owner per state: this store owns the records; MacChat.shared (the one engine) tells it each change of the
// current chat's lines and of any chat's cards, and `onChanged` tells whoever shows the chats elsewhere (a phone).
// Files of earlier versions (chats.json, mac-chat/current-chat.json, phones/*/typed-chat, phones/*/chats.json) are
// neither read nor deleted.
// Foundation + Combine only so standalone host tests can compile it directly.
import Combine
import Foundation

struct SavedLine: Codable, Equatable {
    let user: Bool
    let text: String
    var at: Date? = nil
    var sourceKey: String? = nil
    var lineID: String? = nil
    /// When it was first said, kept when a chat taken up again is dated anew: whose ChatGPT account it belongs to.
    var saidAt: Date? = nil
    /// Nil when nobody knows: such a line is never taken for this account's once the account has changed.
    var said: Date? { saidAt ?? at }

    init(user: Bool, text: String, at: Date? = nil, sourceKey: String? = nil, lineID: String? = nil, saidAt: Date? = nil) {
        self.user = user
        self.text = text
        self.at = at
        self.sourceKey = sourceKey
        self.lineID = lineID
        self.saidAt = saidAt
    }
}

/// Which model answers a chat.
struct ChatModelPick: Codable, Equatable {
    /// "chatgpt", or "local" (Inkling on this Mac)
    var kind: String
    var model: String? = nil
    var effort: String? = nil

    static let local = ChatModelPick(kind: "local")
    var isLocal: Bool { kind == "local" }
    /// as a phone's list names it
    var label: String { isLocal ? "Inkling" : "ChatGPT" }
}

/// One chat as it is kept in `chats/<id>.json`.
struct ChatFile: Codable, Equatable {
    struct Line: Codable, Equatable {
        var id: String
        var user: Bool
        var text: String
        var at: Date
        /// "mac", "phone" (typed in a phone's Agent app) or "voice" (spoken on a device)
        var via: String = "mac"
        /// the device's key, for a line that came from one
        var from: String? = nil
        /// the phone's own id for a line it typed
        var mid: String? = nil
        var proposal: String? = nil, brief: String? = nil
        var plan: [String]? = nil
        var saidAt: Date? = nil
    }

    struct Card: Codable, Equatable {
        var id: String
        var title: String
        var name: String = ""
        /// queued, building, checking, waiting, installing, installed, failed, stopped
        var stage: String
        /// "mac", or the key of the phone that asked
        var asked: String = "mac"
        var mission = false, system = false
        var preview: BuildPlace.State = .none
        var handset: BuildPlace.State = .none
        /// the one sentence the card shows (BuildPlace.words)
        var words = ""
        var at: Date
        var folder: String? = nil
        var built: String? = nil
        var brief: String? = nil
        /// the card of the try that Try again put this one in the place of (it no longer stands on its own)
        var replaces: String? = nil
    }

    var version = 1
    var id: String
    var title = "New chat"
    /// the owner named it (or a mission did): the title no longer follows its first words
    var titled = false
    var started: Date
    var updated: Date
    /// nil: answered as this Mac was set up, until the owner picks
    var model: ChatModelPick? = nil
    var mission: String? = nil
    var lines: [Line] = []
    var cards: [Card] = []
    /// one more for every change to `cards`
    var cardsRev = 0

    var uuid: UUID { UUID(uuidString: id) ?? UUID() }
    var empty: Bool { lines.isEmpty && cards.isEmpty && mission == nil && !titled }
}

/// A chat as the sidebar lists it and an earlier chat's page draws it.
struct ChatRecord: Codable, Identifiable, Equatable {
    let id: UUID
    var title: String
    let started: Date
    let ended: Date
    let lines: [SavedLine]
    /// The mission this chat took on, if any.
    var mission: String? = nil
}

final class ChatStore: ObservableObject {
    /// the chats that are not the current one, newest first
    @Published private(set) var chats: [ChatRecord] = []
    /// the current chat, once something was said in it
    @Published private(set) var live: ChatRecord? = nil
    /// when the current chat became the current one: the page's identity
    @Published private(set) var since: Date = .distantPast
    /// The mission the current chat has taken on.
    @Published private(set) var mission: String?
    /// the title the current chat was given by hand
    @Published private(set) var currentTitleOverride: String? = nil
    /// the current chat's id (nil: none yet; the first words make one)
    @Published private(set) var currentID: String?

    /// every chat this Mac holds, by id
    private(set) var files: [String: ChatFile] = [:]
    private var lastModel: ChatModelPick?
    private let folder: URL?
    /// something a phone shows changed: a chat was made, renamed, deleted or made current, a line or a card changed
    var onChanged: (() -> Void)?

    private struct State: Codable {
        var version = 1
        var current: String?
        var lastModel: ChatModelPick?
        /// the apps that waited in the version before this one were looked for (once)
        var earlier: Bool?
    }
    private var earlierTaken = false

    private static var supportStores: [String: ChatStore] = [:]

    /// One store per Application Support directory.
    static func forSupport(_ support: URL) -> ChatStore {
        let key = support.standardizedFileURL.path
        if let existing = supportStores[key] { return existing }
        let store = ChatStore(folder: support)
        supportStores[key] = store
        return store
    }

    static var shared: ChatStore { forSupport(AgentIsolation.effectiveSupportDirectory()) }

    private static func coder() -> (JSONEncoder, JSONDecoder) {
        let e = JSONEncoder(), d = JSONDecoder()
        e.dateEncodingStrategy = .secondsSince1970
        d.dateDecodingStrategy = .secondsSince1970
        e.outputFormatting = [.sortedKeys]
        return (e, d)
    }

    /// `folder`: the app's support folder (nil: kept in memory).
    init(folder support: URL?) {
        folder = support?.appendingPathComponent("chats", isDirectory: true)
        guard support != nil, let folder else { return }
        let fm = FileManager.default
        let (_, decoder) = Self.coder()
        for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasSuffix(".json") && name != "state.json" {
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)),
                  let file = try? decoder.decode(ChatFile.self, from: data),
                  file.id + ".json" == name, Self.validID(file.id) else { continue }
            files[file.id] = file
        }
        let stateFile = folder.appendingPathComponent("state.json")
        if let data = try? Data(contentsOf: stateFile), let state = try? decoder.decode(State.self, from: data) {
            lastModel = state.lastModel
            earlierTaken = state.earlier == true
            if let id = state.current, Self.validID(id) {
                // (a chat in which nothing was said yet has no file, but may have a folder: it is the same chat)
                if files[id] == nil { files[id] = ChatFile(id: id, started: Date(), updated: Date(), model: lastModel) }
                currentID = id
            }
        }
        // (nothing is written here: reading the chats leaves a Mac where nothing was said as it was, which is how
        // setup knows a first launch)
        since = Date()
        publish()
    }

    /// For the preview: made-up chats, kept in memory.
    init(preview chats: [ChatRecord], since: Date = .distantPast) {
        folder = nil
        for record in chats {
            let id = record.id.uuidString.lowercased()
            files[id] = ChatFile(id: id, title: record.title, titled: true, started: record.started, updated: record.ended,
                                 mission: record.mission,
                                 lines: record.lines.enumerated().map { i, l in
                                     ChatFile.Line(id: l.lineID ?? "\(id)-\(i)", user: l.user, text: l.text,
                                                   at: l.at ?? record.started.addingTimeInterval(Double(i)), saidAt: l.saidAt)
                                 })
        }
        self.since = since
        publish()
    }

    /// 36 characters, lowercase: a UUID as this store and a phone write it.
    static func validID(_ id: String) -> Bool {
        id.count == 36 && id == id.lowercased() && UUID(uuidString: id) != nil
    }

    static func newID() -> String { UUID().uuidString.lowercased() }

    /// The folder that holds this chat's own files (nil: kept in memory, or not a chat's id). It is the chat's for
    /// as long as the chat is, and goes when the chat is deleted.
    func folder(of id: String) -> URL? {
        guard let folder, Self.validID(id) else { return nil }
        return folder.appendingPathComponent(id, isDirectory: true)
    }

    /// Where every chat keeps its records and its files (nil: kept in memory).
    var chatsFolder: URL? { folder }

    // MARK: reading

    var current: ChatFile? { currentID.flatMap { files[$0] } }

    func file(_ id: String) -> ChatFile? { files[id] }

    /// Every chat, newest first: what a phone's list shows.
    var newestFirst: [ChatFile] {
        files.values.sorted { a, b in a.updated != b.updated ? a.updated > b.updated : a.id < b.id }
    }

    /// The model that answers the current chat (nil: as this Mac was set up, nothing picked yet).
    var currentModel: ChatModelPick? { current?.model ?? (currentID == nil ? lastModel : nil) }

    /// the model a new chat starts on
    var modelForNewChat: ChatModelPick? { lastModel }

    // MARK: the current chat's words and every chat's cards

    /// The engine's lines of the chat it holds. Lines only grow, and one that was written keeps its words; the one
    /// exception is a message the model never got, which the engine takes back from the end.
    func setLines(_ lines: [ChatFile.Line], chat id: String) {
        guard var file = files[id] else { return }
        var kept = lines
        // what was written stays as written (a card under a line may still come and go)
        for i in kept.indices where i < file.lines.count && file.lines[i].id == kept[i].id {
            kept[i].text = file.lines[i].text
            kept[i].at = file.lines[i].at
        }
        guard kept != file.lines else { return }
        let grew = kept.count != file.lines.count || zip(kept, file.lines).contains { $0.id != $1.id }
        file.lines = kept
        if grew { file.updated = max(Date(), file.updated) }
        if !file.titled { file.title = Self.title(for: file) }
        files[id] = file
        write(file)
        publish()
        onChanged?()
    }

    func setCards(_ cards: [ChatFile.Card], chat id: String) {
        guard var file = files[id], file.cards != cards else { return }
        file.cards = cards
        file.cardsRev += 1
        file.updated = max(Date(), file.updated)
        files[id] = file
        write(file)
        publish()
        onChanged?()
    }

    // MARK: new, reopen, rename, delete

    /// A new chat becomes the current one, on the model last picked. The one that was current is kept (one in
    /// which nothing was said is not).
    @discardableResult
    func newChat(id: String? = nil) -> String {
        leaveCurrent()
        let now = Date()
        let made = ChatFile(id: id.flatMap { Self.validID($0) && files[$0] == nil ? $0 : nil } ?? Self.newID(),
                            started: now, updated: now, model: lastModel)
        files[made.id] = made
        currentID = made.id
        since = now
        // (written with its first words, a card or a mission: an empty chat leaves no file)
        saveState()
        publish()
        // a phone that follows the current chat shows the new one
        onChanged?()
        return made.id
    }

    @discardableResult
    func makeCurrent(_ id: String) -> ChatFile? {
        guard let file = files[id] else { return nil }
        guard id != currentID else { return file }
        leaveCurrent()
        currentID = id
        since = Date()
        saveState()
        publish()
        onChanged?()
        return file
    }

    private func leaveCurrent() {
        guard let id = currentID, let file = files[id], file.empty else { return }
        files[id] = nil
        remove(id)
    }

    /// The current chat takes on a mission.
    func takeOn(_ missionID: String, missionTitle: String? = nil) {
        let id = currentID ?? newChat()
        guard var file = files[id] else { return }
        file.mission = missionID
        if !file.titled, let missionTitle, !missionTitle.isEmpty { file.title = missionTitle }
        files[id] = file
        write(file)
        publish()
        onChanged?()
    }

    func rename(_ id: UUID, to title: String) { rename(id.uuidString.lowercased(), to: title) }

    /// Renames the current chat.
    func renameCurrent(to title: String) {
        let id = currentID ?? newChat()
        rename(id, to: title)
    }

    private func rename(_ id: String, to title: String) {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, var file = files[id] else { return }
        file.title = t
        file.titled = true
        files[id] = file
        write(file)
        publish()
        onChanged?()
    }

    func delete(_ id: UUID) { delete(id.uuidString.lowercased()) }

    /// Deletes the current chat. The next words start a new one.
    func deleteCurrent() {
        guard let id = currentID else { return }
        delete(id)
    }

    private func delete(_ id: String) {
        guard files[id] != nil else { return }
        files[id] = nil
        remove(id)
        if currentID == id {
            currentID = nil
            since = Date()
            saveState()
        }
        publish()
        onChanged?()
    }

    /// A chat nobody picked a model for keeps the one that answers its first line: a later sign-in or sign-out never
    /// moves its words to the other model; only the owner's pick changes it. The first such model is also the one a
    /// new chat starts on, until the owner picks.
    func fix(_ model: ChatModelPick, chat id: String) {
        guard var file = files[id], file.model == nil else { return }
        file.model = model
        files[id] = file
        // (an empty chat is written with its first line)
        if !file.empty { write(file) }
        if lastModel == nil { lastModel = model; saveState() }
    }

    /// The owner picked who answers the current chat: it is this chat's from now on, and a new chat starts on it.
    func setModel(_ pick: ChatModelPick) {
        lastModel = pick
        if let id = currentID, var file = files[id], file.model != pick {
            file.model = pick
            files[id] = file
            if !file.empty { write(file) }
        }
        saveState()
        publish()
        onChanged?()
    }

    // MARK: helpers

    static func title(_ text: String) -> String {
        let words = text.split(separator: " ").prefix(7).joined(separator: " ")
        let trimmed = words.trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
        return trimmed.prefix(1).uppercased() + trimmed.dropFirst()
    }

    private static func title(for file: ChatFile) -> String {
        if file.mission != nil, file.title != "New chat" { return file.title }
        guard let first = file.lines.first(where: \.user) ?? file.lines.first else { return file.title }
        let made = title(first.text)
        return made.isEmpty ? "New chat" : made
    }

    static func record(_ file: ChatFile) -> ChatRecord {
        ChatRecord(id: file.uuid, title: file.title, started: file.started, ended: file.updated,
                   lines: file.lines.map { SavedLine(user: $0.user, text: $0.text, at: $0.at, lineID: $0.id, saidAt: $0.saidAt) },
                   mission: file.mission)
    }

    private func publish() {
        let now = current
        let others = newestFirst.filter { $0.id != currentID && !$0.empty }.map(Self.record)
        if others != chats { chats = others }
        let shown = now.flatMap { $0.lines.isEmpty ? nil : Self.record($0) }
        if shown != live { live = shown }
        if mission != now?.mission { mission = now?.mission }
        let override = now.flatMap { $0.titled ? $0.title : nil }
        if override != currentTitleOverride { currentTitleOverride = override }
    }

    private func write(_ file: ChatFile) {
        guard let folder else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? Self.coder().0.encode(file).write(to: folder.appendingPathComponent(file.id + ".json"), options: .atomic)
    }

    /// The chat's record and its own files go.
    private func remove(_ id: String) {
        guard let folder, Self.validID(id) else { return }
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(id + ".json"))
        if let files = self.folder(of: id) { try? FileManager.default.removeItem(at: files) }
    }

    private func saveState() {
        guard let folder else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? Self.coder().0.encode(State(current: currentID, lastModel: lastModel, earlier: earlierTaken ? true : nil))
            .write(to: folder.appendingPathComponent("state.json"), options: .atomic)
    }

    /// A checked app that waited to be installed, as the version before this one kept it.
    private struct EarlierWaiting: Decodable {
        var id: String, title: String, brief: String, name: String
        var started: Date
        var folder: String, built: String
        var previewOnly: Bool?
        /// the device it was for (nil: none was paired)
        var phoneKey: String?
    }

    /// Looked for once, when this build first runs with Preview's key known: each app that waited for Preview in
    /// the version before this one (in the Mac's own chat, or in Preview's, which the window showed whenever
    /// Preview was paired) and whose checked file is still there waits again, as a card in a chat of its own. One
    /// that was for a handset is not put into Preview. The old files are left where they are. True when such a
    /// chat was made.
    /// `previewKey`: Preview's key (nil: not known now; then only the Mac's own chat is read, and it is looked for
    /// again at the next launch if Preview's chat may hold some).
    @discardableResult
    func takeEarlierBuilds(previewKey: String?) -> Bool {
        guard let folder, !earlierTaken else { return false }
        let support = folder.deletingLastPathComponent()
        let fm = FileManager.default
        var sources = [support.appendingPathComponent("mac-chat/waiting-builds.json")]
        let previewFile = previewKey.flatMap { key -> URL? in
            guard !key.isEmpty, !key.contains("/"), !key.hasPrefix(".") else { return nil }
            return support.appendingPathComponent("phones/\(key)/typed-chat/waiting-builds.json")
        }
        if let previewFile { sources.append(previewFile) }
        let phones = (try? fm.contentsOfDirectory(atPath: support.appendingPathComponent("phones").path)) ?? []
        let unread = previewKey == nil && phones.contains {
            fm.fileExists(atPath: support.appendingPathComponent("phones/\($0)/typed-chat/waiting-builds.json").path)
        }
        let known = Set(files.values.flatMap { $0.cards.map(\.id) })
        var seen = Set<String>()
        var cards: [ChatFile.Card] = []
        for source in sources {
            guard let data = try? Data(contentsOf: source),
                  let waiting = try? JSONDecoder().decode([EarlierWaiting].self, from: data) else { continue }
            for w in waiting where (w.phoneKey == nil || w.phoneKey == previewKey) && fm.fileExists(atPath: w.built)
                && !known.contains(w.id) && seen.insert(w.id).inserted {
                cards.append(ChatFile.Card(id: w.id, title: w.title, name: w.name, stage: "waiting", mission: w.previewOnly == true,
                                           preview: .waiting, at: w.started, folder: w.folder, built: w.built, brief: w.brief))
            }
        }
        if !unread { earlierTaken = true }
        guard !cards.isEmpty else {
            // (a Mac with no such file has nothing to remember: it is looked for again, and nothing is written)
            if earlierTaken, sources.contains(where: { fm.fileExists(atPath: $0.path) }) { saveState() }
            return false
        }
        let now = Date()
        var file = ChatFile(id: Self.newID(), title: "Earlier builds", titled: true, started: now, updated: now)
        file.cards = cards
        file.cardsRev = 1
        files[file.id] = file
        write(file)
        saveState()
        publish()
        onChanged?()
        return true
    }
}
