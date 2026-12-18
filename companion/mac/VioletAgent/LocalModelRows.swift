// The Models rows as plain values: what each row shows and the one key it offers, with no view in it,
// so a host test can read exactly the line an owner would (Tests/LocalModelsStatusHost.swift).
// LocalModelsView.swift draws these.
import Foundation

// MARK: - Actions Closure Bundle

struct LocalModelsViewActions {
    var onAction: (LocalModelAction) -> Void
    var onInstallModel: (String) -> Void
    var onInstallAll: () -> Void
    var onCancelInstall: (String?) -> Void
    var onResumeInstall: (String) -> Void
    var onRetryInstall: (String) -> Void
    var onStartModel: (String) -> Void
    var onRefresh: () -> Void
    var onRemoveModel: (String) -> Void = { _ in }
    var canRemoveModel: (String) -> Bool = { _ in false }
    /// what the confirmation says before anything is removed
    var removalExplanation: (String) -> String = { _ in "You can install this model again later." }
    /// the same three for one of the models inside a unit (Silero VAD inside Speech), by its own id
    var onRemovePart: (String) -> Void = { _ in }
    var canRemovePart: (String) -> Bool = { _ in false }
    var partRemovalExplanation: (String) -> String = { _ in "You can install this model again later." }
}

// MARK: - Row Model

/// One of the models inside a unit (the five speech models), listed under its row.
struct ModelRowPart: Identifiable {
    let id: String
    let name: String
    let purpose: String?
    let diskBytes: Int64?
}

/// What a row shows, gathered from the inventory entry, the installer and the resource monitor.
struct ModelRowItem: Identifiable {
    /// the row's identity in the list
    let id: String
    /// the model id its actions go to
    let targetID: String
    let name: String
    let purpose: String?
    let state: LocalModelState
    let activeTask: String?
    let detail: String?
    let action: LocalModelAction?
    let install: ModelInstallState?
    /// the installer installs this row itself (Inkling, the speech unit); other rows only borrow its actions
    let tracked: Bool
    let diskBytes: Int64?
    let ram: ModelRAMUsage?
    let tooltip: String
    /// installed by something outside the installer (the Locomo plugin)
    let externallyInstalling: Bool
    /// the model being fetched now, when the row stands for several
    var activeItemName: String? = nil
    var waitingDetail: String? = nil
    var parts: [ModelRowPart] = []
    /// Inkling is installed and Speech is not: Inkling starts only beside Speech, so its row offers no Start
    var needsSpeech = false

    var resourceTexts: [String] {
        var out: [String] = []
        if let diskBytes, diskBytes > 0 { out.append("Disk \(ModelByteFormat.compact(diskBytes))") }
        switch ram {
        case .measured(let bytes) where bytes > 0: out.append("RAM \(ModelByteFormat.compact(bytes))")
        case .unknown: out.append("RAM —")
        default: break
        }
        return out
    }

    var spokenResources: [String] {
        var out: [String] = []
        if let diskBytes, diskBytes > 0 { out.append("Disk \(ModelByteFormat.compact(diskBytes))") }
        switch ram {
        case .measured(let bytes) where bytes > 0:
            out.append(parts.isEmpty ? "RAM \(ModelByteFormat.compact(bytes))"
                                     : "RAM \(ModelByteFormat.compact(bytes)) for all \(parts.count) models together")
        case .unknown: out.append(ModelRAMUsage.unknown.accessibilityLabel)
        default: break
        }
        return out
    }
}

struct ModelRowButton {
    let title: String
    /// the one dark key: what gets a stopped install going again
    var primary = false
    let label: String
    let hint: String
    var disabled = false
    /// it starts an installed model
    var starts = false
    let run: () -> Void
}

/// The small Remove a row shows beside its description while the pointer or the keyboard is on it.
struct ModelRowRemoval {
    /// the word on the key
    static let word = "Remove"
    /// the confirmation's title: "Remove Silero VAD?"
    let title: String
    /// the key as VoiceOver says it, and the row's own action of the same name: "Remove Silero VAD"
    let label: String
    static let hint = "Asks first, then deletes the downloaded files"
    /// what the confirmation says; it measures what would go, so it is read when Remove is pressed
    let explanation: () -> String
    /// after the confirmation
    let run: () -> Void
}

/// A row's face: the line under its name, and its trailing slot (a state word or one key, never both).
struct ModelRowFace {
    var line: String?
    var lineIsProblem = false
    var word: String?
    var wordIsReady = false
    /// the state as VoiceOver says it
    var spoken: String
    var button: ModelRowButton?
    var bar = false
    var indeterminate = true
}

extension ModelRowItem {
    private var phase: ModelInstallPhase { install?.phase ?? .idle }

    private var nonEmptyDetail: String? {
        guard let detail, !detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return detail
    }

    /// What to say when the row is off and nothing here can change that.
    private var restingLine: String? {
        switch (id, state) {
        case ("violet-shield", .off): return "Turn on in the phone's Settings › Phone Link"
        case ("handset-dictation", .off): return "Asks for permission the first time you dictate"
        case ("phone-app-llm", .paused): return "Off for this phone"
        case ("phone-app-llm", .unavailable): return Self.needsInkling
        case ("local-builder", .off) where detail?.hasPrefix("Inactive") == true: return "Builds go to ChatGPT"
        case ("local-builder", _): return Self.needsInkling
        default: return nonEmptyDetail ?? purpose
        }
    }

    private var pausedLine: String {
        guard let progress = install?.progress, let percent = progress.percent else { return "Paused" }
        if let bytes = progress.formattedBytes { return "Paused at \(percent)% · \(bytes)" }
        return "Paused at \(percent)%"
    }

    /// A key that cannot work is not offered: where Start would stand, the row says what it needs. Speech's own
    /// row holds Install.
    func face(_ actions: LocalModelsViewActions) -> ModelRowFace {
        let face = plainFace(actions)
        guard needsSpeech, face.button?.starts == true else { return face }
        return ModelRowFace(line: purpose, word: Self.needsSpeechWord, spoken: Self.needsSpeechWord)
    }

    static let needsSpeechWord = "Needs Speech"

    // MARK: Remove

    /// An install, a download or a start is under way: nothing is offered for removal until it ends.
    private var busy: Bool {
        if externallyInstalling || state == .downloading { return true }
        switch phase {
        case .queued, .preparing, .downloading, .verifying, .installing, .cancelling: return true
        case .idle, .failed, .cancelled, .readyToStart, .readyToUse: return false
        }
    }

    /// Remove for the row itself, or nil: then the row shows nothing, and gives no reason. Only a row that
    /// holds downloaded files of its own has one (Inkling, Speech); a row that only uses another's model
    /// (the app builder) does not. `canRemoveModel` looks at the disk, so files outside the app's own folder
    /// (Inkling in a profiled copy) leave the row without it.
    func removal(_ actions: LocalModelsViewActions) -> ModelRowRemoval? {
        guard tracked, !busy, actions.canRemoveModel(targetID) else { return nil }
        let target = targetID
        return ModelRowRemoval(title: "Remove \(name)?", label: "Remove \(name)",
                               explanation: { actions.removalExplanation(target) }, run: { actions.onRemoveModel(target) })
    }

    /// Remove for one of the models listed under the row (Silero VAD under Speech): that model's files only.
    func removal(of part: ModelRowPart, _ actions: LocalModelsViewActions) -> ModelRowRemoval? {
        guard !busy, parts.contains(where: { $0.id == part.id }), actions.canRemovePart(part.id) else { return nil }
        return ModelRowRemoval(title: "Remove \(part.name)?", label: "Remove \(part.name)",
                               explanation: { actions.partRemovalExplanation(part.id) }, run: { actions.onRemovePart(part.id) })
    }

    private func plainFace(_ actions: LocalModelsViewActions) -> ModelRowFace {
        if let waitingDetail, state != .ready && state != .running && state != .unavailable {
            return ModelRowFace(line: waitingDetail, word: "Waiting", spoken: "Waiting")
        }
        if externallyInstalling {
            return ModelRowFace(line: nonEmptyDetail ?? "Installing…", spoken: "Installing", bar: true)
        }
        switch phase {
        case .queued:
            return ModelRowFace(line: "Waiting to install", spoken: "Queued", button: cancelButton(actions))
        case .preparing:
            return ModelRowFace(line: "Preparing…", spoken: "Preparing", button: cancelButton(actions), bar: true)
        case .downloading:
            return ModelRowFace(line: activeItemName.map { "Downloading \($0)" } ?? "Downloading…", spoken: "Downloading",
                                button: cancelButton(actions), bar: true,
                                indeterminate: install?.progress?.fraction == nil)
        case .verifying:
            return ModelRowFace(line: "Verifying…", spoken: "Verifying", button: cancelButton(actions), bar: true)
        case .installing:
            return ModelRowFace(line: "Installing…", spoken: "Installing", button: cancelButton(actions), bar: true)
        case .cancelling:
            return ModelRowFace(line: "Cancelling…", spoken: "Cancelling", button: cancelButton(actions, disabled: true))
        case .failed(let reason):
            let cause = [install?.errorMessage, reason].compactMap { $0 }.first { !$0.isEmpty } ?? "The installation failed."
            let said = LocalModelFailure.installMessage(cause, modelName: name)
            let kept = install?.hasResumableData == true
            return ModelRowFace(
                line: kept ? "\(said) The download so far is kept." : said, lineIsProblem: true, spoken: "Failed",
                button: ModelRowButton(title: "Retry", primary: true, label: "Retry \(name)",
                                       hint: kept ? "Tries again and continues the download from where it stopped" : "Tries installing \(name) again",
                                       run: { actions.onRetryInstall(targetID) }))
        case .cancelled:
            return install?.canResume == true ? pausedFace(actions) : missingFace(actions)
        case .readyToStart:
            return installedFace(actions, startable: true)
        case .readyToUse:
            return installedFace(actions, startable: false)
        case .idle:
            return idleFace(actions)
        }
    }

    private func cancelButton(_ actions: LocalModelsViewActions, disabled: Bool = false) -> ModelRowButton? {
        guard disabled || install?.canCancel == true else { return nil }
        return ModelRowButton(title: "Cancel", label: "Cancel \(name)", hint: "Stops the installation and keeps what has downloaded",
                              disabled: disabled, run: { actions.onCancelInstall(targetID) })
    }

    private var readyFace: ModelRowFace {
        let spoken: String
        if state == .running { spoken = activeTask.map { "In use, \($0)" } ?? "In use" } else { spoken = "Ready" }
        return ModelRowFace(line: purpose, word: "Ready", wordIsReady: true, spoken: spoken)
    }

    private func missingFace(_ actions: LocalModelsViewActions) -> ModelRowFace {
        ModelRowFace(line: purpose, spoken: "Not installed",
                     button: ModelRowButton(title: "Install", label: "Install \(name)", hint: "Downloads and installs \(name)",
                                            run: { actions.onInstallModel(targetID) }))
    }

    private func pausedFace(_ actions: LocalModelsViewActions) -> ModelRowFace {
        ModelRowFace(line: pausedLine, spoken: "Paused",
                     button: ModelRowButton(title: "Resume", primary: true, label: "Resume \(name)",
                                            hint: "Continues the download from where it stopped",
                                            run: { actions.onResumeInstall(targetID) }))
    }

    private func startButton(_ actions: LocalModelsViewActions, title: String = "Start") -> ModelRowButton {
        ModelRowButton(title: title, label: "\(title) \(name)", hint: "Starts \(name) so it is ready to use", starts: true,
                       run: { actions.onStartModel(targetID) })
    }

    private func offFace(line: String? = nil) -> ModelRowFace {
        let said = line ?? restingLine
        let word = state == .paused ? "Paused" : state == .unavailable ? "Unavailable" : "Off"
        // "Needs Inkling 2 Mini" already says why it cannot be used: no second word for it
        return ModelRowFace(line: said, word: said == Self.needsInkling ? nil : word, spoken: word)
    }

    private static let needsInkling = "Needs Inkling 2 Mini"

    /// Installed. Usable, starting, or stopped with the key that starts it.
    private func installedFace(_ actions: LocalModelsViewActions, startable: Bool) -> ModelRowFace {
        let canStart = startable && (action == .startVoiceModels || action == .retryInkling)
        switch state {
        case .running, .ready:
            return readyFace
        case .starting:
            return ModelRowFace(line: purpose, word: "Starting…", spoken: "Starting")
        case .unavailable where nonEmptyDetail != nil:
            // it is on disk and did not start: say why, and offer the start again
            var face = ModelRowFace(line: nonEmptyDetail, lineIsProblem: true, spoken: "Did not start")
            if canStart { face.button = startButton(actions, title: "Retry") } else { face.word = "Unavailable" }
            return face
        case .paused:
            return offFace()
        default:
            if canStart {
                return ModelRowFace(line: purpose, spoken: "Installed, not running", button: startButton(actions))
            }
            return startable ? offFace() : readyFace
        }
    }

    /// The installer has nothing to say: the inventory's own state and action decide.
    private func idleFace(_ actions: LocalModelsViewActions) -> ModelRowFace {
        switch state {
        case .running, .ready:
            return readyFace
        case .starting:
            return ModelRowFace(line: purpose, word: "Starting…", spoken: "Starting")
        case .downloading:
            return ModelRowFace(line: nonEmptyDetail ?? "Downloading…", spoken: "Downloading", bar: true)
        case .paused:
            return offFace()
        case .unavailable, .off:
            break
        }
        guard let action else { return offFace() }
        if tracked {
            switch action {
            case .installInkling, .installVoiceModels:
                return install?.canResume == true ? pausedFace(actions) : missingFace(actions)
            case .startVoiceModels:
                if state == .unavailable, let detail = nonEmptyDetail {
                    return ModelRowFace(line: detail, lineIsProblem: true, spoken: "Did not start",
                                        button: startButton(actions, title: "Retry"))
                }
                return ModelRowFace(line: purpose, spoken: "Installed, not running", button: startButton(actions))
            case .retryInkling:
                if state == .off {
                    return ModelRowFace(line: purpose, spoken: "Installed, not running", button: startButton(actions))
                }
                return ModelRowFace(line: nonEmptyDetail ?? purpose, lineIsProblem: nonEmptyDetail != nil, spoken: "Did not start",
                                    button: startButton(actions, title: "Retry"))
            case .installLocomo, .importInkling, .openInklingFolder:
                break
            }
        }
        switch action {
        case .installLocomo:
            let failed = state == .unavailable && nonEmptyDetail != nil
            return ModelRowFace(
                line: failed ? nonEmptyDetail : purpose, lineIsProblem: failed, spoken: failed ? "Failed" : "Not installed",
                button: ModelRowButton(title: failed ? "Retry" : "Install", primary: failed,
                                       label: "\(failed ? "Retry" : "Install") \(name)", hint: "Installs the optional \(name) plugin",
                                       run: { actions.onAction(.installLocomo) }))
        case .importInkling, .openInklingFolder:
            return ModelRowFace(line: purpose, spoken: "Off",
                                button: ModelRowButton(title: action.label, label: "\(action.label) \(name)", hint: "",
                                                       run: { actions.onAction(action) }))
        case .installInkling, .retryInkling, .installVoiceModels, .startVoiceModels:
            // a row that only depends on Inkling: Inkling's own row holds the key
            return offFace(line: Self.needsInkling)
        }
    }
}

// MARK: - Rows from the inventory

/// The rows of one group, from the inventory's entries, the installer and the resource monitor.
struct ModelRows {
    let installSnapshot: ModelInstallSnapshot
    let resourceSnapshot: ModelResourceSnapshot
    let locomoInstalling: Bool
    let speechDependencyWait: String?


    static func items(for entries: [LocalModelEntry], installSnapshot: ModelInstallSnapshot,
                      resourceSnapshot: ModelResourceSnapshot = ModelResourceSnapshot(),
                      locomoInstalling: Bool = false, speechDependencyWait: String? = nil) -> [ModelRowItem] {
        let rows = ModelRows(installSnapshot: installSnapshot, resourceSnapshot: resourceSnapshot,
                             locomoInstalling: locomoInstalling, speechDependencyWait: speechDependencyWait)
        let speech = entries.filter { Self.isSpeechPart($0) }
        let speechUnit = rows.speechItem(speech)
        let speechMissing = speechUnit.map(Self.notInstalled) ?? false
        var out: [ModelRowItem] = []
        var speechPlaced = false
        for entry in entries {
            if Self.isSpeechPart(entry) {
                // the five stand where the first of them stood
                if !speechPlaced, let speechUnit { out.append(speechUnit) }
                speechPlaced = true
            } else {
                var item = rows.item(for: entry)
                item.needsSpeech = speechMissing && entry.id == "inkling-llm"
                out.append(item)
            }
        }
        return out
    }

    /// Speech is not on this Mac yet: its row offers Install, or its install is under way, stopped or failed.
    private static func notInstalled(_ speech: ModelRowItem) -> Bool {
        switch speech.install?.phase ?? .idle {
        case .readyToStart, .readyToUse: return false
        case .idle: return speech.action == .installVoiceModels
        case .queued, .preparing, .downloading, .verifying, .installing, .cancelling, .failed, .cancelled: return true
        }
    }

    private static func isSpeechPart(_ entry: LocalModelEntry) -> Bool {
        ModelInstallUnit.speechStack.modelIDs.contains(entry.id)
    }

    private func item(for entry: LocalModelEntry) -> ModelRowItem {
        let usage = resourceSnapshot.entry(for: entry.id)
        var tips = [entry.identifier, entry.backend]
        if let task = entry.activeTask { tips.append(task) }
        if let detail = installSnapshot.state(for: entry.id)?.detail ?? entry.detail { tips.append(detail) }
        return ModelRowItem(
            id: entry.id,
            targetID: entry.id,
            name: entry.name,
            purpose: Self.purpose(for: entry.id),
            state: entry.state,
            activeTask: entry.activeTask,
            detail: entry.detail,
            action: entry.action,
            install: installSnapshot.state(for: entry.id),
            tracked: ModelInstallUnit.inkling.modelIDs.contains(entry.id),
            diskBytes: usage?.disk.bytes,
            ram: usage?.ram,
            tooltip: tips.joined(separator: " · "),
            externallyInstalling: locomoInstalling && entry.id == "locomo-music",
            waitingDetail: ModelInstallUnit.speechStack.modelIDs.contains(entry.id)
                ? speechDependencyWait : nil
        )
    }

    /// The five speech models as the one thing they are: one install, one process, one Disk and RAM total.
    private func speechItem(_ parts: [LocalModelEntry]) -> ModelRowItem? {
        guard let first = parts.first else { return nil }
        // the model the installer is working on (or failed on) speaks for the unit
        let lead = parts.max { Self.rank(installSnapshot.state(for: $0.id)?.phase) < Self.rank(installSnapshot.state(for: $1.id)?.phase) } ?? first
        let install = installSnapshot.state(for: lead.id)

        let states = parts.map(\.state)
        let state: LocalModelState
        if states.contains(.running) { state = .running }
        else if states.contains(.starting) { state = .starting }
        else if states.contains(.downloading) { state = .downloading }
        else if states.contains(.unavailable) { state = .unavailable }
        else if states.contains(.paused) { state = .paused }
        else if states.allSatisfy({ $0 == .ready }) { state = .ready }
        else { state = .off }
        let speaker = parts.first { $0.state == state } ?? first

        let disks = parts.compactMap { resourceSnapshot.entry(for: $0.id)?.disk.bytes }
        let rams = parts.compactMap { resourceSnapshot.entry(for: $0.id)?.ram }
        let ram: ModelRAMUsage?
        if let total = resourceSnapshot.sharedSpeechRAM, total > 0 {
            // one process holds all five: its footprint is the total
            ram = .measured(total)
        } else if rams.contains(.shared) || rams.contains(.unknown) {
            ram = .unknown
        } else {
            ram = nil
        }

        return ModelRowItem(
            id: "speech",
            targetID: lead.id,
            name: "Speech",
            purpose: "Hears you and speaks replies",
            state: state,
            activeTask: parts.first { $0.state == .running }?.activeTask,
            detail: speaker.detail,
            action: lead.action ?? first.action,
            install: install,
            tracked: true,
            diskBytes: disks.isEmpty ? nil : disks.reduce(0, +),
            ram: ram,
            tooltip: parts.map { "\($0.name): \($0.identifier)" }.joined(separator: "\n"),
            externallyInstalling: false,
            activeItemName: install?.phase == .downloading ? lead.name : nil,
            waitingDetail: speechDependencyWait,
            parts: parts.map {
                ModelRowPart(id: $0.id, name: $0.name, purpose: Self.purpose(for: $0.id),
                             diskBytes: resourceSnapshot.entry(for: $0.id)?.disk.bytes)
            }
        )
    }

    private static func rank(_ phase: ModelInstallPhase?) -> Int {
        switch phase {
        case .failed: return 9
        case .cancelling: return 8
        case .downloading: return 7
        case .installing: return 6
        case .verifying: return 5
        case .preparing: return 4
        case .queued: return 3
        case .cancelled: return 2
        case .idle, .readyToStart, .readyToUse, nil: return 0
        }
    }

    private static func purpose(for id: String) -> String? {
        switch id {
        case "inkling-llm": return "Answers and reasons"
        case "voice-vad": return "Detects speech"
        case "voice-asr-stream": return "Live transcription"
        case "voice-asr-final": return "Final transcript"
        case "voice-turn": return "Detects turn end"
        case "voice-tts": return "Speaks replies"
        case "local-builder": return "Builds apps without ChatGPT"
        case "phone-app-llm": return "Answers apps on your phone"
        case "violet-shield": return "Safety checks for your phone"
        case "handset-dictation": return "Dictation for your phone"
        case "locomo-music": return "Makes music, an optional plugin"
        case "bro-voice": return "Live voice through Bro"
        default: return nil
        }
    }
}
