import AppKit
enum CodingAgent: String, CaseIterable {
    case codex = "Codex", claude = "Claude", other = "Other"

    func feedback(copied: Bool) -> String {
        guard copied else { return "Couldn’t copy. Try again." }
        switch self {
        case .other: return "✓ Copied. Paste in your agent with ⌘V."
        case .codex, .claude: return "✓ Copied. No prompt in \(rawValue)? Press ⌘V."
        }
    }

    var bundleID: String? {
        switch self {
        case .codex: return "com.openai.codex"
        case .claude: return "com.anthropic.claudefordesktop"
        case .other: return nil
        }
    }

    static var installed: [Self] {
        allCases.filter { agent in
            guard let id = agent.bundleID else { return false }
            return NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) != nil
        }
    }
}

enum AgentDraft {
    enum Outcome: Equatable {
        case copied(CodingAgent), saveFailed, copyFailed

        var title: String {
            switch self {
            case .copied: return "Setup prompt copied"
            case .saveFailed: return "Couldn’t save the setup guide"
            case .copyFailed: return "Couldn’t copy the prompt"
            }
        }

        var instructions: String {
            switch self {
            case .copied(.other):
                return "Paste it into your coding agent with ⌘V and send it. Your agent will check the emulator and walk you through setup."
            case .copied(let agent):
                return "Send the prompt in \(agent.rawValue). If the chat opens empty, paste with ⌘V first."
            case .saveFailed:
                return "Check free space and write access to Violet’s support folder, then try again."
            case .copyFailed:
                return "Try copying again before you switch to your coding agent."
            }
        }

        var copied: Bool {
            if case .copied = self { return true }
            return false
        }
    }

    static func link(_ agent: CodingAgent, text: String) -> URL? {
        guard agent != .other else { return nil }
        let codex = agent == .codex
        var link = URLComponents()
        link.scheme = codex ? "codex" : "claude"
        link.host = codex ? "new" : "code"
        link.path = codex ? "" : "/new"
        // Opening the project first can replace the draft with a folder trust dialog.
        // The prompt names the checkout even when its download is still in progress.
        link.queryItems = [URLQueryItem(name: codex ? "prompt" : "q", value: text)]
        link.percentEncodedQuery = link.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return link.url
    }

    // A successful app launch doesn't guarantee a usable draft. Keep the same text on the clipboard.
    static func share(_ agent: CodingAgent, text: String,
                      pasteboard: NSPasteboard = .general,
                      find: (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) },
                      open: (URL, URL) -> Void = { url, app in
                          NSWorkspace.shared.open([url], withApplicationAt: app, configuration: .init())
                      }) -> Bool {
        pasteboard.clearContents()
        guard pasteboard.setString(text, forType: .string) else { return false }
        if let id = agent.bundleID, let url = link(agent, text: text), let app = find(id) {
            open(url, app)
        }
        return true
    }
}
