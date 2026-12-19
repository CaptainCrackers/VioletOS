// Building a Violet app on this Mac without Codex's tools: `./build NAME` in an app workspace (tools/agent_build.py),
// which for a Python app checks the script, runs it once against a fake screen with taps across it, and writes the
// one file the phone installs, plus a picture of the screen it drew. The Mac's chat uses it to check what ChatGPT
// wrote; a paired phone's model uses it to build the app in its own workspace before installing it.
import AppKit
import Foundation

enum MacAppBuild {
    struct Result {
        let ok: Bool; let path: String?; let seconds: Double; let check: String; let error: String
        /// the check never ran (its folder or name was refused, or the build tool did not start): `error` says why,
        /// for the log. Nothing in the app's source can fix it.
        var couldNotRun = false
    }

    /// a Python new enough for the build tools (hermetic toolchain first, then checkout venv, uv, or Homebrew)
    static var python: String? {
        HermeticToolchain.shared.pythonExecutable
            ?? Emulator.python(in: AppDelegate.shared.effectiveLocalRepo ?? AppDelegate.shared.repo)
    }

    /// Build `name` inside `folder`, off the main thread.
    /// Prefers running `<localRepo>/tools/agent_build.py build <name> <folder>` directly via `Emulator.python(in:)`,
    /// falling back to `/bin/sh <folder>/build <name>` only after `CapabilityPathValidator.validateWorkspacePath`.
    static func run(
        _ name: String,
        in folder: URL,
        phoneKey: String? = nil,
        workspace: URL? = nil
    ) async -> Result {
        let cleanName: String
        do {
            cleanName = try CapabilityPathValidator.validateAppName(name)
        } catch {
            return Result(ok: false, path: nil, seconds: 0, check: "", error: error.localizedDescription, couldNotRun: true)
        }

        let (supportDir, effectiveRepo, fallbackRepo) = await MainActor.run {
            (AppDelegate.shared.support, AppDelegate.shared.effectiveLocalRepo, AppDelegate.shared.repo)
        }

        let validatedFolder: URL
        do {
            let ctx = CapabilityPathValidator.Context(
                supportDirectory: supportDir,
                activeWorkspace: workspace,
                activePhoneKey: phoneKey
            )
            validatedFolder = try CapabilityPathValidator.validateWorkspacePath(folder.path, context: ctx)
        } catch {
            return Result(ok: false, path: nil, seconds: 0, check: "", error: error.localizedDescription, couldNotRun: true)
        }

        let fm = FileManager.default
        let buildRepo = [effectiveRepo, fallbackRepo]
            .compactMap { $0 }
            .first { fm.fileExists(atPath: $0.appendingPathComponent("tools/agent_build.py").path) }
        let pythonPath = Emulator.python(in: buildRepo)

        return await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async {
                let fm = FileManager.default
                let p = Process()
                let resolvedPython = HermeticToolchain.shared.pythonExecutable ?? pythonPath
                let buildScript = validatedFolder.appendingPathComponent("build")
                let scriptText = (try? String(contentsOf: buildScript, encoding: .utf8)) ?? ""
                if let buildRepo, let resolvedPython,
                   !fm.fileExists(atPath: buildScript.path) || scriptText.contains("tools/agent_build.py") {
                    let script = buildRepo.appendingPathComponent("tools/agent_build.py")
                    p.executableURL = URL(fileURLWithPath: resolvedPython)
                    p.arguments = [script.path, "build", cleanName, validatedFolder.path]
                } else {
                    p.executableURL = URL(fileURLWithPath: "/bin/sh")
                    p.arguments = [buildScript.path, cleanName]
                }
                p.currentDirectoryURL = validatedFolder
                var env = HermeticToolchain.shared.buildEnvironment(
                    base: ProcessInfo.processInfo.environment,
                    workspace: validatedFolder,
                    support: supportDir
                )
                if let resolvedPython { env["VIOLET_HOST_PYTHON"] = resolvedPython }
                env["PYTHONDONTWRITEBYTECODE"] = "1"
                let parts = (env["PATH"] ?? "/usr/bin:/bin").split(separator: ":").map(String.init)
                let extras = ["/opt/homebrew/bin", "/usr/local/bin"].filter { !parts.contains($0) }
                if !extras.isEmpty {
                    env["PATH"] = ((env["VIOLET_TOOLCHAIN_DIR"] ?? "").isEmpty ? extras + parts : parts + extras).joined(separator: ":")
                }
                p.environment = env
                let out = Pipe()
                p.standardOutput = out
                p.standardError = out
                do { try p.run() } catch {
                    return done.resume(returning: Result(ok: false, path: nil, seconds: 0, check: "", error: error.localizedDescription, couldNotRun: true))
                }
                let data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                let text = String(decoding: data, as: UTF8.self)
                let last = text.split(whereSeparator: \.isNewline)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .last(where: { !$0.isEmpty }) ?? ""
                if let json = try? JSONSerialization.jsonObject(with: Data(last.utf8)) as? [String: Any],
                   json["ok"] as? Bool == true {
                    done.resume(returning: Result(
                        ok: true,
                        path: json["path"] as? String,
                        seconds: json["seconds"] as? Double ?? 0,
                        check: json["check"] as? String ?? "",
                        error: ""
                    ))
                } else {
                    done.resume(returning: Result(ok: false, path: nil, seconds: 0, check: "", error: String(text.suffix(1500))))
                }
            }
        }
    }

    /// the screen the check drew (target/python/NAME.ppm), as a picture
    static func preview(_ name: String, in folder: URL) -> NSImage? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("target/python/\(name).ppm")) else { return nil }
        // P6: "P6\nW H\n255\n" then RGB bytes
        var fields: [String] = []
        var i = 0
        while fields.count < 4, i < data.count {
            while i < data.count, [0x20, 0x0a, 0x0d, 0x09].contains(data[i]) { i += 1 }
            if i < data.count, data[i] == 0x23 { while i < data.count, data[i] != 0x0a { i += 1 }; continue }
            var token = ""
            while i < data.count, ![0x20, 0x0a, 0x0d, 0x09].contains(data[i]) { token.append(Character(UnicodeScalar(data[i]))); i += 1 }
            fields.append(token)
        }
        i += 1
        guard fields.count == 4, fields[0] == "P6", let w = Int(fields[1]), let h = Int(fields[2]), data.count - i >= w * h * 3,
              let provider = CGDataProvider(data: data.subdata(in: i..<(i + w * h * 3)) as CFData),
              let cg = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 24, bytesPerRow: w * 3,
                               space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: 0),
                               provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: w, height: h))
    }
}

/// The glyph atlas Python apps draw their text with (build/violet-font.bin, from apps/lib/violet/examples/font_atlas.rs),
/// as a phone package: "VGZ1", the gzip's length, and the gzip of a cpio archive holding
/// lib/python3.12/violet_font.bin (tools/build_python_package.py writes the same format for all of Python). The phone
/// unpacks a package over its image's files, so it replaces a missing or empty atlas there.
enum FontPackage {
    static func atlas(in repo: URL) -> Data? {
        (try? Data(contentsOf: repo.appendingPathComponent("build/violet-font.bin"))).flatMap { $0.starts(with: Data("VFNT".utf8)) ? $0 : nil }
    }

    static func make(in repo: URL) -> Data? {
        guard let font = atlas(in: repo) else { return nil }
        var cpio = Data()
        func entry(_ name: String, _ data: Data, _ mode: UInt32) {
            let n = Data(name.utf8) + Data([0])
            let fields: [UInt32] = [0, mode, 0, 0, 1, 0, UInt32(data.count), 0, 0, 0, 0, UInt32(n.count), 0]
            var head = Data("070701".utf8)
            for f in fields { head += Data(String(format: "%08x", f).utf8) }
            var blob = head + n
            blob += Data(count: (4 - blob.count % 4) % 4)
            blob += data
            blob += Data(count: (4 - blob.count % 4) % 4)
            cpio += blob
        }
        entry("lib", Data(), 0o40755)
        entry("lib/python3.12", Data(), 0o40755)
        entry("lib/python3.12/violet_font.bin", font, 0o100644)
        entry("TRAILER!!!", Data(), 0)
        guard let gz = gzip(cpio) else { return nil }
        var out = Data("VGZ1".utf8)
        withUnsafeBytes(of: UInt32(gz.count).littleEndian) { out += Data($0) }
        return out + gz
    }

    private static func gzip(_ data: Data) -> Data? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        p.arguments = ["-9", "-n", "-c"]
        let input = Pipe(), output = Pipe()
        p.standardInput = input
        p.standardOutput = output
        do { try p.run() } catch { return nil }
        DispatchQueue.global().async {
            input.fileHandleForWriting.write(data)
            try? input.fileHandleForWriting.close()
        }
        let out = output.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return p.terminationStatus == 0 && !out.isEmpty ? out : nil
    }
}
