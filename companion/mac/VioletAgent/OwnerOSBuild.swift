// Runs tools/owner_os.py of a VioletOS checkout: which source was tried, and a system for
// the phone built from it. The tool does the checking; this reads what it reports.
import Foundation

enum OwnerOSBuild {
    struct Source: Equatable, Sendable {
        let id: String
        /// A phone can run what is built from it for one start only. An older one would keep itself.
        let tries: Bool
    }

    struct Image: Equatable, Sendable {
        let file: URL
        let size: Int
        let sha256: String
        let version: Int
        let warnings: [String]
    }

    enum Problem: LocalizedError, Equatable {
        case said(String)
        case stopped

        var errorDescription: String? {
            switch self {
            case .said(let why): return why
            case .stopped: return "The build was stopped."
            }
        }
    }

    static let checkoutOnly = "A whole system for your phone can only be built from a VioletOS checkout. "
        + "The sources that come with Violet Agent build apps, which you can still send one at a time."

    /// Whether a folder has everything a phone image is built from; the app's bundled sources do not.
    static func isPhoneCheckout(_ root: URL) -> Bool {
        ["tools/owner_os.py", "targets/moto-g-play-2024/build.py", "system/supervisor", ".git"]
            .allSatisfy { FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path) }
    }

    /// The checkout a built file lies in (build/sel4/… of one), if any.
    static func checkout(containing file: URL) -> URL? {
        var folder = file.standardizedFileURL.deletingLastPathComponent()
        while folder.path.count > 1 {
            if isPhoneCheckout(folder) { return folder }
            folder.deleteLastPathComponent()
        }
        return nil
    }

    /// One run of the tool. `cancel` stops it and the compilers it started.
    final class Run: @unchecked Sendable {
        private let lock = NSLock()
        private let process = Process()
        private var cancelled = false

        init(checkout: URL, python: String, environment: [String: String], arguments: [String]) {
            process.executableURL = URL(fileURLWithPath: python)
            process.arguments = [checkout.appendingPathComponent("tools/owner_os.py").path] + arguments
            process.currentDirectoryURL = checkout
            process.environment = environment
            process.standardInput = FileHandle.nullDevice
        }

        func cancel() {
            lock.withLock {
                cancelled = true
                if process.isRunning { process.terminate() }
            }
        }

        /// The last object the tool printed; the ones before it go to `progress`, on a background queue.
        func result(progress: @escaping (Int, String) -> Void = { _, _ in }) async throws -> [String: Any] {
            let last = try await withCheckedThrowingContinuation { (done: CheckedContinuation<Data, Error>) in
                DispatchQueue.global(qos: .userInitiated).async { done.resume(with: Result { try self.read(progress) }) }
            }
            guard let object = (try? JSONSerialization.jsonObject(with: last)) as? [String: Any] else {
                throw Problem.said("The build ended without an answer.")
            }
            return object
        }

        private func read(_ progress: (Int, String) -> Void) throws -> Data {
            let out = Pipe(), err = Pipe()
            process.standardOutput = out
            process.standardError = err
            try lock.withLock {
                if cancelled { throw Problem.stopped }
                try process.run()
            }
            let errors = DispatchGroup()
            var tail = Data()
            errors.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                while case let piece = err.fileHandleForReading.availableData, !piece.isEmpty { tail = (tail + piece).suffix(2000) }
                errors.leave()
            }
            var pending = Data(), last = Data(), failure: String?
            func take(_ line: Data) {
                guard let o = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return }
                last = line
                if let pct = o["pct"] as? Int, let message = o["message"] as? String { progress(pct, message) }
                failure = o["error"] as? String ?? failure
            }
            while case let piece = out.fileHandleForReading.availableData, !piece.isEmpty {
                pending.append(piece)
                while let end = pending.firstIndex(of: 0x0a) {
                    take(Data(pending[..<end]))
                    pending = Data(pending[pending.index(after: end)...])
                }
            }
            take(pending)
            process.waitUntilExit()
            errors.wait()
            if lock.withLock({ cancelled }) { throw Problem.stopped }
            if let failure { throw Problem.said(failure) }
            guard process.terminationStatus == 0 else {
                let said = String(decoding: tail, as: UTF8.self).split(whereSeparator: \.isNewline).last.map(String.init)
                throw Problem.said("The build failed. " + (said ?? "It ended with status \(process.terminationStatus)."))
            }
            return last
        }
    }

    static func source(_ o: [String: Any]) throws -> Source {
        guard let id = o["source"] as? String, !id.isEmpty else { throw Problem.said("The checkout’s source could not be read.") }
        return Source(id: id, tries: o["tries"] as? Bool == true)
    }

    static func image(_ o: [String: Any]) throws -> Image {
        guard let path = o["image"] as? String, let size = o["size"] as? Int, let sha256 = o["sha256"] as? String,
              let version = o["version"] as? Int else { throw Problem.said("The build ended without an image.") }
        return Image(file: URL(fileURLWithPath: path), size: size, sha256: sha256, version: version,
                     warnings: o["warnings"] as? [String] ?? [])
    }
}
