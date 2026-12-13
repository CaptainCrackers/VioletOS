import Foundation

@main
struct WhatsNewHost {
    static func main() throws {
        var checks = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if !value { fatalError("FAIL: \(label)") }
        }
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("violet-whatsnew-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        var fresh = WhatsNewHistory(support: base, current: "1.3.7", established: false)
        check(!fresh.owesPresentation, "fresh install silently seeds")
        fresh = WhatsNewHistory(support: base, current: "1.3.7", established: true)
        check(!fresh.owesPresentation, "relaunch retains fresh seed")
        var upgrade = WhatsNewHistory(support: base, current: "1.3.9", established: true)
        check(upgrade.owesPresentation, "skipped versions show current notes")
        check(WhatsNewHistory(support: base, current: "1.3.9", established: true).owesPresentation, "undismissed survives restart")
        upgrade.dismiss()
        check(!WhatsNewHistory(support: base, current: "1.3.9", established: true).owesPresentation, "dismissed survives restart")
        var downgrade = WhatsNewHistory(support: base, current: "1.3.7", established: true)
        check(!downgrade.owesPresentation, "downgrade quiet")
        downgrade.dismiss()
        check(downgrade.record.highestVersion == "1.3.9", "downgrade cannot reduce watermark")
        check(!WhatsNewHistory(support: base, current: "1.3.9", established: true).owesPresentation, "reupgrade quiet")
        let legacyDir = base.appendingPathComponent("legacy")
        try FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)
        check(!WhatsNewHistory.establishedProfile(at: legacyDir), "empty support is fresh")
        try Data(#"{"done":false}"#.utf8).write(to: legacyDir.appendingPathComponent("onboarding.json"))
        check(!WhatsNewHistory.establishedProfile(at: legacyDir), "incomplete onboarding is fresh")
        try Data(#"{"done":true}"#.utf8).write(to: legacyDir.appendingPathComponent("onboarding.json"))
        check(WhatsNewHistory.establishedProfile(at: legacyDir), "completed public onboarding migrates")
        var legacy = WhatsNewHistory(support: legacyDir, current: "1.3.7", established: WhatsNewHistory.establishedProfile(at: legacyDir))
        check(legacy.owesPresentation, "public 1.3.6 without marker shows upgrade")
        legacy.dismiss()
        check(!WhatsNewHistory(support: legacyDir, current: "1.3.7", established: true).owesPresentation, "legacy dismissed retained")
        let isolated = base.appendingPathComponent("other-profile")
        check(!WhatsNewHistory(support: isolated, current: "1.3.7", established: false).owesPresentation, "other profile fresh")
        try Data("broken".utf8).write(to: legacy.file)
        check(!WhatsNewHistory(support: legacyDir, current: "1.3.7", established: true).owesPresentation, "corrupt history seeds safely")
        check(MacReleaseVersion("1.10.0")! > MacReleaseVersion("1.9.9")!, "numeric ordering")
        check(MacReleaseVersion("1.3.7-beta") == nil && MacReleaseVersion("1..3") == nil, "invalid release versions")
        let object: [String: Any] = ["schema":1,"product":"mac","version":"1.3.7","build":"15","date":"12 December","features":[["title":"Your apps","line":"Manage your apps in Settings.","mark":"settings"]]]
        func load(_ object: [String: Any], images: Bool = true) throws -> MacReleaseNotes? {
            MacReleaseNotes.load(data: try JSONSerialization.data(withJSONObject: object), version: "1.3.7", build: "15", hasImage: { _ in images })
        }
        check(try load(object) != nil, "actual schema reads offline")
        var changed = object; changed["version"] = "1.3.6"
        check(try load(changed) == nil, "stale version refused")
        changed = object; changed["build"] = "14"
        check(try load(changed) == nil, "stale build refused")
        check(try load(object, images: false) == nil, "missing art refused")
        changed = object; changed["features"] = []
        check(try load(changed)?.features.isEmpty == true, "empty notes safe")
        changed = object; changed["features"] = Array(repeating: ["title":"Old","line":"Old feature.","mark":"settings"], count:4)
        check(try load(changed) == nil, "too many items refused")
        changed = object; changed["features"] = [["title":"Old","line":"Old feature.","mark":"../settings"]]
        check(try load(changed) == nil, "unrecognized marker refused")
        check(MacReleaseNotes.load(data: Data("{".utf8), version:"1.3.7", build:"15", hasImage: { _ in true }) == nil, "malformed notes safe")
        check(MacReleaseNotes.load(data: nil, version:"1.3.7", build:"15", hasImage: { _ in true }) == nil, "missing notes safe")
        changed = object; changed["features"] = [["title":"  ","line":"Fine.","mark":"settings"]]
        check(try load(changed) == nil, "whitespace title refused")
        changed = object; changed["features"] = Array(repeating: ["title":"Same","line":"Same feature.","mark":"settings"], count:2)
        check(try load(changed) == nil, "duplicate features refused")
        let racingDir = base.appendingPathComponent("same-profile")
        var older = WhatsNewHistory(support: racingDir, current: "1.3.7", established: false)
        var newer = WhatsNewHistory(support: racingDir, current: "1.4.0", established: true)
        newer.dismiss()
        older.dismiss()
        older.synchronize()
        check(older.record.highestVersion == "1.4.0" && older.record.dismissedVersion == "1.4.0", "stale process cannot overwrite newer dismissal")
        let parallel = base.appendingPathComponent("parallel")
        var first = WhatsNewHistory(support: parallel, current: "1.3.7", established: true)
        var second = WhatsNewHistory(support: parallel, current: "1.3.7", established: true)
        first.dismiss(); second.synchronize()
        check(!second.owesPresentation, "other process dismissal prevents repeat")
        let liveDir = base.appendingPathComponent("controller")
        _ = WhatsNewHistory(support: liveDir, current: "1.3.6", established: false)
        let goodData = try JSONSerialization.data(withJSONObject: object)
        let controller = WhatsNewController(support: liveDir, version: "1.3.7", build: "15", data: goodData, hasImage: { _ in true })
        controller.foreground(eligible: false)
        check(!controller.presented, "actual controller defers background/blocked foreground")
        controller.foreground(eligible: true)
        check(controller.presented, "actual controller offers real upgrade when eligible")
        controller.dismiss()
        controller.foreground(eligible: true)
        check(!controller.presented, "actual controller offers once per session")
        let relaunched = WhatsNewController(support: liveDir, version: "1.3.7", build: "15", data: goodData, hasImage: { _ in true })
        relaunched.foreground(eligible: true)
        check(!relaunched.presented, "actual controller dismissal survives relaunch")
        relaunched.reopen()
        check(relaunched.presented, "actual controller supports manual reopening")
        relaunched.dismiss()
        let noNotes = WhatsNewController(support: liveDir, version: "1.3.8", build: "16", data: nil, hasImage: { _ in true })
        noNotes.foreground(eligible: true)
        check(!noNotes.presented && noNotes.notes == nil, "actual controller skips unavailable notes automatically")
        noNotes.reopen()
        check(noNotes.presented, "unavailable notes remain manually reachable")
        print("WhatsNewHost: \(checks) checks passed")
    }
}
