import Foundation

private final class StartupExecutor: ModelInstallExecutor, @unchecked Sendable {
    final class Token: ModelInstallCancelToken, @unchecked Sendable { func cancel() {} }
    var installed = Set<ModelInstallUnit>()
    var finishes: [ModelInstallUnit: @Sendable (ModelInstallOutcome) -> Void] = [:]
    func start(unit: ModelInstallUnit, onEvent: @escaping @Sendable (ModelInstallEvent) -> Void,
               onFinish: @escaping @Sendable (ModelInstallOutcome) -> Void) -> any ModelInstallCancelToken {
        finishes[unit] = onFinish
        return Token()
    }
    func verifyInstalled(unit: ModelInstallUnit) -> Bool { installed.contains(unit) }
    func hasResumablePartialData(unit: ModelInstallUnit) -> Bool { false }
    func finish(_ unit: ModelInstallUnit) {
        installed.insert(unit)
        finishes[unit]?(.completed)
    }
}

@main enum LocalModelStartupHost {
    static func main() {
        var snapshot = ModelInstallSnapshot()
        snapshot.activeUnit = .speechStack
        snapshot.queuedUnits = [.inkling]
        snapshot.localVoiceGroup.detail = "Downloading speech detection…"
        precondition(!LocalModelStartup.canStart(snapshot: snapshot, speechInstalled: false, inklingInstalled: false))
        precondition(LocalModelStartup.waitHint(snapshot) == "Downloading speech detection…")
        precondition(!LocalModelStartup.canWarmSpeech(snapshot, installed: true), "Speech still installing keeps real progress")
        snapshot.activeUnit = .inkling
        snapshot.queuedUnits = []
        snapshot.byModelID["voice-vad"] = ModelInstallState(modelID: "voice-vad", phase: .readyToStart)
        snapshot.byModelID["inkling-llm"] = ModelInstallState(modelID: "inkling-llm", phase: .downloading, detail: "Downloading Inkling checkpoint…")
        precondition(!LocalModelStartup.canStart(snapshot: snapshot, speechInstalled: true, inklingInstalled: false))
        precondition(LocalModelStartup.canWarmSpeech(snapshot, installed: true), "Verified speech warms during Inkling download")
        precondition(LocalModelStartup.waitHint(snapshot) == "Downloading Inkling checkpoint…")
        precondition(!LocalModelStartup.canStart(snapshot: snapshot, speechInstalled: true, inklingInstalled: true), "Wait for installer verification even when files appeared")
        snapshot.activeUnit = nil
        precondition(LocalModelStartup.canStart(snapshot: snapshot, speechInstalled: true, inklingInstalled: true))
        precondition(LocalModelStartup.waitHint(snapshot) == nil && LocalModelStartup.canWarmSpeech(snapshot, installed: true))
        precondition(!LocalModelStartup.canStart(snapshot: snapshot, speechInstalled: true, inklingInstalled: false))
        precondition(!LocalModelStartup.canStart(snapshot: snapshot, speechInstalled: false, inklingInstalled: true))
        precondition(LocalModelStartup.canWarmSpeech(ModelInstallSnapshot(), installed: true), "Standalone Speech never invents an unqueued Inkling download")
        precondition(!LocalModelStartup.canWarmSpeech(snapshot, installed: false))
        snapshot.queuedUnits = [.speechStack]
        precondition(!LocalModelStartup.canWarmSpeech(snapshot, installed: true))
        snapshot.queuedUnits = [.inkling]
        precondition(LocalModelStartup.canWarmSpeech(snapshot, installed: true))
        for phase in [ModelInstallPhase.verifying, .failed("verification"), .cancelled, .installing] {
            snapshot.byModelID["voice-vad"] = ModelInstallState(modelID: "voice-vad", phase: phase)
            precondition(!LocalModelStartup.canWarmSpeech(snapshot, installed: true))
        }
        for speechFirst in [true, false] {
            let executor = StartupExecutor()
            let coordinator = ModelInstallCoordinator(executor: executor, dispatchToMain: { $0() })
            let first: ModelInstallUnit = speechFirst ? .speechStack : .inkling
            let second: ModelInstallUnit = speechFirst ? .inkling : .speechStack
            coordinator.install(modelID: first.modelIDs[0])
            coordinator.install(modelID: second.modelIDs[0])
            executor.finish(first)
            precondition(LocalModelStartup.canWarmSpeech(coordinator.snapshot,
                installed: executor.installed.contains(.speechStack)) == speechFirst,
                "Only completed speech is eligible before the queue drains")
            precondition(!LocalModelStartup.canStart(snapshot: coordinator.snapshot,
                speechInstalled: executor.installed.contains(.speechStack), inklingInstalled: executor.installed.contains(.inkling)),
                "Finishing only one download must not start a broken local conversation")
            executor.finish(second)
            precondition(LocalModelStartup.canWarmSpeech(coordinator.snapshot, installed: true))
            precondition(LocalModelStartup.canStart(snapshot: coordinator.snapshot,
                speechInstalled: executor.installed.contains(.speechStack), inklingInstalled: executor.installed.contains(.inkling)),
                "Finishing both downloads makes automatic startup eligible in either order")
        }
        // Existing Inkling + newly installed Speech also becomes eligible. This is
        // shared by local-only and signed-in ChatGPT with local speech.
        let hybridExecutor = StartupExecutor()
        hybridExecutor.installed = [.inkling]
        let hybrid = ModelInstallCoordinator(executor: hybridExecutor, dispatchToMain: { $0() })
        hybrid.reconcileRuntime(ModelInstallRuntimeState(inklingInstalled: true))
        hybrid.install(modelID: "voice-vad")
        precondition(!LocalModelStartup.canStart(snapshot: hybrid.snapshot, speechInstalled: false, inklingInstalled: true))
        hybridExecutor.finish(.speechStack)
        precondition(LocalModelStartup.canStart(snapshot: hybrid.snapshot, speechInstalled: true, inklingInstalled: true),
                     "Speech completion must enable the existing hybrid ChatGPT+Inkling route as well")
        print("LocalModelStartupHost: cold setup, waiting, completion orders, hybrid completion and standalone Speech checks passed")
    }
}
