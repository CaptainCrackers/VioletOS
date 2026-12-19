// Compile alongside VioletAgent/ModelInstaller.swift and VioletAgent/LocalModelsStatus.swift
// and run the resulting host executable.
import Foundation

private final class ControlledCancelToken: ModelInstallCancelToken, @unchecked Sendable {
    private(set) var cancelCount = 0
    var onCancel: (() -> Void)?

    func cancel() {
        cancelCount += 1
        onCancel?()
    }
}

private final class ControlledExecutor: ModelInstallExecutor, @unchecked Sendable {
    struct Run {
        let unit: ModelInstallUnit
        let token: ControlledCancelToken
        let onEvent: @Sendable (ModelInstallEvent) -> Void
        let onFinish: @Sendable (ModelInstallOutcome) -> Void
    }

    var installed: Set<ModelInstallUnit> = []
    var resumable: Set<ModelInstallUnit> = []
    private(set) var startedUnits: [ModelInstallUnit] = []
    private(set) var runs: [Run] = []

    var latestRun: Run? { runs.last }

    func start(
        unit: ModelInstallUnit,
        onEvent: @escaping @Sendable (ModelInstallEvent) -> Void,
        onFinish: @escaping @Sendable (ModelInstallOutcome) -> Void
    ) -> any ModelInstallCancelToken {
        startedUnits.append(unit)
        let token = ControlledCancelToken()
        runs.append(Run(unit: unit, token: token, onEvent: onEvent, onFinish: onFinish))
        return token
    }

    func verifyInstalled(unit: ModelInstallUnit) -> Bool {
        installed.contains(unit)
    }

    func hasResumablePartialData(unit: ModelInstallUnit) -> Bool {
        resumable.contains(unit)
    }
}

private func assert(_ condition: @autoclosure () -> Bool, _ message: String = "Assertion failed", line: UInt = #line) {
    if !condition() {
        fatalError("ModelInstallerHost.swift:\(line): \(message)")
    }
}

@main
enum ModelInstallerHost {
    static func main() throws {
        testSuccessPathAndMeasuredProgress()
        testIndeterminateProgressHonesty()
        testNeverReadyBeforeVerificationMet()
        testDuplicateClicksIdempotency()
        testFailureAndInlineRetry()
        testCancellationAndResume()
        testNavigationPersistenceDuringActiveInstall()
        testInstallAllScopeReconciliation()
        testFixtureModes()
        testErrorClassifierPlainLanguage()
        try testSpeechPythonDiscovery()
        try testSpeechExecutorPassesBundledPython()
        print("ModelInstallerHost: all 12 scenarios passed")
    }

    private static func makeCoordinator(_ executor: ControlledExecutor) -> ModelInstallCoordinator {
        ModelInstallCoordinator(executor: executor, dispatchToMain: { $0() })
    }

    private static func testSuccessPathAndMeasuredProgress() {
        let executor = ControlledExecutor()
        let coordinator = makeCoordinator(executor)

        var observedSnapshots: [ModelInstallSnapshot] = []
        var installedUnits: [ModelInstallUnit] = []
        coordinator.onChange = { observedSnapshots.append($0) }
        coordinator.onUnitInstalled = { installedUnits.append($0) }

        // 1. Immediate synchronous transition to .preparing on Install click
        coordinator.install(modelID: "inkling-llm")
        assert(executor.startedUnits == [.inkling], "Expected inkling start")
        let prepState = coordinator.snapshot.state(for: "inkling-llm")!
        assert(prepState.phase == .preparing, "Expected immediate .preparing, got \(prepState.phase)")
        assert(prepState.canCancel, "Active install should be cancellable")
        assert(coordinator.snapshot.localVoiceGroup.phase == .preparing)
        assert(coordinator.snapshot.lastAnnouncement?.phase == .preparing)

        let run = executor.latestRun!

        // 2. Measured download progress
        let total: Int64 = ModelInstallCatalog.estimatedInklingBytes
        let partial: Int64 = 6_934_000_000
        run.onEvent(ModelInstallEvent(
            phase: .downloading,
            targetModelID: "inkling-llm",
            progress: ModelInstallProgress(
                downloadedBytes: partial,
                totalBytes: total,
                bytesPerSecond: 50_000_000,
                currentItem: "model-00002-of-00004.safetensors",
                completedItems: 1,
                totalItems: 4
            ),
            detail: "Downloading model-00002-of-00004.safetensors",
            hasResumableData: true
        ))
        let dlState = coordinator.snapshot.state(for: "inkling-llm")!
        assert(dlState.phase == .downloading)
        assert(dlState.progress?.fraction != nil && abs(dlState.progress!.fraction! - 0.4) < 0.001)
        assert(dlState.progress?.percent == 40)
        assert(dlState.progress?.formattedBytes?.contains("of") == true)
        assert(dlState.progress?.formattedSpeed != nil)
        assert(coordinator.snapshot.localVoiceGroup.phase == .downloading)
        assert(coordinator.snapshot.localVoiceGroup.progress?.percent == 40)
        assert(!dlState.phase.isTerminalReady)

        // 3. Verification phase
        run.onEvent(ModelInstallEvent(
            phase: .verifying,
            targetModelID: "inkling-llm",
            progress: ModelInstallProgress(downloadedBytes: total, totalBytes: total),
            detail: "Verifying checksums…"
        ))
        assert(coordinator.snapshot.state(for: "inkling-llm")?.phase == .verifying)
        assert(coordinator.snapshot.localVoiceGroup.phase == .verifying)
        assert(coordinator.snapshot.state(for: "inkling-llm")?.phase.isTerminalReady == false)

        // 4. Installing phase
        run.onEvent(ModelInstallEvent(
            phase: .installing,
            targetModelID: "inkling-llm",
            progress: ModelInstallProgress(downloadedBytes: total, totalBytes: total),
            detail: "Finalizing checkpoint…"
        ))
        assert(coordinator.snapshot.state(for: "inkling-llm")?.phase == .installing)
        assert(coordinator.snapshot.localVoiceGroup.phase == .installing)

        // 5. Complete with real verification passing -> readyToStart
        executor.installed.insert(.inkling)
        run.onFinish(.completed)
        assert(installedUnits == [.inkling])
        let readyToStart = coordinator.snapshot.state(for: "inkling-llm")!
        assert(readyToStart.phase == .readyToStart, "Expected .readyToStart, got \(readyToStart.phase)")
        assert(!readyToStart.canCancel && !readyToStart.canRetry)

        // 6. Runtime comes online -> readyToUse
        var rt = ModelInstallRuntimeState()
        rt.inklingInstalled = true
        rt.inklingReady = true
        coordinator.reconcileRuntime(rt)
        let readyToUse = coordinator.snapshot.state(for: "inkling-llm")!
        assert(readyToUse.phase == .readyToUse, "Expected .readyToUse, got \(readyToUse.phase)")
        assert(observedSnapshots.count >= 5)
    }

    private static func testIndeterminateProgressHonesty() {
        let executor = ControlledExecutor()
        let coordinator = makeCoordinator(executor)
        coordinator.install(modelID: "voice-vad")

        let run = executor.latestRun!
        run.onEvent(ModelInstallEvent(
            phase: .downloading,
            targetModelID: "voice-vad",
            progress: ModelInstallProgress(downloadedBytes: nil, totalBytes: nil, currentItem: "silero-vad"),
            detail: "Downloading speech detection…"
        ))
        let state = coordinator.snapshot.state(for: "voice-vad")!
        assert(state.phase == .downloading)
        assert(state.progress?.fraction == nil, "Unknown byte counts must yield nil fraction (indeterminate)")
        assert(state.progress?.percent == nil)
        assert(state.progress?.formattedBytes == nil)

        // Partial downloadedBytes without totalBytes still has nil fraction
        let bytesOnly = ModelInstallProgress(downloadedBytes: 12_500_000, totalBytes: nil)
        assert(bytesOnly.fraction == nil)
        assert(bytesOnly.formattedBytes != nil)
    }

    private static func testNeverReadyBeforeVerificationMet() {
        let executor = ControlledExecutor()
        let coordinator = makeCoordinator(executor)
        coordinator.install(modelID: "inkling-llm")

        // Executor reports .completed, but verifyInstalled(.inkling) is FALSE!
        executor.latestRun!.onFinish(.completed)

        let state = coordinator.snapshot.state(for: "inkling-llm")!
        assert(!state.phase.isTerminalReady, "Must NEVER be ready when verifyInstalled returns false")
        assert(state.phase.failureReason != nil, "Expected .failed when verification fails, got \(state.phase)")
        assert(state.canRetry, "Failed verification should allow inline retry")
        assert(coordinator.snapshot.localVoiceGroup.phase.failureReason != nil)
    }

    private static func testDuplicateClicksIdempotency() {
        let executor = ControlledExecutor()
        let coordinator = makeCoordinator(executor)

        // Rapid duplicate clicks on Install Inkling
        coordinator.install(modelID: "inkling-llm")
        coordinator.install(modelID: "inkling-llm")
        coordinator.install(modelID: "inkling-llm")
        assert(executor.startedUnits == [.inkling], "Duplicate single-model clicks must not spawn duplicate installers")

        // Rapid duplicate clicks on Install All while Inkling is active
        coordinator.installAllLocalVoice()
        coordinator.installAllLocalVoice()
        coordinator.installAllLocalVoice()
        assert(executor.startedUnits == [.inkling], "Speech stack should be queued, not started concurrently")
        assert(coordinator.snapshot.queuedUnits == [.speechStack], "Speech stack should be queued exactly once")

        // Duplicate clicks on speech models while queued
        coordinator.install(modelID: "voice-vad")
        coordinator.install(modelID: "voice-tts")
        assert(coordinator.snapshot.queuedUnits == [.speechStack], "Queued speech stack must not duplicate")
    }

    private static func testFailureAndInlineRetry() {
        let executor = ControlledExecutor()
        let coordinator = makeCoordinator(executor)
        coordinator.install(modelID: "inkling-llm")

        let run1 = executor.latestRun!
        run1.onEvent(ModelInstallEvent(
            phase: .downloading,
            targetModelID: "inkling-llm",
            progress: ModelInstallProgress(downloadedBytes: 2_000_000_000, totalBytes: ModelInstallCatalog.estimatedInklingBytes),
            detail: "Downloading…",
            hasResumableData: true
        ))
        executor.resumable.insert(.inkling)
        run1.onFinish(.failed(message: "Unable to reach the download server. Check your internet connection and retry.", resumable: true))

        let failed = coordinator.snapshot.state(for: "inkling-llm")!
        assert(failed.phase.failureReason?.contains("internet connection") == true)
        assert(failed.errorMessage?.contains("internet connection") == true)
        assert(failed.canRetry)
        assert(failed.canResume)
        assert(coordinator.snapshot.localVoiceGroup.canRetry)
        assert(coordinator.snapshot.localVoiceGroup.errorMessage != nil)

        // Inline Retry recovers cleanly
        coordinator.retry(modelID: "inkling-llm")
        assert(executor.startedUnits == [.inkling, .inkling])
        assert(coordinator.snapshot.state(for: "inkling-llm")?.phase == .preparing)

        executor.installed.insert(.inkling)
        executor.resumable.remove(.inkling)
        executor.latestRun!.onFinish(.completed)

        let recovered = coordinator.snapshot.state(for: "inkling-llm")!
        assert(recovered.phase == .readyToStart)
        assert(recovered.errorMessage == nil)
        assert(!recovered.canRetry)
    }

    private static func testCancellationAndResume() {
        let executor = ControlledExecutor()
        let coordinator = makeCoordinator(executor)

        // Start Install All (speechStack active, inkling queued)
        coordinator.installAllLocalVoice()
        assert(executor.startedUnits == [.speechStack])
        assert(coordinator.snapshot.queuedUnits == [.inkling])

        let speechRun = executor.latestRun!
        speechRun.onEvent(ModelInstallEvent(
            phase: .downloading,
            targetModelID: "voice-asr-final",
            progress: ModelInstallProgress(downloadedBytes: 300_000_000, totalBytes: 600_000_000),
            detail: "Downloading transcription…",
            hasResumableData: true
        ))

        // Cancel everything
        coordinator.cancel(modelID: nil)
        assert(speechRun.token.cancelCount == 1, "Active token must receive cancel()")
        assert(coordinator.snapshot.state(for: "voice-asr-final")?.phase == .cancelling)
        assert(coordinator.snapshot.state(for: "voice-asr-final")?.canCancel == false, "Already cancelling")
        assert(coordinator.snapshot.queuedUnits.isEmpty, "Queued units should be cleared on cancel")
        assert(coordinator.snapshot.state(for: "inkling-llm")?.phase == .cancelled)

        // Process exits cancelled with resumable partial data
        executor.resumable.insert(.speechStack)
        speechRun.onFinish(.cancelled(resumable: true))

        let cancelledSpeech = coordinator.snapshot.state(for: "voice-asr-final")!
        assert(cancelledSpeech.phase == .cancelled)
        assert(cancelledSpeech.hasResumableData)
        assert(cancelledSpeech.canResume)
        assert(coordinator.snapshot.localVoiceGroup.phase == .cancelled)
        assert(coordinator.snapshot.localVoiceGroup.canResume)
        assert(coordinator.snapshot.installAllScope.canResume)
        assert(coordinator.snapshot.installAllScope.buttonTitle.contains("Resume"))

        // Resume recovers cleanly
        coordinator.resume(modelID: "voice-asr-final")
        assert(executor.startedUnits == [.speechStack, .speechStack])
        assert(coordinator.snapshot.state(for: "voice-vad")?.phase == .preparing)
        executor.installed.insert(.speechStack)
        executor.resumable.remove(.speechStack)
        executor.latestRun!.onFinish(.completed)
        assert(coordinator.snapshot.state(for: "voice-asr-final")?.phase == .readyToStart)
    }

    private static func testNavigationPersistenceDuringActiveInstall() {
        let executor = ControlledExecutor()
        let coordinator = makeCoordinator(executor)

        // Start install, advance to 55% downloading
        coordinator.install(modelID: "inkling-llm")
        let run = executor.latestRun!
        run.onEvent(ModelInstallEvent(
            phase: .downloading,
            targetModelID: "inkling-llm",
            progress: ModelInstallProgress(downloadedBytes: ModelInstallCatalog.estimatedInklingBytes * 55 / 100, totalBytes: ModelInstallCatalog.estimatedInklingBytes, bytesPerSecond: 42_000_000),
            detail: "Downloading model-00003-of-00004.safetensors",
            hasResumableData: true
        ))

        // Simulate leaving Settings -> Models (view unmounts, observer detached)
        let beforeLeave = coordinator.snapshot
        coordinator.onChange = nil

        // Progress continues while user is on another screen
        run.onEvent(ModelInstallEvent(
            phase: .downloading,
            targetModelID: "inkling-llm",
            progress: ModelInstallProgress(downloadedBytes: ModelInstallCatalog.estimatedInklingBytes * 75 / 100, totalBytes: ModelInstallCatalog.estimatedInklingBytes, bytesPerSecond: 48_000_000),
            detail: "Downloading model-00004-of-00004.safetensors",
            hasResumableData: true
        ))

        // Simulate returning to Settings -> Models (re-reconciling runtime onAppear must NOT wipe active install!)
        coordinator.reconcileRuntime(ModelInstallRuntimeState(inklingInstalled: false, speechInstalled: false))

        let afterReturn = coordinator.snapshot
        assert(beforeLeave.state(for: "inkling-llm")?.progress?.percent == 55)
        assert(afterReturn.state(for: "inkling-llm")?.phase == .downloading, "Returning to Settings->Models must preserve active download")
        assert(afterReturn.state(for: "inkling-llm")?.progress?.percent == 75, "Live progress must advance and persist across navigation")
        assert(afterReturn.state(for: "inkling-llm")?.canCancel == true)
        assert(afterReturn.activeUnit == .inkling)
    }

    private static func testInstallAllScopeReconciliation() {
        let executor = ControlledExecutor()
        let coordinator = makeCoordinator(executor)

        // 1. All 6 Local Voice & Chat models missing; optional Locomo excluded
        let allMissing = coordinator.snapshot.installAllScope
        assert(allMissing.requiredModelIDs.count == 6)
        assert(allMissing.missingModelIDs.count == 6)
        assert(allMissing.includesInkling && allMissing.includesSpeechStack)
        assert(!allMissing.requiredModelIDs.contains("locomo-music"), "Locomo Music must remain optional/excluded")
        assert(allMissing.excludedOptionalNames.contains("Locomo Music"))
        assert(allMissing.buttonTitle == "Install All (6)", "got \(allMissing.buttonTitle)")
        assert(!allMissing.scopeSubtitle.contains("Locomo Music"), "Optional music plugins are hidden from Models")
        assert(allMissing.scopeSubtitle.contains("21.2 GB"), "fresh install estimates include all current speech models")
        assert(ModelInstallCatalog.estimatedInklingBytes == 17_335_000_000)
        assert(ModelInstallCatalog.estimatedSpeechBytes == 3_900_000_000)
        assert(allMissing.canInstall)

        // 2. Inkling installed -> Install All reconciles to 5 speech models only
        coordinator.reconcileRuntime(ModelInstallRuntimeState(inklingInstalled: true, speechInstalled: false))
        let speechOnly = coordinator.snapshot.installAllScope
        assert(speechOnly.missingModelIDs.count == 5)
        assert(!speechOnly.includesInkling && speechOnly.includesSpeechStack)
        assert(speechOnly.buttonTitle == "Install All (5)", "got \(speechOnly.buttonTitle)")

        // 3. Speech installed -> reconciles to Inkling only
        coordinator.reconcileRuntime(ModelInstallRuntimeState(inklingInstalled: false, speechInstalled: true))
        let inklingOnly = coordinator.snapshot.installAllScope
        assert(inklingOnly.missingModelIDs == ["inkling-llm"])
        assert(inklingOnly.includesInkling && !inklingOnly.includesSpeechStack)
        assert(inklingOnly.buttonTitle == "Install Inkling", "got \(inklingOnly.buttonTitle)")

        // 4. All installed -> canInstall == false
        coordinator.reconcileRuntime(ModelInstallRuntimeState(inklingInstalled: true, speechInstalled: true))
        let noneMissing = coordinator.snapshot.installAllScope
        assert(noneMissing.missingModelIDs.isEmpty)
        assert(!noneMissing.canInstall)
        assert(noneMissing.buttonTitle == "Installed")
    }

    private static func testFixtureModes() {
        let executor = ControlledExecutor()
        let coordinator = makeCoordinator(executor)

        for mode in ModelInstallFixtureMode.allCases {
            coordinator.applyFixture(mode)
            let snap = coordinator.snapshot
            switch mode {
            case .idle:
                assert(snap.state(for: "inkling-llm")?.phase == .idle)
                assert(snap.installAllScope.missingModelIDs.count == 6)
            case .downloading:
                assert(snap.state(for: "inkling-llm")?.phase == .downloading)
                assert(snap.state(for: "inkling-llm")?.progress?.percent == 40)
                assert(snap.state(for: "voice-vad")?.phase == .queued)
                assert(snap.localVoiceGroup.canCancel)
            case .failed:
                assert(snap.state(for: "inkling-llm")?.phase.failureReason != nil)
                assert(snap.state(for: "inkling-llm")?.canRetry == true)
                assert(snap.state(for: "voice-vad")?.phase == .readyToStart)
            case .resumable, .cancelled:
                assert(snap.state(for: "inkling-llm")?.phase == .cancelled)
                assert(snap.state(for: "inkling-llm")?.canResume == true)
            case .stopped:
                assert(snap.state(for: "inkling-llm")?.phase == .readyToStart)
                assert(snap.localVoiceGroup.phase == .readyToStart)
                assert(snap.installAllScope.missingModelIDs.isEmpty)
            case .ready:
                assert(snap.state(for: "inkling-llm")?.phase == .readyToUse)
                assert(snap.localVoiceGroup.phase == .readyToUse)
                assert(snap.installAllScope.missingModelIDs.isEmpty)
            }
        }
    }

    private static func testErrorClassifierPlainLanguage() {
        let offline = ModelInstallErrorClassifier.classify(unit: .inkling, payload: nil, exitCode: 6, logTail: "curl: (6) Could not resolve host: huggingface.co")
        assert(offline.message.contains("internet connection"))
        assert(offline.resumable)

        let disk = ModelInstallErrorClassifier.classify(unit: .inkling, payload: nil, exitCode: 23, logTail: "No space left on device")
        assert(disk.message.lowercased().contains("disk space"))

        let checksum = ModelInstallErrorClassifier.classify(unit: .inkling, payload: InstallerProgressPayload(errorCode: "checksum"), exitCode: 1, logTail: nil)
        assert(checksum.message.lowercased().contains("verification"))

        let pyMissing = ModelInstallErrorClassifier.classify(unit: .speechStack, payload: nil, exitCode: 127, logTail: "python3.12: command not found")
        assert(pyMissing.message == SpeechSetupPython.unavailableMessage)
        assert(!pyMissing.resumable)
        let rawPythonError = ModelInstallErrorClassifier.classify(unit: .speechStack,
            payload: InstallerProgressPayload(error: "Install Homebrew and Python 3.12", errorCode: "missing_tool"), exitCode: 127, logTail: nil)
        assert(rawPythonError.message == SpeechSetupPython.unavailableMessage,
               "A missing bundled interpreter must not expose developer prerequisite instructions")
    }
    private static func testSpeechPythonDiscovery() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("speech-discovery-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let repo = root.appendingPathComponent("repo")
        let support = root.appendingPathComponent("support")
        let bundle = root.appendingPathComponent("Violet Agent.app")
        let helper = bundle.appendingPathComponent("Contents/Helpers/toolchain/bin/python-speech")
        let general = bundle.appendingPathComponent("Contents/Helpers/toolchain/bin/python3.12")
        let hostBin = root.appendingPathComponent("host/bin")
        let hostPython = hostBin.appendingPathComponent("python3.12")
        func executable(_ path: URL) throws {
            try fm.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: path)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path.path)
        }
        try executable(hostPython)
        try executable(general)
        let env = ["PATH": hostBin.path]
        assert(SpeechSetupPython.executable(repo: repo, support: support, bundleURL: bundle, environment: env) == nil,
               "Packaged speech must reject both a host Python and the hardened general build Python")
        try executable(helper)
        assert(SpeechSetupPython.executable(repo: repo, support: support, bundleURL: bundle, environment: env) == helper.path,
               "Speech must use the bundled speech helper, including app paths containing spaces")
        assert(SpeechSetupPython.executable(repo: repo, support: support, bundleURL: bundle,
            environment: env.merging(["VOICE_PYTHON": "/custom/voice", "ROSE_PYTHON": "/custom/rose"]) { _, b in b }) == "/custom/voice")
        assert(SpeechSetupPython.executable(repo: repo, support: support, bundleURL: bundle,
            environment: ["ROSE_PYTHON": "/custom/rose"]) == "/custom/rose")
        let overrideRoot = root.appendingPathComponent("override")
        let overridePython = overrideRoot.appendingPathComponent("bin/python3.12")
        try executable(overridePython)
        assert(SpeechSetupPython.executable(repo: repo, support: support, bundleURL: bundle,
            environment: ["VIOLET_TOOLCHAIN_DIR": overrideRoot.path]) == overridePython.path)
        try fm.removeItem(at: helper)
        try fm.removeItem(at: general)
        let installed = support.appendingPathComponent("toolchain/active/bin/python-speech")
        try executable(installed)
        assert(SpeechSetupPython.executable(repo: repo, support: support, bundleURL: bundle, environment: env) == installed.path)
        try fm.removeItem(at: installed)
        try fm.createDirectory(at: repo, withIntermediateDirectories: true)
        try Data("gitdir: worktree".utf8).write(to: repo.appendingPathComponent(".git"))
        assert(SpeechSetupPython.executable(repo: repo, support: support, bundleURL: bundle, environment: env) == hostPython.path,
               "A development worktree may use its existing Python3.12 without installing Homebrew")
    }

    private static func testSpeechExecutorPassesBundledPython() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("speech-executor-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let repo = root.appendingPathComponent("repo")
        let support = root.appendingPathComponent("support")
        let bundle = root.appendingPathComponent("Violet Agent.app")
        let helper = bundle.appendingPathComponent("Contents/Helpers/toolchain/bin/python-speech")
        try fm.createDirectory(at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: helper)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        let script = repo.appendingPathComponent("companion/mac/voice/setup.sh")
        try fm.createDirectory(at: script.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/bash\nprintf '%s' \"$VOICE_PYTHON\" > \"$VOICE_ENV\"\n".utf8).write(to: script)
        let output = root.appendingPathComponent("chosen-python")
        let executor = LiveModelInstallExecutor(config: .init(repo: repo, support: support,
            voiceEnvironmentTarget: output, inklingAssetsDirectory: root.appendingPathComponent("assets"),
            environment: ["PATH": "/nonexistent"], pollIntervalSeconds: 0.01, bundleURL: bundle))
        let finished = DispatchSemaphore(value: 0)
        let token = executor.start(unit: .speechStack, onEvent: { _ in }, onFinish: { outcome in
            assert(outcome == .completed, "Fake speech setup should finish without any host Python or brew")
            finished.signal()
        })
        assert(finished.wait(timeout: .now() + 5) == .success, "Speech setup process timed out")
        withExtendedLifetime(token) {}
        let selected = try String(contentsOf: output, encoding: .utf8)
        assert(selected == helper.path,
               "The live executor must pass the bundled speech interpreter into setup.sh")
        var st = stat()
        assert(lstat(support.appendingPathComponent(ModelAssetRemover.speechRecord).path, &st) == 0 && st.st_mode & S_IFMT == S_IFREG,
               "Starting a speech download records that the speech models in the shared cache are this app's")
    }

}
