// Compile alongside VioletAgent/LocalModelsStatus.swift and LocalModelRows.swift (the rows as the view draws them)
// and run the resulting host executable.
import Foundation

@main
enum LocalModelsStatusHost {
    static func main() throws {
        testFailureKinds()
        testMemoryAdviceIsTrueForThisMac()
        testDiskAndOtherMessages()
        testNoJargonReachesTheRows()
        testTheAppsOwnSentencesAreKept()
        testSpeechMemoryEvidence()
        testResourceFailures()
        try testFullLocalStackRunning()
        try testVoiceDownloadAndStartupStages()
        try testBroModeAndConditionalVisibility()
        try testShieldAndLocomoAndDictationMappings()
        try testModelActionsAndInklingInstaller()
        try testDiskProbes()
        try testHostMergeAndSummary()
        try testPurposeGrouping()
        print("LocalModelsStatus inventory, probes and state mappings passed")
    }

    private static func same<T: Equatable>(_ got: T, _ expected: T, _ what: String, line: UInt = #line) {
        if got != expected { fatalError("line \(line): \(what)\n  expected: \(expected)\n  got:      \(got)") }
    }

    // MARK: failure messages

    private static let metal = "Inkling ran out of GPU memory (Metal: Insufficient Memory)."
    private static let node = "Violet Agent could not find Node.js on this Mac. Install the latest Violet Agent, then try again."
    /// Causes as the servers, the probes and Python give them. None of this may reach a row or the status label.
    private static let rawCauses = [
        "Inkling server stopped (status 9)",
        "Timed out waiting for 127.0.0.1:8080",
        "<urlopen error [Errno 61] Connection refused>",
        "Voice server stopped (status 1); see voice.log",
        "native inference or tool protocol failed",
        "'choices'",
        "startup failed: RuntimeError; check Codex ChatGPT login",
        metal,
        "Violet cannot safely remove this model folder: /Users/me/Library/Application Support/Violet Agent/Inkling",
        "connection refused",
        "timed out",
        "Local Inkling voice startup failed: FileNotFoundError. See voice.log.",
        "Could not start shared voice models: The operation couldn’t be completed. (NSPOSIXErrorDomain error 2.)",
    ]
    private static let jargon = ["status ", "127.0.0.1", "Errno", ".log", "Metal", "/Users/", "Error", "Exception", "urlopen", "Codex", "'choices'"]

    private static let bigConnected = LocalModelFailure.Mac(memoryGB: 64, floorGB: 32, chatGPTConnected: true)
    private static let bigAlone = LocalModelFailure.Mac(memoryGB: 32, floorGB: 32, chatGPTConnected: false)
    private static let smallConnected = LocalModelFailure.Mac(memoryGB: 16, floorGB: 32, chatGPTConnected: true)
    private static let smallAlone = LocalModelFailure.Mac(memoryGB: 24, floorGB: 32, chatGPTConnected: false)

    private static let noActions = LocalModelsViewActions(
        onAction: { _ in }, onInstallModel: { _ in }, onInstallAll: {}, onCancelInstall: { _ in },
        onResumeInstall: { _ in }, onRetryInstall: { _ in }, onStartModel: { _ in }, onRefresh: {})

    /// The row an owner sees for `id` ("speech" for the five speech models), from the same code the view draws.
    private static func face(_ id: String, _ input: LocalModelsInput, install: ModelInstallSnapshot = ModelInstallSnapshot()) -> ModelRowFace {
        let rows = ModelRows.items(for: LocalModelInventory.build(input), installSnapshot: install)
        guard let row = rows.first(where: { $0.id == id }) else { fatalError("no row \(id) in \(rows.map(\.id))") }
        return row.face(noActions)
    }

    private static func installed(_ mac: LocalModelFailure.Mac = bigConnected) -> LocalModelsInput {
        var input = LocalModelsInput()
        input.inkling.checkpointInstalled = true
        input.inkling.runtimeInstalled = true
        input.speech.environmentInstalled = true
        input.speech.modelsDownloaded = true
        input.mac = mac
        return input
    }

    private static func failedInstall(_ said: String) -> ModelInstallSnapshot {
        var snapshot = ModelInstallSnapshot()
        for id in ModelInstallUnit.allCases.flatMap(\.modelIDs) {
            snapshot.byModelID[id] = ModelInstallState(modelID: id, phase: .failed(said), errorMessage: said, canRetry: true)
        }
        return snapshot
    }

    private static func testFailureKinds() {
        for phrase in LocalModelFailure.memoryPhrases {
            same(LocalModelFailure.kind("worker: \(phrase.uppercased()) at step 3"), .memory, phrase)
        }
        for phrase in LocalModelFailure.diskPhrases {
            same(LocalModelFailure.kind("write failed: \(phrase.uppercased())"), .disk, phrase)
        }
        same(LocalModelFailure.memoryPhrases.count, 7, "the memory phrases")
        same(LocalModelFailure.diskPhrases.count, 7, "the disk phrases")
        // A generic load failure is not evidence of low memory or a full disk.
        for other in ["model failed to load", "connection refused", "memory", "disk", "space", ""] {
            same(LocalModelFailure.kind(other), .other, other)
        }
        same(LocalModelFailure.kind(metal), .memory, "the Metal error")
        same(LocalModelFailure.kind("[Errno 28] No space left on device"), .disk, "errno 28")
    }

    /// Memory advice has to be true for this Mac: no "quit other apps" below the floor, and ChatGPT only
    /// as something to use when it is connected.
    private static func testMemoryAdviceIsTrueForThisMac() {
        let advice = " Local chat and voice need both models. Quit other apps and retry, "
        let small16 = "This Mac does not have enough memory for the local models: it has 16 GB and they need 32 GB."
        let small24 = "This Mac does not have enough memory for the local models: it has 24 GB and they need 32 GB."
        let cases: [(LocalModelFailure.Mac, (String) -> String, (String, String) -> String)] = [
            (bigConnected,
             { "There wasn’t enough memory to run \($0)." + advice + "or use ChatGPT for text chat." },
             { "\($0) ran out of memory while \($1) was running." + advice + "or use ChatGPT for text chat." }),
            (bigAlone,
             { "There wasn’t enough memory to run \($0)." + advice + "or connect ChatGPT in Settings." },
             { "\($0) ran out of memory while \($1) was running." + advice + "or connect ChatGPT in Settings." }),
            (smallConnected, { _ in small16 + " Use ChatGPT here." }, { _, _ in small16 + " Use ChatGPT here." }),
            (smallAlone, { _ in small24 + " Connect ChatGPT in Settings to chat here." },
             { _, _ in small24 + " Connect ChatGPT in Settings to chat here." }),
        ]
        for (mac, alone, alongside) in cases {
            same(LocalModelFailure.message(.memory, modelName: "Inkling", mac: mac), alone("Inkling"), "\(mac)")
            same(LocalModelFailure.message(.memory, modelName: "Speech", alongside: "Inkling", mac: mac), alongside("Speech", "Inkling"), "\(mac)")

            // Inkling's row, alone and with Speech loaded beside it.
            var input = installed(mac)
            input.inkling.lastError = metal
            same(face("inkling-llm", input).line, alone("Inkling"), "Inkling alone, \(mac)")
            input.speech.daemonRunning = true
            same(face("inkling-llm", input).line, alongside("Inkling", "Speech"), "Inkling beside Speech, \(mac)")
            // the voice server's code says the same without any text
            input.inkling.lastError = nil
            input.inkling.failure = .memory
            same(face("inkling-llm", input).line, alongside("Inkling", "Speech"), "Inkling by its code, \(mac)")

            // Speech's row, alone and with Inkling running beside it.
            input = installed(mac)
            input.speech.startupError = "Speech ran out of memory."
            same(face("speech", input).line, alone("Speech"), "Speech alone, \(mac)")
            input.inkling.ready = true
            same(face("speech", input).line, alongside("Speech", "Inkling"), "Speech beside Inkling, \(mac)")

            for line in [alone("Inkling"), alongside("Speech", "Inkling")] {
                same(line.contains("Quit other apps"), !mac.belowFloor, "quit other apps only where it can help: \(line)")
                same(line.contains("retry"), !mac.belowFloor, "no retry advice below the floor: \(line)")
                same(line.contains("use ChatGPT") || line.contains("Use ChatGPT"), mac.chatGPTConnected, "ChatGPT is offered for use only when connected: \(line)")
            }
        }
        // The floor is the caller's to give. With none known, nothing is claimed about this Mac's size.
        let unknown = LocalModelFailure.Mac(memoryGB: 8, floorGB: 0, chatGPTConnected: false)
        same(unknown.belowFloor, false, "no floor known")
        same(LocalModelFailure.Mac(memoryGB: 32, floorGB: 32).belowFloor, false, "at the floor")
        same(LocalModelFailure.Mac(memoryGB: 31, floorGB: 32).belowFloor, true, "just below it")
    }

    /// The four shapes (memory, memory alongside, disk, other) on both rows, and the short line for the status label.
    private static func testDiskAndOtherMessages() {
        same(LocalModelFailure.message(.disk, modelName: "Inkling"), "Inkling needs more free disk space. Free space on this Mac, then retry.", "disk")
        same(LocalModelFailure.message(.other, modelName: "Inkling"), "Inkling did not start. Try again.", "other")
        same(LocalModelFailure.message("connection refused", modelName: "Inkling"), "Inkling did not start. Try again.", "a cause is never returned")
        same(LocalModelFailure.headline(.memory, modelName: "Inkling"), "Inkling ran out of memory.", "status label")
        same(LocalModelFailure.headline(.disk, modelName: "Inkling"), "Inkling needs more free disk space.", "status label")
        same(LocalModelFailure.headline(.other, modelName: "Inkling"), "Inkling did not start.", "status label")

        var input = installed()
        input.inkling.lastError = "OSError: [Errno 28] No space left on device"
        same(face("inkling-llm", input).line, "Inkling needs more free disk space. Free space on this Mac, then retry.", "Inkling, disk")
        input = installed()
        input.speech.startupError = "No space left on device"
        same(face("speech", input).line, "Speech needs more free disk space. Free space on this Mac, then retry.", "Speech, disk")
        input = installed()
        input.speech.setupError = "Not enough free disk space to download voice models. Free up space and retry."
        same(face("speech", input).line, "Speech needs more free disk space. Free space on this Mac, then retry.", "Speech install, disk")
    }

    /// No exception class, errno, port, status code, path or log file name reaches a row or the status label.
    private static func testNoJargonReachesTheRows() {
        let memoryLine = { (name: String) in
            "There wasn’t enough memory to run \(name). Local chat and voice need both models. Quit other apps and retry, or use ChatGPT for text chat."
        }
        for raw in rawCauses {
            let memory = raw == metal
            var lines: [String] = []

            // Inkling's row: by the server's own last error, with nothing known and with the installer saying "ready to start".
            var input = installed()
            input.inkling.lastError = raw
            let ready = ModelInstallSnapshot(byModelID: ["inkling-llm": ModelInstallState(modelID: "inkling-llm", phase: .readyToStart)])
            for install in [ModelInstallSnapshot(), ready] {
                let row = face("inkling-llm", input, install: install)
                same(row.line, memory ? memoryLine("Inkling") : "Inkling did not start. Try again.", "Inkling row for \(raw)")
                same(row.lineIsProblem, true, "it reads as a problem")
                same(row.spoken, "Did not start", "VoiceOver")
                same(row.button?.title, "Retry", "the row offers Retry")
                lines.append(row.line ?? "")
            }
            lines.append(LocalModelFailure.headline(LocalModelFailure.kind(raw), modelName: "Inkling"))

            // Speech's row: the voice server did not start.
            input = installed()
            input.speech.startupError = raw
            var row = face("speech", input)
            same(row.line, memory ? memoryLine("Speech") : "Speech did not start. Try again.", "Speech start for \(raw)")
            same(row.button?.title, "Retry", "the row offers Retry")
            same(row.spoken, "Did not start", "VoiceOver")
            lines.append(row.line ?? "")

            // Speech's row: the install said this.
            input = installed()
            input.speech.setupError = raw
            row = face("speech", input)
            same(row.line, "Speech could not be installed. Try again.", "Speech setup for \(raw)")
            lines.append(row.line ?? "")

            // The row of a failed install, for both units.
            input = LocalModelsInput()
            for (id, name) in [("speech", "Speech"), ("inkling-llm", "Inkling 2 Mini")] {
                row = face(id, input, install: failedInstall(raw))
                same(row.line, "\(name) could not be installed. Try again.", "\(name) install for \(raw)")
                same(row.spoken, "Failed", "VoiceOver")
                same(row.button?.title, "Retry", "the row offers Retry")
                lines.append(row.line ?? "")
            }

            for line in lines {
                for word in jargon where line.contains(word) {
                    fatalError("“\(word)” reached the owner from “\(raw)”: \(line)")
                }
            }
        }
    }

    /// Sentences the app wrote itself are kept as they are: the missing Node, a sign-in, the installer's own.
    private static func testTheAppsOwnSentencesAreKept() {
        let kept = [
            node,
            "Speech stopped unexpectedly. Try starting it again.",
            "Speech could not start. Try again.",
            "The voice models could not start. Try again.",
            "Violet could not start. Try again.",
        ]
        for sentence in kept {
            var input = installed()
            input.speech.startupError = sentence
            let row = face("speech", input)
            same(row.line, sentence, "kept on the Speech row")
            same(row.button?.title, "Retry", "with Retry")
        }
        let installer = [
            "Unable to reach Hugging Face to download voice models. Check your internet connection and retry.",
            "The voice models could not be downloaded. Try again.",
            "A voice model file failed verification. Retry to download it again.",
            "The speech installer is missing a component. Update Violet and try again.",
            "Speech could not be installed. Try again.",
        ]
        for sentence in installer {
            same(face("speech", LocalModelsInput(), install: failedInstall(sentence)).line, sentence, "the installer's sentence")
            var kept = failedInstall(sentence)
            for id in ModelInstallUnit.speechStack.modelIDs { kept.byModelID[id]?.hasResumableData = true }
            same(face("speech", LocalModelsInput(), install: kept).line, sentence + " The download so far is kept.", "with what is kept")
        }
        same(face("inkling-llm", LocalModelsInput(), install: failedInstall("Not enough free disk space for Inkling 2 Mini. Free up space and retry.")).line,
             "Inkling 2 Mini needs more free disk space. Free space on this Mac, then retry.", "a full disk during install")
        for technical in rawCauses + ["Traceback (most recent call last):", "Exit code 1.", "See http://127.0.0.1:8080."] where technical != metal {
            same(LocalModelFailure.isPlainSentence(technical), false, technical)
        }
        // An exception's class name alone makes a sentence technical: nothing else in these would.
        for named in ["The voice server raised ValueError.", "Startup ended with a TimeoutException.", "It reported ConnectionFailure."] {
            same(LocalModelFailure.isPlainSentence(named), false, named)
            for line in [LocalModelFailure.startMessage(named, modelName: "Speech"), LocalModelFailure.installMessage(named, modelName: "Speech")] {
                same(["ValueError", "Exception", "Failure"].filter(line.contains), [], "a class name in the row: \(line)")
            }
        }
        same(LocalModelFailure.isPlainSentence("The voice server did not start. Try again."), true, "the same without a class name is plain")
    }

    /// Speech memory evidence is judged line by line: Inkling's line is Inkling's failure, and it does not
    /// hide a speech failure on another line.
    private static func testSpeechMemoryEvidence() {
        for marker in LocalModelFailure.speechMemoryMarkers {
            same(LocalModelFailure.speechMemoryEvidence("libmlx: \(marker.uppercased()) while loading"), true, marker)
        }
        same(LocalModelFailure.speechMemoryMarkers.count, 4, "the markers")
        same(LocalModelFailure.speechMemoryEvidence("The voice models ran out of memory."), true, "the voice server's own sentence")
        same(LocalModelFailure.speechMemoryEvidence(metal), false, "Inkling's failure is not Speech's")
        same(LocalModelFailure.speechMemoryEvidence("[violet] Inkling unavailable (out_of_memory): \(metal)"), false, "nor as the voice server logs it")
        same(LocalModelFailure.speechMemoryEvidence("\(metal)\nRuntimeError: [METAL] Command buffer execution failed: Insufficient Memory (00000008:kIOGPUCommandBufferCallbackErrorOutOfMemory)"),
             true, "an Inkling line does not hide a speech line after it")
        same(LocalModelFailure.speechMemoryEvidence("[malloc] failed to allocate 4096 bytes\n\(metal)"), true, "nor one before it")
        for unrelated in ["", "connection reset by peer", "tts: RuntimeError: voice not found", "memory", "ConnectionResetError: [Errno 54]"] {
            same(LocalModelFailure.speechMemoryEvidence(unrelated), false, unrelated)
        }
    }

    private static func testResourceFailures() {
        var input = LocalModelsInput()
        input.inkling.checkpointInstalled = true
        input.inkling.runtimeInstalled = true
        input.inkling.lastError = metal
        input.speech.speechEnabled = false
        let failed = entry("inkling-llm", in: LocalModelInventory.build(input))
        precondition(failed.state == .unavailable, "A crash must remain visible after inference disables itself")
        input.speech.daemonRunning = true
        precondition(entry("inkling-llm", in: LocalModelInventory.build(input)).detail?.contains("while Speech was running") == true)
        precondition(entry("voice-vad", in: LocalModelInventory.build(input)).detail?.contains("ran out") != true)
        input.inkling.ready = true
        precondition(entry("inkling-llm", in: LocalModelInventory.build(input)).state == .running,
                     "A recovered server takes priority over its previous error")
        input.speech.modelsDownloaded = true
        input.speech.speechEnabled = true
        input.speech.setupError = "No space left on device"
        precondition(entry("voice-vad", in: LocalModelInventory.build(input)).action == .startVoiceModels)
        input.speech.setupError = ""
        input.speech.startupError = "No space left on device"
        let speech = entry("voice-vad", in: LocalModelInventory.build(input))
        precondition(speech.state == .unavailable)
        precondition(speech.detail?.contains("free disk space") == true, "An empty setup error must not hide startup failure")

        // Inkling installed, Speech not, and nothing has failed: Inkling's row is not a failure.
        input = LocalModelsInput()
        input.inkling.checkpointInstalled = true
        input.inkling.runtimeInstalled = true
        let waiting = entry("inkling-llm", in: LocalModelInventory.build(input))
        precondition(waiting.state != .unavailable, "Inkling without Speech is installed, not failed")
        same(face("inkling-llm", input).lineIsProblem, false, "and its row says nothing is wrong")
        same(face("speech", input).spoken, "Not installed", "Speech can be installed again")
        same(face("speech", input).button?.title, "Install", "with its key")
        // Inkling runs on the Python environment, not the speech weights: Speech removed, Inkling still startable.
        let alone = face("inkling-llm", input)
        same(alone.button?.title, "Start", "Inkling without Speech offers Start")
        same(alone.word, nil, "and no Needs Speech in its place")
        for phase in [ModelInstallPhase.downloading, .queued, .cancelled, .failed("x")] {
            var arriving = ModelInstallSnapshot()
            for id in ModelInstallUnit.speechStack.modelIDs { arriving.byModelID[id] = ModelInstallState(modelID: id, phase: phase) }
            same(face("inkling-llm", input, install: arriving).word, nil, "Speech \(phase): Inkling not held back")
        }
        // Inkling not downloaded (a ChatGPT-only setup): Install, never Start or Needs Speech
        same(face("inkling-llm", LocalModelsInput()).button?.title, "Install", "Inkling not here: Install")
        // with Speech installed, Start is back
        input.speech.environmentInstalled = true
        input.speech.modelsDownloaded = true
        let startable = face("inkling-llm", input)
        same(startable.button?.title, "Start", "both installed: Inkling offers Start")
        same(startable.word, nil, "and no word in its place")
        same(face("speech", input).button?.title, "Start", "Speech's own Start is never held back")
        testRemoveOnEachRow()
    }

    /// The small Remove beside a description: which rows have one, what its confirmation says, and where it goes.
    private static func testRemoveOnEachRow() {
        var asked: [String] = []
        var removable: Set<String> = ["inkling-llm", "local-builder", "phone-app-llm", "violet-shield"]
        var removableParts = Set(ModelInstallUnit.speechStack.modelIDs)
        var actions = noActions
        // the host's answers: what is on disk and may be removed
        actions.canRemoveModel = { removable.contains($0) || ModelInstallUnit.speechStack.modelIDs.contains($0) && removable.contains("speech") }
        actions.canRemovePart = { removableParts.contains($0) }
        actions.removalExplanation = { "whole \($0)" }
        actions.partRemovalExplanation = { "part \($0)" }
        actions.onRemoveModel = { asked.append("model \($0)") }
        actions.onRemovePart = { asked.append("part \($0)") }
        removable.insert("speech")
        func rows(_ input: LocalModelsInput, _ install: ModelInstallSnapshot = ModelInstallSnapshot()) -> [ModelRowItem] {
            ModelRows.items(for: LocalModelInventory.build(input), installSnapshot: install)
        }
        func row(_ id: String, _ all: [ModelRowItem]) -> ModelRowItem { all.first { $0.id == id }! }

        let all = rows(installed())
        // Inkling and Speech hold downloaded files: each has Remove, for the whole of it.
        let inkling = row("inkling-llm", all).removal(actions)
        same(inkling?.title, "Remove Inkling 2 Mini?", "Inkling's confirmation is named for it")
        same(inkling?.label, "Remove Inkling 2 Mini", "and so is the key, for VoiceOver")
        same(inkling?.explanation(), "whole inkling-llm", "it says what the host says about the whole model")
        let speech = row("speech", all)
        same(speech.removal(actions)?.title, "Remove Speech?", "Speech as one")
        same(ModelRowRemoval.word, "Remove", "one small word, no ellipsis")
        // Each model listed under Speech has its own, for its own files.
        same(speech.parts.map(\.id), ModelInstallUnit.speechStack.modelIDs.filter { id in speech.parts.contains { $0.id == id } },
             "the parts are Speech's models")
        same(speech.parts.count, 5, "all five")
        for part in speech.parts {
            let removal = speech.removal(of: part, actions)
            same(removal?.title, "Remove \(part.name)?", "\(part.id) is named in its confirmation")
            same(removal?.explanation(), "part \(part.id)", "\(part.id): the confirmation is the part's")
            removal?.run()
        }
        speech.removal(actions)?.run()
        inkling?.run()
        same(asked.prefix(5).map { $0 }, speech.parts.map { "part \($0.id)" }, "a part's Remove removes that part")
        same(asked.suffix(2).allSatisfy { $0.hasPrefix("model ") } && asked.last == "model inkling-llm", true,
             "a row's Remove removes the whole model")
        let vad = speech.parts.first { $0.id == "voice-vad" }!
        same(vad.name + " · " + (vad.purpose ?? ""), "Silero VAD · Detects speech", "the row the owner named")

        // A row with no files of its own has none, whatever the host would answer.
        for id in ["local-builder", "phone-app-llm", "violet-shield"] {
            if let other = all.first(where: { $0.id == id }) { same(other.removal(actions) == nil, true, "\(id) has no Remove") }
        }
        same(row("inkling-llm", all).removal(of: vad, actions) == nil, true, "a part is removed from its own row only")

        // The host says no (files outside the app's own folder, nothing on disk): the row shows nothing.
        removable.remove("inkling-llm")
        removableParts.remove("voice-vad")
        same(row("inkling-llm", all).removal(actions) == nil, true, "Inkling the app may not remove: no Remove")
        same(speech.removal(of: vad, actions) == nil, true, "a part that is not there: no Remove")
        same(speech.removal(of: speech.parts.last!, actions) != nil, true, "the other parts keep theirs")
        removable.insert("inkling-llm")
        removableParts.insert("voice-vad")

        // During an install or a download nothing is offered; stopped or failed, what was downloaded can go.
        for phase in [ModelInstallPhase.queued, .preparing, .downloading, .verifying, .installing, .cancelling] {
            var busy = ModelInstallSnapshot()
            for id in ModelInstallUnit.speechStack.modelIDs + ["inkling-llm"] { busy.byModelID[id] = ModelInstallState(modelID: id, phase: phase) }
            let during = rows(installed(), busy)
            same(row("speech", during).removal(actions) == nil, true, "Speech \(phase): no Remove")
            same(row("speech", during).removal(of: vad, actions) == nil, true, "nor on its parts")
            same(row("inkling-llm", during).removal(actions) == nil, true, "Inkling \(phase): no Remove")
        }
        for phase in [ModelInstallPhase.cancelled, .failed("x"), .readyToStart, .readyToUse] {
            var stopped = ModelInstallSnapshot()
            for id in ModelInstallUnit.speechStack.modelIDs { stopped.byModelID[id] = ModelInstallState(modelID: id, phase: phase) }
            same(row("speech", rows(installed(), stopped)).removal(of: vad, actions) != nil, true, "Speech \(phase): a part can go")
        }
        // By default (a preview, a test) nothing can be removed.
        same(speech.removal(noActions) == nil && speech.removal(of: vad, noActions) == nil, true, "no host, no Remove")
    }

    private static func entry(_ id: String, in entries: [LocalModelEntry]) -> LocalModelEntry {
        guard let found = entries.first(where: { $0.id == id }) else {
            fatalError("Missing model entry \(id); got \(entries.map(\.id))")
        }
        return found
    }

    private static func testFullLocalStackRunning() throws {
        var input = LocalModelsInput()
        input.inkling = InklingRuntimeSnapshot(
            port: 8080,
            starting: false,
            ready: true,
            attachedExternal: false,
            servedModels: ["flint"],
            configuredModelID: "flint",
            checkpointLabel: "inkling-2-mini-q4",
            checkpointInstalled: true,
            runtimeInstalled: true,
            hasDraft: true,
            contextLength: 32768,
            loopPasses: 3
        )
        input.speech = VoiceSpeechRuntimeSnapshot(
            environmentInstalled: true,
            modelsDownloaded: true,
            speechEnabled: true,
            voiceReady: true,
            daemonRunning: true,
            workerRunning: true,
            online: true,
            activity: "speaking",
            hearingSpeech: false,
            activeVoice: "zoey",
            ttsRepo: "gradium/phonon-31m-en",
            loadSeconds: ["listener": 2.4, "speaker": 1.1, "inkling": 0.2]
        )
        input.builder = LocalBuilderRuntimeSnapshot(
            workerRunning: true,
            ready: true,
            building: true,
            choice: .local,
            port: 8080,
            modelID: "flint",
            progressDetail: "Compiling Python app",
            nanoReady: true
        )
        input.appModel = AppModelRuntimeSnapshot(
            enabled: true,
            backend: .localChat(port: 8080),
            activeApp: "meals",
            queuedCount: 2,
            modelLabel: "Inkling (local)"
        )
        input.shield = ShieldTelemetrySnapshot(
            modelState: "EmbeddingGemma 2 (270M, int8) + hybrid head",
            computeUnits: "CPU+GPU",
            linkUp: true,
            windowsScored: 14,
            lastLatencyMs: 36.4,
            shieldsSent: 1
        )
        input.locomo = LocomoRuntimeSnapshot(
            appInstalled: true,
            appRunning: true,
            generating: true,
            queuedJobs: 1,
            activeStation: "Cool Jazz",
            statusMessage: "Locomo is making Cool Jazz music…",
            repository: "Serveurperso/ACE-Step-1.5-GGUF",
            files: [
                LocomoManifestFile(fileName: "acestep-5Hz-lm-4B-Q8_0.gguf", role: "language-planner", quantization: "Q8_0", bytes: 4_457_323_648),
                LocomoManifestFile(fileName: "acestep-v15-xl-turbo-Q8_0.gguf", role: "xl-turbo-dit", quantization: "Q8_0", bytes: 5_305_828_736),
            ],
            setupReady: true
        )
        input.dictation = DictationRuntimeSnapshot(active: true, authorized: true, available: true, supportsOnDevice: true)

        let models = LocalModelInventory.build(input)
        // Bro is not selected and has no pair token, so it should not clutter the list.
        precondition(!models.contains(where: { $0.id == "bro-voice" }))

        let inkling = entry("inkling-llm", in: models)
        precondition(inkling.state == .running && inkling.isLoaded)
        precondition(inkling.name == "Inkling 2 Mini + DFlash2")
        precondition(inkling.identifier == "inkling-2-mini-q4 (flint)")
        precondition(inkling.activeTask == "Compiling Python app")
        precondition(inkling.detail?.contains("127.0.0.1:8080") == true)
        precondition(inkling.submodels.count == 2)

        let vad = entry("voice-vad", in: models)
        precondition(vad.state == .ready && vad.isLoaded && vad.identifier == "mlx-community/silero-vad")
        input.speech.hearingSpeech = true
        let detecting = entry("voice-vad", in: LocalModelInventory.build(input))
        precondition(detecting.state == .running && detecting.activeTask == "Speech detected")

        let streamASR = entry("voice-asr-stream", in: models)
        precondition(streamASR.state == .ready && streamASR.isLoaded && streamASR.identifier == "mlx-community/nemotron-3.5-asr-streaming-0.6b")

        let finalASR = entry("voice-asr-final", in: models)
        precondition(finalASR.state == .ready && finalASR.isLoaded && finalASR.identifier == "mlx-community/parakeet-tdt-0.6b-v3")

        let turn = entry("voice-turn", in: models)
        precondition(turn.state == .ready && turn.isLoaded && turn.identifier == "mlx-community/smart-turn-v3")

        let tts = entry("voice-tts", in: models)
        precondition(tts.state == .running && tts.isLoaded && tts.activeTask == "Speaking (zoey)")
        precondition(tts.identifier == "gradium/phonon-31m-en")

        let builder = entry("local-builder", in: models)
        precondition(builder.state == .running && builder.isLoaded && builder.activeTask == "Compiling Python app")

        let appLLM = entry("phone-app-llm", in: models)
        precondition(appLLM.state == .running && appLLM.isLoaded && appLLM.activeTask == "Answering meals")
        precondition(appLLM.detail == "1 queued")

        let shield = entry("violet-shield", in: models)
        precondition(shield.state == .running && shield.isLoaded && shield.backend == "CoreML · CPU+GPU")
        precondition(shield.detail?.contains("14 windows") == true && shield.detail?.contains("36 ms") == true)
        precondition(shield.detail?.contains("1 warning") == true)

        let locomo = entry("locomo-music", in: models)
        precondition(locomo.state == .running && locomo.isLoaded && locomo.activeTask == "Generating Cool Jazz")
        precondition(locomo.identifier == "Serveurperso/ACE-Step-1.5-GGUF")
        precondition(locomo.submodels.count == 2)

        let dictation = entry("handset-dictation", in: models)
        precondition(dictation.state == .running && dictation.isLoaded && dictation.activeTask == "Dictating")

        // When user starts talking, ASR + Smart-Turn flip to running.
        input.speech.hearingSpeech = true
        let hearingModels = LocalModelInventory.build(input)
        precondition(entry("voice-asr-stream", in: hearingModels).state == .running)
        precondition(entry("voice-asr-final", in: hearingModels).state == .running)
        precondition(entry("voice-turn", in: hearingModels).state == .running)
    }

    private static func testVoiceDownloadAndStartupStages() throws {
        precondition(LocalModelInventory.downloadTargetID(for: "Downloading speech detection") == "voice-vad")
        precondition(LocalModelInventory.downloadTargetID(for: "Downloading conversation timing") == "voice-turn")
        precondition(LocalModelInventory.downloadTargetID(for: "Downloading speech recognition") == "voice-asr-stream")
        precondition(LocalModelInventory.downloadTargetID(for: "Downloading transcription") == "voice-asr-final")
        precondition(LocalModelInventory.downloadTargetID(for: "Downloading voices") == "voice-tts")

        var input = LocalModelsInput()
        input.speech.downloading = true
        input.speech.downloadTitle = "Downloading transcription"
        input.speech.downloadBytes = 250_000_000
        input.speech.downloadTotalBytes = 600_000_000
        let downloading = LocalModelInventory.build(input)
        precondition(entry("voice-asr-final", in: downloading).state == .downloading)
        precondition(entry("voice-asr-final", in: downloading).detail?.contains("of") == true)
        precondition(entry("voice-tts", in: downloading).state == .off)
        let summary = LocalModelsSummary(entries: downloading)
        precondition(summary.downloadingCount == 1 && summary.shortLabel == "1 local model downloading")

        // Startup stage: loading voice means listener models are already loaded (.ready) and TTS is .starting.
        input.speech.downloading = false
        input.speech.modelsDownloaded = true
        input.speech.voiceStarting = true
        input.speech.startupDetail = "Loading voice (zoey)"
        let starting = LocalModelInventory.build(input)
        precondition(entry("voice-vad", in: starting).state == .ready && entry("voice-vad", in: starting).isLoaded)
        precondition(entry("voice-asr-final", in: starting).state == .ready && entry("voice-asr-final", in: starting).isLoaded)
        precondition(entry("voice-tts", in: starting).state == .starting && !entry("voice-tts", in: starting).isLoaded)

        // Paused inference (--no-inference)
        input.speech.voiceStarting = false
        input.speech.speechEnabled = false
        input.inkling.checkpointInstalled = true
        let paused = LocalModelInventory.build(input)
        precondition(entry("inkling-llm", in: paused).state == .paused)
        precondition(entry("voice-tts", in: paused).state == .paused)
    }

    private static func testBroModeAndConditionalVisibility() throws {
        var input = LocalModelsInput()
        input.voiceBackendIsBro = true
        input.bro = BroRuntimeSnapshot(
            selected: true,
            hasPairToken: true,
            endpoint: "wss://127.0.0.1:9443/violet/voice",
            connecting: false,
            connected: true,
            ready: true,
            muted: false,
            speaking: true,
            modelLabel: "gpt-realtime",
            activity: "speaking"
        )
        let running = LocalModelInventory.build(input)
        precondition(running.first?.id == "bro-voice")
        let bro = entry("bro-voice", in: running)
        precondition(bro.state == .running && bro.isLoaded && bro.identifier == "gpt-realtime" && bro.activeTask == "Speaking")
        precondition(entry("voice-vad", in: running).state == .off)

        // Muted Bro session
        input.bro.muted = true
        input.bro.speaking = false
        let muted = LocalModelInventory.build(input)
        precondition(entry("bro-voice", in: muted).state == .paused && entry("bro-voice", in: muted).activeTask == "Muted")

        // Standby Bro
        input.bro.connected = false
        input.bro.muted = false
        let standby = LocalModelInventory.build(input)
        precondition(entry("bro-voice", in: standby).state == .ready && !entry("bro-voice", in: standby).isLoaded)

        // Bro NOT selected, but pair-token exists -> shown as off
        input.voiceBackendIsBro = false
        input.bro.selected = false
        let standbyHidden = LocalModelInventory.build(input)
        precondition(entry("bro-voice", in: standbyHidden).state == .off)

        // Stale voiceBackendIsBro == true when hasPairToken == false -> bro-voice hidden and local models NOT marked "Bro selected"
        var staleBro = LocalModelsInput()
        staleBro.voiceBackendIsBro = true
        staleBro.bro = BroRuntimeSnapshot(
            selected: true,
            hasPairToken: false,
            endpoint: "wss://127.0.0.1:9443/violet/voice",
            connecting: false,
            connected: false,
            ready: false
        )
        staleBro.inkling.checkpointInstalled = true
        staleBro.inkling.runtimeInstalled = true
        staleBro.speech.modelsDownloaded = true
        staleBro.speech.speechEnabled = true
        staleBro.speech.modelSetupEnabled = true
        let staleStopped = LocalModelInventory.build(staleBro)
        precondition(!staleStopped.contains(where: { $0.id == "bro-voice" }))
        let staleInkling = entry("inkling-llm", in: staleStopped)
        precondition(staleInkling.detail == "Installed · not started")
        precondition(staleInkling.detail?.localizedCaseInsensitiveContains("bro") == false)
        precondition(staleInkling.action == .retryInkling)
        let staleVad = entry("voice-vad", in: staleStopped)
        precondition(staleVad.detail == "Downloaded · not running")
        precondition(staleVad.detail?.localizedCaseInsensitiveContains("bro") == false)
        precondition(staleVad.action == .startVoiceModels)
        let staleTts = entry("voice-tts", in: staleStopped)
        precondition(staleTts.detail == "Downloaded · not running")
        precondition(staleTts.detail?.localizedCaseInsensitiveContains("bro") == false)
        precondition(staleTts.action == .startVoiceModels)

        staleBro.inkling.ready = true
        staleBro.speech.voiceReady = true
        staleBro.speech.activity = "speaking"
        let staleRunning = LocalModelInventory.build(staleBro)
        precondition(!staleRunning.contains(where: { $0.id == "bro-voice" }))
        precondition(entry("inkling-llm", in: staleRunning).state == .running)
        precondition(entry("voice-tts", in: staleRunning).state == .running)
        precondition(entry("voice-tts", in: staleRunning).activeTask == "Speaking (zoey)")
    }

    private static func testShieldAndLocomoAndDictationMappings() throws {
        var input = LocalModelsInput()
        input.shield = ShieldTelemetrySnapshot(modelState: "model unavailable: missing bundle (Tier 0 only)", linkUp: true)
        input.locomo = LocomoRuntimeSnapshot(appInstalled: false, setupPhase: "failed", setupMessage: "Out of disk space")
        input.dictation = DictationRuntimeSnapshot(active: false, authorized: true, available: true, supportsOnDevice: true)
        input.appModel = AppModelRuntimeSnapshot(enabled: false, backend: .codex)
        input.builder = LocalBuilderRuntimeSnapshot(choice: .select(signedIn: true, preferLocal: false))

        let entries = LocalModelInventory.build(input)
        precondition(entry("violet-shield", in: entries).state == .unavailable)
        precondition(entry("violet-shield", in: entries).activeTask == "Tier 0 rules active")
        precondition(entry("locomo-music", in: entries).state == .unavailable)
        precondition(entry("handset-dictation", in: entries).state == .ready)
        precondition(entry("phone-app-llm", in: entries).state == .paused)
        precondition(entry("local-builder", in: entries).state == .off)
        precondition(AppBuilderChoice.select(signedIn: false, preferLocal: false) == .local)
        input.builder.choice = .select(signedIn: true, preferLocal: true)
        input.builder.nanoUnavailable = true
        precondition(entry("local-builder", in: LocalModelInventory.build(input)).action == .installInkling)
        input.builder.nanoUnavailable = false
        input.inkling.checkpointInstalled = true
        input.inkling.runtimeInstalled = true
        let local = entry("local-builder", in: LocalModelInventory.build(input))
        precondition(local.state == .ready && !local.isLoaded)
        input.builder.workerRunning = true
        input.builder.ready = true
        input.builder.choice = .select(signedIn: true, preferLocal: false)
        precondition(entry("local-builder", in: LocalModelInventory.build(input)).state == .off)
    }

    private static func testModelActionsAndInklingInstaller() throws {
        // 1. Missing voice models + missing Inkling + missing Locomo -> Install actions
        var missing = LocalModelsInput()
        missing.speech.modelsDownloaded = false
        missing.speech.modelSetupEnabled = true
        missing.speech.speechEnabled = true
        missing.inkling.checkpointInstalled = false
        missing.inkling.runtimeInstalled = false
        missing.locomo.appInstalled = false
        let missingEntries = LocalModelInventory.build(missing)
        precondition(entry("inkling-llm", in: missingEntries).action == .installInkling)
        precondition(entry("inkling-llm", in: missingEntries).secondaryAction == nil)
        precondition(entry("voice-vad", in: missingEntries).action == .installVoiceModels)
        precondition(entry("voice-asr-stream", in: missingEntries).action == .installVoiceModels)
        precondition(entry("voice-asr-final", in: missingEntries).action == .installVoiceModels)
        precondition(entry("voice-turn", in: missingEntries).action == .installVoiceModels)
        precondition(entry("voice-tts", in: missingEntries).action == .installVoiceModels)
        precondition(entry("locomo-music", in: missingEntries).action == .installLocomo)
        precondition(entry("local-builder", in: missingEntries).action == nil)

        // 2. Downloaded voice + installed Inkling but stopped -> Start / Retry actions; Locomo installing -> no action
        var stopped = missing
        stopped.speech.modelsDownloaded = true
        stopped.inkling.checkpointInstalled = true
        stopped.inkling.runtimeInstalled = true
        stopped.locomo.installing = true
        stopped.builder.nanoUnavailable = true
        let stoppedEntries = LocalModelInventory.build(stopped)
        precondition(entry("inkling-llm", in: stoppedEntries).action == .retryInkling)
        precondition(entry("inkling-llm", in: stoppedEntries).secondaryAction == .openInklingFolder)
        precondition(entry("voice-vad", in: stoppedEntries).action == .startVoiceModels)
        precondition(entry("voice-tts", in: stoppedEntries).action == .startVoiceModels)
        precondition(entry("locomo-music", in: stoppedEntries).state == .downloading)
        precondition(entry("locomo-music", in: stoppedEntries).action == nil)
        precondition(entry("local-builder", in: stoppedEntries).action == .retryInkling)

        // 3. Running models -> no install/start/retry actions
        var running = stopped
        running.inkling.ready = true
        running.speech.voiceReady = true
        running.locomo.installing = false
        running.locomo.appInstalled = true
        let runningEntries = LocalModelInventory.build(running)
        precondition(entry("inkling-llm", in: runningEntries).action == nil)
        precondition(entry("voice-vad", in: runningEntries).action == nil)
        precondition(entry("locomo-music", in: runningEntries).action == nil)

        // 4. InklingAssetInstaller: bundle folder, single checkpoint folder, and unrecognized folder
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("violet-inkling-import-" + UUID().uuidString)
        let appSupport = root.appendingPathComponent("Support", isDirectory: true)
        let srcCheckpoint = root.appendingPathComponent("my-ckpt", isDirectory: true)
        let srcRuntime = root.appendingPathComponent("nano-src", isDirectory: true)
        let srcEmpty = root.appendingPathComponent("empty", isDirectory: true)
        try fm.createDirectory(at: appSupport, withIntermediateDirectories: true)
        try fm.createDirectory(at: srcCheckpoint, withIntermediateDirectories: true)
        try fm.createDirectory(at: srcRuntime.appendingPathComponent("tools", isDirectory: true), withIntermediateDirectories: true)
        try fm.createDirectory(at: srcEmpty, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        // Unrecognized folder throws
        do {
            _ = try InklingAssetInstaller.install(from: srcEmpty, appSupport: appSupport)
            fatalError("Expected unrecognizedFolder error")
        } catch let err as InklingAssetInstaller.ImportError {
            precondition(err == .unrecognizedFolder)
        }

        // Import checkpoint alone -> partial success
        try Data(#"{"_name_or_path": "inkling-2-mini-test"}"#.utf8).write(to: srcCheckpoint.appendingPathComponent("config.json"))
        let part1 = try InklingAssetInstaller.install(from: srcCheckpoint, appSupport: appSupport)
        precondition(part1.importedComponents == ["checkpoint"])
        precondition(part1.inspection.checkpointInstalled && !part1.inspection.runtimeInstalled && !part1.isComplete)

        // Import runtime -> complete!
        let nanoBin = srcRuntime.appendingPathComponent("nano")
        try Data("#!/bin/sh\n".utf8).write(to: nanoBin)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: nanoBin.path)
        try Data("# adapter".utf8).write(to: srcRuntime.appendingPathComponent("tools/inkling_adapter.py"))
        let part2 = try InklingAssetInstaller.install(from: srcRuntime, appSupport: appSupport)
        precondition(part2.importedComponents == [InklingAssetProbe.runtimeDirectoryName])
        precondition(part2.isComplete && part2.inspection.checkpointLabel == "inkling-2-mini-test")
    }

    private static func testDiskProbes() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("violet-models-test-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        // Inkling probe
        let inklingDir = root.appendingPathComponent("Violet Agent/Inkling", isDirectory: true)
        let ckpt = inklingDir.appendingPathComponent("checkpoint", isDirectory: true)
        let draft = inklingDir.appendingPathComponent("draft", isDirectory: true)
        let runtimeTools = inklingDir.appendingPathComponent("\(InklingAssetProbe.runtimeDirectoryName)/tools", isDirectory: true)
        precondition(!InklingAssetProbe.needsRuntimeUpgrade(appSupport: root, environment: [:]))
        try fm.createDirectory(at: ckpt, withIntermediateDirectories: true)
        try fm.createDirectory(at: draft, withIntermediateDirectories: true)
        try fm.createDirectory(at: inklingDir.appendingPathComponent("nanoattention-0.3.4"), withIntermediateDirectories: true)
        try Data(#"{"_name_or_path": "inkling-2-mini-fp8", "model_type": "qwen2"}"#.utf8)
            .write(to: ckpt.appendingPathComponent("config.json"))
        precondition(InklingAssetProbe.needsRuntimeUpgrade(appSupport: root, environment: [:]))
        precondition(!InklingAssetProbe.needsRuntimeUpgrade(appSupport: root,
            environment: ["VIOLET_INKLING_SNAPSHOT": "/custom/checkpoint"]))
        try fm.createDirectory(at: runtimeTools, withIntermediateDirectories: true)
        precondition(!InklingAssetProbe.needsRuntimeUpgrade(appSupport: root, environment: [:]))
        try Data("stub".utf8).write(to: draft.appendingPathComponent("model.safetensors"))
        try Data("# adapter".utf8).write(to: runtimeTools.appendingPathComponent("inkling_adapter.py"))
        let nanoBin = inklingDir.appendingPathComponent("\(InklingAssetProbe.runtimeDirectoryName)/nano")
        try Data("#!/bin/sh\n".utf8).write(to: nanoBin)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: nanoBin.path)

        let inspected = InklingAssetProbe.inspect(appSupport: root, environment: ["VIOLET_INKLING_CONTEXT": "16384"])
        precondition(inspected.checkpointInstalled)
        precondition(inspected.runtimeInstalled)
        precondition(inspected.hasDraft)
        precondition(inspected.checkpointLabel == "inkling-2-mini-fp8")
        precondition(inspected.contextLength == 16384)

        // Locomo probe
        let locomoDir = root.appendingPathComponent("com.locomomusic.mac/runtime-cpp-q8", isDirectory: true)
        try fm.createDirectory(at: locomoDir, withIntermediateDirectories: true)
        try Data(#"{"phase":"ready","ready":true,"running":false,"message":"Local C++ Q8 music runtime ready."}"#.utf8)
            .write(to: locomoDir.appendingPathComponent("setup-state.json"))
        try Data(#"{"schemaVersion":2,"models":{"repository":"Serveurperso/ACE-Step-1.5-GGUF","files":[{"fileName":"acestep-5Hz-lm-4B-Q8_0.gguf","role":"language-planner","quantization":"Q8_0","bytes":4457323648}]}}"#.utf8)
            .write(to: locomoDir.appendingPathComponent("runtime-manifest.json"))

        let locomo = LocomoRuntimeProbe.inspect(
            appSupport: root,
            appInstalled: true,
            appRunning: false,
            installing: false,
            generating: false
        )
        precondition(locomo.repository == "Serveurperso/ACE-Step-1.5-GGUF")
        precondition(locomo.files.count == 1)
        precondition(locomo.setupReady)
    }

    private static func testHostMergeAndSummary() throws {
        var phoneA = LocalModelsInput()
        phoneA.inkling.ready = true
        phoneA.speech.voiceReady = true
        phoneA.speech.online = false
        phoneA.shield.modelState = "off"

        var phoneB = LocalModelsInput()
        phoneB.inkling.ready = true
        phoneB.speech.voiceReady = true
        phoneB.speech.online = true
        phoneB.speech.activity = "speaking"
        phoneB.shield = ShieldTelemetrySnapshot(
            modelState: "EmbeddingGemma 2 (270M, int8) + hybrid head",
            computeUnits: "CPU+GPU",
            linkUp: true,
            windowsScored: 5,
            lastLatencyMs: 29
        )

        let merged = LocalModelInventory.mergeHost([
            LocalModelInventory.build(phoneA),
            LocalModelInventory.build(phoneB),
        ])
        precondition(entry("voice-tts", in: merged).state == .running)
        precondition(entry("violet-shield", in: merged).state == .running)
        precondition(entry("voice-vad", in: merged).state == .ready)

        let summary = LocalModelsSummary(entries: merged)
        // Inkling, Phonon TTS, and Shield are running. The other speech models are loaded and ready.
        precondition(summary.runningCount == 3, "expected 3 running, got \(summary.runningCount)")
        precondition(summary.loadedCount == 7, "expected 7 loaded, got \(summary.loadedCount)")
        precondition(summary.shortLabel == "3 running · 7 loaded", "got \(summary.shortLabel)")
    }

    private static func testPurposeGrouping() throws {
        var input = LocalModelsInput()
        input.voiceBackendIsBro = true
        input.bro = BroRuntimeSnapshot(
            selected: true,
            hasPairToken: true,
            endpoint: "wss://127.0.0.1:9443/violet/voice",
            connecting: false,
            connected: true,
            ready: true,
            muted: false,
            speaking: false,
            modelLabel: "GPT-6 Luna",
            activity: "listening"
        )
        input.shield.modelState = "off"
        input.locomo = LocomoRuntimeSnapshot(
            appInstalled: true,
            appRunning: true,
            repository: "Serveurperso/ACE-Step-1.5-GGUF",
            files: [LocomoManifestFile(fileName: "model.gguf", role: "dit", quantization: "Q8_0", bytes: 1024)],
            setupReady: true
        )
        let summary = LocalModelsSummary(entries: LocalModelInventory.build(input))
        let groups = summary.groupedByPurpose
        precondition(groups.count == 5, "expected 5 purpose categories, got \(groups.count)")
        // Active/loaded categories (Voice + Music) must float above unused ones.
        precondition(groups[0].category == .broVoice && groups[0].hasActivity)
        precondition(groups[1].category == .music && groups[1].hasActivity)
        precondition(groups[2].category == .localVoice && !groups[2].hasActivity)
        precondition(groups[3].category == .appBuilding && !groups[3].hasActivity)
        precondition(groups[4].category == .safetyAndSystem && !groups[4].hasActivity)
        precondition(groups[2].entries.count == 6, "expected 6 local voice entries, got \(groups[2].entries.count)")
    }
}
