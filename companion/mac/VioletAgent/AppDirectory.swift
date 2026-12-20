// The directory: every app people have shared for Violet, as the phone's Store lists them (apps/open/store/src/
// github.rs): public GitHub repositories with the violetos topic, most starred first. The rules here (which
// repositories count, an app's package, title and kind) follow that file, so the Mac and the phone show one list.
import Combine
import Foundation

/// One app in the directory: shared on GitHub, or one Violet comes with.
struct DirectoryApp: Identifiable, Equatable, Codable {
    enum Kind: String, Codable { case games, tools, media }

    /// "owner/name" on GitHub; empty for a built-in app
    var repo: String
    /// who made it: the repository's owner
    var owner: String
    /// its name on the phone
    var package: String
    var title: String
    /// one line about it, in its maker's words
    var blurb: String
    var kind: Kind
    /// when its maker last changed it
    var updated: Date?
    var builtIn = false
    /// a built-in app's mark (an SF Symbol)
    var symbol: String?

    var id: String { builtIn ? "builtin:" + package : repo.lowercased() }
    var maker: String { builtIn ? "Violet" : owner }
    var page: URL? { builtIn ? nil : URL(string: "https://github.com/" + repo) }
}

enum AppDirectory {
    static let search = URL(string: "https://api.github.com/search/repositories?q=topic:violetos&sort=stars&order=desc&per_page=100")!

    enum Category: String, CaseIterable, Identifiable {
        case all, tools, media, builtIn
        var id: String { rawValue }
        var name: String {
            switch self {
            case .all: return "All"
            case .tools: return "Tools"
            case .media: return "Media"
            case .builtIn: return "Built in"
            }
        }
    }

    // MARK: the phone Store's naming rules

    /// "owner/repo" from that or from its GitHub address; nil for anything else.
    static func normalizeRepo(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespaces)
        var cut = true
        while cut {
            cut = false
            for prefix in ["https://", "http://", "www.github.com/", "github.com/"] where s.lowercased().hasPrefix(prefix) {
                s = String(s.dropFirst(prefix.count))
                cut = true
            }
        }
        s = trim(s, "/")
        if s.hasSuffix(".git") { s = String(s.dropLast(4)) }
        s = trim(s, "/")
        let parts = s.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let sound: (String) -> Bool = { p in
            !p.isEmpty && p != "." && p != ".." && p.utf8.allSatisfy { isAlnum($0) || $0 == 0x2d || $0 == 0x2e || $0 == 0x5f }
        }
        guard parts.count == 2, sound(parts[0]), sound(parts[1]) else { return nil }
        return parts[0] + "/" + parts[1]
    }

    /// The app's name on the phone: 1 to 12 of a-z, 0-9, - and _, never one the system keeps.
    static func derivePackage(fullName: String, repoName: String) -> String? {
        let repo = repoName.lowercased()
        let byFullName = ["ladybirdbrowser/ladybird": "ladybird", "nskpaun/skybreak-arena": "skybreak", "nskpaun/violet-app-store": "violet-repos"]
        let byRepo = [
            "skybreak-arena": "skybreak", "violetos-moonlander": "moonlander", "violetos-hypernova": "hypernova",
            "violetos-orbit": "orbit", "violetos-stack": "stack", "violetos-bastion": "bastion",
            "violetos-violetcity": "violetcity", "violetos-obskura": "obskura", "violetos-meld": "meld",
            "violetos-afterglow": "afterglow", "violetos-kino": "kino", "violetos-locomo": "locomo",
            "violet-app-store": "app-store",
        ]
        if let known = byFullName[fullName.lowercased()] ?? byRepo[repo] { return known }
        var rest = Substring(repo)
        if rest.hasPrefix("violetos-") { rest = rest.dropFirst(9) } else if rest.hasPrefix("violet-") { rest = rest.dropFirst(7) }
        var slug = ""
        for b in rest.utf8 {
            if (0x61...0x7a).contains(b) || (0x30...0x39).contains(b) || b == 0x2d || b == 0x5f {
                slug.append(Character(UnicodeScalar(b)))
            } else if b == 0x2e || b == 0x20, !slug.hasSuffix("-"), !slug.isEmpty {
                slug.append("-")
            }
            if slug.utf8.count == 12 { break }
        }
        let trimmed = slug.trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
        guard !trimmed.isEmpty, trimmed.utf8.count <= 12, !["python", "agent", "home", "store", "settings"].contains(trimmed) else { return nil }
        return trimmed
    }

    static func deriveTitle(repoName: String, package: String) -> String {
        switch package {
        case "moonlander": return "Moon Lander"
        case "violetcity": return "Violet City"
        case "wifispeed": return "WifiSpeed"
        case "app-store", "violet-repos": return "Violet App Store"
        case "pixelstudio": return "Pixel Studio"
        default: break
        }
        var rest = Substring(repoName)
        for prefix in ["violetos-", "violetOS-", "violet-"] where rest.hasPrefix(prefix) {
            rest = rest.dropFirst(prefix.count)
            break
        }
        let words = rest.split(whereSeparator: { $0 == "-" || $0 == "_" }).map { $0.prefix(1).uppercased() + $0.dropFirst() }
        let joined = words.isEmpty ? package : words.joined(separator: " ")
        let clean = String(String.UnicodeScalarView(joined.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }))
            .trimmingCharacters(in: .whitespaces)
        return String((clean.isEmpty ? package : clean).prefix(23))
    }

    static func classify(repoName: String, package: String, blurb: String, topics: [String]) -> DirectoryApp.Kind {
        let hay = [repoName, package, blurb, topics.joined(separator: " ")].joined(separator: " ").lowercased()
        let games = ["hypernova", "moonlander", "skybreak", "violetcity", "orbit", "stack", "bastion", "meld", "chess",
                     "arena", "shooter", "arcade", "game", "lander", "puzzle", "marble", "race", "circuit"]
        if games.contains(where: { hay.contains($0) }) { return .games }
        let media = ["afterglow", "kino", "locomo", "obskura", "camera", "video", "cinema", "movie", "music", "audio",
                     "player", "hls", "stream", "photo", "sketch", "paint", "draw"]
        if media.contains(where: { hay.contains($0) }) { return .media }
        return .tools
    }

    struct Malformed: LocalizedError {
        var errorDescription: String? { "GitHub's answer could not be read." }
    }

    /// The apps in GitHub's answer to `search`, in its order. A repository whose names disagree, or that has no
    /// valid name on the phone, is left out, as the phone's Store leaves it out.
    static func parseSearch(_ data: Data) throws -> [DirectoryApp] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = root["items"] as? [Any] else { throw Malformed() }
        let dates = ISO8601DateFormatter()
        var seen = Set<String>()
        var out: [DirectoryApp] = []
        for case let item as [String: Any] in items {
            guard let full = item["full_name"] as? String, normalizeRepo(full) == full else { continue }
            let parts = full.split(separator: "/").map(String.init)
            let owner = parts[0], name = parts[1]
            if let field = item["name"] {
                guard let s = field as? String, s.lowercased() == name.lowercased() else { continue }
            }
            if let field = item["owner"] {
                guard let login = (field as? [String: Any])?["login"] as? String, login.lowercased() == owner.lowercased() else { continue }
            }
            guard let package = derivePackage(fullName: full, repoName: name) else { continue }
            let blurb = (item["description"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let topics = (item["topics"] as? [Any] ?? []).compactMap { $0 as? String }
            let app = DirectoryApp(repo: full, owner: owner, package: package,
                                   title: deriveTitle(repoName: name, package: package), blurb: blurb,
                                   kind: classify(repoName: name, package: package, blurb: blurb, topics: topics),
                                   updated: (item["pushed_at"] as? String).flatMap { dates.date(from: $0) })
            if seen.insert(app.id).inserted { out.append(app) }
        }
        return out
    }

    // MARK: what the page shows

    /// The shared apps that are not ones Violet comes with, split by whether they are games: games have their
    /// own page and never stand on the Apps page.
    private static func shared(_ shared: [DirectoryApp], builtIn: [DirectoryApp], games: Bool) -> [DirectoryApp] {
        let own = Set(builtIn.map(\.package))
        return shared.filter { !own.contains($0.package) && ($0.kind == .games) == games }
    }

    /// The app at the top of a page: the first shared one the page has pictures of, else the first shared one.
    /// It stays there whatever kind is shown or searched for, so the page below it never jumps.
    static func featured(shared: [DirectoryApp], builtIn: [DirectoryApp], games: Bool = false, pictured: (DirectoryApp) -> Bool) -> DirectoryApp? {
        let apps = Self.shared(shared, builtIn: builtIn, games: games)
        return apps.first(where: pictured) ?? apps.first
    }

    /// The Apps page's list for a kind and a search: shared apps in GitHub's order, then the built-in ones, without
    /// the featured app unless searching, and without games. A shared app that Violet already comes with is shown once, as built in.
    static func listing(shared: [DirectoryApp], builtIn: [DirectoryApp], category: Category, query: String,
                        featured: DirectoryApp? = nil) -> [DirectoryApp] {
        let words = query.lowercased().split(whereSeparator: { $0.isWhitespace })
        var apps = Self.shared(shared, builtIn: builtIn, games: false)
            .filter { !words.isEmpty || $0.id != featured?.id } + builtIn.filter { $0.kind != .games }
        switch category {
        case .all: break
        case .tools: apps.removeAll { $0.kind != .tools }
        case .media: apps.removeAll { $0.kind != .media }
        case .builtIn: apps.removeAll { !$0.builtIn }
        }
        if !words.isEmpty {
            apps.removeAll { app in
                let hay = [app.title, app.maker, app.blurb, app.package].joined(separator: " ").lowercased()
                return !words.allSatisfy { hay.contains($0) }
            }
        }
        return apps
    }

    /// The Games page's wall: every shared game but the one at the top, those the page has pictures of first, then
    /// the built-in games.
    static func games(shared: [DirectoryApp], builtIn: [DirectoryApp], featured: DirectoryApp? = nil,
                      pictured: (DirectoryApp) -> Bool) -> [DirectoryApp] {
        let all = Self.shared(shared, builtIn: builtIn, games: true).filter { $0.id != featured?.id } + builtIn.filter { $0.kind == .games }
        return all.filter(pictured) + all.filter { !pictured($0) }
    }

    /// A game's kind in a word or two, from what its maker says of it: "Puzzle", "Tower defence".
    static func genre(for app: DirectoryApp) -> String {
        let hay = [app.repo, app.package, app.blurb].joined(separator: " ").lowercased()
        let genres: [(String, [String])] = [
            ("Tower defence", ["tower defense", "tower defence"]), ("City builder", ["city builder", "violetcity"]),
            ("Shooter", ["shooter", "bullet-hell", "bullet hell", "arena"]), ("Puzzle", ["puzzle", "merge"]),
            ("Racing", ["racing", "race", "marble"]), ("Board game", ["chess", "board"]),
            ("Lander", ["lander", "lunar", "descent"]), ("Golf", ["golf"]), ("Stacking", ["stack"]),
        ]
        if let found = genres.first(where: { $0.1.contains(where: { hay.contains($0) }) }) { return found.0 }
        return app.builtIn ? "Built in" : "Arcade"
    }

    /// The one line under an app's name on the page: what its maker says of it, else its kind.
    static func line(for app: DirectoryApp) -> String {
        if app.builtIn { return "Built in" }
        // every app here is for VioletOS: the page does not say so on each one
        var words = app.blurb.trimmingCharacters(in: .whitespaces)
        if words.hasSuffix(".") && !words.dropLast().contains(".") { words.removeLast() }
        for tail in [" for VioletOS", " for Violet"] where words.lowercased().hasSuffix(tail.lowercased()) {
            words.removeLast(tail.count)
        }
        return words.isEmpty ? kindName(app.kind) : words
    }

    static func kindName(_ kind: DirectoryApp.Kind) -> String {
        kind == .games ? "Games" : kind == .media ? "Media" : "Tools"
    }

    /// What Get puts in the message box: the request the agent already knows how to carry out (get_github_app).
    static func installRequest(for app: DirectoryApp) -> String {
        "Install \(app.title) from GitHub (\(app.repo))"
    }

    /// "Tools · Updated December 12"
    static func detail(for app: DirectoryApp, now: Date = Date(), calendar: Calendar = .current) -> String {
        let kind = kindName(app.kind)
        guard let updated = app.updated else { return kind }
        let f = DateFormatter()
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = calendar.isDate(updated, equalTo: now, toGranularity: .year) ? "MMMM d" : "MMMM d, yyyy"
        return kind + " · Updated " + f.string(from: updated)
    }

    private static func isAlnum(_ b: UInt8) -> Bool {
        (0x30...0x39).contains(b) || (0x41...0x5a).contains(b) || (0x61...0x7a).contains(b)
    }

    private static func trim(_ s: String, _ c: Character) -> String {
        var sub = Substring(s)
        while sub.first == c { sub = sub.dropFirst() }
        while sub.last == c { sub = sub.dropLast() }
        return String(sub)
    }
}

/// The directory as the page reads it: the last list that was fetched (kept on disk, so the page is never empty
/// off the network) and whether a newer one is on its way.
@MainActor
final class AppDirectoryStore: ObservableObject {
    enum Status: Equatable { case idle, loading, failed(String) }

    @Published private(set) var apps: [DirectoryApp] = []
    @Published private(set) var status: Status = .idle
    private var fetched: Date?
    private let cache: URL?
    private let fetch: () async throws -> Data

    /// `cache`: where the last list is kept. `fetch`: GitHub's answer to `AppDirectory.search`.
    init(cache: URL?, fetch: @escaping () async throws -> Data = AppDirectoryStore.github) {
        self.cache = cache
        self.fetch = fetch
        if let cache, let data = try? Data(contentsOf: cache), let saved = try? JSONDecoder().decode([DirectoryApp].self, from: data) {
            apps = saved.map { app in
                var app = app
                if app.repo.lowercased() == "nskpaun/violet-app-store" { app.package = "violet-repos" }
                if app.package == "pixelstudio" { app.title = "Pixel Studio" }
                return app
            }
        }
    }

    /// Fetches the list unless one came in the last ten minutes (`force` fetches anyway).
    func refresh(force: Bool = false, now: Date = Date()) async {
        if status == .loading { return }
        if !force, let fetched, now.timeIntervalSince(fetched) < 600 { return }
        status = .loading
        do {
            let found = try AppDirectory.parseSearch(try await fetch())
            apps = found
            fetched = now
            status = .idle
            if let cache, let data = try? JSONEncoder().encode(found) {
                try? FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: cache, options: .atomic)
            }
        } catch {
            status = .failed(apps.isEmpty ? "The directory could not be loaded. Check the network and try again."
                                          : "Showing the last list. The directory could not be refreshed.")
        }
    }

    nonisolated static func github() async throws -> Data {
        var request = URLRequest(url: AppDirectory.search, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("violet-agent", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw AppDirectory.Malformed() }
        return data
    }
}
