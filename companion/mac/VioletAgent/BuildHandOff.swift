// An app written on this Mac is put in Preview (or on the phone shown) once, when that is ready. This file is the
// one place that decides "ready, or why not": the card, the build's page, the Preview panel and the sidebar all
// read the same decision, and HostModel acts on it. Pure Foundation, so a host test can call it.
//
// Who owns what (docs/offer-pull.md: one owner per state, no timers, nothing sent again by itself):
// - a build belongs for its whole life to the MacChat it was started on, which also owns "installed once";
// - HostModel.handOffWaitingBuilds is the one place a waiting build is handed over, and it runs only when
//   something changed (a build started waiting, Preview or its link changed, the keys were read) or a key is pressed.
//   What it does with the decision is MacChat.handOver, which a host test calls with chats of its own.
import Foundation

enum BuildHandOff {
    /// Where this Mac's own keys came from at launch.
    enum Keys: Equatable {
        case keychain
        /// the keychain could not be read: Preview alone runs on keys kept in the app's own folder
        case emulatorOnly
        /// neither could be read; the store's own sentence, if it has one
        case unreadable(String?)
    }

    /// Preview (the emulator in this app) as the hand-off sees it.
    enum Preview: Equatable {
        /// this Mac has none
        case none
        case off, starting, running
        /// it runs, but its first set-up with this Mac did not finish
        case setUpFailed
        case failed(String)
    }

    struct Facts: Equatable {
        var keys: Keys = .keychain
        var preview: Preview = .off
        /// the key of the device the window shows, when this Mac holds a link for it
        var target: String?
        var targetIsEmulator = true
        /// the link to it is up
        var online = false
        /// Preview's memory is shared with this Mac, and it has said hello
        var attached = false, helloDone = false
        /// Preview set itself up, and this Mac could not keep its link to it: the store's own sentence ("" if none)
        var linkNotSaved: String?
        /// the set-up Preview saved names a key that is not one
        var setUpDamaged = false
    }

    enum Wait: Equatable {
        case keysUnreadable(String?), noPreview, previewOff, previewFailed(String), previewSetUpFailed
        case starting, connecting, phoneAway
        /// Preview runs and set itself up, but this Mac could not save its link to it
        case linkNotSaved(String)
        case previewSetUpDamaged
    }

    /// What a key under a waiting build would do. A key is shown only when pressing it changes something.
    enum Remedy: Equatable { case install, retryKeys, startPreview, restartPreview, showPreview, none }

    enum Decision: Equatable {
        /// install on the device with this key
        case ready(String)
        case wait(Wait)

        var wait: Wait? { if case .wait(let w) = self { return w } else { return nil } }
    }

    static func decide(_ f: Facts) -> Decision {
        if let target = f.target {
            if f.online || (f.attached && f.helloDone) { return .ready(target) }
            if !f.targetIsEmulator { return .wait(.phoneAway) }
        } else if case .unreadable(let why) = f.keys {
            return .wait(.keysUnreadable(why))
        }
        switch f.preview {
        case .none: return .wait(.noPreview)
        case .off: return .wait(.previewOff)
        case .failed(let why): return .wait(.previewFailed(why))
        case .setUpFailed: return .wait(.previewSetUpFailed)
        case .starting: return .wait(.starting)
        case .running:
            guard f.target == nil else { return .wait(.connecting) }
            // it finished its set-up, and this Mac holds no link to it: that does not come by itself
            if let why = f.linkNotSaved { return .wait(.linkNotSaved(why)) }
            if f.setUpDamaged { return .wait(.previewSetUpDamaged) }
            // running with no link yet: it is still introducing itself to this Mac
            return .wait(.starting)
        }
    }

    /// The same decision for an app made for Preview alone (a mission's): a phone is never where it goes, so while
    /// the device shown is a phone the answer is Preview's own state on this Mac, and never "ready" (it is
    /// installed once Preview is the device shown).
    static func decidePreviewOnly(_ f: Facts) -> Decision {
        guard f.target != nil, !f.targetIsEmulator else { return decide(f) }
        var preview = f
        preview.target = nil
        preview.targetIsEmulator = true
        preview.online = false
        preview.attached = false
        preview.helloDone = false
        return decide(preview)
    }

    /// Why a checked app is not installed yet, for its owner.
    static func sentence(_ wait: Wait) -> String {
        switch wait {
        case .keysUnreadable(let why):
            let said = (why ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return "This Mac can’t open its saved keys, so Preview can’t connect to it." + (said.isEmpty ? "" : " " + said)
        case .noPreview: return "Preview isn’t set up on this Mac yet."
        case .previewOff: return "Preview is off. Start it and this installs by itself."
        case .previewFailed(let why):
            let said = why.trimmingCharacters(in: .whitespacesAndNewlines)
            return "Preview couldn’t start." + (said.isEmpty ? "" : " " + said)
        case .previewSetUpFailed: return "Preview started but couldn’t finish setting itself up. Restart it and this installs by itself."
        case .starting: return "Preview is starting. This installs by itself when it’s ready."
        case .connecting: return "Preview is on but hasn’t connected to this Mac yet. This installs by itself when it does."
        case .phoneAway: return "Your phone isn’t connected. This installs when it is."
        case .linkNotSaved(let why):
            let said = why.trimmingCharacters(in: .whitespacesAndNewlines)
            return "Preview is on, but this Mac couldn’t save its connection to it." + (said.isEmpty ? "" : " " + said)
        case .previewSetUpDamaged:
            return "Preview’s saved set-up on this Mac is damaged, so this Mac can’t connect to it."
        }
    }

    static func remedy(_ decision: Decision, panelOpen: Bool) -> Remedy {
        switch decision {
        case .ready: return .install
        case .wait(let wait):
            switch wait {
            case .keysUnreadable, .linkNotSaved: return .retryKeys
            case .previewOff: return .startPreview
            case .previewFailed, .previewSetUpFailed, .connecting: return .restartPreview
            // nothing to press but to look: and not even that when Preview is already in view
            case .starting, .noPreview: return panelOpen ? .none : .showPreview
            case .phoneAway, .previewSetUpDamaged: return .none
            }
        }
    }

    /// A checked app that is not installed yet, in a few words: what its row, its status line and the last step of
    /// its plan say (the sentence says why). With no decision (a made-up window) it waits for Preview.
    static func waiting(_ decision: Decision?, onPhone: Bool = false) -> String {
        switch decision {
        case .ready?: return onPhone ? "Ready to install on your phone" : "Ready to install in Preview"
        case .wait(.phoneAway)?: return "Waiting for your phone"
        default: return "Waiting for Preview"
        }
    }

    /// The words on the key (nil: no key, the sentence stands alone).
    static func label(_ remedy: Remedy, onPhone: Bool = false) -> String? {
        switch remedy {
        case .install: return onPhone ? "Install on your phone" : "Install in Preview"
        case .retryKeys: return "Try again"
        case .startPreview: return "Start Preview"
        case .restartPreview: return "Restart Preview"
        case .showPreview: return "Show Preview"
        case .none: return nil
        }
    }

    /// Preview is on and will not link to this Mac by itself: why, for its panel (nil: nothing to say there).
    /// A link that is only still coming up is not a notice: it would flash at every start.
    static func panelNotice(_ decision: Decision, previewRunning: Bool) -> Wait? {
        guard previewRunning, let wait = decision.wait else { return nil }
        switch wait {
        case .keysUnreadable, .previewSetUpFailed, .linkNotSaved, .previewSetUpDamaged: return wait
        default: return nil
        }
    }

    /// The device's window shows its own conversation, and from the chat that ran before any device was here only
    /// the builds: their cards stay where they were when the window changes (the words come from the chat store).
    static func deviceWindowItems(own: [ConversationItem], shared: [ConversationItem]) -> [ConversationItem] {
        let mine = Set(own.map(\.id))
        return own + shared.filter {
            guard case .build = $0.kind else { return false }
            return !mine.contains($0.id)
        }
    }

    /// Your apps, when a phone is paired too, lists each build under the device it is for. One made before any
    /// device was here (no device named on its card) is Preview's on a Mac that has Preview, also while Preview
    /// has not connected yet: it is listed, running or waiting, from the moment it starts.
    static func listedByDevice(_ items: [ConversationItem], previewKey: String?, hasPreview: Bool,
                               phoneKey: String?) -> (preview: [ConversationItem], phone: [ConversationItem]) {
        func device(_ item: ConversationItem) -> String?? {
            if case .build(let card) = item.kind { return .some(card.deviceID) } else { return nil }
        }
        let preview = previewKey != nil || hasPreview ? items.filter {
            guard let id = device($0) else { return false }
            return id == nil || (previewKey != nil && id == previewKey)
        } : []
        let phone = phoneKey == nil ? [] : items.filter {
            guard let id = device($0) else { return false }
            return id == phoneKey
        }
        return (preview, phone)
    }
}
