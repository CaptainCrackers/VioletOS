// The local models belong to this Mac (VioletAgent/MacLocalModels.swift): when they start by themselves, what the
// Start button answers with no phone, what the Mac does when a start fails, and what a removal stops, in order.
// No sentence about starting a model asks for a phone. Run by `make test-unit` on a Mac.
import Foundation

var failures = 0
func check(_ ok: @autoclosure () -> Bool, _ what: String, line: Int = #line) {
    if !ok() { failures += 1; print("FAIL (line \(line)): \(what)") }
}

@main
struct MacLocalModelsHost {
    static func record(_ path: ModelPath?, done: Bool = true) -> OnboardingRecord {
        var r = OnboardingRecord()
        r.done = done
        r.path = path
        return r
    }

    static func auto(_ path: ModelPath?, done: Bool = true, canStart: Bool = true, support: LocalSupport = .supported,
                     speechEnabled: Bool = true, allBro: Bool = false) -> Bool {
        MacLocalModels.autoStarts(record: record(path, done: done), canStart: canStart, support: support,
                                  speechEnabled: speechEnabled, allBro: allBro)
    }

    static func main() {
        // starting by themselves: no phone and no emulator appear anywhere in the rule
        check(auto(.local), "Local chosen, installed, able Mac: starts with no phone")
        check(auto(.both), "Both chosen: starts with no phone")
        check(!auto(.chatGPT), "ChatGPT alone chosen: nothing loads by itself")
        check(!auto(nil), "here before the choice existed: nothing loads by itself")
        check(!auto(.local, done: false), "setup not finished: nothing loads yet")
        check(!auto(.local, canStart: false), "not all installed, or still arriving: nothing starts")
        check(!auto(.both, support: .needsMemory(haveGB: 16)), "under the memory floor: no start by itself")
        check(!auto(.local, support: .needsAppleSilicon), "not Apple silicon: no start")
        check(auto(.local, support: .needsSpace(freeGB: 3)), "little free space does not stop what is installed")
        check(!auto(.local, speechEnabled: false), "--no-speech or --no-inference: no start")
        check(!auto(.both, allBro: true), "every phone on Bro: no start")

        // canStart is LocalModelStartup's: both installed and nothing pending
        var pending = ModelInstallSnapshot()
        check(LocalModelStartup.canStart(snapshot: pending, speechInstalled: true, inklingInstalled: true), "both here, nothing arriving")
        check(!auto(.local, canStart: LocalModelStartup.canStart(snapshot: pending, speechInstalled: true, inklingInstalled: false)),
              "Inkling missing: no start")
        pending.queuedUnits = [.inkling]
        check(!auto(.local, canStart: LocalModelStartup.canStart(snapshot: pending, speechInstalled: true, inklingInstalled: true)),
              "an install still queued: no start yet")

        // the Start button, with no phone
        func answer(_ unit: ModelInstallUnit, inkling: Bool = true, speech: Bool = true, enabled: Bool = true) -> MacLocalModels.StartAnswer {
            MacLocalModels.startAnswer(unit, inklingInstalled: inkling, speechInstalled: speech, speechEnabled: enabled)
        }
        check(answer(.inkling) == .start("Starting Inkling 2 Mini on this Mac…"), "Start Inkling starts it here")
        check(answer(.speechStack) == .start("Loading the voice models on this Mac…"), "Start Speech loads it here")
        check(answer(.inkling, inkling: false) == .refuse("Install Inkling 2 Mini to start it."), "Inkling not installed")
        check(answer(.speechStack, speech: false) == .refuse("Install the voice models to start them."), "Speech not installed")
        check(answer(.inkling, speech: false) == .refuse("Install the voice models to start them."),
              "Inkling does not run without Speech, as the removal says")
        check(answer(.speechStack, inkling: false).starts, "Speech does not wait for Inkling")
        check(!answer(.inkling, enabled: false).starts && !answer(.speechStack, enabled: false).starts, "a run with them switched off")
        // under the memory floor the button is allowed: the rule takes no memory at all, and a failure says why
        check(answer(.inkling).starts && !auto(.local, support: .needsMemory(haveGB: 16)),
              "under the floor: no start by itself, but the button may try")

        // no sentence about starting a model asks for a phone
        var said: [String] = [MacLocalModels.startingInkling, MacLocalModels.startingSpeech, MacLocalModels.installInkling,
                              MacLocalModels.installSpeech, MacLocalModels.switchedOff, MacLocalModels.installedOnThisMac,
                              MacLocalChatCopy.answersHere, MacLocalChatCopy.notStarted, MacLocalChatCopy.start,
                              MacLocalChatCopy.starting, MacLocalChatCopy.notRunning, MacLocalChatCopy.outOfMemory,
                              MacLocalChatCopy.stopped, MacLocalChatCopy.busy, MacLocalChatCopy.noAnswer, MacLocalChatCopy.tooLong,
                              LocalModelsBadge.installed.help, LocalModelsBadge.ready.help, LocalWait.starting,
                              LocalWait.downloading, LocalWait.paused, LocalWait.stopped]
        for unit in ModelInstallUnit.allCases {
            for inkling in [true, false] { for speech in [true, false] { for enabled in [true, false] {
                said.append(answer(unit, inkling: inkling, speech: speech, enabled: enabled).sentence)
            } } }
        }
        for sentence in said {
            let lower = sentence.lowercased()
            check(!lower.contains("pair a phone") && !lower.contains("pair it") && !lower.contains("emulator")
                  && !lower.contains("your violet"), "asks for a phone or the emulator: \(sentence)")
        }
        // the sidebar with no phone: each word is true of the state it shows in. The caller counts this Mac's own
        // Inkling, loading or running, as something to chat with (OnboardingView's SidebarModelsItem).
        check(LocalModelsBadge.installed.help == "Local models are installed on this Mac", "the sidebar, installed with no phone")
        check(!LocalModelsBadge.installed.help.lowercased().contains("running"), "installed is shown only while nothing runs: it does not say running")
        // (which word shows while this Mac loads, runs, or does neither is Tests/OnboardingHost.swift's)

        // a start that failed is not tried again by itself (the chat appearing asks every time it is shown)
        check(MacLocalModels.startsByItself(wanted: true, lastStartFailed: false), "wanted, never failed: starts")
        check(!MacLocalModels.startsByItself(wanted: true, lastStartFailed: true), "the last start failed: waits for the owner's Start")
        check(!MacLocalModels.startsByItself(wanted: false, lastStartFailed: false), "not wanted: nothing starts")

        // what Start says: "Starting…" only while this Mac is starting it
        check(MacLocalModels.saidAfterStart(answer(.inkling), startingNow: true) == "Starting Inkling 2 Mini on this Mac…", "Start began a start: said")
        check(MacLocalModels.saidAfterStart(answer(.inkling), startingNow: false) == nil, "Inkling already runs here: nothing is said, the row shows it")
        check(MacLocalModels.saidAfterStart(answer(.speechStack), startingNow: false) == nil, "Speech already loaded here: nothing is said")
        check(MacLocalModels.saidAfterStart(answer(.speechStack), startingNow: true) == "Loading the voice models on this Mac…", "Speech began loading: said")
        check(MacLocalModels.saidAfterStart(answer(.inkling, inkling: false), startingNow: false) == "Install Inkling 2 Mini to start it.", "a refusal is always said")

        // the line under "On this Mac" is taken down when what it says has passed
        typealias Here = MacLocalModels.Here
        func still(_ said: String?, _ here: Here) -> String? { MacLocalModels.stillSaid(said, here: here) }
        let both = Here(inklingInstalled: true, speechInstalled: true)
        let running = Here(inklingInstalled: true, speechInstalled: true, inklingActive: true, speechActive: true)
        check(still(MacLocalModels.installSpeech, Here(inklingInstalled: true)) == MacLocalModels.installSpeech, "Speech still missing: still said")
        check(still(MacLocalModels.installSpeech, both) == nil, "Speech installed: \"Install the voice models\" is taken down")
        check(still(MacLocalModels.installInkling, Here()) == MacLocalModels.installInkling
              && still(MacLocalModels.installInkling, both) == nil, "the same for Inkling")
        check(MacLocalModels.inklingInstalledSaid == "Inkling 2 Mini installed." && MacLocalModels.speechInstalledSaid == "Local voice models installed.",
              "what is said when an install finishes")
        check(still(MacLocalModels.inklingInstalledSaid, both) == MacLocalModels.inklingInstalledSaid, "just installed, not started: still said")
        check(still(MacLocalModels.inklingInstalledSaid, running) == nil, "Inkling runs: its row says Ready, the line goes")
        check(still(MacLocalModels.inklingInstalledSaid, Here()) == nil, "Inkling removed since: the line goes")
        check(still(MacLocalModels.speechInstalledSaid, both) == MacLocalModels.speechInstalledSaid
              && still(MacLocalModels.speechInstalledSaid, running) == nil && still(MacLocalModels.speechInstalledSaid, Here()) == nil,
              "the same for Speech")
        let removed = ModelRemovalCopy.result(unit: .speechStack, outcome: .removed(freedBytes: 3_940_000_000))
        check(still(removed, Here(inklingInstalled: true)) == removed, "Speech removed and still gone: said")
        check(still(removed, both) == nil, "installed again: \"removed\" is taken down")
        let partRemoved = ModelRemovalCopy.partResult(name: "Silero VAD", outcome: .removed(freedBytes: 2_000_000))
        check(still(partRemoved, Here(inklingInstalled: true)) == partRemoved, "a part of Speech removed and Speech not back: said")
        check(still(partRemoved, both) == nil, "Speech installed again: the part's \"removed\" is taken down")
        let inklingRemoved = ModelRemovalCopy.result(unit: .inkling, outcome: .removed(freedBytes: 0))
        check(still(inklingRemoved, Here(speechInstalled: true)) == inklingRemoved && still(inklingRemoved, both) == nil, "the same for Inkling")
        check(still("Importing Inkling assets from Downloads…", running) != nil && still(MacLocalModels.switchedOff, running) != nil,
              "anything else stays until something else is said")
        check(still(nil, running) == nil, "nothing said, nothing shown")

        // a failed start: the Mac leaves the server so its last user's leaving ends it
        check(MacLocalModels.afterInklingReport(ready: true) == .keep, "ready: the Mac keeps its place")
        check(MacLocalModels.afterInklingReport(ready: false) == .release, "not ready (did not start, or out of memory later): the Mac leaves")
        check(MacLocalModels.endsSpeechProcessAfterFailedLoad(phoneUsingSpeech: false), "a failed load with no phone talking ends the process")
        check(!MacLocalModels.endsSpeechProcessAfterFailedLoad(phoneUsingSpeech: true), "a phone that is talking keeps it")

        // removal: the Mac's own stops are in the list, after the phones' and before the shared process
        check(ModelRemovalStops.host(.inkling) == [.pauseLocalSetup, .phones, .inklingServer], "Remove Inkling stops the Mac's place at its server")
        check(ModelRemovalStops.host(.speechStack) == [.pauseLocalSetup, .phones, .inklingServer, .speechDaemon],
              "Remove Speech stops the Mac's Inkling too, then the speech models")
        // (that a removal checks, then stops, then deletes, then settles is Tests/ModelRemovalHost.swift's)
        // the stops themselves, as HostModel carries them out: which, and in what order
        final class Stops: MacModelStopping {
            var did: [String] = []
            func pauseLocalSetup() { did.append("pause setup") }
            func stopPhones(for unit: ModelInstallUnit) { did.append("phones stop \(unit)") }
            func closePhones() { did.append("phones close") }
            func stopMacInkling() { did.append("mac inkling") }
            func stopMacSpeechLoader() { did.append("mac speech loader") }
            func stopSpeechProcess() { did.append("speech process") }
        }
        var stops = Stops()
        MacModelStops.removal(of: .inkling, on: stops)
        check(stops.did == ["pause setup", "phones stop inkling", "mac inkling"],
              "Remove Inkling: the phones leave, then the Mac leaves its server; Speech is untouched: \(stops.did)")
        stops = Stops()
        MacModelStops.removal(of: .speechStack, on: stops)
        check(stops.did == ["pause setup", "phones stop speechStack", "mac inkling", "mac speech loader", "speech process"],
              "Remove Speech: phones, the Mac's Inkling, the Mac's loader, and the shared process last: \(stops.did)")
        stops = Stops()
        MacModelStops.quit(on: stops)
        check(stops.did == ["phones close", "mac inkling", "mac speech loader", "speech process"],
              "quit: nothing the Mac started is left running, and the shared process ends last: \(stops.did)")
        // through the removal itself: every stop is made after the check and before anything is deleted
        final class Steps: ModelRemovalSteps {
            let stops = Stops()
            func plan(_ unit: ModelInstallUnit) throws -> ModelRemovalPlan { stops.did.append("check"); throw ModelRemovalError.busy }
            func stopUsers(of unit: ModelInstallUnit) { MacModelStops.removal(of: unit, on: stops) }
            func delete(_ plan: ModelRemovalPlan) -> ModelRemovalResult { fatalError("nothing is deleted after a refused check") }
            func settle(_ unit: ModelInstallUnit, result: ModelRemovalResult) { stops.did.append("settle") }
        }
        let refused = Steps()
        check(ModelRemoval.run(.speechStack, installBusy: false, steps: refused) == .refused(.busy) && refused.stops.did == ["check"],
              "a removal that may not happen stops nothing on this Mac: \(refused.stops.did)")

        // who answers the chat with no phone
        func local(_ path: ModelPath?, connected: Bool, installed: Bool = true) -> Bool {
            MacLocalChatRule.localAnswers(wantsLocal: path?.wantsLocal == true, wantsChatGPT: path?.wantsChatGPT != false,
                                          chatGPTConnected: connected, localInstalled: installed)
        }
        check(local(.local, connected: false) && local(.local, connected: true), "Local chosen: Inkling answers")
        check(local(.local, connected: false, installed: false), "Local chosen, still downloading: still Inkling's chat (it waits)")
        check(local(.both, connected: false), "Both, ChatGPT not connected: Inkling answers")
        check(!local(.both, connected: true), "Both, ChatGPT connected: ChatGPT answers")
        check(!local(.both, connected: false, installed: false), "Both, nothing installed yet: ChatGPT's sign-in is what is offered")
        check(!local(.chatGPT, connected: false) && !local(nil, connected: false), "ChatGPT alone, or no choice: ChatGPT")

        if failures > 0 { print("\(failures) failed"); exit(1) }
        print("MacLocalModelsHost: ok")
    }
}
