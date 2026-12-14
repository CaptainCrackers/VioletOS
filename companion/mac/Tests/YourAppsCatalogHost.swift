import Foundation

@main
enum YourAppsCatalogHost {
    static func main() throws {
        let phoneA = String(repeating: "a", count: 64)
        let phoneB = String(repeating: "b", count: 64)

        let builtInHome: [(package: String, label: String)] = [
            ("music", "Music"), ("recorder", "Recorder"), ("compass", "Compass"),
            ("calculator", "Calculator"), ("notes", "Notes"), ("maps", "Maps"),
            ("health", "Health"), ("chess", "Chess"), ("arcade", "Arcade"),
            ("ladybird", "Browser"), ("pixels", "Pixels"), ("store", "Store"),
            ("missions", "Missions"), ("settings", "Settings"), ("community", "Community"),
            ("dailyquote", "Daily Quote"),
        ]

        // 1. Live sync of 17 apps (15 home built-ins + agent + Daily Quote) + internal packages (python, violetfont)
        let syncedPhoneA = PhoneAppCatalog.merge(
            homeApps: builtInHome,
            installed: [
                ("dailyquote", "Daily Quote", 18_432),
                ("violetfont", "Violet text", 52_000),
                ("python", "Python", 4_000_000),
            ],
            running: [],
            installedKnown: true
        )
        precondition(syncedPhoneA.count == 17, "Expected 17 merged phone apps, got \(syncedPhoneA.count)")
        precondition(!syncedPhoneA.contains { $0.name == "violetfont" || $0.name == "python" })
        let customOnA = syncedPhoneA.filter { PhoneAppCatalog.isInstalledCustomApp($0) }
        precondition(customOnA.map(\.name) == ["dailyquote"], "Only Daily Quote should be classified as a custom app")

        // 2. Install flow: active build -> completed build + synced inventory (no duplicates)
        let runningBuild = YourAppsCatalog.BuildInput(
            id: "build-dq-1", title: "Daily Quote", appName: "dailyquote",
            status: .running, installed: false, deviceID: phoneA
        )
        let duringBuild = YourAppsCatalog.reconcile(
            builds: [runningBuild],
            inventory: .synced(deviceID: phoneA, apps: syncedPhoneA.filter { $0.name != "dailyquote" })
        )
        precondition(duringBuild.entries.count == 1)
        precondition(duringBuild.entries[0] == .build(id: "build-dq-1", matchedApp: nil))

        let completedBuild = YourAppsCatalog.BuildInput(
            id: "build-dq-1", title: "Daily Quote", appName: "dailyquote",
            status: .done, installed: true, deviceID: phoneA
        )
        let afterInstall = YourAppsCatalog.reconcile(
            builds: [completedBuild],
            inventory: .synced(deviceID: phoneA, apps: syncedPhoneA)
        )
        precondition(afterInstall.entries.count == 1, "Completed build and synced installed app must not duplicate")
        if case .build(let id, let matched) = afterInstall.entries[0] {
            precondition(id == "build-dq-1" && matched?.name == "dailyquote")
        } else {
            preconditionFailure("Expected reconciled .build entry")
        }
        precondition(afterInstall.canOpenOnPhone)

        // 3. Relaunch with legacy cache from an older build (non-builtInOrder ROM apps had builtIn: false, bytes: nil;
        //    violetfont had bytes > 0; Daily Quote had builtIn: false, bytes: 18432; chat builds are empty)
        let legacyCachedFromOlderBuild: [PhoneApp] = [
            PhoneApp(name: "music", title: "Music", bytes: nil, builtIn: true, runningOnPhone: false),
            PhoneApp(name: "recorder", title: "Recorder", bytes: nil, builtIn: false, runningOnPhone: false),
            PhoneApp(name: "notes", title: "Notes", bytes: nil, builtIn: false, runningOnPhone: false),
            PhoneApp(name: "violetfont", title: "Violet text", bytes: 52_000, builtIn: false, runningOnPhone: false),
            PhoneApp(name: "dailyquote", title: "Daily Quote", bytes: 18_432, builtIn: false, runningOnPhone: false),
        ]
        let offlineRelaunch = YourAppsCatalog.reconcile(
            builds: [],
            inventory: .cachedOffline(deviceID: phoneA, apps: legacyCachedFromOlderBuild)
        )
        precondition(offlineRelaunch.entries.count == 1, "Legacy cache must surface Daily Quote without built-ins or violetfont")
        precondition(offlineRelaunch.entries[0].id == "installed-dailyquote")
        precondition(offlineRelaunch.entries[0].appName == "dailyquote")
        precondition(offlineRelaunch.isOfflineCached && !offlineRelaunch.canOpenOnPhone)
        precondition(offlineRelaunch.emptyState == .none)

        // 4. Reconnect syncing preserves cached Daily Quote (no flicker to Nothing yet), then live sync enables open
        let reconnecting = YourAppsCatalog.reconcile(
            builds: [],
            inventory: .syncing(deviceID: phoneA, cached: legacyCachedFromOlderBuild)
        )
        precondition(reconnecting.entries.count == 1 && reconnecting.entries[0].appName == "dailyquote")
        precondition(reconnecting.canOpenOnPhone)

        // Create temporary workspace artifact to verify local share file discovery after relaunch
        let tmpWorkspace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let artifactDir = tmpWorkspace.appendingPathComponent("target/python")
        try FileManager.default.createDirectory(at: artifactDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpWorkspace) }
        let sourceDir = tmpWorkspace.appendingPathComponent("python/dailyquote")
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        let entry = sourceDir.appendingPathComponent("main.py")
        try Data("import violet".utf8).write(to: entry)
        precondition(YourAppsCatalog.localSource(for: "dailyquote", in: tmpWorkspace) == "import violet")
        precondition(YourAppsCatalog.localSource(for: "../dailyquote", in: tmpWorkspace) == nil)
        let sibling = tmpWorkspace.appendingPathComponent("python/other")
        try FileManager.default.createSymbolicLink(at: sibling, withDestinationURL: sourceDir)
        precondition(YourAppsCatalog.localSource(for: "other", in: tmpWorkspace) == nil)
        let queued = YourAppsCatalog.BuildInput(id: "preview", title: "Sample Chopper", appName: "samplechoppe",
                                               status: .queued, installed: false)
        precondition(YourAppsCatalog.reconcile(builds: [queued], inventory: .unpaired).entries.first?.id == "preview")
        let dqArtifact = artifactDir.appendingPathComponent("dailyquote")
        try Data("#!/bin/python3\n".utf8).write(to: dqArtifact)

        let afterReconnect = YourAppsCatalog.reconcile(
            builds: [],
            inventory: .synced(deviceID: phoneA, apps: syncedPhoneA),
            workspace: tmpWorkspace
        )
        precondition(afterReconnect.entries.count == 1)
        if case .installed(let app, let file) = afterReconnect.entries[0] {
            precondition(app.name == "dailyquote" && app.title == "Daily Quote")
            precondition(file?.standardizedFileURL == dqArtifact.standardizedFileURL)
        } else {
            preconditionFailure("Expected synthesized .installed entry after relaunch")
        }
        precondition(!afterReconnect.isOfflineCached && afterReconnect.canOpenOnPhone)

        // 5. Switching chats (no build cards in the newly opened chat): Daily Quote remains visible and openable
        let switchedChat = YourAppsCatalog.reconcile(
            builds: [],
            inventory: .synced(deviceID: phoneA, apps: syncedPhoneA)
        )
        precondition(switchedChat.entries.count == 1 && switchedChat.entries[0].appName == "dailyquote")
        precondition(switchedChat.canOpenOnPhone)

        // 6. Rebuilding an already-installed app retains active build card at top with zero duplicates
        let rebuildCard = YourAppsCatalog.BuildInput(
            id: "build-dq-2", title: "Daily Quote", appName: "dailyquote",
            status: .running, installed: false, deviceID: phoneA
        )
        let rebuilding = YourAppsCatalog.reconcile(
            builds: [completedBuild, rebuildCard],
            inventory: .synced(deviceID: phoneA, apps: syncedPhoneA)
        )
        precondition(rebuilding.entries.count == 1, "Active rebuild must supersede older done card and installed duplicate")
        if case .build(let id, let matched) = rebuilding.entries[0] {
            precondition(id == "build-dq-2" && matched?.name == "dailyquote")
        } else {
            preconditionFailure("Expected active rebuild entry")
        }

        // 7. Uninstalled app is pruned once live inventory confirms it is gone
        let afterUninstall = YourAppsCatalog.reconcile(
            builds: [completedBuild],
            inventory: .synced(deviceID: phoneA, apps: syncedPhoneA.filter { $0.name != "dailyquote" })
        )
        precondition(afterUninstall.entries.isEmpty && afterUninstall.emptyState == .nothingYet)

        // 8. Device selection isolation & opening the correct paired app
        let phoneBApps = PhoneAppCatalog.merge(
            homeApps: [("settings", "Settings"), ("habittracker", "Habit Tracker")],
            installed: [("habittracker", "Habit Tracker", 24_576)],
            running: [],
            installedKnown: true
        )
        let phoneAActiveBuild = YourAppsCatalog.BuildInput(
            id: "build-timer-a", title: "Timer", appName: "timer",
            status: .running, installed: false, deviceID: phoneA
        )

        var openedLog: [(device: String, package: String)] = []
        let openOnSelected: (PhoneAppInventory, YourAppsCatalog.Entry) -> Void = { inv, entry in
            guard inv.canOpenOnPhone, let device = inv.deviceID, let pkg = entry.appName else { return }
            openedLog.append((device, pkg))
        }

        let invA: PhoneAppInventory = .synced(deviceID: phoneA, apps: syncedPhoneA)
        let snapA = YourAppsCatalog.reconcile(builds: [phoneAActiveBuild], inventory: invA)
        precondition(snapA.entries.count == 2)
        precondition(snapA.entries[0].id == "build-timer-a")
        precondition(snapA.entries[1].id == "installed-dailyquote")
        openOnSelected(invA, snapA.entries[1])

        let invB: PhoneAppInventory = .synced(deviceID: phoneB, apps: phoneBApps)
        let snapB = YourAppsCatalog.reconcile(builds: [phoneAActiveBuild], inventory: invB)
        precondition(snapB.entries.count == 1, "Phone A builds must not leak into Phone B")
        precondition(snapB.entries[0].id == "installed-habittracker")
        precondition(snapB.entries[0].appName == "habittracker")
        openOnSelected(invB, snapB.entries[0])

        precondition(openedLog.count == 2)
        precondition(openedLog[0] == (phoneA, "dailyquote"))
        precondition(openedLog[1] == (phoneB, "habittracker"))

        // Unpaired state only shows unpaired builds
        let unpairedBuild = YourAppsCatalog.BuildInput(
            id: "build-unpaired", title: "Scratchpad", appName: "scratchpad",
            status: .done, installed: false, deviceID: nil
        )
        let unpairedSnap = YourAppsCatalog.reconcile(
            builds: [phoneAActiveBuild, unpairedBuild],
            inventory: .unpaired
        )
        precondition(unpairedSnap.entries.count == 1 && unpairedSnap.entries[0].id == "build-unpaired")
        precondition(!unpairedSnap.canOpenOnPhone)

        // 9. Unavailable and syncing empty states
        let unavailableSnap = YourAppsCatalog.reconcile(builds: [], inventory: .unavailable(deviceID: phoneA))
        precondition(unavailableSnap.entries.isEmpty && unavailableSnap.emptyState == .unavailable && !unavailableSnap.canOpenOnPhone)

        let syncingEmptySnap = YourAppsCatalog.reconcile(builds: [], inventory: .syncing(deviceID: phoneA, cached: []))
        precondition(syncingEmptySnap.entries.isEmpty && syncingEmptySnap.emptyState == .syncing)

        let receipt = InstalledAppReceipt(name: "dotcount", title: "Dot Count", artifactPath: "/tmp/synthetic-dotcount")
        let finishedTask: [String: Any] = ["id": 42, "goal": "Make a tiny counter", "status": "done"]
        let linked = InstalledAppReceipt(task: receipt.applying(to: finishedTask))
        precondition(linked == receipt, "A later voice-bus task update must retain its confirmed install identity")
        let bound = InstalledAppReceipt(name: "dotcount", title: "Dot Count", artifactPath: "/tmp/missing-synthetic-artifact",
            task: ["goal": "Original task", "started": 123.0])
        precondition(InstalledAppReceipt(task: bound.applying(to: ["goal": "New task", "started": 123.0])) == nil,
                     "Reused task IDs must not inherit another task's installed app")
        precondition(InstalledAppReceipt(task: bound.applying(to: ["goal": "Original task", "started": 456.0])) == nil)
        precondition(bound.artifactURL == nil, "A missing artifact is never advertised as a shareable file")
        let receiptFile = FileManager.default.temporaryDirectory.appendingPathComponent("receipt-artifact-\(UUID().uuidString)")
        try Data("synthetic artifact".utf8).write(to: receiptFile)
        defer { try? FileManager.default.removeItem(at: receiptFile) }
        precondition(InstalledAppReceipt(name: "dotcount", title: "Dot Count", artifactPath: receiptFile.path).artifactURL == receiptFile)


        precondition(InstalledAppReceipt(task: finishedTask) == nil, "A completion message never guesses a package name")
        let localBuild = YourAppsCatalog.BuildInput(id: "task-42", title: linked!.title, appName: linked!.name, status: .done,
            installed: true, deviceID: phoneA)
        let localInventory = PhoneAppInventory.synced(deviceID: phoneA,
            apps: [PhoneApp(name: "dotcount", title: "Dot Count", bytes: 1234, builtIn: false, runningOnPhone: false)])
        let linkedSnapshot = YourAppsCatalog.reconcile(builds: [localBuild], inventory: localInventory)
        precondition(linkedSnapshot.entries.count == 1 && linkedSnapshot.entries[0].appName == "dotcount",
                     "Installed local task and app inventory must produce one entry")
        print("Your apps catalog reconciliation, persistence, device isolation and open-app tests passed")
    }
}
