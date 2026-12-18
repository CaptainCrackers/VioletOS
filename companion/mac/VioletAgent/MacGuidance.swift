// What this Mac can do, in the sentences the owner reads: each setup tile's verdict, what the local choice installs
// and how big it is, the line under the tiles, the line at the top of Settings → Models, and the refusal when a
// download would not fit. One place, so setup and Settings never disagree. The rules themselves are LocalSupport's
// (Onboarding.swift): Apple silicon, one memory floor, and room on the disk for a first install. Foundation only,
// so Tests/MacGuidanceHost.swift checks every sentence.
//
// Two numbers are never mixed up: memory is always written "N GB of memory", and room on the disk is always
// written "N GB of free disk space" or "N GB free".
import Foundation

struct MacGuidance: Equatable {
    enum Reason: Equatable {
        case chip
        case memory(haveGB: Int, needGB: Int)
        case disk(freeGB: Int, needGB: Int)
        /// this copy of the app has no way to connect to ChatGPT
        case noChatGPT
    }

    enum Verdict: Equatable {
        case works
        /// works, with exactly the least memory the local models run in
        case tight
        case no(Reason)

        var ok: Bool { if case .no = self { return false } else { return true } }
    }

    /// Inkling 2 Mini and Speech together: today one rule covers both.
    var local: Verdict
    var chatGPT: Verdict
    /// this Mac's memory (0: not known)
    var memoryGB = 0
    /// the local models are already on this Mac
    var installed = false
    /// who ChatGPT is signed in as, when it is
    var signedIn = false
    var account: String?

    init(support: LocalSupport, memoryGB: Int = 0, installed: Bool = false, chatGPT state: ChatGPTState) {
        switch support {
        case .supported: local = memoryGB == LocalSupport.memoryGB ? .tight : .works
        case .needsAppleSilicon: local = .no(.chip)
        case .needsMemory(let have): local = .no(.memory(haveGB: have, needGB: LocalSupport.memoryGB))
        case .needsSpace(let free): local = .no(.disk(freeGB: free, needGB: LocalSupport.spaceGB))
        }
        chatGPT = state == .unavailable ? .no(.noChatGPT) : .works
        self.memoryGB = memoryGB
        self.installed = installed
        if case .signedIn(let name) = state { signedIn = true; account = name }
    }

    static func check(_ mac: MacFacts, chatGPT: ChatGPTState) -> MacGuidance {
        MacGuidance(support: LocalSupport.check(mac), memoryGB: gigabytes(memory: mac.memoryBytes),
                    installed: mac.localInstalled, chatGPT: chatGPT)
    }

    /// memory as it is sold: 34 359 738 368 bytes is 32 GB
    static func gigabytes(memory bytes: UInt64) -> Int { Int((Double(bytes) / Double(1 << 30)).rounded()) }

    // MARK: what the local choice installs

    struct Download: Equatable {
        var name: String
        var size: String
        /// a few plain words: what it is for
        var purpose: String
        var line: String { "\(name) · \(size) · \(purpose)" }
    }

    /// a download's size as Finder writes it: decimal, one place
    static func size(_ bytes: Int64) -> String { String(format: "%.1f GB", Double(bytes) / 1_000_000_000) }

    static let downloads = [
        Download(name: "Inkling 2 Mini", size: size(ModelInstallCatalog.estimatedInklingBytes), purpose: "answers"),
        Download(name: "Speech", size: size(ModelInstallCatalog.estimatedSpeechBytes), purpose: "hears and speaks"),
    ]

    /// The tile's total: the same bytes as the list, so the two lines under it add up to it.
    static let totalSize = size(ModelInstallCatalog.estimatedInklingBytes + ModelInstallCatalog.estimatedSpeechBytes)

    /// Under the Local choice: what Local or Both downloads. It is there whenever the local models can be installed
    /// here, so the screen does not move as the choice changes; `downloads(for:)` says whether it applies to the
    /// choice that stands (it is drawn fainter when it does not). Nothing when nothing would be downloaded.
    var installList: [String] {
        guard local.ok, !installed else { return [] }
        return Self.downloads.map(\.line)
    }

    /// the choice that stands downloads what the list names
    func downloads(for pick: ModelPath?) -> Bool { pick?.wantsLocal == true && !installList.isEmpty }

    // MARK: setup

    private static let noChatGPT = "This copy of Violet Agent can’t connect to ChatGPT."
    private static let works = "Works on this Mac."

    /// why the local models cannot be had, as a whole sentence or two ("Local models need…") or a tile's ("Needs…")
    private func localReason(tile: Bool) -> String? {
        guard case .no(let reason) = local else { return nil }
        let need = tile ? "Needs" : "Local models need"
        switch reason {
        case .chip: return "\(need) a Mac with Apple silicon."
        case .memory(let have, let floor): return "\(need) \(floor) GB of memory. This Mac has \(have) GB of memory."
        case .disk(let free, let room): return "\(need) \(room) GB of free disk space. This Mac has \(free) GB free."
        case .noChatGPT: return nil
        }
    }

    /// A tile's second line: its verdict for this Mac, or the one reason it cannot be chosen.
    func tileLine(_ path: ModelPath) -> String {
        if path.wantsLocal, let reason = localReason(tile: true) { return reason }
        if path.wantsChatGPT, !chatGPT.ok { return Self.noChatGPT }
        switch path {
        case .local:
            return installed ? "\(Self.works) Already installed."
                             : "\(Self.works) Private, no account. A \(Self.totalSize) download."
        case .chatGPT:
            if signedIn { return account.map { "\(Self.works) Connected as \($0)." } ?? "\(Self.works) Connected." }
            return "\(Self.works) Uses your ChatGPT plan."
        case .both:
            return installed ? "\(Self.works) ChatGPT and the local models together."
                             : "\(Self.works) ChatGPT now, local once downloaded."
        }
    }

    /// said only with exactly the least memory the local models run in
    private var tightNote: String {
        local == .tight ? " Close big apps if memory runs short." : ""
    }

    /// The longest the line under the tiles may be: two lines of the setup column, whose room is always kept.
    static let summaryLimit = 120

    /// The line under the tiles: what you get with the choice that stands. Why a greyed tile cannot be chosen is
    /// on the tile and is not said again here; only what the owner can do about it is (free some space).
    func summary(for pick: ModelPath?) -> String {
        var canFree = false
        if case .no(.disk) = local { canFree = true }
        let free = canFree ? " Free some disk space to add the local models." : ""
        switch pick {
        case .local?:
            return "You get text and voice chat, answered here by Inkling 2 Mini." + tightNote
        case .both?:
            return (installed ? "You get text and voice chat. ChatGPT takes the harder turns, local the rest."
                              : "You get text and voice chat. ChatGPT answers until the local models arrive.")
                + tightNote
        case .chatGPT?:
            return "You get text and voice chat, answered by ChatGPT." + free
        case nil:
            return "Nothing can answer on this Mac yet." + (canFree ? free : " You can still open the app and pair a phone.")
        }
    }

    // MARK: Settings → Models

    /// what ChatGPT does on a Mac the local models cannot run on: it answers when it is connected, and is
    /// offered when it is not (nothing when this copy cannot connect at all)
    private func instead(_ answers: String) -> String {
        guard chatGPT.ok else { return "" }
        return signedIn ? " " + answers : " Connect ChatGPT to chat here."
    }

    /// The line at the top of Settings → Models, always shown. `space` is what `spaceRefusal` said about what is
    /// still to install there (nil: it fits, or nothing is missing).
    func modelsPageLine(space: SpaceRefusal? = nil) -> String {
        switch local {
        case .no(.chip):
            return "Local models need a Mac with Apple silicon." + instead("ChatGPT answers on this one.")
        case .no(.memory(let have, let floor)):
            return "This Mac has \(have) GB of memory. Local models need \(floor) GB of memory and will not run here."
                + instead("ChatGPT answers instead.")
        default: break
        }
        let memory = memoryGB > 0 ? "This Mac has \(memoryGB) GB of memory: " : ""
        // close to the limit whether or not the disk has room
        let runs = memoryGB == LocalSupport.memoryGB ? "\(memory)Inkling 2 Mini and Speech run here, close to the limit."
                                   : memoryGB > 0 ? "This Mac has \(memoryGB) GB of memory." : ""
        let lead = runs.isEmpty ? "" : runs + " "
        if let space { return lead + space.sentence }
        if case .no(.disk(let free, let room)) = local {
            return lead + "Local models need \(room) GB of free disk space. This Mac has \(free) GB free."
        }
        return runs
    }

    /// Said in place of starting a download in Settings → Models (Install, Install all, Resume, Retry), or nil when
    /// it may start. A Mac whose chip or memory rules the local models out downloads none of them: the same rule
    /// as setup, in the same words. Otherwise only room on the disk can stand in the way.
    func installRefusal(_ units: Set<ModelInstallUnit>, snapshot: ModelInstallSnapshot, speechPartlyHere: Bool = false,
                        freeBytes: Int64?) -> String? {
        switch local {
        case .no(.chip): return localReason(tile: false)
        // the memory floor is Inkling's: Speech alone (Voice with ChatGPT as the brain) needs only its room
        case .no(.memory) where units.contains(.inkling): return localReason(tile: false)
        default:
            return Self.spaceRefusal(installing: units, snapshot: snapshot, speechPartlyHere: speechPartlyHere, freeBytes: freeBytes)?.message
        }
    }

    // MARK: room on the disk, before a download starts

    /// What the Inkling installer keeps free beyond the files themselves (voice/install_inkling.py).
    static let reserveBytes: Int64 = 1 << 30

    static func bytes(_ unit: ModelInstallUnit) -> Int64 {
        unit == .inkling ? ModelInstallCatalog.estimatedInklingBytes : ModelInstallCatalog.estimatedSpeechBytes
    }

    /// The free space a download needs: both together are a first install (LocalSupport's figure), one alone is its
    /// files and the installer's reserve. What is already downloaded took its share.
    static func spaceNeeded(_ units: Set<ModelInstallUnit>, downloadedBytes: Int64 = 0) -> Int64 {
        guard !units.isEmpty else { return 0 }
        let whole = units.count == ModelInstallUnit.allCases.count
            ? Int64(LocalSupport.spaceGB) * 1_000_000_000
            : units.reduce(reserveBytes) { $0 + bytes($1) }
        return max(0, whole - max(0, downloadedBytes))
    }

    /// A download that does not fit: what needs the room, how much, and how much this Mac has free.
    struct SpaceRefusal: Equatable {
        var what: String
        var needGB: Int
        var freeGB: Int

        /// what is needed and what there is; both numbers say they are free space
        var sentence: String {
            "\(what) \(needGB) GB of free disk space. This Mac has \(freeGB) GB free."
        }
        /// said in place of starting the download
        var message: String { "\(sentence) Free some space, then try again." }
    }

    /// Why these downloads cannot start for want of room, or nil when they fit (or the free space is not known).
    /// What is needed is rounded up and what is free down, in the decimal GB Finder shows.
    static func spaceRefusal(_ units: Set<ModelInstallUnit>, downloadedBytes: Int64 = 0, freeBytes: Int64?) -> SpaceRefusal? {
        guard let freeBytes, !units.isEmpty else { return nil }
        let need = spaceNeeded(units, downloadedBytes: downloadedBytes)
        guard freeBytes < need else { return nil }
        let what: String
        if units.count > 1 { what = "Local models need" } else { what = units.contains(.inkling) ? "Inkling 2 Mini needs" : "Speech needs" }
        return SpaceRefusal(what: what, needGB: Int((need + 999_999_999) / 1_000_000_000),
                            freeGB: Int(max(0, freeBytes) / 1_000_000_000))
    }

    /// The same, for what the Models page is about to download. Units already here need nothing. A part download
    /// whose size is not known is left to the installer, which measures it and says so itself.
    /// `speechPartlyHere`: some of Speech's models are on disk (one was removed, the rest stayed). Only the
    /// missing ones download, and their size is not known here, so Speech is not counted.
    static func spaceRefusal(installing units: Set<ModelInstallUnit>, snapshot: ModelInstallSnapshot, speechPartlyHere: Bool = false,
                             freeBytes: Int64?) -> SpaceRefusal? {
        var wanted: Set<ModelInstallUnit> = []
        var downloaded: Int64 = 0
        for unit in units {
            let states = unit.modelIDs.compactMap(snapshot.state(for:))
            if !states.isEmpty, states.allSatisfy({ $0.phase.isTerminalReady }) { continue }
            if unit == .speechStack, speechPartlyHere { continue }
            if states.contains(where: \.hasResumableData) {
                guard unit == .inkling, let have = states.compactMap({ $0.progress?.downloadedBytes }).max() else { return nil }
                downloaded += have
            }
            wanted.insert(unit)
        }
        return spaceRefusal(wanted, downloadedBytes: downloaded, freeBytes: freeBytes)
    }

    /// The units an Install all, or a launch's own download, would bring.
    static func missing(_ snapshot: ModelInstallSnapshot) -> Set<ModelInstallUnit> {
        Set(ModelInstallUnit.allCases.filter { unit in
            !unit.modelIDs.allSatisfy { snapshot.state(for: $0)?.phase.isTerminalReady == true }
        })
    }
}
