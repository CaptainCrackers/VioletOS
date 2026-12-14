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

        init(id: String, title: String, appName: String? = nil, status: BuildStatus, installed: Bool = true, deviceID: String? = nil) {
            self.id = id
            self.title = title
            self.appName = appName
            self.status = status
            self.installed = installed
            self.deviceID = deviceID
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

        var matchedPackages = Set<String>()
        var keptBuilds: [(priority: Int, index: Int, entry: Entry)] = []

        for (index, build) in scopedBuilds.enumerated() {
            let matched = matchInstalled(for: build)
            let key = canonicalKey(for: build, matched: matched)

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
