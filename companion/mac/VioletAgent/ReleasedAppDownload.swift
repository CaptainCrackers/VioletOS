import Foundation

/// Downloads a published app without running build scripts or extracting archives.
enum ReleasedAppDownload {
    static let limit = 32 << 20
    static func validate(_ bytes: Data, expectedSize: Int, python: Bool = false) throws {
        guard expectedSize > 0, expectedSize <= limit, bytes.count == expectedSize else {
            throw Failure("The release download is incomplete or too large. Try again.")
        }
        if python {
            var script = bytes
            if bytes.suffix(4) == Data("VMF1".utf8) {
                guard bytes.count >= 6 else { throw Failure("This release has an invalid Python manifest.") }
                let offset = bytes.count - 6
                let length = Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
                guard length < offset, let manifest = String(data: bytes[(offset - length)..<offset], encoding: .utf8),
                      manifest.split(whereSeparator: \.isNewline).allSatisfy({ line in
                          let field = line.prefix { $0 != "#" }.trimmingCharacters(in: .whitespaces)
                          return field.isEmpty || (field.firstIndex(of: ":").map { !field[..<$0].trimmingCharacters(in: .whitespaces).isEmpty } ?? false)
                      }) else { throw Failure("This release has an invalid Python manifest.") }
                script = Data(bytes[..<(offset - length)])
            }
            guard bytes.count <= 8 << 20, let text = String(data: script, encoding: .utf8),
                  !script.contains(0), let first = text.components(separatedBy: "\n").first,
                  ["#!/bin/python3", "#!/usr/bin/env python3"].contains(first.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                throw Failure("This release is not a standalone Violet Python app.")
            }
            return
        }
        // ELF64, little endian, AArch64. The install pipeline also checks the manifest.
        guard bytes.count >= 64, bytes.starts(with: Data([0x7f, 0x45, 0x4c, 0x46])),
              bytes[4] == 2, bytes[5] == 1, bytes[18] == 183, bytes[19] == 0 else {
            throw Failure("This release is not a native AArch64 Violet app.")
        }
    }
    struct Failure: LocalizedError {
        var errorDescription: String? { message }
        let message: String
        init(_ message: String) { self.message = message }
    }
    static func download(url: URL, expectedSize: Int, into directory: URL, python: Bool = false) async throws -> URL {
        guard expectedSize > 0, expectedSize <= limit else { throw Failure("This release is too large.") }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        request.setValue("Violet-Agent", forHTTPHeaderField: "User-Agent")
        let (temporary, response) = try await URLSession.shared.download(for: request)
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw Failure("GitHub could not download this release. Try again.")
        }
        let size = try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size == expectedSize, size <= limit else { throw Failure("The release download is incomplete or too large. Try again.") }
        try validate(Data(contentsOf: temporary), expectedSize: expectedSize, python: python)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent(UUID().uuidString + (python ? ".py" : ".elf"))
        try FileManager.default.moveItem(at: temporary, to: destination)
        return destination
    }
}
