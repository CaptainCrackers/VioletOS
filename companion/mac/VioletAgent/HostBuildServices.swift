import Foundation
import Combine

final class HostBuildServices: ObservableObject {
    @Published private(set) var templateState = "Waiting for a phone"
    let builds = HostJobQueue(limit: ProcessInfo.processInfo.physicalMemory >= 64_000_000_000
        ? min(2, Int(ProcessInfo.processInfo.environment["VIOLET_MAX_BUILDS"] ?? "1") ?? 1) : 1)
    private var warming: Task<Bool, Never>?

    /// The old build/agent-workspace may contain the original phone's private projects.
    /// Only a fresh template populated by the shipped recipe is ever cloned into new phones.
    @MainActor func warm(repo: URL, template: URL, log: URL) async -> Bool {
        if let warming { return await warming.value }
        templateState = "Preparing…"
        let python = HermeticToolchain.shared.pythonExecutable
            ?? Emulator.python(in: repo)
            ?? "/usr/bin/python3"
        let env = HermeticToolchain.shared.buildEnvironment(
            base: AgentSetupTool.withoutChariot(ProcessInfo.processInfo.environment),
            workspace: template
        )
        let task = Task {
            await AgentSetupTool.run(python, [repo.appendingPathComponent("tools/agent_build.py").path,
                "warm", template.path], log: log, environment: env)
        }
        warming = task
        let ok = await task.value
        templateState = ok ? "Ready" : "Setup failed"
        if !ok { warming = nil }
        return ok
    }

    /// A fresh build workspace lives inside the requesting chat's existing writable scratch root.
    @MainActor func prepareMod(host: HostModel, chat: URL) async -> Bool {
        // Mod runs before the first chat turn creates scratch. The clone log lives there.
        let folders = ChatFolders(chat: chat, work: nil)
        do { try folders.prepare() } catch { return false }
        let folder = folders.scratch.appendingPathComponent("mod-workspace", isDirectory: true)
        guard !FileManager.default.fileExists(atPath: folder.path),
              await warm(repo: host.repo, template: host.workspaceTemplate,
                         log: host.support.appendingPathComponent("workspace-setup.log")),
              let python = HermeticToolchain.shared.python(fallbackRepo: host.repo) else { return false }
        let env = HermeticToolchain.shared.buildEnvironment(
            base: AgentSetupTool.withoutChariot(ProcessInfo.processInfo.environment), workspace: folder, support: host.support)
        return await AgentSetupTool.run(python, [host.repo.appendingPathComponent("tools/agent_build.py").path,
            "clone", host.workspaceTemplate.path, folder.path],
            log: folder.deletingLastPathComponent().appendingPathComponent("mod-workspace-setup.log"), environment: env)
    }

    private var preparingPreview: Task<Bool, Never>?

    @MainActor func preparePreview(host: HostModel, folder: URL) async -> Bool {
        if let tenant = host.tenants.values.first(where: { $0.workspace.standardizedFileURL == folder.standardizedFileURL }) {
            return await tenant.workspaceForBuild()
        }
        let root = AgentIsolation.macBuildsDirectory(support: host.support)
        guard folder.standardizedFileURL == root.appendingPathComponent("preview", isDirectory: true).standardizedFileURL,
              root.resolvingSymlinksInPath().path == host.support.resolvingSymlinksInPath().appendingPathComponent("mac-builds").path,
              (try? FileManager.default.destinationOfSymbolicLink(atPath: folder.path)) == nil
        else { return false }
        if let preparingPreview { return await preparingPreview.value }
        let task = Task {
            guard await self.warm(repo: host.repo, template: host.workspaceTemplate,
                                  log: host.support.appendingPathComponent("workspace-setup.log")) else { return false }
            let tc = HermeticToolchain.shared
            guard let python = tc.python(fallbackRepo: host.repo) else { return false }
            let env = tc.buildEnvironment(base: AgentSetupTool.withoutChariot(ProcessInfo.processInfo.environment),
                                          workspace: folder, support: host.support)
            return await AgentSetupTool.run(python, [host.repo.appendingPathComponent("tools/agent_build.py").path,
                "clone", host.workspaceTemplate.path, folder.path],
                log: host.support.appendingPathComponent("preview-workspace.log"), environment: env)
        }
        preparingPreview = task
        defer { preparingPreview = nil }
        return await task.value
    }
}
