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
    static func fetch(_ raw: String, workspace: URL, sourceHelper: URL) async -> (ok: Bool, text: String) {
        let input = raw.split(separator: "@", omittingEmptySubsequences: false)
        let pin = input.count == 2 ? String(input[1]) : nil
        guard input.count <= 2, let first = input.first, let repo = repoName(String(first)),
              pin.map(StoreFork.validPin) ?? true else { return (false, "Give the repository as OWNER/REPO.") }
        do {
            var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(repo)")!)
            req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            req.setValue("violet-agent", forHTTPHeaderField: "User-Agent")
            let (meta, resp) = try await URLSession.shared.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let info = try JSONSerialization.jsonObject(with: meta) as? [String: Any] else {
                return (false, "GitHub has no public repository \(repo).")
            }
            let topics = info["topics"] as? [String] ?? []
            guard topics.contains(topic) else {
                return (false, "\(repo) is not tagged with the \(topic) topic, so it is not a VioletOS app.")
            }
            let branch = info["default_branch"] as? String ?? "HEAD"
            let ref = pin ?? "refs/heads/\(branch)"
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
            guard unpack.terminationStatus == 0 else { return (false, "Could not unpack regular app sources from \(repo).") }
            complete = true
            let files = listing(dest)
            let about = (info["description"] as? String).map { " (\($0))" } ?? ""
            if let pin {
                return (true, "Fetched source at \(repo)@\(pin) into \(dest.path). Files: \(files.sorted().joined(separator: ", ")). For a private copy, use a new, unused package name. Record repo, commit, license and privateCopy=true in .violet-source.json. Do not overwrite, publish, or deploy a backend.")
            }
            return (true, "Fetched \(repo)\(about) into \(dest.path). Files: \(files.sorted().joined(separator: ", ")). Do not deploy any server or call deploy_backend; copy the client files (including backend_url.txt if present), record {\"repo\":\"\(repo)\"} in .violet-source.json, build, and install.")
        } catch {
            return (false, "Could not fetch \(repo): \(error.localizedDescription)")
        }
    }
}

/// Two-phase public fork. The CLI stays on the Mac. A read-only review
/// produces one exact target. Check it again before making the sole POST.
struct StoreFork: Equatable, Sendable {
    let repo: String
    let commit: String
    let account: String
    let destination: String

    static func validPin(_ pin: String) -> Bool {
        pin.utf8.count == 40 && pin.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    typealias API = ([String]) throws -> [String: Any]

    static func github(_ gh: String?, _ args: [String]) throws -> [String: Any] {
        guard let gh, !gh.isEmpty else { throw CocoaError(.fileNoSuchFile) }
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: gh)
        process.arguments = ["api", "--hostname", "github.com"] + args
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let json = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
            throw URLError(.badServerResponse)
        }
        return json
    }

    static func review(repo: String, commit: String, api: API) throws -> StoreFork {
        guard GitHubApps.repoName(repo) == repo, validPin(commit) else { throw URLError(.badURL) }
        let metadata = try api(["repos/\(repo)"])
        guard metadata["full_name"] as? String == repo, metadata["visibility"] as? String == "public",
              (metadata["topics"] as? [String])?.contains("violetos") == true,
              let account = try api(["user"])["login"] as? String,
              let name = repo.split(separator: "/").last,
              let owner = repo.split(separator: "/").first,
              account.lowercased() != owner.lowercased(),
              try api(["repos/\(repo)/commits/\(commit)"])["sha"] as? String == commit else {
            throw URLError(.userAuthenticationRequired)
        }
        return StoreFork(repo: repo, commit: commit, account: account, destination: String(name.prefix(93)) + "-violet")
    }

    func create(api: API) throws {
        guard try Self.review(repo: repo, commit: commit, api: api) == self else {
            throw URLError(.userAuthenticationRequired)
        }
        let result = try api(["--method", "POST", "repos/\(repo)/forks", "-f", "name=\(destination)"])
        guard result["full_name"] as? String == "\(account)/\(destination)",
              result["visibility"] as? String == "public", result["fork"] as? Bool == true else {
            throw URLError(.badServerResponse)
        }
    }
}
