// The keys a build card in a chat offers once it stopped short (failed or stopped). Pure Foundation: checked by
// Tests/BuildCardActionsHost.swift.
//
// A failed card offers Try again and Say what to change; the second puts the cursor in the chat's composer, so the
// owner says what to change in the same chat (App Studio, the developer's builder, is never opened from a chat).
// The same keys come back after the app restarts, from the card the chat saved. Only the newest try of an app in
// a chat offers them: an earlier failed card above a newer attempt is quiet.
import Foundation

enum BuildCardActions {
    enum Key: String, Equatable, CaseIterable {
        case tryAgain = "Try again"
        case change = "Say what to change"
    }

    /// what a card that stopped short offers (none: it cannot be asked for again here)
    static func keys(retries: Bool) -> [Key] { retries ? [.tryAgain, .change] : [] }

    /// A card the chat saved (a build of an earlier run of the app) can be asked for again when it failed or was
    /// stopped and the chat kept what was asked for.
    static func retries(_ c: ChatFile.Card) -> Bool {
        (c.stage == "failed" || c.stage == "stopped") && !(c.brief ?? "").isEmpty && !c.title.isEmpty
    }

    struct Entry: Equatable {
        var id: String
        var title: String
        var chat: String?
        var at: Date
    }

    /// The cards an attempt made after them in the same chat took the place of: they show no keys of their own.
    static func stale(_ cards: [Entry]) -> Set<String> {
        var newest: [String: Entry] = [:]
        for c in cards {
            let key = (c.chat ?? "") + "\u{0}" + c.title.lowercased()
            if let n = newest[key], n.at >= c.at { continue }
            newest[key] = c
        }
        let keep = Set(newest.values.map(\.id))
        return Set(cards.map(\.id)).subtracting(keep)
    }
}
