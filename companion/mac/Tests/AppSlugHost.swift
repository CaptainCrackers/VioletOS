// An app written on this Mac never takes the name of an app built into the phone: under that name the install
// replaces the built-in's ELF in place, which a Python app cannot ("missing 0x7F ELF magic", Calculator, 18 Dec).
import Foundation

@main
enum AppSlugHost {
    static var failures = 0
    static func check(_ ok: Bool, _ what: String, line: Int = #line) {
        if !ok { failures += 1; print("FAIL line \(line): \(what)") }
    }

    static func main() {
        let calc = AppSlug.make(from: "Calculator")
        check(calc == "calculator-a", "Calculator is named \(calc)")
        check(AppSlug.make(from: "Tip Splitter") == "tipsplitter", "an ordinary title keeps its name")
        check(AppSlug.make(from: "!!!") == "app", "a title with no letters is app")
        check(AppSlug.make(from: "Settings") != "settings", "Settings is not settings")
        check(AppSlug.make(from: "Calculator", reserved: AppSlug.builtIn.union(["calculator-a"])) == "calculator-b",
              "the next free letter")
        // every app in apps/open is a built-in on the phone: the list here follows the tree
        let open = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../apps/open").standardizedFileURL
        let names = (try? FileManager.default.contentsOfDirectory(atPath: open.path)) ?? []
        check(names.contains("calculator"), "apps/open was read at \(open.path)")
        for name in names where !name.hasPrefix(".") {
            check(AppSlug.builtIn.contains(name), "apps/open/\(name) is missing from AppSlug.builtIn")
            let slug = AppSlug.make(from: name)
            check(!AppSlug.builtIn.contains(slug) && slug.count <= 12, "\(name) becomes \(slug)")
        }
        print(failures == 0 ? "AppSlugHost: ok" : "AppSlugHost: \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
