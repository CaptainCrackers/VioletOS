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
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        guard let files = fm.enumerator(at: source, includingPropertiesForKeys: keys) else { throw CocoaError(.fileReadUnknown) }
        var total = 0
        for case let file as URL in files {
            let name = file.lastPathComponent
            let info = try file.resourceValues(forKeys: Set(keys))
            if name.hasPrefix(".") || excluded.contains(name.lowercased()) || ["pem", "key", "p12", "pfx"].contains(file.pathExtension.lowercased()) {
                if info.isDirectory == true { files.skipDescendants() }; continue
            }
            guard info.isSymbolicLink != true else { throw CocoaError(.fileReadNoPermission) }
            let sourcePath = source.resolvingSymlinksInPath().path
            let filePath = file.standardizedFileURL.path
            guard filePath.hasPrefix(sourcePath + "/") else { throw CocoaError(.fileReadNoPermission) }
            let relative = String(filePath.dropFirst(sourcePath.count + 1))
            let out = destination.appendingPathComponent(relative)
            if info.isDirectory == true { try fm.createDirectory(at: out, withIntermediateDirectories: true) }
            else if info.isRegularFile == true {
                total += info.fileSize ?? 0
                guard total < 32 * 1024 * 1024 else { throw CocoaError(.fileReadTooLarge) }
                try fm.copyItem(at: file, to: out)
            } else { throw CocoaError(.fileReadNoPermission) }
        }
        // Native games may keep the save name inside a C include.
        if fm.fileExists(atPath: destination.appendingPathComponent("phone.c").path),
           let members = fm.enumerator(at: destination, includingPropertiesForKeys: nil) {
            for case let file as URL in members where ["c", "h"].contains(file.pathExtension) {
                let code = try String(contentsOf: file, encoding: .utf8)
                let rewritten = code.replacingOccurrences(of: "/data/" + original, with: "/data/" + package)
                if code != rewritten { try rewritten.write(to: file, atomically: true, encoding: .utf8) }
            }
        }
        let cargo = destination.appendingPathComponent("Cargo.toml")
        if fm.fileExists(atPath: cargo.path) {
            var text = try String(contentsOf: cargo, encoding: .utf8)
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
