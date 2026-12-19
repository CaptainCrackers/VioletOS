// What a build that waits to be installed shows: the reason in one sentence, and the one key that helps. The card
// in the chat, the build's page and the Preview panel all draw these, from the decision HostModel publishes
// (BuildHandOff.swift), so they cannot disagree.
import SwiftUI

/// The hand-off as the views under the shell see it.
struct BuildHandOffContext {
    /// ready, or why not (nil: nothing is known here, as in a made-up preview of the window)
    var decision: BuildHandOff.Decision?
    /// Preview is in view beside the conversation
    var panelOpen = false
    /// what is shown is a phone, not Preview
    var onPhone = false
    /// the key was pressed: install, or change what stands in the way
    var act: () -> Void = {}
    /// the same for an app made for Preview alone, which a phone never gets (BuildHandOff.decidePreviewOnly)
    var previewOnlyDecision: BuildHandOff.Decision?
    var previewOnlyAct: () -> Void = {}

    /// The hand-off as one build reads it: an app made for Preview alone is answered by Preview's state, also
    /// while the device shown is a phone.
    func about(_ build: BuildCardState) -> BuildHandOffContext {
        guard build.previewOnly, onPhone else { return self }
        var mine = self
        mine.decision = previewOnlyDecision
        mine.onPhone = false
        mine.act = previewOnlyAct
        return mine
    }

    var remedy: BuildHandOff.Remedy { decision.map { BuildHandOff.remedy($0, panelOpen: panelOpen) } ?? .none }
    var label: String? { BuildHandOff.label(remedy, onPhone: onPhone) }
    var sentence: String? { decision?.wait.map(BuildHandOff.sentence) }

    /// Where a build stands, for its row and its page: for one that waits, in the words of the decision.
    func stage(_ builder: BuilderSummary) -> String {
        guard builder.build.waitsToInstall else { return builder.stage }
        let own = about(builder.build)
        return BuildHandOff.waiting(own.decision, onPhone: own.onPhone)
    }
}

private struct BuildHandOffKey: EnvironmentKey { static let defaultValue = BuildHandOffContext() }
extension EnvironmentValues {
    var buildHandOff: BuildHandOffContext {
        get { self[BuildHandOffKey.self] }
        set { self[BuildHandOffKey.self] = newValue }
    }
}

/// The key under a build that waits: there only when pressing it does something.
struct WaitingToInstallKey: View {
    @Environment(\.buildHandOff) private var handOff
    @Environment(\.showPhone) private var showPhone

    var body: some View {
        if handOff.decision == nil {
            // nothing known about Preview here: the key at least brings it into view
            Button(action: showPhone) { Label("Show Preview", systemImage: "play.rectangle") }
                .buttonStyle(Pill(kind: .dark, height: 40))
        } else if let label = handOff.label {
            Button(action: handOff.act) { Label(label, systemImage: icon) }
                .buttonStyle(Pill(kind: .dark, height: 40))
                .accessibilityIdentifier("build.install_waiting")
        }
    }

    private var icon: String {
        switch handOff.remedy {
        case .retryKeys, .restartPreview: return "arrow.clockwise"
        case .install: return handOff.onPhone ? "iphone" : "square.and.arrow.down"
        default: return "play.rectangle"
        }
    }
}

/// Why it has not been installed yet, in one sentence (nothing when it is about to be).
struct WaitingToInstallReason: View {
    @Environment(\.buildHandOff) private var handOff
    var size: CGFloat = 13

    var body: some View {
        if let sentence = handOff.sentence {
            Text(sentence).font(Violet.text(size)).foregroundStyle(Violet.inkSoft)
                .lineLimit(4).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                .accessibilityIdentifier("build.waiting_reason")
        }
    }
}

/// "Show Preview" beside a build that runs: only when Preview is out of view or off.
struct ShowPreviewKey: View {
    @Environment(\.buildHandOff) private var handOff
    @Environment(\.showPhone) private var showPhone

    var body: some View {
        if !handOff.panelOpen || handOff.decision == .wait(.previewOff) {
            Button(action: showPhone) {
                Label(handOff.panelOpen ? "Start Preview" : "Show Preview", systemImage: "play.rectangle")
            }
            .buttonStyle(Pill(kind: .dark, height: 40))
        }
    }
}

/// In the Preview panel: Preview runs but is not linked to this Mac, why, and the key that helps.
struct PreviewLinkBanner: View {
    let wait: BuildHandOff.Wait
    @Environment(\.buildHandOff) private var handOff

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12)).foregroundStyle(Violet.problemInk).padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Not connected to this Mac")
                        .font(Violet.text(11.5).weight(.medium)).foregroundStyle(Violet.problemInk)
                    Text(BuildHandOff.sentence(wait))
                        .font(Violet.text(11)).foregroundStyle(Violet.ink)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
                Spacer(minLength: 0)
            }
            if let label = handOff.label {
                Button(label, action: handOff.act).buttonStyle(Pill(kind: .plain, height: 28))
                    .accessibilityIdentifier("phone_panel.link.fix")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Violet.problemTile))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("phone_panel.link.notice")
    }
}
