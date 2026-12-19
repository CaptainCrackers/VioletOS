// Process-level isolation helpers for `--support-dir` / `VIOLET_AGENT_SUPPORT_DIR`,
// scoped UserDefaults, Darwin short Unix socket paths (< 104 bytes), and FD_CLOEXEC.
// Pure Foundation + Darwin + CryptoKit so standalone host tests can compile it directly.
import CryptoKit
import Darwin
import Foundation

enum AgentIsolation {
    /// Where apps written on this Mac are built and checked: one folder for the whole app, beside `phones/` and
    /// never inside a phone's own folder (the check refuses every folder under `phones/` that is not the active
    /// phone's workspace: CapabilityPathValidator.validateWorkspacePath). A device's own chat builds here too.
    static func macBuildsDirectory(support: URL) -> URL {
        support.appendingPathComponent("mac-builds", isDirectory: true)
    }

    /// Where the speech models are read from. They are downloaded to the shared Hugging Face cache, as
    /// they always were. One unreleased build put them inside the voice environment instead: a Mac that
    /// installed with it still reads them from there, until Speech is removed or installed again.
    static func speechCache(_ env: URL) -> [String: String] {
        let home = env.appendingPathComponent("violet-models", isDirectory: true)
        let hub = home.appendingPathComponent("hub", isDirectory: true)
        guard FileManager.default.fileExists(atPath: hub.path) else { return [:] }
        return ["HF_HOME": home.path, "HF_HUB_CACHE": hub.path]
    }

    static func commandLineValue(_ flag: String, arguments: [String] = CommandLine.arguments) -> String? {
        if let idx = arguments.firstIndex(of: flag), idx + 1 < arguments.count {
            let value = arguments[idx + 1].trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        }
        let prefix = flag + "="
        for arg in arguments where arg.hasPrefix(prefix) {
            let value = String(arg.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        }
        return nil
    }

    static var profile: String {
        profile(environment: ProcessInfo.processInfo.environment)
    }

    static func profile(environment: [String: String]) -> String {
        if let env = environment["VIOLET_AGENT_PROFILE"] {
            return env.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return (Bundle.main.object(forInfoDictionaryKey: "VioletAgentProfile") as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static var requestedSupportDirectory: URL? {
        resolveSupportDirectory(
            arguments: CommandLine.arguments,
            environment: ProcessInfo.processInfo.environment
        )
    }

    static func resolveSupportDirectory(
        arguments: [String] = CommandLine.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL? {
        if let cli = commandLineValue("--support-dir", arguments: arguments) {
            let expanded = (cli as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
        }
        if let env = environment["VIOLET_AGENT_SUPPORT_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !env.isEmpty {
            let expanded = (env as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
        }
        return nil
    }

    static var isIsolated: Bool {
        requestedSupportDirectory != nil || !profile.isEmpty
    }

    static func effectiveSupportDirectory(
        arguments: [String] = CommandLine.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        applicationSupportBase: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    ) -> URL {
        if let explicit = resolveSupportDirectory(arguments: arguments, environment: environment) {
            return explicit
        }
        let prof = profile(environment: environment)
        return applicationSupportBase.appendingPathComponent(
            prof.isEmpty ? "Violet Agent" : "Violet Agent \(prof)",
            isDirectory: true
        )
    }

    /// Where ChatGPT's sign-in for this app is kept: `VIOLET_AGENT_CODEX_HOME`, or `Codex` in the support folder
    /// (an isolated copy's own, otherwise the owner's). Worked out from the launch alone, never from the host
    /// model, so a singleton the host model reads while it is being made can be made without it.
    static func codexHome(
        support: URL,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        applicationSupportBase: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    ) -> URL {
        environment["VIOLET_AGENT_CODEX_HOME"].map { URL(fileURLWithPath: $0) }
            ?? (isIsolated ? support : applicationSupportBase.appendingPathComponent("Violet Agent"))
                .appendingPathComponent("Codex")
    }

    static func scopeTag(
        supportDirectory: URL? = requestedSupportDirectory,
        profile: String = Self.profile
    ) -> String? {
        if let supportDirectory {
            return "dir.\(shortHash(supportDirectory.standardizedFileURL.path))"
        }
        if !profile.isEmpty {
            let sanitized = String(profile.lowercased().map {
                ($0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_")) ? $0 : "_"
            })
            return "prof.\(sanitized).\(shortHash(profile))"
        }
        return nil
    }

    static func isolatedDefaults(
        supportDirectory: URL? = requestedSupportDirectory,
        profile: String = Self.profile
    ) -> UserDefaults {
        if let tag = scopeTag(supportDirectory: supportDirectory, profile: profile),
           let scoped = UserDefaults(suiteName: "com.immortal.violet.agent.iso.\(tag)") {
            return scoped
        }
        return .standard
    }

    static let defaults: UserDefaults = isolatedDefaults()

    /// Ephemeral process-wide loopback port for `NanoServer` in isolated instances when `VIOLET_NANO_PORT` is unset.
    static let isolatedNanoPort: Int = allocateFreeLoopbackPort() ?? 18080

    static func shortSocketURL(preferred: URL, prefix: String = "va") -> URL {
        let standardized = preferred.standardizedFileURL
        if standardized.path.utf8.count < 96 {
            return standardized
        }
        let cleanPrefix = prefix.isEmpty ? "va" : prefix
        let dir = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("\(cleanPrefix)-\(getuid())-\(shortHash(standardized.path))", isDirectory: true)
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        chmod(dir.path, 0o700)
        return dir.appendingPathComponent(standardized.lastPathComponent)
    }

    @discardableResult
    static func setCloseOnExec(_ fd: Int32) -> Bool {
        guard fd >= 0 else { return false }
        let flags = fcntl(fd, F_GETFD)
        guard flags >= 0 else { return false }
        return fcntl(fd, F_SETFD, flags | FD_CLOEXEC) == 0
    }

    static func shortHash(_ value: String) -> String {
        let digest = SHA256.hash(data: Data(value.utf8))
        return digest.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    private static func allocateFreeLoopbackPort() -> Int? {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { return nil }

        var out = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &out) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        guard ok == 0 else { return nil }
        return Int(UInt16(bigEndian: out.sin_port))
    }
}
