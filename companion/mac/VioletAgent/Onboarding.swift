// First-run setup, apart from how it is drawn: which models the user chose (on this Mac, ChatGPT, or both), whether
// this Mac can run the local ones, who counts as an existing user, what the sidebar says about the local download,
// and the one new chat a newly paired phone gets. Foundation only, so Tests/OnboardingHost.swift checks all of it.
// OnboardingView.swift draws it and runs what it decides.
import Foundation

/// Presentation preference chosen after models. Both paths retain the normal app.
enum SetupWorkflow: CaseIterable, Hashable {
    case violet, externalAgent

    static let initial: Self = .violet

    var title: String {
        self == .violet ? "Use Violet chat" : "Use your own agent"
    }

    var subtitle: String {
        self == .violet ? "Build and test apps right here in Violet." : "Keep using Codex, Claude Code, or another coding agent on this Mac."
    }
}

// MARK: the choice

/// The models the user chose at first run. No choice (nil, wherever it is optional) is someone who was here before
/// onboarding existed: nothing new is asked of them and nothing is gated.
enum ModelPath: String, Codable, CaseIterable, Sendable {
    case local
    case chatGPT = "chatgpt"
    case both

    var wantsLocal: Bool { self != .chatGPT }
    var wantsChatGPT: Bool { self != .local }
}

/// What is kept between launches, in `<support>/onboarding.json` (so each profile has its own).
struct OnboardingRecord: Codable, Equatable {
    var version = 1
    /// setup was finished (or was never needed)
    var done = false
    var path: ModelPath?
    /// the user cancelled the local download: it is not taken up again by itself
    var localPaused = false
    /// how much of "the local models are here" the user has seen in the sidebar: 1 installed, 2 chat ready
    var acknowledged = 0
    /// the owner closed "Have a Violet? Connect it" at the top of the chat: it does not come back
    var connectBannerDismissed = false
    /// Voice was ticked at setup: the speech models were asked for, whatever the brain (nil: set up before Voice was a choice)
    var voice: Bool?
    /// the setup screen's ticks before Continue, so a quit and relaunch keeps them
    var draftVoice: Bool?
    var draftBrain: SetupPlan.Brain?

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        done = try c.decodeIfPresent(Bool.self, forKey: .done) ?? false
        path = (try? c.decodeIfPresent(ModelPath.self, forKey: .path)) ?? nil
        localPaused = try c.decodeIfPresent(Bool.self, forKey: .localPaused) ?? false
        acknowledged = try c.decodeIfPresent(Int.self, forKey: .acknowledged) ?? 0
        connectBannerDismissed = try c.decodeIfPresent(Bool.self, forKey: .connectBannerDismissed) ?? false
        voice = try c.decodeIfPresent(Bool.self, forKey: .voice)
        draftVoice = try? c.decodeIfPresent(Bool.self, forKey: .draftVoice)
        draftBrain = try? c.decodeIfPresent(SetupPlan.Brain.self, forKey: .draftBrain)
    }

    /// A local install was asked for (setup, Install, Resume or Retry in Settings): only the units named count, so
    /// Retry on Inkling with Voice off leaves Voice off.
    mutating func requestedLocal(_ units: Set<ModelInstallUnit>, tooSmall: Bool) {
        if path == .chatGPT, !tooSmall, units.contains(.inkling) { path = .both }
        localPaused = false
        // Speech installed from Settings later: Voice is wanted now
        if units.contains(.speechStack) { voice = true }
    }

    /// Where setup ends: a new chat with Preview beside it, never the pairing page (the banner leads there).
    static let firstPage = FirstPage.newChat

    /// The banner at the top of the chat that leads to pairing: after setup, until a handset is paired or it is closed.
    func showsConnectBanner(pairedHandsets: Int) -> Bool {
        done && !connectBannerDismissed && pairedHandsets == 0
    }

    /// someone who was here before onboarding: done, nothing chosen, nothing to announce
    static var existingUser: OnboardingRecord {
        var r = OnboardingRecord()
        r.done = true
        r.acknowledged = 2
        return r
    }
}

/// The page the app opens on when setup ends.
enum FirstPage: Equatable {
    case newChat, violetPage

    /// A new chat (setup ending, the sidebar, the shortcut or the menu) shows Preview and starts the emulator;
    /// only made-up screens (previews, snapshots) leave it as it is.
    static func newChatOpensPreview(madeUp: Bool) -> Bool { !madeUp }
}

/// Reads and writes the record. No file (nil) keeps it in memory only: fixtures and automation write nothing.
struct OnboardingStore {
    let file: URL?

    func load() -> OnboardingRecord? {
        guard let file, let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(OnboardingRecord.self, from: data)
    }

    func save(_ record: OnboardingRecord) {
        guard let file else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? encoder.encode(record).write(to: file, options: .atomic)
    }
}

// MARK: who has been here before

/// Signs that this Mac was used with Violet before onboarding existed. The Keychain identity and the support folder
/// are not among them (both are made on the very first launch), nor are installed models (profiles share them).
struct ExistingSignals: Equatable {
    var savedPhones = 0
    var macChat = false
    var phoneFolders = false
    var chatGPTSignedIn = false

    var existing: Bool { savedPhones > 0 || macChat || phoneFolders || chatGPTSignedIn }

    static func gather(support: URL, codexHome: URL, savedPhones: Int) -> ExistingSignals {
        let fm = FileManager.default
        func holdsSomething(_ name: String) -> Bool {
            let attributes = try? fm.attributesOfItem(atPath: support.appendingPathComponent(name).path)
            return ((attributes?[.size] as? NSNumber)?.intValue ?? 0) > 2   // more than an empty JSON list
        }
        let phones = (try? fm.contentsOfDirectory(atPath: support.appendingPathComponent("phones").path)) ?? []
        // the chats of this version, one `chats/<id>.json` each (not `chats/state.json`, which says only which chat
        // is current and may be written before anyone said anything); and the files earlier versions kept theirs
        // in, which are no longer read as chats but still say that someone was here
        let chats = (try? fm.contentsOfDirectory(atPath: support.appendingPathComponent("chats").path)) ?? []
        return ExistingSignals(
            savedPhones: savedPhones,
            macChat: chats.contains { !$0.hasPrefix(".") && $0.hasSuffix(".json") && $0 != "state.json" }
                || holdsSomething("chats.json")
                || holdsSomething("mac-chat/current-chat.json")
                || holdsSomething("mac-chat/chats.json"),
            phoneFolders: phones.contains { $0 != "emulator-socks" && !$0.hasPrefix(".") },
            chatGPTSignedIn: fm.fileExists(atPath: codexHome.appendingPathComponent("auth.json").path))
    }
}

/// What a launch does about setup.
enum OnboardingLaunch: Equatable {
    /// first run: the choice is shown (and a record begun, so a relaunch before finishing shows it again)
    case show
    /// already set up, or an automated run: the app as it is
    case skip
    /// here before onboarding existed: recorded as done with nothing chosen, never shown
    case migrate

    /// arguments that drive the app from a script or show made-up screens: setup never stands in their way
    static let automation: Set<String> = ["--preview", "--pair", "--show-code", "--say", "--install", "--uninstall",
                                          "--write-app", "--unpair", "--unpair-remote", "--emulator", "--emulator-ctl",
                                          "--headless", "--backend", "--record-mic", "--ring-frames", "--app-icon"]

    static func decide(record: OnboardingRecord?, signals: ExistingSignals, arguments: [String], fresh: Bool) -> OnboardingLaunch {
        if fresh { return .show }
        if arguments.contains(where: automation.contains) { return .skip }
        if let record { return record.done ? .skip : .show }
        return signals.existing ? .migrate : .show
    }
}

// MARK: can this Mac run the local models

/// What is known about this Mac for the local models.
struct MacFacts: Equatable {
    var appleSilicon = true
    var memoryBytes: UInt64 = 0
    /// free space on the volume the models go to (nil: not known)
    var freeBytes: Int64?
    /// the local models are already on this Mac
    var localInstalled = false

    static func live(installed: Bool, volume: URL) -> MacFacts {
        #if arch(arm64)
        let silicon = true
        #else
        let silicon = false
        #endif
        // Important-usage capacity includes purgeable data that the Python installers
        // cannot allocate yet. File-system free space matches shutil.disk_usage().free.
        // First run can precede creation of the model directory.
        var directory = volume.standardizedFileURL
        while !FileManager.default.fileExists(atPath: directory.path) {
            let parent = directory.deletingLastPathComponent()
            guard parent.path != directory.path else { break }
            directory = parent
        }
        let attributes = try? FileManager.default.attributesOfFileSystem(forPath: directory.path)
        let free = (attributes?[.systemFreeSize] as? NSNumber)?.int64Value
        return MacFacts(appleSilicon: silicon, memoryBytes: ProcessInfo.processInfo.physicalMemory,
                        freeBytes: free, localInstalled: installed)
    }

    /// `VIOLET_MAC_FIXTURE=supported|memory32|memory16|intel|lowdisk`: a Mac made up for previews and tests.
    static func fixture(_ environment: [String: String]) -> MacFacts? {
        let gb: UInt64 = 1 << 30
        switch environment["VIOLET_MAC_FIXTURE"] {
        case "supported": return MacFacts(appleSilicon: true, memoryBytes: 64 * gb, freeBytes: 400_000_000_000)
        case "memory32": return MacFacts(appleSilicon: true, memoryBytes: 32 * gb, freeBytes: 400_000_000_000)
        case "memory16": return MacFacts(appleSilicon: true, memoryBytes: 16 * gb, freeBytes: 400_000_000_000)
        case "intel": return MacFacts(appleSilicon: false, memoryBytes: 32 * gb, freeBytes: 400_000_000_000)
        case "lowdisk": return MacFacts(appleSilicon: true, memoryBytes: 64 * gb, freeBytes: 9_000_000_000)
        default: return nil
        }
    }
}

/// Whether the supported local models (Inkling 2 Mini and the voice models) can run here, and if not, why.
enum LocalSupport: Equatable {
    case supported
    case needsAppleSilicon
    case needsMemory(haveGB: Int)
    /// the one limit the user can lift without another Mac
    case needsSpace(freeGB: Int)

    /// Inkling 2 Mini alone takes about 21 GB of memory while it runs; with the voice models and the system beside
    /// it, 32 GB is the least that works.
    static let memoryGB = 32
    /// About 21.2 decimal GB of model downloads, plus runtime and installer reserve.
    static let spaceGB = 24
    static let downloadSize = ModelInstallCatalog.downloadSize

    static func check(_ mac: MacFacts) -> LocalSupport {
        if !mac.appleSilicon { return .needsAppleSilicon }
        let have = MacGuidance.gigabytes(memory: mac.memoryBytes)
        if have < memoryGB { return .needsMemory(haveGB: have) }
        if mac.localInstalled { return .supported }
        if let free = mac.freeBytes, free < Int64(spaceGB) * 1_000_000_000 { return .needsSpace(freeGB: Int(free / 1_000_000_000)) }
        return .supported
    }

    var canInstall: Bool { self == .supported }

    /// chip and memory allow the local models, whatever room the disk has (Settings → Models asks for the room
    /// each download needs when it is pressed)
    var canRun: Bool {
        switch self {
        case .supported, .needsSpace: return true
        case .needsAppleSilicon, .needsMemory: return false
        }
    }
}

extension LocalModelFailure.Mac {
    /// This Mac, for the advice in a failure message: its memory as LocalSupport counts it, against the
    /// floor LocalSupport already knows. Below that floor "quit other apps" cannot help and is not said.
    static func here(chatGPTConnected: Bool, memoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory) -> Self {
        Self(memoryGB: MacGuidance.gigabytes(memory: memoryBytes), floorGB: LocalSupport.memoryGB,
             chatGPTConnected: chatGPTConnected)
    }
}

// MARK: the screen

/// ChatGPT as the choice screen sees it.
enum ChatGPTState: Equatable {
    /// not asked yet
    case unknown
    /// this copy of the app has no way to connect (no Codex in it)
    case unavailable
    case signedOut
    /// the sign-in is open in the browser
    case waiting
    case signedIn(String?)
    /// the last sign-in ended without signing in
    case didNotFinish

    var signedIn: Bool { if case .signedIn = self { return true } else { return false } }
}

/// The choice screen: what can be chosen, what the one button says, and the one line under the choices. Its
/// sentences are MacGuidance's.
struct OnboardingScreen: Equatable {
    var support: LocalSupport
    var chatGPT: ChatGPTState
    var pick: ModelPath?
    var localInstalled = false
    /// this Mac's memory (0: not known)
    var memoryGB = 0

    var guidance: MacGuidance {
        MacGuidance(support: support, memoryGB: memoryGB, installed: localInstalled, chatGPT: chatGPT)
    }

    enum Primary: Equatable { case go, connect, cancel }

    /// what this Mac and this copy of the app allow
    func available(_ path: ModelPath) -> Bool {
        if path.wantsLocal && !support.canInstall { return false }
        if path.wantsChatGPT && chatGPT == .unavailable { return false }
        return true
    }

    /// what can be clicked now: nothing changes while a sign-in is open
    func enabled(_ path: ModelPath) -> Bool { available(path) && chatGPT != .waiting }

    /// The choice that stands: the user's while this Mac allows it, else Both where it can be had (chat at once,
    /// private when the download ends), else whatever is left.
    static func resolve(_ pick: ModelPath?, support: LocalSupport, chatGPT: ChatGPTState) -> ModelPath? {
        let screen = OnboardingScreen(support: support, chatGPT: chatGPT, pick: nil)
        if let pick, screen.available(pick) { return pick }
        return [ModelPath.both, .chatGPT, .local].first(where: screen.available)
    }

    /// a tile's second line: its verdict for this Mac
    func line(for path: ModelPath) -> String { guidance.tileLine(path) }

    /// under the Local choice: what Local or Both downloads, with sizes (there whatever is chosen, so nothing moves)
    var installList: [String] { guidance.installList }
    /// the choice that stands downloads it
    var downloadsList: Bool { guidance.downloads(for: pick) }

    var primary: Primary {
        if chatGPT == .waiting { return .cancel }
        guard let pick, pick.wantsChatGPT, !chatGPT.signedIn else { return .go }
        return .connect
    }

    var primaryTitle: String {
        switch primary {
        // nothing can be chosen: the app still opens, to pair a phone and to set a model up later
        case .go: return pick == nil ? "Continue anyway" : "Continue"
        case .connect: return "Connect ChatGPT"
        case .cancel: return "Cancel"
        }
    }

    struct Message: Equatable {
        var text: String
        var problem = false
        var busy = false
    }

    /// The one line under the choices, always filled: the sign-in while it is open, what went wrong with it, or
    /// what you get with the choice that stands.
    var message: Message {
        switch chatGPT {
        case .waiting: return Message(text: "Finish signing in to ChatGPT in your browser, then come back here.", busy: true)
        case .didNotFinish: return Message(text: "Sign-in didn’t finish. Try again.", problem: true)
        default: return Message(text: guidance.summary(for: pick))
        }
    }

    /// A way into the app when the only path left needs something the user may not have now.
    var offersLater: Bool {
        if chatGPT == .waiting || chatGPT.signedIn { return false }
        // Continue is already a way in
        guard primary == .connect else { return false }
        return chatGPT == .didNotFinish || !support.canInstall
    }

    /// What "set up later" keeps: the choice, without starting a local model download nobody pressed Continue for.
    var laterPath: ModelPath? { pick == .both ? .chatGPT : pick }

    /// the one button waits until it is known whether ChatGPT is already signed in (a moment at launch)
    var primaryEnabled: Bool { !(primary == .connect && chatGPT == .unknown) }
}

// MARK: the setup screen: Voice and Brain

/// The first-run screen: Voice on the left, the brain on the right (Inkling on this Mac, ChatGPT under it), a total
/// download at the bottom. What can be ticked, what each tick installs, and when Continue opens the app.
struct SetupPlan: Equatable {
    var mac: MacFacts
    var chatGPT: ChatGPTState
    /// the owner's ticks; `defaults(for:)` gives the first ones
    var voice: Bool
    var inkling: Bool
    /// ChatGPT or Both picked in the Brain column
    var chatGPTPicked: Bool = false

    /// The Brain column: a straight choice of three.
    enum Brain: String, Codable, Equatable {
        case inkling, chatGPT, both, unselected
        static let choices: [Brain] = [.inkling, .chatGPT, .both]
    }
    var brain: Brain {
        if inklingOn { return chatGPTPicked ? .both : .inkling }
        return chatGPTPicked ? .chatGPT : .unselected
    }
    mutating func pick(_ choice: Brain) {
        inkling = choice == .inkling || choice == .both
        chatGPTPicked = choice == .chatGPT || choice == .both
    }

    enum Fit: Equatable {
        case fits
        case installed
        /// the plain reason it cannot be had here
        case no(String)
        var ok: Bool { if case .no = self { return false } else { return true } }
    }

    /// Speech alone: its files and the installer's reserve.
    static let speechRoomBytes = ModelInstallCatalog.estimatedSpeechBytes + MacGuidance.reserveBytes
    /// each card's own weights; the Python environment both start from is counted once, in the total
    static let voiceSize = MacGuidance.size(ModelInstallCatalog.estimatedSpeechWeightsBytes)
    static let inklingSize = MacGuidance.size(ModelInstallCatalog.estimatedInklingBytes)

    private static func gb(_ bytes: Int64) -> Int { Int(bytes / 1_000_000_000) }

    var voiceFit: Fit {
        if !mac.appleSilicon { return .no("Needs a Mac with Apple silicon.") }
        if mac.localInstalled { return .installed }
        if let free = mac.freeBytes, free < Self.speechRoomBytes {
            let need = Int((Double(Self.speechRoomBytes) / 1_000_000_000).rounded(.up))
            return .no("Needs \(need) GB of free disk space. This Mac has \(Self.gb(free)) GB free.")
        }
        return .fits
    }

    var inklingFit: Fit {
        switch LocalSupport.check(mac) {
        case .supported: return mac.localInstalled ? .installed : .fits
        case .needsAppleSilicon: return .no("Needs a Mac with Apple silicon.")
        case .needsMemory(let have): return .no("Needs \(LocalSupport.memoryGB) GB of memory. This Mac has \(have) GB.")
        case .needsSpace(let free): return .no("Needs \(LocalSupport.spaceGB) GB of free disk space. This Mac has \(free) GB free.")
        }
    }

    /// The first ticks: each on where it fits.
    static func defaults(mac: MacFacts, chatGPT: ChatGPTState) -> SetupPlan {
        var plan = SetupPlan(mac: mac, chatGPT: chatGPT, voice: false, inkling: false)
        plan.voice = plan.voiceFit.ok
        plan.inkling = plan.inklingFit.ok
        plan.chatGPTPicked = !plan.inkling
        return plan
    }

    /// Inkling as it stands: ticked and possible here.
    var inklingOn: Bool { inkling && inklingFit.ok }
    var voiceOn: Bool { voice && voiceFit.ok }

    /// What Continue downloads. Nothing of Voice when it is unticked; nothing already on this Mac.
    var installs: Set<ModelInstallUnit> {
        if mac.localInstalled { return [] }
        var units: Set<ModelInstallUnit> = []
        if voiceOn { units.insert(.speechStack) }
        if inklingOn { units.insert(.inkling) }
        return units
    }

    /// The weights of each pick, and the Python environment once when either is picked.
    /// How the setup's picks reach the installer: both through the one queue (Speech, then Inkling), each alone by
    /// itself. Inkling alone brings the Python environment and no speech weights.
    enum InstallRequest: Equatable { case none, both, one(String) }
    static func installRequest(_ units: Set<ModelInstallUnit>) -> InstallRequest {
        switch (units.contains(.speechStack), units.contains(.inkling)) {
        case (true, true): return .both
        case (true, false): return .one("voice-vad")
        case (false, true): return .one("inkling-llm")
        case (false, false): return .none
        }
    }

    var totalBytes: Int64 {
        guard !installs.isEmpty else { return 0 }
        return ModelInstallCatalog.estimatedEnvironmentBytes
            + (installs.contains(.speechStack) ? ModelInstallCatalog.estimatedSpeechWeightsBytes : 0)
            + (installs.contains(.inkling) ? ModelInstallCatalog.estimatedInklingBytes : 0)
    }
    var totalLine: String {
        installs.isEmpty ? "Nothing to download" : "Total download: \(MacGuidance.size(totalBytes))"
    }

    /// What answers: kept as the record's path, which the rest of the app reads.
    var path: ModelPath? {
        switch brain {
        case .inkling: return .local
        case .chatGPT: return chatGPT.signedIn ? .chatGPT : nil
        case .both: return chatGPT.signedIn ? .both : nil
        case .unselected: return nil
        }
    }

    enum Next { case disabled, signIn, finish }
    var next: Next {
        guard brain != .unselected, chatGPT != .waiting else { return .disabled }
        if !chatGPTPicked || chatGPT.signedIn { return .finish }
        return chatGPT == .unavailable ? .disabled : .signIn
    }
    var canContinue: Bool { next != .disabled }
    var setupLater: Bool { !inklingFit.ok && chatGPT == .unavailable }

    // the screen's words
    static let title = "Construct Violet"
    static let subtitle = "Violet uses your Mac to power its voice and chat."
    static let voiceTitle = "Local"
    static let voiceWhat = "Fast, local, real-time voice."
    static let inklingWhat = "Local voice and text."
    /// the speech models Voice downloads, and what each does
    static let speechModels: [(name: String, does: String)] = [
        ("Silero VAD", "hears when you speak"),
        ("Nemotron Streaming ASR", "writes down what you say as you say it"),
        ("Parakeet TDT", "checks the whole sentence when you finish"),
        ("Smart-Turn", "knows when you stop talking"),
        ("Phonon TTS", "speaks the answer"),
    ]

    /// Said only when something is wrong: why it doesn't fit (nil when it fits or is already here).
    func fitProblem(_ fit: Fit) -> String? {
        if case .no(let why) = fit { return why }
        return nil
    }

    func fitLine(_ fit: Fit) -> String {
        switch fit {
        case .fits: return "Fits on this Mac."
        case .installed: return "Already on this Mac."
        case .no(let why): return why
        }
    }

    static let chatGPTWhat = "ChatGPT voice and text."
    static let bothWhat = "Local Inkling by default, ChatGPT for harder tasks."

    var chatGPTLine: String {
        switch chatGPT {
        case .unavailable: return "This copy of Violet Agent can’t connect to ChatGPT."
        case .signedIn(let who): return who.map { "Connected as \($0)." } ?? "Connected."
        case .waiting: return "Finish signing in with your browser."
        case .didNotFinish: return "Sign-in didn’t finish. Try again."
        case .unknown, .signedOut: return "Uses your ChatGPT plan."
        }
    }

    enum ChatGPTButton: Equatable { case signIn, cancel, none }
    var chatGPTButton: ChatGPTButton {
        switch chatGPT {
        case .unavailable, .signedIn: return .none
        case .waiting: return .cancel
        case .signedOut, .didNotFinish, .unknown: return .signIn
        }
    }
    /// the same words as the ChatGPT button in Settings → Models
    var chatGPTButtonTitle: String { chatGPTButton == .cancel ? "Cancel" : chatGPT == .didNotFinish ? "Try again" : "Connect ChatGPT" }
}

// MARK: the sidebar's word on the local models

/// What the sidebar says about the local models, above Settings. It only ever opens Settings → Models, where the
/// download is followed, retried and resumed.
enum LocalModelsBadge: Equatable {
    case hidden
    /// installing: how far in all (nil while there is nothing to measure) and the step it is at
    case working(percent: Int?, step: String)
    case paused
    case failed
    case inklingFailed
    /// Installed and idle.
    case installed
    /// all here, and the local chat is starting: for the paired phone, or on this Mac
    case starting
    case ready

    /// Download sizes used to weight overall progress.
    static let weights: [ModelInstallUnit: Double] = [
        .speechStack: Double(ModelInstallCatalog.estimatedSpeechBytes),
        .inkling: Double(ModelInstallCatalog.estimatedInklingBytes),
    ]

    private static func installed(_ unit: ModelInstallUnit, in snapshot: ModelInstallSnapshot) -> Bool {
        unit.modelIDs.allSatisfy { snapshot.byModelID[$0]?.phase.isTerminalReady == true }
    }

    /// How far the whole install is, 0…1: units already here count in full, the one arriving by its own fraction,
    /// so the bar does not start again when the voice models end and Inkling begins.
    static func overall(_ snapshot: ModelInstallSnapshot) -> Double? {
        let total = weights.values.reduce(0, +)
        var have = 0.0
        var measured = false
        for unit in ModelInstallUnit.allCases {
            let weight = weights[unit] ?? 0
            if installed(unit, in: snapshot) {
                have += weight
                measured = true
            } else if snapshot.activeUnit == unit, let progress = snapshot.localVoiceGroup.progress {
                // the voice models arrive one after another, each measured by itself: count the ones done
                var part = progress.fraction
                if unit == .speechStack {
                    let total = Double(max(progress.totalItems ?? unit.modelIDs.count, 1))
                    if progress.completedItems != nil || progress.fraction != nil {
                        part = min(1, (Double(progress.completedItems ?? 0) + (progress.fraction ?? 0)) / total)
                    }
                }
                if let part {
                    have += weight * part
                    measured = true
                }
            }
        }
        return measured ? min(1, have / total) : nil
    }

    static func from(snapshot: ModelInstallSnapshot, record: OnboardingRecord, inkling: LocalModelState, startFailed: Bool = false) -> LocalModelsBadge {
        let group = snapshot.localVoiceGroup
        // anything arriving or broken shows, whoever started it and wherever
        if snapshot.activeUnit != nil || !snapshot.queuedUnits.isEmpty || group.phase.isActive {
            let step = group.phase.isActive && group.phase != .queued ? group.phase.label + "…" : "Starting…"
            let percent = group.phase == .downloading ? overall(snapshot).map { Int(($0 * 100).rounded()) } : nil
            return .working(percent: percent, step: step)
        }
        // Older versions paused the entire setup after removing Speech. If only
        // Inkling remains, report its actual state. A cancelled transfer still
        // has its own phase and must continue to offer Resume.
        let brain = snapshot.state(for: "inkling-llm")?.phase ?? .idle
        let removedSpeech = record.localPaused && brain.isTerminalReady &&
            ModelInstallUnit.speechStack.modelIDs.allSatisfy { (snapshot.state(for: $0)?.phase ?? .idle) == .idle }
        let phase = record.voice == false || (removedSpeech && group.phase == .idle) ? brain : group.phase
        if case .failed = phase { return .failed }
        if phase == .cancelled { return .paused }
        // the rest is only for someone who chose the local models at setup
        guard record.done, record.path?.wantsLocal == true else { return .hidden }
        guard phase.isTerminalReady else { return .paused }
        // A paired phone or a ChatGPT conversation says nothing about local startup.
        if inkling == .running || inkling == .ready { return record.acknowledged >= 2 ? .hidden : .ready }
        if inkling == .starting { return .starting }
        if startFailed { return .inklingFailed }
        return record.acknowledged >= 1 ? .hidden : .installed
    }

    var title: String {
        switch self {
        case .ready: return "Local chat is ready"
        case .inklingFailed: return "Inkling couldn’t start"
        default: return "Local models"
        }
    }

    var trailing: String? {
        switch self {
        case .hidden, .ready, .inklingFailed: return nil
        case .working(let percent, let step): return percent.map { "\($0)%" } ?? step
        case .paused: return "Paused"
        case .failed: return "Needs you"
        case .installed: return "Installed"
        case .starting: return "Starting…"
        }
    }

    var help: String {
        switch self {
        case .installed: return MacLocalModels.installedOnThisMac
        case .ready: return "Your agent now answers on this Mac"
        default: return "Open Settings → Models"
        }
    }

    /// what seeing it acknowledges (see OnboardingRecord.acknowledged)
    var acknowledges: Int {
        switch self {
        case .installed: return 1
        case .ready: return 2
        default: return 0
        }
    }

    /// said once to VoiceOver when the sidebar comes to it, wherever the user is
    var announcement: String? {
        switch self {
        case .installed: return "Local models installed"
        case .ready: return "Local chat is ready"
        case .inklingFailed: return "Inkling couldn’t start. Open Settings, Models for details."
        case .failed: return "The local models download needs you"
        default: return nil
        }
    }
}

/// What stands in the chat's place while the local models are the only path and cannot answer yet.
enum LocalWait {
    static let downloading = "Local models are still downloading."
    static let starting = "Local chat is starting. You can type now and send when it’s ready."
    static let seeProgress = "See progress"
    static let paused = "The local models download is paused."
    static let stopped = "The local models download stopped."
    static let openModels = "Open Models"

    /// What to say while the local models are not all here, and the key under it (which opens Settings → Models).
    static func waiting(_ snapshot: ModelInstallSnapshot) -> (hint: String, label: String) {
        let group = snapshot.localVoiceGroup
        if snapshot.activeUnit != nil || !snapshot.queuedUnits.isEmpty || group.phase.isActive { return (downloading, seeProgress) }
        if case .failed = group.phase { return (stopped, openModels) }
        return (paused, openModels)
    }

    /// Whether a phone on the local backend whose speech models are missing starts their download by
    /// itself. Not for Bro, not when ChatGPT alone was chosen at setup, and not once the user stopped the
    /// download or removed Speech: then only Install in Settings → Models starts it again.
    /// Whether the local backend starts its voice server (and the speech daemon under it) beside Inkling.
    static func startsLocalVoice(record: OnboardingRecord?, chatGPTVoice: Bool) -> Bool {
        chatGPTVoice || record?.voice != false
    }

    static func downloadsForPhone(record: OnboardingRecord?, setupEnabled: Bool, bro: Bool) -> Bool {
        guard setupEnabled, !bro else { return false }
        // Voice unticked at setup: a phone's or the emulator's local backend never fetches the speech weights by itself
        return record?.path != .chatGPT && record?.localPaused != true && record?.voice != false
    }

    /// Whether a launch takes the local download up again by itself: chosen at setup, not all here, not paused by
    /// the user, nothing arriving already, and this Mac able to run them.
    static func resumes(record: OnboardingRecord, snapshot: ModelInstallSnapshot, support: LocalSupport, fixture: Bool) -> Bool {
        guard !fixture, record.done, record.path?.wantsLocal == true, !record.localPaused else { return false }
        switch support {
        case .needsAppleSilicon, .needsMemory: return false
        // the room asked for is for a first install: what is partly here already took its share, and the installer
        // says so itself when the rest does not fit
        case .supported, .needsSpace: break
        }
        return !resumeUnits(record: record, snapshot: snapshot).isEmpty
            && snapshot.activeUnit == nil && snapshot.queuedUnits.isEmpty
    }

    /// What a resume carries on with: only what setup asked for (Voice unticked: Inkling alone), and not here yet.
    static func resumeUnits(record: OnboardingRecord, snapshot: ModelInstallSnapshot) -> Set<ModelInstallUnit> {
        let wanted: Set<ModelInstallUnit> = record.voice == false ? [.inkling] : Set(ModelInstallUnit.allCases)
        return wanted.filter { unit in !unit.modelIDs.allSatisfy { snapshot.byModelID[$0]?.phase.isTerminalReady == true } }
    }
}

// MARK: fixtures

/// ChatGPT made up for previews and tests (`VIOLET_CHATGPT_FIXTURE`): nothing is started and no browser opens.
enum ChatGPTFixture: String {
    case signedOut, signedIn
    /// signed out; a sign-in ends well, is cancelled, or fails, a moment after it starts
    case succeeds, cancels, fails
    /// no Codex in this copy of the app
    case missing

    static func from(_ environment: [String: String]) -> ChatGPTFixture? {
        environment["VIOLET_CHATGPT_FIXTURE"].flatMap(ChatGPTFixture.init)
    }
}

/// `VIOLET_ONBOARDING=fresh` shows first run whatever is on disk and writes nothing; `VIOLET_ONBOARDING_PICK`
/// chooses for it. With it, `--snapshot-screens` takes the scenes below on the real window.
struct OnboardingFixture: Equatable {
    var fresh = false
    var pick: ModelPath?

    enum Scene: String { case choose, connecting, failed, violet, missions, models, home }

    static func from(_ environment: [String: String]) -> OnboardingFixture {
        OnboardingFixture(fresh: environment["VIOLET_ONBOARDING"] == "fresh",
                          pick: environment["VIOLET_ONBOARDING_PICK"].flatMap(ModelPath.init))
    }
}
