import AppKit

@main
enum AgentDraftHost {
    static func main() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Violet + # " + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let repo = dir.appendingPathComponent("source")
        try AgentSkill.stage(support: dir)
        try AgentSkill.stage(support: dir)
        let skill = try String(contentsOf: dir.appendingPathComponent("agent-skills/violet/SKILL.md"), encoding: .utf8)
        for term in ["apps build", "os status", "companion/mac", "connection.md"] {
            precondition(skill.contains(term))
        }
        let prompt = AgentSkill.prompt(support: dir, checkout: repo)
        precondition(prompt.contains(dir.path) && prompt.contains(repo.path))
        for target in CodingAgent.allCases {
            for installed in [true, false] {
                for downloaded in [false, true] {
                    if downloaded {
                        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
                    } else if FileManager.default.fileExists(atPath: repo.path) {
                        try FileManager.default.removeItem(at: repo)
                    }
                    precondition(AgentSkill.prompt(support: dir, checkout: repo) == prompt)
                    var opened = false
                    let copied = AgentDraft.share(target, text: prompt, pasteboard: board,
                        find: { _ in installed ? dir : nil }, open: { url, _ in
                            opened = true
                            precondition(board.string(forType: .string) == prompt)
                            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
                            let items = components.queryItems!
                            precondition(!url.absoluteString.contains("+"))
                            precondition(items.first?.value == prompt)
                            precondition(items.first?.name == (target == .codex ? "prompt" : "q"))
                            precondition(items.count == 1)
                            precondition(url.absoluteString.hasPrefix(target == .codex ? "codex://new?" : "claude://code/new?"))
                        })
                    precondition(opened == (installed && target != .other))
                    let guidance = target.feedback(copied: copied)
                    precondition(guidance.contains("⌘V") && guidance.contains("Copied"))
                    precondition(target == .other || guidance.contains(target.rawValue))
                    precondition(!target.feedback(copied: false).contains("⌘V"))
                    precondition(copied && board.string(forType: .string) == prompt)
                }
            }
        }
        print("Agent draft and skill checks passed")
    }
}
