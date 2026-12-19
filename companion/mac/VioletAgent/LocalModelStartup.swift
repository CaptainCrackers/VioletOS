import Foundation

/// A local conversation needs both its speech environment and Inkling before it can start.
enum LocalModelStartup {
    static func hasPendingInstall(_ snapshot: ModelInstallSnapshot) -> Bool {
        snapshot.activeUnit != nil || !snapshot.queuedUnits.isEmpty
    }

    static func canStart(snapshot: ModelInstallSnapshot, speechInstalled: Bool, inklingInstalled: Bool) -> Bool {
        speechInstalled && inklingInstalled && !hasPendingInstall(snapshot)
    }

    static func waitHint(_ snapshot: ModelInstallSnapshot) -> String? {
        guard hasPendingInstall(snapshot) else { return nil }
        switch snapshot.activeUnit {
        case .speechStack:
            return snapshot.localVoiceGroup.detail ?? "Downloading speech models…"
        case .inkling:
            return snapshot.state(for: "inkling-llm")?.detail ?? "Downloading Inkling 2 Mini…"
        case nil:
            return "Waiting for local model downloads…"
        }
    }

    /// Speech can serve ChatGPT while Inkling downloads. Never open a speech stack
    /// that is queued for replacement, partially installed or failed verification.
    static func canWarmSpeech(_ snapshot: ModelInstallSnapshot, installed: Bool) -> Bool {
        guard installed, snapshot.activeUnit != .speechStack,
              !snapshot.queuedUnits.contains(.speechStack) else { return false }
        return ModelInstallUnit.speechStack.modelIDs.allSatisfy { id in
            guard let phase = snapshot.state(for: id)?.phase else { return true }
            return phase == .idle || phase.isTerminalReady
        }
    }
}
