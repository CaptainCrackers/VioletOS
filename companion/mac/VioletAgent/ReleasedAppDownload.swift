import Foundation

/// Downloads a published native app without running build scripts or extracting archives.
enum ReleasedAppDownload {
    static let limit = 32 << 20
    static func validate(_ bytes: Data, expectedSize: Int) throws {
        guard expectedSize > 0, expectedSize <= limit, bytes.count == expectedSize else {
            throw Failure("The release download is incomplete or too large. Try again.")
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
    static func download(url: URL, expectedSize: Int, into directory: URL) async throws -> URL {
        guard expectedSize > 0, expectedSize <= limit else { throw Failure("This release is too large.") }
        var request = URLRequest(url: url, timeoutInterval: 60)
        request.setValue("Violet-Agent", forHTTPHeaderField: "User-Agent")
        let (temporary, response) = try await URLSession.shared.download(for: request)
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw Failure("GitHub could not download this release. Try again.")
        }
        let size = try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size == expectedSize, size <= limit else { throw Failure("The release download is incomplete or too large. Try again.") }
        try validate(Data(contentsOf: temporary), expectedSize: expectedSize)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent(UUID().uuidString + ".elf")
        try FileManager.default.moveItem(at: temporary, to: destination)
        return destination
    }
}
