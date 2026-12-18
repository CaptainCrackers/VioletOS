// Host test for what the Mac app says this Mac can do (VioletAgent/MacGuidance.swift): each setup tile's verdict,
// the list under the Local choice, the line under the tiles, the line at the top of Settings → Models and the
// refusal before a download that does not fit. A table over chip, memory, free disk, installed and ChatGPT, with
// the exact sentences, and one rule for all of them: a memory figure and a disk figure are never mistaken for
// each other. Run by `make test-unit` on a Mac.
import Foundation

var failures = 0
func check(_ ok: @autoclosure () -> Bool, _ what: @autoclosure () -> String, line: Int = #line) {
    if !ok() { failures += 1; print("FAIL (line \(line)): \(what())") }
}
func same(_ got: String, _ want: String, _ what: @autoclosure () -> String, line: Int = #line) {
    check(got == want, "\(what())\n   got: \(got)\n  want: \(want)", line: line)
}
func same(_ got: [String], _ want: [String], _ what: @autoclosure () -> String, line: Int = #line) {
    check(got == want, "\(what())\n   got: \(got)\n  want: \(want)", line: line)
}

/// Every "N GB" in a sentence says what it measures, right after the number: memory, free disk space, or a download.
/// (In the list under the Local choice a size stands after the name it belongs to: "Speech · 3.9 GB · …".)
func figuresAreNamed(_ sentence: String) -> Bool {
    let allowed = [" of memory", " of free disk space", " free", " download"]
    var rest = Substring(sentence)
    while let found = rest.range(of: " GB") {
        let after = rest[found.upperBound...]
        let sized = rest[..<found.lowerBound].contains("·") && (after.isEmpty || after.hasPrefix(" ·"))
        if !sized && !allowed.contains(where: after.hasPrefix) { return false }
        rest = after
    }
    return true
}

@main
struct MacGuidanceHost {
    static let gb: UInt64 = 1 << 30
    static let noChatGPT = "This copy of Violet Agent can’t connect to ChatGPT."

    struct Row {
        var silicon: Bool
        var memory: Int
        var free: Int64?
        var installed: Bool
        var chatGPT: ChatGPTState

        var facts: MacFacts {
            MacFacts(appleSilicon: silicon, memoryBytes: UInt64(memory) * gb, freeBytes: free, localInstalled: installed)
        }
        var name: String {
            "\(silicon ? "Apple silicon" : "Intel") \(memory) GB, \(free.map { "\($0 / 1_000_000_000) GB free" } ?? "free space unknown"), "
                + "\(installed ? "installed" : "not installed"), ChatGPT \(chatGPT)"
        }

        /// why the local models cannot be had here, written out as the owner reads it
        var localReason: (tile: String, whole: String)? {
            if !silicon { return ("Needs a Mac with Apple silicon.", "Local models need a Mac with Apple silicon.") }
            if memory < 32 {
                return ("Needs 32 GB of memory. This Mac has \(memory) GB of memory.",
                        "Local models need 32 GB of memory. This Mac has \(memory) GB of memory.")
            }
            if !installed, let free, free < 24_000_000_000 {
                return ("Needs 24 GB of free disk space. This Mac has \(free / 1_000_000_000) GB free.",
                        "Local models need 24 GB of free disk space. This Mac has \(free / 1_000_000_000) GB free.")
            }
            return nil
        }
        var diskShort: Bool { silicon && memory >= 32 && localReason != nil }
        var hasChatGPT: Bool { chatGPT != .unavailable }
        var tight: String { memory == 32 ? " Close big apps if memory runs short." : "" }
        /// Settings → Models on a Mac the local models cannot run on: what ChatGPT does there
        func instead(_ answers: String) -> String {
            switch chatGPT {
            case .unavailable: return ""
            case .signedIn: return " " + answers
            default: return " Connect ChatGPT to chat here."
            }
        }
    }

    static func main() {
        table()
        pictured()
        diskBeforeDownload()
        if failures > 0 { print("\(failures) failure(s)"); exit(1) }
        print("ok: what this Mac can do, in one place")
    }

    // MARK: the table

    static func table() {
        var rows: [Row] = []
        let macs: [(Bool, Int)] = [(false, 32), (true, 8), (true, 16), (true, 18), (true, 24), (true, 32), (true, 36), (true, 64)]
        for (silicon, memory) in macs {
            for free in [9_000_000_000, 24_000_000_000, nil] as [Int64?] {
                for installed in [false, true] {
                    for chatGPT in [ChatGPTState.signedIn("me@example.com"), .signedOut, .unavailable] {
                        rows.append(Row(silicon: silicon, memory: memory, free: free, installed: installed, chatGPT: chatGPT))
                    }
                }
            }
        }
        check(rows.count == 144, "the whole table")
        for row in rows { one(row) }
    }

    static func one(_ row: Row) {
        let guidance = MacGuidance.check(row.facts, chatGPT: row.chatGPT)
        let reason = row.localReason
        var said: [String] = []

        // the verdicts and what stands chosen
        check(guidance.local.ok == (reason == nil), "\(row.name): local verdict")
        check((guidance.local == .tight) == (reason == nil && row.memory == 32), "\(row.name): only 32 GB is close to the limit")
        check(guidance.chatGPT.ok == row.hasChatGPT, "\(row.name): ChatGPT verdict")
        let support = LocalSupport.check(row.facts)
        let stands = OnboardingScreen.resolve(nil, support: support, chatGPT: row.chatGPT)
        let expected: ModelPath? = reason == nil ? (row.hasChatGPT ? .both : .local) : (row.hasChatGPT ? .chatGPT : nil)
        check(stands == expected, "\(row.name): what stands chosen (got \(String(describing: stands)))")

        // each tile's second line
        let local = guidance.tileLine(.local), cloud = guidance.tileLine(.chatGPT), both = guidance.tileLine(.both)
        same(local, reason?.tile ?? (row.installed ? "Works on this Mac. Already installed."
                                                   : "Works on this Mac. Private, no account. A 21.2 GB download."),
             "\(row.name): Local tile")
        let cloudWant: String
        switch row.chatGPT {
        case .unavailable: cloudWant = noChatGPT
        case .signedIn: cloudWant = "Works on this Mac. Connected as me@example.com."
        default: cloudWant = "Works on this Mac. Uses your ChatGPT plan."
        }
        same(cloud, cloudWant, "\(row.name): ChatGPT tile")
        same(both, reason?.tile ?? (row.hasChatGPT ? (row.installed ? "Works on this Mac. ChatGPT and the local models together."
                                                                    : "Works on this Mac. ChatGPT now, local once downloaded.")
                                                   : noChatGPT),
             "\(row.name): Both tile")
        said += [local, cloud, both]
        // a tile says it works exactly when it can be chosen
        let screen = OnboardingScreen(support: support, chatGPT: row.chatGPT, pick: stands, localInstalled: row.installed, memoryGB: row.memory)
        for path in ModelPath.allCases {
            check(screen.line(for: path).hasPrefix("Works on this Mac.") == screen.available(path), "\(row.name): \(path) says it works only if it can be chosen")
            same(screen.line(for: path), guidance.tileLine(path), "\(row.name): the screen's tile is the guidance's")
        }

        // the list under the Local choice
        let list = ["Inkling 2 Mini · 17.3 GB · answers", "Speech · 3.9 GB · hears and speaks"]
        let listed = reason == nil && !row.installed
        same(guidance.installList, listed ? list : [], "\(row.name): the list is there exactly when Local can be installed")
        for pick in [ModelPath.local, .both] {
            check(guidance.downloads(for: pick) == listed, "\(row.name): \(pick) downloads what is listed")
        }
        check(!guidance.downloads(for: .chatGPT) && !guidance.downloads(for: nil), "\(row.name): ChatGPT alone, or nothing, downloads nothing")
        // the list is the same whatever is chosen, so no tile changes height with the choice
        for pick in [ModelPath.local, .chatGPT, .both, nil] as [ModelPath?] {
            let drawn = OnboardingScreen(support: support, chatGPT: row.chatGPT, pick: pick, localInstalled: row.installed, memoryGB: row.memory)
            same(drawn.installList, guidance.installList, "\(row.name): the list does not come and go with the choice")
            for path in ModelPath.allCases {
                same(drawn.line(for: path), guidance.tileLine(path), "\(row.name): nor does a tile's line")
            }
        }
        said += list

        // the line under the tiles, for every choice that can be made here
        if reason == nil {
            let localLine = guidance.summary(for: .local)
            same(localLine, "You get text and voice chat, answered here by Inkling 2 Mini." + row.tight, "\(row.name): Local chosen")
            said.append(localLine)
            if row.hasChatGPT {
                let bothLine = guidance.summary(for: .both)
                same(bothLine, (row.installed ? "You get text and voice chat. ChatGPT takes the harder turns, local the rest."
                                              : "You get text and voice chat. ChatGPT answers until the local models arrive.") + row.tight,
                     "\(row.name): Both chosen")
                said.append(bothLine)
            }
        }
        if row.hasChatGPT {
            let cloudLine = guidance.summary(for: .chatGPT)
            same(cloudLine, "You get text and voice chat, answered by ChatGPT."
                 + (row.diskShort ? " Free some disk space to add the local models." : ""), "\(row.name): ChatGPT chosen")
            said.append(cloudLine)
        }
        if stands == nil {
            let nothing = guidance.summary(for: nil)
            same(nothing, "Nothing can answer on this Mac yet."
                 + (row.diskShort ? " Free some disk space to add the local models." : " You can still open the app and pair a phone."),
                 "\(row.name): nothing can be chosen")
            check(screen.primaryTitle == "Continue anyway", "\(row.name): the app still opens")
            said.append(nothing)
        }
        // the screen always has its line, and it is the guidance's
        same(screen.message.text, guidance.summary(for: stands), "\(row.name): the line under the tiles is always filled")
        check(!screen.message.text.isEmpty, "\(row.name): never an empty line")
        // it says what you get, in two lines at most, and never repeats why a greyed tile cannot be chosen
        for pick in [ModelPath.local, .chatGPT, .both, nil] as [ModelPath?] {
            let line = guidance.summary(for: pick)
            check(line.count <= MacGuidance.summaryLimit, "\(row.name): the line under the tiles fits its room (\(line.count)): \(line)")
            check(line.hasPrefix("You get ") || line.hasPrefix("Nothing can answer on this Mac yet."), "\(row.name): it says what you get: \(line)")
            check(!line.contains(" GB") && !line.contains("Apple silicon") && !line.contains("can’t connect"),
                  "\(row.name): the tiles carry the reason, the line does not say it again: \(line)")
            check(!line.contains("or use ChatGPT"), "\(row.name): never \"or use ChatGPT\": \(line)")
        }

        // the line at the top of Settings → Models
        let page = guidance.modelsPageLine()
        let pageWant: String
        if !row.silicon {
            pageWant = "Local models need a Mac with Apple silicon." + row.instead("ChatGPT answers on this one.")
        } else if row.memory < 32 {
            pageWant = "This Mac has \(row.memory) GB of memory. Local models need 32 GB of memory and will not run here."
                + row.instead("ChatGPT answers instead.")
        } else {
            let runs = row.memory == 32 ? "This Mac has 32 GB of memory: Inkling 2 Mini and Speech run here, close to the limit."
                                        : "This Mac has \(row.memory) GB of memory: Inkling 2 Mini and Speech both run here."
            pageWant = row.diskShort ? "\(runs) Local models need 24 GB of free disk space. This Mac has 9 GB free." : runs
        }
        same(page, pageWant, "\(row.name): Settings → Models")
        said.append(page)
        check(page.contains("ChatGPT answers") == (row.chatGPT.signedIn && (!row.silicon || row.memory < 32)),
              "\(row.name): ChatGPT is said to answer only when it is connected: \(page)")

        // Settings → Models does not start a download this Mac cannot run: today's rule, in setup's words
        let everything: Set<ModelInstallUnit> = [.inkling, .speechStack]
        for units in [everything, [.inkling], [.speechStack]] as [Set<ModelInstallUnit>] {
            let refused = guidance.installRefusal(units, snapshot: snapshot(.idle), freeBytes: 400_000_000_000)
            if !row.silicon {
                check(refused == "Local models need a Mac with Apple silicon.", "\(row.name): Install refused for the chip (got \(refused ?? "nil"))")
            } else if row.memory < 32 && !units.contains(.inkling) {
                // the memory floor is Inkling's: Speech alone installs (Voice with ChatGPT as the brain)
                check(refused == nil, "\(row.name): Speech alone installs under the floor (got \(refused ?? "nil"))")
            } else if row.memory < 32 {
                check(refused == "Local models need 32 GB of memory. This Mac has \(row.memory) GB of memory.",
                      "\(row.name): Install refused for memory (got \(refused ?? "nil"))")
            } else if !row.diskShort {
                check(refused == nil, "\(row.name): a Mac that runs them, with room, installs (got \(refused ?? "nil"))")
            }
            if let refused { said.append(refused) }
        }
        // a Mac that cannot run them is refused whatever its disk; one that can is refused only for room
        let cannotRun = !row.silicon || row.memory < 32
        check((guidance.installRefusal(everything, snapshot: snapshot(.resumable), freeBytes: nil) != nil) == cannotRun,
              "\(row.name): Resume and Retry are refused exactly where the local models cannot run")

        // no sentence lets a memory figure be read as disk, or the reverse
        for sentence in said {
            check(figuresAreNamed(sentence), "\(row.name): every GB figure says what it measures: \(sentence)")
            check(!sentence.contains("is the way"), "\(row.name): never \"ChatGPT is the way\": \(sentence)")
            if !row.hasChatGPT, sentence != noChatGPT, !sentence.hasSuffix(noChatGPT) {
                check(!sentence.contains("ChatGPT"), "\(row.name): ChatGPT is not offered where it cannot connect: \(sentence)")
            }
        }
        if row.diskShort {
            for sentence in [local, both, page] {
                check(sentence.contains("24 GB of free disk space") && sentence.contains("This Mac has 9 GB free"),
                      "\(row.name): low disk says free space twice: \(sentence)")
            }
            for sentence in [local, both, guidance.summary(for: stands)] {
                check(!sentence.contains("memory"), "\(row.name): low disk does not speak of memory: \(sentence)")
            }
            check(guidance.summary(for: stands).contains("Free some disk space"), "\(row.name): the line says what to free")
        }
        if row.silicon, row.memory < 32 {
            check(!guidance.summary(for: stands).contains("free") && !guidance.summary(for: stands).contains("Free"),
                  "\(row.name): low memory is not something to free space for")
            for sentence in [local, both, page] {
                check(sentence.contains("32 GB of memory") && sentence.contains("\(row.memory) GB of memory") && !sentence.contains("free"),
                      "\(row.name): low memory says memory twice and nothing of free space: \(sentence)")
            }
        }
    }

    // MARK: the Macs in the pictures

    static func pictured() {
        // 512 GB of memory and 15.9 GB free, as seen: the sentence that read as memory
        let big = MacGuidance.check(MacFacts(appleSilicon: true, memoryBytes: 512 * gb, freeBytes: 15_900_000_000), chatGPT: .signedOut)
        same(big.tileLine(.local), "Needs 24 GB of free disk space. This Mac has 15 GB free.", "512 GB Mac, low disk: Local tile")
        same(big.summary(for: .chatGPT), "You get text and voice chat, answered by ChatGPT. Free some disk space to add the local models.",
             "512 GB Mac, low disk: the line under the tiles")
        same(big.modelsPageLine(), "This Mac has 512 GB of memory: Inkling 2 Mini and Speech both run here. "
             + "Local models need 24 GB of free disk space. This Mac has 15 GB free.", "512 GB Mac, low disk: Settings → Models")

        let small = MacGuidance.check(MacFacts(appleSilicon: true, memoryBytes: 16 * gb, freeBytes: 400_000_000_000), chatGPT: .signedOut)
        same(small.tileLine(.local), "Needs 32 GB of memory. This Mac has 16 GB of memory.", "16 GB Mac: Local tile")
        same(small.tileLine(.chatGPT), "Works on this Mac. Uses your ChatGPT plan.", "16 GB Mac: ChatGPT tile")
        same(small.summary(for: .chatGPT), "You get text and voice chat, answered by ChatGPT.", "16 GB Mac: the line under the tiles")
        same(small.modelsPageLine(), "This Mac has 16 GB of memory. Local models need 32 GB of memory and will not run here. "
             + "Connect ChatGPT to chat here.", "16 GB Mac, ChatGPT not connected: Settings → Models")
        let connected = MacGuidance.check(MacFacts(appleSilicon: true, memoryBytes: 16 * gb, freeBytes: 400_000_000_000), chatGPT: .signedIn(nil))
        same(connected.modelsPageLine(), "This Mac has 16 GB of memory. Local models need 32 GB of memory and will not run here. "
             + "ChatGPT answers instead.", "16 GB Mac, ChatGPT connected: Settings → Models")
        same(small.installRefusal([.inkling, .speechStack], snapshot: snapshot(.idle), freeBytes: 400_000_000_000) ?? "nil",
             "Local models need 32 GB of memory. This Mac has 16 GB of memory.", "16 GB Mac: Install all downloads nothing")
        let nothing = MacGuidance.check(MacFacts(appleSilicon: true, memoryBytes: 16 * gb, freeBytes: 400_000_000_000), chatGPT: .unavailable)
        same(nothing.summary(for: nil), "Nothing can answer on this Mac yet. You can still open the app and pair a phone.", "16 GB Mac, no ChatGPT")

        let floor = MacGuidance.check(MacFacts(appleSilicon: true, memoryBytes: 32 * gb, freeBytes: 400_000_000_000), chatGPT: .signedOut)
        same(floor.summary(for: .both), "You get text and voice chat. ChatGPT answers until the local models arrive. "
             + "Close big apps if memory runs short.", "32 GB Mac: Both chosen")

        let roomy = MacGuidance.check(MacFacts(appleSilicon: true, memoryBytes: 64 * gb, freeBytes: 400_000_000_000), chatGPT: .signedOut)
        same(roomy.tileLine(.local), "Works on this Mac. Private, no account. A 21.2 GB download.", "64 GB Mac: Local tile")
        same(roomy.installList, ["Inkling 2 Mini · 17.3 GB · answers", "Speech · 3.9 GB · hears and speaks"], "64 GB Mac: the list")
        same(roomy.summary(for: .local), "You get text and voice chat, answered here by Inkling 2 Mini.", "64 GB Mac: Local chosen")

        // the sizes are the installer's own numbers
        same(MacGuidance.downloads.map(\.size), ["17.3 GB", "3.9 GB"], "sizes come from ModelInstallCatalog")
        check(MacGuidance.size(ModelInstallCatalog.estimatedInklingBytes) == "17.3 GB"
              && MacGuidance.size(ModelInstallCatalog.estimatedSpeechBytes) == "3.9 GB", "and are written in decimal GB")

        // the tile's total is the list's two sizes added up, as the owner would add them
        let tenths = MacGuidance.downloads.map { Int((Double($0.size.dropLast(3))! * 10).rounded()) }.reduce(0, +)
        same(MacGuidance.totalSize, String(format: "%.1f GB", Double(tenths) / 10), "the total is the sum of the two lines under it")
        check(roomy.tileLine(.local).contains("A \(MacGuidance.totalSize) download.") && MacGuidance.totalSize == ModelInstallCatalog.downloadSize,
              "the tile and Settings → Models say that total")

        // a Mac with unusual memory is counted as it is sold
        check(MacGuidance.gigabytes(memory: 34_359_738_368) == 32 && MacGuidance.gigabytes(memory: 18 * gb) == 18, "memory in GB")
        let unknown = MacGuidance(support: .supported, chatGPT: .signedOut)
        same(unknown.modelsPageLine(), "Inkling 2 Mini and Speech both run here.", "memory not known: nothing made up")
    }

    // MARK: room on the disk before a download starts

    static func snapshot(_ mode: ModelInstallFixtureMode) -> ModelInstallSnapshot {
        let installed: Set<ModelInstallUnit>
        switch mode {
        case .ready, .stopped: installed = [.inkling, .speechStack]
        case .failed, .resumable, .cancelled: installed = [.speechStack]
        case .idle, .downloading: installed = []
        }
        let coordinator = ModelInstallCoordinator(executor: FixtureModelInstallExecutor(installedUnits: installed))
        coordinator.applyFixture(mode)
        return coordinator.snapshot
    }

    static func diskBeforeDownload() {
        let both: Set<ModelInstallUnit> = [.inkling, .speechStack]
        // the figures: a first install is LocalSupport's; one alone is its files and the installer's reserve
        check(MacGuidance.spaceNeeded(both) == 24_000_000_000, "both together: the 24 GB of a first install")
        check(MacGuidance.spaceNeeded([.inkling]) == 17_335_000_000 + (1 << 30), "Inkling alone: what its installer asks for")
        check(MacGuidance.spaceNeeded([.speechStack]) == 3_900_000_000 + (1 << 30), "Speech alone")
        check(MacGuidance.spaceNeeded([.inkling], downloadedBytes: 5_200_000_000) == 12_135_000_000 + (1 << 30), "what is here took its share")
        check(MacGuidance.spaceNeeded([]) == 0 && MacGuidance.spaceNeeded([.inkling], downloadedBytes: 99_000_000_000) == 0, "nothing to bring, nothing needed")

        // the refusals, word for word
        func refusal(_ units: Set<ModelInstallUnit>, free: Int64?, downloaded: Int64 = 0) -> String? {
            MacGuidance.spaceRefusal(units, downloadedBytes: downloaded, freeBytes: free)?.message
        }
        check(refusal(both, free: 15_900_000_000) == "Local models need 24 GB of free disk space. This Mac has 15 GB free. Free some space, then try again.",
              "Install all, 15.9 GB free (got \(refusal(both, free: 15_900_000_000) ?? "nil"))")
        check(refusal([.inkling], free: 9_000_000_000) == "Inkling 2 Mini needs 19 GB of free disk space. This Mac has 9 GB free. Free some space, then try again.",
              "Inkling, 9 GB free (got \(refusal([.inkling], free: 9_000_000_000) ?? "nil"))")
        check(refusal([.speechStack], free: 2_000_000_000) == "Speech needs 5 GB of free disk space. This Mac has 2 GB free. Free some space, then try again.",
              "Speech, 2 GB free (got \(refusal([.speechStack], free: 2_000_000_000) ?? "nil"))")
        check(refusal([.inkling], free: 9_000_000_000, downloaded: 5_200_000_000)
              == "Inkling 2 Mini needs 14 GB of free disk space. This Mac has 9 GB free. Free some space, then try again.", "a resume counts what is here")
        check(refusal(both, free: 24_000_000_000) == nil && refusal(both, free: 23_999_999_999) != nil, "24 GB free is enough, a byte less is not")
        check(refusal([.inkling], free: 18_500_000_000) == nil && refusal([.speechStack], free: 5_000_000_000) == nil, "what fits is not refused")
        check(refusal(both, free: nil) == nil && refusal([], free: 0) == nil, "unknown free space, or nothing to bring: no refusal")
        for free in stride(from: Int64(0), through: 25_000_000_000, by: 333_333_333) {
            for units in [both, [.inkling], [.speechStack]] as [Set<ModelInstallUnit>] {
                guard let refused = MacGuidance.spaceRefusal(units, freeBytes: free) else { continue }
                check(refused.freeGB < refused.needGB, "what is free always reads as less than what is needed (\(refused.sentence))")
                check(figuresAreNamed(refused.message) && !refused.message.contains("memory"), "a disk refusal speaks only of free space: \(refused.message)")
            }
        }

        // from the Models page: what is already here needs nothing, and a part download counts
        func page(_ units: Set<ModelInstallUnit>, _ mode: ModelInstallFixtureMode, free: Int64?) -> String? {
            MacGuidance.spaceRefusal(installing: units, snapshot: snapshot(mode), freeBytes: free)?.message
        }
        check(MacGuidance.missing(snapshot(.idle)) == both && MacGuidance.missing(snapshot(.ready)).isEmpty
              && MacGuidance.missing(snapshot(.resumable)) == [.inkling], "what is still to bring")
        check(page(both, .idle, free: 15_900_000_000) == "Local models need 24 GB of free disk space. This Mac has 15 GB free. Free some space, then try again.",
              "Install all with nothing here")
        check(page([.speechStack], .idle, free: 15_900_000_000) == nil, "Speech alone fits in 15.9 GB")
        check(page([.inkling], .idle, free: 15_900_000_000) == "Inkling 2 Mini needs 19 GB of free disk space. This Mac has 15 GB free. Free some space, then try again.",
              "Inkling alone does not")
        check(page(both, .ready, free: 0) == nil, "everything here: a full disk refuses nothing")
        check(page(both, .resumable, free: 9_000_000_000) == "Inkling 2 Mini needs 14 GB of free disk space. This Mac has 9 GB free. Free some space, then try again.",
              "Resume: Speech is here, and 5.2 GB of Inkling (got \(page(both, .resumable, free: 9_000_000_000) ?? "nil"))")
        check(page([.inkling], .resumable, free: 14_000_000_000) == nil, "the rest fits")
        // a part download of unknown size is the installer's to measure
        var partial = snapshot(.idle)
        partial.byModelID["inkling-llm"] = ModelInstallState(modelID: "inkling-llm", phase: .cancelled, hasResumableData: true)
        check(MacGuidance.spaceRefusal(installing: [.inkling], snapshot: partial, freeBytes: 1_000_000_000) == nil,
              "a part download whose size is not known is not refused here")

        // one part of Speech was removed and the rest is on disk: only that part downloads, so the whole is not asked for
        check(MacGuidance.spaceRefusal(installing: [.speechStack], snapshot: snapshot(.idle), freeBytes: 1_000_000_000)?.what == "Speech needs"
              && MacGuidance.spaceRefusal(installing: [.speechStack], snapshot: snapshot(.idle), speechPartlyHere: true, freeBytes: 1_000_000_000) == nil,
              "Speech with a part removed is not refused for the whole of Speech")
        check(MacGuidance.spaceRefusal(installing: both, snapshot: snapshot(.idle), speechPartlyHere: true, freeBytes: 15_900_000_000)?.message
              == "Inkling 2 Mini needs 19 GB of free disk space. This Mac has 15 GB free. Free some space, then try again.",
              "and Inkling beside it is still counted, alone")

        // on a Mac that runs them, the entry points' refusal is the disk's
        let runs = MacGuidance(support: .supported, memoryGB: 64, chatGPT: .signedOut)
        check(runs.installRefusal(both, snapshot: snapshot(.idle), freeBytes: 15_900_000_000)
              == "Local models need 24 GB of free disk space. This Mac has 15 GB free. Free some space, then try again."
              && runs.installRefusal(both, snapshot: snapshot(.idle), freeBytes: 24_000_000_000) == nil, "Install all: refused for room only")
        check(runs.installRefusal([.speechStack], snapshot: snapshot(.idle), speechPartlyHere: true, freeBytes: 1_000_000_000) == nil,
              "Install on Speech after a part was removed starts")

        // the Models page line with what is still to install
        let mac = MacGuidance(support: .supported, memoryGB: 64, chatGPT: .signedOut)
        let short = MacGuidance.spaceRefusal(installing: [.inkling], snapshot: snapshot(.resumable), freeBytes: 9_000_000_000)
        same(mac.modelsPageLine(space: short), "This Mac has 64 GB of memory: Inkling 2 Mini and Speech both run here. "
             + "Inkling 2 Mini needs 14 GB of free disk space. This Mac has 9 GB free.", "Settings → Models with a download that does not fit")
        check(figuresAreNamed(mac.modelsPageLine(space: short)), "and every figure there is named")
        check(!figuresAreNamed("Local models need 24 GB free. This Mac has 16 GB.") && !figuresAreNamed("Needs 32 GB. This Mac has 16 GB of memory."),
              "the rule catches the sentence that was read as memory")
    }
}
