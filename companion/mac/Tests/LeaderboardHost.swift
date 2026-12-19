import Foundation

@main
enum LeaderboardHost {
    static var failures = 0
    static var checks = 0
    static func check(_ condition: Bool, _ description: String, line: Int = #line) {
        checks += 1
        if !condition { failures += 1; print("FAIL \(line): \(description)") }
    }
    static func data(_ text: String) -> Data { Data(text.utf8) }
    static func main() throws {
        let ledger = try LeaderboardData.parse(data("""
        {"contributors":[
          {"handle":"AppMaker","points":120,"n":1},
          {"name":"Zero","points":0,"contributions":100},
          {"login":"Alice","points":470,"contributions":2}
        ]}
        """))
        check(ledger.map(\.name) == ["Alice", "AppMaker", "Zero"], "rank uses awarded points, including a zero award")
        check(ledger.first(where: { $0.name == "AppMaker" })?.points == 120, "standalone app bounty survives parsing")
        check(ledger.first(where: { $0.name == "AppMaker" })?.commits == 1, "ledger n is a contribution count")
        let github = try LeaderboardData.parseContributors(data("""
        [
          {"login":"aLiCe","type":"User","contributions":99},
          {"login":"Newcomer","type":"User","contributions":4},
          {"login":"helper[bot]","type":"Bot","contributions":999}
        ]
        """))
        check(github.count == 2, "GitHub bots are excluded")
        let merged = LeaderboardData.merge(ledger, contributors: github)
        check(merged.count == 4, "case-insensitive merge prevents duplicate people")
        check(merged.first(where: { $0.name.lowercased() == "alice" })?.points == 470, "GitHub count cannot replace awarded points")
        check(merged.first(where: { $0.name.lowercased() == "alice" })?.commits == 99, "GitHub updates stale contribution counts")
        check(merged.first(where: { $0.name == "AppMaker" })?.points == 120, "ledger-only contributor stays visible")
        check(merged.first(where: { $0.name == "Newcomer" })?.points == 100, "unscored contributor follows phone fallback")
        check(merged.last?.name == "Zero", "zero points stays zero after merge")

        let tied = try LeaderboardData.parse(data("""
        [{"handle":"zulu","points":50,"n":2},{"handle":"Beta","points":50,"n":3},{"handle":"alpha","points":50,"n":2}]
        """))
        check(tied.map(\.name) == ["Beta", "alpha", "zulu"], "ties use contributions then case-insensitive handle")
        check(LeaderboardData.merge(ledger, contributors: []).map(\.points) == ledger.map(\.points), "ledger survives GitHub failure")
        check(LeaderboardData.merge([], contributors: github).count == github.count, "GitHub alone can provide fallback")
        for invalid in ["{}", "{", "null", #"{"contributors":{}}"#] {
            do {
                _ = try LeaderboardData.parse(data(invalid))
                check(false, "malformed ledger must fail: \(invalid)")
            } catch { check(true, "malformed ledger rejected") }
        }

        let partial = try LeaderboardData.parse(data("""
        {"contributors":[null,{},{"handle":"  ","points":200},{"handle":"  Real  ","points":70,"n":2}]}
        """))
        check(partial.map(\.name) == ["Real"], "skip invalid rows without hiding valid contributors")
        let missing = try LeaderboardData.parse(data("""
        [{"handle":"Unscored","n":4},{"handle":"Zero","points":0,"n":20},{"handle":"Bool","points":true,"n":1}]
        """))
        check(missing.first(where: { $0.name == "Unscored" })?.points == 100, "absent points follow phone estimate")
        check(missing.first(where: { $0.name == "Bool" })?.points == 25, "JSON true cannot masquerade as a point")
        check(try LeaderboardData.parse(data("[]")).isEmpty, "empty ledger is valid")
        let wireCache = try JSONSerialization.data(withJSONObject: ["contributors": ledger.map {
            ["handle": $0.name, "contributions": $0.commits, "points": $0.points] as [String: Any]
        }])
        check(try LeaderboardData.parse(wireCache) == ledger, "persisted app cache preserves zero and bounty points")

        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../..").standardizedFileURL
        let published = try Data(contentsOf: root.appendingPathComponent("docs/leaderboard.json"))
        let rows = try LeaderboardData.parse(published)
        let document = try JSONSerialization.jsonObject(with: published) as! [String: Any]
        check(rows.count == document["total_contributors"] as? Int, "published board contributor count")
        check(rows.reduce(0) { $0 + $1.points } == document["total_points"] as? Int, "published board uses actual ledger totals")
        let cached = try JSONDecoder().decode([LeaderboardPerson].self, from: JSONEncoder().encode(rows))
        check(cached == rows, "last good board survives cache roundtrip")
        let updated = try LeaderboardData.parse(data(#"{"contributors":[{"handle":"AppMaker","points":240,"n":2}]}"#))
        check(LeaderboardData.merge(updated, contributors: github).first(where: { $0.name == "AppMaker" })?.points == 240, "next successful response replaces old award")
        print("LeaderboardHost: \(checks) checks, \(failures) failures")
        exit(failures == 0 ? 0 : 1)
    }
}
