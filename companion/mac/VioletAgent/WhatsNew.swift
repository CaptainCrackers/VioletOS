// Offline release notes and per-profile upgrade history. Foundation only for host regression tests.
import Foundation
import Darwin

struct MacReleaseNotes: Decodable, Equatable {
    struct Feature: Decodable, Equatable {
        let title: String
        let line: String
        let mark: String
    }
    let schema: Int
    let product: String
    let version: String
    let build: String
    let date: String
    let features: [Feature]

    static let marks: Set<String> = ["tree", "music", "recorder", "calculator", "compass", "notes", "maps", "arcade", "health", "pixels", "store", "settings", "community", "browser", "weather", "messages", "camera", "clock", "calendar", "chess", "dice", "meld", "missions", "moonlander", "hypernova", "orbit", "stack", "bastion", "skybreak", "violetcity", "scorekeeper", "myviolet", "build", "plant", "bluetooth"]

    private static func clean(_ text: String) -> Bool {
        !text.isEmpty && text == text.trimmingCharacters(in: .whitespacesAndNewlines)
            && !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    }

    static func load(data: Data?, version: String, build: String, hasImage: (String) -> Bool) -> MacReleaseNotes? {
        guard let data, data.count <= 65_536,
              let notes = try? JSONDecoder().decode(Self.self, from: data),
              notes.schema == 1, notes.product == "mac", notes.version == version, notes.build == build,
              MacReleaseVersion(version) != nil, Self.clean(notes.date), notes.date.count <= 40,
              notes.features.count <= 3, Set(notes.features.map { $0.title.lowercased() }).count == notes.features.count else { return nil }
        for item in notes.features {
            guard Self.clean(item.title), item.title.split(separator: " ").count <= 4, item.title.count <= 60,
                  Self.clean(item.line), item.line.count <= 75,
                  !item.title.contains(where: { $0.isNewline || $0.isASCII && $0.asciiValue! < 32 }),
                  !item.line.contains(where: { $0.isNewline || $0.isASCII && $0.asciiValue! < 32 }),
                  marks.contains(item.mark), hasImage(item.mark) else { return nil }
        }
        return notes
    }
}

struct MacReleaseVersion: Comparable, Equatable {
    let parts: [Int]
    init?(_ raw: String) {
        let fields = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard (2...3).contains(fields.count), fields.allSatisfy({ !$0.isEmpty && $0.allSatisfy({ $0.isASCII && $0.isNumber }) }),
              fields.allSatisfy({ Int($0) != nil }) else { return nil }
        parts = fields.map { Int($0)! } + Array(repeating: 0, count: 3 - fields.count)
    }
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.parts.lexicographicallyPrecedes(rhs.parts) }
}

struct WhatsNewRecord: Codable, Equatable {
    var highestVersion: String
    var dismissedVersion: String?
}

struct WhatsNewHistory {
    let file: URL
    let current: String
    private(set) var record: WhatsNewRecord
    private(set) var owesPresentation: Bool

    /// Capture before onboarding or chats create their first files. Shared model/auth caches never imply prior use.
    static func establishedProfile(at support: URL) -> Bool {
        if let data = try? Data(contentsOf: support.appendingPathComponent("onboarding.json")),
           let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any], value["done"] as? Bool == true { return true }
        for name in ["chats.json", "mac-chat/current-chat.json", "mac-chat/chats.json"] {
            if let data = try? Data(contentsOf: support.appendingPathComponent(name)),
               let object = try? JSONSerialization.jsonObject(with: data) {
                if let list = object as? [Any], !list.isEmpty { return true }
                if let dict = object as? [String: Any], !dict.isEmpty { return true }
            }
        }
        return false
    }

    init(support: URL, current: String, established: Bool) {
        self.file = support.appendingPathComponent("whats-new-state.json")
        self.current = current
        let existed = FileManager.default.fileExists(atPath: file.path)
        let previous = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(WhatsNewRecord.self, from: $0) }
        let cur = MacReleaseVersion(current)
        if let previous, let highest = MacReleaseVersion(previous.highestVersion), let cur {
            record = previous
            owesPresentation = cur >= highest && previous.dismissedVersion.flatMap(MacReleaseVersion.init).map { cur > $0 } == true
            if cur > highest { record.highestVersion = current; owesPresentation = true }
        } else {
            // 1.3.6 shipped before this history file. Local usage migrates that public release once.
            let legacy = !existed && established && cur.map { $0 > MacReleaseVersion("1.3.6")! } == true
            record = WhatsNewRecord(highestVersion: current, dismissedVersion: legacy ? "1.3.6" : current)
            owesPresentation = legacy
        }
        save()
    }

    mutating func dismiss() {
        guard let cur = MacReleaseVersion(current), let high = MacReleaseVersion(record.highestVersion), cur >= high else { return }
        record.dismissedVersion = current
        owesPresentation = false
        save()
    }

    mutating func synchronize() { save() }

    private mutating func save() {
        guard MacReleaseVersion(record.highestVersion) != nil else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = Darwin.open(file.path + ".lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        defer { Darwin.close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { return }
        defer { flock(fd, LOCK_UN) }
        if let data = try? Data(contentsOf: file), let disk = try? JSONDecoder().decode(WhatsNewRecord.self, from: data) {
            if let highest = MacReleaseVersion(disk.highestVersion), highest > MacReleaseVersion(record.highestVersion)! {
                record.highestVersion = disk.highestVersion
            }
            if let dismissed = disk.dismissedVersion, let value = MacReleaseVersion(dismissed),
               record.dismissedVersion.flatMap(MacReleaseVersion.init).map({ value > $0 }) ?? true {
                record.dismissedVersion = dismissed
            }
        }
        if let data = try? JSONEncoder().encode(record) { try? data.write(to: file, options: .atomic) }
        if let cur = MacReleaseVersion(current), let high = MacReleaseVersion(record.highestVersion) {
            owesPresentation = cur >= high && record.dismissedVersion.flatMap(MacReleaseVersion.init).map { cur > $0 } == true
        }
    }
}
