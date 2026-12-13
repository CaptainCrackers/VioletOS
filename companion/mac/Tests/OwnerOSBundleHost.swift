// Host test for OwnerOSBundle.swift: the manifest bytes, against a fixture tools/test_owner_os.py
// checks with the phone's rules (tools/ota_bundle.py), the key code, and the name the phone shows.
//
// `--write-fixture` makes the fixture again with a new key, which is then thrown away.
import CryptoKit
import Foundation

private struct Fixture: Codable {
    let name: String
    let version: Int
    let image_bytes: Int
    let key_code: String
    let manifest: String
}

private struct Failure: Error, CustomStringConvertible { let description: String }
private func check(_ ok: Bool, _ what: String) throws { if !ok { throw Failure(description: what) } }

private func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }
private func unhex(_ s: String) -> Data {
    let b = Array(s)
    return Data(stride(from: 0, to: b.count, by: 2).compactMap { UInt8(String(b[$0..<$0 + 2]), radix: 16) })
}
private func image(_ count: Int) -> Data { Data((0..<count).map { UInt8(truncatingIfNeeded: $0 * 7) }) }

private func fails(_ body: () throws -> Data) -> Bool { (try? body()) == nil }

private func run() throws {
    let path = URL(fileURLWithPath: "companion/mac/Tests/owner_os_manifest.json")
    let key = P256.Signing.PrivateKey()
    let point = key.publicKey.x963Representation
    let sign: (Data) throws -> Data = { try key.signature(for: $0).rawRepresentation }
    if CommandLine.arguments.contains("--write-fixture") {
        let data = image(1536)
        let name = "Ada's MacBook Pro"
        let m = try OwnerOSBundle.manifest(version: 12, size: data.count, sha256: Data(SHA256.hash(data: data)),
                                           name: name, publicKey: point, sign: sign)
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try (e.encode(Fixture(name: name, version: 12, image_bytes: data.count,
                              key_code: OwnerOSBundle.keyCode(publicKey: point), manifest: hex(m))) + Data("\n".utf8)).write(to: path)
        return
    }

    let f = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: path))
    let known = unhex(f.manifest)
    let data = image(f.image_bytes)
    let digest = Data(SHA256.hash(data: data))
    let knownPoint = known.subdata(in: 132..<197)
    // The fixture's signature stands in for its key, so every byte must come out the same.
    let again = try OwnerOSBundle.manifest(version: f.version, size: data.count, sha256: digest, name: f.name,
                                           publicKey: knownPoint) { signed in
        try check(signed == known.prefix(64), "The signed bytes changed")
        return known.subdata(in: 64..<128)
    }
    try check(again == known && known.count == 224, "The manifest changed")
    try check(OwnerOSBundle.keyCode(publicKey: knownPoint) == f.key_code, "The key code changed")
    try check(known.subdata(in: 128..<132) == Data("OWN1".utf8) && known[197] == UInt8(f.name.utf8.count), "Owner block")

    let fresh = try OwnerOSBundle.manifest(version: 1, size: 512, sha256: digest, name: "", publicKey: point, sign: sign)
    try check(fresh[197] == 8 && fresh.subdata(in: 198..<222) == Data("Your Mac".utf8) + Data(count: 16), "Default name")
    let other = P256.Signing.PrivateKey()
    for bad in [
        fails { try OwnerOSBundle.manifest(version: 0, size: 512, sha256: digest, name: "a", publicKey: point, sign: sign) },
        fails { try OwnerOSBundle.manifest(version: 1, size: 513, sha256: digest, name: "a", publicKey: point, sign: sign) },
        fails { try OwnerOSBundle.manifest(version: 1, size: 0, sha256: digest, name: "a", publicKey: point, sign: sign) },
        fails { try OwnerOSBundle.manifest(version: 1, size: 512, sha256: Data(), name: "a", publicKey: point, sign: sign) },
        fails { try OwnerOSBundle.manifest(version: 1, size: 512, sha256: digest, name: "a", publicKey: point.dropLast(), sign: sign) },
        // Signed by another key than the one it names.
        fails { try OwnerOSBundle.manifest(version: 1, size: 512, sha256: digest, name: "a", publicKey: point) {
            try other.signature(for: $0).rawRepresentation
        } },
    ] { try check(bad, "A bad manifest was made") }

    for (raw, shown) in [
        ("Farb\u{2019}s MacBook Pro", "Farb's MacBook Pro"), ("  Zoë\u{0000}\n Mac ", "Zoe Mac"), ("東京", "dong jing"),
        ("🚀", "Your Mac"), ("", "Your Mac"), ("abcdefghijklmnopqrstuvw xyz", "abcdefghijklmnopqrstuvw"),
        (String(repeating: "é", count: 40), String(repeating: "e", count: 24)),
    ] {
        let name = OwnerOSBundle.cleanName(raw)
        try check(name == shown, "\(raw) became \(name), not \(shown)")
        try check(name.utf8.count <= 24 && name.utf8.allSatisfy { (0x20...0x7e).contains($0) }, "Unprintable name")
    }

    let file = FileManager.default.temporaryDirectory.appendingPathComponent("owner-os-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: file) }
    let big = image(2 * (1 << 20) + 512)
    try big.write(to: file)
    let measured = try OwnerOSBundle.measure(file)
    try check(measured.size == big.count && measured.sha256 == Data(SHA256.hash(data: big)), "File digest")
}

@main
struct OwnerOSBundleHost {
    static func main() {
        do {
            try run()
            print("OwnerOSBundleHost: ALL PASSED")
        } catch {
            print("FAIL: \(error)")
            exit(1)
        }
    }
}
