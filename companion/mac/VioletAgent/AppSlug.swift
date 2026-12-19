// The folder name of an app written on this Mac (python/NAME, apps/NAME), which is also its name on the phone.
// A name the phone's system image already has (apps/<name> in initfs.cpio) is a built-in app: an install under it
// replaces that app's ELF in place, which a Python app cannot do ("missing 0x7F ELF magic"). So a written app
// never takes a built-in's name: "Calculator" becomes "calculator-a" next to the phone's own Calculator.
import Foundation

enum AppSlug {
    /// apps/<name> in the AArch64 and 32-bit system images (apps/open plus the system's own)
    static let builtIn: Set<String> = [
        "abi64", "agent", "arcade", "bitchat", "c64", "calculator", "chess", "community", "compass", "health",
        "home", "hypernova", "ladybird", "maps", "meld", "missions", "moonlander", "music", "myviolet", "notes",
        "pixels", "recorder", "settings", "store", "launcher", "shield",
    ]

    static let maxLength = 12

    /// lowercase a-z, 0-9, _ and -, at most 12, never a built-in's (or `reserved`) name
    static func make(from title: String, reserved: Set<String> = builtIn) -> String {
        let ascii = title.lowercased().unicodeScalars.filter {
            ($0.value >= 97 && $0.value <= 122) || ($0.value >= 48 && $0.value <= 57) || $0 == "_" || $0 == "-"
        }
        let raw = String(String.UnicodeScalarView(ascii).prefix(maxLength))
        let base = raw.isEmpty || raw == "." || raw == ".." ? "app" : raw
        guard reserved.contains(base) else { return base }
        let stem = String(base.prefix(maxLength - 2))
        for letter in "abcdefghijklmnopqrstuvwxyz" {
            let candidate = "\(stem)-\(letter)"
            if !reserved.contains(candidate) { return candidate }
        }
        return "app-\(UUID().uuidString.prefix(maxLength - 4).lowercased())"
    }
}
