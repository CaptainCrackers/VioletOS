// Independent authorization checks for the handset's synchronized assistant picker.
import Foundation

@main
enum ChatModelSelectionAdversarialHost {
    static func main() throws {
        let options: [HandsetModelPickerPolicy.Option] = [
            .init(id: "local", label: "Violet", available: true, reason: ""),
            .init(id: "bro", label: "Bro", available: false, reason: "Connect Bro on your Mac first."),
            .init(id: "codex", label: "ChatGPT", available: true, reason: "")
        ]
        let valid = String(repeating: "a", count: 32)
        func refusal(_ id: String = "local", revision: String = "revision-A", request: String = valid,
                     current: String = "revision-A", choices: [HandsetModelPickerPolicy.Option] = options,
                     busy: Bool = false, bound: Bool = true) -> String? {
            HandsetModelPickerPolicy.validate(id: id, revision: revision, requestID: request,
                currentRevision: current, options: choices, busy: busy, identityBound: bound)
        }
        func check(_ value: Bool, _ text: String) throws {
            if !value { throw NSError(domain: "ChatModelSelectionAdversarialHost", code: 1,
                                      userInfo: [NSLocalizedDescriptionKey: text]) }
        }
        func refresh(started: Bool = true, localOnly: Bool = false, signingIn: Bool = false,
                     connected: Bool = false, building: Bool = false) -> ChatGPTLoginRefresh {
            ChatGPTLoginRefresh.action(started: started, localOnly: localOnly, signingIn: signingIn,
                                       connected: connected, building: building)
        }
        try check(refresh() == .probe, "a stale phone must recheck login after the emulator signs in")
        try check(refresh(building: true) == .afterBuild, "do not interrupt an active build")
        try check(refresh(connected: true) == .skip, "do not restart an authenticated session")
        try check(refresh(localOnly: true) == .skip, "local-only mode must not probe ChatGPT")
        try check(refresh(signingIn: true) == .skip, "preserve a pending browser flow")
        try check(refresh(started: false) == .skip, "a stopped peer checks access on startup")
        try check(refusal() == nil, "ready local selection must pass")
        try check(refusal("codex") == nil, "ready ChatGPT selection must pass")
        try check(refusal(bound: false) != nil, "unbound phone must not select a model")
        try check(refusal(revision: "revision-old") != nil, "old snapshot must not authorize a model change")
        try check(refusal(revision: "", current: "") != nil, "matching empty revisions must fail")
        try check(refusal(busy: true) != nil, "active reply must prevent a model switch")
        try check(refusal("bro")?.contains("Connect Bro") == true, "unavailable option must retain useful reason")
        try check(refusal("bro", choices: [.init(id: "bro", label: "Bro", available: false, reason: "")])?.isEmpty == false,
                  "missing reason must still produce an explanation")
        try check(refusal("codex", choices: [options[0]]) != nil, "unadvertised model must fail")
        for id in ["", "unknown", "LOCAL", "local ", "local\n", "../codex"] {
            try check(refusal(id) != nil, "unknown or normalized-looking model ID must fail")
        }
        for request in ["", String(repeating: "a", count: 31), String(repeating: "a", count: 33),
                        String(repeating: "g", count: 32), String(repeating: "A", count: 32),
                        "12345678-1234-1234-1234-123456789012", String(repeating: "é", count: 32)] {
            try check(refusal(request: request) != nil, "malformed request ID must fail")
        }
        let fresh = "revision-new-after-reconnect"
        try check(refusal(revision: fresh, current: fresh) == nil, "fresh reconnect snapshot must authorize new request")
        try check(refusal(revision: "revision-A", current: fresh) != nil, "pre-reconnect revision must lose authority")
        print("ChatModelSelectionAdversarialHost: all tests passed")
    }
}
