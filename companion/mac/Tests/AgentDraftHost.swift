import AppKit

@main
enum AgentDraftHost {
    static func main() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Violet's + # $HOME " + UUID().uuidString)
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
        let originalGuide = dir.appendingPathComponent("agent-skills/violet/connection.md")
        let quickStart = try Data(contentsOf: originalGuide)
        let connection = dir.appendingPathComponent("agent-skills/preview/violet/connection.md")
        try AgentSkill.stagePreview(support: dir)
        let standard = try String(contentsOf: connection, encoding: .utf8)
        precondition(standard.contains(#"`open "$APP"`"#))
        try AgentSkill.stagePreview(support: dir, explicitProfile: true)
        let guide = try String(contentsOf: connection, encoding: .utf8)
        for term in [#"open "$APP" --args --support-dir "$SUPPORT""#, "Helpers/toolchain/bin/python3",
                     "violet-runtime/tools/violet_emu.py", #"ctl --support-dir "$SUPPORT""#,
                     "violet_ctl capabilities", "violet_ctl status", "violet_ctl start", "violet_ctl screenshot"] {
            precondition(guide.contains(term))
        }
        // Round-trip shell quoting without running any commands from the guide.
        let assignment = guide.split(separator: "\n").first { $0.hasPrefix("SUPPORT=") }!
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", String(assignment) + "\n" + #"test "$SUPPORT" = "$1""#, "test", dir.path]
        try shell.run()
        shell.waitUntilExit()
        precondition(shell.terminationStatus == 0)
        let previewSkill = try String(contentsOf: dir.appendingPathComponent("agent-skills/preview/violet/SKILL.md"), encoding: .utf8)
        for term in ["apps build", "os status", "companion/mac", "connection.md"] {
            precondition(previewSkill.contains(term))
        }
        let preview = AgentSkill.previewPrompt(support: dir, checkout: repo)
        precondition(preview.contains(dir.path) && preview.contains(repo.path))
        precondition(preview.contains("connection.md") && preview.contains("screenshot") && preview.contains("one step at a time"))
        precondition(!preview.contains("control.json") && !preview.contains("authToken"))
        let unchanged = try Data(contentsOf: originalGuide)
        let unchangedSkill = try String(contentsOf: dir.appendingPathComponent("agent-skills/violet/SKILL.md"), encoding: .utf8)
        precondition(quickStart == unchanged && skill == unchangedSkill)
        precondition(prompt.contains("Violet is preparing") && !prompt.contains("agent-skills/preview/"))
        precondition(preview.contains("agent-skills/preview/violet") && previewSkill.contains("bundled client"))
        for failure in [AgentDraft.Outcome.saveFailed, .copyFailed] {
            precondition(!failure.copied && !failure.instructions.contains("⌘V"))
        }
        for target in CodingAgent.allCases {
            let copiedPreview = AgentDraft.share(target, text: preview, pasteboard: board, find: { _ in nil })
            precondition(copiedPreview && board.string(forType: .string) == preview)
            precondition(AgentDraft.Outcome.copied(target).instructions.contains("⌘V"))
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
