// The account's models, as Codex lists them, with each tool handed to the model directly.
import Foundation

/// ChatGPT's catalog marks its models `"tool_mode": "code_mode_only"`: Codex then hides every tool (the
/// chat's emulator tools, the builder's shell and patches) inside one JavaScript `exec` tool, run by a
/// `codex-code-mode-host` the app does not ship and that the chat's lock turns off (ChatLock.swift). Every
/// call then failed ("code-mode host is disabled", "failed to spawn code-mode host"), so the chat said
/// Preview wasn't responding and a ChatGPT build wrote nothing. Codex 0.167.1 has no setting for the
/// tool mode alone; `model_catalog_json` replaces the catalog, so it is given the account's own catalog
/// (`codex debug models`: refreshed when signed in, else the cached or bundled one) with only `tool_mode`
/// cleared (null) in each model.
enum CodexDirectTools {
    static let fileName = "violet-direct-tools-models.json"

    /// The catalog with `tool_mode` null in each model, or nil when it is unreadable, empty, or names
    /// no tool mode (then Codex is left with its own).
    static func catalog(from data: Data) -> Data? {
        guard var root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let models = root["models"] as? [[String: Any]], !models.isEmpty,
              models.contains(where: { !($0["tool_mode"] is NSNull) && $0["tool_mode"] != nil }) else { return nil }
        root["models"] = models.map { model -> [String: Any] in
            var model = model
            model["tool_mode"] = NSNull()
            return model
        }
        return try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
    }

    /// Writes the catalog into the login's Codex home and returns its path, or nil (Codex keeps its own).
    /// `models` runs `codex debug models` and returns its output; it blocks, so call this off the main thread.
    static func prepare(home: URL, models: () -> Data?) -> URL? {
        guard let raw = models(), let catalog = catalog(from: raw) else { return nil }
        let file = home.appendingPathComponent(fileName)
        do { try catalog.write(to: file, options: .atomic) } catch { return nil }
        return file
    }

    /// The catalog to start with, without waiting when one was written before: that one is used at once and
    /// refreshed in `background` (replaced only when a new listing succeeds). Only the first start waits for
    /// `models` (`codex debug models`, capped short); nil if it fails (Codex keeps its own catalog).
    static func ready(home: URL, models: @escaping (_ timeout: TimeInterval) -> Data?,
                      background: (@escaping () -> Void) -> Void = { DispatchQueue.global(qos: .utility).async(execute: $0) }) -> URL? {
        let file = home.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: file.path) else { return prepare(home: home) { models(8) } }
        refreshing.lock()
        let start = !busy.contains(home.path)
        if start { busy.insert(home.path) }
        refreshing.unlock()
        if start {
            background {
                _ = prepare(home: home) { models(20) }
                refreshing.lock(); busy.remove(home.path); refreshing.unlock()
            }
        }
        return file
    }
    private static let refreshing = NSLock()
    nonisolated(unsafe) private static var busy: Set<String> = []

    /// `codex debug models` with the login's environment; nil if it fails or takes over `timeout` seconds.
    static func listed(binary: String, environment: [String: String], timeout: TimeInterval = 20) -> Data? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: binary)
        p.arguments = ["debug", "models"]
        p.environment = environment
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let deadline = DispatchTime.now() + timeout
        DispatchQueue.global().asyncAfter(deadline: deadline) { if p.isRunning { p.terminate() } }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return p.terminationStatus == 0 ? data : nil
    }

    /// Added to `codex app-server` for a catalog at `file`.
    static func arguments(_ file: URL?) -> [String] {
        guard let file else { return [] }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let quoted = String(decoding: (try? encoder.encode(file.path)) ?? Data(), as: UTF8.self)
        return ["-c", "model_catalog_json=\(quoted)"]
    }
}
