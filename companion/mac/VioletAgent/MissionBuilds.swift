import Foundation

/// A submission from the built-in Missions app. The typed form also supports
/// already-installed phones that submit a mission over the original handoff.
struct AppMission {
    let number: UInt64
    let title: String
    let brief: String

    init?(brief: String) {
        let lines = brief.split(separator: "\n", omittingEmptySubsequences: false)
        let prefix = "VioletOS Mission #"
        guard lines.count >= 3, lines[0].hasPrefix(prefix),
              lines[1].hasPrefix("Category: Apps | Tier: "),
              lines[2].hasPrefix("Issue: https://"),
              let divider = lines[0].range(of: ": "),
              let number = UInt64(lines[0].dropFirst(prefix.count).prefix(upTo: divider.lowerBound)),
              number > 0 else { return nil }
        let title = lines[0][divider.upperBound...].trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty else { return nil }
        self.number = number
        self.title = title
        self.brief = brief
    }
}

struct MissionBuild: Codable, Identifiable {
    enum Stage: String, Codable {
        case queued, building, ready, installing, installed, failed

        var label: String {
            switch self {
            case .queued: return "Queued"
            case .building: return "Creating app…"
            case .ready: return "Ready · waiting for phone"
            case .installing: return "Installing app…"
            case .installed: return "Installed"
            case .failed: return "Needs attention"
            }
        }
    }

    struct Artifact: Codable {
        let name: String
        let title: String
    }

    let id: UInt64
    let title: String
    let brief: String
    let created: Date
    var stage: Stage = .queued
    var detail = ""
    var artifact: Artifact?
    // Optional, and no new stage words: an older Violet Agent reads the whole history or none of it.
    /// Which try this is: retrying or asking again starts the next one. Nothing reported for an earlier try counts.
    var attempt: Int?
    /// The person ended it. Its stage is `failed`, which older apps and phones also understand.
    var stopped: Bool?
    /// When it reached its stage.
    var since: Date?

    init(_ mission: AppMission) {
        id = mission.number
        title = mission.title
        brief = mission.brief
        created = Date()
    }

    var live: Bool { stage != .installed && stage != .failed }
    var tries: Int { attempt ?? 1 }
    /// Once the phone has the app's bytes it installs them, so only an earlier stage can be stopped.
    var canStop: Bool { live && stage != .installing }

    // Stored dates need to survive a restart, including the order of pending deliveries.
    // Every stored field must be listed: one that is not is dropped without an error.
    private enum CodingKeys: String, CodingKey {
        case id, title, brief, created, stage, detail, artifact, attempt, stopped, since
    }
}

struct MissionBuildStore {
    let directory: URL

    /// A build that makes no sense does not cost the others: `damaged` says that there was one.
    func load() throws -> (jobs: [MissionBuild], damaged: Bool) {
        guard FileManager.default.fileExists(atPath: index.path) else { return ([], false) }
        let rows = try JSONDecoder().decode([Row].self, from: Data(contentsOf: index))
        let jobs = rows.compactMap(\.job)
        return (jobs, jobs.count < rows.count)
    }

    private struct Row: Decodable {
        let job: MissionBuild?
        init(from decoder: Decoder) throws { job = try? MissionBuild(from: decoder) }
    }

    /// Keeps a copy of a history that makes no sense, in part or as a whole. The next `save` takes its place; until
    /// one succeeds the original is still there to be read again.
    func setAside() throws {
        try FileManager.default.linkItem(at: index, to: directory.appendingPathComponent("jobs-unreadable-\(UUID().uuidString.prefix(8)).json"))
    }

    func save(_ jobs: [MissionBuild]) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(jobs).write(to: index, options: .atomic)
    }

    func saveArtifact(_ data: Data, for job: UInt64) throws {
        try data.write(to: artifact(for: job), options: .atomic)
    }

    func artifact(for job: UInt64) -> URL {
        directory.appendingPathComponent("\(job).app-package")
    }

    private var index: URL { directory.appendingPathComponent("jobs.json") }
}

/// What happens to a phone's builds, without the workers that do it. Memory always holds what happened, also when
/// the disk could not take it: the screens and the phone are told from here, and AgentModel saves it again later.
struct MissionBook {
    var jobs: [MissionBuild] = []

    enum Submission { case new, again, running, finished }

    func job(_ id: UInt64) -> MissionBuild? { jobs.first { $0.id == id } }
    var nextQueued: MissionBuild? { jobs.first { $0.stage == .queued } }
    var nextReady: MissionBuild? { jobs.first { $0.stage == .ready } }

    @discardableResult
    mutating func change(_ id: UInt64, _ edit: (inout MissionBuild) -> Void) -> Bool {
        guard let i = jobs.firstIndex(where: { $0.id == id }) else { return false }
        let before = jobs[i].stage
        edit(&jobs[i])
        if jobs[i].stage != before { jobs[i].since = Date() }
        return true
    }

    /// Violet Agent was closed, or ended, in the middle: a checked app is delivered, an unfinished one can be retried.
    mutating func restore() {
        for job in jobs where job.stage == .building || job.stage == .installing { interrupt(job.id) }
    }

    /// The worker ended for a reason that is not the build's own. One still waiting for its turn goes on waiting.
    mutating func interrupt(_ id: UInt64) {
        guard let stage = job(id)?.stage, stage == .building || stage == .installing else { return }
        change(id) {
            $0.stage = $0.artifact == nil ? .failed : .ready
            $0.detail = $0.artifact == nil ? "Build interrupted. Try again when ready." : ""
        }
    }

    /// The history could be read after all: it comes before what was asked for (and refused) meanwhile.
    mutating func recover(_ saved: [MissionBuild]) {
        jobs = saved + jobs.filter { new in !saved.contains { $0.id == new.id } }
        restore()
    }

    /// The same phone was paired again. What an earlier pairing left unfinished is not started or installed by
    /// itself: its owner can.
    mutating func retire() {
        for job in jobs where job.live {
            change(job.id) {
                $0.stage = .failed
                $0.detail = "This phone was paired again before the app was installed."
            }
        }
    }

    /// Asked for on the phone. A mission it already has in hand goes on; one that ended is built again, unless the
    /// phone cannot tell a new request from a repeated message (`canRepeat`).
    mutating func submit(_ mission: AppMission, canRepeat: Bool) -> Submission {
        guard let old = job(mission.number) else {
            jobs.append(MissionBuild(mission))
            return .new
        }
        if old.live { return .running }
        guard canRepeat else { return .finished }
        var next = MissionBuild(mission)
        next.attempt = old.tries + 1
        // It takes its place behind what is already waiting, and stands in the conversation where it was asked for.
        jobs.removeAll { $0.id == old.id }
        jobs.append(next)
        return .again
    }

    /// It could not start. It still stands where it was asked for, with the reason and a retry.
    mutating func refuse(_ id: UInt64, _ why: String) {
        change(id) {
            $0.stage = .failed
            $0.detail = why
        }
    }

    /// Try again on the Mac: an app that was built is only sent again.
    @discardableResult
    mutating func retry(_ id: UInt64) -> Bool {
        guard job(id)?.stage == .failed else { return false }
        return change(id) {
            $0.stage = $0.artifact == nil ? .queued : .ready
            $0.detail = ""
            $0.stopped = nil
            $0.attempt = $0.tries + 1
            $0.since = Date()
        }
    }

    /// Stop this one build and no other. What was already built is kept, for "install again".
    @discardableResult
    mutating func stop(_ id: UInt64) -> Bool {
        guard job(id)?.canStop == true else { return false }
        return change(id) {
            $0.stage = .failed
            $0.stopped = true
            $0.detail = "You stopped this build."
        }
    }

    /// The builder is done: what it saved for delivery decides, not what it said. A job stopped meanwhile stays stopped.
    mutating func finish(_ id: UInt64, reply: String) {
        guard let job = job(id), job.live else { return }
        change(id) {
            if $0.artifact != nil {
                $0.stage = .ready
                $0.detail = ""
            } else {
                $0.stage = .failed
                $0.detail = "The builder didn’t save an app for delivery." + (reply.isEmpty ? "" : " " + reply.prefix(360))
            }
        }
    }

    /// The phone's own answer about a delivery of this try. It can come late, after Violet Agent had given up on it:
    /// installed is then still installed. One for an earlier try says nothing about this one.
    @discardableResult
    mutating func installed(_ id: UInt64, attempt: Int) -> Bool {
        guard let job = job(id), job.tries == attempt, job.stopped != true, job.stage != .installed,
              job.artifact != nil else { return false }
        return change(id) {
            $0.stage = .installed
            $0.detail = ""
        }
    }

    // MARK: what the phone is told

    /// The whole state: every build still going on, in their order, and the latest outcomes.
    func snapshot(outcomes: Int = 12) -> [[String: Any]] {
        let ended = jobs.filter { !$0.live }.sorted { ($0.since ?? $0.created) < ($1.since ?? $1.created) }
        return (ended.suffix(outcomes) + jobs.filter(\.live)).map(Self.wire)
    }

    /// The one live build furthest along: what a phone with room for one build should show.
    var foremost: MissionBuild? {
        let order: [MissionBuild.Stage] = [.installing, .building, .ready, .queued]
        return order.lazy.compactMap { stage in jobs.first { $0.stage == stage } }.first
    }

    /// For a phone that keeps only the last message it was sent: outcomes first, and the live build it should show
    /// last. With none, an installed one is last: such a phone keeps showing a failure it hears about last.
    func messages(after changed: UInt64? = nil) -> [[String: Any]] {
        let told: [MissionBuild]
        if let changed { told = jobs.filter { $0.id == changed } }
        else {
            let ended = jobs.filter { !$0.live }.suffix(12)
            told = ended.filter { $0.stage == .failed } + ended.filter { $0.stage == .installed } + jobs.filter(\.live)
        }
        let last = foremost
        return (told.filter { $0.id != last?.id } + [last].compactMap { $0 }).map { job in
            var message = Self.wire(job)
            message["t"] = "mission_build"
            message["number"] = message.removeValue(forKey: "id")
            return message
        }
    }

    private static func wire(_ job: MissionBuild) -> [String: Any] {
        var row: [String: Any] = ["id": job.id, "title": String(job.title.prefix(80)), "stage": job.stage.rawValue]
        if job.stopped == true { row["stopped"] = true }
        return row
    }
}

/// Keeps one phone's picture of the builds the same as the Mac's. A record can be lost while the connection stays up,
/// so the phone answers with the number it has, and the whole state is sent again until it does.
struct MissionSync {
    /// Grows for as long as Violet Agent runs, so a message from before a reconnection never counts as newer.
    private(set) var sequence = 0
    private(set) var confirmed = 0
    private var sent = Date.distantPast
    private var resent = false

    mutating func next(at now: Date) -> Int {
        sequence += 1
        sent = now
        resent = false
        return sequence
    }

    mutating func confirm(_ number: Int) {
        if number <= sequence { confirmed = max(confirmed, number) }
    }

    /// Whether the latest state should go again now: after 5 s, then every 30 s while the phone stays connected.
    mutating func again(at now: Date) -> Bool {
        guard confirmed < sequence, now.timeIntervalSince(sent) >= (resent ? 30 : 5) else { return false }
        sent = now
        resent = true
        return true
    }
}

/// A phone says what it is once, when it connects. Nothing is told to it or installed before that, so when it was lost
/// on the way it is asked for again.
struct HelloWatch {
    private var due = Date.distantFuture
    private var first = true

    mutating func connected(at now: Date) {
        due = now + 5
        first = true
    }
    /// Whether it is this connection's first: one that was only slow comes again, as the answer to the question.
    @discardableResult mutating func heard() -> Bool {
        defer { first = false }
        due = .distantFuture
        return first
    }

    /// Whether to ask now: after 5 s, then every 10. A phone that does not know the question ignores it.
    mutating func ask(at now: Date) -> Bool {
        guard now >= due else { return false }
        due = now + 10
        return true
    }
}

/// The names of the build cards. Every phone's builds share one conversation, so a card's name carries its phone, and
/// a button finds its build by asking for this name again, never by taking it apart or by a title.
enum BuildCardID {
    static func mission(_ phone: String, _ number: UInt64) -> String { "mission-\(phone)-\(number)" }
    static func task(_ phone: String, _ number: Int) -> String { "task-\(phone)-\(number)" }
}
