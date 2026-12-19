// The hermetic arm64 toolchain Violet Agent builds VioletOS with (clang/lld/llvm-ar/rustc/cargo/python3, a prebuilt
// musl sysroot, a .tbd macOS SDK and an offline cargo-home; companion/mac/scripts/bundle_toolchain.py lays it out):
// discovery, manifest validation, verification, atomic SHA-256-checked installs and the build environment every
// build process gets. Also the writable OS workspace (edit + rebuild one apps/open component) and the user-app
// studio (create, edit and build a workspace Rust app) the Studio UI drives.
// Pure Foundation + CryptoKit + Darwin so standalone host tests compile it directly (no AppKit/SwiftUI); the app
// wires `HermeticToolchain.shared` to AppDelegate in HermeticToolchainApp.swift.
import CryptoKit
import Darwin
import Foundation

// MARK: - Context, manifest, errors

/// Everything discovery needs from the running app, injected so host tests can point it at temp directories.
struct HermeticToolchainContext {
    var environment: [String: String]
    /// The running .app (`Contents/Helpers/toolchain` lives inside it).
    var bundleURL: URL?
    /// The Application Support directory (`toolchain/active`, `os-workspace`, `studio-workspace`).
    var support: URL
    /// The VioletOS checkout or bundled runtime the app runs its tools from.
    var repo: URL?
    var hasLocalCheckout: Bool
    /// Read-only stock sources (`Contents/Resources/violet-runtime`) the OS workspace is cloned from and reset to.
    var stockRuntime: URL?
    /// The warmed agent-workspace template the studio workspace is cloned from.
    var workspaceTemplate: URL?
    /// Xcode / Command Line Tools SDKs; when none exists the hermetic .tbd SDK becomes SDKROOT.
    var hostSDKPaths: [String] = HermeticToolchainContext.defaultHostSDKPaths

    static let defaultHostSDKPaths = [
        "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk",
        "/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk",
        "/Applications/Xcode-beta.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk",
    ]

    /// A context from the process alone (no AppDelegate): used by tools and as a fallback.
    static func process(environment: [String: String] = ProcessInfo.processInfo.environment) -> HermeticToolchainContext {
        let fm = FileManager.default
        let support: URL
        if let raw = environment["VIOLET_AGENT_SUPPORT_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            support = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Violet Agent", isDirectory: true)
        }
        let repo = environment["VIOLET_REPO"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
        let stock = Bundle.main.resourceURL?.appendingPathComponent("violet-runtime", isDirectory: true)
        return HermeticToolchainContext(environment: environment, bundleURL: Bundle.main.bundleURL, support: support,
                                        repo: repo, hasLocalCheckout: repo != nil,
                                        stockRuntime: stock.flatMap { fm.fileExists(atPath: $0.path) ? $0 : nil },
                                        workspaceTemplate: nil)
    }
}

enum HermeticToolchainError: Error, LocalizedError, Equatable {
    case invalidManifest(String)
    case notInstalled
    case verificationFailed([String])
    case checksumMismatch(expected: String, actual: String)
    case downloadFailed(String)
    case extractionFailed(String)
    case lockFailed(String)
    case invalidPath(String)
    case unavailable(String)
    case io(String)

    var errorDescription: String? {
        switch self {
        case .invalidManifest(let why): return "Toolchain manifest.json is invalid: \(why)"
        case .notInstalled: return "No hermetic VioletOS toolchain is installed."
        case .verificationFailed(let missing): return "Toolchain is incomplete: missing \(missing.joined(separator: ", "))"
        case .checksumMismatch(let expected, let actual):
            return "Toolchain archive SHA-256 mismatch (expected \(expected.prefix(12))…, got \(actual.prefix(12))…)."
        case .downloadFailed(let why): return "Toolchain download failed: \(why)"
        case .extractionFailed(let why): return "Toolchain archive could not be extracted: \(why)"
        case .lockFailed(let why): return "Could not lock the toolchain directory: \(why)"
        case .invalidPath(let why): return why
        case .unavailable(let why): return why
        case .io(let why): return why
        }
    }
}

/// `manifest.json` at the toolchain root. Accepts the bundler's snake_case keys and camelCase.
struct HermeticToolchainManifest: Equatable {
    static let supportedSchemaVersion = 1
    static let requiredArch = "arm64"

    let schemaVersion: Int
    let arch: String
    let rustVersion: String
    let llvmVersion: String
    let pythonVersion: String
    let muslVersion: String
    /// tool name -> path relative to the toolchain root (e.g. "clang": "bin/clang")
    let tools: [String: String]
    /// data locations relative to the root (musl_sysroot_aarch64, sdk, cargo_home, ...)
    let paths: [String: String]
    let sha256: [String: String]

    static func load(from url: URL) throws -> HermeticToolchainManifest {
        guard let data = try? Data(contentsOf: url) else {
            throw HermeticToolchainError.invalidManifest("missing \(url.lastPathComponent)")
        }
        return try parse(data)
    }

    static func parse(_ data: Data) throws -> HermeticToolchainManifest {
        guard let object = try? JSONSerialization.jsonObject(with: data), let json = object as? [String: Any] else {
            throw HermeticToolchainError.invalidManifest("not a JSON object")
        }
        func value(_ camel: String, _ snake: String) -> Any? { json[camel] ?? json[snake] }
        func text(_ camel: String, _ snake: String) throws -> String {
            guard let s = value(camel, snake) as? String, !s.trimmingCharacters(in: .whitespaces).isEmpty else {
                throw HermeticToolchainError.invalidManifest("missing \(snake)")
            }
            return s
        }
        guard let number = value("schemaVersion", "schema_version") as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue == Double(number.intValue) else {
            throw HermeticToolchainError.invalidManifest("missing schema_version")
        }
        guard number.intValue == supportedSchemaVersion else {
            throw HermeticToolchainError.invalidManifest("unsupported schema_version \(number.intValue)")
        }
        let arch = try text("arch", "arch")
        guard arch == requiredArch else { throw HermeticToolchainError.invalidManifest("arch \(arch) is not \(requiredArch)") }
        guard let rawTools = json["tools"] as? [String: Any] else {
            throw HermeticToolchainError.invalidManifest("missing tools dictionary")
        }
        var tools: [String: String] = [:]
        for (name, raw) in rawTools {
            guard let rel = raw as? String, isSafeRelativePath(rel) else {
                throw HermeticToolchainError.invalidManifest("tool \(name) has an unsafe path")
            }
            tools[name] = rel
        }
        var paths: [String: String] = [:]
        for (name, raw) in (json["paths"] as? [String: Any]) ?? [:] {
            if let rel = raw as? String, isSafeRelativePath(rel) || rel == "." { paths[name] = rel }
        }
        var sums: [String: String] = [:]
        for (name, raw) in (json["sha256"] as? [String: Any]) ?? [:] {
            if let hex = raw as? String { sums[name] = hex.lowercased() }
        }
        return HermeticToolchainManifest(schemaVersion: number.intValue, arch: arch,
                                         rustVersion: try text("rustVersion", "rust_version"),
                                         llvmVersion: try text("llvmVersion", "llvm_version"),
                                         pythonVersion: try text("pythonVersion", "python_version"),
                                         muslVersion: try text("muslVersion", "musl_version"),
                                         tools: tools, paths: paths, sha256: sums)
    }

    /// "Rust 1.91.1 + Clang 19 + musl 1.2.5"
    var summary: String {
        let clangMajor = llvmVersion.split(separator: ".").first.map(String.init) ?? llvmVersion
        return "Rust \(rustVersion) + Clang \(clangMajor) + musl \(muslVersion)"
    }

    static func isSafeRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\0") else { return false }
        return !path.split(separator: "/").contains("..")
    }
}

enum HermeticToolchainSource: String, Equatable {
    case environment = "VIOLET_TOOLCHAIN_DIR"
    case appBundle = "app bundle"
    case support = "Application Support"
    case repoStaged = "checkout build/toolchain/staged"
}

/// A discovered toolchain: its root, where it came from, and its validated manifest.
struct HermeticToolchainRoot: Equatable {
    let url: URL
    let source: HermeticToolchainSource
    let manifest: HermeticToolchainManifest

    func path(_ tool: String) -> URL {
        if let rel = manifest.tools[tool] { return url.appendingPathComponent(rel) }
        return url.appendingPathComponent("bin/\(tool)")
    }

    func executable(_ tool: String) -> String? {
        let p = path(tool).path
        return FileManager.default.isExecutableFile(atPath: p) ? p : nil
    }

    /// A data location (manifest "paths" key, else the canonical layout). Joined, never realpath()ed: in the app,
    /// data reached through Contents/Helpers/toolchain symlinks into Contents/Resources/toolchain.
    func data(_ key: String, default rel: String) -> URL {
        url.appendingPathComponent(manifest.paths[key] ?? rel)
    }

    var muslSysroot: URL { data("musl_sysroot_aarch64", default: "sysroot/aarch64-unknown-linux-musl") }
    var sdk: URL { data("sdk", default: HermeticToolchain.tbdSDK) }
    var cargoHome: URL { data("cargo_home", default: HermeticToolchain.cargoHome) }
}

struct HermeticToolchainVerification: Equatable {
    let root: URL?
    let missing: [String]
    var ok: Bool { root != nil && missing.isEmpty }
}

/// The result of one build (an OS component or a user app): the program, how long it took, and what it printed.
struct HermeticBuildResult: Equatable {
    let ok: Bool
    let path: String?
    let title: String?
    let seconds: Double
    let output: String

    var tail: String {
        let lines = output.split(separator: "\n", omittingEmptySubsequences: false)
        return lines.suffix(24).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Toolchain

final class HermeticToolchain {
    static let requiredExecutables = ["clang", "ld.lld", "llvm-ar", "llvm-objcopy", "rustc", "cargo", "python3", "host-cc"]
    static let muslLibc = "sysroot/aarch64-unknown-linux-musl/lib/libc.a"
    static let tbdSystem = "sdk/macosx-tbd/usr/lib/libSystem.B.tbd"
    static let cargoHome = "cargo-home"
    static let tbdSDK = "sdk/macosx-tbd"

    private static let contextLock = NSLock()
    private static var sharedContextProvider: () -> HermeticToolchainContext = {
        HermeticToolchainContext.process()
    }

    /// The process-wide toolchain instance; HostModel configures its context at app startup.
    static let shared = HermeticToolchain(context: {
        contextLock.lock()
        let fn = sharedContextProvider
        contextLock.unlock()
        return fn()
    })

    static func configureSharedContext(_ provider: @escaping () -> HermeticToolchainContext) {
        contextLock.lock()
        sharedContextProvider = provider
        contextLock.unlock()
    }

    private let provider: () -> HermeticToolchainContext

    init(context: @escaping () -> HermeticToolchainContext) {
        self.provider = context
    }

    convenience init(fixed context: HermeticToolchainContext) {
        self.init(context: { context })
    }

    var context: HermeticToolchainContext { provider() }

    // MARK: discovery

    /// Candidate roots in priority order: VIOLET_TOOLCHAIN_DIR, the app's Helpers, Application Support, the checkout.
    func candidates(support overrideSupport: URL? = nil) -> [(url: URL, source: HermeticToolchainSource)] {
        let ctx = context
        var out: [(URL, HermeticToolchainSource)] = []
        if let raw = ctx.environment["VIOLET_TOOLCHAIN_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            out.append((URL(fileURLWithPath: (raw as NSString).expandingTildeInPath, isDirectory: true), .environment))
        }
        if let bundle = ctx.bundleURL {
            out.append((bundle.appendingPathComponent("Contents/Helpers/toolchain", isDirectory: true), .appBundle))
        }
        out.append(((overrideSupport ?? ctx.support).appendingPathComponent("toolchain/active", isDirectory: true), .support))
        if ctx.hasLocalCheckout, let repo = ctx.repo {
            out.append((repo.appendingPathComponent("build/toolchain/staged", isDirectory: true), .repoStaged))
        }
        return out
    }

    /// The first candidate whose manifest.json is valid (unless VIOLET_HERMETIC_TOOLCHAIN=0).
    func discover(support: URL? = nil) -> HermeticToolchainRoot? {
        guard context.environment["VIOLET_HERMETIC_TOOLCHAIN"] != "0" else { return nil }
        for (url, source) in candidates(support: support) {
            let manifestURL = url.appendingPathComponent("manifest.json")
            guard FileManager.default.fileExists(atPath: manifestURL.path),
                  let manifest = try? HermeticToolchainManifest.load(from: manifestURL) else { continue }
            return HermeticToolchainRoot(url: url.standardizedFileURL, source: source, manifest: manifest)
        }
        return nil
    }

    var root: URL? { discover()?.url }
    var isAvailable: Bool { discover() != nil }

    func executable(_ tool: String) -> String? { discover()?.executable(tool) }
    var pythonExecutable: String? { executable("python3") }
    var cargoExecutable: String? { executable("cargo") }
    var rustcExecutable: String? { executable("rustc") }

    /// "Hermetic · Rust 1.91.1 + Clang 19 + musl 1.2.5", or the host fallback.
    var statusLine: String {
        guard let tc = discover() else { return "Host tools (no hermetic toolchain installed)" }
        return "Hermetic · \(tc.manifest.summary)"
    }

    // MARK: verification

    func verify(root explicit: URL? = nil) -> HermeticToolchainVerification {
        let found: HermeticToolchainRoot?
        if let explicit {
            found = (try? HermeticToolchainManifest.load(from: explicit.appendingPathComponent("manifest.json")))
                .map { HermeticToolchainRoot(url: explicit, source: .environment, manifest: $0) }
            if found == nil { return HermeticToolchainVerification(root: explicit, missing: ["manifest.json"]) }
        } else {
            found = discover()
        }
        guard let tc = found else { return HermeticToolchainVerification(root: nil, missing: ["toolchain"]) }
        return HermeticToolchainVerification(root: tc.url, missing: Self.missingParts(tc))
    }

    static func missingParts(_ tc: HermeticToolchainRoot) -> [String] {
        let fm = FileManager.default
        var missing: [String] = []
        for tool in requiredExecutables where tc.executable(tool) == nil {
            missing.append(tc.manifest.tools[tool] ?? "bin/\(tool)")
        }
        var isDir: ObjCBool = false
        let files = [(tc.muslSysroot.appendingPathComponent("lib/libc.a"), muslLibc),
                     (tc.sdk.appendingPathComponent("usr/lib/libSystem.B.tbd"), tbdSystem)]
        for (url, label) in files {
            if !fm.fileExists(atPath: url.path, isDirectory: &isDir) || isDir.boolValue { missing.append(label) }
        }
        if !fm.fileExists(atPath: tc.cargoHome.path, isDirectory: &isDir) || !isDir.boolValue {
            missing.append(cargoHome + "/")
        }
        return missing
    }

    // MARK: build environment

    var hostSDKAvailable: Bool {
        hostSDKAvailable(for: context.environment)
    }

    func hostSDKAvailable(for env: [String: String]) -> Bool {
        if let sdk = env["SDKROOT"], !sdk.isEmpty, !sdk.contains("macosx-tbd"),
           FileManager.default.fileExists(atPath: sdk) {
            return true
        }
        return context.hostSDKPaths.contains { FileManager.default.fileExists(atPath: $0) }
    }

    /// `base` with the hermetic toolchain injected (unchanged when none is installed): RUSTC/CARGO/python, the musl
    /// cross C compiler, archiver and linker, the macOS host linker, the .tbd SDK when no Xcode SDK exists, and
    /// `<tc>/bin` first on PATH.
    func buildEnvironment(base: [String: String] = ProcessInfo.processInfo.environment,
                          workspace: URL? = nil, support: URL? = nil) -> [String: String] {
        var env = base
        let ctx = context
        guard let tc = discover(support: support) else { return env }
        // Never write __pycache__ into sealed app bundles or staged toolchains on startup.
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        if let support, (env["VIOLET_AGENT_SUPPORT_DIR"] ?? "").isEmpty {
            env["VIOLET_AGENT_SUPPORT_DIR"] = support.path
        }
        if !ctx.hasLocalCheckout, (env["VIOLET_CAS_DIR"] ?? "").isEmpty {
            env["VIOLET_CAS_DIR"] = (support ?? ctx.support).appendingPathComponent("build-cas", isDirectory: true).path
        }
        let root = tc.url.path
        env["VIOLET_TOOLCHAIN_DIR"] = root
        if let rustc = tc.executable("rustc") {
            env["VIOLET_HOST_RUSTC"] = rustc
            env["RUSTC"] = rustc
        }
        if let cargo = tc.executable("cargo") { env["CARGO"] = cargo }
        if let python = tc.executable("python3") { env["VIOLET_HOST_PYTHON"] = python }
        env["CC_aarch64_unknown_linux_musl"] = tc.path("clang").path
        env["AR_aarch64_unknown_linux_musl"] = tc.path("llvm-ar").path
        env["CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_LINKER"] = tc.path("ld.lld").path
        let hostCC = tc.path("host-cc").path
        if (env["CARGO_TARGET_AARCH64_APPLE_DARWIN_LINKER"] ?? "").isEmpty {
            env["CARGO_TARGET_AARCH64_APPLE_DARWIN_LINKER"] = hostCC
        }
        let sdk = tc.sdk.path
        env["VIOLET_TOOLCHAIN_SDK"] = sdk
        if !hostSDKAvailable(for: env) {
            // No Xcode / CLT: the host side (build scripts, proc-macros, Mac previews) links against the .tbd stubs.
            if (env["SDKROOT"] ?? "").isEmpty { env["SDKROOT"] = sdk }
            if (env["CC_aarch64_apple_darwin"] ?? "").isEmpty { env["CC_aarch64_apple_darwin"] = hostCC }
            if (env["AR_aarch64_apple_darwin"] ?? "").isEmpty { env["AR_aarch64_apple_darwin"] = tc.path("llvm-ar").path }
        }
        let bin = tc.url.appendingPathComponent("bin").path
        let existing = (env["PATH"] ?? "").split(separator: ":").map(String.init).filter { !$0.isEmpty && $0 != bin }
        env["PATH"] = ([bin] + (existing.isEmpty ? ["/usr/bin", "/bin", "/usr/sbin", "/sbin"] : existing)).joined(separator: ":")
        if let workspace, (env["VIOLET_AGENT_WORKSPACE"] ?? "").isEmpty {
            env["VIOLET_AGENT_WORKSPACE"] = workspace.path
        }
        return env
    }

    /// Only the variables `buildEnvironment` adds or changes, for APIs that merge overrides over their own env.
    func environmentOverrides(base: [String: String] = ProcessInfo.processInfo.environment,
                              workspace: URL? = nil) -> [String: String] {
        buildEnvironment(base: base, workspace: workspace).filter { base[$0.key] != $0.value }
    }

    /// A Python new enough for the build tools: the toolchain's own, then the checkout venv, uv's, Homebrew's, system.
    func python(fallbackRepo: URL? = nil) -> String? {
        if let hermetic = pythonExecutable { return hermetic }
        let home = NSHomeDirectory()
        let candidates: [String?] = [(fallbackRepo ?? context.repo).map { $0.appendingPathComponent("build/sel4/venv/bin/python3").path },
                                     home + "/.local/bin/python3.12", home + "/.local/bin/python3.13",
                                     "/opt/homebrew/bin/python3.12", "/opt/homebrew/bin/python3",
                                     "/usr/local/bin/python3", "/usr/bin/python3"]
        return candidates.compactMap { $0 }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    // MARK: install

    /// Installs a toolchain archive (.tar.xz / .tar.zst / .tar.gz; local file:// or https://) into
    /// `<support>/toolchain/active`: under an exclusive flock on `toolchain/.lock` it downloads, checks the SHA-256,
    /// extracts into `.staging-<uuid>`, validates and verifies, then swaps it in atomically. Any failure leaves the
    /// previous toolchain untouched and no staging directories behind.
    @discardableResult
    func installToolchain(fromArchiveURL archive: URL, toSupport support: URL? = nil,
                          expectedSHA256: String?) throws -> HermeticToolchainRoot {
        let fm = FileManager.default
        let dir = (support ?? context.support).appendingPathComponent("toolchain", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let lockPath = dir.appendingPathComponent(".lock").path
        let fd = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw HermeticToolchainError.lockFailed(String(cString: strerror(errno))) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw HermeticToolchainError.lockFailed(String(cString: strerror(errno))) }
        defer { flock(fd, LOCK_UN) }

        // Leftovers from an install that crashed are never resumed.
        for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
        where name.hasPrefix(".staging-") || name.hasPrefix(".download-") || name.hasPrefix(".previous-") {
            try? fm.removeItem(at: dir.appendingPathComponent(name))
        }

        let token = UUID().uuidString
        var local = archive
        var downloaded: URL?
        defer { if let downloaded { try? fm.removeItem(at: downloaded) } }
        if !archive.isFileURL {
            guard archive.scheme == "https" else { throw HermeticToolchainError.downloadFailed("only https:// URLs are allowed") }
            let dest = dir.appendingPathComponent(".download-\(token)")
            downloaded = dest
            let r = HermeticProcess.run("/usr/bin/curl", ["-fsSL", "--retry", "3", "-o", dest.path, archive.absoluteString])
            guard r.status == 0, fm.fileExists(atPath: dest.path) else {
                throw HermeticToolchainError.downloadFailed(r.output.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            local = dest
        }
        guard fm.fileExists(atPath: local.path) else { throw HermeticToolchainError.downloadFailed("no archive at \(local.path)") }

        if let expected = expectedSHA256?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !expected.isEmpty {
            let actual = try Self.sha256Hex(of: local)
            guard actual == expected else { throw HermeticToolchainError.checksumMismatch(expected: expected, actual: actual) }
        }

        let staging = dir.appendingPathComponent(".staging-\(token)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        let x = HermeticProcess.run("/usr/bin/tar", ["-xf", local.path, "-C", staging.path])
        guard x.status == 0 else { throw HermeticToolchainError.extractionFailed(x.output.trimmingCharacters(in: .whitespacesAndNewlines)) }

        // The archive holds the root itself or one top-level folder containing it.
        var newRoot = staging
        if !fm.fileExists(atPath: staging.appendingPathComponent("manifest.json").path) {
            let entries = ((try? fm.contentsOfDirectory(atPath: staging.path)) ?? []).filter { !$0.hasPrefix(".") }
            if entries.count == 1, fm.fileExists(atPath: staging.appendingPathComponent(entries[0]).appendingPathComponent("manifest.json").path) {
                newRoot = staging.appendingPathComponent(entries[0], isDirectory: true)
            }
        }
        let manifest = try HermeticToolchainManifest.load(from: newRoot.appendingPathComponent("manifest.json"))
        let missing = Self.missingParts(HermeticToolchainRoot(url: newRoot, source: .support, manifest: manifest))
        guard missing.isEmpty else { throw HermeticToolchainError.verificationFailed(missing) }

        let active = dir.appendingPathComponent("active", isDirectory: true)
        if fm.fileExists(atPath: active.path) {
            // One atomic swap: readers see the old toolchain or the new one, never neither.
            if renamex_np(newRoot.path, active.path, UInt32(RENAME_SWAP)) == 0 {
                try? fm.removeItem(at: newRoot)
            } else if errno == ENOTSUP {
                let previous = dir.appendingPathComponent(".previous-\(token)", isDirectory: true)
                guard rename(active.path, previous.path) == 0 else {
                    throw HermeticToolchainError.io("Could not stage previous toolchain: \(String(cString: strerror(errno)))")
                }
                if rename(newRoot.path, active.path) != 0 {
                    let err = errno
                    _ = rename(previous.path, active.path)
                    throw HermeticToolchainError.io("Could not install the new toolchain: \(String(cString: strerror(err)))")
                }
                try? fm.removeItem(at: previous)
            } else {
                throw HermeticToolchainError.io("Could not swap in the new toolchain: \(String(cString: strerror(errno)))")
            }
        } else {
            guard rename(newRoot.path, active.path) == 0 else {
                throw HermeticToolchainError.io("Could not install the toolchain: \(String(cString: strerror(errno)))")
            }
        }
        if let sum = try? Self.sha256Hex(of: local) {
            try? (sum + "\n").write(to: dir.appendingPathComponent("active.sha256"), atomically: true, encoding: .utf8)
        }
        return HermeticToolchainRoot(url: active.standardizedFileURL, source: .support, manifest: manifest)
    }

    static func sha256Hex(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Processes

enum HermeticProcess {
    struct Result { let status: Int32; let output: String; let seconds: Double }

    /// Runs to completion with stdout+stderr captured together (read before waiting, so a chatty build never blocks).
    static func run(_ executable: String, _ arguments: [String], cwd: URL? = nil,
                    environment: [String: String]? = nil) -> Result {
        let started = Date()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = arguments
        if let cwd { p.currentDirectoryURL = cwd }
        if let environment { p.environment = environment }
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch {
            return Result(status: -1, output: error.localizedDescription, seconds: 0)
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return Result(status: p.terminationStatus, output: String(decoding: data, as: UTF8.self),
                      seconds: Date().timeIntervalSince(started))
    }

    /// The last line of `output` that is a JSON object (the build tools end with one).
    static func lastJSON(_ output: String) -> [String: Any]? {
        for line in output.split(separator: "\n").reversed() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            return json
        }
        return nil
    }

    static func buildResult(_ r: Result) -> HermeticBuildResult {
        let json = lastJSON(r.output)
        let ok = r.status == 0 && json?["ok"] as? Bool == true
        let seconds = (json?["seconds"] as? Double) ?? (json?["seconds"] as? NSNumber)?.doubleValue ?? r.seconds
        return HermeticBuildResult(ok: ok, path: ok ? json?["path"] as? String : nil, title: json?["title"] as? String,
                                   seconds: ok ? seconds : r.seconds, output: r.output)
    }

    /// An APFS clone (`cp -Rc`) of a directory, falling back to a plain copy on other volumes; owner-writable after.
    /// A symlinked source (the app's Helpers -> Resources data links) is followed at the top level only (-H).
    static func cloneTree(_ source: URL, to dest: URL) throws {
        let fm = FileManager.default
        if HermeticProcess.run("/bin/cp", ["-RHc", source.path, dest.path]).status != 0 {
            try? fm.removeItem(at: dest)
            try fm.copyItem(at: source.resolvingSymlinksInPath(), to: dest)
        }
        _ = HermeticProcess.run("/bin/chmod", ["-R", "u+w", dest.path])
    }
}

// MARK: - Writable OS workspace

private struct OSStockRuntimeManifest: Equatable {
    static let fileName = ".violet-runtime-manifest.json"
    static let supportedSchemaVersion = 1

    let runtimeSHA256: String
    let files: [String: String]

    static func computeDigest(for files: [String: String]) -> String {
        var hasher = SHA256()
        for rel in files.keys.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
            if let sum = files[rel] {
                hasher.update(data: Data("F:\(rel):\(sum)\n".utf8))
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func loadOrCompute(at stockRoot: URL) throws -> OSStockRuntimeManifest {
        let manifestURL = stockRoot.appendingPathComponent(fileName)
        if let data = try? Data(contentsOf: manifestURL),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let schema = (json["schema_version"] as? Int) ?? (json["schema_version"] as? NSNumber)?.intValue,
           schema == supportedSchemaVersion,
           let runtimeSHA = json["runtime_sha256"] as? String, !runtimeSHA.isEmpty,
           let rawFiles = json["files"] as? [String: String] {
            return OSStockRuntimeManifest(runtimeSHA256: runtimeSHA, files: rawFiles)
        }
        let files = try EmulatorOSWorkspace.scanWorkspaceFiles(in: stockRoot, skipBuildArtifacts: false)
        return OSStockRuntimeManifest(runtimeSHA256: computeDigest(for: files), files: files)
    }
}

private struct OSWorkspaceState: Codable, Equatable {
    static let fileName = ".os-workspace-state.json"
    static let supportedSchemaVersion = 1

    let schemaVersion: Int
    let stockDigest: String
    let cargoHomeStamp: String?
    let files: [String: String]

    static func load(from root: URL) -> OSWorkspaceState? {
        let url = root.appendingPathComponent(fileName)
        guard let data = try? Data(contentsOf: url),
              let state = try? JSONDecoder().decode(OSWorkspaceState.self, from: data),
              state.schemaVersion == supportedSchemaVersion,
              !state.stockDigest.isEmpty else {
            return nil
        }
        return state
    }

    func save(to root: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self) + Data("\n".utf8)
        try data.write(to: root.appendingPathComponent(Self.fileName), options: .atomic)
    }
}

/// The OS sources the Studio edits and rebuilds: the checkout itself when the app runs from one, otherwise
/// `<support>/os-workspace`, an APFS clone of the bundled `violet-runtime` plus the toolchain's cargo-home.
struct EmulatorOSWorkspace {
    private static let workspaceLock = NSRecursiveLock()
    let toolchain: HermeticToolchain

    private static let sharedSourcePrefixes = [
        "apps/lib/",
        "apps/shield-demo/",
        "tools/",
        "companion/",
        "image/",
        "targets/",
        "docs/",
    ]
    private static let sharedRootFiles: Set<String> = [
        "apps/Cargo.toml",
        "apps/Cargo.lock",
        "build/violet-font.bin",
    ]

    var context: HermeticToolchainContext { toolchain.context }
    var isCheckout: Bool { context.hasLocalCheckout && context.repo != nil }

    var root: URL {
        if isCheckout, let repo = context.repo { return repo }
        return context.support.appendingPathComponent("os-workspace", isDirectory: true)
    }

    /// Pristine sources: the bundled runtime (or, without one, the non-checkout runtime the app runs from).
    var stockRoot: URL? {
        let fm = FileManager.default
        let candidates = [context.stockRuntime, isCheckout ? nil : context.repo].compactMap { $0 }
        return candidates.first { fm.fileExists(atPath: $0.appendingPathComponent("apps/open").path) }
    }

    var isSeeded: Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: root.appendingPathComponent("apps/open").path)
            && fm.fileExists(atPath: root.appendingPathComponent("tools/violet_emu.py").path)
    }

    /// Whether this Mac can edit OS components at all (a checkout, a seeded workspace, or sources to seed one from).
    var canModify: Bool { isCheckout || isSeeded || stockRoot != nil }

    /// Ensures `<support>/os-workspace` is seeded and synced with the active stock runtime (no-op in a checkout,
    /// untouched when `stockRoot == nil` and already seeded). Idempotent and safe under concurrent callers.
    @discardableResult
    func ensureSeeded() throws -> URL {

        if isCheckout { return root }
        return try withWorkspaceLock {
            let tc = toolchain.discover()
            if !isSeeded {
                guard let stock = stockRoot else {
                    throw HermeticToolchainError.unavailable("This Violet Agent doesn't include the VioletOS sources needed to rebuild OS components.")
                }
                let stockManifest = try OSStockRuntimeManifest.loadOrCompute(at: stock)
                try stageFreshWorkspaceLocked(stock: stock, stockManifest: stockManifest, tc: tc, previousURL: nil)
                return root
            }
            if let stock = stockRoot {
                let stockManifest = try OSStockRuntimeManifest.loadOrCompute(at: stock)
                _ = try syncSeededLocked(stock: stock, stockManifest: stockManifest, tc: tc)
            } else {
                try ensureCargoHomeIfMissingLocked(tc: tc, in: root)
            }
            return root
        }
    }

    /// Refreshes an already-seeded `<support>/os-workspace` against `stockRoot` without lazily seeding one if absent.
    @discardableResult
    func syncIfSeeded() throws -> Bool {
        guard !isCheckout, isSeeded, let stock = stockRoot else { return false }
        return try withWorkspaceLock {
            guard !isCheckout, isSeeded else { return false }
            let tc = toolchain.discover()
            let stockManifest = try OSStockRuntimeManifest.loadOrCompute(at: stock)
            return try syncSeededLocked(stock: stock, stockManifest: stockManifest, tc: tc)
        }
    }

    static func scanWorkspaceFiles(in base: URL, skipBuildArtifacts: Bool) throws -> [String: String] {
        let fm = FileManager.default
        let resolved = base.resolvingSymlinksInPath().standardizedFileURL
        let prefix = resolved.path == "/" ? "/" : resolved.path + "/"
        guard let en = fm.enumerator(
            at: resolved,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        ) else {
            return [:]
        }
        var out: [String: String] = [:]
        for case let url as URL in en {
            let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
            let isDir = vals?.isDirectory == true
            if vals?.isSymbolicLink == true {
                if isDir { en.skipDescendants() }
                continue
            }
            let full = url.standardizedFileURL.path
            guard full.hasPrefix(prefix) else { continue }
            let rel = String(full.dropFirst(prefix.count))
            let name = url.lastPathComponent
            if name == ".DS_Store" || name == ".git" || name == "__pycache__" {
                if isDir { en.skipDescendants() }
                continue
            }
            if rel == OSStockRuntimeManifest.fileName || rel == OSWorkspaceState.fileName || rel == ".os-workspace.lock" {
                continue
            }
            if skipBuildArtifacts && (rel == "build/cargo-home" || rel.hasPrefix("build/cargo-home/")
                || rel == "build/open-cargo" || rel.hasPrefix("build/open-cargo/") || name == "target") {
                if isDir { en.skipDescendants() }
                continue
            }
            guard vals?.isRegularFile == true else { continue }
            out[rel] = try HermeticToolchain.sha256Hex(of: url)
        }
        return out
    }

    private func withWorkspaceLock<T>(_ body: () throws -> T) throws -> T {
        Self.workspaceLock.lock()
        defer { Self.workspaceLock.unlock() }
        let fm = FileManager.default
        try fm.createDirectory(at: context.support, withIntermediateDirectories: true)
        let lockURL = context.support.appendingPathComponent(".os-workspace.lock")
        let fd = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        guard fd >= 0 else {
            throw HermeticToolchainError.lockFailed(String(cString: strerror(errno)))
        }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else {
            throw HermeticToolchainError.lockFailed(String(cString: strerror(errno)))
        }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }

    private func currentCargoHomeStamp(for tc: HermeticToolchainRoot?) -> String? {
        guard let tc else { return nil }
        let fm = FileManager.default
        let cargoHome = tc.cargoHome.resolvingSymlinksInPath().standardizedFileURL
        guard fm.fileExists(atPath: cargoHome.path) else { return nil }
        var hasher = SHA256()
        let tcManifest = tc.url.appendingPathComponent("manifest.json")
        if let data = try? Data(contentsOf: tcManifest) {
            hasher.update(data: Data("M:".utf8))
            hasher.update(data: data)
            hasher.update(data: Data("\n".utf8))
        }
        if let en = fm.enumerator(
            at: cargoHome,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        ) {
            let prefix = cargoHome.path == "/" ? "/" : cargoHome.path + "/"
            var entries: [(rel: String, url: URL, size: Int)] = []
            for case let url as URL in en {
                let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                guard vals?.isSymbolicLink != true, vals?.isRegularFile == true else { continue }
                let full = url.standardizedFileURL.path
                guard full.hasPrefix(prefix) else { continue }
                let rel = String(full.dropFirst(prefix.count))
                if rel.hasPrefix(".package-cache") || rel.hasSuffix("/.package-cache") || url.lastPathComponent == ".DS_Store" {
                    continue
                }
                entries.append((rel, url, vals?.fileSize ?? 0))
            }
            entries.sort { $0.rel.utf8.lexicographicallyPrecedes($1.rel.utf8) }
            for entry in entries {
                if entry.size <= 65_536, let sum = try? HermeticToolchain.sha256Hex(of: entry.url) {
                    hasher.update(data: Data("F:\(entry.rel):\(entry.size):\(sum)\n".utf8))
                } else {
                    hasher.update(data: Data("S:\(entry.rel):\(entry.size)\n".utf8))
                }
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func replaceDirectoryAtomically(staging: URL, destination: URL, previousURL: URL? = nil) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: destination.path) {
            guard rename(staging.path, destination.path) == 0 else {
                throw HermeticToolchainError.io("Could not install \(destination.lastPathComponent): \(String(cString: strerror(errno)))")
            }
            return
        }
        if previousURL == nil, renamex_np(staging.path, destination.path, UInt32(RENAME_SWAP)) == 0 {
            try? fm.removeItem(at: staging)
            return
        }
        let archive = previousURL ?? destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent)-prev-\(UUID().uuidString)", isDirectory: true)
        guard rename(destination.path, archive.path) == 0 else {
            throw HermeticToolchainError.io("Could not move previous \(destination.lastPathComponent): \(String(cString: strerror(errno)))")
        }
        if rename(staging.path, destination.path) != 0 {
            let err = errno
            _ = rename(archive.path, destination.path)
            throw HermeticToolchainError.io("Could not replace \(destination.lastPathComponent): \(String(cString: strerror(err)))")
        }
        if previousURL == nil {
            try? fm.removeItem(at: archive)
        }
    }

    private func installCargoHomeLocked(from tc: HermeticToolchainRoot?, into targetRoot: URL) throws {
        guard let tc else { return }
        let fm = FileManager.default
        let source = tc.cargoHome
        guard fm.fileExists(atPath: source.path) else { return }
        let cargoHome = targetRoot.appendingPathComponent("build/cargo-home", isDirectory: true)
        try fm.createDirectory(at: cargoHome.deletingLastPathComponent(), withIntermediateDirectories: true)
        let staging = cargoHome.deletingLastPathComponent()
            .appendingPathComponent(".cargo-home-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: staging) }
        // A clone, not a symlink: cargo writes its package-cache lock into CARGO_HOME, and the bundle is read-only.
        try HermeticProcess.cloneTree(source, to: staging)
        try replaceDirectoryAtomically(staging: staging, destination: cargoHome)
    }

    private func ensureCargoHomeIfMissingLocked(tc: HermeticToolchainRoot?, in targetRoot: URL) throws {
        let fm = FileManager.default
        let cargoHome = targetRoot.appendingPathComponent("build/cargo-home", isDirectory: true)
        guard !fm.fileExists(atPath: cargoHome.path) else { return }
        try installCargoHomeLocked(from: tc, into: targetRoot)
    }

    private func needsCargoHomeRefresh(in targetRoot: URL, tc: HermeticToolchainRoot?,
                                       currentStamp: String?, recordedStamp: String?) -> Bool {
        let fm = FileManager.default
        let cargoHome = targetRoot.appendingPathComponent("build/cargo-home", isDirectory: true)
        if let tc, fm.fileExists(atPath: tc.cargoHome.path) {
            if !fm.fileExists(atPath: cargoHome.path) { return true }
            return currentStamp != recordedStamp
        }
        return false
    }

    private func uniqueLegacyArchiveURL() -> URL {
        let fm = FileManager.default
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = fmt.string(from: Date())
        let base = context.support.appendingPathComponent("os-workspace-legacy-\(stamp)", isDirectory: true)
        if !fm.fileExists(atPath: base.path) { return base }
        return context.support.appendingPathComponent(
            "os-workspace-legacy-\(stamp)-\(UUID().uuidString.prefix(8).lowercased())",
            isDirectory: true
        )
    }

    private func stageFreshWorkspaceLocked(stock: URL, stockManifest: OSStockRuntimeManifest,
                                           tc: HermeticToolchainRoot?, previousURL: URL?) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: context.support, withIntermediateDirectories: true)
        let staging = context.support.appendingPathComponent(".os-workspace-staging-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: staging) }
        try HermeticProcess.cloneTree(stock, to: staging)
        try? fm.removeItem(at: staging.appendingPathComponent(OSStockRuntimeManifest.fileName))
        try installCargoHomeLocked(from: tc, into: staging)
        let state = OSWorkspaceState(
            schemaVersion: OSWorkspaceState.supportedSchemaVersion,
            stockDigest: stockManifest.runtimeSHA256,
            cargoHomeStamp: currentCargoHomeStamp(for: tc),
            files: stockManifest.files
        )
        try state.save(to: staging)
        try replaceDirectoryAtomically(staging: staging, destination: root, previousURL: previousURL)
    }

    private func copyStockFile(_ rel: String, from stockRoot: URL, to destRoot: URL) throws {
        guard HermeticToolchainManifest.isSafeRelativePath(rel) else { return }
        let fm = FileManager.default
        let src = stockRoot.appendingPathComponent(rel)
        let dst = destRoot.appendingPathComponent(rel)
        let parent = dst.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let attrs = try? fm.attributesOfItem(atPath: src.path)
        let posix = (attrs?[.posixPermissions] as? NSNumber)?.uint16Value ?? 0o644
        let writableMode = mode_t(posix | 0o200)
        let tmp = parent.appendingPathComponent(".\(dst.lastPathComponent).tmp-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp) }
        try fm.copyItem(at: src, to: tmp)
        _ = chmod(tmp.path, writableMode)
        guard rename(tmp.path, dst.path) == 0 else {
            throw HermeticToolchainError.io("Could not update \(rel): \(String(cString: strerror(errno)))")
        }
    }

    private func removeEmptyParentDirectories(startingAt dir: URL, stoppingAt root: URL) {
        let fm = FileManager.default
        let rootStd = root.resolvingSymlinksInPath().standardizedFileURL.path
        var cursor = dir.resolvingSymlinksInPath().standardizedFileURL
        while cursor.path != rootStd && cursor.path.hasPrefix(rootStd + "/") {
            let entries = (try? fm.contentsOfDirectory(atPath: cursor.path)) ?? []
            guard entries.allSatisfy({ $0 == ".DS_Store" }) else { break }
            if entries.contains(".DS_Store") {
                try? fm.removeItem(at: cursor.appendingPathComponent(".DS_Store"))
            }
            guard (try? fm.removeItem(at: cursor)) != nil else { break }
            cursor = cursor.deletingLastPathComponent()
        }
    }

    private func syncSeededLocked(stock: URL, stockManifest: OSStockRuntimeManifest, tc: HermeticToolchainRoot?) throws -> Bool {
        let fm = FileManager.default
        let cargoStamp = currentCargoHomeStamp(for: tc)
        guard let existingState = OSWorkspaceState.load(from: root) else {
            // Legacy pre-manifest os-workspace: baseline if byte-identical to stock, otherwise archive & re-seed cleanly.
            let localFiles = try Self.scanWorkspaceFiles(in: root, skipBuildArtifacts: true)
            if localFiles == stockManifest.files {
                if tc != nil {
                    try installCargoHomeLocked(from: tc, into: root)
                    try? fm.removeItem(at: cargoTargetDir)
                }
                let baseline = OSWorkspaceState(
                    schemaVersion: OSWorkspaceState.supportedSchemaVersion,
                    stockDigest: stockManifest.runtimeSHA256,
                    cargoHomeStamp: cargoStamp,
                    files: stockManifest.files
                )
                try baseline.save(to: root)
                return true
            }
            try stageFreshWorkspaceLocked(stock: stock, stockManifest: stockManifest, tc: tc, previousURL: uniqueLegacyArchiveURL())
            return true
        }

        if existingState.stockDigest == stockManifest.runtimeSHA256 {
            guard needsCargoHomeRefresh(in: root, tc: tc, currentStamp: cargoStamp, recordedStamp: existingState.cargoHomeStamp) else {
                return false
            }
            try installCargoHomeLocked(from: tc, into: root)
            try? fm.removeItem(at: cargoTargetDir)
            let updated = OSWorkspaceState(
                schemaVersion: OSWorkspaceState.supportedSchemaVersion,
                stockDigest: stockManifest.runtimeSHA256,
                cargoHomeStamp: cargoStamp,
                files: existingState.files
            )
            try updated.save(to: root)
            return true
        }

        let localFiles = try Self.scanWorkspaceFiles(in: root, skipBuildArtifacts: true)
        if localFiles == existingState.files {
            // Clean baselined workspace: atomic replace discards stale files & stale build/open-cargo together.
            try stageFreshWorkspaceLocked(stock: stock, stockManifest: stockManifest, tc: tc, previousURL: nil)
            return true
        }

        // User edits exist: 3-way sync preserves edits, updates unmodified files, adds new files, and deletes stale unmodified files.
        for rel in existingState.files.keys.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
            guard stockManifest.files[rel] == nil,
                  HermeticToolchainManifest.isSafeRelativePath(rel),
                  let baseHash = existingState.files[rel],
                  localFiles[rel] == baseHash else {
                continue
            }
            let target = root.appendingPathComponent(rel)
            try? fm.removeItem(at: target)
            removeEmptyParentDirectories(startingAt: target.deletingLastPathComponent(), stoppingAt: root)
        }

        for rel in stockManifest.files.keys.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
            guard HermeticToolchainManifest.isSafeRelativePath(rel),
                  let newStockHash = stockManifest.files[rel] else {
                continue
            }
            let localHash = localFiles[rel]
            let baseHash = existingState.files[rel]
            if localHash == newStockHash { continue }
            if localHash == nil {
                if baseHash == nil || baseHash != newStockHash {
                    try copyStockFile(rel, from: stock, to: root)
                }
            } else if let baseHash, localHash == baseHash {
                try copyStockFile(rel, from: stock, to: root)
            }
        }

        try? fm.removeItem(at: cargoTargetDir)
        if needsCargoHomeRefresh(in: root, tc: tc, currentStamp: cargoStamp, recordedStamp: existingState.cargoHomeStamp) {
            try installCargoHomeLocked(from: tc, into: root)
        }
        let updated = OSWorkspaceState(
            schemaVersion: OSWorkspaceState.supportedSchemaVersion,
            stockDigest: stockManifest.runtimeSHA256,
            cargoHomeStamp: cargoStamp,
            files: stockManifest.files
        )
        try updated.save(to: root)
        return true
    }

    private static func isSharedSourcePath(_ rel: String) -> Bool {
        sharedRootFiles.contains(rel) || sharedSourcePrefixes.contains { rel.hasPrefix($0) }
    }

    private func refreshSharedFilesLocked(stock: URL, stockManifest: OSStockRuntimeManifest) throws {
        let fm = FileManager.default
        let localFiles = try Self.scanWorkspaceFiles(in: root, skipBuildArtifacts: true)
        for rel in localFiles.keys.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) })
        where Self.isSharedSourcePath(rel) && stockManifest.files[rel] == nil {
            guard HermeticToolchainManifest.isSafeRelativePath(rel) else { continue }
            let target = root.appendingPathComponent(rel)
            try? fm.removeItem(at: target)
            removeEmptyParentDirectories(startingAt: target.deletingLastPathComponent(), stoppingAt: root)
        }
        for rel in stockManifest.files.keys.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) })
        where !rel.hasPrefix("apps/open/") {
            guard HermeticToolchainManifest.isSafeRelativePath(rel),
                  let newHash = stockManifest.files[rel] else {
                continue
            }
            if localFiles[rel] != newHash {
                try copyStockFile(rel, from: stock, to: root)
            }
        }
    }

    static func isValidComponent(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 32 && name.utf8.allSatisfy {
            ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) || $0 == 95 || $0 == 45
        }
    }

    /// Where reads browse from: the writable workspace once seeded (or in a checkout), otherwise stock.
    var browseRoot: URL? {
        if isCheckout || isSeeded { return root }
        return stockRoot
    }

    func componentURL(_ name: String, in base: URL? = nil) throws -> URL {
        guard Self.isValidComponent(name) else { throw HermeticToolchainError.invalidPath("Invalid OS component name '\(name)'.") }
        return (base ?? root).appendingPathComponent("apps/open/\(name)", isDirectory: true)
    }

    /// apps/open components that are Rust crates (src/main.rs), sorted.
    func components() -> [String] {
        guard let base = browseRoot else { return [] }
        let fm = FileManager.default
        let open = base.appendingPathComponent("apps/open", isDirectory: true)
        let names = (try? fm.contentsOfDirectory(atPath: open.path)) ?? []
        return names.filter { name in
            Self.isValidComponent(name) && fm.fileExists(atPath: open.appendingPathComponent("\(name)/src/main.rs").path)
        }.sorted()
    }

    /// The component's .rs files relative to its folder, src/main.rs first.
    func sourceFiles(component: String) -> [String] {
        guard let base = browseRoot, let dir = try? componentURL(component, in: base) else { return [] }
        let fm = FileManager.default
        guard let en = fm.enumerator(at: dir, includingPropertiesForKeys: [.isDirectoryKey]) else { return [] }
        var out: [String] = []
        let prefix = dir.standardizedFileURL.path + "/"
        for case let url as URL in en {
            let name = url.lastPathComponent
            if name == "target" || name.hasPrefix(".") || name == "build" {
                en.skipDescendants()
                continue
            }
            guard url.pathExtension == "rs" else { continue }
            let full = url.standardizedFileURL.path
            if full.hasPrefix(prefix) { out.append(String(full.dropFirst(prefix.count))) }
        }
        return out.sorted { a, b in
            if a == "src/main.rs" { return b != "src/main.rs" }
            if b == "src/main.rs" { return false }
            return a < b
        }
    }

    func fileURL(component: String, file: String, in base: URL? = nil) throws -> URL {
        let dir = try componentURL(component, in: base)
        guard HermeticToolchainManifest.isSafeRelativePath(file), file.hasSuffix(".rs") else {
            throw HermeticToolchainError.invalidPath("Only .rs files inside \(component) can be edited.")
        }
        let url = dir.appendingPathComponent(file).standardizedFileURL
        guard url.path.hasPrefix(dir.standardizedFileURL.path + "/") else {
            throw HermeticToolchainError.invalidPath("'\(file)' is outside \(component).")
        }
        return url
    }

    func read(component: String, file: String) throws -> String {
        guard let base = browseRoot else {
            throw HermeticToolchainError.unavailable("No VioletOS sources are available to read \(component)/\(file).")
        }
        let url = try fileURL(component: component, file: file, in: base)
        guard let data = try? Data(contentsOf: url) else { throw HermeticToolchainError.io("Could not read \(component)/\(file).") }
        return String(decoding: data, as: UTF8.self)
    }

    func write(component: String, file: String, contents: String) throws {
        Self.workspaceLock.lock()
        defer { Self.workspaceLock.unlock() }
        _ = try ensureSeeded()
        let url = try fileURL(component: component, file: file)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: url, options: .atomic)
    }

    /// Puts a component back to the stock sources (git HEAD in a checkout), refreshes shared files and cargo-home,
    /// clears stale `build/open-cargo` build outputs, and updates `.os-workspace-state.json`.
    func reset(component: String) throws {
        let fm = FileManager.default
        let dest = try componentURL(component)
        if isCheckout {
            let r = HermeticProcess.run("/usr/bin/git", ["-C", root.path, "checkout", "HEAD", "--", "apps/open/\(component)"])
            guard r.status == 0 else { throw HermeticToolchainError.io("git checkout failed: \(r.output.trimmingCharacters(in: .whitespacesAndNewlines))") }
            return
        }
        guard isSeeded else { return }
        guard let stock = stockRoot else {
            throw HermeticToolchainError.unavailable("No stock sources for \(component).")
        }
        let stockComp = stock.appendingPathComponent("apps/open/\(component)", isDirectory: true)
        guard fm.fileExists(atPath: stockComp.path) else {
            throw HermeticToolchainError.unavailable("No stock sources for \(component).")
        }
        try withWorkspaceLock {
            let tc = toolchain.discover()
            let stockManifest = try OSStockRuntimeManifest.loadOrCompute(at: stock)
            _ = try syncSeededLocked(stock: stock, stockManifest: stockManifest, tc: tc)
            try refreshSharedFilesLocked(stock: stock, stockManifest: stockManifest)

            let staging = dest.deletingLastPathComponent().appendingPathComponent(".\(component).reset-\(UUID().uuidString)", isDirectory: true)
            defer { try? fm.removeItem(at: staging) }
            try HermeticProcess.cloneTree(stockComp, to: staging)
            try replaceDirectoryAtomically(staging: staging, destination: dest)

            try installCargoHomeLocked(from: tc, into: root)
            try? fm.removeItem(at: cargoTargetDir)
            let newState = OSWorkspaceState(
                schemaVersion: OSWorkspaceState.supportedSchemaVersion,
                stockDigest: stockManifest.runtimeSHA256,
                cargoHomeStamp: currentCargoHomeStamp(for: tc),
                files: stockManifest.files
            )
            try newState.save(to: root)
        }
    }

    /// Restores a single `apps/open/<component>` in `<support>/os-workspace` back to `stockRoot`
    /// when running against a managed workspace (`!isCheckout`). Never touches a developer git checkout,
    /// and returns `false` cleanly if unseeded or if `<component>` has no bundled stock counterpart.
    @discardableResult
    func resetComponentToStockIfManaged(_ component: String) throws -> Bool {
        Self.workspaceLock.lock()
        defer { Self.workspaceLock.unlock() }

        guard !isCheckout, Self.isValidComponent(component) else { return false }
        let fm = FileManager.default
        let dest = try componentURL(component)
        guard fm.fileExists(atPath: root.path),
              isSeeded || fm.fileExists(atPath: dest.path) || fm.fileExists(atPath: root.appendingPathComponent("apps/open").path) else {
            return false
        }
        guard let stock = stockRoot?.appendingPathComponent("apps/open/\(component)", isDirectory: true),
              fm.fileExists(atPath: stock.path) else {
            return false
        }
        try Self.replaceDirectoryPreservingTargets(from: stock, to: dest)
        return true
    }

    /// Restores all stock-tracked source trees in `<support>/os-workspace` back to `stockRoot`
    /// while preserving build caches (`build/open-cargo/`, `build/cargo-home/`, `build/open-toolchain/`,
    /// `build/sel4/`, `target/`). Never modifies a local git checkout (`isCheckout == true`), and is a
    /// no-op when `<support>/os-workspace` has not been seeded yet.
    func resetToStock() throws {
        Self.workspaceLock.lock()
        defer { Self.workspaceLock.unlock() }

        guard !isCheckout else { return }
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path),
              isSeeded || fm.fileExists(atPath: root.appendingPathComponent("apps").path) else {
            return
        }
        guard let stock = stockRoot else {
            throw HermeticToolchainError.unavailable("No stock VioletOS sources are available to reset os-workspace.")
        }

        let (pairs, stockNames) = try managedSourcePairs(stock: stock)
        for pair in pairs {
            if pair.isDir {
                try Self.replaceDirectoryPreservingTargets(from: pair.stock, to: pair.dest)
            } else {
                try Self.replaceFileAtomically(from: pair.stock, to: pair.dest)
            }
        }
        for item in unexpectedTopLevelItems(excluding: stockNames) {
            try? fm.removeItem(at: item)
        }
    }

    /// Returns `true` when `<support>/os-workspace` is a seeded managed workspace whose tracked sources
    /// differ from `stockRoot` (modified, missing, or extra files outside build caches).
    func hasDirtyManagedSources() -> Bool {
        Self.workspaceLock.lock()
        defer { Self.workspaceLock.unlock() }

        guard !isCheckout else { return false }
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path),
              isSeeded || fm.fileExists(atPath: root.appendingPathComponent("apps").path),
              let stock = stockRoot,
              let (pairs, stockNames) = try? managedSourcePairs(stock: stock) else {
            return false
        }
        if pairs.contains(where: { Self.nodesDiffer(stock: $0.stock, workspace: $0.dest) }) {
            return true
        }
        return !unexpectedTopLevelItems(excluding: stockNames).isEmpty
    }

    /// Expands `stockRoot` entries into `(stock, workspaceDest, isDir)` pairs while keeping
    /// non-stock `build/` caches (`open-cargo/`, `cargo-home/`, `open-toolchain/`, `sel4/`) intact.
    private func managedSourcePairs(stock: URL) throws -> (pairs: [(stock: URL, dest: URL, isDir: Bool)], stockTopLevelNames: Set<String>) {
        let fm = FileManager.default
        let stockEntries = try fm.contentsOfDirectory(
            at: stock,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
        )
        var pairs: [(stock: URL, dest: URL, isDir: Bool)] = []
        var stockNames = Set<String>()
        for stockItem in stockEntries {
            let name = stockItem.lastPathComponent
            if name == ".DS_Store" { continue }
            stockNames.insert(name)
            let isDir = (try? stockItem.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if name == "build", isDir {
                let destBuild = root.appendingPathComponent("build", isDirectory: true)
                let buildItems = (try? fm.contentsOfDirectory(at: stockItem, includingPropertiesForKeys: [.isDirectoryKey], options: [])) ?? []
                for bItem in buildItems {
                    let bName = bItem.lastPathComponent
                    if bName == ".DS_Store" { continue }
                    let bIsDir = (try? bItem.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                    pairs.append((bItem, destBuild.appendingPathComponent(bName, isDirectory: bIsDir), bIsDir))
                }
            } else {
                pairs.append((stockItem, root.appendingPathComponent(name, isDirectory: isDir), isDir))
            }
        }
        return (pairs, stockNames)
    }

    private func unexpectedTopLevelItems(excluding stockNames: Set<String>) -> [URL] {
        let fm = FileManager.default
        let preservedTopLevel: Set<String> = ["build", "target", ".DS_Store", OSWorkspaceState.fileName, OSStockRuntimeManifest.fileName]
        guard let existingEntries = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: []) else {
            return []
        }
        return existingEntries.filter {
            let name = $0.lastPathComponent
            return !stockNames.contains(name) && !preservedTopLevel.contains(name)
        }
    }

    /// Returns `true` when `<support>/os-workspace/apps/open/<component>` is a seeded managed component
    /// that differs from `stockRoot/apps/open/<component>` (ignoring `target/` build caches).
    func hasDirtyComponentInManagedWorkspace(_ component: String) -> Bool {
        Self.workspaceLock.lock()
        defer { Self.workspaceLock.unlock() }

        guard !isCheckout, Self.isValidComponent(component) else { return false }
        let fm = FileManager.default
        guard let dest = try? componentURL(component),
              fm.fileExists(atPath: root.path),
              isSeeded || fm.fileExists(atPath: dest.path) || fm.fileExists(atPath: root.appendingPathComponent("apps/open").path),
              let stock = stockRoot?.appendingPathComponent("apps/open/\(component)", isDirectory: true),
              fm.fileExists(atPath: stock.path) else {
            return false
        }
        return Self.nodesDiffer(stock: stock, workspace: dest)
    }

    private enum TreeNode: Equatable {
        case directory
        case file(size: UInt64, url: URL)
        case symlink(destination: String)
    }

    private static func nodesDiffer(stock: URL, workspace: URL) -> Bool {
        let fm = FileManager.default
        var stockIsDir: ObjCBool = false
        guard fm.fileExists(atPath: stock.path, isDirectory: &stockIsDir) else {
            return fm.fileExists(atPath: workspace.path)
        }
        var wsIsDir: ObjCBool = false
        let wsExists = fm.fileExists(atPath: workspace.path, isDirectory: &wsIsDir)
        if !wsExists {
            return true
        }
        if stockIsDir.boolValue != wsIsDir.boolValue {
            return true
        }
        if !stockIsDir.boolValue {
            return fileBytesDiffer(stock, workspace)
        }
        guard let stockMap = collectTreeNodes(under: stock),
              let wsMap = collectTreeNodes(under: workspace) else {
            return true
        }
        if stockMap.count != wsMap.count {
            return true
        }
        for (rel, sNode) in stockMap {
            guard let wNode = wsMap[rel] else { return true }
            switch (sNode, wNode) {
            case (.directory, .directory):
                continue
            case (.symlink(let a), .symlink(let b)):
                if a != b { return true }
            case (.file(let sa, let ua), .file(let sb, let ub)):
                if sa != sb || fileBytesDiffer(ua, ub) {
                    return true
                }
            default:
                return true
            }
        }
        return false
    }

    private static func fileBytesDiffer(_ a: URL, _ b: URL) -> Bool {
        guard let da = try? Data(contentsOf: a, options: .mappedIfSafe),
              let db = try? Data(contentsOf: b, options: .mappedIfSafe) else {
            return true
        }
        return da != db
    }

    private static func collectTreeNodes(under base: URL) -> [String: TreeNode]? {
        let fm = FileManager.default
        let baseStd = base.standardizedFileURL.path
        let prefix = baseStd.hasSuffix("/") ? baseStd : baseStd + "/"
        guard let en = fm.enumerator(
            at: base,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey],
            options: []
        ) else {
            return nil
        }
        var out: [String: TreeNode] = [:]
        for case let url as URL in en {
            let name = url.lastPathComponent
            if name == ".DS_Store" { continue }
            let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey])
            if name == "target", vals?.isDirectory == true {
                en.skipDescendants()
                continue
            }
            let full = url.standardizedFileURL.path
            guard full.hasPrefix(prefix) else { continue }
            let rel = String(full.dropFirst(prefix.count))
            if vals?.isSymbolicLink == true {
                let dst = (try? fm.destinationOfSymbolicLink(atPath: url.path)) ?? ""
                out[rel] = .symlink(destination: dst)
                en.skipDescendants()
            } else if vals?.isDirectory == true {
                out[rel] = .directory
            } else {
                let sz = UInt64(max(0, vals?.fileSize ?? 0))
                out[rel] = .file(size: sz, url: url)
            }
        }
        return out
    }

    private static func replaceDirectoryPreservingTargets(from stockDir: URL, to destDir: URL) throws {
        let fm = FileManager.default
        let parent = destDir.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let staging = parent.appendingPathComponent(".\(destDir.lastPathComponent).reset-\(UUID().uuidString)", isDirectory: true)
        defer {
            if fm.fileExists(atPath: staging.path) {
                _ = HermeticProcess.run("/bin/chmod", ["-R", "u+w", staging.path])
                try? fm.removeItem(at: staging)
            }
        }
        try HermeticProcess.cloneTree(stockDir, to: staging)

        var isDir: ObjCBool = false
        let exists = fm.fileExists(atPath: destDir.path, isDirectory: &isDir)
        if exists && isDir.boolValue {
            preserveTargetDirs(from: destDir, into: staging)
            try swapDirectories(staging, with: destDir)
        } else {
            if exists {
                try? fm.removeItem(at: destDir)
            }
            try fm.moveItem(at: staging, to: destDir)
        }
    }

    private static func replaceFileAtomically(from stockFile: URL, to destFile: URL) throws {
        let fm = FileManager.default
        let parent = destFile.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let tmp = parent.appendingPathComponent(".\(destFile.lastPathComponent).reset-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp) }
        try HermeticProcess.cloneTree(stockFile, to: tmp)
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: destFile.path, isDirectory: &isDir), isDir.boolValue {
            try fm.removeItem(at: destFile)
        }
        if Darwin.rename(tmp.path, destFile.path) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private static func preserveTargetDirs(from existingDir: URL, into stagedDir: URL) {
        let fm = FileManager.default
        let baseStd = existingDir.standardizedFileURL.path
        let prefix = baseStd.hasSuffix("/") ? baseStd : baseStd + "/"
        guard let en = fm.enumerator(
            at: existingDir,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        ) else {
            return
        }
        for case let url as URL in en {
            let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if vals?.isSymbolicLink == true {
                en.skipDescendants()
                continue
            }
            guard vals?.isDirectory == true, url.lastPathComponent == "target" else {
                continue
            }
            en.skipDescendants()
            let full = url.standardizedFileURL.path
            guard full.hasPrefix(prefix) else { continue }
            let rel = String(full.dropFirst(prefix.count))
            let dst = stagedDir.appendingPathComponent(rel, isDirectory: true)
            if !fm.fileExists(atPath: dst.path), fm.fileExists(atPath: dst.deletingLastPathComponent().path) {
                try? fm.moveItem(at: url, to: dst)
            }
        }
    }

    private static func swapDirectories(_ a: URL, with b: URL) throws {
        if Darwin.renamex_np(a.path, b.path, UInt32(RENAME_SWAP)) == 0 {
            return
        }
        let err = errno
        guard err == ENOTSUP || err == EINVAL else {
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }
        let fm = FileManager.default
        let backup = b.deletingLastPathComponent().appendingPathComponent(".\(b.lastPathComponent).swap-bak-\(UUID().uuidString)", isDirectory: true)
        try? fm.removeItem(at: backup)
        try fm.moveItem(at: b, to: backup)
        do {
            try fm.moveItem(at: a, to: b)
            _ = HermeticProcess.run("/bin/chmod", ["-R", "u+w", backup.path])
            try? fm.removeItem(at: backup)
        } catch {
            if !fm.fileExists(atPath: b.path) && fm.fileExists(atPath: backup.path) {
                try? fm.moveItem(at: backup, to: b)
            }
            throw error

        }
    }

    var cargoTargetDir: URL { root.appendingPathComponent("build/open-cargo", isDirectory: true) }

    /// `python3 tools/violet_emu.py build-app NAME --offline --cargo-target-dir <root>/build/open-cargo` with the
    /// hermetic environment. Blocking: call off the main thread.
    func rebuild(component: String) -> HermeticBuildResult {
        let started = Date()
        func fail(_ text: String) -> HermeticBuildResult {
            HermeticBuildResult(ok: false, path: nil, title: nil, seconds: Date().timeIntervalSince(started), output: text)
        }
        guard Self.isValidComponent(component) else { return fail("Invalid OS component name '\(component)'.") }
        let root: URL
        do { root = try ensureSeeded() } catch { return fail(error.localizedDescription) }
        guard let python = toolchain.python(fallbackRepo: root) else { return fail("No Python 3 for the build tools on this Mac.") }
        var env = toolchain.buildEnvironment(base: context.environment, support: context.support)
        let localCargoHome = root.appendingPathComponent("build/cargo-home", isDirectory: true)
        if !isCheckout, FileManager.default.fileExists(atPath: localCargoHome.path) {
            env["CARGO_HOME"] = localCargoHome.path
        }
        let r = HermeticProcess.run(python, [root.appendingPathComponent("tools/violet_emu.py").path, "build-app", component,
                                             "--offline", "--cargo-target-dir", cargoTargetDir.path],
                                    cwd: root, environment: env)
        return HermeticProcess.buildResult(r)
    }
}

// MARK: - User app studio

/// One Rust app in an app workspace (apps/NAME with Cargo.toml and src/main.rs).
struct StudioUserApp: Identifiable, Equatable, Hashable {
    let name: String
    let title: String
    let folder: URL
    var id: String { name }
    var mainURL: URL { folder.appendingPathComponent("src/main.rs") }
}

/// Create, edit and build workspace Rust apps directly (no agent in the loop): `tools/agent_build.py build NAME DIR`.
struct UserAppWorkspaceHelper {
    let toolchain: HermeticToolchain

    var context: HermeticToolchainContext { toolchain.context }
    var studioWorkspace: URL { context.support.appendingPathComponent("studio-workspace", isDirectory: true) }
    var template: URL {
        context.workspaceTemplate ?? context.support.appendingPathComponent("agent-workspace-template", isDirectory: true)
    }
    var agentBuild: URL? {
        context.repo.map { $0.appendingPathComponent("tools/agent_build.py") }
            .flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
    }

    /// The app name rule agent_build.py enforces (the phone keeps /data/NAME.KEY in 16 characters).
    static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 12 && name.utf8.allSatisfy {
            ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) || $0 == 95 || $0 == 45
        }
    }

    static func isWorkspace(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.appendingPathComponent("Cargo.toml").path)
    }

    /// The studio's own workspace, warmed and cloned from the template the first time (blocking).
    func ensureStudioWorkspace() -> (ok: Bool, workspace: URL, output: String) {
        let ws = studioWorkspace
        if Self.isWorkspace(ws) { return (true, ws, "") }
        guard let agentBuild else { return (false, ws, "tools/agent_build.py is not available.") }
        guard let python = toolchain.python() else { return (false, ws, "No Python 3 for the build tools on this Mac.") }
        let env = toolchain.buildEnvironment(base: context.environment, workspace: ws, support: context.support)
        var log = ""
        if !Self.isWorkspace(template) {
            let warm = HermeticProcess.run(python, [agentBuild.path, "warm", template.path], environment: env)
            log += warm.output
            guard warm.status == 0 else { return (false, ws, log) }
        }
        let clone = HermeticProcess.run(python, [agentBuild.path, "clone", template.path, ws.path], environment: env)
        log += clone.output
        return (clone.status == 0 && Self.isWorkspace(ws), ws, log)
    }

    static func apps(in workspace: URL) -> [StudioUserApp] {
        let fm = FileManager.default
        let dir = workspace.appendingPathComponent("apps", isDirectory: true)
        let names = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.sorted().compactMap { name in
            let folder = dir.appendingPathComponent(name, isDirectory: true)
            guard isValidName(name),
                  fm.fileExists(atPath: folder.appendingPathComponent("Cargo.toml").path),
                  fm.fileExists(atPath: folder.appendingPathComponent("src/main.rs").path) else { return nil }
            let title = (try? String(contentsOf: folder.appendingPathComponent("app.txt"), encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return StudioUserApp(name: name, title: (title?.isEmpty == false ? title! : name.capitalized), folder: folder)
        }
    }

    /// A new app from the Stopwatch example (tools/agent-example/stopwatch), renamed.
    func createApp(name: String, title: String, in workspace: URL) throws -> StudioUserApp {
        let fm = FileManager.default
        guard Self.isValidName(name) else {
            throw HermeticToolchainError.invalidPath("App names are up to 12 of a-z 0-9 _ -.")
        }
        let folder = workspace.appendingPathComponent("apps/\(name)", isDirectory: true)
        guard !fm.fileExists(atPath: folder.path) else {
            throw HermeticToolchainError.invalidPath("An app called \(name) already exists.")
        }
        let sources = [context.repo, context.stockRuntime].compactMap { $0 }
            .map { $0.appendingPathComponent("tools/agent-example/stopwatch", isDirectory: true) }
        guard let example = sources.first(where: { fm.fileExists(atPath: $0.appendingPathComponent("Cargo.toml").path) }) else {
            throw HermeticToolchainError.unavailable("The Rust app template (tools/agent-example/stopwatch) is not available.")
        }
        try fm.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        let staging = folder.deletingLastPathComponent().appendingPathComponent(".\(name)-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: staging) }
        try HermeticProcess.cloneTree(example, to: staging)
        try? fm.removeItem(at: staging.appendingPathComponent("target"))
        let tomlURL = staging.appendingPathComponent("Cargo.toml")
        let toml = try String(contentsOf: tomlURL, encoding: .utf8)
            .replacingOccurrences(of: "name = \"stopwatch\"", with: "name = \"\(name)\"")
        try Data(toml.utf8).write(to: tomlURL, options: .atomic)
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayTitle = cleanTitle.isEmpty ? name.capitalized : cleanTitle
        try Data((displayTitle + "\n").utf8)
            .write(to: staging.appendingPathComponent("app.txt"), options: .atomic)
        // Escape the user-supplied title as Rust string data, including quotes and backslashes.
        let main = staging.appendingPathComponent("src/main.rs")
        let source = try String(contentsOf: main, encoding: .utf8)
        let literal = displayTitle.unicodeScalars.map { scalar -> String in
            if scalar.value < 32 || scalar == "\"" || scalar == "\\" {
                return "\\u{\(String(scalar.value, radix: 16))}"
            }
            return String(scalar)
        }.joined()
        let customized = source
            .replacingOccurrences(of: #"const TITLE: &str = "Stopwatch";"#, with: "const TITLE: &str = \"\(literal)\";")
            // Support an older bundled workspace during an upgrade.
            .replacingOccurrences(of: #"violet::header(c, &fonts, "Stopwatch");"#,
                                                    with: "violet::header(c, &fonts, \"\(literal)\");")
        try Data(customized.utf8).write(to: main, options: .atomic)
        try fm.moveItem(at: staging, to: folder)
        return StudioUserApp(name: name, title: displayTitle, folder: folder)
    }

    func readMain(_ app: StudioUserApp) throws -> String {
        guard let data = try? Data(contentsOf: app.mainURL) else { throw HermeticToolchainError.io("Could not read \(app.name)/src/main.rs.") }
        return String(decoding: data, as: UTF8.self)
    }

    func writeMain(_ app: StudioUserApp, contents: String) throws {
        try Data(contents.utf8).write(to: app.mainURL, options: .atomic)
    }

    /// `python3 tools/agent_build.py build NAME WORKSPACE` with the hermetic environment (blocking).
    func build(name: String, in workspace: URL) -> HermeticBuildResult {
        guard Self.isValidName(name) else {
            return HermeticBuildResult(ok: false, path: nil, title: nil, seconds: 0, output: "Invalid app name '\(name)'.")
        }
        guard let agentBuild else {
            return HermeticBuildResult(ok: false, path: nil, title: nil, seconds: 0, output: "tools/agent_build.py is not available.")
        }
        guard let python = toolchain.python() else {
            return HermeticBuildResult(ok: false, path: nil, title: nil, seconds: 0, output: "No Python 3 for the build tools on this Mac.")
        }
        let env = toolchain.buildEnvironment(base: context.environment, workspace: workspace, support: context.support)
        let r = HermeticProcess.run(python, [agentBuild.path, "build", name, workspace.path], cwd: workspace, environment: env)
        return HermeticProcess.buildResult(r)
    }
}

extension HermeticToolchain {
    var osWorkspace: EmulatorOSWorkspace { EmulatorOSWorkspace(toolchain: self) }
    var userAppStudio: UserAppWorkspaceHelper { UserAppWorkspaceHelper(toolchain: self) }
}
