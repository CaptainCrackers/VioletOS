// The signed description of a system this Mac built for its owner's phone: the first 224
// bytes of the manifest sector the phone writes after the image (system/package-manager/
// ota.rs, key ID 3). The first 128 are the same as in an official update. The rest
// carries this Mac's public key and name, which the phone shows its owner before it
// installs anything: no phone trusts the key on its own.
import CryptoKit
import Foundation

enum OwnerOSBundle {
    static let keyID: UInt32 = 3
    static let sector = 512
    static let manifestBytes = 224
    static let signedBytes = 64
    static let nameBytes = 24
    private static let layoutAndroidV4: UInt32 = 3

    enum Problem: LocalizedError, Equatable {
        case image(String)
        case key

        var errorDescription: String? {
            switch self {
            case .image(let why): return why
            case .key: return "This Mac’s signing key could not sign the system."
            }
        }
    }

    /// A Mac's name as the phone can show it: up to 24 printable ASCII characters.
    static func cleanName(_ raw: String) -> String {
        let plain = raw.replacingOccurrences(of: "[\u{2018}\u{2019}]", with: "'", options: .regularExpression)
        let latin = plain.applyingTransform(StringTransform("Any-Latin; Latin-ASCII"), reverse: false) ?? plain
        let printable = latin.unicodeScalars.map { (0x20...0x7e).contains($0.value) ? Character($0) : " " }
        let words = String(printable).split(separator: " ").joined(separator: " ")
        let name = words.prefix(nameBytes).trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? "Your Mac" : name
    }

    /// The code both screens show for a key: the first 4 bytes of its SHA-256.
    static func keyCode(publicKey: Data) -> String {
        let hex = SHA256.hash(data: publicKey).prefix(4).map { String(format: "%02X", $0) }.joined()
        return "\(hex.prefix(4))-\(hex.suffix(4))"
    }

    /// `publicKey` is the 65-byte point; `sign` returns the raw r‖s over SHA-256 of its argument.
    static func manifest(version: Int, size: Int, sha256: Data, name: String, publicKey: Data,
                         sign: (Data) throws -> Data) throws -> Data {
        guard (1...999_999_999).contains(version) else { throw Problem.image("The system has no usable version.") }
        guard size > 0, size.isMultiple(of: sector), size <= Int(UInt32.max) - sector, sha256.count == 32 else {
            throw Problem.image("The system image is damaged.")
        }
        guard publicKey.count == 65, publicKey.first == 0x04 else { throw Problem.key }
        var out = Data("VOT1".utf8)
        for word in [keyID, UInt32(version)] { append(word, to: &out) }
        out.append(Data("FOGO".utf8))
        for word in [layoutAndroidV4, UInt32(size), 0, 0] { append(word, to: &out) }
        out.append(sha256)
        let signature = try sign(out)
        guard signature.count == 64,
              let key = try? P256.Signing.PublicKey(x963Representation: publicKey),
              let parsed = try? P256.Signing.ECDSASignature(rawRepresentation: signature),
              key.isValidSignature(parsed, for: out) else { throw Problem.key }
        out.append(signature)
        let shown = Data(cleanName(name).utf8)
        out.append(Data("OWN1".utf8))
        out.append(publicKey)
        out.append(UInt8(shown.count))
        out.append(shown)
        out.append(Data(count: manifestBytes - out.count))
        return out
    }

    /// Length and SHA-256 of a file, a piece at a time.
    static func measure(_ url: URL) throws -> (size: Int, sha256: Data) {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256(), size = 0
        while let piece = try autoreleasepool(invoking: { try file.read(upToCount: 1 << 20) }), !piece.isEmpty {
            hash.update(data: piece)
            size += piece.count
        }
        return (size, Data(hash.finalize()))
    }

    private static func append(_ word: UInt32, to out: inout Data) {
        withUnsafeBytes(of: word.littleEndian) { out.append(contentsOf: $0) }
    }
}
