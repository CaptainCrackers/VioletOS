// Pure-Foundation host tests for the unified Violet Agent chat architecture:
// 1. One-time migration & deduplication from legacy phones/*/chats.json + mac-chat/* into <support>/chats.json
// 2. Multi-source live turn merging (Mac, emulator, physical Violet) and relaunch persistence without duplicates
// 3. New chat archiving & clean cross-device reset
// 4. Rename & delete on both saved chats AND active current chat
// 5. Reopen/resume deduplication preserving custom title & mission
// 6. UnifiedBuilderPolicy tool exposure, canModifyOS auto-detection (local checkout & os-workspace),
//    and Preview-first / physical-Violet promotion-safety instructions
import Foundation

@main
enum UnifiedChatHost {
    private struct Failure: Error, CustomStringConvertible {
        let message: String
        var description: String { message }
    }

    static func main() throws {
        try testLegacyMigrationAndDeduplication()
        try testLegacyMigrationPreservesIndependentMetadata()
        try testEmptyFolderAndLegacyDistantPastMigration()
        try testMultiSourceLiveTurnMergingAndRelaunch()
        try testNewChatArchivingAndEmptyNoOp()
        try testRenameAndDeleteSavedAndCurrentChats()
        try testReopenAndMacResumeDeduplication()
        try testWhenItWasSaidSurvives()
        try testWordsTakenBackLeaveNoChat()
        try testUnifiedBuilderPolicyAndOSWorkspaceDetection()
        print("UnifiedChatHost: all tests passed")
    }

    private static func check(
        _ condition: @autoclosure () throws -> Bool,
        _ message: @autoclosure () -> String,
        file: StaticString = #file,
        line: UInt = #line
    ) throws {
        if !(try condition()) {
            throw Failure(message: "\(file):\(line): assertion failed: \(message())")
        }
    }

    private static func makeTempDir(tag: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("violet-unified-chat-\(tag)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return url
    }

    // Legacy on-disk structures matching pre-unification phones/*/chats.json & mac-chat/current-chat.json
    private struct LegacySavedBlob: Codable {
        var chats: [ChatRecord]
        var since: Date
        var mission: String?
        var live: ChatRecord?
    }

    private struct LegacyMacLine: Codable {
        let id: String
        let user: Bool
        let text: String
        let at: Date
    }

    // MARK: - 1. Migration & Dedup

    private static func testLegacyMigrationAndDeduplication() throws {
        let fm = FileManager.default
        let support = try makeTempDir(tag: "migrate")
        defer { try? fm.removeItem(at: support) }

        let emuKey = String(repeating: "a", count: 64)
        let physKey = String(repeating: "b", count: 64)
        let emuDir = support.appendingPathComponent("phones/\(emuKey)", isDirectory: true)
        let physDir = support.appendingPathComponent("phones/\(physKey)", isDirectory: true)
        let macDir = support.appendingPathComponent("mac-chat", isDirectory: true)
        try fm.createDirectory(at: emuDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: physDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: macDir, withIntermediateDirectories: true)

        let now = Date()
        let idA = UUID()
        let idB = UUID()
        let idB_dup = UUID()
        let idC = UUID()
        let idD = UUID()

        let recA_plain = ChatRecord(
            id: idA,
            title: "Build counter",
            started: now.addingTimeInterval(-600),
            ended: now.addingTimeInterval(-500),
            lines: [SavedLine(user: true, text: "build counter"), SavedLine(user: false, text: "done")]
        )
        let recA_sameID_richer = ChatRecord(
            id: idA,
            title: "Tap Counter",
            started: now.addingTimeInterval(-600),
            ended: now.addingTimeInterval(-490),
            lines: [SavedLine(user: true, text: "build counter"), SavedLine(user: false, text: "done")],
            mission: "m-counter"
        )
        let recB_plain = ChatRecord(
            id: idB,
            title: "Build a timer",
            started: now.addingTimeInterval(-400),
            ended: now.addingTimeInterval(-300),
            lines: [SavedLine(user: true, text: "build timer"), SavedLine(user: false, text: "timer ready")]
        )
        let recB_contentDup_richer = ChatRecord(
            id: idB_dup,
            title: "My Custom Timer",
            started: now.addingTimeInterval(-405),
            ended: now.addingTimeInterval(-295),
            lines: [SavedLine(user: true, text: "build timer"), SavedLine(user: false, text: "timer ready")],
            mission: "m-timer"
        )
        let recC = ChatRecord(
            id: idC,
            title: "Battery check",
            started: now.addingTimeInterval(-350),
            ended: now.addingTimeInterval(-250),
            lines: [SavedLine(user: true, text: "check battery"), SavedLine(user: false, text: "85%")]
        )
        let recD = ChatRecord(
            id: idD,
            title: "Mac chat note",
            started: now.addingTimeInterval(-450),
            ended: now.addingTimeInterval(-420),
            lines: [SavedLine(user: true, text: "mac note"), SavedLine(user: false, text: "noted")]
        )

        let emuLive = ChatRecord(
            id: UUID(),
            title: "Edit home screen",
            started: now.addingTimeInterval(-120),
            ended: now.addingTimeInterval(-60),
            lines: [SavedLine(user: true, text: "edit home screen"), SavedLine(user: false, text: "editing in Preview")],
            mission: "m-home"
        )
        let physLive = ChatRecord(
            id: UUID(),
            title: "Phone question",
            started: now.addingTimeInterval(-180),
            ended: now.addingTimeInterval(-150),
            lines: [SavedLine(user: true, text: "what time is it"), SavedLine(user: false, text: "3pm")]
        )

        let encoder = JSONEncoder()
        try encoder.encode(LegacySavedBlob(
            chats: [recA_plain, recB_plain],
            since: now.addingTimeInterval(-200),
            mission: "m-home",
            live: emuLive
        )).write(to: emuDir.appendingPathComponent("chats.json"))

        try encoder.encode(LegacySavedBlob(
            chats: [recA_sameID_richer, recB_contentDup_richer, recC],
            since: now.addingTimeInterval(-280),
            mission: nil,
            live: physLive
        )).write(to: physDir.appendingPathComponent("chats.json"))

        try encoder.encode(LegacySavedBlob(
            chats: [recD],
            since: .distantPast,
            mission: nil,
            live: nil
        )).write(to: macDir.appendingPathComponent("chats.json"))

        try encoder.encode([
            LegacyMacLine(id: "mac-1", user: true, text: "unpaired mac question", at: now.addingTimeInterval(-220)),
            LegacyMacLine(id: "mac-2", user: false, text: "mac answer", at: now.addingTimeInterval(-210)),
        ]).write(to: macDir.appendingPathComponent("current-chat.json"))

        let store = ChatStore(folder: support)
        let unifiedFile = support.appendingPathComponent("chats.json")
        try check(fm.fileExists(atPath: unifiedFile.path), "unified <support>/chats.json must be written on migration")

        // Newest live thread (`emuLive`) stays active; older distinct live threads (`physLive`, `mac-chat/current-chat.json`)
        // are archived into `chats` so ZERO history is lost.
        try check(store.live?.title == "Edit home screen", "newest legacy live must remain active live")
        try check(store.mission == "m-home", "winning live mission must be preserved")
        try check(store.chats.count == 6, "expected 4 deduped saved chats + 2 older live threads, got \(store.chats.count)")

        // Verify richer duplicate resolution (recA_sameID_richer & recB_contentDup_richer).
        let mergedA = store.chats.first { $0.id == idA }
        try check(mergedA?.mission == "m-counter" && mergedA?.title == "Tap Counter", "same-ID dedup must keep richer record")
        let timerMatches = store.chats.filter { $0.lines.first?.text == "build timer" }
        try check(timerMatches.count == 1, "content-signature dedup must collapse duplicate records")
        try check(timerMatches.first?.title == "My Custom Timer" && timerMatches.first?.mission == "m-timer",
                  "content dedup must preserve richer custom title and mission")

        // Verify strict descending chronological order by `ended`.
        for i in 1..<store.chats.count {
            try check(store.chats[i - 1].ended >= store.chats[i].ended, "chats must be sorted newest ended first")
        }
        try check(store.since >= now.addingTimeInterval(-201), "unified since should reflect latest legacy since")

        // Deleting a migrated chat MUST stay deleted on reload (one-time migration).
        store.delete(idD)
        try check(store.chats.count == 5, "delete must remove migrated chat")
        let reloaded = ChatStore(folder: support)
        try check(reloaded.chats.count == 5, "deleted migrated chat must NOT resurrect on reload")
        try check(!reloaded.chats.contains(where: { $0.id == idD }), "deleted chat ID must remain absent")
    }

    private static func testLegacyMigrationPreservesIndependentMetadata() throws {
        for sameID in [false, true] {
            for reversed in [false, true] {
                let support = try makeTempDir(tag: "independent-metadata")
                defer { try? FileManager.default.removeItem(at: support) }
                let folder = support.appendingPathComponent("phones/synthetic")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let date = Date(timeIntervalSince1970: 1_790_000_000)
                let lines = [SavedLine(user: true, text: "build timer"), SavedLine(user: false, text: "timer ready")]
                let custom = ChatRecord(id: UUID(), title: "My renamed timer", started: date, ended: date, lines: lines)
                let mission = ChatRecord(id: sameID ? custom.id : UUID(), title: ChatStore.title("build timer"),
                    started: date, ended: date.addingTimeInterval(1), lines: lines, mission: "m-timer")
                let legacy = LegacySavedBlob(chats: reversed ? [mission, custom] : [custom, mission], since: date, mission: nil)
                try JSONEncoder().encode(legacy).write(to: folder.appendingPathComponent("chats.json"))
                let migrated = ChatStore(folder: support)
                try check(migrated.chats.count == 1, "duplicate copies must migrate into one chat")
                try check(migrated.chats.first?.title == custom.title && migrated.chats.first?.mission == "m-timer",
                          "migration must preserve independent custom title and mission for same/different IDs in either input order")
                try check(migrated.chats.first?.lines == lines, "metadata merging must preserve messages")
                let reloaded = ChatStore(folder: support)
                try check(reloaded.chats == migrated.chats, "merged metadata must survive relaunch")
            }
        }
    }

    private static func testEmptyFolderAndLegacyDistantPastMigration() throws {
        let fm = FileManager.default
        let emptySupport = try makeTempDir(tag: "empty")
        defer { try? fm.removeItem(at: emptySupport) }

        let emptyStore = ChatStore(folder: emptySupport)
        try check(emptyStore.chats.isEmpty && emptyStore.live == nil && emptyStore.since == .distantPast,
                  "fresh empty support dir must start clean")
        try check(!fm.fileExists(atPath: emptySupport.appendingPathComponent("chats.json").path),
                  "empty store with no legacy files should not eagerly write chats.json")

        // Legacy store with archived chats and `since == .distantPast`: unified `since` advances past latest `ended`.
        let legacySupport = try makeTempDir(tag: "distant-past")
        defer { try? fm.removeItem(at: legacySupport) }
        let phoneDir = legacySupport.appendingPathComponent("phones/" + String(repeating: "c", count: 64), isDirectory: true)
        try fm.createDirectory(at: phoneDir, withIntermediateDirectories: true)
        let pastEnded = Date().addingTimeInterval(-120)
        try JSONEncoder().encode(LegacySavedBlob(
            chats: [ChatRecord(id: UUID(), title: "Old", started: pastEnded.addingTimeInterval(-30), ended: pastEnded,
                               lines: [SavedLine(user: true, text: "hi")])],
            since: .distantPast,
            mission: nil,
            live: nil
        )).write(to: phoneDir.appendingPathComponent("chats.json"))

        let migrated = ChatStore(folder: legacySupport)
        try check(migrated.chats.count == 1, "archived chat migrated")
        try check(migrated.since > .distantPast, "since must advance past .distantPast when archived chats exist")
    }

    // MARK: - 2. Multi-Source Live Merging & Relaunch Persistence

    /// A chat taken up again is dated anew, put away, merged and opened by the next launch: when each line was first
    /// said, and so whose ChatGPT account it belongs to, stays with it.
    private static func testWhenItWasSaidSurvives() throws {
        let support = try makeTempDir(tag: "said")
        defer { try? FileManager.default.removeItem(at: support) }
        let before = Date().addingTimeInterval(-1000), boundary = before.addingTimeInterval(500)
        func old(_ lines: [SavedLine]) -> [SavedLine] { lines.filter { $0.text == "old words" } }
        func check(_ lines: [SavedLine], _ what: String) throws {
            try Self.check(!old(lines).isEmpty && old(lines).allSatisfy { ($0.said ?? .distantPast) < boundary }, "\(what): \(lines)")
        }
        // dated anew by MacChat.resume, beside a new line
        let now = Date().addingTimeInterval(1)
        let again = UnifiedChatSourceLine(id: "r1", user: true, text: "old words", at: now, sourceKey: "mac", saidAt: before)
        let new = UnifiedChatSourceLine(id: "n1", user: true, text: "new words", at: now.addingTimeInterval(1), sourceKey: "mac")
        ChatStore(folder: support).syncSource(key: "mac", lines: [again, new])
        let store = ChatStore(folder: support)
        try check(store.unifiedLiveLines, "the next launch")
        try Self.check(store.unifiedLiveLines.last?.said == new.at, "a new line was said when it is dated")
        // the window's own copies, put away with it
        let shown = store.unifiedLiveLines.enumerated().map { i, l in
            SavedLine(user: l.user, text: l.text, at: now.addingTimeInterval(5), lineID: "persisted-x-\(i)", saidAt: l.said ?? .distantPast)
        }
        store.newChat(fromLines: shown + [SavedLine(user: true, text: "old words", at: now, lineID: "elsewhere", saidAt: before)])
        try check(store.chats[0].lines, "put away")
        try check(ChatStore(folder: support).chats[0].lines, "and saved")
        try check(DeviceCoexistence.conversationContext(sourceKey: "mac", lines: store.chats[0].lines), "what an agent is given")
        // one line kept in two places was said when the older says
        let a = SavedLine(user: true, text: "old words", at: before), b = SavedLine(user: true, text: "old words", at: now)
        try check(ChatStore.mergeLines(base: [a], incoming: [b]), "merged")
        try check(ChatStore.mergeArchiveLines(base: [a], incoming: [SavedLine(user: true, text: "old words", at: now, lineID: "z")]), "merged by id")
        // lines saved before this was kept say nothing of it
        let legacy = try JSONDecoder().decode(SavedLine.self, from: Data(#"{"user":true,"text":"hi"}"#.utf8))
        try Self.check(legacy.said == nil, "nobody knows when")
    }

    /// The first message of a chat, shown and then taken back because nobody got it, is not kept as said.
    private static func testWordsTakenBackLeaveNoChat() throws {
        let support = try makeTempDir(tag: "takenback")
        defer { try? FileManager.default.removeItem(at: support) }
        let store = ChatStore(folder: support)
        func line(_ id: String) -> UnifiedChatSourceLine { .init(id: id, user: true, text: "first", at: Date(), sourceKey: "mac") }
        store.syncSource(key: "mac", lines: [line("1")])
        store.syncSource(key: "mac", lines: [])
        try check(store.live == nil && store.unifiedLiveLines.isEmpty, "nothing stands as sent")
        let again = ChatStore(folder: support)
        try check(again.live == nil, "nor after a relaunch")
        again.syncSource(key: "mac", lines: [line("2")])
        try check(again.live?.lines.count == 1, "sent again, it stands once: \(String(describing: again.live?.lines))")
        // a chat with anything else in it stays
        let next = ChatStore(folder: support)
        next.syncSource(key: "mac", lines: [])
        next.syncSource(key: "mac", lines: [line("2")])
        next.syncSource(key: "mac", lines: [])
        try check(next.live?.lines.count == 1, "what was there at launch stays")
    }

    private static func testMultiSourceLiveTurnMergingAndRelaunch() throws {
        let fm = FileManager.default
        let support = try makeTempDir(tag: "multisource")
        defer { try? fm.removeItem(at: support) }

        let physKey = String(repeating: "d", count: 64)
        let physSource = "physical:\(physKey)"
        let store = ChatStore(folder: support)
        let base = Date().addingTimeInterval(-60)

        let p1 = UnifiedChatSourceLine(id: "p1", user: true, text: "Hey Bro, check home", at: base.addingTimeInterval(1), sourceKey: physSource)
        let p2 = UnifiedChatSourceLine(id: "p2", user: false, text: "Checking Preview", at: base.addingTimeInterval(2), sourceKey: physSource)
        let m1 = UnifiedChatSourceLine(id: "m1", user: true, text: "Add a weather widget", at: base.addingTimeInterval(3), sourceKey: "mac")
        let e1 = UnifiedChatSourceLine(id: "e1", user: false, text: "Built and verified in Preview", at: base.addingTimeInterval(4), sourceKey: "emulator")
        let p3 = UnifiedChatSourceLine(id: "p3", user: true, text: "yes", at: base.addingTimeInterval(5), sourceKey: physSource)
        let m2 = UnifiedChatSourceLine(id: "m2", user: true, text: "yes", at: base.addingTimeInterval(6), sourceKey: "mac")

        store.syncSource(key: physSource, lines: [p1, p2, p3])
        store.syncSource(key: "mac", lines: [m1, m2])
        store.syncSource(key: "emulator", lines: [e1])
        // Re-syncing repeatedly must never duplicate any line, including repeated `"yes"` turns.
        store.syncSource(key: physSource, lines: [p1, p2, p3])
        store.syncSource(key: "mac", lines: [m1, m2])

        let expected = [
            "Hey Bro, check home",
            "Checking Preview",
            "Add a weather widget",
            "Built and verified in Preview",
            "yes",
            "yes",
        ]
        try check(store.live?.lines.map(\.text) == expected, "interleaved multi-source lines must merge chronologically: \(store.live?.lines.map(\.text) ?? [])")

        // Relaunch from disk + simulated SQLite `.distantPast` restore + `MacChat` reload.
        let relaunched = ChatStore(folder: support)
        try check(relaunched.live?.lines.map(\.text) == expected, "relaunched live must preserve all 6 lines")

        relaunched.syncSource(key: physSource, lines: [
            UnifiedChatSourceLine(id: "sqlite-1", user: true, text: "Hey Bro, check home", at: .distantPast, sourceKey: physSource),
            UnifiedChatSourceLine(id: "sqlite-2", user: false, text: "Checking Preview", at: .distantPast, sourceKey: physSource),
        ])
        relaunched.syncSource(key: "mac", lines: [m1, m2])
        let p4 = UnifiedChatSourceLine(id: "p4", user: false, text: "Shipped to Preview", at: base.addingTimeInterval(7), sourceKey: physSource)
        relaunched.syncSource(key: physSource, lines: [
            UnifiedChatSourceLine(id: "sqlite-1", user: true, text: "Hey Bro, check home", at: .distantPast, sourceKey: physSource),
            UnifiedChatSourceLine(id: "sqlite-2", user: false, text: "Checking Preview", at: .distantPast, sourceKey: physSource),
            p4,
        ])
        try check(relaunched.live?.lines.map(\.text) == expected + ["Shipped to Preview"],
                  "SQLite .distantPast + MacChat reload + new turn must not duplicate: \(relaunched.live?.lines.map(\.text) ?? [])")
    }

    // MARK: - 3. New Chat Archiving & Reset

    private static func testNewChatArchivingAndEmptyNoOp() throws {
        let fm = FileManager.default
        let support = try makeTempDir(tag: "newchat")
        defer { try? fm.removeItem(at: support) }

        let store = ChatStore(folder: support)
        let t0 = Date()
        store.syncSource(key: "physical:abc", lines: [
            UnifiedChatSourceLine(id: "u1", user: true, text: "Make a habit tracker", at: t0.addingTimeInterval(1), sourceKey: "physical:abc"),
        ])
        store.syncSource(key: "mac", lines: [
            UnifiedChatSourceLine(id: "a1", user: false, text: "Prototyping in Preview", at: t0.addingTimeInterval(2), sourceKey: "mac"),
        ])
        store.takeOn("m-apps", missionTitle: "Habit Tracker")

        let persistedID = store.live?.id.uuidString ?? "live"
        let uiLines = [
            SavedLine(user: true, text: "Make a habit tracker", at: t0.addingTimeInterval(1), lineID: "persisted-\(persistedID)-0"),
            SavedLine(user: false, text: "Prototyping in Preview", at: t0.addingTimeInterval(2), lineID: "a1"),
        ]
        store.newChat(fromLines: uiLines, startedAt: t0.addingTimeInterval(1), missionTitle: "Habit Tracker")

        try check(store.chats.count == 1, "newChat must archive unified thread")
        try check(store.chats[0].lines.count == 2, "newChat must not duplicate persisted/live lines")
        try check(store.chats[0].title == "Habit Tracker" && store.chats[0].mission == "m-apps", "mission metadata archived")
        try check(store.live == nil && store.mission == nil && store.currentTitleOverride == nil, "active state cleared")
        try check(store.since > t0, "since advanced past prior turns")

        // Calling newChat when empty must be a no-op.
        store.newChat(fromLines: [])
        try check(store.chats.count == 1, "empty newChat must not archive empty record")

        // New turns after newChat start a fresh active thread and archive via newChatFromLive().
        let t1 = store.since.addingTimeInterval(0.05)
        store.syncSource(key: "emulator", lines: [
            UnifiedChatSourceLine(id: "e2", user: true, text: "Fresh chat prompt", at: t1, sourceKey: "emulator"),
        ])
        try check(store.live?.lines.map(\.text) == ["Fresh chat prompt"], "post-newChat turn starts fresh live")
        store.newChatFromLive()
        try check(store.chats.count == 2 && store.chats[0].title == "Fresh chat prompt", "newChatFromLive archives fresh thread")
        try check(ChatStore(folder: support).chats.count == 2, "archived chats persist across reload")
    }

    // MARK: - 4. Rename & Delete (Saved AND Current)

    private static func testRenameAndDeleteSavedAndCurrentChats() throws {
        let fm = FileManager.default
        let support = try makeTempDir(tag: "renamedel")
        defer { try? fm.removeItem(at: support) }

        let store = ChatStore(folder: support)
        let t0 = Date().addingTimeInterval(-30)
        store.syncSource(key: "mac", lines: [
            UnifiedChatSourceLine(id: "m1", user: true, text: "Redesign the lock screen", at: t0, sourceKey: "mac"),
        ])

        store.renameCurrent(to: "   ")
        try check(store.currentTitleOverride == nil, "blank renameCurrent must be ignored")

        store.renameCurrent(to: "  Home Screen Redesign  ")
        try check(store.currentTitleOverride == "Home Screen Redesign", "renameCurrent updates currentTitleOverride")
        try check(store.live?.title == "Home Screen Redesign", "renameCurrent updates live title")

        let reloaded1 = ChatStore(folder: support)
        try check(reloaded1.currentTitleOverride == "Home Screen Redesign" && reloaded1.live?.title == "Home Screen Redesign",
                  "current title override must survive reload")

        reloaded1.newChatFromLive()
        try check(reloaded1.chats.count == 1 && reloaded1.chats[0].title == "Home Screen Redesign",
                  "archiving must preserve renamed current title")

        let savedID = reloaded1.chats[0].id
        reloaded1.rename(savedID, to: "Lock Screen Notes")
        try check(reloaded1.chats[0].title == "Lock Screen Notes", "saved chat rename works")

        // Start a second active chat, rename it, then discard it via deleteCurrent().
        let t1 = reloaded1.since
        reloaded1.syncSource(key: "physical:xyz", lines: [
            UnifiedChatSourceLine(id: "p1", user: true, text: "Throwaway question", at: t1, sourceKey: "physical:xyz"),
        ])
        reloaded1.renameCurrent(to: "Temp Active Chat")
        try check(reloaded1.live != nil, "active chat present before deleteCurrent")

        Thread.sleep(forTimeInterval: 0.01)
        reloaded1.deleteCurrent()
        try check(reloaded1.live == nil && reloaded1.currentTitleOverride == nil && reloaded1.mission == nil,
                  "deleteCurrent clears active chat state")
        try check(reloaded1.chats.count == 1, "deleteCurrent must NOT archive discarded active chat")
        try check(reloaded1.since > t1, "deleteCurrent advances since")
        // Re-syncing the old pre-delete line must NOT resurrect the deleted active chat.
        reloaded1.syncSource(key: "physical:xyz", lines: [
            UnifiedChatSourceLine(id: "p1", user: true, text: "Throwaway question", at: t1, sourceKey: "physical:xyz"),
        ])
        try check(reloaded1.live == nil, "pre-delete line must not resurrect active chat")

        let reloaded2 = ChatStore(folder: support)
        try check(reloaded2.live == nil && reloaded2.chats.count == 1 && reloaded2.chats[0].title == "Lock Screen Notes",
                  "deleteCurrent and saved rename persist across reload")

        reloaded2.delete(savedID)
        try check(reloaded2.chats.isEmpty && ChatStore(folder: support).chats.isEmpty,
                  "saved chat delete persists across reload")
    }

    // MARK: - 5. Reopen & Mac Resume Deduplication

    private static func testReopenAndMacResumeDeduplication() throws {
        let fm = FileManager.default
        let support = try makeTempDir(tag: "reopen")
        defer { try? fm.removeItem(at: support) }

        let store = ChatStore(folder: support)
        let t0 = Date().addingTimeInterval(-30)
        store.syncSource(key: "mac", lines: [
            UnifiedChatSourceLine(id: "r1", user: true, text: "First question", at: t0, sourceKey: "mac"),
            UnifiedChatSourceLine(id: "r2", user: false, text: "First answer", at: t0.addingTimeInterval(1), sourceKey: "mac"),
            UnifiedChatSourceLine(id: "r3", user: true, text: "Second question", at: t0.addingTimeInterval(2), sourceKey: "mac"),
        ])
        store.takeOn("m-custom", missionTitle: "Default Mission")
        store.renameCurrent(to: "Custom Session")
        store.newChatFromLive(missionTitle: "Default Mission")
        let customID = store.chats[0].id

        let reopened = store.reopen(customID, missionTitle: "Default Mission")
        try check(reopened != nil, "reopen must return archived record")
        try check(store.chats.isEmpty, "reopen removes record from saved list")
        try check(store.live?.lines.count == 3, "reopen restores lines into active live")
        try check(store.currentTitleOverride == "Custom Session", "reopen preserves custom title")
        try check(store.mission == "m-custom", "reopen preserves mission")

        // Simulate `MacChat.resume(r.lines)` + one new follow-up message.
        let now = store.since.addingTimeInterval(0.01)
        store.syncSource(key: "mac", lines: [
            UnifiedChatSourceLine(id: "new-r1", user: true, text: "First question", at: now.addingTimeInterval(0.001), sourceKey: "mac"),
            UnifiedChatSourceLine(id: "new-r2", user: false, text: "First answer", at: now.addingTimeInterval(0.002), sourceKey: "mac"),
            UnifiedChatSourceLine(id: "new-r3", user: true, text: "Second question", at: now.addingTimeInterval(0.003), sourceKey: "mac"),
            UnifiedChatSourceLine(id: "new-follow", user: true, text: "continue", at: now.addingTimeInterval(1.0), sourceKey: "mac"),
        ])
        try check(store.live?.lines.map(\.text) == ["First question", "First answer", "Second question", "continue"],
                  "reopened MacChat.resume must not duplicate leading reopened block")
    }

    // MARK: - 6. Unified Builder Policy + OS Workspace Detection

    private static func testUnifiedBuilderPolicyAndOSWorkspaceDetection() throws {
        let base = "BASE_INSTRUCTIONS"
        let osWorkspacePath = "/tmp/support/os-workspace"

        // Physical phone turn with bundled emulator + writable os-workspace -> unifiedBuilder + OS tools!
        let physUnified = UnifiedBuilderPolicy.configuration(
            hasEmulatorCapability: true,
            isEmulatorTarget: false,
            effectiveLocalRepo: nil,
            osWorkspaceURL: osWorkspacePath,
            hasPairedPhysicalPhone: true,
            baseInstructions: base
        )
        try check(physUnified.hasEmulator, "physical turn with emulator available must have hasEmulator=true")
        try check(physUnified.attachEmulatorTools, "physical turn with emulator available must attach emulator tools")
        try check(physUnified.canModifyOS, "writable os-workspace must enable canModifyOS=true even when effectiveLocalRepo is nil")
        try check(physUnified.audience == .unifiedBuilder, "expected .unifiedBuilder audience")
        try check(physUnified.osWorkspacePath == osWorkspacePath, "expected osWorkspacePath resolved")
        try check(physUnified.instructions.contains("Preview"), "instructions must direct Preview-first verification")
        try check(physUnified.instructions.contains("Send to Violet") || physUnified.instructions.contains("physical"),
                  "instructions must mention physical Violet safety")
        try check(physUnified.instructions.contains(osWorkspacePath), "instructions must include writable OS workspace path")

        let unifiedToolNames = Set(CapabilityCatalog.codexTools(for: physUnified.audience).compactMap { $0["name"] as? String })
        for required in [
            "emulator_status",
            "emulator_os_build_app",
            "emulator_apps_hotswap",
            "emulator_apps_rollback",
            "emulator_os_reset",
            "emulator_apps_build",
            "emulator_apps_install",
            "emulator_apps_launch",
            "emulator_screenshot",
            "emulator_ui_tree",
            "emulator_ui_region_color",
            "emulator_input_tap",
            "emulator_logs",
            "emulator_apps_list",
        ] {
            try check(unifiedToolNames.contains(required), "missing unified builder tool \(required)")
        }
        try check(!unifiedToolNames.contains("emulator_disk_reset"), "builder must never expose emulator_disk_reset")

        // Physical phone turn with emulator capability but NO checkout and NO os-workspace -> emulatorBuilder + preview tools.
        let physPreviewOnly = UnifiedBuilderPolicy.configuration(
            hasEmulatorCapability: true,
            isEmulatorTarget: false,
            effectiveLocalRepo: nil,
            osWorkspaceURL: nil,
            hasPairedPhysicalPhone: true,
            baseInstructions: base
        )
        try check(physPreviewOnly.attachEmulatorTools && !physPreviewOnly.canModifyOS, "expected emulator tools without OS modify")
        try check(physPreviewOnly.audience == .emulatorBuilder, "expected .emulatorBuilder when no OS workspace exists")

        // No emulator capability anywhere -> base instructions only.
        let noEmulator = UnifiedBuilderPolicy.configuration(
            hasEmulatorCapability: false,
            isEmulatorTarget: false,
            effectiveLocalRepo: "/tmp/repo",
            osWorkspaceURL: nil,
            hasPairedPhysicalPhone: true,
            baseInstructions: base
        )
        try check(!noEmulator.hasEmulator && !noEmulator.attachEmulatorTools && !noEmulator.canModifyOS && noEmulator.instructions == base,
                  "without emulator capability, builder falls back cleanly")

        // Voice/Bro `emulator_capability` call gate allows physical Violet when emulator or os-workspace is available.
        try check(
            UnifiedBuilderPolicy.shouldAllowEmulatorCapabilityCall(
                hasEmulatorCapability: true, isEmulatorTarget: false, osWorkspaceAvailable: false
            ),
            "physical target with emulator capability should allow emulator capability call"
        )
        try check(
            UnifiedBuilderPolicy.shouldAllowEmulatorCapabilityCall(
                hasEmulatorCapability: false, isEmulatorTarget: false, osWorkspaceAvailable: true
            ),
            "physical target with os-workspace should allow emulator capability call"
        )
        try check(
            !UnifiedBuilderPolicy.shouldAllowEmulatorCapabilityCall(
                hasEmulatorCapability: false, isEmulatorTarget: false, osWorkspaceAvailable: false
            ),
            "should disallow emulator capability call when neither emulator nor os-workspace is available"
        )

        // Seeded <support>/os-workspace on disk auto-detects as modifiable even without local checkout or stockRuntime.
        let fm = FileManager.default
        let support = try makeTempDir(tag: "osws")
        defer { try? fm.removeItem(at: support) }
        let wsRoot = support.appendingPathComponent("os-workspace", isDirectory: true)
        try fm.createDirectory(at: wsRoot.appendingPathComponent("apps/open/home/src"), withIntermediateDirectories: true)
        try fm.createDirectory(at: wsRoot.appendingPathComponent("tools"), withIntermediateDirectories: true)
        try Data("fn main() {}\n".utf8).write(to: wsRoot.appendingPathComponent("apps/open/home/src/main.rs"))
        try Data("#!/usr/bin/env python3\n".utf8).write(to: wsRoot.appendingPathComponent("tools/violet_emu.py"))

        let tc = HermeticToolchain(fixed: HermeticToolchainContext(
            environment: [:],
            bundleURL: nil,
            support: support,
            repo: nil,
            hasLocalCheckout: false,
            stockRuntime: nil,
            workspaceTemplate: nil
        ))
        try check(tc.osWorkspace.isSeeded, "seeded <support>/os-workspace must report isSeeded=true")
        try check(tc.osWorkspace.canModify, "seeded <support>/os-workspace must report canModify=true")
        try check(tc.osWorkspace.components() == ["home"], "must discover apps/open/home in os-workspace")
    }
}
