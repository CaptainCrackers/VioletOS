// What `codex app-server` says of the permission profile it was started with, for the stand-ins the host tests
// run in its place: `config/read` gives back the profile of the command line, and `thread/start` names the
// profile the thread asked for when the command line defines it. (Tests/ChatLockProbeHost.swift checks the same
// two answers of the real Codex.)
import Foundation

enum FakeLockedCodex {
    static func config(_ arguments: [String] = CommandLine.arguments) -> [String: Any] {
        var config: [String: Any] = [:], profiles: [String: Any] = [:], features: [String: Any] = [:]
        let pair = try! NSRegularExpression(pattern: #"("(?:[^"\\]|\\.)*") = "(read|write|deny)""#)
        for (flag, value) in zip(arguments, arguments.dropFirst()) where flag == "-c" {
            if value.hasPrefix("default_permissions="), let name = text(String(value.dropFirst("default_permissions=".count))) {
                config["default_permissions"] = name
            } else if value.hasPrefix("web_search="), let word = text(String(value.dropFirst("web_search=".count))) {
                config["web_search"] = word
            } else if value == "skills.include_instructions=false" || value == "skills.include_instructions=true" {
                config["skills"] = ["include_instructions": value.hasSuffix("=true")]
            } else if value == "allow_login_shell=false" || value == "allow_login_shell=true" {
                config["allow_login_shell"] = value.hasSuffix("=true")
            } else if value.hasPrefix("project_doc_max_bytes="), let n = Int(value.dropFirst("project_doc_max_bytes=".count)) {
                config["project_doc_max_bytes"] = n
            } else if value.hasPrefix("shell_environment_policy.inherit="), let word = text(String(value.dropFirst("shell_environment_policy.inherit=".count))) {
                var policy = config["shell_environment_policy"] as? [String: Any] ?? [:]
                policy["inherit"] = word
                config["shell_environment_policy"] = policy
            } else if value.hasPrefix("shell_environment_policy.set=") {
                var policy = config["shell_environment_policy"] as? [String: Any] ?? [:], set: [String: String] = [:]
                let body = String(value.dropFirst("shell_environment_policy.set=".count))
                let entry = try! NSRegularExpression(pattern: #"([A-Za-z_][A-Za-z0-9_]*) = ("(?:[^"\\]|\\.)*")"#)
                for match in entry.matches(in: body, range: NSRange(body.startIndex..., in: body)) {
                    set[String(body[Range(match.range(at: 1), in: body)!])] = text(String(body[Range(match.range(at: 2), in: body)!]))
                }
                policy["set"] = set
                config["shell_environment_policy"] = policy
            } else if value.hasPrefix("features."), value.hasSuffix("=false") || value.hasSuffix("=true") {
                features[String(value.dropFirst("features.".count).prefix { $0 != "=" })] = value.hasSuffix("=true")
            } else if value.hasPrefix("permissions."), let equals = value.firstIndex(of: "=") {
                let id = String(value[value.index(value.startIndex, offsetBy: "permissions.".count)..<equals])
                let body = String(value[value.index(after: equals)...])
                var filesystem: [String: String] = [:]
                for match in pair.matches(in: body, range: NSRange(body.startIndex..., in: body)) {
                    guard let key = text(String(body[Range(match.range(at: 1), in: body)!])) else { continue }
                    filesystem[key] = String(body[Range(match.range(at: 2), in: body)!])
                }
                var profile: [String: Any] = ["filesystem": filesystem]
                if body.contains("network = { enabled = false }") { profile["network"] = ["enabled": false] }
                else if body.contains("network = { enabled = true }") { profile["network"] = ["enabled": true] }
                profiles[id] = profile
            }
        }
        if !profiles.isEmpty { config["permissions"] = profiles }
        if !features.isEmpty { config["features"] = features }
        return config
    }

    /// Added to the answer to `thread/start`.
    static func started(_ params: [String: Any], _ arguments: [String] = CommandLine.arguments) -> [String: Any] {
        guard let id = params["permissions"] as? String,
              (config(arguments)["permissions"] as? [String: Any])?[id] != nil else { return [:] }
        return ["activePermissionProfile": ["id": id, "extends": NSNull()] as [String: Any],
                "runtimeWorkspaceRoots": params["runtimeWorkspaceRoots"] as? [String] ?? []]
    }

    private static func text(_ quoted: String) -> String? {
        try? JSONDecoder().decode(String.self, from: Data(quoted.utf8))
    }
}
