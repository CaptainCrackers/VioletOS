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

    static func releases(_ repo: String, name: String? = nil, draft: Bool = false, prerelease: Bool = false,
                         size: Int = 1000, host: String = "github.com") -> Data {
        let package = AppDirectory.derivePackage(fullName: repo, repoName: String(repo.split(separator: "/").last!))!
        let asset = name ?? package + "-violet-aarch64.elf"
        return try! JSONSerialization.data(withJSONObject: [["draft": draft, "prerelease": prerelease,
            "published_at": "2026-12-19T00:00:00Z", "assets": [["name": asset, "size": size,
            "browser_download_url": "https://" + host + "/" + repo + "/releases/download/v1/" + asset]]]])
    }
    actor ReleaseFeed {
        var calls = 0
        func fetch(_ repo: String) -> Data {
            calls += 1
            return repo == "jo/tea-timer" ? Data("[]".utf8) : releases(repo)
        }
        func count() -> Int { calls }
    }

    actor BoundedFeed {
        var active = 0
        var maximum = 0
        var calls = 0
        func fetch(_ repo: String) async throws -> Data {
            active += 1
            maximum = max(maximum, active)
            calls += 1
            try await Task.sleep(nanoseconds: 2_000_000)
            active -= 1
            return releases(repo)
        }
        func stats() -> (Int, Int) { (calls, maximum) }
    }

    @MainActor static func approvedGallery() async throws {
        let mac = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let resources = mac.appendingPathComponent("VioletAgent")
        let selection = try JSONDecoder().decode(DirectorySelection.self, from: Data(contentsOf: resources.appendingPathComponent("catalog-selection.json")))
        let approved = selection.entries
        precondition(approved.count == 22)
        var items: [[String: Any]] = []
        for entry in approved {
            let full = entry.repository!
            var item = repo(full)
            item["private"] = false
            item["releases"] = try JSONSerialization.jsonObject(with: releases(full, name: entry.package + "-aarch64.elf"))
            if let i = items.firstIndex(where: { $0["full_name"] as? String == full }) {
                items[i]["releases"] = (items[i]["releases"] as! [Any]) + (item["releases"] as! [Any])
            } else { items.append(item) }
            for n in 1...2 where entry.artwork != nil {
                let image = resources.appendingPathComponent("DirectoryArt/directory-\(entry.artwork!)-\(n).jpg")
                precondition((try? Data(contentsOf: image).count) ?? 0 > 1000)
            }
            // A matching title/package from another owner must never win selection or borrow art.
            var impostor = repo("other/" + entry.package)
            impostor["private"] = false
            impostor["releases"] = try JSONSerialization.jsonObject(with: releases("other/" + entry.package))
            items.insert(impostor, at: 0)
        }
        func payload(_ items: [[String: Any]]) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["version": 1, "generatedAt": "2026-12-20T10:00:00Z", "items": items])
        }
        let eligible = try HostedDirectory.parse(payload(items), allowOld: true).apps
        let selected = selection.apply(eligible)
        precondition(selected.count == approved.count)
        for entry in approved {
            let matches = selected.filter { entry.matches($0) }
            precondition(matches.count == 1 && matches[0].owner == entry.owner && matches[0].title == entry.title)
        }
        let profile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: profile) }
        var receipts = CatalogReceipts(directory: profile)
        for original in selected {
            precondition(receipts.offersUpdate(original))
            try receipts.record(original)
        }
        receipts = CatalogReceipts(directory: profile)
        for original in selected {
            precondition(!receipts.offersUpdate(original))
            var replacement = original
            replacement.release?.assetID = 123456
            precondition(receipts.offersUpdate(replacement))
            replacement.release?.published = "2026-12-18T00:00:00Z"
            precondition(!receipts.offersUpdate(replacement))
            replacement.release?.published = "2026-12-20T00:00:00Z"
            precondition(receipts.offersUpdate(replacement))
            try receipts.record(replacement)
            precondition(!receipts.offersUpdate(original))
            precondition(!receipts.offersUpdate(replacement))
        }
        // Exercise the JSON boundary too. A same-tag asset replacement must
        // beat an older release even when the server lists the older one first.
        let changed = items.map { item -> [String: Any] in
            var copy = item
            let old = item["releases"] as! [[String: Any]]
            let newer = old.map { source -> [String: Any] in
                var row = source
                row["published_at"] = "2026-12-21T00:00:00Z"
                var assets = row["assets"] as! [[String: Any]]
                assets[0]["id"] = 987654321
                assets[0]["updated_at"] = "2026-12-21T00:00:01Z"
                row["assets"] = assets
                return row
            }
            copy["releases"] = old + newer
            return copy
        }
        let fresh = try HostedDirectory.parse(payload(changed), allowOld: true)
        let updates = selection.apply(fresh.apps)
        precondition(updates.count == 22)
        for app in updates {
            precondition(app.release?.assetID == 987654321 && receipts.offersUpdate(app))
            try receipts.record(app)
            precondition(!receipts.offersUpdate(app))
            var replaced = app
            replaced.release?.assetID = 987654322
            precondition(receipts.offersUpdate(replaced))
            replaced = app
            replaced.release?.modified = "2026-12-21T00:00:02Z"
            precondition(receipts.offersUpdate(replaced))
            replaced.release?.modified = "2026-12-20T00:00:00Z"
            precondition(!receipts.offersUpdate(replaced))
        }
        let noReleases = items.map { item -> [String: Any] in var copy = item; copy["releases"] = []; return copy }
        let absent = try HostedDirectory.parse(payload(noReleases), allowOld: true)
        precondition(absent.apps.isEmpty)
        let pinned = selection.apply(absent.apps)
        precondition(pinned.map(\.package) == ["madmax"])
        let chase = pinned[0]
        precondition(chase.release?.size == 9642768)
        precondition(AppDirectory.isCompatibleRelease(chase.release!, repo: chase.repo, package: chase.package))
        precondition(selected.filter { $0.package == "madmax" }.count == 1)
        let draftItems = items.map { item -> [String: Any] in
            var copy = item
            var releases = copy["releases"] as! [[String: Any]]
            for i in releases.indices { releases[i]["draft"] = true }
            copy["releases"] = releases
            return copy
        }
        let drafts = try HostedDirectory.parse(payload(draftItems), allowOld: true)
        precondition(drafts.apps.isEmpty)
        // Exercise the actual refresh entry point with the review selection, without touching user state.
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try Data(contentsOf: resources.appendingPathComponent("catalog-selection.json")).write(to: temporary.appendingPathComponent("catalog-selection.json"))
        let driveRepo = "Leanderlorenzo/violetos-mulholland-drive"
        var drive = repo(driveRepo)
        drive["private"] = false
        func driveAssets(_ name: String) throws -> [[String: Any]] {
            try JSONSerialization.jsonObject(with: releases(driveRepo, name: name)) as! [[String: Any]]
        }
        let companion = try driveAssets("mulholland-d-aarch64.elf")
        drive["releases"] = companion
        let initial = try HostedDirectory.parse(payload([drive]), allowOld: true)
        precondition(initial.apps.isEmpty)
        drive["releases"] = try companion + driveAssets("mulholland-aarch64.elf")
        let native = try HostedDirectory.parse(payload([drive]), allowOld: true)
        let matches = selection.apply(native.apps).filter { $0.package == "mulholland" }
        precondition(matches.count == 1 && matches[0].title == "Mulholland Drive")
        precondition(matches[0].release?.name == "mulholland-aarch64.elf")
        let futurePayload = try payload(items)
        let store = AppDirectoryStore(cache: temporary.appendingPathComponent("cache.json"), hosted: { futurePayload }, bundled: nil)
        precondition(store.apps.isEmpty)
        let fixtureTime = ISO8601DateFormatter().date(from: "2026-12-20T10:01:00Z")!
        await store.refresh(now: fixtureTime)
        precondition(store.apps == selected, "qualified releases become visible through normal hosted refresh")
        let path = ProcessInfo.processInfo.environment["VIOLET_GALLERY_CATALOG"]
        let snapshot = path.map { URL(fileURLWithPath: $0) } ?? resources.appendingPathComponent("catalog-snapshot.json")
        let production = try HostedDirectory.parse(Data(contentsOf: snapshot), allowOld: true)
        let currentlySelected = selection.apply(production.apps)
        print("Approved gallery: 22 future releases selected; absent/draft releases excluded; current catalog: \(currentlySelected.count) selected, \(currentlySelected.filter { app in approved.contains { $0.matches(app) } }.count) approved titles live")
    }

    @MainActor static func main() async throws {
        try await approvedGallery()
        for package in ["synth", "scanner"] {
            let full = "Leanderlorenzo/violetos-" + package
            let app = try AppDirectory.parseSearch(search([repo(full)])).first!
            let data = releases(full, name: package + "-aarch64.elf")
            let fixture = try JSONSerialization.jsonObject(with: data) as! [[String: Any]]
            let versions = ["v2.0.0", "v1.0.0"].map { tag in
                var release = fixture[0]
                var assets = release["assets"] as! [[String: Any]]
                assets[0]["browser_download_url"] = "https://github.com/\(full)/releases/download/\(tag)/\(package)-aarch64.elf"
                release["assets"] = assets
                return release
            }
            let feed = try JSONSerialization.data(withJSONObject: versions)
            let selected = try AppDirectory.releaseAsset(feed, for: app)
            precondition(selected?.url.path.contains("/download/v1.0.0/") == true)
        }
        precondition(AppDirectory.derivePackage(fullName: "owner/pyshareui-61a6815cf084", repoName: "pyshareui-61a6815cf084") == "pyshareui")
        precondition(AppDirectory.derivePackage(fullName: "owner/bunnybounce-61a6815cf084", repoName: "bunnybounce-61a6815cf084") == "bunnybounce")
        precondition(AppDirectory.deriveTitle(repoName: "pyshareui-61a6815cf084", package: "pyshareui") == "Pyshareui")
        precondition(AppDirectory.unscopedRepositoryName("night-shift") == "night-shift")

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
        precondition(AppDirectory.derivePackage(fullName: "nskpaun/violet-app-store", repoName: "violet-app-store") == "violet-repos")
        precondition(AppDirectory.deriveTitle(repoName: "violet-app-store", package: "violet-repos") == "Violet App Store")
        precondition(AppDirectory.deriveTitle(repoName: "pixelstudio-dfff724b0692", package: "pixelstudio") == "Pixel Studio")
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

        // Local review choices annotate only verified listings and never fabricate a missing release.
        let selection = DirectorySelection(entries: [
            .init(title: "Moon Lander", package: "moonlander", kind: .games),
            .init(title: "Ink and Water", package: "inkandwater", kind: .tools),
            .init(title: "Missing app", package: "missing", kind: .tools)
        ])
        var lander = DirectoryApp(repo: "maker/moonlander", owner: "maker", package: "moonlander", title: "Moonlander", blurb: "", kind: .tools, updated: nil)
        precondition(selection.apply([lander]).isEmpty, "a selection cannot bypass release eligibility")
        lander.release = DirectoryRelease(name: "moonlander-aarch64.elf", url: URL(string: "https://github.com/maker/moonlander/releases/download/v1/moonlander-aarch64.elf")!, size: 5000, architecture: "aarch64")
        var ink = lander
        ink.package = "ink-water"
        ink.title = "Ink & Water"
        let selected = selection.apply([ink, lander])
        precondition(selected.map(\.title) == ["Moon Lander", "Ink and Water"])
        precondition(selected[0].kind == .games && selected[1].kind == .tools)
        let resource = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("VioletAgent/catalog-selection.json")
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let local = temp.appendingPathComponent("catalog-selection.json")
        let directoryCache = temp.appendingPathComponent("app-directory.json")
        let marked = DirectorySelection.load(beside: directoryCache, bundled: resource)!
        precondition(marked.entries.count == 22)
        precondition(marked.apply([ink, lander]).map(\.package) == ["madmax"], "unrelated repositories cannot replace catalog packages")
        try JSONEncoder().encode(selection).write(to: local)
        precondition(DirectorySelection.load(beside: directoryCache, bundled: resource)?.entries.count == selection.entries.count)
        try Data("invalid".utf8).write(to: local)
        precondition(DirectorySelection.load(beside: directoryCache, bundled: resource)?.entries.count == 22)
        let allSystem = DirectorySelection.systemPackages.map { DirectoryApp(repo: "", owner: "", package: $0, title: $0, blurb: "", kind: .games, updated: nil, builtIn: true) }
        let chosen = marked.applyBuiltIns(allSystem)
        precondition(chosen.map(\.package) == ["chess", "recorder", "calculator", "arcade", "store", "missions", "settings", "home", "agent", "myviolet"])
        precondition(chosen.filter { $0.kind == .games }.map(\.package) == ["chess"])
        precondition(chosen.last?.title == "My Violet" && chosen.allSatisfy(\.builtIn))
        precondition(selection.applyBuiltIns(allSystem) == allSystem, "unconfigured machines preserve their catalog")
        var forbidden = lander
        forbidden.package = "ladybird"
        forbidden.title = "Browser"
        let restricted = DirectorySelection(entries: [.init(title: "Browser", package: "ladybird", kind: .tools)], builtIns: [])
        precondition(restricted.apply([forbidden]).isEmpty, "removed system apps cannot reappear as downloads")

        // the page: featured first, a built-in app shown once, kinds and search
        let builtIn = [
            DirectoryApp(repo: "", owner: "", package: "chess", title: "Chess", blurb: "", kind: .games, updated: nil, builtIn: true, symbol: "checkerboard.rectangle"),
            DirectoryApp(repo: "", owner: "", package: "notes", title: "Notes", blurb: "", kind: .tools, updated: nil, builtIn: true, symbol: "note.text"),
        ]
        let top = AppDirectory.featured(shared: shared, builtIn: builtIn, pictured: { _ in false })
        precondition(top?.repo == "maya/trailhead", "with no pictures the first shared app is featured")
        precondition(AppDirectory.featured(shared: shared, builtIn: builtIn, pictured: { $0.package == "loop-pad" })?.repo == "dev/loop-pad")
        precondition(AppDirectory.featured(shared: shared, builtIn: builtIn, pictured: { $0.kind == .games })?.repo == "maya/trailhead",
                     "a game is never featured on the Apps page, nor a shared copy of a built-in app")
        precondition(AppDirectory.featured(shared: [], builtIn: builtIn, pictured: { _ in true }) == nil)
        let listed = AppDirectory.listing(shared: shared, builtIn: builtIn, featured: top).map(\.id)
        precondition(listed == ["dev/loop-pad", "jo/tea-timer", "builtin:notes"], "all apps appear without games, duplicate built-ins or the featured app")
        precondition(AppDirectory.listing(shared: shared, builtIn: builtIn).count == 4, "with none featured every app that is not a game is listed")
        precondition(AppDirectory.line(for: shared[0]) == "Offline hiking maps" && AppDirectory.line(for: shared[4]) == "Tools" && AppDirectory.line(for: builtIn[0]) == "Built in")

        let said = try AppDirectory.parseSearch(search([repo("a/focus", "A minimal focus timer for VioletOS.")]))
        precondition(AppDirectory.line(for: said[0]) == "A minimal focus timer", "the page does not say for VioletOS on every app")

        // the Games page: the shared games, then the built-in ones; pictured ones first; one at the top
        let more = shared + (try AppDirectory.parseSearch(search([repo("ana/violetos-orbit", "Gravity slingshot golf arcade game")])))
        let game = AppDirectory.featured(shared: more, builtIn: builtIn, games: true, pictured: { $0.package == "orbit" })
        precondition(game?.repo == "ana/violetos-orbit")
        precondition(AppDirectory.games(shared: more, builtIn: builtIn, featured: game, pictured: { $0.package == "orbit" || $0.package == "chess" }).map(\.id)
                     == ["builtin:chess", "lena/violetos-brick-drop"], "pictured games come first")
        precondition(AppDirectory.games(shared: more, builtIn: builtIn, pictured: { _ in false }).map(\.id)
                     == ["lena/violetos-brick-drop", "ana/violetos-orbit", "builtin:chess"])
        precondition(AppDirectory.genre(for: shared[1]) == "Puzzle" && AppDirectory.genre(for: builtIn[0]) == "Board game" && AppDirectory.genre(for: more[5]) == "Golf")

        // words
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
        let store = AppDirectoryStore(cache: cache, fetch: {
            calls += 1
            return try answers.removeFirst().get()
        }, fetchReleases: { releases($0) })
        precondition(store.apps.isEmpty && store.status == .idle)
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        await store.refresh(now: t0)
        precondition(store.apps.count == 5 && store.status == .idle && calls == 1)
        await store.refresh(now: t0.addingTimeInterval(300))
        precondition(calls == 1, "a list ten minutes old or newer is not fetched again")
        await store.refresh(now: t0.addingTimeInterval(601))
        precondition(calls == 2 && store.apps.count == 5, "a failed refresh keeps the last list")
        guard case .failed(let message) = store.status, message.hasPrefix("Showing the last list") else { preconditionFailure("\(store.status)") }
        let staleCache = dir.appendingPathComponent("old-directory.json")
        let stale = [DirectoryApp(repo: "nskpaun/violet-app-store", owner: "nskpaun", package: "app-store", title: "Violet App Store", blurb: "", kind: .tools, updated: nil),
                     DirectoryApp(repo: "wonderdawg/pixelstudio-dfff724b0692", owner: "wonderdawg", package: "pixelstudio", title: "Pixelstudio Dfff724b069", blurb: "", kind: .tools, updated: nil)]
        try JSONEncoder().encode(stale).write(to: staleCache)
        let migrated = AppDirectoryStore(cache: staleCache) { throw AppDirectory.Malformed() }
        precondition(migrated.apps.isEmpty, "legacy topic-only entries must not be offered as installable")
        let reopened = AppDirectoryStore(cache: cache, fetch: { throw AppDirectory.Malformed() }, fetchReleases: { releases($0) })
        precondition(reopened.apps == store.apps, "the last list is read back from disk")
        await store.refresh(force: true, now: t0.addingTimeInterval(602))
        precondition(calls == 3 && store.apps.map(\.repo) == ["jo/tea-timer"] && store.status == .idle)
        let empty = AppDirectoryStore(cache: nil) { throw AppDirectory.Malformed() }
        await empty.refresh(now: t0)
        guard case .failed(let first) = empty.status, first.hasPrefix("The directory could not be loaded") else { preconditionFailure("\(empty.status)") }

        let target = shared[0]
        let compatible = try AppDirectory.releaseAsset(releases(target.repo), for: target)
        precondition(compatible != nil)
        for name in ["trailhead-x86_64.elf", "trailhead-armv7.elf", "trailhead.vbdl", "trailhead.zip", "trailhead.elf", "other-aarch64.elf", "trailhead-emu-fast-aarch64.elf", "trailhead-debug-aarch64.elf"] {
            let selected = try AppDirectory.releaseAsset(releases(target.repo, name: name), for: target)
            precondition(selected == nil, "incompatible asset admitted: \(name)")
        }
        for bytes in [releases(target.repo, draft: true), releases(target.repo, prerelease: true),
                      releases(target.repo, size: 0), releases(target.repo, size: 33 * 1024 * 1024),
                      releases(target.repo, host: "evil.example"), Data("[]".utf8)] {
            let selected = try AppDirectory.releaseAsset(bytes, for: target)
            precondition(selected == nil)
        }
        let python = try AppDirectory.releaseAsset(releases(target.repo, name: target.package + "-violet.py"), for: target)
        precondition(python?.architecture == "python")
        for name in ["main.py", "other-violet.py", target.package + "-debug.py", target.package + "-aarch64.py"] {
            precondition(try! AppDirectory.releaseAsset(releases(target.repo, name: name), for: target) == nil)
        }
        precondition(try! AppDirectory.releaseAsset(releases(target.repo, name: target.package + "-violet.py", size: 9 << 20), for: target) == nil)
        let feed = ReleaseFeed()
        let filteredCache = dir.appendingPathComponent("filtered.json")
        let catalog = search([repo("maya/trailhead"), repo("jo/tea-timer")])
        let filtered = AppDirectoryStore(cache: filteredCache, fetch: { catalog }, fetchReleases: { await feed.fetch($0) })
        await filtered.refresh(now: t0)
        precondition(filtered.apps.map(\.repo) == ["maya/trailhead"])
        let firstCount = await feed.count()
        precondition(firstCount == 2)
        let restored = AppDirectoryStore(cache: filteredCache, fetch: { catalog }, fetchReleases: { await feed.fetch($0) })
        precondition(restored.apps == filtered.apps)
        await restored.refresh(now: t0.addingTimeInterval(100))
        let cachedCount = await feed.count()
        precondition(cachedCount == 2, "positive and negative release checks survive restart")
        await restored.refresh(now: t0.addingTimeInterval(701))
        let expiredCount = await feed.count()
        precondition(expiredCount == 4, "both positive and negative entries expire")
        await restored.refresh(force: true, now: t0.addingTimeInterval(702))
        let forcedCount = await feed.count()
        precondition(forcedCount == 6)

        let boundedFeed = BoundedFeed()
        let largeCatalog = search((0..<105).map { repo("dev/app\($0)") })
        let bounded = AppDirectoryStore(cache: nil, fetch: { largeCatalog }, fetchReleases: { try await boundedFeed.fetch($0) })
        await bounded.refresh(now: t0)
        let (requests, concurrent) = await boundedFeed.stats()
        precondition(requests == 100 && concurrent <= 4 && bounded.apps.count == 100, "release work stays bounded")
        let partial = AppDirectoryStore(cache: nil, fetch: { catalog }, fetchReleases: { repo in
            if repo == "jo/tea-timer" { throw AppDirectory.Malformed() }
            return releases(repo)
        })
        await partial.refresh(now: t0)
        precondition(partial.apps.map(\.repo) == ["maya/trailhead"])
        guard case .failed = partial.status else { preconditionFailure("Partial lookup failure must surface") }
        let failedRefresh = AppDirectoryStore(cache: filteredCache, fetch: { catalog }, fetchReleases: { _ in throw AppDirectory.Malformed() })
        let previousApps = failedRefresh.apps
        await failedRefresh.refresh(force: true, now: t0.addingTimeInterval(703))
        precondition(!previousApps.isEmpty && failedRefresh.apps == previousApps)
        guard case .failed = failedRefresh.status else { preconditionFailure("release lookup failure must surface") }

        print("App directory naming, parsing, listing and store tests passed")
    }
}
