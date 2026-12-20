// Apps shared on GitHub: public repositories with the violetos topic. Violet
// finds them (voice/violet_voice/conductor.py find_apps); the builder fetches one here
// into the workspace's github/ folder, then builds and installs it per AGENTS.md.
// The builder's sandbox has no network, so the download happens on this side.
import Foundation

enum GitHubApps {
    static let topic = "violetos"

    /// "OWNER/REPO", or nil for anything else (a URL is accepted and trimmed to that).
    static func repoName(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["https://", "http://", "github.com/", "www.github.com/"] where s.lowercased().hasPrefix(prefix) {
            s = String(s.dropFirst(prefix.count))
        }
        if s.hasSuffix(".git") { s = String(s.dropLast(4)) }
        let parts = s.split(separator: "/", omittingEmptySubsequences: true).prefix(2).map(String.init)
        let ok = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.unicodeScalars.allSatisfy(ok.contains) })
        else { return nil }
        return parts.joined(separator: "/")
    }

    /// Up to 200 regular files under dir, relative to it.
    private static func listing(_ dir: URL) -> [String] {
        var files: [String] = []
        let root = dir.standardizedFileURL.path
        if let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey]) {
            for case let f as URL in e where (try? f.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
                files.append(String(f.standardizedFileURL.path.dropFirst(root.count + 1)))
                if files.count >= 200 { break }
            }
        }
        return files
    }

    /// Fetch OWNER/REPO's default branch into a fresh directory in workspace/github after checking it carries the violetos topic.
    /// Returns the folder and its files, or an error to hand back to the builder.
    static func fetch(_ raw: String, workspace: URL, sourceHelper: URL, modPackage: String? = nil, destination: ((URL) -> Void)? = nil) async -> (ok: Bool, text: String) {
        guard let repo = repoName(raw) else { return (false, "Give the repository as OWNER/REPO.") }
        do {
            // Audited export of Violet-Apps/native/madmax. Keep the normal archive limits.
            let ref: String
            let about: String
            if repo.lowercased() == "leanderlorenzo/violet-apps", modPackage == "madmax" {
                ref = "02f5a925bba454b5dbf84bab382e289ec078d6be"
                about = " (native MAD MAX preview)"
            } else {
                var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(repo)")!)
                req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
                req.setValue("violet-agent", forHTTPHeaderField: "User-Agent")
                let (meta, resp) = try await URLSession.shared.data(for: req)
                guard (resp as? HTTPURLResponse)?.statusCode == 200,
                      let info = try JSONSerialization.jsonObject(with: meta) as? [String: Any] else {
                    return (false, "GitHub has no public repository \(repo).")
                }
                guard (info["full_name"] as? String)?.lowercased() == repo.lowercased() else {
                    return (false, "GitHub redirected this listing to a different repository.")
                }
                let topics = info["topics"] as? [String] ?? []
                guard topics.contains(topic) else {
                    return (false, "\(repo) is not tagged with the \(topic) topic, so it is not a VioletOS app.")
                }
                let branch = info["default_branch"] as? String ?? "HEAD"
                ref = "refs/heads/\(branch)"
                about = (info["description"] as? String).map { " (\($0))" } ?? ""
            }
            var tarReq = URLRequest(url: URL(string: "https://codeload.github.com/\(repo)/tar.gz/\(ref)")!)
            tarReq.setValue("violet-agent", forHTTPHeaderField: "User-Agent")
            let (tgz, tarResp) = try await URLSession.shared.data(for: tarReq)
            guard (tarResp as? HTTPURLResponse)?.statusCode == 200, !tgz.isEmpty, tgz.count < 32 << 20 else {
                return (false, "Could not download \(repo).")
            }
            let fm = FileManager.default
            let cache = workspace.appendingPathComponent("github")
            try fm.createDirectory(at: cache, withIntermediateDirectories: true)
            guard cache.standardizedFileURL.resolvingSymlinksInPath().path == workspace.resolvingSymlinksInPath()
                .appendingPathComponent("github").standardizedFileURL.path else {
                return (false, "The GitHub source directory must be inside the workspace.")
            }
            let dest = cache.appendingPathComponent("\(repo.replacingOccurrences(of: "/", with: "-"))-\(UUID().uuidString)")
            try fm.createDirectory(at: dest, withIntermediateDirectories: false)
            var complete = false
            defer { if !complete { try? fm.removeItem(at: dest) } }
            let archive = fm.temporaryDirectory.appendingPathComponent("violet-\(UUID().uuidString).tar.gz")
            try tgz.write(to: archive)
            defer { try? fm.removeItem(at: archive) }
            let unpack = Process()
            unpack.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            unpack.arguments = ["-I", sourceHelper.path, archive.path, dest.path]
            try unpack.run()
            unpack.waitUntilExit()
            guard unpack.terminationStatus == 0 else { return (false, "The archive is too large or contains unsupported files. Violet couldn’t extract \(repo).") }
            complete = true
            destination?(dest)
            let files = listing(dest)
            return (true, "Fetched \(repo)\(about) into \(dest.path). Files: \(files.sorted().joined(separator: ", ")). Do not deploy any server or call deploy_backend; copy the client files (including backend_url.txt if present), record {\"repo\":\"\(repo)\"} in .violet-source.json, build, and install.")
        } catch {
            return (false, "Could not fetch \(repo): \(error.localizedDescription)")
        }
    }
}
