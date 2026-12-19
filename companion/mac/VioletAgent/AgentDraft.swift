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
}

enum AgentDraft {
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
        if let url = link(agent, text: text),
           let app = find(agent == .codex ? "com.openai.codex" : "com.anthropic.claudefordesktop") {
            open(url, app)
        }
        return true
    }
}
