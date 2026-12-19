// Pure-Foundation host tests of the Mac's chats (VioletAgent/UnifiedChatStore.swift) and of the builder policy:
// 1. A chat is one file, chats/<id>.json: it round-trips, its lines only grow, a damaged file is skipped and left.
// 2. Files of earlier versions (chats.json, mac-chat/current-chat.json, phones/*/typed-chat, phones/*/chats.json)
//    are neither read nor deleted; mac-chat/waiting-builds.json becomes cards once.
// 3. Each chat keeps its model; a new chat starts on the one picked last.
// 4. Each chat keeps its own files folder, chats/<id>/, for as long as it is: not shared, not cleared by New chat,
//    deleted with the chat.
// 5. UnifiedBuilderPolicy tool exposure, canModifyOS auto-detection (local checkout & os-workspace),
//    and Preview-first / physical-Violet promotion-safety instructions
import Foundation

@main
enum UnifiedChatHost {
    private struct Failure: Error, CustomStringConvertible {
        let message: String
        var description: String { message }
    }

    static func main() throws {
        try testRecordRoundTripsAndLinesOnlyGrow()
        try testDamagedFileIsSkippedAndLeft()
        try testEarlierFilesAreNotReadNorDeleted()
        try testEarlierWaitingBuildsBecomeCardsOnce()
        try testEachChatKeepsItsModel()
        try testEachChatKeepsItsOwnFolder()
        try testRenameDeleteAndTheCurrentChatAcrossRelaunch()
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

    private static func line(_ id: String, _ text: String, user: Bool = true, at: Double = 1_750_000_000) -> ChatFile.Line {
        ChatFile.Line(id: id, user: user, text: text, at: Date(timeIntervalSince1970: at))
    }

    private static func write(_ text: String, _ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private static func read(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }

    // MARK: - 1. One file a chat

    private static func testRecordRoundTripsAndLinesOnlyGrow() throws {
        let support = try makeTempDir(tag: "record")
        defer { try? FileManager.default.removeItem(at: support) }
        let store = ChatStore(folder: support)
        try check(store.currentID == nil && store.chats.isEmpty && store.live == nil, "a new Mac has no chat")
        let id = store.newChat()
        try check(ChatStore.validID(id), "a chat's id is a lowercase UUID")
        try check(!FileManager.default.fileExists(atPath: support.appendingPathComponent("chats/\(id).json").path),
                  "an empty chat leaves no file")
        var phoned = line("2", "from the phone")
        phoned.via = "phone"; phoned.from = "key"; phoned.mid = String(repeating: "a", count: 32)
        store.setLines([line("1", "Make me a timer"), phoned, line("3", "Here it is.", user: false)], chat: id)
        let card = ChatFile.Card(id: "b1", title: "Timer", name: "timer", stage: "installed", preview: .installed,
                                 words: "Ready in Preview.", at: Date(timeIntervalSince1970: 1_750_000_100))
        store.setCards([card], chat: id)
        try check(store.file(id)?.cardsRev == 1, "a change to the cards counts one")
        store.setCards([card], chat: id)
        try check(store.file(id)?.cardsRev == 1, "the same cards again change nothing")

        let again = ChatStore(folder: support)
        // (a time read back may differ in its last binary digit: kept as seconds since 1970, made as since 2001)
        func plain(_ f: ChatFile?) -> ChatFile? {
            guard var f else { return nil }
            f.started = Date(timeIntervalSince1970: (f.started.timeIntervalSince1970 * 1000).rounded())
            f.updated = Date(timeIntervalSince1970: (f.updated.timeIntervalSince1970 * 1000).rounded())
            return f
        }
        try check(plain(again.file(id)) == plain(store.file(id)), "a record round-trips")
        try check(again.currentID == id && again.live?.lines.map(\.text) == ["Make me a timer", "from the phone", "Here it is."],
                  "the current chat is the same after a relaunch")
        try check(again.file(id)?.lines[1].via == "phone" && again.file(id)?.lines[1].mid == phoned.mid, "where a line came from is kept")
        try check(again.file(id)?.title == "Make me a timer", "the first words name it")

        // a line that was written keeps its words; lines are added after it
        again.setLines([line("1", "Changed"), phoned, line("3", "Here it is.", user: false), line("4", "Thanks")], chat: id)
        try check(again.file(id)?.lines.map(\.text) == ["Make me a timer", "from the phone", "Here it is.", "Thanks"],
                  "lines only grow, and a line never changes once written")
    }

    private static func testDamagedFileIsSkippedAndLeft() throws {
        let support = try makeTempDir(tag: "damaged")
        defer { try? FileManager.default.removeItem(at: support) }
        let store = ChatStore(folder: support)
        let id = store.newChat()
        store.setLines([line("1", "kept")], chat: id)
        let damaged = support.appendingPathComponent("chats/0a0a0a0a-0000-4000-8000-000000000001.json")
        try write("{ not json", damaged)
        let misnamed = support.appendingPathComponent("chats/not-a-chat.json")
        try write(String(data: try Data(contentsOf: support.appendingPathComponent("chats/\(id).json")), encoding: .utf8)!, misnamed)
        let again = ChatStore(folder: support)
        try check(again.newestFirst.map(\.id) == [id], "a damaged or misnamed file is skipped")
        try check(read(damaged) == "{ not json" && read(misnamed) != nil, "and left where it is")
    }

    // MARK: - 2. Earlier versions

    private static func testEarlierFilesAreNotReadNorDeleted() throws {
        let support = try makeTempDir(tag: "earlier")
        defer { try? FileManager.default.removeItem(at: support) }
        let old: [String: String] = [
            "chats.json": #"{"chats":[{"id":"3F2504E0-4F89-11D3-9A0C-0305E82C3301","title":"Old","started":0,"ended":1,"lines":[{"user":true,"text":"old words"}]}]}"#,
            "mac-chat/current-chat.json": #"[{"id":"m1","user":true,"text":"old mac words","at":0}]"#,
            "mac-chat/chats.json": #"[]"#,
            "phones/abc/typed-chat/current-chat.json": #"[{"id":"p1","user":true,"text":"old phone words","at":0}]"#,
            "phones/abc/chats.json": #"{"chats":[]}"#,
        ]
        for (name, text) in old { try write(text, support.appendingPathComponent(name)) }
        let store = ChatStore(folder: support)
        try check(store.chats.isEmpty && store.live == nil && store.newestFirst.isEmpty, "old chats are not carried over")
        let id = store.newChat()
        store.setLines([line("1", "new words")], chat: id)
        store.newChat()
        _ = ChatStore(folder: support)
        for (name, text) in old { try check(read(support.appendingPathComponent(name)) == text, "\(name) is left as it was") }
    }

    private static func testEarlierWaitingBuildsBecomeCardsOnce() throws {
        let support = try makeTempDir(tag: "waiting")
        defer { try? FileManager.default.removeItem(at: support) }
        let built = support.appendingPathComponent("mac-builds/timer-ab12cd/target/python/timer")
        try write("#!/usr/bin/env python3\n", built)
        struct Waiting: Encodable {
            var id: String, title: String, brief: String, name: String, started: Date, ended: Date?
            var folder: String, built: String, steps: [String], phoneKey: String?, previewOnly: Bool?
        }
        let preview = "a1b2c3", handset = "d4e5f6"
        let waiting = [
            Waiting(id: "w1", title: "Timer", brief: "A timer", name: "timer", started: Date(timeIntervalSince1970: 1_750_000_000), ended: nil,
                    folder: support.appendingPathComponent("mac-builds/timer-ab12cd").path, built: built.path, steps: [], phoneKey: nil, previewOnly: nil),
            Waiting(id: "w2", title: "Gone", brief: "", name: "gone", started: Date(), ended: nil, folder: "/nowhere", built: "/nowhere/gone",
                    steps: [], phoneKey: nil, previewOnly: true),
            // on its way to a handset when the app quit: the handset's, never Preview's
            Waiting(id: "w3", title: "Handset's", brief: "", name: "timer", started: Date(), ended: nil,
                    folder: support.appendingPathComponent("mac-builds/timer-ab12cd").path, built: built.path, steps: [], phoneKey: handset, previewOnly: nil),
        ]
        // in 1.3.9 the window showed Preview's own chat whenever Preview was paired: most waiting apps are there
        let inPreview = [
            Waiting(id: "p1", title: "Notes", brief: "Notes", name: "notes", started: Date(timeIntervalSince1970: 1_750_000_050), ended: nil,
                    folder: support.appendingPathComponent("mac-builds/timer-ab12cd").path, built: built.path, steps: [], phoneKey: preview, previewOnly: nil),
        ]
        let previewFile = support.appendingPathComponent("phones/\(preview)/typed-chat/waiting-builds.json")
        try FileManager.default.createDirectory(at: previewFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(inPreview).write(to: previewFile)
        let handsetFile = support.appendingPathComponent("phones/\(handset)/typed-chat/waiting-builds.json")
        try FileManager.default.createDirectory(at: handsetFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode([Waiting(id: "h1", title: "Phone's", brief: "", name: "timer", started: Date(), ended: nil,
                                          folder: "/x", built: built.path, steps: [], phoneKey: handset, previewOnly: nil)]).write(to: handsetFile)
        let file = support.appendingPathComponent("mac-chat/waiting-builds.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(waiting).write(to: file)   // as the version before this one wrote it
        let before = try Data(contentsOf: file)

        let store = ChatStore(folder: support)
        try check(store.newestFirst.isEmpty && !FileManager.default.fileExists(atPath: support.appendingPathComponent("chats/state.json").path),
                  "reading the chats writes nothing")
        // with Preview's key not known (its keys unread), only the Mac's own chat is read, and Preview's waits
        try check(store.takeEarlierBuilds(previewKey: nil), "the Mac's own are taken")
        try check(store.newestFirst.first?.cards.map(\.id) == ["w1"], "only what was for Preview")
        let relaunched = ChatStore(folder: support)
        try check(relaunched.takeEarlierBuilds(previewKey: preview), "Preview's own are taken when its key is known")
        try check(relaunched.newestFirst.flatMap { $0.cards.map(\.id) }.sorted() == ["p1", "w1"], "each once, and none of a handset's")
        try check(relaunched.currentID == nil, "the chat they are in is not made the current one")
        try check(!ChatStore(folder: support).takeEarlierBuilds(previewKey: preview), "and they are looked for once")
        for file in relaunched.newestFirst { relaunched.delete(UUID(uuidString: file.id)!) }
        try check(ChatStore(folder: support).newestFirst.isEmpty, "deleted, they do not come back")
        // a fresh look on a Mac where they were read: the chat is the same card again
        try FileManager.default.removeItem(at: support.appendingPathComponent("chats"))
        let fresh = ChatStore(folder: support)
        fresh.takeEarlierBuilds(previewKey: nil)
        let chat = fresh.newestFirst.first
        try check(chat?.title == "Earlier builds" && chat?.cards.map(\.id) == ["w1"], "each that can still be installed is a card in a chat")
        try check(chat?.cards.first?.stage == "waiting" && chat?.cards.first?.preview == .waiting && chat?.cards.first?.built == built.path,
                  "and it waits, with its checked file")
        try check((try? Data(contentsOf: file)) == before, "the old file is left")
        try check((try? Data(contentsOf: previewFile)) != nil && (try? Data(contentsOf: handsetFile)) != nil, "and so are the devices'")
    }

    // MARK: - 3. A model for each chat

    private static func testEachChatKeepsItsModel() throws {
        let support = try makeTempDir(tag: "model")
        defer { try? FileManager.default.removeItem(at: support) }
        let store = ChatStore(folder: support)
        try check(store.currentModel == nil, "nothing picked: as this Mac was set up")
        let first = store.newChat()
        store.setModel(.local)
        store.setLines([line("1", "on Inkling")], chat: first)
        try check(store.currentModel == .local && store.file(first)?.model == .local, "the pick is this chat's")
        let second = store.newChat()
        try check(store.currentModel == .local, "a new chat starts on the model picked last")
        let chatGPT = ChatModelPick(kind: "chatgpt", model: "gpt-x", effort: "high")
        store.setModel(chatGPT)
        store.setLines([line("2", "on ChatGPT")], chat: second)
        try check(store.file(first)?.model == .local && store.file(second)?.model == chatGPT, "each chat keeps its own")
        store.makeCurrent(first)
        try check(store.currentModel == .local, "going back, the old chat's model is the one it had")
        store.setModel(chatGPT)
        try check(store.file(first)?.model == chatGPT, "a Local chat may go to ChatGPT")
        store.setModel(.local)
        try check(store.file(first)?.model == .local, "and back")
        let again = ChatStore(folder: support)
        try check(again.file(first)?.model == .local && again.file(second)?.model == chatGPT && again.modelForNewChat == .local,
                  "kept across a relaunch, and the next new chat starts on the last pick")

        // nothing picked: the model that answered its first line is the chat's, and a later sign-in moves nothing
        let fresh = try makeTempDir(tag: "model-pinned")
        defer { try? FileManager.default.removeItem(at: fresh) }
        let unpicked = ChatStore(folder: fresh)
        let chat = unpicked.newChat()
        try check(unpicked.currentModel == nil, "a chat nobody picked for")
        unpicked.fix(.local, chat: chat)
        unpicked.setLines([line("1", "private words")], chat: chat)
        try check(unpicked.file(chat)?.model == .local && unpicked.currentModel == .local, "its first line fixes it on who answered")
        unpicked.fix(chatGPT, chat: chat)
        try check(unpicked.file(chat)?.model == .local, "and it is not changed by what would answer now")
        try check(unpicked.modelForNewChat == .local, "a new chat starts on it, until the owner picks")
        try check(ChatStore(folder: fresh).file(chat)?.model == .local, "kept on disk")
        let next = unpicked.newChat()
        try check(unpicked.file(next)?.model == .local, "the next chat starts on it")
    }

    // MARK: - 4. A folder for each chat

    private static func testEachChatKeepsItsOwnFolder() throws {
        let support = try makeTempDir(tag: "folders")
        defer { try? FileManager.default.removeItem(at: support) }
        let fm = FileManager.default
        let store = ChatStore(folder: support)
        let a = store.newChat()
        guard let aFolder = store.folder(of: a) else { throw Failure(message: "a chat has a folder") }
        try check(aFolder.standardizedFileURL.path == support.appendingPathComponent("chats/\(a)").standardizedFileURL.path, "chats/<id>/")
        try write("picture", aFolder.appendingPathComponent("attachments/one.png"))
        store.setLines([line("1", "look at this")], chat: a)
        let b = store.newChat()
        try check(store.folder(of: b) != aFolder, "each chat has its own")
        try check(read(aFolder.appendingPathComponent("attachments/one.png")) == "picture", "New chat clears nothing of the chat before")
        try write("other", store.folder(of: b)!.appendingPathComponent("scratch/x.txt"))
        store.setLines([line("2", "another")], chat: b)
        store.makeCurrent(a)
        try check(read(store.folder(of: a)!.appendingPathComponent("attachments/one.png")) == "picture", "reopened, its files are there")
        try check(store.folder(of: "../a") == nil && store.folder(of: "A0A0A0A0-0000-4000-8000-000000000001") == nil,
                  "only a chat's own id names a folder")
        store.delete(UUID(uuidString: b)!)
        try check(!fm.fileExists(atPath: support.appendingPathComponent("chats/\(b)").path)
                  && !fm.fileExists(atPath: support.appendingPathComponent("chats/\(b).json").path), "deleting a chat deletes its folder")
        try check(fm.fileExists(atPath: aFolder.appendingPathComponent("attachments/one.png").path), "and no other")
        // a chat left with nothing said in it goes, with what was put in its folder
        let c = store.newChat()
        try write("unsent", store.folder(of: c)!.appendingPathComponent("attachments/u.txt"))
        store.makeCurrent(a)
        try check(!fm.fileExists(atPath: support.appendingPathComponent("chats/\(c)").path), "an empty chat left behind goes whole")
    }

    // MARK: rename, delete, and the current chat across a relaunch

    private static func testRenameDeleteAndTheCurrentChatAcrossRelaunch() throws {
        let support = try makeTempDir(tag: "rename")
        defer { try? FileManager.default.removeItem(at: support) }
        let store = ChatStore(folder: support)
        var told = 0
        store.onChanged = { told += 1 }
        let first = store.newChat()
        try check(told == 1, "a phone that follows the current chat is told of a new one")
        store.setLines([line("1", "First thread")], chat: first)
        store.renameCurrent(to: "Pinned Notes")
        let second = store.newChat()
        try check(store.chats.map(\.title) == ["Pinned Notes"], "the chat before is listed under its name")
        store.rename(UUID(uuidString: first)!, to: "Archived Notes")
        try check(ChatStore(folder: support).file(first)?.title == "Archived Notes" && ChatStore(folder: support).file(first)?.titled == true,
                  "a rename is kept")
        // a chat with nothing said yet stays the current one across a relaunch (its folder is the same chat's)
        try write("x", store.folder(of: second)!.appendingPathComponent("attachments/a.txt"))
        let relaunched = ChatStore(folder: support)
        try check(relaunched.currentID == second && relaunched.live == nil, "the empty current chat is still the current one")
        store.setLines([line("2", "Throwaway")], chat: second)
        store.deleteCurrent()
        try check(store.currentID == nil && store.live == nil && store.chats.map(\.title) == ["Archived Notes"], "deleting the current chat")
        store.delete(UUID(uuidString: first)!)
        let reloaded = ChatStore(folder: support)
        try check(reloaded.chats.isEmpty && reloaded.live == nil && reloaded.newestFirst.isEmpty, "both are gone for good")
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
