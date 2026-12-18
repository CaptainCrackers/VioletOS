import Foundation
import Darwin

private final class RemovalTestExecutor: ModelInstallExecutor, @unchecked Sendable {
    final class Token: ModelInstallCancelToken { func cancel() {} }
    var started = false
    func start(unit: ModelInstallUnit, onEvent: @escaping @Sendable (ModelInstallEvent) -> Void,
               onFinish: @escaping @Sendable (ModelInstallOutcome) -> Void) -> any ModelInstallCancelToken {
        started = true
        return Token()
    }
    func verifyInstalled(unit: ModelInstallUnit) -> Bool { false }
    func hasResumablePartialData(unit: ModelInstallUnit) -> Bool { false }
}

@main enum ModelRemovalHost {
    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("violet-removal-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let assets = root.appendingPathComponent("Inkling")
        let env = root.appendingPathComponent("voice-env")
        let cache = root.appendingPathComponent("shared-cache")
        for url in [assets, env, cache] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
        precondition(AgentIsolation.speechCache(env).isEmpty)
        let managed = AgentIsolation.speechCache(env, installing: true)
        let hub = URL(fileURLWithPath: managed["HF_HUB_CACHE"]!)
        try fm.createDirectory(at: hub, withIntermediateDirectories: true)
        try Data("private".utf8).write(to: hub.appendingPathComponent("weights"))
        precondition(AgentIsolation.speechCache(env) == managed)
        let unknown = assets.appendingPathComponent("user-notes.txt")
        try Data("keep".utf8).write(to: unknown)
        let checkpoint = assets.appendingPathComponent("checkpoint")
        try fm.createDirectory(at: checkpoint, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: cache.appendingPathComponent("weights"))
        let remover = ModelAssetRemover(inklingAssets: assets, voiceEnvironments: [env])
        let lock = open(assets.appendingPathComponent(".install-lock").path, O_CREAT | O_RDWR, mode_t(0o600))
        assert(lock >= 0)
        assert(flock(lock, LOCK_EX | LOCK_NB) == 0)
        do { try remover.remove(.inkling); fatalError("must reject an active installer") }
        catch ModelRemovalError.busy {}
        assert(fm.fileExists(atPath: checkpoint.path))
        flock(lock, LOCK_UN)
        close(lock)
        try remover.remove(.inkling)
        assert(!fm.fileExists(atPath: checkpoint.path))
        assert(fm.fileExists(atPath: unknown.path))
        assert(fm.fileExists(atPath: assets.appendingPathComponent(".install-lock").path))
        try remover.remove(.speechStack)
        assert(!fm.fileExists(atPath: env.path))
        precondition(!fm.fileExists(atPath: hub.path))
        precondition(AgentIsolation.speechCache(env).isEmpty)
        assert(fm.fileExists(atPath: cache.appendingPathComponent("weights").path))
        try fm.createSymbolicLink(at: env, withDestinationURL: cache)
        do { try remover.remove(.speechStack); fatalError("must reject linked environments") }
        catch ModelRemovalError.unsafePath {}
        assert(fm.fileExists(atPath: cache.appendingPathComponent("weights").path))
        // Reinstallation can recreate the removed model without removing the root/lock.
        try fm.createDirectory(at: checkpoint, withIntermediateDirectories: true)
        try remover.remove(.inkling)
        assert(!fm.fileExists(atPath: checkpoint.path))
        let executor = RemovalTestExecutor()
        let coordinator = ModelInstallCoordinator(executor: executor, dispatchToMain: { $0() })
        coordinator.reconcileRuntime(.init(inklingInstalled: true))
        var removed = false
        try coordinator.removeInstalledUnit(.inkling) { removed = true }
        assert(removed)
        assert(coordinator.snapshot.state(for: "inkling-llm")?.phase == .idle)
        coordinator.install(modelID: "inkling-llm")
        assert(executor.started, "Removal must permit reinstallation")
        removed = false
        do {
            try coordinator.removeInstalledUnit(.inkling) { removed = true }
            fatalError("active install must block removal")
        } catch ModelRemovalError.busy {}
        assert(!removed)
        print("Model removal ownership, shared-cache preservation, locking and reinstall checks passed")
    }
}
