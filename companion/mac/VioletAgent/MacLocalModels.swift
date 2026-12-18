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
    /// the sidebar's help, with the models installed, no phone, and nothing loading or running yet (while they
    /// load the sidebar says Starting…, and once Inkling answers it says so)
    static let installedOnThisMac = "Local models are installed on this Mac"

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

    /// One model, by itself: a start that failed on this Mac is not tried again until the owner presses Start
    /// (the row keeps saying why it failed meanwhile). Start, and removing the model, clear the failure.
    static func startsByItself(wanted: Bool, lastStartFailed: Bool) -> Bool { wanted && !lastStartFailed }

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
            // Inkling runs on the Python environment, not on the speech weights.
            if !inklingInstalled { return .refuse(installInkling) }
            return .start(startingInkling)
        case .speechStack:
            return speechInstalled ? .start(startingSpeech) : .refuse(installSpeech)
        }
    }

    /// What the Models page says after Start was pressed. "Starting…" is said only while this Mac is starting it:
    /// when the model already runs here nothing began, so nothing is said and the row speaks for itself.
    static func saidAfterStart(_ answer: StartAnswer, startingNow: Bool) -> String? {
        switch answer {
        case .refuse(let why): return why
        case .start(let said): return startingNow ? said : nil
        }
    }

    // MARK: the line under "On this Mac"

    static let inklingInstalledSaid = "Inkling 2 Mini installed."
    static let speechInstalledSaid = "Local voice models installed."

    /// What this Mac has now, for deciding whether the line still describes it.
    struct Here: Equatable {
        var inklingInstalled = false
        var speechInstalled = false
        /// starting or running
        var inklingActive = false
        var speechActive = false
    }

    /// The line is said about one moment and is taken down when that moment has passed: "Install … to start"
    /// once it is installed, "… installed." once the model starts (its row says so) or is gone, "… removed."
    /// once it is installed again. Anything else stays until something else is said.
    static func stillSaid(_ said: String?, here: Here) -> String? {
        guard let said else { return nil }
        let stale: Bool
        switch said {
        case installSpeech: stale = here.speechInstalled
        case installInkling: stale = here.inklingInstalled
        case inklingInstalledSaid: stale = here.inklingActive || !here.inklingInstalled
        case speechInstalledSaid: stale = here.speechActive || !here.speechInstalled
        default:
            stale = (here.inklingInstalled && said.hasPrefix(ModelRemovalCopy.removed(.inkling)))
                || (here.speechInstalled && said.hasPrefix(ModelRemovalCopy.removed(.speechStack)))
                || (here.speechInstalled && said.hasSuffix(ModelRemovalCopy.installSpeechAgain))
        }
        return stale ? nil : said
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

// MARK: stopping, in order

/// The things that stop when a model is removed or the app quits. HostModel carries each out; the order is
/// MacModelStops', and Tests/MacLocalModelsHost.swift drives it with a fake.
protocol MacModelStopping {
    func pauseLocalSetup()
    /// each phone's agent stops what it runs on this model
    func stopPhones(for unit: ModelInstallUnit)
    /// every phone's agent ends (the app is quitting)
    func closePhones()
    /// the Mac's own place among the Inkling server's users
    func stopMacInkling()
    /// the Mac's own loading of the speech models
    func stopMacSpeechLoader()
    /// the speech process every phone and the Mac share
    func stopSpeechProcess()
}

enum MacModelStops {
    /// Before anything is deleted: ModelRemovalStops.host's list, in its order.
    static func removal(of unit: ModelInstallUnit, on stopper: MacModelStopping) {
        for stop in ModelRemovalStops.host(unit) {
            switch stop {
            case .pauseLocalSetup: stopper.pauseLocalSetup()
            case .phones: stopper.stopPhones(for: unit)
            // the Mac's own place at the Inkling server: after the phones', so the last one leaving ends it
            case .inklingServer: stopper.stopMacInkling()
            // the Mac's own loading first, then the process every phone shares
            case .speechDaemon:
                stopper.stopMacSpeechLoader()
                stopper.stopSpeechProcess()
            case .build, .voice, .builder, .appAnswers: break  // each phone's own
            }
        }
    }

    /// The app is quitting: the phones' agents first, the Mac's own last, so nothing it started is left running.
    static func quit(on stopper: MacModelStopping) {
        stopper.closePhones()
        stopper.stopMacInkling()
        stopper.stopMacSpeechLoader()
        stopper.stopSpeechProcess()
    }
}
