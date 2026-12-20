import Foundation

@main enum ModSourceHost {
    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("violet-mod-test-" + UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("original")
        try fm.createDirectory(at: source.appendingPathComponent("src"), withIntermediateDirectories: true)
        try "[package]\nname = \"counter\"\n".write(to: source.appendingPathComponent("Cargo.toml"), atomically: true, encoding: .utf8)
        try "Counter".write(to: source.appendingPathComponent("app.txt"), atomically: true, encoding: .utf8)
        try "Copyright Original Author".write(to: source.appendingPathComponent("LICENSE"), atomically: true, encoding: .utf8)
        try "secret".write(to: source.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        try fm.createDirectory(at: source.appendingPathComponent("saves"), withIntermediateDirectories: true)
        try "100".write(to: source.appendingPathComponent("saves/score"), atomically: true, encoding: .utf8)
        try "/data/counter".write(to: source.appendingPathComponent("src/main.rs"), atomically: true, encoding: .utf8)
        let copy = root.appendingPathComponent("mod")
        try ModSource.copy(source: source, destination: copy, package: "mod123", original: "counter", title: "Counter Mod")
        precondition(try! String(contentsOf: source.appendingPathComponent("app.txt"), encoding: .utf8) == "Counter")
        precondition(try! String(contentsOf: copy.appendingPathComponent("app.txt"), encoding: .utf8) == "Counter Mod")
        precondition(try! String(contentsOf: copy.appendingPathComponent("Cargo.toml"), encoding: .utf8).contains("mod123"))
        precondition(try! String(contentsOf: copy.appendingPathComponent("LICENSE"), encoding: .utf8) == "Copyright Original Author")
        precondition(try! String(contentsOf: source.appendingPathComponent("src/main.rs"), encoding: .utf8) == "/data/counter")
        precondition(try! String(contentsOf: copy.appendingPathComponent("src/main.rs"), encoding: .utf8) == "/data/mod123")
        precondition(!fm.fileExists(atPath: copy.appendingPathComponent(".env").path))
        precondition(!fm.fileExists(atPath: copy.appendingPathComponent("saves").path))
        do { try ModSource.copy(source: source, destination: copy, package: "mod456", original: "counter", title: "Again"); fatalError("overwrite allowed") } catch {}
        try fm.createSymbolicLink(at: source.appendingPathComponent("src/escape"), withDestinationURL: source.appendingPathComponent(".env"))
        let rejected = root.appendingPathComponent("rejected")
        do { try ModSource.copy(source: source, destination: rejected, package: "mod456", original: "counter", title: "Again"); fatalError("symlink allowed") } catch {}
        precondition(!fm.fileExists(atPath: rejected.path))
        let builtIn = root.appendingPathComponent("apps/open/store")
        let shared = root.appendingPathComponent("apps/open/myviolet/src")
        try fm.createDirectory(at: builtIn.appendingPathComponent("src"), withIntermediateDirectories: true)
        try fm.createDirectory(at: shared, withIntermediateDirectories: true)
        try "pub fn present() {}".write(to: shared.appendingPathComponent("mine.rs"), atomically: true, encoding: .utf8)
        try "#[path = \"../../myviolet/src/mine.rs\"]\nmod mine;".write(to: builtIn.appendingPathComponent("src/main.rs"), atomically: true, encoding: .utf8)
        try "[package]\nname = \"store\"".write(to: builtIn.appendingPathComponent("Cargo.toml"), atomically: true, encoding: .utf8)
        let localShared = root.appendingPathComponent("store-copy")
        try ModSource.copy(source: builtIn, destination: localShared, package: "modstore", original: "store", title: "Store Mod")
        precondition(try! String(contentsOf: localShared.appendingPathComponent("src/main.rs"), encoding: .utf8) == "#[path = \"_shared/myviolet/mine.rs\"]\nmod mine;")
        precondition(fm.fileExists(atPath: localShared.appendingPathComponent("src/_shared/myviolet/mine.rs").path))
        let untrusted = root.appendingPathComponent("untrusted")
        try fm.copyItem(at: builtIn, to: untrusted)
        do { try ModSource.copy(source: untrusted, destination: root.appendingPathComponent("refused"), package: "modbad", original: "store", title: "Bad"); fatalError("untrusted sibling read allowed") } catch {}
        print("ModSource: independent identity, author credit, original preserved, secrets/saves excluded, collisions/symlinks rejected")
    }
}
