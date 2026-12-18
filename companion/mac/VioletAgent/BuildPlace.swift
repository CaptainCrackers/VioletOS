// Where a finished build goes. One function of who asked and two settings: the chat it was asked in plays no part.
//
// - Asked on the handset (typed in its Agent app, or spoken to it): it goes on that handset. The handset's own
//   setting says whether it installs by itself or shows a card with Install.
// - Asked on the Mac: Preview. The handset too when the Mac's "Also on handset" switch is on, when "Once" was
//   pressed on the card, or when an app of that name is already on the handset (so it keeps updating there).
// - A mission asked on the Mac stays in Preview. A system change never installs on a handset from the Mac's side
//   without a card.
//
// Pure Foundation, so a host test calls it (Tests/BuildPlaceHost.swift).
import Foundation

enum BuildPlace {
    /// Who asked for the build. Preview's own Agent app and voice count as the Mac.
    enum Asker: Equatable {
        case mac, handset(String)

        /// as a card keeps it: "mac", or the handset's key
        var saved: String { if case .handset(let key) = self { return key } else { return "mac" } }
        init(saved: String) { self = saved == "mac" || saved.isEmpty ? .mac : .handset(saved) }
    }

    /// How it arrives on a handset: installed, or as a card with Install.
    enum Delivery: Equatable { case install, card }

    struct Facts: Equatable {
        var asker: Asker = .mac
        var mission = false, system = false
        var hasPreview = true
        /// the one paired handset's key (nil with none or two)
        var handset: String?
        /// the Mac's switch
        var alsoHandset = false
        /// "Once" was pressed on this card
        var once = false
        /// an agent-installed app of this name is on the handset (not a built-in one)
        var onHandset = false
        /// the receiving handset's setting, as last heard
        var autoApps = true
    }

    struct Places: Equatable {
        var preview: Bool
        var handset: String?
        /// nil when it does not go on a handset
        var delivery: Delivery?
    }

    /// First match wins.
    static func decide(_ f: Facts) -> Places {
        if case .handset(let key) = f.asker {
            return Places(preview: false, handset: key, delivery: f.system ? .card : (f.autoApps ? .install : .card))
        }
        if f.mission { return Places(preview: true, handset: nil, delivery: nil) }
        if f.system {
            let too = f.handset != nil && (f.alsoHandset || f.once)
            return Places(preview: true, handset: too ? f.handset : nil, delivery: too ? .card : nil)
        }
        let too = f.handset != nil && (f.alsoHandset || f.once || f.onHandset || !f.hasPreview)
        return Places(preview: f.hasPreview, handset: too ? f.handset : nil,
                      delivery: too ? (f.autoApps ? .install : .card) : nil)
    }

    /// Where a build is, in one place (Preview or the handset).
    enum State: String, Codable, Equatable { case none, waiting, installing, installed, sent, failed }

    /// What a card's sentence is made from.
    struct Card: Equatable {
        var asked: Asker = .mac
        var mission = false
        var preview: State = .none
        var handset: State = .none
        /// exactly one handset is paired with this Mac
        var handsetPaired = false
        /// why the handset install failed
        var reason = ""
        /// why it waits for Preview (BuildHandOff's sentence)
        var previewWait = ""
    }

    /// The keys a card shows on the Mac.
    enum Key: String, Equatable { case once = "Once", always = "Always", tryAgain = "Try again" }

    static let askHandset = "Ready in Preview. Install on your handset?"

    /// The one sentence a card shows about where it is. Empty while it is still being built.
    static func words(_ c: Card) -> String {
        if c.handset == .failed { return "Couldn't install on your handset: " + c.reason }
        let onlyHandset: Bool = { if case .handset = c.asked { return true } else { return c.preview == .none } }()
        if onlyHandset {
            switch c.handset {
            case .installing: return "Installing on your handset…"
            case .installed: return "On your handset."
            case .sent: return "Ready. Tap Install on your handset."
            case .waiting: return "Waits for your handset."
            case .none, .failed: return ""
            }
        }
        switch c.preview {
        case .none: return ""
        case .waiting, .installing, .failed: return c.previewWait
        case .installed, .sent: break
        }
        switch c.handset {
        case .none: return c.handsetPaired && !c.mission ? askHandset : "Ready in Preview."
        case .installing: return "In Preview. Installing on your handset…"
        case .installed: return "In Preview and on your handset."
        case .sent: return "In Preview. Sent to your handset: tap Install there."
        case .waiting: return "In Preview. Waits for your handset."
        case .failed: return ""
        }
    }

    static func keys(_ c: Card) -> [Key] {
        if c.handset == .failed { return [.tryAgain] }
        return words(c) == askHandset ? [.once, .always] : []
    }

    /// The Mac's switch, kept for the whole Mac (never per chat, never sent to a handset).
    static let alsoHandsetKey = "violet.install.alsoHandset"
}
