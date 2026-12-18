import Foundation

/// Synced or cached app inventory state for the currently selected paired phone.
enum PhoneAppInventory: Equatable {
    /// No paired phone is selected.
    case unpaired
    /// Paired phone is online and syncing its app list; `cached` holds the last known apps if any.
    case syncing(deviceID: String, cached: [PhoneApp])
    /// Paired phone is online and its app inventory has been synced live.
    case synced(deviceID: String, apps: [PhoneApp])
    /// Paired phone is offline (or live sync timed out), showing the last cached inventory for this device.
    case cachedOffline(deviceID: String, apps: [PhoneApp])
    /// Paired phone is selected, but its app inventory is unavailable (offline or sync failed with no cache).
    case unavailable(deviceID: String)

    var deviceID: String? {
        switch self {
        case .unpaired: return nil
        case .syncing(let id, _), .synced(let id, _), .cachedOffline(let id, _), .unavailable(let id): return id
        }
    }

    var apps: [PhoneApp] {
        switch self {
        case .unpaired, .unavailable: return []
        case .syncing(_, let cached): return cached
        case .synced(_, let apps), .cachedOffline(_, let apps): return apps
        }
    }

    var installedCustomApps: [PhoneApp] {
        apps.filter { PhoneAppCatalog.isInstalledCustomApp($0) }
    }

    var isLiveSynced: Bool {
        if case .synced = self { return true }
        return false
    }

    var isSyncing: Bool {
        if case .syncing = self { return true }
        return false
    }

    var isOfflineCached: Bool {
        if case .cachedOffline = self { return true }
        return false
    }

    var isUnavailable: Bool {
        if case .unavailable = self { return true }
        return false
    }

    /// Whether an app in this inventory can currently be launched on the paired phone.
    var canOpenOnPhone: Bool {
        switch self {
        case .synced, .syncing: return true
        case .unpaired, .cachedOffline, .unavailable: return false
        }
    }
}

/// Pure reconciliation of in-flight/chat build cards against the selected paired phone's installed app inventory.
enum YourAppsCatalog {
    enum BuildStatus: Equatable {
        case queued, running, done, failed, stopped

        var isActive: Bool { self == .queued || self == .running }
    }

    struct BuildInput: Equatable {
        let id: String
        let title: String
        let appName: String?
        let status: BuildStatus
        let installed: Bool
        let deviceID: String?
        /// which app it is a build of (BuildName.key), when that is known: several tries at one app share it
        let app: String?
        /// the tries that Try again put this one in the place of, oldest first: they have no card of their own
        let earlier: [String]

        init(id: String, title: String, appName: String? = nil, status: BuildStatus, installed: Bool = true, deviceID: String? = nil,
             app: String? = nil, earlier: [String] = []) {
            self.id = id
            self.title = title
            self.appName = appName
            self.status = status
            self.installed = installed
            self.deviceID = deviceID
            self.app = app
            self.earlier = earlier
        }
    }

    enum Entry: Identifiable, Equatable {
        /// Retains an active, failed, stopped, or completed build card, optionally matched to an installed phone app.
        case build(id: String, matchedApp: PhoneApp?)
        /// A custom app installed on the paired phone with no matching build card in the current chat.
        case installed(app: PhoneApp, file: URL?)

        var id: String {
            switch self {
            case .build(let id, _): return id
            case .installed(let app, _): return YourAppsCatalog.installedID(for: app.name)
            }
        }

        var appName: String? {
            switch self {
            case .build(_, let matched): return matched?.name
            case .installed(let app, _): return app.name
            }
        }
    }

    enum EmptyState: Equatable {
        case none
        case syncing
        case unavailable
        case nothingYet
    }

    struct Snapshot: Equatable {
        let entries: [Entry]
        let emptyState: EmptyState
        let isOfflineCached: Bool
        let canOpenOnPhone: Bool
    }

    static func installedID(for packageName: String) -> String {
        "installed-\(normalizedPackage(packageName))"
    }

    static func normalizedPackage(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func slug(_ value: String) -> String {
        String(value.lowercased().filter { $0.isLetter || $0.isNumber }.prefix(12))
    }

    /// Reconcile chat/session builds with the selected paired phone's installed custom app inventory.
    static func reconcile(
        builds: [BuildInput],
        inventory: PhoneAppInventory,
        workspace: URL? = nil
    ) -> Snapshot {
        // 1. Respect device selection: drop builds explicitly belonging to a different phone.
        let scopedBuilds = builds.filter { build in
            guard let buildDevice = build.deviceID else { return true }
            return buildDevice == inventory.deviceID
        }

        // 2. Deduplicate installed custom apps from the selected phone's inventory.
        var installedApps: [PhoneApp] = []
        var installedByKey: [String: PhoneApp] = [:]
        for app in inventory.installedCustomApps {
            let key = normalizedPackage(app.name)
            guard !key.isEmpty, installedByKey[key] == nil else { continue }
            installedByKey[key] = app
            installedApps.append(app)
        }

        // Helper to match a build to an installed phone app (by package name first, then slug fallback).
        func matchInstalled(for build: BuildInput) -> PhoneApp? {
            if let pkg = build.appName.map(normalizedPackage), !pkg.isEmpty {
                return installedByKey[pkg]
            }
            let titleSlug = slug(build.title)
            guard !titleSlug.isEmpty else { return nil }
            return installedApps.first { app in
                slug(app.name) == titleSlug || slug(app.title) == titleSlug || slug(PhoneAppCatalog.displayLabel(for: app)) == titleSlug
            }
        }

        // Canonical identity key for deduplicating multiple builds of the same app.
        func canonicalKey(for build: BuildInput, matched: PhoneApp?) -> String? {
            if let matched { return normalizedPackage(matched.name) }
            if let pkg = build.appName.map(normalizedPackage), !pkg.isEmpty { return pkg }
            return nil
        }

        // Determine which packages currently have an active build (so older `.done` cards for the same app don't duplicate).
        var activePackages = Set<String>()
        for build in scopedBuilds where build.status.isActive {
            let matched = matchInstalled(for: build)
            if let key = canonicalKey(for: build, matched: matched) {
                activePackages.insert(key)
            }
        }

        // For completed builds of the same package, keep only the latest one.
        var latestDoneIDByPackage: [String: String] = [:]
        for build in scopedBuilds where build.status == .done {
            let matched = matchInstalled(for: build)
            if let key = canonicalKey(for: build, matched: matched) {
                latestDoneIDByPackage[key] = build.id
            }
        }

        // One entry for an app that needs you, not one for each try: of the builds of one app that failed or were
        // stopped only the newest stands, and none once a later build of that app waits, runs or is done.
        let standing = Set(needsYou(scopedBuilds).map(\.id))

        var matchedPackages = Set<String>()
        var keptBuilds: [(priority: Int, index: Int, entry: Entry)] = []

        for (index, build) in scopedBuilds.enumerated() {
            let matched = matchInstalled(for: build)
            let key = canonicalKey(for: build, matched: matched)

            if (build.status == .failed || build.status == .stopped), !standing.contains(build.id) { continue }

            if build.status == .done {
                if let key {
                    // Suppress duplicate `.done` card if an active build is running for the same app,
                    // or if a newer `.done` card exists for the same app.
                    if activePackages.contains(key) { continue }
                    if latestDoneIDByPackage[key] != build.id { continue }
                    // When live inventory is synced and confirms this installed app is gone (e.g. uninstalled), drop stale card.
                    if inventory.isLiveSynced, build.installed, build.appName != nil, matched == nil {
                        continue
                    }
                }
            }

            if let matched {
                matchedPackages.insert(normalizedPackage(matched.name))
            }

            let priority: Int
            switch build.status {
            case .running, .queued: priority = 0
            case .failed, .stopped: priority = 1
            case .done: priority = 2
            }
            keptBuilds.append((priority, index, .build(id: build.id, matchedApp: matched)))
        }

        keptBuilds.sort { lhs, rhs in
            lhs.priority != rhs.priority ? lhs.priority < rhs.priority : lhs.index < rhs.index
        }

        var entries: [Entry] = keptBuilds.map(\.entry)

        // 3. Append installed custom apps from the paired phone that have no matching build card.
        for app in installedApps {
            let key = normalizedPackage(app.name)
            guard !matchedPackages.contains(key) else { continue }
            entries.append(.installed(app: app, file: localShareFile(for: app.name, in: workspace)))
        }

        let emptyState: EmptyState
        if !entries.isEmpty {
            emptyState = .none
        } else if inventory.isSyncing {
            emptyState = .syncing
        } else if inventory.isUnavailable {
            emptyState = .unavailable
        } else {
            emptyState = .nothingYet
        }

        return Snapshot(
            entries: entries,
            emptyState: emptyState,
            isOfflineCached: inventory.isOfflineCached,
            canOpenOnPhone: inventory.canOpenOnPhone
        )
    }

    /// The tries that Try again put a build in the place of, oldest first. `replaces` says, for a build, which one
    /// it took the place of.
    static func earlierTries(of id: String, replaces: [String: String]) -> [String] {
        var out: [String] = []
        var at = id
        while let before = replaces[at], before != id, !out.contains(before) {
            out.append(before)
            at = before
        }
        return out.reversed()
    }

    // MARK: an app that needs you

    /// A build that failed or was stopped and still stands: the newest try at its app, and how many tries there were
    /// since that app last built.
    struct Standing: Equatable {
        let id: String
        let tries: Int
        /// every try it stands for, itself included: dismissing it dismisses them all
        let ids: [String]
    }

    /// The builds that failed or were stopped, one for each app, in the order given (oldest first). A build with no
    /// known app stands for itself.
    static func needsYou(_ builds: [BuildInput]) -> [Standing] {
        var out: [Standing] = []
        var at: [String: Int] = [:]
        for build in builds {
            let ended = build.status == .failed || build.status == .stopped
            // (the tries Try again put it in the place of count with it, though only it has a card)
            let own = build.earlier.filter { $0 != build.id } + [build.id]
            guard let app = build.app, !app.isEmpty else {
                if ended { out.append(Standing(id: build.id, tries: own.count, ids: own)) }
                continue
            }
            let key = (build.deviceID ?? "") + "|" + app
            if let i = at[key] {
                let earlier = out.remove(at: i)
                at[key] = nil
                for (k, v) in at where v > i { at[k] = v - 1 }
                guard ended else { continue }   // a later build of it that waits, runs or is done clears them
                let ids = earlier.ids + own.filter { !earlier.ids.contains($0) }
                out.append(Standing(id: build.id, tries: ids.count, ids: ids))
                at[key] = out.count - 1
            } else if ended {
                out.append(Standing(id: build.id, tries: own.count, ids: own))
                at[key] = out.count - 1
            }
        }
        return out
    }

    /// An entry of Your apps, as the page that follows a build sees it.
    struct Listed: Equatable {
        let id: String
        /// which app it is (tries at the same app and its installed copy share it); nil when that is not known
        let app: String?
        /// the device it belongs to
        var scope = ""
        /// it waits or runs
        var active = false
    }

    /// Where the page of an entry that left the list goes: to the entry that took its place (the same app on the
    /// same device, new to the list), or nowhere (nil) when nothing did.
    static func successor(of id: String, was: [Listed], now: [Listed]) -> String? {
        guard !now.contains(where: { $0.id == id }), let gone = was.first(where: { $0.id == id }),
              let app = gone.app, !app.isEmpty else { return nil }
        let known = Set(was.map(\.id))
        let new = now.filter { $0.app == app && $0.scope == gone.scope && !known.contains($0.id) }
        // the one being built, when there is a choice
        return (new.first(where: \.active) ?? new.first)?.id
    }

    /// The builds with a row of their own in the sidebar: the ones waiting or running as they stand, then the ones
    /// checked and waiting to be installed, then the ones that failed, newest first. A waiting one leaves when it is
    /// installed or a later build takes its place. (A build you stopped yourself waits on its page, not here.)
    static func pinned<T>(_ rows: [T], status: (T) -> BuildStatus, waits: (T) -> Bool) -> [T] {
        rows.filter { status($0).isActive }
            + rows.filter { status($0) == .done && waits($0) }
            + rows.filter { status($0) == .failed }.reversed()
    }

    /// The sidebar's rows under Your apps: at most `limit` of the builds given (newest first), and how many more
    /// there are behind "+N more".
    static func sidebarRows<T>(_ rows: [T], limit: Int = 3) -> (shown: [T], more: Int) {
        rows.count <= limit ? (rows, 0) : (Array(rows.prefix(limit)), rows.count - limit)
    }

    /// Only look up the named app's entry point. Never show an unrelated file from another build.
    static func localSource(for packageName: String, in workspace: URL) -> String? {
        guard !packageName.isEmpty, packageName.utf8.count <= 64,
              packageName.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }) else { return nil }
        let root = workspace.standardizedFileURL.resolvingSymlinksInPath()
        for path in ["apps/\(packageName)/src/main.rs", "python/\(packageName)/main.py"] {
            let file = root.appendingPathComponent(path)
            guard file.resolvingSymlinksInPath().path == file.path,
                  let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  info.isRegularFile == true, let size = info.fileSize, size > 0, size <= 1_048_576,
                  let source = try? String(contentsOf: file, encoding: .utf8) else { continue }
            return source
        }
        return nil
    }

    /// Locate a locally built shareable artifact for `packageName` in the phone's workspace, if present.
    static func localShareFile(for packageName: String, in workspace: URL?) -> URL? {
        guard let workspace, !packageName.isEmpty, !packageName.contains("/"), !packageName.contains("..") else { return nil }
        let candidates = [
            "target/python/\(packageName)",
            "target/agent-out/\(packageName)",
            "target/aarch64-unknown-linux-musl/agent/\(packageName)",
            "target/armv7-unknown-linux-musleabihf/agent/\(packageName)",
        ]
        for rel in candidates {
            let file = workspace.appendingPathComponent(rel)
            if FileManager.default.fileExists(atPath: file.path) {
                return file
            }
        }
        return nil
    }
}

/// A build's reported steps as its card draws them. A builder reports every tool it calls, so a long build has
/// hundreds: while it runs its card shows the last few under one line that opens the earlier ones, and once it has
/// ended one line says how much it did. The same call made many times in a row is one line with a count.
enum StepFold {
    /// how many of a long build's steps stay in view while it runs
    static let keep = 3
    /// a list this long or longer folds; a shorter one is shown whole
    static let from = 7
    /// the most lines an opened list draws: the latest ones
    static let most = 40
    /// the most of one build's steps a card keeps: the latest ones
    static let kept = 300

    static func folds(count: Int) -> Bool { count >= from }

    /// One line of the list: a step, or a run of the same step.
    struct Line: Equatable, Identifiable {
        /// the place of its first step in the build's own list
        let id: Int
        let text: String
        let times: Int
        var shown: String { times > 1 ? "\(text) ×\(times)" : text }
    }

    /// What a builder's tool call was, in plain words (the builder reports "calling emulator_screenshot").
    static func said(tool: String) -> String {
        let t = tool.lowercased()
        if t.contains("screenshot") { return "Looked at the screen" }
        if t.contains("install") { return "Installed it" }
        if t.contains("_input_") { return "Tried it by touch" }
        if t.hasSuffix("apps_build") { return "Built it" }
        if t.hasSuffix("apps_launch") { return "Opened it" }
        if t.hasSuffix("apps_list") { return "Looked at the apps" }
        if t.hasSuffix("_logs") { return "Read the log" }
        if t.hasSuffix("ui_tree") { return "Read the screen" }
        if t.hasSuffix("_status") || t.hasSuffix("_stats") { return "Checked Preview" }
        return "Used a tool"
    }

    /// the tool a step called, when it is a tool call
    private static func tool(_ step: String) -> String? {
        guard step.hasPrefix("calling ") else { return nil }
        let name = step.dropFirst("calling ".count)
        return name.contains(" ") ? nil : String(name)
    }

    private static func installs(_ step: String) -> Bool { tool(step.lowercased())?.contains("install") == true }

    /// A step as one short line, in plain words. A tool call is what it did; a shell command loses its wrapper and
    /// is cut to what fits one line of a card ("running cargo build --release…").
    static func tidy(_ step: String, limit: Int = 120, shell: Int = 48) -> String {
        var limit = limit
        var text = step.replacingOccurrences(of: "⏎", with: " ")
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        if let tool = tool(text) { return said(tool: tool) }
        if text.hasPrefix("running ") {
            var command = String(text.dropFirst("running ".count))
            for shell in ["/bin/zsh -lc ", "/bin/bash -lc ", "/bin/sh -c ", "zsh -lc ", "bash -lc ", "sh -c "] where command.hasPrefix(shell) {
                command = String(command.dropFirst(shell.count))
                break
            }
            command = command.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
            text = "running " + command
            limit = min(limit, shell)
        }
        guard text.count > limit else { return text }
        return String(text.prefix(limit - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }

    /// The steps as lines: each tidied, the same one several times in a row as one line with its count.
    static func lines(_ steps: [String]) -> [Line] {
        var out: [Line] = []
        for (i, step) in steps.enumerated() {
            let text = tidy(step)
            // an install is reported twice, by the builder and by the Mac ("Installing Cloud Sheep on the phone."):
            // one line, the one that names the app
            if i > 0, installs(steps[i - 1]), step.lowercased().hasPrefix("installing "), let last = out.last, last.times == 1 {
                out[out.count - 1] = Line(id: last.id, text: text, times: 1)
            } else if let last = out.last, last.text == text {
                out[out.count - 1] = Line(id: last.id, text: text, times: last.times + 1)
            } else {
                out.append(Line(id: i, text: text, times: 1))
            }
        }
        return out
    }

    /// The lines to draw. A short list whole. A long one: closed, its last few while the build runs and none once
    /// it has ended (its summary stands for them); open, the latest of them.
    static func shown(_ lines: [Line], steps: Int, running: Bool, open: Bool) -> ArraySlice<Line> {
        guard folds(count: steps) else { return lines[...] }
        if open { return lines.suffix(most) }
        return running ? lines.suffix(keep) : lines[0..<0]
    }

    /// What an ended build did, in one line: "204 steps · 12 screenshots · 2 installs".
    static func summary(_ steps: [String]) -> String {
        var shots = 0, installs = 0
        var installing = false   // the step before was the builder's own word of this install
        for step in steps {
            let s = step.lowercased()
            if s.hasPrefix("calling ") && s.contains("screenshot") { shots += 1 }
            else if Self.installs(s) { installs += 1 }
            else if s.hasPrefix("installing "), !installing { installs += 1 }
            installing = Self.installs(s)
        }
        var parts = [count(steps.count, "step")]
        if shots > 0 { parts.append(count(shots, "screenshot")) }
        if installs > 0 { parts.append(count(installs, "install")) }
        return parts.joined(separator: " · ")
    }

    /// What the line that opens a long list says: closed, how much there is; open, how to fold it again.
    static func label(steps: [String], lines: Int, running: Bool, open: Bool) -> String {
        if open { return lines > most ? "Hide the steps · the latest \(most) of \(lines) lines" : "Hide the steps" }
        return running ? "\(count(steps.count, "step")) so far" : summary(steps)
    }

    private static func count(_ n: Int, _ word: String) -> String { "\(n) \(word)\(n == 1 ? "" : "s")" }
}

/// What a build is called. A build the chat agent hands to the builder carries the agent's whole brief as its title
/// ("Revise the existing Cloud Sheep app, package cloudsheep, in its existing language. …"): the app's name is read
/// out of it, for every place a build is named. The brief itself stays the title, for what is matched by it.
enum BuildName {
    /// an app the Mac knows of: its folder on the phone and its name
    struct Known: Equatable {
        let package: String
        let title: String
    }

    struct Named: Equatable {
        let name: String
        /// the app's folder on the phone, when the brief gives it
        let package: String?
        /// the title is what was asked for, not a name
        let asked: Bool
    }

    /// A title that is a name already: a few words on one line.
    static func isName(_ title: String) -> Bool {
        !title.contains("\n") && title.count <= 40 && title.split(whereSeparator: { $0.isWhitespace }).count <= 6
    }

    static func of(_ title: String, known: [Known] = []) -> Named {
        let whole = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if isName(whole) { return Named(name: whole, package: nil, asked: false) }
        // a brief names its app at the start; what it goes on to say may name others
        let head = String(whole.prefix(400))
        // the app's folder, where a brief gives one: in brackets after the name, or said to be the package
        // ("a package tracking app" and "(optional)" give none)
        let cap = #"[A-Z0-9][\p{L}\p{N}'’.&-]*"#
        var package = first(in: head, [cap + #"(?: app)? \(([a-z][a-z0-9_]{1,23})[,)]"#,
                                       #"\((?:folder/package|package|folder) ([a-z][a-z0-9_]{1,23})[,)]"#,
                                       #"(?:, |\bin |\bof |"# + cap + #"(?: app)? )(?:the )?(?:folder/package|package) ([a-z][a-z0-9_]{1,23})\b"#])
        // a known app's folder, however the brief comes to say it
        if package == nil {
            package = known.map { $0.package.lowercased() }.first { folder in
                first(in: head, [#"\b(?:folder/package|package|folder) ("# + NSRegularExpression.escapedPattern(for: folder) + #")\b"#]) != nil
            }
        }
        if let package, let app = known.first(where: { $0.package.lowercased() == package }) {
            return Named(name: app.title, package: package, asked: true)
        }
        // a name as a brief writes one: capitalised words
        let run = #"((?:[A-Z0-9][\p{L}\p{N}'’.-]*)(?: (?:&|and|of|[A-Z0-9][\p{L}\p{N}'’.-]*))*)"#
        // "called X": the brief's own word for what it is making
        let called = named(in: head, #"\b(?:called|named|titled) ["“]?"# + run)
        // a known app by its name, where the brief speaks of that app and does not just use the word
        // ("that notes each day" is not Notes); of several, the one named first
        var found: (at: Int, app: Known)?
        for app in known where app.title.count >= 3 {
            guard let at = place(of: app.title, in: head) else { continue }
            if found == nil || at < found!.at || (at == found!.at && app.title.count > found!.app.title.count) { found = (at, app) }
        }
        // a new app called something, in the style of one there is, is the new one
        if let found, called == nil || found.at < called!.at {
            return Named(name: found.app.title, package: package ?? found.app.package.lowercased(), asked: true)
        }
        if let called { return Named(name: called.name, package: package, asked: true) }
        // before "app" or its package, or after "the existing"
        for pattern in [run + #"(?: app\b| \((?:folder/package |package |folder )?[a-z]|, (?:folder/package|package|folder) )"#,
                        #"\b(?:existing|installed|current|standard) "# + run] {
            if let name = named(in: head, pattern)?.name { return Named(name: name, package: package, asked: true) }
        }
        if let package { return Named(name: package.prefix(1).uppercased() + package.dropFirst(), package: package, asked: true) }
        return Named(name: short(whole), package: nil, asked: true)
    }

    /// The first name the pattern finds that is a name: not the verb a brief opens with, and not a word every
    /// brief uses ("a simple Python app for the Violet phone" names no app).
    private static func named(in head: String, _ pattern: String) -> (name: String, at: Int)? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        for m in regex.matches(in: head, range: NSRange(head.startIndex..., in: head)) {
            guard m.numberOfRanges > 1, let r = Range(m.range(at: 1), in: head) else { continue }
            var words = head[r].split(separator: " ").map(String.init)
            // the verb a brief opens with is not part of the name ("Fix Cloud Sheep (cloudsheep)")
            if r.lowerBound == head.startIndex, words.count > 1, opening.contains(words[0].lowercased()) { words.removeFirst() }
            // nor are the small words a sentence begins with ("This app should…")
            while let w = words.first, small.contains(w.lowercased()) { words.removeFirst() }
            while let w = words.last, small.contains(w.lowercased()) { words.removeLast() }
            let name = words.joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: ".,-"))
            if name.count >= 2, !(words.count == 1 && opening.contains(name.lowercased())),
               !words.allSatisfy({ common.contains($0.lowercased()) }) {
                return (name, head.distance(from: head.startIndex, to: r.lowerBound))
            }
        }
        return nil
    }

    /// Where a brief speaks of a known app by its name: the whole name, as words of their own. A name of one word
    /// is a word of the language too ("Notes", "Timer"), so it counts only as the app writes it, and only where the
    /// brief points at an app: after "the existing", before "app" or its folder, or as what the brief opens with.
    private static func place(of title: String, in head: String) -> Int? {
        let name = NSRegularExpression.escapedPattern(for: title)
        let whole = #"(?<![\p{L}\p{N}])"# + name + #"(?![\p{L}\p{N}])"#
        let pattern: String
        if title.contains(" ") {
            pattern = "(?i)" + whole
        } else {
            let verbs = opening.map { $0.prefix(1).uppercased() + $0.dropFirst() }.sorted().joined(separator: "|")
            pattern = #"(?:\b(?:existing|installed|current|standard) "# + whole + "|" + whole + #"(?: app\b| \(|, (?:folder/package|package|folder) )"#
                + "|^(?:" + verbs + ")(?: the| my)? " + whole + ")"
        }
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let m = regex.firstMatch(in: head, range: NSRange(head.startIndex..., in: head)),
              let r = Range(m.range, in: head), let at = head.range(of: title, options: .caseInsensitive, range: r) else { return nil }
        return head.distance(from: head.startIndex, to: at.lowerBound)
    }

    private static let opening: Set<String> = ["fix", "revise", "make", "build", "finish", "complete", "retry", "update", "change",
                                               "create", "add", "improve", "rebuild", "open", "install", "polish", "refine", "redo"]
    /// capitalised words that are in every brief and name no app
    private static let common: Set<String> = ["python", "rust", "swift", "violet", "violetos", "android", "preview", "mac", "macos",
                                              "linux", "codex", "iphone", "moto", "phone", "emulator"]
    private static let small: Set<String> = ["the", "this", "that", "a", "an", "it", "its", "new", "simple", "small", "my", "your",
                                             "our", "each", "every", "&", "and", "of"]

    /// Which app a build is of, for telling that two builds are tries at the same one: its folder on the phone when
    /// known, else its name, in letters and digits ("Cloud Sheep" and "cloudsheep" are one app).
    static func key(appName: String?, named: Named) -> String? {
        guard let said = appName ?? named.package ?? (named.asked && named.name.hasSuffix("…") ? nil : named.name) else { return nil }
        let key = squash(said)
        return key.isEmpty ? nil : key
    }

    private static func squash(_ value: String) -> String { value.lowercased().filter { $0.isLetter || $0.isNumber } }

    /// A request cut to its first words, with an ellipsis: what a build with no name to be found is called.
    static func short(_ title: String, words: Int = 6, limit: Int = 40) -> String {
        let all = title.split(whereSeparator: { $0.isWhitespace })
        let whole = all.joined(separator: " ")
        if all.count <= words && whole.count <= limit { return whole }
        var out = ""
        for word in all.prefix(words) {
            let next = out.isEmpty ? String(word) : out + " " + word
            if next.count > limit { break }
            out = next
        }
        if out.isEmpty { out = String(whole.prefix(limit)) }
        return out.trimmingCharacters(in: .punctuationCharacters.union(.whitespaces)) + "…"
    }

    /// What went wrong, in one sentence: the first sentence of what a failed build said, cut where it runs on.
    static func firstSentence(_ text: String, limit: Int = 160) -> String {
        let line = text.split(whereSeparator: { $0.isNewline })
            .map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? ""
        var sentence = line
        var cut = sentence.endIndex
        for end in [". ", "! ", "? "] {
            if let r = sentence.range(of: end), r.lowerBound < cut { cut = sentence.index(after: r.lowerBound) }
        }
        sentence = String(sentence[..<cut])
        guard sentence.count > limit else { return sentence }
        return String(sentence.prefix(limit - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }

    /// What the build said beyond that sentence (nil: the sentence is all of it).
    static func rest(of text: String, limit: Int = 160) -> String? {
        let whole = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let said = firstSentence(whole, limit: limit)
        guard whole != said else { return nil }
        guard !said.hasSuffix("…"), whole.hasPrefix(said) else { return whole }
        let rest = whole.dropFirst(said.count).trimmingCharacters(in: .whitespacesAndNewlines)
        return rest.isEmpty ? nil : rest
    }

    private static func first(in text: String, _ patterns: [String]) -> String? {
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  m.numberOfRanges > 1, let r = Range(m.range(at: 1), in: text) else { continue }
            return String(text[r])
        }
        return nil
    }
}
