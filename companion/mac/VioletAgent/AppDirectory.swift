// Discover public VioletOS projects, verify their releases, then apply the Mac catalog selection.
import Combine
import Foundation

struct DirectoryRelease: Equatable, Codable, Sendable {
    var name: String
    var url: URL
    var size: Int
    var architecture: String
    // A replacement upload can keep the same URL, tag and byte count.
    var assetID: Int64? = nil
    var modified: String? = nil
    var published: String? = nil
}

/// One app in the directory: shared on GitHub, or one Violet comes with.
struct DirectoryApp: Identifiable, Equatable, Codable, Sendable {
    enum Kind: String, Codable, Sendable { case games, tools, media }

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
    var release: DirectoryRelease? = nil

    // Only signed bundle resources are eligible for local installation.
    var bundledGame: URL? {
        guard !builtIn, owner == "Leanderlorenzo", kind == .games else { return nil }
        switch (repo, package) {
        case ("Leanderlorenzo/Dead-West-Violet-OS", "dead-west"), ("Leanderlorenzo/Violet-Apps", "roadkill"):
            return Bundle.main.url(forResource: package, withExtension: "elf", subdirectory: "MacGames")
        default: return nil
        }
    }
    var isMacGame: Bool { repo == "Leanderlorenzo/Violet-Apps" && release == nil && !builtIn && bundledGame == nil }
    var id: String { if repo == "Leanderlorenzo/Violet-Apps" { return "mac-game:" + package }; return builtIn ? "builtin:" + package : repo.lowercased() }
    var maker: String { builtIn ? "Violet" : owner }
    var page: URL? { builtIn ? nil : URL(string: "https://github.com/" + repo) }
}

enum AppDirectory {
    static let search = URL(string: "https://api.github.com/search/repositories?q=topic:violetos&sort=stars&order=desc&per_page=100")!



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

    /// The publisher scopes repositories to a device; the installed package keeps its original name.
    static func unscopedRepositoryName(_ name: String) -> String {
        guard let separator = name.lastIndex(of: "-") else { return name }
        let prefix = name[..<separator], suffix = name[name.index(after: separator)...]
        guard !prefix.isEmpty, prefix.utf8.count <= 12, (12...64).contains(suffix.utf8.count),
              suffix.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) || (65...70).contains($0) }) else { return name }
        return String(prefix)
    }

    /// The app's name on the phone: 1 to 12 of a-z, 0-9, - and _, never one the system keeps.
    static func derivePackage(fullName: String, repoName: String) -> String? {
        let repo = unscopedRepositoryName(repoName).lowercased()
        let byFullName = ["leanderlorenzo/dead-west-violet-os": "dead-west",
                          "leanderlorenzo/violetos-mulholland-drive": "mulholland",
                          "ladybirdbrowser/ladybird": "ladybird", "nskpaun/skybreak-arena": "skybreak", "nskpaun/violet-app-store": "violet-repos"]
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
        var rest = Substring(unscopedRepositoryName(repoName))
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

    /// Published native AArch64 executables and standalone Violet Python programs are installable.
    static func releaseAsset(_ data: Data, for app: DirectoryApp) throws -> DirectoryRelease? {
        guard let releases = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { throw Malformed() }
        for release in releases.sorted(by: { ($0["published_at"] as? String ?? "") > ($1["published_at"] as? String ?? "") }) {
            guard release["draft"] as? Bool == false, release["prerelease"] as? Bool == false,
                  release["published_at"] as? String != nil,
                  let assets = release["assets"] as? [[String: Any]] else { continue }
            for asset in assets {
                guard let name = asset["name"] as? String, let rawURL = asset["browser_download_url"] as? String,
                      let size = asset["size"] as? Int, size > 0, size <= 32 * 1024 * 1024,
                      let url = URL(string: rawURL), url.scheme == "https", url.host == "github.com",
                      url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
                      url.path.hasPrefix("/" + app.repo + "/releases/download/") else { continue }
                let selected = DirectoryRelease(name: name, url: url, size: size, architecture: name.lowercased().hasSuffix(".py") ? "python" : "aarch64",
                    assetID: asset["id"] as? Int64, modified: asset["updated_at"] as? String,
                    published: release["published_at"] as? String)
                if isCompatibleRelease(selected, repo: app.repo, package: app.package) { return selected }
            }
        }
        return nil
    }

    static func isCompatibleRelease(_ release: DirectoryRelease, repo: String, package: String) -> Bool {
        let url = release.url
        guard ["aarch64", "python"].contains(release.architecture), release.size > 0, release.size <= 32 * 1024 * 1024,
              normalizeRepo(repo) == repo, url.scheme == "https", url.host == "github.com",
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.lastPathComponent == release.name,
              url.path.hasPrefix("/" + repo + "/releases/download/") else { return false }
        // These v2 apps stream from a companion Mac. Keep Preview on the standalone builds.
        switch repo.lowercased() {
        case "leanderlorenzo/violetos-mulholland-drive":
            // The truncated mulholland-d package is a streaming client. Reserve
            // the gallery slot for the standalone build, independent of tag.
            guard package == "mulholland", release.name == "mulholland-aarch64.elf",
                  url.lastPathComponent == release.name else { return false }
        case "leanderlorenzo/violetos-synth", "leanderlorenzo/violetos-scanner":
            guard url.path != "/\(repo)/releases/download/v2.0.0/\(package)-aarch64.elf",
                  release.name == package + "-aarch64.elf", url.lastPathComponent == release.name else { return false }
        default: break
        }
        let lower = release.name.lowercased()
        if release.architecture == "python" {
            return lower == package.lowercased() + "-violet.py" && release.size <= 8 * 1024 * 1024
        }
        guard lower.hasSuffix(".elf") else { return false }
        let stem = String(lower.dropLast(4))
        let tokens = stem.split(whereSeparator: { $0 == "-" || $0 == "." || $0 == "_" }).map(String.init)
        return (stem.hasPrefix(package.lowercased() + "-") || stem.hasPrefix(package.lowercased() + "."))
            && (tokens.contains("aarch64") || tokens.contains("arm64"))
            && !tokens.contains(where: { ["armv7", "arm32", "armhf", "aarch32", "x86", "amd64", "emu", "debug", "simulator"].contains($0) })
            && !lower.contains("x86_64") && !lower.contains("emu-fast")
    }

    // MARK: what the page shows

    /// The shared apps that are not ones Violet comes with, split by whether they are games: games have their
    /// own page and never stand on the Apps page.
    private static func shared(_ shared: [DirectoryApp], builtIn: [DirectoryApp], games: Bool) -> [DirectoryApp] {
        let own = Set(builtIn.map(\.package))
        return shared.filter { !own.contains($0.package) && ($0.kind == .games) == games }
    }

    /// The app at the top of a page: the first shared one the page has pictures of, else the first shared one.
    /// It stays there whatever kind is shown, so the page below it never jumps.
    static func featured(shared: [DirectoryApp], builtIn: [DirectoryApp], games: Bool = false, pictured: (DirectoryApp) -> Bool) -> DirectoryApp? {
        let apps = Self.shared(shared, builtIn: builtIn, games: games)
        return apps.first(where: pictured) ?? apps.first
    }

    /// The Apps page's list: shared apps in GitHub's order, then the built-in ones, without
    /// the featured app, and without games. A shared app that Violet already comes with is shown once, as built in.
    static func listing(shared: [DirectoryApp], builtIn: [DirectoryApp],
                        featured: DirectoryApp? = nil) -> [DirectoryApp] {
        let apps = Self.shared(shared, builtIn: builtIn, games: false)
            .filter { $0.id != featured?.id } + builtIn.filter { $0.kind != .games }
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

/// The bundled list is the default. A local review file can override it without changing the shared cache.
struct DirectorySelection: Codable {
    struct Entry: Codable {
        var title: String; var package: String; var kind: DirectoryApp.Kind
        var owner: String? = nil
        var artwork: String? = nil
        var repository: String? = nil
        func matches(_ app: DirectoryApp) -> Bool {
            if let repository, repository.lowercased() != app.repo.lowercased() { return false }
            if let owner {
                return !app.builtIn && owner.lowercased() == app.owner.lowercased()
                    && package == app.package
            }
            return DirectorySelection.key(app.package) == DirectorySelection.key(package)
                || DirectorySelection.key(app.title) == DirectorySelection.key(title)
        }
    }
    var entries: [Entry]
    var builtIns: [Entry]? = nil
    static let systemPackages: Set<String> = ["home", "agent", "myviolet", "music", "recorder", "compass", "calculator", "notes", "maps", "health", "chess", "arcade", "ladybird", "pixels", "store", "missions", "settings"]
    func applyBuiltIns(_ defaults: [DirectoryApp]) -> [DirectoryApp] {
        guard let builtIns else { return defaults }
        return builtIns.compactMap { entry in
            guard var app = defaults.first(where: { $0.package == entry.package }) else { return nil }
            app.title = entry.title
            app.kind = entry.kind
            return app
        }
    }
    static func key(_ value: String) -> String { value.lowercased().replacingOccurrences(of: "&", with: "and").filter { $0.isLetter || $0.isNumber } }
    func apply(_ apps: [DirectoryApp]) -> [DirectoryApp] {
        entries.compactMap { entry in
            if builtIns != nil && Self.systemPackages.contains(entry.package) { return nil }
            if entry.owner == "Leanderlorenzo", entry.kind == .games,
               ["madmax", "roadkill"].contains(entry.package) {
                let repo = "Leanderlorenzo/Violet-Apps"
                if let native = apps.first(where: { entry.matches($0) && $0.release != nil }) {
                    var result = native
                    result.title = entry.title
                    result.kind = entry.kind
                    return result
                }
                if entry.package == "madmax" {
                    let name = "madmax-aarch64.elf"
                    let url = URL(string: "https://github.com/Leanderlorenzo/Violet-Apps/releases/download/madmax-native-preview.1/madmax-aarch64.elf")!
                    return DirectoryApp(repo: repo, owner: "Leanderlorenzo", package: entry.package, title: entry.title,
                        blurb: "Native driving preview with five-car pursuits. Audio and some game modes are still in development.",
                        kind: .games, updated: nil, release: DirectoryRelease(name: name, url: url, size: 9642768, architecture: "aarch64"))
                }
                if entry.package == "roadkill" {
                    let game = DirectoryApp(repo: repo, owner: "Leanderlorenzo", package: entry.package, title: entry.title,
                        blurb: "Standalone Preview edition. Audio is still in development.", kind: .games, updated: nil)
                    if game.bundledGame != nil { return game }
                }
            }
            guard var app = apps.first(where: {
                entry.matches($0)
            }), app.release != nil,
                  builtIns == nil || !Self.systemPackages.contains(app.package) else { return nil }
            app.title = entry.title
            app.kind = entry.kind
            return app
        }
    }
    static func load(beside cache: URL?, bundled: URL? = Bundle.main.url(forResource: "catalog-selection", withExtension: "json")) -> DirectorySelection? {
        let local = cache?.deletingLastPathComponent().appendingPathComponent("catalog-selection.json")
        for url in [local, bundled].compactMap({ $0 }) {
            if let data = try? Data(contentsOf: url),
               let selection = try? JSONDecoder().decode(Self.self, from: data) {
                return selection
            }
        }
        return nil
    }
}

/// Hosted public metadata. Assets are still downloaded and validated through DirectoryInstall.
enum HostedDirectory {
    static let endpoint = URL(string: "https://tellviolet.com/catalog/v1.json")!
    static let maximumBytes = 4 * 1024 * 1024
    struct Snapshot { let generatedAt: Date; let apps: [DirectoryApp] }

    static func parse(_ data: Data, now: Date = Date(), allowOld: Bool = false) throws -> Snapshot {
        guard data.count <= maximumBytes,
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              root["version"] as? Int == 1,
              let stamp = root["generatedAt"] as? String,
              let items = root["items"] as? [[String: Any]], items.count <= 1000 else { throw AppDirectory.Malformed() }
        let dates = ISO8601DateFormatter()
        dates.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let generated = dates.date(from: stamp) ?? ISO8601DateFormatter().date(from: stamp)
        guard let generated, generated.timeIntervalSince(now) <= 300,
              allowOld || now.timeIntervalSince(generated) <= 86400 else { throw AppDirectory.Malformed() }
        var eligible: [DirectoryApp] = []
        var seen = Set<String>()
        for item in items {
            guard let isPrivate = item["private"] as? Bool,
                  let topics = item["topics"] as? [String],
                  let rawRepo = item["full_name"] as? String,
                  let releases = item["releases"] as? [[String: Any]] else { throw AppDirectory.Malformed() }
            guard !isPrivate, topics.contains("violetos"),
                  AppDirectory.normalizeRepo(rawRepo) == rawRepo else { continue }
            let repoData = try JSONSerialization.data(withJSONObject: ["items": [item]])
            guard let base = try AppDirectory.parseSearch(repoData).first else { continue }
            let data = try JSONSerialization.data(withJSONObject: releases)
            // Shared collections publish a separate native asset for each package.
            let packages = rawRepo == "Leanderlorenzo/Violet-Apps" ? ["madmax", "roadkill"] : [base.package]
            for package in packages {
                var app = base
                app.package = package
                guard seen.insert(app.id).inserted else { continue }
                app.release = try AppDirectory.releaseAsset(data, for: app)
                if app.release != nil { eligible.append(app) }
            }
        }
        return Snapshot(generatedAt: generated, apps: eligible)
    }

    final class Transport: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    }

    static func request(session suppliedSession: URLSession? = nil) async throws -> Data {
        let session = suppliedSession ?? URLSession(configuration: .ephemeral, delegate: Transport(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        // This endpoint is public. Never attach the owner's GitHub credentials.
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              response.expectedContentLength <= maximumBytes else { throw AppDirectory.Malformed() }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maximumBytes else { throw AppDirectory.Malformed() }
            data.append(byte)
        }
        return data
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
    private let hosted: (() async throws -> Data)?
    private let fetch: () async throws -> Data
    private let fetchReleases: @Sendable (String) async throws -> Data
    private struct Checked: Codable { var checkedAt: Date; var release: DirectoryRelease? }
    private struct Cache: Codable { var version: Int; var apps: [DirectoryApp]; var checked: [String: Checked] }
    private var checked: [String: Checked] = [:]

    init(cache: URL?, fetch: @escaping () async throws -> Data = AppDirectoryStore.github,
         fetchReleases: @escaping @Sendable (String) async throws -> Data = { try await AppDirectoryStore.githubReleases($0) },
         hosted: (() async throws -> Data)? = nil,
         bundled: URL? = Bundle.main.url(forResource: "catalog-snapshot", withExtension: "json")) {
        self.cache = cache
        self.hosted = hosted
        self.fetch = fetch
        self.fetchReleases = fetchReleases
        var loadedCache = false
        // Old topic-only caches never establish that an app has a downloadable release.
        if let cache, let data = try? Data(contentsOf: cache),
           let saved = try? JSONDecoder().decode(Cache.self, from: data), saved.version == 3 {
            loadedCache = true
            checked = saved.checked
            let eligible = saved.apps.filter { app in
                guard let release = app.release, AppDirectory.isCompatibleRelease(release, repo: app.repo, package: app.package) else { return false }
                return saved.checked[app.id]?.release == release
            }
            apps = DirectorySelection.load(beside: cache)?.apply(eligible) ?? eligible
        }
        if !loadedCache, hosted != nil, let bundled, let data = try? Data(contentsOf: bundled),
           let snapshot = try? HostedDirectory.parse(data, allowOld: true) {
            apps = DirectorySelection.load(beside: cache)?.apply(snapshot.apps) ?? snapshot.apps
        }
    }

    private enum Lookup: Sendable {
        case checked(String, DirectoryRelease?)
        case unavailable
        case throttled
    }
    struct Throttled: Error {}

    func refreshWhileVisible() async {
        repeat {
            await refresh()
            do { try await Task.sleep(nanoseconds: 60_000_000_000) }
            catch { return }
        } while !Task.isCancelled
    }

    func refresh(force: Bool = false, now: Date = Date()) async {
        if status == .loading { return }
        if let hosted {
            // Persist the last good catalog. Even explicit retries respect one minute between attempts.
            if let fetched, now >= fetched, now.timeIntervalSince(fetched) < 60 { return }
            fetched = now
            status = .loading
            do {
                let snapshot = try HostedDirectory.parse(await hosted(), now: now)
                let eligible = snapshot.apps
                let selected = DirectorySelection.load(beside: cache)?.apply(eligible) ?? eligible
                let records = Dictionary(uniqueKeysWithValues: eligible.map { ($0.id, Checked(checkedAt: now, release: $0.release)) })
                if let cache {
                    let data = try JSONEncoder().encode(Cache(version: 3, apps: eligible, checked: records))
                    try FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try data.write(to: cache, options: .atomic)
                }
                checked = records
                apps = selected
                status = .idle
            } catch {
                status = .failed(apps.isEmpty ? "The catalog could not be loaded. Try again shortly."
                                             : "Showing the saved catalog. Updates are temporarily unavailable.")
            }
            return
        }
        if !force, let fetched, now.timeIntervalSince(fetched) < 600 { return }
        status = .loading
        do {
            let discovered = Array(try AppDirectory.parseSearch(try await fetch()).prefix(100))
            let selection = DirectorySelection.load(beside: cache)
            let candidates = discovered.filter { app in
                selection.map { selection in
                    selection.entries.contains { $0.matches(app) }
                } ?? true
            }
            let pending = candidates.filter { force || checked[$0.id].map { now.timeIntervalSince($0.checkedAt) >= 600 || now < $0.checkedAt } ?? true }
            // Prioritize new repositories. A bad response from one owner must
            // never discard other listings or count as evidence of no release.
            let queue = pending.filter { checked[$0.id] == nil } + pending.filter { checked[$0.id] != nil }
            var partial = false
            var throttled = false
            for start in stride(from: 0, to: queue.count, by: 4) {
                if throttled || Task.isCancelled { partial = true; break }
                let batch = queue[start..<min(start + 4, queue.count)]
                let fetchReleases = self.fetchReleases
                await withTaskGroup(of: Lookup.self) { group in
                    for app in batch {
                        group.addTask {
                            do {
                                let payload = try await fetchReleases(app.repo)
                                return .checked(app.id, try AppDirectory.releaseAsset(payload, for: app))
                            } catch is Throttled { return .throttled }
                            catch { return .unavailable }
                        }
                    }
                    for await result in group {
                        switch result {
                        case .checked(let id, let release): checked[id] = Checked(checkedAt: now, release: release)
                        case .unavailable: partial = true
                        case .throttled: partial = true; throttled = true
                        }
                    }
                }
            }
            let eligible = candidates.compactMap { candidate -> DirectoryApp? in
                guard let release = checked[candidate.id]?.release,
                      AppDirectory.isCompatibleRelease(release, repo: candidate.repo, package: candidate.package) else { return nil }
                var app = candidate
                app.release = release
                return app
            }
            apps = DirectorySelection.load(beside: cache)?.apply(eligible) ?? eligible
            let ids = Set(candidates.map(\.id))
            checked = checked.filter { ids.contains($0.key) }
            fetched = now
            status = partial ? .failed(throttled ? "GitHub’s request limit was reached. Some releases may be missing." : "Some releases couldn’t be checked.") : .idle
            if let cache, let data = try? JSONEncoder().encode(Cache(version: 3, apps: eligible, checked: checked)) {
                try? FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: cache, options: .atomic)
            }
        } catch {
            status = .failed(apps.isEmpty ? "The directory could not be loaded. Check the network and try again."
                                          : "Showing the last list. The directory could not be refreshed.")
        }
    }

    nonisolated static func github() async throws -> Data {
        try await request(AppDirectory.search)
    }

    nonisolated static func githubReleases(_ repo: String) async throws -> Data {
        guard AppDirectory.normalizeRepo(repo) == repo else { throw AppDirectory.Malformed() }
        return try await request(URL(string: "https://api.github.com/repos/" + repo + "/releases?per_page=10")!)
    }

    nonisolated private static func request(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("violet-agent", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, [403, 429].contains(http.statusCode) { throw Throttled() }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw AppDirectory.Malformed() }
        return data
    }
}

// Receipts belong to this Preview profile. Never mark a failed install as current.
struct CatalogReceipts {
    private let file: URL
    private var installed: [String: DirectoryRelease]
    init(directory: URL) {
        file = directory.appendingPathComponent("catalog-installs.json")
        installed = (try? JSONDecoder().decode([String: DirectoryRelease].self, from: Data(contentsOf: file))) ?? [:]
    }
    func offersUpdate(_ app: DirectoryApp) -> Bool {
        guard !app.builtIn, let next = app.release else { return false }
        guard let previous = installed[app.id] else { return true }
        // Never offer a bundled fallback over a newer live release.
        if let old = previous.published {
            guard let new = next.published, new >= old else { return false }
        }
        if previous.url == next.url, let old = previous.modified, let new = next.modified, new < old { return false }
        return previous != next
    }
    mutating func record(_ app: DirectoryApp) throws {
        guard !app.builtIn, let release = app.release else { return }
        var updated = installed
        updated[app.id] = release
        try JSONEncoder().encode(updated).write(to: file, options: .atomic)
        installed = updated
    }
}
