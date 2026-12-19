import Foundation
import CoreFoundation

struct LeaderboardPerson: Identifiable, Hashable, Codable {
    let name: String
    var commits: Int
    let points: Int
    var id: String { name.lowercased() }
    var url: URL? { URL(string: "https://github.com/" + name) }
}

/// Matches the phone's published leaderboard, GitHub fallback, and ranking.
enum LeaderboardData {
    enum Invalid: Error { case response }
    private static func count(_ value: Any?) -> Int? {
        guard let value = value as? NSNumber,
              CFGetTypeID(value) != CFBooleanGetTypeID(),
              value.doubleValue.isFinite, value.doubleValue >= 0,
              value.doubleValue.rounded(.towardZero) == value.doubleValue,
              value.doubleValue < Double(Int.max) else { return nil }
        return value.intValue
    }
    private static func handle(_ row: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let s = row[key] as? String {
                let s = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !s.isEmpty { return s }
            }
        }
        return nil
    }
    static func ranked(_ people: [LeaderboardPerson]) -> [LeaderboardPerson] {
        people.sorted {
            if $0.points != $1.points { return $0.points > $1.points }
            if $0.commits != $1.commits { return $0.commits > $1.commits }
            return $0.name.lowercased() < $1.name.lowercased()
        }
    }
    private static func estimate(_ count: Int) -> Int {
        count > Int.max / 25 ? Int.max : count * 25
    }
    static func parse(_ data: Data) throws -> [LeaderboardPerson] {
        let root = try JSONSerialization.jsonObject(with: data)
        guard let rows = ((root as? [String: Any])?["contributors"] ?? root) as? [Any] else { throw Invalid.response }
        let people = rows.compactMap { item -> LeaderboardPerson? in
            guard let row = item as? [String: Any],
                  let name = handle(row, keys: ["handle", "name", "login"]) else { return nil }
            let commits = count(row["contributions"]) ?? count(row["n"]) ?? 0
            return LeaderboardPerson(name: name, commits: commits, points: count(row["points"]) ?? estimate(commits))
        }
        guard rows.isEmpty || !people.isEmpty else { throw Invalid.response }
        return merge(people, contributors: [])
    }
    static func parseContributors(_ data: Data) throws -> [LeaderboardPerson] {
        guard let rows = try JSONSerialization.jsonObject(with: data) as? [Any] else { throw Invalid.response }
        return merge(rows.compactMap { item in
            guard let row = item as? [String: Any],
                  (row["type"] as? String)?.lowercased() != "bot",
                  let name = handle(row, keys: ["login"]), !name.hasSuffix("[bot]") else { return nil }
            let commits = count(row["contributions"]) ?? 0
            return LeaderboardPerson(name: name, commits: commits, points: estimate(commits))
        }, contributors: [])
    }
    static func merge(_ primary: [LeaderboardPerson], contributors: [LeaderboardPerson]) -> [LeaderboardPerson] {
        var found: [String: LeaderboardPerson] = [:]
        for person in primary where found[person.id] == nil { found[person.id] = person }
        for person in contributors {
            if var existing = found[person.id] {
                existing.commits = max(existing.commits, person.commits)
                found[person.id] = existing
            } else { found[person.id] = person }
        }
        return ranked(Array(found.values))
    }
}
