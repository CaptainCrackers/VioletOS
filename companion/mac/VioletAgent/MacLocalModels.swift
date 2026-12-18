// The local models (Inkling 2 Mini and the voice models) belong to this Mac, not to a phone: when they start by
// themselves, what the Start button answers, and what the host does when a start fails. Foundation only, so
// Tests/MacLocalModelsHost.swift checks every case. HostLocalModels.swift carries it out.
import Foundation

enum MacLocalModels {
    // MARK: what the owner reads

    static let startingInkling = "Starting Inkling 2 Mini on this Mac…"
    static let startingSpeech = "Loading the voice models on this Mac…"
    static let installInkling = "Install Inkling 2 Mini to start it."
    static let installSpeech = "Install the voice models to start them."
    /// a run started with local models switched off (`--no-speech`, `--no-inference`)
    static let switchedOff = "Local models are switched off for this run."
    /// the sidebar's help, with the models installed and no phone
    static let runningOnThisMac = "Local models are running on this Mac"

    // MARK: starting at launch

    /// Whether the models start by themselves, at launch and when an install finishes: only for an owner who chose
    /// Local or Both at setup, with both installed and nothing still arriving (`canStart`), on a Mac that can run
    /// them, and not in a run that switched them off. Everyone else has the Start button.
    static func autoStarts(record: OnboardingRecord, canStart: Bool, support: LocalSupport, speechEnabled: Bool,
                           allBro: Bool) -> Bool {
        guard record.done, record.path?.wantsLocal == true, canStart, speechEnabled, !allBro else { return false }
        switch support {
        case .needsAppleSilicon, .needsMemory: return false
        // free space is asked for a first install; what is installed already has its room
        case .supported, .needsSpace: return true
        }
    }

    // MARK: the Start button

    enum StartAnswer: Equatable {
        /// it starts, and this is said meanwhile
        case start(String)
        /// nothing starts, and this is why
        case refuse(String)

        var starts: Bool { if case .start = self { return true } else { return false } }
        var sentence: String {
            switch self {
            case .start(let said), .refuse(let said): return said
            }
        }
    }

    /// What Start does, with or without a phone. Inkling runs on the tools Speech installs, and the app says it
    /// does not run without Speech, so it needs both. A Mac under the memory floor may still try: if it fails, the
    /// row says why.
    static func startAnswer(_ unit: ModelInstallUnit, inklingInstalled: Bool, speechInstalled: Bool,
                            speechEnabled: Bool) -> StartAnswer {
        guard speechEnabled else { return .refuse(switchedOff) }
        switch unit {
        case .inkling:
            if !inklingInstalled { return .refuse(installInkling) }
            if !speechInstalled { return .refuse(installSpeech) }
            return .start(startingInkling)
        case .speechStack:
            return speechInstalled ? .start(startingSpeech) : .refuse(installSpeech)
        }
    }

    // MARK: when a start fails

    enum Hold: Equatable {
        /// the Mac keeps its place among the server's users
        case keep
        /// the Mac leaves: when it was the last user the server's process ends, so the next Start is a fresh one
        case release
    }

    /// The Inkling server reports ready or not to everyone using it. One that is not ready (it did not start, or
    /// ran out of memory later) is only ended when its last user leaves, so the Mac must leave too.
    static func afterInklingReport(ready: Bool) -> Hold { ready ? .keep : .release }

    /// The speech models' process is shared too. After a failed load it is ended only when no phone's own voice
    /// is using it; a phone that is talking keeps it.
    static func endsSpeechProcessAfterFailedLoad(phoneUsingSpeech: Bool) -> Bool { !phoneUsingSpeech }
}
