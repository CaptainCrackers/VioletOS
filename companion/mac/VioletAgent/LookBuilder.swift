// Settings → Look, as a builder: a piece of this window drawn live (the sidebar's tone, your message, the reply with
// the ring at its place, a step, the composer with its talk key) and, beside or under it, the six choices. Every
// choice changes only this Mac's window, so the preview is the window itself, at its real size, from the same
// tokens and keys (Style.swift); nothing is scaled, so the texture over the window lies over it as over the rest.
// `--preview settings` opens it with made-up data.
//
// A choice is one stop for Tab; the arrows choose, and what is chosen applies at once. The page keeps its place and
// its focus while you try things: the shell rebuilds what is around it (Sidebar.swift), and only the preview here.
import AppKit
import SwiftUI

/// The six choices, in the order they are laid out and tabbed through.
enum LookField: Hashable, CaseIterable {
    case ground, look, appearance, texture, keyTone, ringPlace
}

struct LookBuilder: View {
    @Binding var theme: Theme
    @Binding var texture: Texture
    @Binding var look: Look
    @Binding var keyTone: KeyTone
    @Binding var appearance: Appearance
    @Binding var ringPlace: RingPlace
    /// the look, key colour, ground and texture as one value: Violet's tokens are read as views draw, so the
    /// preview is drawn again when it changes
    let stamp: String

    @FocusState private var focus: LookField?
    @State private var pane: CGSize = .zero
    /// the preview's ring keeps its motion while the preview around it is drawn again
    @State private var engine = RingEngine()
    @Environment(\.accessibilityReduceMotion) private var still

    /// the room between the pane's edges
    private var width: CGFloat { max(0, min(pane.width, 900) - 48) }
    /// the preview beside the choices, when there is room for both
    private var beside: Bool { width >= 720 }
    /// under the preview, the choices stand two abreast when they fit
    private var columns: Int { !beside && width >= 520 ? 2 : 1 }

    private var stageHeight: CGFloat {
        beside ? min(456, max(300, pane.height - 190))
               : min(270, max(168, pane.height * (pane.height < 640 ? 0.3 : 0.36)))
    }

    var body: some View {
        let layout = beside ? AnyLayout(HStackLayout(alignment: .top, spacing: 28))
                            : AnyLayout(VStackLayout(alignment: .leading, spacing: 18))
        VStack(alignment: .leading, spacing: 18) {
            Text("Look")
                .font(Violet.display(34)).tracking(-0.34).foregroundStyle(Violet.ink)
                .accessibilityAddTraits(.isHeader)
            layout {
                stage
                    .frame(maxWidth: .infinity)
                    .frame(height: stageHeight)
                choices
                    .frame(width: beside ? 296 : nil)
            }
        }
        .padding(.top, 72)
        .padding(.horizontal, 24)
        .frame(maxWidth: 900, maxHeight: .infinity, alignment: .topLeading)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { pane = $0 }
    }

    // MARK: the preview

    private var stage: some View {
        ZStack {
            LookStage(ringPlace: ringPlace, engine: engine)
                .id(stamp)
                .transition(.opacity)
        }
        .animation(still ? nil : .easeOut(duration: 0.16), value: stamp)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Preview")
        .accessibilityValue("\(theme.name), \(look.name), \(appearance.name), texture \(texture.name), talk key \(keyTone.name), the ring \(ringPlace.name)")
        .accessibilityAddTraits(.isImage)
    }

    // MARK: the choices

    private var choices: some View {
        ScrollViewReader { proxy in
            ScrollView {
                Group {
                    if columns == 2 {
                        // two abreast: the ground's nine swatches take the room the three talk keys leave
                        VStack(alignment: .leading, spacing: 20) {
                            HStack(alignment: .top, spacing: 24) { groundChoice; keyToneChoice.frame(width: 130) }
                            HStack(alignment: .top, spacing: 24) { lookChoice; appearanceChoice }
                            HStack(alignment: .top, spacing: 24) { textureChoice; ringPlaceChoice }
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 20) {
                            groundChoice; lookChoice; appearanceChoice; textureChoice; keyToneChoice; ringPlaceChoice
                        }
                    }
                }
                // room for the focus ring, which stands a little outside what it rings
                .padding(6)
                .padding(.bottom, 18)
            }
            .padding(-6)
            // a choice reached with Tab comes into view
            .onChange(of: focus) { _, field in
                guard let field else { return }
                if still { proxy.scrollTo(field) } else { withAnimation(Violet.spring) { proxy.scrollTo(field) } }
            }
        }
    }

    private var groundChoice: some View {
        group(.ground, "Ground color", theme.name) {
            LookRadio(field: .ground, title: "Ground color", options: Theme.allCases, selection: $theme, focus: $focus, stamp: stamp,
                      style: .loose(spacing: 6, radius: 16),
                      name: { $0.darkFirst ? "\($0.name), at its best in the dark" : $0.name }) { th, on in
                Circle().fill(th.swatch)
                    .overlay(Circle().strokeBorder(Violet.ink.opacity(0.22), lineWidth: 1))
                    .padding(3)
                    .overlay { if on { Circle().strokeBorder(Violet.ink, lineWidth: 2) } }
                    .aspectRatio(1, contentMode: .fit)
                    .frame(maxWidth: 32, maxHeight: 32)
                    .help(th.name)
            }
            .frame(height: 32)
        }
    }

    private var lookChoice: some View {
        group(.look, "Interface style") {
            LookRadio(field: .look, title: "Interface style", options: Look.allCases, selection: $look, focus: $focus, stamp: stamp,
                      name: \.name) { item, on in
                segment(item == .liquid ? "Liquid" : item.name, on: on)
            }
        }
    }

    private var appearanceChoice: some View {
        group(.appearance, "Appearance") {
            LookRadio(field: .appearance, title: "Appearance", options: Appearance.allCases, selection: $appearance, focus: $focus, stamp: stamp,
                      name: \.name) { item, on in
                segment(item == .system ? "Auto" : item.name, symbol: item.symbol, on: on)
            }
        }
    }

    private var textureChoice: some View {
        group(.texture, "Texture") {
            LookRadio(field: .texture, title: "Texture", options: Texture.allCases, selection: $texture, focus: $focus, stamp: stamp,
                      name: \.name) { item, on in
                segment(item.name, on: on)
            }
        }
    }

    private var keyToneChoice: some View {
        group(.keyTone, "Talk key") {
            LookRadio(field: .keyTone, title: "Talk key", options: KeyTone.allCases, selection: $keyTone, focus: $focus, stamp: stamp,
                      style: .loose(spacing: 8, radius: 19), name: \.name) { tone, on in
                // the key itself, in each of its colours
                VoiceBars()
                    .foregroundStyle(tone.onFill)
                    .frame(width: 30, height: 30)
                    .background(Violet.round.fill(tone.fill))
                    .padding(4)
                    .overlay { if on { Violet.round.stroke(Violet.ink, lineWidth: 2).padding(1) } }
            }
        }
    }

    private var ringPlaceChoice: some View {
        group(.ringPlace, "The ring") {
            LookRadio(field: .ringPlace, title: "The ring", options: RingPlace.allCases, selection: $ringPlace, focus: $focus, stamp: stamp,
                      name: \.name) { item, on in
                segment(item.short, on: on)
            }
        }
    }

    /// One choice: its name and the control under it. Where the control cannot say what is chosen in words (the
    /// ground's swatches), its name stands beside the title; elsewhere the chosen segment or key says it.
    private func group<C: View>(_ field: LookField, _ title: String, _ value: String? = nil, @ViewBuilder _ control: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title).font(Violet.text(13).weight(.medium)).foregroundStyle(Violet.ink)
                    .fixedSize()
                Spacer(minLength: 0)
                if let value { Text(value).font(Violet.text(12.5)).foregroundStyle(Violet.inkSoft).lineLimit(1) }
            }
            // the control says both to VoiceOver: the group's name, and what is chosen as its value
            .accessibilityHidden(true)
            control()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .id(field)
    }

    /// One of a set's words on its track; the chosen one is lifted out of the track.
    private func segment(_ text: String, symbol: String? = nil, on: Bool) -> some View {
        HStack(spacing: 5) {
            if let symbol { Image(systemName: symbol).font(.system(size: 11, weight: .medium)) }
            Text(text).lineLimit(1)
        }
        .font(Violet.text(13))
        .foregroundStyle(on ? Violet.ink : Violet.inkSoft)
        .frame(maxWidth: .infinity)
        .frame(height: 28)
        .background {
            if on {
                RoundedRectangle(cornerRadius: Look.current == .violet ? 5 : 8, style: .continuous).fill(Violet.chosen)
                    .overlay(RoundedRectangle(cornerRadius: Look.current == .violet ? 5 : 8, style: .continuous).strokeBorder(Violet.edge, lineWidth: 1))
            }
        }
    }
}

/// A set to choose one from, as one stop for Tab: left and right choose (Home and End the first and last), and a
/// click chooses and takes the focus. To VoiceOver, a group named for the choice with each option a button that
/// says whether it is the chosen one.
struct LookRadio<T: Hashable, Option: View>: View {
    enum Style: Equatable {
        /// words of equal width on a track
        case segments
        /// things standing in a row on the ground (swatches, keys); `radius` is the focus ring's
        case loose(spacing: CGFloat, radius: CGFloat)
    }

    let field: LookField
    let title: String
    let options: [T]
    @Binding var selection: T
    var focus: FocusState<LookField?>.Binding
    /// Violet's tokens are read as this draws: the stamp makes it draw again when they change, in place
    let stamp: String
    var style: Style = .segments
    let name: (T) -> String
    @ViewBuilder let option: (T, Bool) -> Option
    @Environment(\.layoutDirection) private var direction

    private var spacing: CGFloat { if case .loose(let s, _) = style { return s } else { return 0 } }
    private var radius: CGFloat {
        if case .loose(_, let r) = style { return r }
        return Look.current == .violet ? 7 : 10
    }

    var body: some View {
        let focused = focus.wrappedValue == field
        HStack(spacing: spacing) {
            ForEach(options, id: \.self) { item in
                let on = item == selection
                option(item, on)
                    .contentShape(Rectangle())
                    .onTapGesture { choose(item) }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(name(item))
                    .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
                    .accessibilityAction { choose(item) }
            }
        }
        .padding(style == .segments ? 2 : 0)
        .background { if style == .segments { RoundedRectangle(cornerRadius: radius, style: .continuous).fill(Violet.fill) } }
        .overlay {
            if focused {
                RoundedRectangle(cornerRadius: radius + 3, style: .continuous)
                    .strokeBorder(Color(nsColor: .controlAccentColor), lineWidth: 2.5)
                    .padding(-4)
                    .allowsHitTesting(false)
            }
        }
        .contentShape(Rectangle())
        // .edit: reached with Tab whether or not the Mac's "Keyboard navigation" is on, as a text field is
        .focusable(interactions: .edit)
        .focused(focus, equals: field)
        .focusEffectDisabled()
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow, .home, .end]) { press in
            guard press.modifiers.isDisjoint(with: [.command, .option, .control]),
                  let at = options.firstIndex(of: selection) else { return .ignored }
            let forward: KeyEquivalent = direction == .rightToLeft ? .leftArrow : .rightArrow
            let to: Int
            switch press.key {
            case .home: to = 0
            case .end: to = options.count - 1
            case .upArrow: to = max(0, at - 1)
            case .downArrow: to = min(options.count - 1, at + 1)
            default: to = min(options.count - 1, max(0, at + (press.key == forward ? 1 : -1)))
            }
            if to != at {
                selection = options[to]
                // the focus stays on the group, so VoiceOver is told what is chosen now
                AccessibilityNotification.Announcement(name(options[to])).post()
            }
            return .handled
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
        .accessibilityValue(name(selection))
    }

    private func choose(_ item: T) {
        if selection != item { selection = item }
        focus.wrappedValue = field
    }
}

/// A piece of the window, as it is now: the sidebar's edge, a short conversation and the composer. Drawn from the
/// window's own tokens and keys at their real sizes; it takes no clicks and no focus.
struct LookStage: View {
    let ringPlace: RingPlace
    let engine: RingEngine

    var body: some View {
        GeometryReader { g in
            HStack(spacing: 0) {
                if g.size.width >= 396 { sidebar }
                conversation(tall: g.size.height >= 330, roomy: g.size.height >= 246)
            }
        }
        .background(Violet.ground)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Violet.ink.opacity(0.12), lineWidth: 1))
        .allowsHitTesting(false)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            // the window's own three buttons, as marks
            HStack(spacing: 6) {
                ForEach(0..<3, id: \.self) { _ in Circle().fill(Violet.ink.opacity(0.14)).frame(width: 9, height: 9) }
            }
            .padding(.leading, 8)
            .frame(height: 34)
            row("Chat", symbol: "square.and.pencil")
            row("Missions", symbol: "flag")
            row("Rain today", chosen: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .frame(width: 148)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Violet.side)
        .overlay(alignment: .trailing) { Rectangle().fill(Violet.line).frame(width: 1) }
    }

    private func row(_ text: String, symbol: String? = nil, chosen: Bool = false) -> some View {
        HStack(spacing: 10) {
            if let symbol { Image(systemName: symbol).font(.system(size: 13)).frame(width: 16) }
            Text(text).lineLimit(1)
        }
        .font(Violet.text(13.5))
        .foregroundStyle(Violet.ink)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background { if chosen { RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Violet.fillSelected) } }
    }

    /// The conversation stands on the composer, as in the window; where the preview is short its top goes under the edge.
    private func conversation(tall: Bool, roomy: Bool) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            // your message (YourMessage in AgentView.swift); a short preview keeps the reply and the composer
            if roomy { HStack(spacing: 0) {
                Spacer(minLength: 40)
                Text("Will it rain today?")
                    .font(Violet.text(15))
                    .foregroundStyle(Violet.ink)
                    .padding(.horizontal, 15)
                    .padding(.vertical, 10)
                    .background(RoundedRectangle(cornerRadius: Violet.bubble, style: .continuous).fill(Violet.fill))
            } }
            turn {
                Text("Light rain around four.")
                    .font(Violet.text(15.5))
                    .foregroundStyle(Violet.ink)
                    .lineSpacing(5)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, textInset)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if tall { StepPill(text: "Looked it up").padding(.leading, textInset) }
            composer.padding(.top, 2)
        }
        .padding(.horizontal, 28)
        .padding(.bottom, 16)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    }

    /// The agent's turn with the ring where the chosen placement puts it: the sizes and offsets of AgentScreen.turn
    /// (AgentView.swift), at rest. Change them there and here together.
    @ViewBuilder private func turn<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        switch ringPlace {
        case .beside:
            content().overlay(alignment: .topLeading) { ring(34).offset(x: textInset - 34 - 8, y: -6) }
        case .above:
            VStack(alignment: .leading, spacing: 4) {
                ring(32).padding(.leading, textInset - 7)
                content()
            }
        case .named:
            VStack(alignment: .leading, spacing: 6) {
                ring(24).padding(.leading, textInset - 5)
                content()
            }
        }
    }

    private func ring(_ size: CGFloat) -> some View {
        AgentRing(mode: .idle, engine: engine).frame(width: size, height: size)
    }

    /// The composer at rest (Composer.swift): its surface, its paddings and its own keys.
    private var composer: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Tell Violet")
                .font(Violet.text(15.5))
                // the text field's own prompt colour
                .foregroundStyle(Color(nsColor: .placeholderTextColor))
                .padding(.horizontal, textInset - 12)
                .padding(.top, 8)
                .padding(.bottom, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 8) {
                // the composer's own keys, for show: no clicks (the stage takes none) and no stop for Tab
                Button {} label: { Image(systemName: "plus").font(.system(size: 14, weight: .medium)) }
                    .buttonStyle(RoundKey(dark: false)).focusable(false)
                Spacer(minLength: 8)
                Button {} label: { Image(systemName: "mic") }
                    .buttonStyle(MicKey(on: false)).focusable(false)
                Button {} label: { VoiceBars() }
                    .buttonStyle(ActionKey(tone: .live)).focusable(false)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: Violet.composer, style: .continuous).fill(Violet.raised))
        .glass(radius: Violet.composer)
        .shadow(color: .black.opacity(Look.current == .liquid ? 0.04 : 0), radius: 4, y: 3)
        .shadow(color: .black.opacity(Look.current == .liquid ? 0.05 : 0), radius: 12)
    }
}
