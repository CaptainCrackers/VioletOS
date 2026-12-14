// Which model answers: the choice kept for ChatGPT (per ChatGPT account) and for Bro's tasks, the lists they are
// chosen from, and one rule that says what the menu shows and whether a message may be sent. Every send path and
// both menus read `ModelDecision.make`; a choice is never replaced here, only shown as unavailable.
// Foundation only (with AgentIsolation's hash), so Tests/ModelSelectionHost.swift checks all of it directly.
import Foundation

/// A model and how hard it thinks (nil: the model has no levels).
struct ModelRoute: Codable, Equatable {
    var model: String
    var effort: String?

    var json: [String: Any] { ["model": model, "effort": effort ?? NSNull()] }

    init(model: String, effort: String?) { self.model = model; self.effort = effort }
    init?(json: Any?) {
        guard let o = json as? [String: Any], let model = o["model"] as? String, !model.isEmpty else { return nil }
        self.init(model: model, effort: o["effort"] as? String)
    }
}

/// The thinking levels the app offers, lightest first ("ultra" starts other agents, which these chats cannot).
enum ModelEffort {
    static let known = ["low", "medium", "high", "xhigh", "max"]
    static func name(_ e: String) -> String {
        ["low": "Low", "medium": "Medium", "high": "High", "xhigh": "Extra high", "max": "Max"][e] ?? e.capitalized
    }
    static func line(_ e: String) -> String {
        ["low": "Quick answers, light thinking.", "medium": "Balanced, for everyday questions.",
         "high": "Thinks it through.", "xhigh": "More depth for hard questions.",
         "max": "Thinks longest. The slowest."][e] ?? ""
    }
    /// The level itself when offered, else the nearest lighter one, else the lightest. Nil when there are none.
    static func nearest(_ wanted: String, in offered: [String]) -> String? {
        if offered.contains(wanted) { return wanted }
        let rank = known.firstIndex(of: wanted) ?? 0
        return offered.last { (known.firstIndex(of: $0) ?? 0) <= rank } ?? offered.first
    }
}

/// One model of a list, with the levels it offers.
struct CatalogModel: Codable, Equatable {
    let id: String
    let name: String
    var line = ""
    var efforts: [String] = []
    var defaultEffort: String?
    /// The level it thinks at when asked without one, when the app offers that.
    var usualEffort: String? { defaultEffort.flatMap { efforts.contains($0) ? $0 : nil } }

    /// "GPT-6.2-Sol" and "gpt-6.2-sol" both read "GPT-6.2 Sol".
    static func displayName(_ raw: String) -> String {
        let parts = raw.split(separator: "-").map(String.init)
        guard parts.count >= 2, parts[0].lowercased() == "gpt" else { return raw }
        return (["GPT-" + parts[1]] + parts.dropFirst(2).map { $0.prefix(1).uppercased() + $0.dropFirst() }).joined(separator: " ")
    }

    /// The models of a `model/list` reply Violet can use: shown to people, able to read images, and with a level
    /// the app knows (or with no levels at all).
    static func list(_ rows: [[String: Any]]) -> [CatalogModel] {
        rows.compactMap { m in
            guard let id = m["id"] as? String, m["hidden"] as? Bool != true else { return nil }
            if let takes = m["inputModalities"] as? [String], !takes.contains("image") { return nil }
            let offered = ((m["supportedReasoningEfforts"] as? [[String: Any]]) ?? []).compactMap { $0["reasoningEffort"] as? String }
            let efforts = ModelEffort.known.filter(offered.contains)
            guard offered.isEmpty || !efforts.isEmpty else { return nil }
            return CatalogModel(id: id, name: displayName(m["displayName"] as? String ?? id), line: m["description"] as? String ?? "",
                                efforts: efforts, defaultEffort: m["defaultReasoningEffort"] as? String)
        }
    }
}

/// A ChatGPT account, as hashes: the email and, when Codex says it, the workspace. Neither is ever kept in words.
struct ChatGPTAccount: Codable, Equatable {
    let person: String
    let workspace: String?

    init(email: String?, workspace: String?) {
        person = AgentIsolation.shortHash(email ?? "")
        self.workspace = workspace.map(AgentIsolation.shortHash)
    }
    var key: String { workspace.map { person + "." + $0 } ?? person }
    /// An older Codex does not name the workspace: the same person is then the same account.
    func same(as other: ChatGPTAccount) -> Bool {
        person == other.person && (workspace == nil || other.workspace == nil || workspace == other.workspace)
    }
}

/// The last whole list this account was given by this version of Codex.
struct ModelCatalog: Codable, Equatable {
    let account: ChatGPTAccount
    let client: String?
    let models: [CatalogModel]
    let checkedAt: Date
}

/// A choice the service refused. It stands until a list fetched at least five minutes later (Codex keeps its own
/// list that long) has the model, or the person picks it again.
struct ModelRejection: Codable, Equatable {
    let model: String
    /// nil: the model itself, not one of its levels
    let effort: String?
    let at: Date

    static func active(_ all: [ModelRejection], models: [CatalogModel]?, checkedAt: Date?) -> [ModelRejection] {
        all.filter { r in
            guard let checkedAt, checkedAt.timeIntervalSince(r.at) >= 300,
                  let m = models?.first(where: { $0.id == r.model }) else { return true }
            return !(r.effort.map(m.efforts.contains) ?? true)
        }
    }
}

/// Bro's answer to GET /violet/task-models.
struct BroTaskModels: Equatable {
    struct Shared: Equatable { let model: String; let effort: String?; let label: String }
    let revision: String
    let shared: Shared?
    let options: [CatalogModel]
    /// why there is nothing to choose from: "provider_conflict" or "unchecked"
    let reason: String?

    /// Nil for a version this app does not know.
    init?(json o: [String: Any]) {
        guard o["v"] as? Int == 1 else { return nil }
        revision = o["revision"] as? String ?? ""
        reason = o["reason"] as? String
        shared = (o["shared"] as? [String: Any]).flatMap { s in
            (s["model"] as? String).map { Shared(model: $0, effort: s["effort"] as? String, label: s["label"] as? String ?? CatalogModel.displayName($0)) }
        }
        options = ((o["options"] as? [[String: Any]]) ?? []).compactMap { m in
            guard let id = m["id"] as? String else { return nil }
            let offered = m["efforts"] as? [String] ?? []
            return CatalogModel(id: id, name: CatalogModel.displayName(m["name"] as? String ?? id),
                                efforts: ModelEffort.known.filter(offered.contains), defaultEffort: m["defaultEffort"] as? String)
        }
    }
}

/// Why Bro's list could not be read.
enum BroListProblem: Error {
    case needsUpdate, refused, silent, unreadable

    /// What one reply to GET /violet/task-models means.
    static func read(status: Int?, body: Data?) -> Result<BroTaskModels, BroListProblem> {
        switch status {
        case nil: return .failure(.silent)
        case 200:
            guard let body, let o = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return .failure(.unreadable) }
            return BroTaskModels(json: o).map { .success($0) } ?? .failure(.needsUpdate)
        case 404: return .failure(.needsUpdate)
        case 401, 403: return .failure(.refused)
        default: return .failure(.unreadable)
        }
    }
}

/// Why a ChatGPT turn failed, as the voice server names it on its bus and as Codex names it here.
enum ModelFailure: String {
    case modelUnavailable = "model_unavailable"
    case effortUnavailable = "effort_unavailable"
    case modelUnsupported = "model_unsupported"
    case modelRequired = "model_required"
    case accountChanged = "account_changed"
    case loginRequired = "chatgpt_login_required"
    case usageLimit = "usage_limit"
    case rateLimit = "rate_limit"
    case overloaded
    case chatTooLong = "chat_too_long"
    case turnFailed = "turn_failed"

    /// Codex's `codexErrorInfo`: a word, or an object named by its one key.
    init(codexErrorInfo info: Any?) {
        switch info as? String {
        case "modelNotFound": self = .modelUnavailable
        case "unauthorized": self = .loginRequired
        case "usageLimitExceeded": self = .usageLimit
        case "rateLimitExceeded": self = .rateLimit
        case "serverOverloaded": self = .overloaded
        case "contextWindowExceeded": self = .chatTooLong
        default: self = .turnFailed
        }
    }

    /// Sending the next message would only fail again, so what waits in line stays there.
    var holdsQueue: Bool { self != .turnFailed }

    /// The one sentence the Mac and the phone both show.
    func sentence(model: String?, effort: String? = nil) -> String {
        let name = model.map(CatalogModel.displayName) ?? "This model"
        switch self {
        case .modelUnavailable: return "\(name) isn’t available on your ChatGPT account right now. Choose another model."
        case .effortUnavailable:
            return effort.map { "\(name) no longer offers \(ModelEffort.name($0)) thinking. Choose another level." }
                ?? "\(name) doesn’t offer this level of thinking. Choose another level."
        case .modelUnsupported: return "\(name) can’t read images, which Violet needs. Choose another model."
        case .modelRequired: return "Choose a ChatGPT model on your Mac."
        case .accountChanged: return "You’re signed in to a different ChatGPT account. Start a new chat to continue."
        case .loginRequired: return "Sign in to ChatGPT again on your Mac."
        case .usageLimit: return "You’ve reached your ChatGPT usage limit. Try again later or choose another model."
        case .rateLimit: return "ChatGPT is getting too many requests. Wait a minute, then send again."
        case .overloaded: return "\(name) is busy right now. Send again in a moment."
        case .chatTooLong: return "This chat is too long for \(name). Start a new chat or choose another model."
        case .turnFailed: return "ChatGPT couldn’t finish that reply. Send it again."
        }
    }

    static func newChatSentence(_ model: String) -> String { "Start a new chat to use \(CatalogModel.displayName(model))." }
    static func rerouteSentence(from: String, to: String) -> String {
        "OpenAI answered with \(CatalogModel.displayName(to)) instead of \(CatalogModel.displayName(from))."
    }
}

/// The voice server's word that a ChatGPT turn failed: its `error` event, when that says why in a code.
struct VoiceTurnFailure: Equatable {
    let why: ModelFailure
    /// what the turn was asked with; nil when the server does not say
    let route: ModelRoute?
    /// the version of the Codex that refused it
    let client: String?
    let message: String
    /// a phone task failed, not the reply
    let phoneTask: Bool

    init?(bus m: [String: Any]) {
        guard let why = (m["code"] as? String).flatMap(ModelFailure.init(rawValue:)) else { return nil }
        self.why = why
        route = ModelRoute(json: m)
        client = m["client"] as? String
        message = m["message"] as? String ?? ""
        phoneTask = m["task"] != nil
    }

    /// The server says the rest more exactly than "couldn't finish", which is all its code tells.
    func sentence(for asked: ModelRoute) -> String {
        why == .turnFailed && !message.isEmpty ? message : why.sentence(model: asked.model, effort: asked.effort)
    }

    /// A failed turn's `assistant_turn`: the words that came before it failed, without the server's own sentence for
    /// why. Nil when the turn did not fail.
    static func words(_ m: [String: Any]) -> String? {
        guard let failure = m["failure"] as? String, let text = m["text"] as? String else { return nil }
        return (text.hasSuffix(failure) ? String(text.dropLast(failure.count)) : text).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: the one rule

/// This phone's ChatGPT sign-in.
enum CodexSignIn {
    case checking, required, inBrowser, signedIn

    /// nil: not known yet
    var signedIn: Bool? { self == .signedIn ? true : (self == .required ? false : nil) }
    /// What the voice worker waits for while it cannot take a message, when that is the sign-in.
    var hint: String? {
        switch self {
        case .signedIn: return nil
        case .checking: return "Connecting to ChatGPT…"
        case .required, .inBrowser: return "Sign in to ChatGPT to send messages here."
        }
    }
    /// Choosing ChatGPT asks for the sign-in it lacks; one that is open in the browser, or being checked, goes on.
    var asksOnPick: Bool { self == .required }
}

enum ModelProvider: String { case local, codex, bro }
/// Who runs a ChatGPT turn: the phone's voice worker, or the typed chat on this Mac.
enum ChatPath { case voiceWorker, typedChat }
enum ModelListStatus: Equatable { case idle, refreshing, failed }

struct ModelDecisionInput {
    var backend: ModelProvider
    var path: ChatPath = .voiceWorker
    // ChatGPT
    /// nil: not known yet
    var signedIn: Bool? = nil
    var accountChanged = false
    var choice: ModelRoute? = nil
    var catalog: ModelCatalog? = nil
    var rejected: [ModelRejection] = []
    var list: ModelListStatus = .idle
    /// this chat's Codex is older than the list's and does not know the model
    var needsNewChatFor: String? = nil
    /// the route of the reply being written now
    var answering: ModelRoute? = nil
    /// the worker has not yet said that it has the choice
    var unacknowledged = false
    /// the account is known, so there is a list to ask for
    var accountKnown = true
    // Bro
    var broPaired = true
    var broChoice: ModelRoute? = nil
    var bro: BroTaskModels? = nil
    var broCheckedAt: Date? = nil
    var broProblem: BroListProblem? = nil
    var broRejected: [ModelRejection] = []
    var broList: ModelListStatus = .idle
    var time: (Date) -> String = ModelDecision.clock
}

/// What the menu shows and whether a message may go, for one phone's chosen provider.
struct ModelDecision: Equatable {
    struct Row: Equatable { let id: String; let name: String; var line = ""; var selected = false; var unavailable = false }
    /// the row that gives the choice back to Bro
    static let broOwn = "bro.own"

    var heading: String?
    var rows: [Row] = []
    /// the model's part of the composer's key
    var keyLabel: String?
    /// The whole key where the provider's name and keyLabel do not both fit: the model must still be read.
    static func shortKey(_ provider: String, _ keyLabel: String) -> String {
        let tasks = "· tasks: "
        guard keyLabel.hasPrefix(tasks) else { return keyLabel }
        let model = keyLabel.dropFirst(tasks.count)
        return "\(provider) · " + (model.hasPrefix("GPT-") ? model.dropFirst(4) : model)
    }
    var levels: [String] = []
    var level: String?
    /// The levels as the thinking menu lists them. One that was chosen and is no longer offered stays, marked so.
    var levelRows: [Row] {
        guard !levels.isEmpty else { return [] }
        var rows = levels.map { Row(id: $0, name: ModelEffort.name($0), line: ModelEffort.line($0), selected: $0 == level) }
        if let level, !levels.contains(level) {
            rows.append(Row(id: level, name: ModelEffort.name(level), selected: true, unavailable: true))
        }
        return rows
    }
    var notes: [String] = []
    /// when the list was checked, or why it could not be
    var status: String?
    var canRefresh = false
    /// what goes with the next message (nil: the provider's own)
    var route: ModelRoute?
    /// why nothing may be sent now (nil: it may)
    var refusal: String?
    /// a new chat is what lifts the refusal
    var needsNewChat = false

    var canSend: Bool { refusal == nil }

    /// What to keep showing about a failure: not what the refusal says by itself for as long as it stands.
    func notice(_ said: String) -> String? { canSend ? said : nil }

    static let buildsNote = "App builds use their own model."

    /// Nobody picked: each way of answering has its own usual model.
    static func unpicked(_ path: ChatPath) -> ModelRoute {
        path == .voiceWorker ? ModelRoute(model: "gpt-6.1-terra", effort: "medium") : ModelRoute(model: "gpt-6.2-sol", effort: "high")
    }

    static func make(_ i: ModelDecisionInput) -> ModelDecision {
        switch i.backend {
        case .local: return ModelDecision()
        case .codex: return chatGPT(i)
        case .bro: return bro(i)
        }
    }

    private static func chatGPT(_ i: ModelDecisionInput) -> ModelDecision {
        var d = ModelDecision()
        guard i.signedIn != false else {
            d.refusal = "Sign in to ChatGPT to send messages here."
            return d
        }
        let listed = i.catalog?.models ?? []
        var route = i.choice ?? unpicked(i.path)
        let model = listed.first { $0.id == route.model }
        // a model without levels is asked without one
        if let model, model.efforts.isEmpty { route.effort = nil }
        let refused = ModelRejection.active(i.rejected, models: listed, checkedAt: i.catalog?.checkedAt)
        let modelGone = (!listed.isEmpty && model == nil) || refused.contains { $0.model == route.model && $0.effort == nil }
        let levelGone = !modelGone && route.effort.map { e in
            (model.map { !$0.efforts.contains(e) } ?? false) || refused.contains { $0.model == route.model && $0.effort == e }
        } ?? false
        let name = model?.name ?? CatalogModel.displayName(route.model)

        d.route = route
        d.keyLabel = name
        d.rows = listed.map { m in
            Row(id: m.id, name: m.name, line: m.line, selected: m.id == route.model,
                unavailable: refused.contains { $0.model == m.id && $0.effort == nil })
        }
        if model == nil { d.rows.insert(Row(id: route.model, name: name, selected: true, unavailable: modelGone), at: 0) }
        if !modelGone {
            d.levels = model?.efforts ?? ModelEffort.known
            // asked without a level, the model thinks at its own
            d.level = route.effort ?? model?.usualEffort
        }
        d.notes = [buildsNote]
        if let now = i.answering, now != route {
            d.notes.insert(now.model == route.model
                ? "The new level of thinking starts with the next message."
                : "\(CatalogModel.displayName(now.model)) is finishing this reply. \(name) answers next.", at: 0)
        } else if i.unacknowledged {
            d.notes.insert("Switching to \(name)…", at: 0)
        }
        d.canRefresh = i.accountKnown
        d.status = listStatus(i.list, checkedAt: i.catalog?.checkedAt, nothing: "Couldn’t get your ChatGPT models. Check your connection, then refresh.", i.time)

        if i.accountChanged {
            d.refusal = ModelFailure.accountChanged.sentence(model: nil)
            d.needsNewChat = true
        } else if modelGone {
            d.refusal = ModelFailure.modelUnavailable.sentence(model: route.model)
        } else if levelGone {
            d.refusal = ModelFailure.effortUnavailable.sentence(model: route.model, effort: route.effort)
        } else if i.needsNewChatFor == route.model {
            d.refusal = ModelFailure.newChatSentence(route.model)
            d.needsNewChat = true
        }
        return d
    }

    private static func bro(_ i: ModelDecisionInput) -> ModelDecision {
        var d = ModelDecision()
        guard i.broPaired else {
            d.notes = ["Set up Bro again."]
            d.refusal = "Set up Bro again on this Mac, or choose who answers under Answered by."
            return d
        }
        let options = i.bro?.options ?? []
        let model = i.broChoice.flatMap { c in options.first { $0.id == c.model } }
        // a checked list that has nothing to choose from still says no to a choice
        let checked = i.bro != nil && (i.bro?.reason == nil || i.bro?.reason == "provider_conflict")
        let refused = ModelRejection.active(i.broRejected, models: options, checkedAt: i.broCheckedAt)
        var gone = false
        if let c = i.broChoice {
            gone = (checked && (model == nil || c.effort.map { !(model?.efforts.contains($0) ?? false) } ?? false))
                || i.broProblem == .needsUpdate
                || refused.contains { $0.model == c.model && ($0.effort == nil || $0.effort == c.effort) }
        }

        d.route = i.broChoice
        if let c = i.broChoice {
            d.keyLabel = "· tasks: " + (model?.name ?? CatalogModel.displayName(c.model))
        } else if let shared = i.bro?.shared {
            d.keyLabel = "· tasks: " + CatalogModel.displayName(shared.model)
        }
        if !options.isEmpty || i.broChoice != nil {
            d.heading = "Model for Bro’s tasks"
            d.rows = [Row(id: broOwn, name: "Bro’s own setting", line: i.bro?.shared?.label ?? "", selected: i.broChoice == nil)]
                + options.map { m in
                    Row(id: m.id, name: m.name, selected: m.id == i.broChoice?.model,
                        unavailable: refused.contains { $0.model == m.id && $0.effort == nil } || (gone && m.id == i.broChoice?.model))
                }
            if let c = i.broChoice, model == nil {
                d.rows.insert(Row(id: c.model, name: CatalogModel.displayName(c.model), selected: true, unavailable: gone), at: 1)
            }
            if let model { d.levels = model.efforts; d.level = i.broChoice?.effort ?? model.usualEffort }
            d.notes = ["Bro’s voice stays the same.", buildsNote]
        }
        switch i.broProblem {
        case .needsUpdate: d.notes.insert("Update the Bro server to choose a model for its tasks.", at: 0)
        case .refused: d.notes.insert("Bro didn’t accept this Mac’s pairing. Set up Bro again.", at: 0)
        case .silent where i.bro == nil: d.notes.insert("Bro isn’t answering on this Mac, so its models can’t be listed.", at: 0)
        case .unreadable where i.bro == nil: d.notes.insert("Couldn’t check Bro’s models. Refresh to try again.", at: 0)
        case nil where i.bro?.reason == "provider_conflict": d.notes.insert("Bro is set to a model that isn’t from OpenAI, so its tasks use Bro’s own setting.", at: 0)
        case nil where i.bro?.reason == "unchecked": d.notes.insert("Couldn’t check Bro’s models. Refresh to try again.", at: 0)
        default: break
        }
        d.canRefresh = true
        d.status = listStatus(i.broList, checkedAt: i.broCheckedAt, nothing: nil, i.time)

        if let c = i.broChoice, gone {
            let name = CatalogModel.displayName(c.model)
            if i.bro?.reason == "provider_conflict" {
                d.refusal = "Bro is set to a model that isn’t from OpenAI, so it can’t use \(name). Choose Bro’s own setting."
            } else if i.broProblem == .needsUpdate {
                d.refusal = "This Bro server can’t use the model you chose. Choose Bro’s own setting or update the server."
            } else if let e = c.effort, let model, !model.efforts.contains(e) {
                d.refusal = "\(name) no longer offers \(ModelEffort.name(e)) thinking. Choose another level."
            } else {
                d.refusal = "Bro can’t use \(name) right now. Choose another model."
            }
        }
        return d
    }

    private static func listStatus(_ s: ModelListStatus, checkedAt: Date?, nothing: String?, _ time: (Date) -> String) -> String? {
        switch s {
        case .refreshing: return "Checking models…"
        case .failed: return checkedAt.map { "Couldn’t refresh. Showing the list from \(time($0))." } ?? nothing
        case .idle: return checkedAt.map { "Last checked \(time($0))." }
        }
    }

    static func clock(_ date: Date) -> String {
        date.formatted(date: Calendar.current.isDateInToday(date) ? .omitted : .abbreviated, time: .shortened)
    }
}

/// How hard the model thinks, for the thinking key in the composer: the levels it offers, lightest first, and the one chosen.
struct ThinkingChoice {
    struct Level: Identifiable { let id: String; let name: String; let line: String; var unavailable = false }
    let levels: [Level]
    let selected: String
    let pick: (String) -> Void
    var current: Level? { levels.first { $0.id == selected } }
    /// Where the gauge's needle stands, 0 to 4; nil: not at a level the model offers.
    var needle: Int? {
        let offered = levels.filter { !$0.unavailable }
        guard let i = offered.firstIndex(where: { $0.id == selected }) else { return nil }
        return offered.count == 1 ? 2 : Int((Double(i) / Double(offered.count - 1) * 4).rounded())
    }
}

extension ModelDecision {
    func thinking(_ backend: ModelProvider, _ choices: ModelChoices, path: ChatPath) -> ThinkingChoice? {
        guard !levels.isEmpty else { return nil }
        return ThinkingChoice(levels: levelRows.map { .init(id: $0.id, name: $0.name, line: $0.line, unavailable: $0.unavailable) },
                              selected: level ?? "", pick: { choices.choose(backend, effort: $0, path: path) })
    }
}

// MARK: one turn of the typed chat

/// The typed chat's turn: on from the first message until its reply, and the queue behind it, end. Every way a turn
/// can stop goes through `end`, so nothing can leave it on.
struct ChatTurn: Equatable {
    enum End: Equatable { case finished, failed(ModelFailure), startFailed, stopped, signedOut, paused, newChat, timedOut }
    enum Next: Equatable { case sendNext, wait }

    private(set) var active = false
    /// the route this reply was asked with
    private(set) var route: ModelRoute?
    /// when it was asked
    private(set) var began: Date?
    /// Queued messages wait for a new choice or an explicit send (`release`). A question asked by someone else, such
    /// as a phone, says nothing about them.
    private(set) var held = false

    /// `again`: what was said before ChatGPT was ready is asked now, on the choice in force now.
    mutating func begin(_ route: ModelRoute, again: Bool = false) {
        if !active || again {
            self.route = route
            began = Date()
        }
        active = true
    }

    /// More words for the reply being written: only to the model writing it.
    func canSteer(_ now: ModelRoute) -> Bool { active && route == now }

    /// `queued`: something waits in line.
    mutating func end(_ why: End, queued: Bool) -> Next {
        active = false
        route = nil
        began = nil
        switch why {
        case .finished, .failed(.turnFailed): return queued && !held ? .sendNext : .wait
        case .newChat: held = false
        default: held = held || queued
        }
        return .wait
    }

    /// A new choice, or an explicit send: what waited may go.
    mutating func release() { held = false }
    /// What waits in line goes only with an explicit send, or a new choice.
    mutating func hold() { held = true }
}

// MARK: the choices and lists, kept

/// One list being fetched at a time, and no more often than is useful. There is no timer: something has to ask.
struct ListGate {
    /// `stale`: the menu opened, or a sign-in; asks only when the list is old
    enum Why { case stale, refused, person }
    private(set) var running: Int?
    private var last = 0
    private var startedAt = Date.distantPast
    private var failedAt = Date.distantPast

    mutating func start(_ why: Why, checkedAt: Date?, now: Date) -> Int? {
        guard running == nil, now.timeIntervalSince(startedAt) >= 5 else { return nil }
        if why == .stale {
            if let checkedAt, now.timeIntervalSince(checkedAt) < 600 { return nil }
            guard now.timeIntervalSince(failedAt) >= 60 else { return nil }
        }
        last += 1
        running = last
        startedAt = now
        return last
    }
    /// False for a fetch that timed out or was overtaken.
    mutating func finish(_ id: Int, ok: Bool, now: Date) -> Bool {
        guard running == id else { return false }
        running = nil
        failedAt = ok ? .distantPast : now
        return true
    }
    mutating func cancel() { running = nil; startedAt = .distantPast }
}

/// What a list fetch brought back: the account and Codex it came from, and every page of the list.
struct FetchedModels {
    let account: ChatGPTAccount
    let client: String?
    let models: [CatalogModel]
}

/// The choices of this app profile, and the lists they are chosen from. HostModel owns the one instance; every
/// phone's agent and typed chat reads it. Main thread only.
final class ModelChoices {
    private struct Record: Codable {
        var picks: [String: ModelRoute] = [:]
        var bro: ModelRoute?
        var rejected: [String: [ModelRejection]] = [:]
        var broRejected: [ModelRejection] = []
        var account: ChatGPTAccount?
        /// whose chat the open one is
        var chatAccount: ChatGPTAccount?
        /// the worker found another account before this app did
        var boundary = false
        /// when the account last changed under a chat: nothing said before it goes to ChatGPT again
        var accountSince: Date?
        var legacyAdopted = false
    }
    private static let recordKey = "violet.models.v2", catalogKey = "violet.models.catalog.v1"
    /// picks made before the account is known
    private static let unknownAccount = "-"

    private let defaults: UserDefaults
    private let now: () -> Date
    private let after: (TimeInterval, @escaping () -> Void) -> Void
    private var record: Record
    private(set) var catalog: ModelCatalog?
    private(set) var list = ModelListStatus.idle
    private var gate = ListGate()
    private var stopFetch: (() -> Void)?
    private(set) var bro: BroTaskModels?
    private(set) var broCheckedAt: Date?
    private(set) var broProblem: BroListProblem?
    private(set) var broList = ModelListStatus.idle
    private var broGate = ListGate()
    /// a level that had to change with the model, said once
    private(set) var notice: String?

    /// something the menus show changed
    var onChange: () -> Void = {}
    /// a person chose: what waited may go, and workers are told
    var onPick: (ModelProvider) -> Void = { _ in }
    /// Bro's list came and offers the model chosen: one it could not check before may be asked for again
    var onBroOffers: () -> Void = {}
    /// Fetches the account and its whole list (nil: failed or partial); returns how to stop it.
    var fetchModels: ((_ done: @escaping (FetchedModels?) -> Void) -> () -> Void)?
    var fetchBro: ((_ refresh: Bool, _ done: @escaping (Result<BroTaskModels, BroListProblem>) -> Void) -> Void)?

    init(defaults: UserDefaults = AgentIsolation.defaults, now: @escaping () -> Date = Date.init,
         after: @escaping (TimeInterval, @escaping () -> Void) -> Void = { DispatchQueue.main.asyncAfter(deadline: .now() + $0, execute: $1) }) {
        self.defaults = defaults
        self.now = now
        self.after = after
        record = defaults.data(forKey: Self.recordKey).flatMap { try? JSONDecoder().decode(Record.self, from: $0) } ?? Record()
        catalog = defaults.data(forKey: Self.catalogKey).flatMap { try? JSONDecoder().decode(ModelCatalog.self, from: $0) }
        if let c = catalog, record.account.map({ !$0.same(as: c.account) }) ?? true { catalog = nil }
    }

    private func changed() {
        if let data = try? JSONEncoder().encode(record) { defaults.set(data, forKey: Self.recordKey) }
        onChange()
    }

    // MARK: what applies

    var account: ChatGPTAccount? { record.account }
    var accountChanged: Bool {
        if record.boundary { return true }
        guard let chat = record.chatAccount, let account = record.account else { return false }
        return !chat.same(as: account)
    }

    /// The key this account's pick is kept under: its own, else the one kept before its workspace was known.
    private var pickKey: String {
        guard let account = record.account else { return Self.unknownAccount }
        if record.picks[account.key] != nil { return account.key }
        if account.workspace != nil { return record.picks[account.person] != nil ? account.person : account.key }
        let known = record.picks.keys.filter { $0.hasPrefix(account.person + ".") }
        return known.count == 1 ? known[0] : account.key
    }
    /// Nil: nobody picked.
    var pick: ModelRoute? { record.picks[pickKey] }
    var broPick: ModelRoute? { record.bro }

    /// `fill` adds what only the caller knows: the path, the sign-in, the reply being written.
    func decision(_ backend: ModelProvider, _ fill: (inout ModelDecisionInput) -> Void = { _ in }) -> ModelDecision {
        var i = ModelDecisionInput(backend: backend)
        i.accountChanged = accountChanged
        i.accountKnown = record.account != nil
        i.choice = pick
        i.catalog = catalog
        i.rejected = record.rejected[pickKey] ?? []
        i.list = list
        i.broChoice = record.bro
        i.bro = bro
        i.broCheckedAt = broCheckedAt
        i.broProblem = broProblem
        i.broRejected = record.broRejected
        i.broList = broList
        fill(&i)
        return ModelDecision.make(i)
    }

    /// What goes with the next ChatGPT message on this path.
    func route(_ path: ChatPath) -> ModelRoute {
        decision(.codex) { $0.path = path }.route ?? ModelDecision.unpicked(path)
    }

    // MARK: choosing

    func choose(_ backend: ModelProvider, model id: String, path: ChatPath = .voiceWorker) {
        notice = nil
        switch backend {
        case .local: return
        case .codex:
            let offered = catalog?.models.first { $0.id == id }
            record.picks[pickKey] = fitted(id, from: route(path).effort, offered)
            record.rejected[pickKey]?.removeAll { $0.model == id }
        case .bro:
            if id == ModelDecision.broOwn { record.bro = nil }
            else {
                record.bro = fitted(id, from: record.bro?.effort, bro?.options.first { $0.id == id })
                record.broRejected.removeAll { $0.model == id }
            }
        }
        changed()
        onPick(backend)
    }

    func choose(_ backend: ModelProvider, effort: String, path: ChatPath = .voiceWorker) {
        notice = nil
        switch backend {
        case .local: return
        case .codex:
            let model = route(path).model
            record.picks[pickKey] = ModelRoute(model: model, effort: effort)
            record.rejected[pickKey]?.removeAll { $0.model == model && $0.effort == effort }
        case .bro:
            guard let model = record.bro?.model else { return }
            record.bro?.effort = effort
            // Bro does not say whether it was the model or the level it refused: a new level is tried
            record.broRejected.removeAll { $0.model == model && ($0.effort == nil || $0.effort == effort) }
        }
        changed()
        onPick(backend)
    }

    /// The level kept when the new model has it, else the nearest lighter one, said at once.
    private func fitted(_ id: String, from effort: String?, _ model: CatalogModel?) -> ModelRoute {
        guard let model else { return ModelRoute(model: id, effort: effort) }
        guard !model.efforts.isEmpty else { return ModelRoute(model: id, effort: nil) }
        guard let effort else {
            return ModelRoute(model: id, effort: ModelEffort.nearest(model.defaultEffort ?? "medium", in: model.efforts))
        }
        let level = ModelEffort.nearest(effort, in: model.efforts)
        if let level, level != effort {
            notice = "\(model.name) doesn’t offer \(ModelEffort.name(effort)) thinking, so it’s now set to \(ModelEffort.name(level))."
        }
        return ModelRoute(model: id, effort: level)
    }

    func clearNotice() { if notice != nil { notice = nil; onChange() } }

    // MARK: the account

    /// The sign-in check is done: this account, through this version of Codex.
    func signedIn(_ account: ChatGPTAccount, client: String?) {
        adopt(account, client: client)
        changed()
    }

    private func adopt(_ account: ChatGPTAccount, client: String?) {
        if let old = record.account, !old.same(as: account) { stopListing() }
        record.account = account
        if let chat = record.chatAccount {
            // the same person, now with the workspace named: from here another workspace is another account
            if chat.workspace == nil, account.workspace != nil, chat.same(as: account) { record.chatAccount = account }
        } else { record.chatAccount = account }
        if let c = catalog, !c.account.same(as: account) || (client != nil && c.client != client) { catalog = nil }
        if !record.legacyAdopted {
            record.legacyAdopted = true
            let model = defaults.string(forKey: "violet.chat.model"), effort = defaults.string(forKey: "violet.chat.effort")
            if record.picks[pickKey] == nil, model != nil || effort != nil {
                // the old picker's own defaults stand for the half that was never picked
                record.picks[pickKey] = ModelRoute(model: model ?? "gpt-6.2-sol", effort: effort ?? "high")
            }
        }
        if let early = record.picks.removeValue(forKey: Self.unknownAccount) { record.picks[pickKey] = early }
    }

    /// A new chat belongs to the account signed in now.
    func newChat() {
        if accountChanged { record.accountSince = now() }
        // found by the worker: the account is the next one the sign-in check names
        record.chatAccount = record.boundary ? nil : record.account
        record.boundary = false
        notice = nil
        changed()
    }

    /// Words said under another account are never given to this one.
    func mayShare(_ said: Date?) -> Bool {
        guard let since = record.accountSince else { return !accountChanged }
        return !accountChanged && (said.map { $0 >= since } ?? false)
    }

    /// When this account took over from another one, as far as this app saw: now, while its first chat has not begun.
    var accountBoundary: Date? { accountChanged ? now() : record.accountSince }

    /// A conversation as a voice worker takes it. ChatGPT gets only its account's words; a model on this Mac
    /// (`onMac`) gets every line, those marked `private` for it to keep from ChatGPT.
    func voiceContext(_ lines: [(user: Bool, text: String, said: Date?)], onMac: Bool) -> [[String: Any]] {
        lines.compactMap { line in
            let o: [String: Any] = ["user": line.user, "text": line.text]
            if mayShare(line.said) { return o }
            return onMac ? o.merging(["private": true]) { a, _ in a } : nil
        }
    }

    // MARK: refusals

    /// A ChatGPT turn was refused. True when a new chat is what helps: this chat's Codex is older than the list's.
    func refused(_ why: ModelFailure, route: ModelRoute, client: String?) -> Bool {
        switch why {
        case .modelUnavailable:
            if let c = catalog, c.models.contains(where: { $0.id == route.model }), Self.older(client, than: c.client) { return true }
            reject(route.model, nil)
        case .modelUnsupported: reject(route.model, nil)
        case .effortUnavailable: reject(route.model, route.effort)
        case .accountChanged:
            record.boundary = true
            changed()
        default: return false
        }
        refreshModels(.refused)
        return false
    }

    private func reject(_ model: String, _ effort: String?) {
        var all = record.rejected[pickKey] ?? []
        all.removeAll { $0.model == model && $0.effort == effort }
        all.append(ModelRejection(model: model, effort: effort, at: now()))
        record.rejected[pickKey] = all
        changed()
    }

    /// The three numbers of a Codex version, wherever they stand in its user agent.
    static func version(_ client: String?) -> String? {
        guard let client, let r = client.range(of: #"\d+\.\d+\.\d+"#, options: .regularExpression) else { return nil }
        return String(client[r])
    }
    static func older(_ a: String?, than b: String?) -> Bool {
        guard let a = version(a), let b = version(b) else { return false }
        return a.compare(b, options: .numeric) == .orderedAscending
    }

    // MARK: the lists

    func refreshModels(_ why: ListGate.Why) {
        guard let fetchModels, record.account != nil,
              let id = gate.start(why, checkedAt: catalog?.checkedAt, now: now()) else { return }
        list = .refreshing
        onChange()
        stopFetch = fetchModels { [weak self] got in self?.listed(id, got) }
        if gate.running != id { stopFetch = nil }
        after(20) { [weak self] in self?.listed(id, nil) }
    }

    private func listed(_ id: Int, _ got: FetchedModels?) {
        let ok = !(got?.models.isEmpty ?? true)
        guard gate.finish(id, ok: ok, now: now()) else { return }
        let stop = stopFetch
        stopFetch = nil
        stop?()
        // a list that failed, came empty or came in part says nothing about what was removed
        list = ok ? .idle : .failed
        if let got, ok {
            adopt(got.account, client: got.client)
            let c = ModelCatalog(account: got.account, client: got.client, models: got.models, checkedAt: now())
            catalog = c
            record.rejected[pickKey] = ModelRejection.active(record.rejected[pickKey] ?? [], models: c.models, checkedAt: c.checkedAt)
            if let data = try? JSONEncoder().encode(c) { defaults.set(data, forKey: Self.catalogKey) }
        }
        changed()
    }

    private func stopListing() {
        gate.cancel()
        stopFetch?()
        stopFetch = nil
        list = .idle
    }

    func refreshBro(_ why: ListGate.Why) {
        guard let fetchBro, let id = broGate.start(why, checkedAt: broCheckedAt, now: now()) else { return }
        broList = .refreshing
        onChange()
        let finish: (Result<BroTaskModels, BroListProblem>) -> Void = { [weak self] got in
            guard let self else { return }
            var ok = false
            if case .success = got { ok = true }
            guard self.broGate.finish(id, ok: ok, now: self.now()) else { return }
            switch got {
            case .success(let models):
                self.bro = models
                self.broCheckedAt = self.now()
                self.broProblem = nil
                self.broList = .idle
                self.record.broRejected = ModelRejection.active(self.record.broRejected, models: models.options, checkedAt: self.broCheckedAt)
            case .failure(let why):
                self.broProblem = why
                self.broList = .failed
                // an older server, or a pairing it refuses, has no list at all
                if why == .needsUpdate || why == .refused { self.bro = nil; self.broCheckedAt = nil }
            }
            self.changed()
            if self.broProblem == nil, let pick = self.record.bro, self.bro?.options.contains(where: { $0.id == pick.model }) == true {
                self.onBroOffers()
            }
        }
        fetchBro(why == .person, finish)
        after(20) { finish(.failure(.silent)) }
    }

    /// Bro's `watch.ready`: nil when this server cannot take a model for its tasks.
    func broReady(revision: String?) {
        if let revision {
            if broProblem == .needsUpdate { broProblem = nil }
            if revision != bro?.revision { refreshBro(.refused) }
        } else if broProblem != .needsUpdate {
            broProblem = .needsUpdate
            bro = nil
            broCheckedAt = nil
            onChange()
        }
    }

    func broRefused(_ route: ModelRoute, reason: String) {
        // neither of these says anything about the model itself
        if reason != "provider_conflict", reason != "unchecked" {
            record.broRejected.removeAll { $0.model == route.model && $0.effort == nil }
            record.broRejected.append(ModelRejection(model: route.model, effort: nil, at: now()))
            changed()
        }
        refreshBro(.refused)
    }
}
