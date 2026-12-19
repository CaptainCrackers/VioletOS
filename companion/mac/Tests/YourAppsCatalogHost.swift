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
        // A build's steps: a short list is drawn whole, a long one as its last few until it is opened.
        let many = Array(repeating: "calling emulator_screenshot", count: 14)
            + ["calling emulator_status", "calling emulator_status",
               "running /bin/zsh -lc \"cargo build --release --target aarch64-unknown-linux-musl -p cloudsheep 2>&1 | tail -20\"",
               "running /bin/zsh -lc \"python3 - <<'PY'⏎from pathlib import Path⏎p=Path('apps/cloudsheep/src/main.rs')",
               "Installing Cloud Sheep on the phone.", "calling emulator_apps_install", "calling emulator_screenshot"]
        let lines = StepFold.lines(many)
        precondition(lines.map(\.shown) == [
            "Looked at the screen ×14", "Checked Preview ×2",
            "running cargo build --release --target aarch64-…",
            "running python3 - <<'PY' from pathlib import Pa…",
            "Installing Cloud Sheep on the phone.", "Installed it", "Looked at the screen",
        ], "The same call in a row is one line with its count, in plain words; a shell command is one short line: \(lines.map(\.shown))")
        // every tool the builder was seen to call reads as what it did, and none as its name
        let tools = ["emulator_screenshot": "Looked at the screen", "emulator_status": "Checked Preview", "emulator_shm_stats": "Checked Preview",
                     "emulator_input_swipe": "Tried it by touch", "emulator_input_multitouch": "Tried it by touch", "emulator_input_tap": "Tried it by touch",
                     "emulator_apps_install": "Installed it", "install_app": "Installed it", "emulator_apps_launch": "Opened it",
                     "emulator_apps_build": "Built it", "emulator_logs": "Read the log", "emulator_apps_list": "Looked at the apps",
                     "emulator_ui_tree": "Read the screen", "something_new": "Used a tool", "a tool": "calling a tool"]
        for (tool, said) in tools { precondition(StepFold.tidy("calling " + tool) == said, "\(tool): \(StepFold.tidy("calling " + tool))") }
        precondition(StepFold.tidy("Calling the owner back") == "Calling the owner back")
        // an install is reported by the builder and then by the Mac: one line, one install
        let once = ["editing main.rs", "calling install_app", "Installing Cloud Sheep on the phone.", "calling emulator_screenshot"]
        precondition(StepFold.lines(once).map(\.shown) == ["editing main.rs", "Installing Cloud Sheep on the phone.", "Looked at the screen"])
        precondition(StepFold.summary(once) == "4 steps · 1 screenshot · 1 install", StepFold.summary(once))
        precondition(StepFold.summary(["calling install_app", "Installing A on the phone.", "calling install_app", "Installing A on the phone."]) == "4 steps · 2 installs")
        precondition(StepFold.summary(["Installing A on the phone.", "Installing A on the phone."]) == "2 steps · 2 installs")
        precondition(lines.map(\.id) == [0, 14, 16, 17, 18, 19, 20], "A line is known by the place of its first step")
        precondition(lines.allSatisfy { !$0.text.contains("\n") && $0.text.count <= 48 })
        precondition(StepFold.summary(many) == "21 steps · 15 screenshots · 2 installs", StepFold.summary(many))
        precondition(StepFold.summary(["Wrote it"]) == "1 step")
        // a short list is drawn whole, running or not
        let few = StepFold.lines(["a", "b", "c"])
        precondition(Array(StepFold.shown(few, steps: 3, running: false, open: false)) == few)
        precondition(!StepFold.folds(count: StepFold.from - 1) && StepFold.folds(count: StepFold.from))
        // a long one: its last three while it runs, none once it has ended (no views for what is hidden), and
        // opened never more than the latest forty
        precondition(StepFold.shown(lines, steps: many.count, running: true, open: false).map(\.id) == [18, 19, 20])
        precondition(StepFold.shown(lines, steps: many.count, running: false, open: false).isEmpty)
        precondition(Array(StepFold.shown(lines, steps: many.count, running: false, open: true)) == lines)
        let long = StepFold.lines((0..<300).map { "step \($0)" })
        precondition(StepFold.shown(long, steps: 300, running: false, open: true).count == StepFold.most)
        precondition(StepFold.shown(long, steps: 300, running: false, open: true).last?.id == 299)
        precondition(StepFold.label(steps: many, lines: lines.count, running: true, open: false) == "21 steps so far")
        precondition(StepFold.label(steps: many, lines: lines.count, running: false, open: false) == StepFold.summary(many))
        precondition(StepFold.label(steps: many, lines: lines.count, running: false, open: true) == "Hide the steps")
        precondition(StepFold.label(steps: [], lines: 300, running: false, open: true) == "Hide the steps · the latest 40 of 300 lines")

        // A build's name, read out of the brief the chat agent gave the builder (the phrasings are the real ones).
        let briefs: [(String, String, String?)] = [
            ("Revise the existing installed Ink & Water app (folder/package inkwater, Study No. 3). Preserve the paper texture and every saved study.", "Ink & Water", "inkwater"),
            ("Retry the requested revision of the existing installed Ink & Water app (folder/package inkwater). The last build stopped early.", "Ink & Water", "inkwater"),
            ("Complete the pending verification and physical install for the existing Ink & Water revision. Do not change the source.", "Ink & Water", nil),
            ("Revise the existing installed Cloud Sheep app (cloudsheep) in its current language, keeping every behaviour.", "Cloud Sheep", "cloudsheep"),
            ("Revise the existing Cloud Sheep app, package cloudsheep, in its existing language. The owner wants the grass to sway less.", "Cloud Sheep", "cloudsheep"),
            ("Finish the existing Cloud Sheep (cloudsheep) grass revision. The last build reported its lines but never installed.", "Cloud Sheep", "cloudsheep"),
            ("Fix two user-reported problems in the current installed Cloud Sheep (cloudsheep) revision, without changing anything else.", "Cloud Sheep", "cloudsheep"),
            ("Complete the standard Cloud Sheep (cloudsheep) installation for the owner's requested fixes and verify it.", "Cloud Sheep", "cloudsheep"),
            ("Make a focused refinement to the existing Cloud Sheep (cloudsheep) app in Rust, starting from the installed source.", "Cloud Sheep", "cloudsheep"),
            ("Fix Cloud Sheep (cloudsheep) so the sheep stop at the fence and never walk off the screen again.", "Cloud Sheep", "cloudsheep"),
            ("Build a small app called Tide Clock that shows the next high and low water for the owner's home port.", "Tide Clock", nil),
            ("Change the colours in package dots so that every dot is easier to tell apart for the owner.", "Dots", "dots"),
        ]
        for (brief, name, package) in briefs {
            let named = BuildName.of(brief)
            precondition(named.name == name && named.package == package && named.asked,
                         "\(brief.prefix(60))… was named \(named.name) (\(named.package ?? "no package"))")
        }
        // a name is left as it is, and is nothing that was asked
        precondition(BuildName.of("Cloud Sheep") == BuildName.Named(name: "Cloud Sheep", package: nil, asked: false))
        precondition(BuildName.of("Habit tracker").name == "Habit tracker")
        // the apps the Mac knows of settle it: by package, then by the name that comes first
        let knownApps = [BuildName.Known(package: "cloudsheep", title: "Cloud Sheep"), BuildName.Known(package: "inkwater", title: "Ink & Water")]
        precondition(BuildName.of("Tune the wind in package cloudsheep so that it gusts more gently than it does today.", known: knownApps).name == "Cloud Sheep")
        precondition(BuildName.of("please make the ink & water brush a little wider than it is now, then show me again", known: knownApps)
                     == BuildName.Named(name: "Ink & Water", package: "inkwater", asked: true))
        // a word of the language is not the app that has it for a name; the app is, where the brief points at it
        let shelf = knownApps + [BuildName.Known(package: "notes", title: "Notes"), BuildName.Known(package: "timer", title: "Timer")]
        let habit = BuildName.of("Build a new habit tracker app for the phone that notes each day the owner kept the habit, with Notes of its own.", known: shelf)
        precondition(habit.name == "Build a new habit tracker app…" && habit.package == nil, habit.name)
        precondition(BuildName.key(appName: nil, named: habit) == nil)
        precondition(BuildName.of("Build a stopwatch with lap timers and a Timer that counts down, as one new program.", known: shelf).package == nil)
        precondition(BuildName.of("Revise the existing Notes app so that each note keeps the day it was written on.", known: shelf)
                     == BuildName.Named(name: "Notes", package: "notes", asked: true))
        precondition(BuildName.of("Fix Timer (timer) so that it rings when the phone is asleep, and keeps ringing.", known: shelf).package == "timer")
        precondition(BuildName.of("Fix the Timer so that it rings when the phone is asleep, and keeps ringing until stopped.", known: shelf).name == "Timer")
        // a new app called something, in the style of one there is, is the new one; a part called something is not the app
        let goat = BuildName.of("Create a new app called Goat Hill, in the style of the existing Cloud Sheep app, with goats.", known: shelf)
        precondition(goat == BuildName.Named(name: "Goat Hill", package: nil, asked: true), "\(goat)")
        precondition(BuildName.of("Revise the existing Cloud Sheep app: add a key called Reset that brings every sheep home.", known: shelf).name == "Cloud Sheep")
        precondition(BuildName.of("Tidy Cloudsheepish things in the cloud sheepfold, and nothing else at all in there today.", known: shelf).package == nil)
        // words every brief uses name no app, and no two apps are one for sharing them
        for brief in ["Create a simple Python app for the Violet phone that counts the glasses of water drunk today.",
                      "Build a new Violet app that tracks water intake through the day and shows a weekly chart.",
                      "Make a package tracking app that lists every parcel on its way to the owner with its carrier.",
                      "Arrange the home screen so the tools come first, and put the folder for games on the second page.",
                      "Build a timer. This app should (optional) ring twice when it ends, and show the time left."] {
            let named = BuildName.of(brief, known: shelf)
            precondition(named.package == nil && named.name.hasSuffix("…") && BuildName.key(appName: nil, named: named) == nil,
                         "\(brief.prefix(40))… was named \(named.name) (\(named.package ?? "no package"))")
        }
        precondition(BuildName.of("Build a new Violet app called Water Log that tracks water intake through the day.").name == "Water Log")
        precondition(BuildName.of("Polish the Python Tutor app so its lessons read well on the small screen of the phone.").name == "Python Tutor")
        // nothing to find: the first words, cut
        let plain = BuildName.of("draw a nice picture of a dog directly on the current canvas in the open drawing program")
        precondition(plain.name == "draw a nice picture of a…" && plain.package == nil && plain.asked, plain.name)
        // two builds are tries at one app whether it is known by its name or its folder
        precondition(BuildName.key(appName: "cloudsheep", named: BuildName.of("Cloud Sheep")) == "cloudsheep")
        precondition(BuildName.key(appName: nil, named: BuildName.of("Cloud Sheep")) == "cloudsheep")
        precondition(BuildName.key(appName: nil, named: BuildName.of(briefs[5].0)) == "cloudsheep")
        precondition(BuildName.key(appName: nil, named: BuildName.of(briefs[2].0)) == "inkwater")
        precondition(BuildName.key(appName: nil, named: plain) == nil, "A build with no name to be found is a try at nothing else")
        precondition(BuildName.firstSentence("The builder stopped before the install was confirmed.\nerror[E0308]: mismatched types") == "The builder stopped before the install was confirmed.")
        precondition(BuildName.firstSentence("It failed. Then more. And more.") == "It failed.")
        precondition(BuildName.rest(of: "It failed.") == nil)
        precondition(BuildName.rest(of: "It failed.\nerror: x") == "error: x")

        // The sidebar: one row for an app that needs you, not one for each failed try.
        func input(_ id: String, _ app: String?, _ status: YourAppsCatalog.BuildStatus) -> YourAppsCatalog.BuildInput {
            YourAppsCatalog.BuildInput(id: id, title: id, status: status, installed: false, app: app)
        }
        let tries = [
            input("s1", "cloudsheep", .failed), input("s2", "cloudsheep", .failed), input("i1", "inkwater", .failed),
            input("s3", "cloudsheep", .done),                       // built: the two before it no longer need you
            input("s4", "cloudsheep", .failed), input("x", nil, .failed), input("s5", "cloudsheep", .stopped),
            input("s6", "cloudsheep", .failed), input("t1", "tideclock", .failed), input("t2", "tideclock", .running),
        ]
        let standing = YourAppsCatalog.needsYou(tries)
        precondition(standing == [
            .init(id: "i1", tries: 1, ids: ["i1"]), .init(id: "x", tries: 1, ids: ["x"]),
            .init(id: "s6", tries: 3, ids: ["s4", "s5", "s6"]),
        ], "\(standing)")
        let listed = YourAppsCatalog.reconcile(builds: tries, inventory: .unpaired).entries.map(\.id)
        precondition(listed == ["t2", "i1", "x", "s6", "s3"], "Your apps holds one entry for each app: \(listed)")
        precondition(YourAppsCatalog.sidebarRows([1, 2, 3]).more == 0)
        precondition(YourAppsCatalog.sidebarRows([1, 2, 3, 4, 5]) == ([1, 2, 3], 2))
        // The sidebar's own rows: what runs, then what was checked and waits to be installed, then what failed
        // (newest first). A waiting build stays until it is installed; one that was stopped is not there.
        typealias Row = (id: String, status: YourAppsCatalog.BuildStatus, waits: Bool)
        func pinned(_ rows: [Row]) -> [String] {
            YourAppsCatalog.pinned(rows, status: { $0.status }, waits: { $0.waits }).map(\.id)
        }
        var rows: [Row] = [("f1", .failed, false), ("w", .done, true), ("installed", .done, false), ("s", .stopped, false),
                           ("r", .running, false), ("f2", .failed, false), ("q", .queued, false)]
        precondition(pinned(rows) == ["r", "q", "w", "f2", "f1"], "\(pinned(rows))")
        rows[1].waits = false   // it was installed
        precondition(pinned(rows) == ["r", "q", "f2", "f1"], "an installed build leaves the list: \(pinned(rows))")
        // the same app on another phone is another app
        let two = [YourAppsCatalog.BuildInput(id: "a", title: "a", status: .failed, deviceID: phoneA, app: "dots"),
                   YourAppsCatalog.BuildInput(id: "b", title: "b", status: .done, deviceID: phoneB, app: "dots")]
        precondition(YourAppsCatalog.needsYou(two).map(\.id) == ["a"])
        // Try again on a build written on this Mac puts the new try in the old one's place in the chat: the tries
        // it took the place of have no card, and still count and are dismissed with it.
        let chain = ["r2": "r1", "r3": "r2"]
        precondition(YourAppsCatalog.earlierTries(of: "r3", replaces: chain) == ["r1", "r2"])
        precondition(YourAppsCatalog.earlierTries(of: "r1", replaces: chain) == [])
        precondition(YourAppsCatalog.earlierTries(of: "a", replaces: ["a": "b", "b": "a"]) == ["b"], "a loop ends")
        let again = [YourAppsCatalog.BuildInput(id: "q0", title: "q0", status: .failed, installed: false, app: "dots"),
                     YourAppsCatalog.BuildInput(id: "r3", title: "r3", status: .failed, installed: false, app: "dots",
                                                earlier: ["r1", "r2"]),
                     YourAppsCatalog.BuildInput(id: "n2", title: "n2", status: .stopped, installed: false, earlier: ["n1"]),
                     YourAppsCatalog.BuildInput(id: "w2", title: "w2", status: .running, installed: false, app: "tide",
                                                earlier: ["w1"])]
        let replaced = YourAppsCatalog.needsYou(again)
        precondition(replaced == [.init(id: "r3", tries: 4, ids: ["q0", "r1", "r2", "r3"]),
                                  .init(id: "n2", tries: 2, ids: ["n1", "n2"])], "\(replaced)")

        // The page of an app follows the build that takes its place in the list.
        typealias Listed = YourAppsCatalog.Listed
        let before = [Listed(id: "installed-cloudsheep", app: "cloudsheep", scope: "emulator"),
                      Listed(id: "f1", app: "tideclock", scope: "emulator"),
                      Listed(id: "old", app: "dots", scope: "emulator")]
        // a change to an installed app was asked for: its entry is now the build
        var after = [Listed(id: "task-9", app: "cloudsheep", scope: "emulator", active: true), before[1], before[2]]
        precondition(YourAppsCatalog.successor(of: "installed-cloudsheep", was: before, now: after) == "task-9")
        // still listed: nothing to follow
        precondition(YourAppsCatalog.successor(of: "f1", was: before, now: after) == nil)
        // a failed build tried again; the same app on the other device is not it, nor is an entry that was there before
        after = [before[0], Listed(id: "f2p", app: "tideclock", scope: "physical:1", active: true),
                 Listed(id: "f2", app: "tideclock", scope: "emulator", active: true), before[2]]
        precondition(YourAppsCatalog.successor(of: "f1", was: before, now: after) == "f2")
        // dismissed, with nothing in its place; and a build with no known app follows nothing
        precondition(YourAppsCatalog.successor(of: "f1", was: before, now: [before[0], before[2]]) == nil)
        let nameless = [Listed(id: "n1", app: nil, scope: "emulator")]
        precondition(YourAppsCatalog.successor(of: "n1", was: nameless, now: [Listed(id: "n2", app: nil, scope: "emulator", active: true)]) == nil)
        // of two that arrived, the one being built
        after = [Listed(id: "d2", app: "dots", scope: "emulator"), Listed(id: "d3", app: "dots", scope: "emulator", active: true)]
        precondition(YourAppsCatalog.successor(of: "old", was: before, now: after) == "d3")
        precondition(StepFold.kept >= StepFold.most)
        print("Your apps catalog reconciliation, persistence, device isolation and open-app tests passed")
    }
}
