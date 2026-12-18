// Pure Send readiness, draft-preservation, and New Chat mission-starter rules.
// Foundation only so Tests/ChatSendRouterHost.swift checks all of it directly.
import Foundation

enum ChatSendDecision: Equatable {
    case ignoreEmpty
    case send(text: String)
    case blocked(reason: String, preservedDraft: String)
}

enum ChatSendRouter {
    static let defaultBlockedReason = "No chat provider is ready yet. Sign in to ChatGPT or finish setting up local models in Settings → Models."

    /// Decide what pressing Send or Return should do.
    /// Never silently drops a non-empty draft: either routes it for sending or returns `.blocked`
    /// with a visible explanation while preserving the user's exact draft.
    static func decide(
        draft: String,
        filePaths: [String] = [],
        /// the paths are copies in the chat's own folder (ChatLock.swift), not the files where they lie
        added: Bool = false,
        canCompose: Bool,
        composeHint: String
    ) -> ChatSendDecision {
        var text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !filePaths.isEmpty {
            let listing = filePaths.map { "- " + $0 }.joined(separator: "\n")
            text += (text.isEmpty ? "" : "\n\n") + (added ? "Files added to this chat:\n" : "Files on this Mac:\n") + listing
        }
        guard !text.isEmpty else { return .ignoreEmpty }
        guard canCompose else {
            let trimmedHint = composeHint.trimmingCharacters(in: .whitespacesAndNewlines)
            return .blocked(
                reason: trimmedHint.isEmpty ? defaultBlockedReason : trimmedHint,
                preservedDraft: draft
            )
        }
        return .send(text: text)
    }

    /// ChatGPT answers in the private typed chat only while the phone's voice worker cannot: speech is off or its
    /// models are not here, or a reply typed there is still being written.
    static func usesTypedChat(chatGPT: Bool, speech: Bool, voiceModels: Bool, typedTurn: Bool) -> Bool {
        chatGPT && (!speech || !voiceModels || typedTurn)
    }

    /// New chat on the Mac begins the phones' conversations anew. After a change of ChatGPT account it is asked for
    /// to continue with ChatGPT: another phone, which Violet or Bro answers, then keeps its own.
    static func newChatEnds(shown: Bool, chatGPT: Bool, accountChanged: Bool) -> Bool {
        shown || chatGPT || !accountChanged
    }

    enum MacProviderStatus: Equatable {
        case off, starting, signIn, ready, failed(String), unavailable
        /// it ended by itself after it had worked: the next message starts it again
        case stopped
    }

    /// Pure readiness rule for ChatGPT-on-Mac (`MacConversation` and `LiveConversation` fallback):
    /// only `.ready` and `.stopped` (sending restarts it) allow sending; `.signIn`, `.off`, `.starting`, `.failed`, and `.unavailable`
    /// block sending with an actionable hint so the composer preserves the user's draft and never
    /// appends an orphaned user bubble.
    static func macReadiness(for status: MacProviderStatus) -> (canCompose: Bool, hint: String) {
        switch status {
        case .ready, .stopped:
            return (true, "")
        case .signIn:
            return (false, "Sign in to ChatGPT to send messages here.")
        case .failed(let why):
            return (false, why)
        case .unavailable:
            return (false, "ChatGPT is unavailable on this Mac. Set up local models in Settings → Models.")
        case .off, .starting:
            return (false, "Connecting to ChatGPT…")
        }
    }
}

/// A message that waits until the agent is done.
struct QueuedMessage: Identifiable, Equatable {
    let id = UUID()
    let text: String
    /// it was sent, and the agent never got it
    var takenBack = false
    var images: [String] = []
    /// Reference material for this turn only. Keep the visible request short.
    var missionContext: String? = nil
}

extension Array where Element == QueuedMessage {
    /// Words the agent never got wait at the front, after those taken back before them.
    mutating func takeBack(_ texts: [String]) {
        insert(contentsOf: texts.map { QueuedMessage(text: $0, takenBack: true) }, at: prefix(while: \.takenBack).count)
    }
}

/// The messages waiting for a phone's agent, and whether they may go by themselves.
struct FollowUps: Equatable {
    var messages: [QueuedMessage] = []
    /// they wait for a new choice of model, or an explicit send
    private(set) var held = false

    /// The last message failed in a way the next one would too. Nothing in line: nothing to hold.
    mutating func hold() { if !messages.isEmpty { held = true } }
    mutating func release() { held = false }
    /// The one that goes now by itself.
    func next(busy: Bool) -> QueuedMessage? { held || busy ? nil : messages.first }
    /// Words the agent never got wait at the front, for a choice that can take them.
    mutating func putBack(_ texts: [String]) {
        messages.takeBack(texts)
        hold()
    }
    /// From the chat that answered until now; `held`: they waited there for a choice, and still do.
    mutating func take(_ more: [QueuedMessage], held: Bool) {
        messages += more
        if held { hold() }
    }
    mutating func takeAll() -> [QueuedMessage] {
        defer { self = FollowUps() }
        return messages
    }
}

extension RangeReplaceableCollection where Self: BidirectionalCollection {
    mutating func removeLast(where match: (Element) -> Bool) {
        if let i = lastIndex(where: match) { remove(at: i) }
    }
}

/// Real Missions choices for the 3 New Chat starters ("Build an app", "Improve the OS",
/// "Strengthen the security"), with pagination ("More choices") and custom-idea entry.
enum MissionStarterKind: String, CaseIterable, Equatable, Identifiable {
    case apps
    case os
    case security

    var id: String { rawValue }

    var title: String {
        switch self {
        case .apps: return "Build an app"
        case .os: return "Improve the OS"
        case .security: return "Strengthen the security"
        }
    }

    var icon: String {
        switch self {
        case .apps: return "hammer"
        case .os: return "cpu"
        case .security: return "shield"
        }
    }
}

struct MissionStarterItem: Equatable, Identifiable {
    let id: String
    let name: String
    let text: String
    let brief: String
    let points: Int
    let kind: MissionStarterKind
}

struct MissionStarterPage: Equatable {
    let kind: MissionStarterKind
    let choices: [MissionStarterItem]
    let totalMatching: Int
    let offset: Int
    let nextOffset: Int
    let hasMore: Bool
}

enum MissionStarterCatalog {
    /// Return a page of real matching missions for `kind`, ensuring all 3 starters provide
    /// matching choices plus a working "More choices" rotation when > 2 missions exist.
    static func page(for kind: MissionStarterKind, offset: Int, from items: [MissionStarterItem]) -> MissionStarterPage {
        let matching = items
            .filter { $0.kind == kind }
            .sorted { a, b in a.points == b.points ? a.name < b.name : a.points > b.points }
        guard !matching.isEmpty else {
            return MissionStarterPage(kind: kind, choices: [], totalMatching: 0, offset: 0, nextOffset: 0, hasMore: false)
        }
        let pageSize = matching.count <= 3 ? 2 : 3
        let safeOffset = ((offset % matching.count) + matching.count) % matching.count
        var choices: [MissionStarterItem] = []
        let count = min(pageSize, matching.count)
        for i in 0..<count {
            choices.append(matching[(safeOffset + i) % matching.count])
        }
        let hasMore = matching.count > pageSize
        let nextOffset = hasMore ? (safeOffset + pageSize) % matching.count : 0
        return MissionStarterPage(
            kind: kind,
            choices: choices,
            totalMatching: matching.count,
            offset: safeOffset,
            nextOffset: nextOffset,
            hasMore: hasMore
        )
    }

    /// Selecting a mission choice populates the draft unless the user has already typed custom text
    /// (different from the previous auto-filled suggestion), or when `forceReplace` is true.
    static func applySelection(_ item: MissionStarterItem, currentDraft: String, lastSuggestedDraft: String?) -> (draft: String, lastSuggested: String) {
        let trimmed = currentDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || currentDraft == lastSuggestedDraft {
            return (item.brief, item.brief)
        }
        // User clicked another starter explicitly: replace only if they haven't edited away from a suggestion,
        // otherwise keep their custom text intact? Wait: explicitly clicking a mission card should load that mission's brief!
        return (item.brief, item.brief)
    }

    /// "My own idea" clears an auto-filled suggestion (preserving custom user text).
    static func applyCustomIdea(currentDraft: String, lastSuggestedDraft: String?) -> String {
        currentDraft == lastSuggestedDraft ? "" : currentDraft
    }
}

/// Shared NanoServer HTTP probe classification & transient 429 busy policy.
/// A shared single-slot Inkling server on loopback port 8080 returns HTTP 429 while serving
/// another tenant or probe; 429 proves the server is alive and MUST NEVER tear down the server
/// or mark it unavailable.
enum NanoProbePolicy {
    enum Outcome: Equatable {
        case ready
        case retryBusy(delaySeconds: TimeInterval)
        case busyButHealthy
        case failed(String)
    }

    static let maxBusyRetries = 6

    static func classify(
        statusCode: Int?,
        validPayload: Bool,
        errorDetail: String?,
        attempt: Int,
        maxRetries: Int = maxBusyRetries
    ) -> Outcome {
        if let code = statusCode {
            if code == 200 {
                return validPayload ? .ready : .failed("invalid completion response")
            }
            if code == 429 || code == 503 {
                if attempt < maxRetries {
                    let delay = min(0.4 * pow(1.6, Double(attempt)), 3.0)
                    return .retryBusy(delaySeconds: delay)
                }
                // Server is alive and actively serving another tenant's request.
                return .busyButHealthy
            }
            let msg = errorDetail.map { "HTTP \(code): \($0)" } ?? "HTTP \(code)"
            return .failed(msg)
        }
        return .failed(errorDetail ?? "connection failed")
    }
}

/// Pure `MacChat` proposal parsing and build/install-turn suppression policy.
/// When a turn already built, installed, hot-swapped, or patched an app via Codex tools,
/// any trailing `BUILD:` markup is still stripped from the message text, and `proposal`
/// is suppressed so the UI never renders a redundant `"Build it"` `ProposalCard`.
enum MacChatProposalPolicy {
    static let buildInstallTools: Set<String> = [
        "emulator_apps_build",
        "emulator_apps_install",
        "emulator_os_build_app",
        "emulator_apps_hotswap",
        "emulator_hotswap",
        "emulator_os_initfs_patch",
        "emulator_os_patch_initfs",
        "emulator_os_apply",
    ]

    static func shouldSuppressProposal(forInvokedTools invokedTools: Set<String>) -> Bool {
        invokedTools.contains { tool in
            buildInstallTools.contains(tool.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        }
    }

    /// Hold incomplete control-line prefixes until they are ordinary prose or a card.
    static func streamingText(_ text: String) -> String {
        let last = text.lastIndex(of: "\n").map { text.index(after: $0) } ?? text.startIndex
        let tail = text[last...].trimmingCharacters(in: .whitespaces).uppercased()
        if !tail.isEmpty, "PLAN:".hasPrefix(tail) || "BUILD:".hasPrefix(tail) {
            return split(String(text[..<last])).text
        }
        return split(text).text
    }

    static func split(
        _ text: String,
        suppressProposal: Bool = false
    ) -> (text: String, proposal: (title: String, brief: String)?) {
        var kept: [Substring] = []
        var proposal: (String, String)?
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let l = line.trimmingCharacters(in: .whitespaces)
            if l.uppercased().hasPrefix("PLAN:") { continue }
            if l.uppercased().hasPrefix("BUILD:") {
                if !suppressProposal {
                    let parts = l.dropFirst(6).split(separator: "|", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                    if let title = parts.first, !title.isEmpty {
                        proposal = (title, parts.count > 1 ? parts[1] : title)
                    }
                }
            } else {
                kept.append(line)
            }
        }
        return (kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines), proposal)
    }

    static func split(
        _ text: String,
        invokedTools: Set<String>
    ) -> (text: String, proposal: (title: String, brief: String)?) {
        split(text, suppressProposal: shouldSuppressProposal(forInvokedTools: invokedTools))
    }
}

/// A durable, per-phone queue. A receipt means the request is on disk. Work
/// interrupted after dispatch becomes an explicit error when the Mac restarts.
final class HandsetTextQueue {
    struct Turn: Codable, Equatable {
        var id: String
        var text: String
        var state: String = "queued"
        var reply: String? = nil
        var error: String? = nil
        /// When it was sent: whose ChatGPT account it belongs to. Nil in queues saved before this was kept.
        var at: Date? = nil
    }
    private struct Snapshot: Codable {
        var conversation: String?
        var retired: [String]
        var turns: [Turn]
    }
    enum Submission: Equatable { case queued, replay(Turn), rejected(String) }
    private(set) var conversation: String?
    private(set) var turns: [Turn] = []
    private var retired: [String] = []
    private let file: URL
    private(set) var storageError: String?
    static let limit = 128

    init(file: URL) {
        self.file = file
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            let s = try JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: file))
            guard s.conversation.map(Self.validID) ?? true,
                  Set(s.turns.map(\.id)).count == s.turns.count,
                  s.turns.allSatisfy({ Self.validID($0.id) && !$0.text.isEmpty && $0.text.utf8.count <= 4096 && ["queued", "working", "complete", "error"].contains($0.state) }) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            conversation = s.conversation
            retired = s.retired
            turns = s.turns
            for i in turns.indices where turns[i].state == "working" {
                turns[i].state = "error"
                turns[i].error = "Mac restarted. Please send again."
            }
            try save()
        } catch { storageError = "The saved chat queue could not be opened. Start a new conversation to try again." }
    }

    static func replyError(text: String, interrupted: Bool) -> String? {
        if interrupted { return "Reply interrupted. Please send again." }
        if text.isEmpty { return "No reply. Please send again." }
        return nil
    }

    static func validID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 128 && id.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }
    @discardableResult
    func establish(_ scope: String) throws -> Bool {
        guard Self.validID(scope) else { throw CocoaError(.fileReadCorruptFile) }
        guard conversation == nil else { return conversation == scope }
        conversation = scope
        do { try save() } catch { conversation = nil; throw error }
        return true
    }
    @discardableResult
    func reset(_ scope: String) throws -> Bool {
        guard Self.validID(scope), !retired.contains(scope) else { return false }
        if scope == conversation && storageError == nil { return true }
        let previous = (conversation, retired, turns, storageError)
        if let old = conversation { retired.append(old) }
        // Retired IDs remain tombstones, so delayed reset packets cannot reopen a chat.
        conversation = scope
        turns = []
        storageError = nil
        do { try save() } catch {
            (conversation, retired, turns, storageError) = previous
            throw error
        }
        return true
    }
    func submit(id: String, scope: String, text: String, at: Date = Date()) -> Submission {
        guard storageError == nil else { return .rejected(storageError!) }
        guard Self.validID(id), Self.validID(scope), scope == conversation else { return .rejected("This message belongs to another conversation. Start a new conversation to send it.") }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf8.count <= 4096 else { return .rejected("The message is empty or too long.") }
        if let old = turns.first(where: { $0.id == id }) {
            return old.text == text ? .replay(old) : .rejected("This message ID was already used for different text.")
        }
        guard turns.filter({ $0.state == "queued" || $0.state == "working" }).count < Self.limit else { return .rejected("Too many messages are waiting. Wait for a reply before sending more.") }
        turns.append(Turn(id: id, text: text, at: at))
        do { try save(); return .queued }
        catch { turns.removeLast(); return .rejected("The Mac could not save this message. Check its available storage and try again.") }
    }
    var next: Turn? { turns.first { $0.state == "queued" } }
    /// What to do about the messages in line.
    enum Step: Equatable {
        case send(Turn), wait
        /// nothing goes until this is put right
        case refused(String)
        /// the agent is still starting
        case later
        case unavailable
    }
    /// `held`: they wait for a reply or a new choice. `ready`: the agent takes messages. While the chat waits, for
    /// whatever reason, an app to build does not: it needs neither the voice nor a chat model.
    func step(held: Bool, refusal: String?, ready: Bool, starting: Bool, isMission: (String) -> Bool) -> Step {
        if !held, refusal == nil, ready { return next.map(Step.send) ?? .wait }
        if let mission = turns.first(where: { $0.state == "queued" && isMission($0.text) }) { return .send(mission) }
        if held || next == nil { return .wait }
        return refusal.map(Step.refused) ?? (starting ? .later : .unavailable)
    }
    /// Whether what is in line will be answered by the agent chosen now, so another may not take over yet. What only
    /// waits for a new choice must not stand in its way.
    func occupies(held: Bool, refusal: String?) -> Bool { next != nil && !held && refusal == nil }
    /// The messages a chat that cannot answer fails: an app to build still goes to the builder.
    func chats(isMission: (String) -> Bool) -> [Turn] { turns.filter { $0.state == "queued" && !isMission($0.text) } }
    /// What was said and answered, each with when it was sent.
    var said: [(user: Bool, text: String, at: Date?)] {
        turns.filter { $0.state == "complete" }.flatMap { [(true, $0.text, $0.at), (false, $0.reply ?? "", $0.at)] }
    }
    var history: [[String: Any]] { said.map { ["user": $0.user, "text": $0.text] } }
    func update(_ id: String, state: String, reply: String? = nil, error: String? = nil) throws {
        guard let i = turns.firstIndex(where: { $0.id == id }) else { return }
        let old = turns[i]
        turns[i].state = state
        turns[i].reply = reply
        turns[i].error = error
        do { try save() } catch { turns[i] = old; throw error }
    }
    /// It ended badly and the phone is told so. That holds also when the disk cannot take it: it must not run later.
    func fail(_ id: String, _ why: String) {
        guard let i = turns.firstIndex(where: { $0.id == id }) else { return }
        turns[i].state = "error"
        turns[i].reply = nil
        turns[i].error = why
        try? save()
    }
    private func save() throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let data = try JSONEncoder().encode(Snapshot(conversation: conversation, retired: retired, turns: turns))
        try data.write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}

/// A browser login changes account availability across one Mac profile.
/// The peer must still check the account before advertising ChatGPT.
enum ChatGPTLoginRefresh: Equatable {
    case skip, afterBuild, probe

    static func action(started: Bool, localOnly: Bool, signingIn: Bool,
                       connected: Bool, building: Bool) -> Self {
        guard started, !localOnly, !signingIn, !connected else { return .skip }
        return building ? .afterBuild : .probe
    }
}

/// Authorization for the paired handset's synchronized assistant picker.
enum HandsetModelPickerPolicy {
    struct Option: Equatable {
        let id: String
        let label: String
        let available: Bool
        let reason: String
    }
    static func validate(id: String, revision: String, requestID: String,
                         currentRevision: String, options: [Option], busy: Bool,
                         identityBound: Bool) -> String? {
        guard identityBound else { return "Check your pairing on the Mac." }
        guard requestID.utf8.count == 32, requestID.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            return "Invalid model request. Try again."
        }
        guard !revision.isEmpty, revision == currentRevision else { return "Models changed. Pick again." }
        guard ["local", "bro", "codex"].contains(id), let option = options.first(where: { $0.id == id }) else {
            return "That model is unavailable in this Mac profile."
        }
        guard option.available else { return option.reason.isEmpty ? "Set up this model on your Mac first." : option.reason }
        guard !busy else { return "Try again when the reply or task ends." }
        return nil
    }
}

/// Words that stream in reach the window at most once every `interval`: the first change asks for one flush, and
/// the changes that follow ride on it. The caller keeps the latest words itself and publishes them when the flush
/// fires; a message that completes is published at once and `finish()` drops the flush still owed.
struct StreamCoalescer {
    static let interval = 0.08
    private(set) var pending = false

    /// Words arrived. True when a flush must be scheduled (none is waiting).
    mutating func changed() -> Bool {
        if pending { return false }
        pending = true
        return true
    }

    /// A scheduled flush fires. True when there is something to publish.
    mutating func fire() -> Bool {
        defer { pending = false }
        return pending
    }

    /// The message is whole and was published: a flush still waiting has nothing left to do.
    mutating func finish() { pending = false }
}

/// How much of a chat is drawn. Everything drawn is laid out and kept up to date as words arrive, so a chat of a
/// whole day would cost a whole day's rows for every word; it is drawn from its latest page of items, and a key at
/// its top (or going to an earlier chapter) draws a page more.
enum ChatWindow {
    /// items in a page
    static let page = 40
    /// the first item drawn moves in steps of this many, so rows leave the top in groups, not one for each new item
    static let step = 20

    /// The place of the first item drawn. A chat that fits, or nearly, is drawn whole.
    static func start(count: Int, pages: Int) -> Int {
        let over = count - page * max(1, pages)
        guard over >= step else { return 0 }
        return over / step * step
    }

    /// The first item drawn. At the end of the chat (nothing held) that is the latest page's; while the reader is
    /// away from the end the first item stays the one held, and what arrives is drawn after it.
    static func first(held: Int?, count: Int) -> Int {
        max(0, min(held ?? .max, start(count: count, pages: 1)))
    }

    /// The first item drawn after "Show earlier": a page more.
    static func earlier(than first: Int) -> Int { max(0, first - page) }

    /// The fewest pages that draw the item at `index` (and all after it).
    static func pages(toShow index: Int, count: Int) -> Int {
        var pages = 1
        while start(count: count, pages: pages) > max(0, index) { pages += 1 }
        return pages
    }
}

/// Short summaries for the transcript. Keep the source events for Details.
enum AgentActivity {
    static func title(_ request: String) -> String {
        var name = String(request.split(whereSeparator: \.isNewline).first ?? "").trimmingCharacters(in: .whitespaces)
        for prefix in ["Mission: ", "Build ", "Create ", "Make "] where name.lowercased().hasPrefix(prefix.lowercased()) {
            name.removeFirst(prefix.count)
        }
        for separator in [" for ", ". ", " that ", " with ", " so ", " — ", ": ", ", "] {
            if let end = name.range(of: separator, options: .caseInsensitive) { name = String(name[..<end.lowerBound]) }
        }
        name = name.trimmingCharacters(in: CharacterSet(charactersIn: " .\"“”"))
        guard !name.isEmpty, !technical(name) else { return "New app" }
        return name.count > 44 ? String(name.prefix(43)) + "…" : name
    }

    static func technical(_ text: String) -> Bool {
        let word = text.lowercased()
        return ["running ", "calling ", "/bin/", "/users/", "emulator_", "tool:", "&&", "shell_command", "ok(("].contains { word.contains($0) }
    }

    enum Phase: Int, CaseIterable {
        case prepare, write, build, check, install
        var title: String {
            switch self {
            case .prepare: return "Reviewing the request"
            case .write: return "Writing the app"
            case .build: return "Building the app"
            case .check: return "Checking the app"
            case .install: return "Installing the app"
            }
        }
    }

    static func phase(_ text: String) -> Phase? {
        let s = text.lowercased()
        func has(_ words: String...) -> Bool { words.contains { s.contains($0) } }
        if has("install the", "apps_install", "installing", "installed in", "installed on") { return .install }
        if s == "building" || has("building it", "build the app", "build app", "apps_build", "cargo build", "building the app", "compiling", "agent_build.py") { return .build }
        if has("verify", "test the", "validate", "cargo test", "cargo check", "screenshot", "emulator_tap", "apps_open", "testing", "checking the app") { return .check }
        if has("write the", "implement", "apply_patch", "writing", "wrote ", "cat >", "patching", "editing") { return .write }
        if has("looked in the store", "plan the", "review the", "emulator_status", "reading", "reviewing", "planning", "inspecting", "pwd;", "skill.md") { return .prepare }
        return nil
    }

    static func header(detail: String?, writing: Bool, planning: Bool) -> String {
        if writing { return "Writing" }
        let label = summary(detail ?? "")
        if label == "Thinking" && detail?.lowercased() == "thinking" { return "Thinking" }
        if label == "Thinking" && planning { return "Planning" }
        if label == "Thinking" && detail == nil { return "Loading" }
        return label
    }

    static func summary(_ text: String, fallback: String = "Thinking") -> String {
        let s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.lowercased().hasPrefix("loading") { return "Loading" }
        if s.lowercased().hasPrefix("building it") { return Phase.build.title }
        if technical(s) || s.count > 75 || s.contains("\n") { return phase(s)?.title ?? fallback }
        if ["", "working", "thinking", "running"].contains(s.lowercased()) { return fallback }
        return s.prefix(1).uppercased() + s.dropFirst()
    }
}

/// Stable build stages, in the same order on the build page and in conversation.
/// The chat that the New app key starts: it opens with one canned ask. Pressed again while the owner has said
/// nothing else there, the key leads back to that chat, not to another one like it.
/// What stands under the composer when a message that was let through did not go after all. The window was drawn
/// before the send, so the notice it holds is from before it: the reason the chat gives now comes first.
enum SendRefusal {
    /// `fresh`: what the chat says now, read after the refusal. `notice`, `hint`: as the window was last drawn.
    static func says(fresh: String?, notice: String?, canCompose: Bool, hint: String) -> String {
        func said(_ text: String?) -> String? {
            let t = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
        return said(fresh) ?? said(canCompose ? notice : hint) ?? ChatSendRouter.defaultBlockedReason
    }
}

/// The banner over a chat whose first turn (a mission, New app) has not gone yet: what it says.
enum FirstTurnBanner {
    static let couldNotStart = "The agent couldn’t start. Check your connection."
    /// `blocked`: why this turn cannot start here at all (a mission where Inkling answers). It is said once the
    /// composer is ready; until then the composer's own reason stands (the models are still starting).
    static func says(blocked: String?, failed: Bool, canCompose: Bool, hint: String) -> String {
        if let blocked, canCompose { return blocked }
        return failed ? couldNotStart : hint
    }
}

enum NewAppChat {
    static let ask = "Help me create a new app. Ask me one question at a time."
    /// `said`: the owner's own messages in the current chat, in order. `made`: it holds a build, a proposal or an
    /// approval, which is more than the key's own question.
    static func untouched(said: [String], made: Bool) -> Bool { !made && said == [ask] }
}

/// A chat that was put away keeps its words, not its cards. The apps written on this Mac while it was the current
/// chat are drawn in it again, from what the app still holds of them, each after the words said before it.
enum EarlierChat {
    /// `said`: when each kept line was said, in order (nil: not known). `made`: when each app was begun.
    /// For each app: how many of the lines it comes after, or nil when it was not begun in this chat.
    static func places(said: [Date?], made: [Date], started: Date, ended: Date) -> [Int?] {
        made.map { at in
            // (a chat is dated from its first words, and the app those words asked for is begun in the same moment)
            guard at >= started.addingTimeInterval(-1), at <= ended else { return nil }
            return (said.lastIndex { $0.map { $0 <= at } ?? false } ?? -1) + 1
        }
    }
}

enum AppBuildProgress {
    static func stage(position: Double, detail: String, mac: Bool, hasCode: Bool) -> Int {
        if position >= 3.5 { return 3 }
        if detail.hasPrefix("Fixing") { return 1 }
        if position >= 3 { return 2 }
        if !mac {
            switch AgentActivity.phase(detail) {
            case .install: return 3
            case .check, .build: return 2
            case .write: return 1
            case .prepare, nil: break
            }
        }
        return hasCode || position >= 2 ? 1 : 0
    }
}

/// GitHub's REST API supplies label objects, while the bundled export uses strings.
struct MissionIssue: Decodable {
    struct Label: Decodable {
        let name: String
        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let text = try? value.decode(String.self) { name = text }
            else { name = try value.decode(Named.self).name }
        }
        private struct Named: Decodable { let name: String }
    }
    let number: Int
    let title: String
    let state: String
    let body: String?
    let labels: [Label]
    let pull_request: PullRequest?
    struct PullRequest: Decodable {}
    var category: MissionStarterKind? {
        guard number > 0, state == "open", pull_request == nil, !title.isEmpty,
              labels.contains(where: { $0.name == "mission" }) else { return nil }
        for label in labels {
            switch label.name {
            case "mission:app": return .apps
            case "mission:os": return .os
            case "mission:security": return .security
            default: break
            }
        }
        return nil
    }

    func section(_ name: String) -> String {
        let lines = (body ?? "").split(whereSeparator: \.isNewline)
        guard let header = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "## " + name }) else { return "" }
        return lines.dropFirst(header + 1).prefix { !$0.hasPrefix("## ") }.joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var points: Int { max(0, Int(section("Points").prefix(while: \.isNumber)) ?? 0) }
}

/// Heights include row insets. Leave the Chats heading and at least two history rows.
struct PinnedBuildLayout {
    let visible: Int
    let compact: Bool

    init(height: Double, count: Int, hasProblem: Bool) {
        let room = max(0, height - 140 - (hasProblem ? 32 : 0))
        compact = room < Double(count * 68)
        visible = !compact || room >= Double(count * 38) ? count : max(0, Int((room - 34) / 38))
    }
}

/// Resolve only explicit build requests. A question or an ambiguous choice
/// must never start a build. Ordinals refer to the cards actually on screen.
enum MissionSelection: Equatable {
    case issue(Int), visible(Int), title(String)

    static func parse(_ text: String, afterCards: Bool) -> Self? {
        var words = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".!?"))
            .split(whereSeparator: \.isWhitespace).map(String.init)[...]
        if words.first == "please" { words = words.dropFirst() }
        if ["can", "could", "would"].contains(words.first), words.dropFirst().first == "you" {
            words = words.dropFirst(2)
        }
        if words.first == "please" { words = words.dropFirst() }
        guard let verb = words.first, ["build", "start", "implement"].contains(verb) else { return nil }
        words = words.dropFirst()
        if words.first == "the" { words = words.dropFirst() }
        if words.last == "please" { words = words.dropLast() }
        let qualified = words.first == "mission" || words.last == "mission"
        if words.first == "mission" { words = words.dropFirst() }
        if words.last == "mission" { words = words.dropLast() }
        if words.count == 1, let word = words.first, word.hasPrefix("#") || qualified,
           let number = Int(word.hasPrefix("#") ? word.dropFirst() : word[...]), number > 0 {
            return .issue(number)
        }
        guard !words.isEmpty, afterCards || qualified else { return nil }
        let target = words.joined(separator: " ")
        if afterCards {
            let ordinal = words.last == "one" && words.count > 1 ? words.dropLast().joined(separator: " ") : target
            if let index = ["first", "second", "third"].firstIndex(of: ordinal) { return .visible(index) }
            if let index = ["1st", "2nd", "3rd"].firstIndex(of: ordinal) { return .visible(index) }
        }
        return .title(target)
    }
}

enum MissionQuery: String {
    case all, apps, os, security

    static func parse(_ text: String, following previous: Self? = nil) -> Self? {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let words = Set(line.split { !$0.isLetter }.map(String.init))
        let discovery = words.contains("missions") && !words.isDisjoint(with: ["what", "which", "different", "available", "other", "some", "list", "suggest", "recommend", "browse", "any"])
        // A chosen issue, implementation brief or follow-up about its state goes to the agent.
        guard !line.contains("mission:"), !line.contains("/issues/"),
              !(line.contains("#") && line.contains(where: \.isNumber)),
              (discovery || !words.contains("start")),
              words.isDisjoint(with: ["implement", "finish", "continue", "debug", "fix", "run",
                                      "retry", "rebuild", "chosen", "selected", "progress", "status", "stop", "cancel"]) else { return nil }
        let explicit = !words.isDisjoint(with: ["mission", "missions"])
        let next = !words.isDisjoint(with: ["another", "other", "others", "different", "more", "else", "next", "alternatives"])
        let category: Self?
        if words.contains("security") { category = .security }
        else if words.contains("os") || words.contains("system") { category = .os }
        else if words.contains("app") || words.contains("apps") { category = .apps }
        else { category = nil }

        if !explicit {
            // Short references apply only directly after a set of cards.
            guard let previous, !words.isEmpty, next || category != nil,
                  words.isSubset(of: ["what", "how", "about", "can", "could", "you", "i", "see", "show", "give", "me",
                                      "please", "some", "any", "a", "few", "ones", "one", "choices", "options", "ideas",
                                      "another", "other", "others", "different", "more", "else", "next", "alternatives",
                                      "the", "only", "now", "and", "for", "instead", "apps", "app", "os", "system", "security"])
            else { return nil }
            return category ?? previous
        }
        if words.contains("build"), !discovery && (!words.contains("missions") || !words.isDisjoint(with: ["this", "that", "the"])) { return nil }
        if words.contains("mission"), !words.contains("missions"), !next,
           !words.isDisjoint(with: ["this", "that", "my", "the", "current"]) { return nil }
        guard words.count == 1 || next || (words.count == 2 && category != nil)
                || (words.contains("missions") && !words.isDisjoint(with: ["are", "all", "have", "there", "want", "try", "looking", "offer", "new", "cool", "please"]))
                || !words.isDisjoint(with: ["show", "any", "list", "suggest", "what", "which", "recommend", "available",
                                           "give", "find", "open", "ideas", "browse", "pick", "some", "explore", "see", "choose"])
        else { return nil }
        if words.contains("all") { return category ?? .all }
        return category ?? (next ? previous : nil) ?? .all
    }
}

/// Page metadata travels with the chat line. Older saved cards had no page number.
struct MissionPage: Equatable {
    static let size = 3
    let category: MissionQuery
    let page: Int

    init(category: MissionQuery, page: Int) {
        self.category = category
        self.page = max(0, page)
    }

    init?(id: String) {
        let parts = id.split(separator: "/", omittingEmptySubsequences: false)
        guard (3...4).contains(parts.count), parts[0] == "catalog", !parts[2].isEmpty,
              let category = MissionQuery(rawValue: String(parts[1])) else { return nil }
        let page = parts.count == 4 ? Int(parts[3]) : 0
        guard let page, page >= 0, page < 100_000 else { return nil }
        self.init(category: category, page: page)
    }

    func id(_ key: String) -> String { "catalog/\(category.rawValue)/\(key)/\(page)" }
    static func savedID(_ id: String?) -> String? {
        guard let id, id.hasPrefix("catalog-question/") || MissionPage(id: id) != nil else { return nil }
        return id
    }

    static func pageCount(_ count: Int) -> Int { max(1, (count + size - 1) / size) }

    /// The keys under a page of choices, each there only when it leads somewhere: back when a page comes before
    /// this one, and on when there is more than one page (from the last page it leads to the first, and says so).
    static func keys(page: Int, of pages: Int) -> (back: Bool, on: String?) {
        (pages > 1 && page > 0, pages > 1 ? (page + 1 < pages ? "More missions" : "Back to first") : nil)
    }
    func offset(in count: Int) -> Int { (page % Self.pageCount(count)) * Self.size }
}
