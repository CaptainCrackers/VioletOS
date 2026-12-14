// Unified conversation store shared across the Mac app, bundled VioletOS emulator,
// and any paired physical Violet phone(s). Kept in `<support>/chats.json`, with a
// one-time deduplicated migration from legacy `phones/*/chats.json` and `mac-chat/*`.
// Foundation + Combine only so standalone host tests can compile it directly.
import Combine
import Foundation

struct SavedLine: Codable, Equatable {
    let user: Bool
    let text: String
    var at: Date? = nil
    var sourceKey: String? = nil
    var lineID: String? = nil
    /// When it was first said, kept when a chat taken up again is dated anew: whose ChatGPT account it belongs to.
    var saidAt: Date? = nil
    /// Nil when nobody knows: such a line is never taken for this account's once the account has changed.
    var said: Date? { saidAt ?? at }

    init(
        user: Bool,
        text: String,
        at: Date? = nil,
        sourceKey: String? = nil,
        lineID: String? = nil,
        saidAt: Date? = nil
    ) {
        self.user = user
        self.text = text
        self.at = at
        self.sourceKey = sourceKey
        self.lineID = lineID
        self.saidAt = saidAt
    }

    /// One line kept in two places was said when the older of them says.
    static func firstSaid(_ a: Date?, _ b: Date?) -> Date? { [a, b].compactMap { $0 }.min() }

    func matchesContent(_ other: SavedLine) -> Bool {
        user == other.user && text == other.text
    }
}

struct UnifiedChatSourceLine: Equatable {
    let id: String
    let user: Bool
    let text: String
    let at: Date
    let sourceKey: String
    /// when it was first said, when that is not `at`
    var saidAt: Date? = nil
}

struct ChatRecord: Codable, Identifiable, Equatable {
    let id: UUID
    var title: String
    let started: Date
    let ended: Date
    let lines: [SavedLine]
    /// The mission this chat took on, if any.
    var mission: String? = nil
}

final class ChatStore: ObservableObject {
    @Published private(set) var chats: [ChatRecord] = []
    /// Active (not-yet-archived) unified conversation across Mac, emulator, and physical Violet.
    @Published private(set) var live: ChatRecord? = nil
    /// The current chat holds what was said since this moment.
    @Published private(set) var since: Date = .distantPast
    /// The mission the current chat has taken on.
    @Published private(set) var mission: String?
    /// Custom title assigned to the active current chat via Rename.
    @Published private(set) var currentTitleOverride: String? = nil

    private let file: URL?
    private var restoredLiveLines: [SavedLine] = []
    private var reopenedLineCount: Int = 0
    private var sourceLines: [String: [UnifiedChatSourceLine]] = [:]

    private struct Saved: Codable {
        var chats: [ChatRecord]
        var since: Date
        var mission: String?
        var live: ChatRecord? = nil
        var currentTitleOverride: String? = nil
    }

    private struct LegacyMacLine: Decodable {
        let id: String
        let user: Bool
        let text: String
        let at: Date
    }

    private static var supportStores: [String: ChatStore] = [:]

    /// One unified store per Application Support directory.
    static func forSupport(_ support: URL) -> ChatStore {
        let key = support.standardizedFileURL.path
        if let existing = supportStores[key] { return existing }
        let store = ChatStore(folder: support)
        supportStores[key] = store
        return store
    }

    static var shared: ChatStore {
        forSupport(AgentIsolation.effectiveSupportDirectory())
    }

    init(folder: URL?) {
        let unifiedFile = folder?.appendingPathComponent("chats.json")
        self.file = unifiedFile
        guard let folder, let unifiedFile else { return }

        if FileManager.default.fileExists(atPath: unifiedFile.path) {
            if let data = try? Data(contentsOf: unifiedFile),
               let saved = try? JSONDecoder().decode(Saved.self, from: data) {
                chats = Self.sortChronologically(saved.chats)
                since = saved.since
                mission = saved.mission
                live = saved.live
                currentTitleOverride = saved.currentTitleOverride
                restoredLiveLines = saved.live?.lines ?? []
            }
            return
        }

        migrateLegacyStores(in: folder)
    }

    /// For the preview: made-up chats, kept in memory.
    init(preview chats: [ChatRecord], since: Date = .distantPast) {
        self.file = nil
        self.chats = Self.sortChronologically(chats)
        self.since = since
    }

    // MARK: - Migration

    private func migrateLegacyStores(in support: URL) {
        let fm = FileManager.default
        var foundLegacy = false
        var legacySinces: [Date] = []
        var importedRecords: [ChatRecord] = []
        var liveCandidates: [(record: ChatRecord, since: Date, mission: String?)] = []

        func ingestSaved(at url: URL) {
            guard fm.fileExists(atPath: url.path) else { return }
            foundLegacy = true
            guard let data = try? Data(contentsOf: url),
                  let saved = try? JSONDecoder().decode(Saved.self, from: data) else {
                return
            }
            legacySinces.append(saved.since)
            importedRecords.append(contentsOf: saved.chats)
            if let legacyLive = saved.live, Self.hasMeaningfulLines(legacyLive.lines) {
                liveCandidates.append((legacyLive, saved.since, saved.mission))
            }
        }

        let phonesDir = support.appendingPathComponent("phones", isDirectory: true)
        if let entries = try? fm.contentsOfDirectory(atPath: phonesDir.path) {
            for entry in entries.sorted() where !entry.hasPrefix(".") && entry != "emulator-socks" {
                let candidate = phonesDir
                    .appendingPathComponent(entry, isDirectory: true)
                    .appendingPathComponent("chats.json")
                ingestSaved(at: candidate)
            }
        }

        ingestSaved(at: support.appendingPathComponent("mac-chat/chats.json"))

        let macCurrentURL = support.appendingPathComponent("mac-chat/current-chat.json")
        if fm.fileExists(atPath: macCurrentURL.path) {
            foundLegacy = true
            if let data = try? Data(contentsOf: macCurrentURL),
               let rawLines = try? JSONDecoder().decode([LegacyMacLine].self, from: data) {
                let nonEmpty = rawLines.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                if let first = nonEmpty.first, let last = nonEmpty.last {
                    let savedLines = nonEmpty.map {
                        SavedLine(user: $0.user, text: $0.text, at: $0.at, sourceKey: "mac", lineID: $0.id)
                    }
                    let firstText = (savedLines.first(where: \.user) ?? savedLines[0]).text
                    let record = ChatRecord(
                        id: UUID(),
                        title: Self.title(firstText),
                        started: first.at,
                        ended: last.at,
                        lines: savedLines,
                        mission: nil
                    )
                    liveCandidates.append((record, .distantPast, nil))
                }
            }
        }

        guard foundLegacy else { return }

        var dedupedChats = Self.deduplicateRecords(importedRecords)
        let savedSignatures = Set(dedupedChats.map { Self.contentSignature($0.lines) })
        let savedIDs = Set(dedupedChats.map(\.id))

        var distinctLive: [(record: ChatRecord, since: Date, mission: String?)] = []
        var seenLiveSignatures = Set<String>()
        var seenLiveIDs = Set<UUID>()
        let sortedLive = liveCandidates.sorted { a, b in
            if a.record.ended != b.record.ended { return a.record.ended > b.record.ended }
            if a.record.started != b.record.started { return a.record.started > b.record.started }
            return a.record.id.uuidString < b.record.id.uuidString
        }
        for candidate in sortedLive {
            let sig = Self.contentSignature(candidate.record.lines)
            guard !sig.isEmpty else { continue }
            guard !savedIDs.contains(candidate.record.id), !savedSignatures.contains(sig) else { continue }
            guard !seenLiveIDs.contains(candidate.record.id), !seenLiveSignatures.contains(sig) else { continue }
            seenLiveIDs.insert(candidate.record.id)
            seenLiveSignatures.insert(sig)
            distinctLive.append(candidate)
        }

        if let newest = distinctLive.first {
            live = newest.record
            restoredLiveLines = newest.record.lines
            mission = newest.mission ?? newest.record.mission
            if distinctLive.count > 1 {
                dedupedChats.append(contentsOf: distinctLive.dropFirst().map(\.record))
                dedupedChats = Self.deduplicateRecords(dedupedChats)
            }
        }

        chats = Self.sortChronologically(dedupedChats)

        let now = Date()
        let maxLegacySince = legacySinces.filter { $0 > .distantPast && $0 <= now }.max()
        if let maxLegacySince {
            since = maxLegacySince
        } else if let latestEnded = chats.map(\.ended).filter({ $0 <= now }).max() {
            since = latestEnded
        } else {
            since = .distantPast
        }

        save()
    }

    // MARK: - Live Multi-Source Sync

    /// Synchronizes live lines from one named source (`"mac"`, `"emulator"`, `"physical:<key>"`, etc.)
    /// into the single unified `live` conversation and persists to `<support>/chats.json`.
    func syncSource(
        key: String,
        lines raw: [UnifiedChatSourceLine],
        missionTitleResolver: ((String) -> String?)? = nil
    ) {
        let filtered = raw.filter {
            $0.at >= since && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if sourceLines[key] == filtered && !(filtered.isEmpty && live == nil) {
            // Fast path when this source is unchanged; still allow initial sync if needed.
            if sourceLines[key] != nil { return }
        }
        let emptied = filtered.isEmpty && !(sourceLines[key] ?? []).isEmpty
        sourceLines[key] = filtered
        // its only words were taken back unsent: nothing of this chat was said
        if emptied, live != nil, combinedLiveLines().lines.isEmpty {
            live = nil
            save()
            return
        }
        recomputeLive(missionTitleResolver: missionTitleResolver)
    }

    /// Legacy convenience wrapper syncing a single untagged source into the unified live conversation.
    func syncLive(lines raw: [(user: Bool, text: String, at: Date)]) {
        let mapped = raw.enumerated().map { idx, entry in
            UnifiedChatSourceLine(
                id: "default-\(idx)-\(entry.at.timeIntervalSince1970)",
                user: entry.user,
                text: entry.text,
                at: entry.at,
                sourceKey: "default"
            )
        }
        syncSource(key: "default", lines: mapped)
    }

    /// Read-only snapshot of the chronologically merged live lines across all active sources since `since`.
    var unifiedLiveLines: [SavedLine] {
        combinedLiveLines().lines
    }

    private func recomputeLive(missionTitleResolver: ((String) -> String?)? = nil) {
        let combined = combinedLiveLines()
        guard !combined.lines.isEmpty,
              let first = combined.lines.first(where: \.user) ?? combined.lines.first else {
            return
        }
        let resolvedTitle = currentTitleOverride
            ?? mission.flatMap { missionTitleResolver?($0) }
            ?? Self.title(first.text)
        let started = combined.started ?? Date()
        let ended = combined.ended ?? started
        let updated = ChatRecord(
            id: live?.id ?? UUID(),
            title: resolvedTitle,
            started: started,
            ended: ended,
            lines: combined.lines,
            mission: mission
        )
        guard updated != live else { return }
        live = updated
        save()
    }

    private func combinedLiveLines() -> (lines: [SavedLine], started: Date?, ended: Date?) {
        var seenSourceLineKeys = Set<String>()
        var activeLines: [UnifiedChatSourceLine] = []
        for sourceKey in sourceLines.keys.sorted() {
            for line in sourceLines[sourceKey] ?? [] {
                guard line.at >= since else { continue }
                guard !line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                let dedupKey = "\(line.sourceKey)::\(line.id)"
                if seenSourceLineKeys.insert(dedupKey).inserted {
                    activeLines.append(line)
                }
            }
        }

        let distantPastLines = activeLines.filter { $0.at == .distantPast }
        let timestampedLines = activeLines
            .filter { $0.at > .distantPast }
            .sorted {
                if $0.at != $1.at { return $0.at < $1.at }
                if $0.sourceKey != $1.sourceKey { return $0.sourceKey < $1.sourceKey }
                return $0.id < $1.id
            }

        var result = restoredLiveLines
        if !distantPastLines.isEmpty {
            let incomingPast = distantPastLines.map {
                SavedLine(user: $0.user, text: $0.text, at: nil, sourceKey: $0.sourceKey, lineID: $0.id, saidAt: $0.saidAt)
            }
            result = Self.mergeLines(base: result, incoming: incomingPast)
        }

        // If a reopened chat was also loaded into MacChat (`sourceKey == "mac"` via `MacChat.resume`),
        // strip the matching leading reopened block from `"mac"` so reopened lines are not duplicated.
        var filteredTimestamped = timestampedLines
        if reopenedLineCount > 0, restoredLiveLines.count >= reopenedLineCount {
            let reopenedBlock = Array(restoredLiveLines.prefix(reopenedLineCount))
            let macTimestamped = filteredTimestamped.filter { $0.sourceKey == "mac" }
            if macTimestamped.count >= reopenedBlock.count,
               zip(macTimestamped.prefix(reopenedBlock.count), reopenedBlock).allSatisfy({
                   $0.user == $1.user && $0.text == $1.text
               }) {
                let replayedIDs = Set(macTimestamped.prefix(reopenedBlock.count).map(\.id))
                filteredTimestamped.removeAll { $0.sourceKey == "mac" && replayedIDs.contains($0.id) }
            }
        }

        var existingIDs = Set(result.compactMap(\.lineID))
        var legacyIndicesBySig: [String: [Int]] = [:]
        for (idx, line) in result.enumerated() where line.lineID == nil {
            let sig = "\(line.user ? "U" : "A"):\(line.text)"
            legacyIndicesBySig[sig, default: []].append(idx)
        }

        for line in filteredTimestamped {
            if existingIDs.contains(line.id) {
                continue
            }
            let sig = "\(line.user ? "U" : "A"):\(line.text)"
            if var indices = legacyIndicesBySig[sig], !indices.isEmpty {
                let matchIdx = indices.removeFirst()
                legacyIndicesBySig[sig] = indices
                result[matchIdx].lineID = line.id
                result[matchIdx].saidAt = SavedLine.firstSaid(result[matchIdx].said, line.saidAt)
                if result[matchIdx].at == nil { result[matchIdx].at = line.at }
                if result[matchIdx].sourceKey == nil { result[matchIdx].sourceKey = line.sourceKey }
                existingIDs.insert(line.id)
                continue
            }
            existingIDs.insert(line.id)
            result.append(SavedLine(
                user: line.user,
                text: line.text,
                at: line.at,
                sourceKey: line.sourceKey,
                lineID: line.id,
                saidAt: line.saidAt
            ))
        }

        let withoutAt = result.filter { $0.at == nil }
        let withAt = result.filter { $0.at != nil }.sorted { ($0.at ?? .distantPast) < ($1.at ?? .distantPast) }
        let finalLines = withoutAt + withAt

        let started = live?.started ?? filteredTimestamped.first?.at ?? timestampedLines.first?.at
        let ended = filteredTimestamped.last?.at ?? live?.ended
        return (finalLines, started, ended)
    }

    // MARK: - Archive / Reopen / Rename / Delete

    /// Archives the current unified chat under its title (if non-empty) and starts a fresh empty chat.
    func newChat(fromLines rawLines: [SavedLine], startedAt: Date? = nil, missionTitle: String? = nil) {
        let nonEmptyIncoming = rawLines.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let combinedCurrent = combinedLiveLines()
        let baseLines = combinedCurrent.lines.isEmpty ? (live?.lines ?? []) : combinedCurrent.lines
        let merged = Self.mergeArchiveLines(base: baseLines, incoming: nonEmptyIncoming)

        if let first = merged.first(where: \.user) ?? merged.first {
            let title = currentTitleOverride ?? missionTitle ?? Self.title(first.text)
            let fallbackStart = startedAt == .distantPast ? Date() : startedAt
            let started = live?.started ?? combinedCurrent.started ?? fallbackStart ?? Date()
            let ended = Date()
            let record = ChatRecord(
                id: UUID(),
                title: title,
                started: started,
                ended: ended,
                lines: merged,
                mission: mission
            )
            chats.insert(record, at: 0)
            chats = Self.sortChronologically(chats)
        }
        resetActiveState(since: Date())
        save()
    }

    /// Archives the currently tracked live conversation (for callers outside SwiftUI views) and starts fresh.
    func newChatFromLive(missionTitle: String? = nil) {
        let combined = combinedLiveLines()
        newChat(fromLines: combined.lines, startedAt: combined.started, missionTitle: missionTitle)
    }

    /// Reopens an archived chat as the active current chat (removing it from the saved list).
    func reopen(_ id: UUID, missionTitle: String? = nil) -> ChatRecord? {
        guard let i = chats.firstIndex(where: { $0.id == id }) else { return nil }
        let record = chats.remove(at: i)
        since = Date()
        mission = record.mission
        let defaultTitle: String = {
            if let missionTitle { return missionTitle }
            if let first = record.lines.first(where: \.user) ?? record.lines.first {
                return Self.title(first.text)
            }
            return record.title
        }()
        currentTitleOverride = (record.title != defaultTitle && !record.title.isEmpty) ? record.title : nil
        live = record
        restoredLiveLines = record.lines
        reopenedLineCount = record.lines.count
        sourceLines.removeAll()
        save()
        return record
    }

    /// The current chat takes on a mission.
    func takeOn(_ missionID: String, missionTitle: String? = nil) {
        mission = missionID
        if var active = live {
            active.mission = missionID
            if currentTitleOverride == nil, let missionTitle, !missionTitle.isEmpty {
                active.title = missionTitle
            }
            live = active
        }
        save()
    }

    func rename(_ id: UUID, to title: String) {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, let i = chats.firstIndex(where: { $0.id == id }) else { return }
        chats[i].title = t
        save()
    }

    /// Renames the currently active chat (persisting across relaunches and archiving).
    func renameCurrent(to title: String) {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        currentTitleOverride = t
        if var active = live {
            active.title = t
            live = active
        }
        save()
    }

    func delete(_ id: UUID) {
        chats.removeAll { $0.id == id }
        save()
    }

    /// Deletes/discards the currently active chat WITHOUT archiving it to saved history.
    func deleteCurrent() {
        resetActiveState(since: Date())
        save()
    }

    private func resetActiveState(since newSince: Date) {
        live = nil
        restoredLiveLines = []
        reopenedLineCount = 0
        sourceLines.removeAll()
        currentTitleOverride = nil
        mission = nil
        since = newSince
    }

    // MARK: - Helpers

    /// Merges base lines with incoming lines without duplicating overlapping prefixes/suffixes.
    static func mergeLines(base: [SavedLine], incoming: [SavedLine]) -> [SavedLine] {
        guard !base.isEmpty else { return incoming }
        guard !incoming.isEmpty else { return base }
        if incoming.count >= base.count,
           zip(incoming.prefix(base.count), base).allSatisfy({ $0.matchesContent($1) }) {
            let enrichedPrefix = zip(base, incoming.prefix(base.count)).map { b, inc in
                SavedLine(
                    user: b.user,
                    text: b.text,
                    at: inc.at ?? b.at,
                    sourceKey: inc.sourceKey ?? b.sourceKey,
                    lineID: inc.lineID ?? b.lineID,
                    saidAt: SavedLine.firstSaid(b.said, inc.said)
                )
            }
            return enrichedPrefix + incoming.dropFirst(base.count)
        }
        if base.count >= incoming.count,
           zip(base.prefix(incoming.count), incoming).allSatisfy({ $0.matchesContent($1) }) {
            return base
        }
        let maxOverlap = min(base.count, incoming.count)
        for overlap in stride(from: maxOverlap, through: 1, by: -1) {
            if zip(base.suffix(overlap), incoming.prefix(overlap)).allSatisfy({ $0.matchesContent($1) }) {
                return base + incoming.dropFirst(overlap)
            }
        }
        return base + incoming
    }

    /// Merges multi-source/UI archive lines against `base`, preventing duplication by `lineID`,
    /// `"persisted-..."` UI prefixes, or un-ID'd legacy content entries while preserving chronological order.
    static func mergeArchiveLines(base: [SavedLine], incoming: [SavedLine]) -> [SavedLine] {
        guard !base.isEmpty else { return incoming }
        guard !incoming.isEmpty else { return base }
        if incoming.allSatisfy({ $0.lineID == nil }) {
            return mergeLines(base: base, incoming: incoming)
        }

        var result = base
        var knownIDs = Set(result.compactMap(\.lineID))
        var availableByContent: [String: Int] = [:]
        var unIDdIndicesByContent: [String: [Int]] = [:]
        for (idx, line) in result.enumerated() {
            let sig = "\(line.user ? "U" : "A"):\(line.text)"
            availableByContent[sig, default: 0] += 1
            if line.lineID == nil {
                unIDdIndicesByContent[sig, default: []].append(idx)
            }
        }

        for line in incoming {
            let sig = "\(line.user ? "U" : "A"):\(line.text)"
            if let id = line.lineID {
                if knownIDs.contains(id) {
                    continue
                }
                if id.hasPrefix("persisted-") {
                    if let count = availableByContent[sig], count > 0 {
                        availableByContent[sig] = count - 1
                        continue
                    }
                } else if var indices = unIDdIndicesByContent[sig], !indices.isEmpty {
                    let matchIdx = indices.removeFirst()
                    unIDdIndicesByContent[sig] = indices
                    result[matchIdx].lineID = id
                    result[matchIdx].saidAt = SavedLine.firstSaid(result[matchIdx].said, line.saidAt)
                    if result[matchIdx].at == nil { result[matchIdx].at = line.at }
                    if result[matchIdx].sourceKey == nil { result[matchIdx].sourceKey = line.sourceKey }
                    knownIDs.insert(id)
                    availableByContent[sig] = max(0, (availableByContent[sig] ?? 1) - 1)
                    continue
                }
                knownIDs.insert(id)
                availableByContent[sig, default: 0] += 1
                result.append(line)
            } else {
                if let count = availableByContent[sig], count > 0 {
                    availableByContent[sig] = count - 1
                    continue
                }
                availableByContent[sig, default: 0] += 1
                result.append(line)
            }
        }

        let withoutAt = result.filter { $0.at == nil }
        let withAt = result.filter { $0.at != nil }.sorted { ($0.at ?? .distantPast) < ($1.at ?? .distantPast) }
        return withoutAt + withAt
    }

    static func title(_ text: String) -> String {
        let words = text.split(separator: " ").prefix(7).joined(separator: " ")
        let trimmed = words.trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
        return trimmed.prefix(1).uppercased() + trimmed.dropFirst()
    }

    private static func hasMeaningfulLines(_ lines: [SavedLine]) -> Bool {
        lines.contains { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private static func contentSignature(_ lines: [SavedLine]) -> String {
        let meaningful = lines.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !meaningful.isEmpty else { return "" }
        return meaningful
            .map { "\($0.user ? "U" : "A"):\($0.text.trimmingCharacters(in: .whitespacesAndNewlines))" }
            .joined(separator: "\u{1E}")
    }

    private static func deduplicateRecords(_ records: [ChatRecord]) -> [ChatRecord] {
        var byID: [UUID: ChatRecord] = [:]
        var sigToID: [String: UUID] = [:]
        var orderedIDs: [UUID] = []

        func customTitle(_ record: ChatRecord) -> String? {
            let first = record.lines.first(where: \.user) ?? record.lines.first
            let defaultTitle = first.map { Self.title($0.text) } ?? ""
            return !record.title.isEmpty && record.title != defaultTitle ? record.title : nil
        }

        func isRicher(_ candidate: ChatRecord, than existing: ChatRecord) -> Bool {
            if (candidate.mission != nil) != (existing.mission != nil) {
                return candidate.mission != nil
            }
            let candCustomTitle = customTitle(candidate) != nil
            let existCustomTitle = customTitle(existing) != nil
            if candCustomTitle != existCustomTitle {
                return candCustomTitle
            }
            if candidate.ended != existing.ended {
                return candidate.ended > existing.ended
            }
            return candidate.lines.count > existing.lines.count
        }

        // Different legacy copies may each carry useful metadata. Choosing the copy
        // with a mission must not discard the title its owner gave the other copy.
        func merged(_ existing: ChatRecord, _ candidate: ChatRecord) -> ChatRecord {
            let candidateWins = isRicher(candidate, than: existing)
            let preferred = candidateWins ? candidate : existing
            let other = candidateWins ? existing : candidate
            return ChatRecord(
                id: existing.id,
                title: customTitle(preferred) ?? customTitle(other) ?? preferred.title,
                started: min(existing.started, candidate.started),
                ended: max(existing.ended, candidate.ended),
                lines: preferred.lines,
                mission: preferred.mission ?? other.mission
            )
        }

        for record in records {
            let sig = contentSignature(record.lines)
            guard !sig.isEmpty else { continue }
            if let existing = byID[record.id] {
                byID[record.id] = merged(existing, record)
                continue
            }
            if let existingID = sigToID[sig], let existing = byID[existingID] {
                byID[existingID] = merged(existing, record)
                continue
            }
            byID[record.id] = record
            sigToID[sig] = record.id
            orderedIDs.append(record.id)
        }

        return orderedIDs.compactMap { byID[$0] }
    }

    static func sortChronologically(_ records: [ChatRecord]) -> [ChatRecord] {
        records.sorted { a, b in
            if a.ended != b.ended { return a.ended > b.ended }
            if a.started != b.started { return a.started > b.started }
            return a.id.uuidString < b.id.uuidString
        }
    }

    private func save() {
        guard let file else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(
            Saved(
                chats: chats,
                since: since,
                mission: mission,
                live: live,
                currentTitleOverride: currentTitleOverride
            )
        ).write(to: file, options: .atomic)
    }
}
