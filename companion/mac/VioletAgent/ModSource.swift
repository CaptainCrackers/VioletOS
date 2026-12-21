import Foundation

/// Copies code only; never follows links or includes runtime data/build credentials.
enum ModSource {
    static func copy(source: URL, destination: URL, package: String, original: String, title: String) throws {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: destination.path),
              (try source.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])).isSymbolicLink != true else {
            throw CocoaError(.fileWriteFileExists)
        }
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        var complete = false
        defer { if !complete { try? fm.removeItem(at: destination) } }
        let excluded: Set<String> = ["target", "build", "data", "saves", "node_modules", "__pycache__", "credentials.json", "secrets.json", "auth.json", "pairings.json"]
        // This edition tracks its game script, sound bank and compressed art in build/.
        // Only those inputs belong to the derivative, never binaries or repository scripts.
        let west = original == "dead-west" && fm.fileExists(atPath: source.appendingPathComponent("src/dead-west.c").path)
        let sourcePath = source.resolvingSymlinksInPath().path
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        guard let files = fm.enumerator(at: source, includingPropertiesForKeys: keys) else { throw CocoaError(.fileReadUnknown) }
        var total = 0
        for case let file as URL in files {
            let name = file.lastPathComponent
            let info = try file.resourceValues(forKeys: Set(keys))
            let filePath = file.standardizedFileURL.path
            guard filePath.hasPrefix(sourcePath + "/") else { throw CocoaError(.fileReadNoPermission) }
            let relative = String(filePath.dropFirst(sourcePath.count + 1))
            var skip = excluded.contains(name.lowercased())
            if west {
                if relative == "build" { skip = false }
                else if relative.hasPrefix("build/") {
                    let allowed = ["build/west.js", "build/timing.z", "build/bank.ul", "build/textures.h",
                                   "build/west_art.h", "build/west-art"]
                    skip = !allowed.contains(relative) && !(relative.hasPrefix("build/west-art/") && relative.hasSuffix(".z") && relative.split(separator: "/").count == 3)
                } else if ["originals", "build.py", "rebuild.sh", "art.py", "compare.cjs"].contains(relative) {
                    skip = true
                }
            }
            if name.hasPrefix(".") || skip || ["pem", "key", "p12", "pfx"].contains(file.pathExtension.lowercased()) {
                if info.isDirectory == true { files.skipDescendants() }; continue
            }
            guard info.isSymbolicLink != true else { throw CocoaError(.fileReadNoPermission) }
            let out = destination.appendingPathComponent(relative)
            if info.isDirectory == true { try fm.createDirectory(at: out, withIntermediateDirectories: true) }
            else if info.isRegularFile == true {
                total += info.fileSize ?? 0
                guard total < 32 * 1024 * 1024 else { throw CocoaError(.fileReadTooLarge) }
                try fm.copyItem(at: file, to: out)
            } else { throw CocoaError(.fileReadNoPermission) }
        }
        // A few built-ins share small Rust modules. Keep those modules inside the derivative.
        let sharedPattern = try NSRegularExpression(pattern: #"#\[path\s*=\s*"../../([a-z0-9-]+)/src/([a-zA-Z0-9_.-]+\.rs)"\]"#)
        if let members = fm.enumerator(at: destination, includingPropertiesForKeys: nil) {
            let rustFiles = members.compactMap { $0 as? URL }.filter { $0.pathExtension == "rs" }
            for file in rustFiles {
                var text = try String(contentsOf: file, encoding: .utf8)
                for match in sharedPattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
                    let ns = text as NSString
                    let sibling = ns.substring(with: match.range(at: 1)), name = ns.substring(with: match.range(at: 2))
                    let allowed = ["arcade": ["home/games.rs", "home/tile.rs", "home/tremble.rs", "store/studio.rs"],
                                   "store": ["myviolet/mine.rs"], "settings": ["store/studio.rs"]]
                    guard source.deletingLastPathComponent().lastPathComponent == "open",
                          allowed[original]?.contains(sibling + "/" + name) == true else { throw CocoaError(.fileReadNoPermission) }
                    let shared = source.deletingLastPathComponent().appendingPathComponent(sibling + "/src/" + name)
                    guard (try shared.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])).isRegularFile == true,
                          (try shared.resourceValues(forKeys: [.isSymbolicLinkKey])).isSymbolicLink != true else { throw CocoaError(.fileReadNoPermission) }
                    let local = file.deletingLastPathComponent().appendingPathComponent("_shared/" + sibling + "/" + name)
                    try fm.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if !fm.fileExists(atPath: local.path) { try fm.copyItem(at: shared, to: local) }
                    text = (text as NSString).replacingCharacters(in: match.range, with: "#[path = \"_shared/" + sibling + "/" + name + "\"]")
                }
                try text.write(to: file, atomically: true, encoding: .utf8)
            }
        }
        if original == "missions", source.deletingLastPathComponent().lastPathComponent == "open" {
            let asset = source.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("docs/missions.json")
            let main = destination.appendingPathComponent("src/main.rs")
            var code = try String(contentsOf: main, encoding: .utf8)
            if code.contains("../../../../docs/missions.json") {
                try fm.copyItem(at: asset, to: destination.appendingPathComponent("src/missions.json"))
                code = code.replacingOccurrences(of: "../../../../docs/missions.json", with: "missions.json")
                try code.write(to: main, atomically: true, encoding: .utf8)
            }
        }
        // Rewrite storage paths only in the derivative, including headers and Rust sources.
        if let members = fm.enumerator(at: destination, includingPropertiesForKeys: nil) {
            for case let file as URL in members where ["c", "h", "rs", "py"].contains(file.pathExtension) {
                let code = try String(contentsOf: file, encoding: .utf8)
                let rewritten = code.replacingOccurrences(of: "/data/" + original, with: "/data/" + package)
                if code != rewritten { try rewritten.write(to: file, atomically: true, encoding: .utf8) }
            }
        }
        if west {
            try "caps: audio-out\n".write(to: destination.appendingPathComponent("manifest.txt"), atomically: true, encoding: .utf8)
        }
        if original == "pluck", fm.fileExists(atPath: destination.appendingPathComponent("pluck.c").path),
           !fm.fileExists(atPath: destination.appendingPathComponent("phone.c").path) {
            try Data("#include \"pluck.c\"\n".utf8).write(to: destination.appendingPathComponent("phone.c"), options: .withoutOverwriting)
        }
        let cargo = destination.appendingPathComponent("Cargo.toml")
        if fm.fileExists(atPath: cargo.path) {
            var text = try String(contentsOf: cargo, encoding: .utf8)
            let rust = (fm.enumerator(at: destination, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []).filter { $0.pathExtension == "rs" }
            if original == "settings" || rust.contains(where: { ((try? String(contentsOf: $0, encoding: .utf8)) ?? "").contains("violet::http") }) {
                text = text.replacingOccurrences(of: "violet.workspace = true", with: "violet = { workspace = true, features = [\"net\"] }")
            }
            text = text.replacingOccurrences(of: "name = \"\(original)\"", with: "name = \"\(package)\"")
            guard text.contains("name = \"\(package)\"") else { throw CocoaError(.fileReadCorruptFile) }
            try text.write(to: cargo, atomically: true, encoding: .utf8)
        }
        try title.write(to: destination.appendingPathComponent("app.txt"), atomically: true, encoding: .utf8)
        // Separate provenance: never make an upstream update overwrite this derivative.
        let record = try JSONSerialization.data(withJSONObject: ["originalPackage": original, "package": package, "title": title])
        try record.write(to: destination.appendingPathComponent(".violet-mod.json"))
        complete = true
    }
}
