// ChatGPT's models come with "tool_mode": "code_mode_only", which put the chat's and the builder's tools inside
// a code-mode `exec` the app cannot run ("code-mode host is disabled", 18 Dec). The catalog handed to Codex
// keeps the account's models and clears only that.
// swiftc Tests/CodexDirectToolsHost.swift VioletAgent/CodexDirectTools.swift -o /tmp/cdt && /tmp/cdt
import Foundation

@main
enum CodexDirectToolsHost {
    static var failures = 0
    static func check(_ ok: Bool, _ what: String, line: Int = #line) {
        if !ok { failures += 1; print("FAIL line \(line): \(what)") }
    }
    static func json(_ object: Any) -> Data { try! JSONSerialization.data(withJSONObject: object) }
    static func models(_ data: Data?) -> [[String: Any]] {
        guard let data, let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [] }
        return root["models"] as? [[String: Any]] ?? []
    }

    static func main() {
        let account = json(["models": [
            ["slug": "gpt-6.2-sol", "tool_mode": "code_mode_only", "priority": 3, "shell_type": "unified_exec"],
            ["slug": "gpt-5.5", "tool_mode": NSNull(), "priority": 9],
        ]])
        let cleared = models(CodexDirectTools.catalog(from: account))
        check(cleared.map { $0["slug"] as? String } == ["gpt-6.2-sol", "gpt-5.5"], "the account's models, in order")
        check(cleared.allSatisfy { $0["tool_mode"] is NSNull }, "no model keeps a tool mode")
        check(cleared.first?["priority"] as? Int == 3 && cleared.first?["shell_type"] as? String == "unified_exec",
              "everything else is kept")

        check(CodexDirectTools.catalog(from: json(["models": [["slug": "a", "tool_mode": NSNull()]]])) == nil,
              "a catalog with no tool mode is left to Codex")
        check(CodexDirectTools.catalog(from: json(["models": [[String: Any]]()])) == nil, "an empty catalog is not written")
        check(CodexDirectTools.catalog(from: Data("not json".utf8)) == nil, "unreadable output is not written")

        let home = FileManager.default.temporaryDirectory.appendingPathComponent("cdt-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let file = CodexDirectTools.prepare(home: home) { account }
        check(file?.lastPathComponent == CodexDirectTools.fileName, "written in the Codex home")
        check(models(file.flatMap { try? Data(contentsOf: $0) }).count == 2, "the file holds the catalog")
        check(CodexDirectTools.arguments(file) == ["-c", "model_catalog_json=\"\(file!.path)\""], "handed to Codex")
        check(CodexDirectTools.prepare(home: home) { nil } == nil, "no listing: Codex keeps its own catalog")
        check(CodexDirectTools.arguments(nil).isEmpty, "and no argument")

        print(failures == 0 ? "CodexDirectToolsHost: all passed" : "CodexDirectToolsHost: \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
