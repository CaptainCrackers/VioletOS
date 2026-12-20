import Foundation

@main
enum AppDirectoryHost {
    static func repo(_ full: String, _ description: String? = nil, topics: [String] = ["violetos"], pushed: String = "2026-12-12T09:30:00Z",
                     name: String? = nil, login: String? = nil) -> [String: Any] {
        let parts = full.split(separator: "/").map(String.init)
        var item: [String: Any] = ["full_name": full, "name": name ?? parts.last ?? "", "owner": ["login": login ?? parts.first ?? ""],
                                   "topics": topics, "pushed_at": pushed, "stargazers_count": 3]
        if let description { item["description"] = description }
        return item
    }

    static func search(_ items: [[String: Any]]) -> Data {
        try! JSONSerialization.data(withJSONObject: ["total_count": items.count, "items": items])
    }

    @MainActor static func main() async throws {
        // the phone Store's naming rules (apps/open/store/src/github.rs)
        precondition(AppDirectory.normalizeRepo("https://github.com/owner/repo.git/") == "owner/repo")
        precondition(AppDirectory.normalizeRepo("http://www.github.com/owner/repo.git") == "owner/repo")
        precondition(AppDirectory.normalizeRepo("owner/repo/extra") == nil)
        precondition(AppDirectory.normalizeRepo("owner/..") == nil)
        precondition(AppDirectory.derivePackage(fullName: "WonderDawg/violetos-kino", repoName: "violetos-kino") == "kino")
        precondition(AppDirectory.derivePackage(fullName: "a/violet-Tea.Timer", repoName: "violet-Tea.Timer") == "tea-timer")
        precondition(AppDirectory.derivePackage(fullName: "a/a-very-long-repository-name", repoName: "a-very-long-repository-name") == "a-very-long")
        precondition(AppDirectory.derivePackage(fullName: "a/violetos-settings", repoName: "violetos-settings") == nil)
        precondition(AppDirectory.derivePackage(fullName: "a/violet-store", repoName: "violet-store") == nil)
        precondition(AppDirectory.deriveTitle(repoName: "violetos-moonlander", package: "moonlander") == "Moon Lander")
        precondition(AppDirectory.deriveTitle(repoName: "violetos-tea_timer", package: "tea_timer") == "Tea Timer")
        precondition(AppDirectory.deriveTitle(repoName: "pocket-notes", package: "pocket-notes") == "Pocket Notes")
        precondition(AppDirectory.classify(repoName: "brick-drop", package: "brick-drop", blurb: "A puzzle", topics: []) == .games)
        precondition(AppDirectory.classify(repoName: "loop-pad", package: "loop-pad", blurb: "Four audio tracks", topics: []) == .media)
        precondition(AppDirectory.classify(repoName: "trailhead", package: "trailhead", blurb: "Offline hiking maps", topics: []) == .tools)

        // GitHub's answer: order kept, bad entries left out
        let data = search([
            repo("maya/trailhead", "Offline hiking maps"),
            repo("lena/violetos-brick-drop", "Falling blocks, a puzzle game"),
            repo("dev/loop-pad", "Four audio tracks and a metronome"),
            repo("x/violetos-settings", "takes a system name"),
            repo("spoof/app", "names disagree", name: "other"),
            repo("spoof/app2", "owner disagrees", login: "someone"),
            repo("Maya/Trailhead", "the same repository again"),
            repo("sam/violetos-chess", "A chess board"),
            repo("jo/tea-timer"),
        ])
        let shared = try AppDirectory.parseSearch(data)
        precondition(shared.map(\.repo) == ["maya/trailhead", "lena/violetos-brick-drop", "dev/loop-pad", "sam/violetos-chess", "jo/tea-timer"],
                     "unexpected directory: \(shared.map(\.repo))")
        precondition(shared[0].title == "Trailhead" && shared[0].maker == "maya" && shared[0].blurb == "Offline hiking maps")
        precondition(shared[1].package == "brick-drop" && shared[1].kind == .games)
        precondition(shared[4].blurb.isEmpty && shared[4].kind == .tools)
        precondition(shared[0].page == URL(string: "https://github.com/maya/trailhead"))
        do {
            _ = try AppDirectory.parseSearch(Data("{\"message\":\"rate limited\"}".utf8))
            preconditionFailure("an answer without items must not read as an empty directory")
        } catch {}

        // the page: featured first, a built-in app shown once, kinds and search
        let builtIn = [
            DirectoryApp(repo: "", owner: "", package: "chess", title: "Chess", blurb: "", kind: .games, updated: nil, builtIn: true, symbol: "checkerboard.rectangle"),
            DirectoryApp(repo: "", owner: "", package: "notes", title: "Notes", blurb: "", kind: .tools, updated: nil, builtIn: true, symbol: "note.text"),
        ]
        let all = AppDirectory.listing(shared: shared, builtIn: builtIn, category: .all, query: "")
        precondition(all.featured?.repo == "maya/trailhead")
        precondition(all.apps.map(\.id) == ["lena/violetos-brick-drop", "dev/loop-pad", "jo/tea-timer", "builtin:chess", "builtin:notes"],
                     "unexpected page: \(all.apps.map(\.id))")
        let games = AppDirectory.listing(shared: shared, builtIn: builtIn, category: .games, query: "")
        precondition(games.featured == nil && games.apps.map(\.id) == ["lena/violetos-brick-drop", "builtin:chess"])
        let own = AppDirectory.listing(shared: shared, builtIn: builtIn, category: .builtIn, query: "")
        precondition(own.featured == nil && own.apps.map(\.id) == ["builtin:chess", "builtin:notes"])
        let found = AppDirectory.listing(shared: shared, builtIn: builtIn, category: .all, query: "  MAYA maps ")
        precondition(found.featured == nil && found.apps.map(\.repo) == ["maya/trailhead"])
        precondition(AppDirectory.listing(shared: shared, builtIn: builtIn, category: .all, query: "violet").apps.map(\.id) == ["builtin:chess", "builtin:notes"])
        precondition(AppDirectory.listing(shared: [], builtIn: builtIn, category: .all, query: "").featured == nil)

        // words
        precondition(AppDirectory.installRequest(for: shared[1]) == "Install Brick Drop from GitHub (lena/violetos-brick-drop)")
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let dates = ISO8601DateFormatter()
        precondition(AppDirectory.detail(for: shared[0], now: dates.date(from: "2026-12-19T00:00:00Z")!, calendar: utc) == "Tools · Updated December 12")
        precondition(AppDirectory.detail(for: shared[0], now: dates.date(from: "2027-01-02T00:00:00Z")!, calendar: utc) == "Tools · Updated December 12, 2026")
        precondition(AppDirectory.detail(for: builtIn[0]) == "Games")

        // the store: fetches, keeps the list on disk, and keeps the last list when a refresh fails
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("app-directory-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = dir.appendingPathComponent("nested/directory.json")
        var answers: [Result<Data, Error>] = [.success(data), .failure(AppDirectory.Malformed()), .success(search([repo("jo/tea-timer")]))]
        var calls = 0
        let store = AppDirectoryStore(cache: cache) {
            calls += 1
            return try answers.removeFirst().get()
        }
        precondition(store.apps.isEmpty && store.status == .idle)
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        await store.refresh(now: t0)
        precondition(store.apps.count == 5 && store.status == .idle && calls == 1)
        await store.refresh(now: t0.addingTimeInterval(300))
        precondition(calls == 1, "a list ten minutes old or newer is not fetched again")
        await store.refresh(now: t0.addingTimeInterval(601))
        precondition(calls == 2 && store.apps.count == 5, "a failed refresh keeps the last list")
        guard case .failed(let message) = store.status, message.hasPrefix("Showing the last list") else { preconditionFailure("\(store.status)") }
        let reopened = AppDirectoryStore(cache: cache) { throw AppDirectory.Malformed() }
        precondition(reopened.apps == store.apps, "the last list is read back from disk")
        await store.refresh(force: true, now: t0.addingTimeInterval(602))
        precondition(calls == 3 && store.apps.map(\.repo) == ["jo/tea-timer"] && store.status == .idle)
        let empty = AppDirectoryStore(cache: nil) { throw AppDirectory.Malformed() }
        await empty.refresh(now: t0)
        guard case .failed(let first) = empty.status, first.hasPrefix("The directory could not be loaded") else { preconditionFailure("\(empty.status)") }

        print("App directory naming, parsing, listing and store tests passed")
    }
}
