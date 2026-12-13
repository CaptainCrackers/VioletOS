// The look, drawn from four references measured with extract-taste (companion/mac/taste): gentle.systems and
// 1x.tech/neo for the ground, the ink and the pills, truffle.net for the one dark key and its hover, apple.com for
// the type and the material; and from ChatGPT's own app (taste/chatgpt-study.md, read with REA) for the chat's
// proportions and springs. Apple's calm, Teenage Engineering's small caps and one orange.
import AppKit
import CoreText
import SwiftUI

enum Violet {
    // Each colour has a light and a dark value (dark after ChatGPT's own greys, read with REA: #131313 to #303030).
    private static func pair(_ light: NSColor, _ dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light })
    }
    private static func white(_ w: CGFloat, _ a: CGFloat = 1) -> NSColor { NSColor(white: w, alpha: a) }

    private static func rgb(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255, blue: CGFloat(hex & 0xff) / 255, alpha: 1)
    }

    // The ground and its tones: aluminium (the default: neutral, never pure white, after gentle #f6f6f6 and neo
    // #f7f7f7; in the dark a neutral charcoal) or one of the four grounds taken from photographs (taste/grounds):
    // each keeps its photo's hue, lifted to a window's lightness, with ink tinted toward the same hue.
    private static var p: Theme.Palette? { Theme.current.palette }
    /// the Studio look on the aluminium ground (taste/studio): pure white, flat grey tiles, black keys, no lines
    private static var studio: Bool { Look.current == .studio && p == nil }

    static var ground: Color { p.map { pair(rgb($0.ground.0), rgb($0.ground.1)) } ?? (studio ? pair(white(1), rgb(0x0b0b0b)) : pair(white(0.969), rgb(0x1c1c1d))) }
    /// a raised surface: the composer, cards
    static var raised: Color { p.map { pair(rgb($0.raised.0), rgb($0.raised.1)) } ?? (studio ? pair(rgb(0xf0f0f0), rgb(0x1c1c1c)) : pair(white(1), rgb(0x2a2a2b))) }
    /// pills, keys at rest and your messages: ink at a few percent over the ground
    static var fill: Color { p.map { inkPair($0, 0.06, 0.08) } ?? (studio ? pair(white(0, 0.059), white(1, 0.1)) : pair(white(0, 0.055), white(1, 0.08))) }
    /// under the pointer: clearly more than at rest
    static var fillHover: Color { p.map { inkPair($0, 0.10, 0.13) } ?? (studio ? pair(white(0, 0.09), white(1, 0.14)) : pair(white(0, 0.095), white(1, 0.13))) }
    /// the one that is chosen: more again, so chosen, hovered and resting read apart
    static var fillSelected: Color { p.map { inkPair($0, 0.12, 0.15) } ?? (studio ? pair(white(0, 0.059), white(1, 0.1)) : pair(white(0, 0.11), white(1, 0.15))) }
    /// the sidebar, a step off the ground
    static var side: Color { p.map { pair(rgb($0.side.0), rgb($0.side.1)) } ?? (studio ? pair(white(1), rgb(0x0b0b0b)) : pair(white(0.935), rgb(0x151516))) }
    // ink: by alpha, never a grey hex (neo 72% / 44%, truffle 80% / 60%); tinted grounds take a tinted ink
    static var ink: Color { p.map { inkPair($0, 1, 1) } ?? (studio ? pair(white(0, 1), rgb(0xebebeb)) : pair(white(0, 0.84), white(1, 0.92))) }
    static var inkSoft: Color { p.map { inkPair($0, 0.66, 0.60) } ?? (studio ? pair(white(0, 0.56), white(1, 0.6)) : pair(white(0, 0.52), white(1, 0.6))) }
    static var inkFaint: Color { p.map { inkPair($0, 0.51, 0.42) } ?? (studio ? pair(white(0, 0.44), white(1, 0.42)) : pair(white(0, 0.34), white(1, 0.38))) }
    static var line: Color { p.map { inkPair($0, 0.08, 0.08) } ?? (studio ? pair(white(0, 0.06), white(1, 0.1)) : pair(white(0, 0.07), white(1, 0.08))) }
    /// the one dark object: the send key (truffle rgba(0,0,0,.8)); in the dark it turns light
    static var key: Color { p.map { pair(rgb($0.key), rgb($0.ink.1)) } ?? (studio ? pair(rgb(0x000000), rgb(0xffffff)) : pair(white(0, 0.84), white(1, 0.92))) }
    /// what stands on the key
    static var onKey: Color { p.map { pair(rgb($0.raised.0), rgb($0.ground.1)) } ?? pair(white(1), white(0.08)) }

    /// Studio's one hover: the tile under the pointer darkens (lightens in the dark) by a few percent
    static var hoverTint: Color { pair(white(0, 0.035), white(1, 0.055)) }
    /// an outline where a look has them; Studio has none (tiles stand on their own fill)
    static var edge: Color { Look.current == .studio ? .clear : line }
    /// the chosen segment of a set (a tab, a filter): lifted to the ground in Studio, so it reads on its grey track
    static var chosen: Color { Look.current == .studio ? ground : raised }

    private static func inkPair(_ p: Theme.Palette, _ light: CGFloat, _ dark: CGFloat) -> Color {
        pair(rgb(p.ink.0).withAlphaComponent(light), rgb(p.ink.1).withAlphaComponent(dark))
    }
    /// one colour, only for the talk key and where something is live: black (the default), the brand's red, or orange
    static var live: Color { KeyTone.current.fill }
    /// what stands on the talk key
    static var onLive: Color { KeyTone.current.onFill }

    // shapes: the liquid look rounds them (neo cards 24, ChatGPT's composer 28); the Violet look keeps them tight
    static var card: CGFloat { Look.current == .violet ? 8 : 24 }
    static var bubble: CGFloat { Look.current == .violet ? 8 : 22 }
    static var composer: CGFloat { Look.current == .violet ? 10 : (Look.current == .studio ? 28 : 26) }
    /// a tile in a stack (Studio): rows that stand apart by a hair of white instead of hairlines
    static var tile: CGFloat { Look.current == .violet ? 8 : (Look.current == .studio ? 18 : 22) }
    /// the shape of a small control: a capsule, or a tight rounded rectangle in the Violet look
    static var pill: AnyShape {
        switch Look.current {
        case .violet: return AnyShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        // studio has no capsules: its keys are tiles with soft corners (19 at 63 tall, so ~0.3 of a key's height)
        case .studio: return AnyShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        default: return AnyShape(Capsule(style: .continuous))
        }
    }
    /// a chosen tile in studio: one tone step darker than a tile (#e0e0e0 on white), never black
    static var chosenTile: Color { Look.current == .studio ? pair(white(0, 0.12), white(1, 0.17)) : key }
    /// the words on a chosen tile
    static var onChosenTile: Color { Look.current == .studio ? ink : onKey }
    /// a problem, said on a light red tile: the mission's "The problem" (the one place the page uses a colour)
    static var problemTile: Color { pair(rgb(0xf9dbd7), rgb(0x3a1d1b)) }
    /// its heading, a deeper red that reads on that tile
    static var problemInk: Color { pair(rgb(0xb3261e), rgb(0xff9b91)) }
    /// the shape of a round key
    static var round: AnyShape { Look.current == .violet ? AnyShape(RoundedRectangle(cornerRadius: 7, style: .continuous)) : AnyShape(Circle()) }
    static let column: CGFloat = 700     // ChatGPT 42–48 rem

    // motion: springs that start from where things are, so everything can be caught mid-way (Apple, ChatGPT)
    /// the default: critically damped, ≈ 350 ms
    static let spring = Animation.spring(response: 0.36, dampingFraction: 1)
    /// VIOLET_SLOW=10: motion ten times slower, to see each frame of it (a debugging aid)
    static let slow: Double = Double(ProcessInfo.processInfo.environment["VIOLET_SLOW"] ?? "") ?? 1
    /// something picked up and put down (your message leaving the composer): a little give
    static let lift = Animation.spring(response: 0.42, dampingFraction: 0.82)
    /// large moves (the composer gliding from the middle to the bottom)
    static let glide = Animation.spring(response: 0.55, dampingFraction: 0.9)
    /// words resolving out of a blur: neo's overdamped spring, ≈ 750 ms in
    static let resolve = Animation.spring(response: 0.5, dampingFraction: 1.15)
    /// a fill fading in under the pointer (truffle 250 ms (.16,1,.3,1))
    static let hover = Animation.timingCurve(0.16, 1, 0.3, 1, duration: 0.25)
    /// a key pressed: to 0.98 in 160 ms (truffle)
    static let press = Animation.timingCurve(0.22, 1, 0.36, 1, duration: 0.16)

    // type: SF Pro at one weight for what is read; Space Grotesk Light, the agent's own face on the phone and the
    // site, for the few large words; small caps for labels (TE)
    static func text(_ size: CGFloat = 15) -> Font { .system(size: size, weight: .regular) }
    /// the large words: Space Grotesk Light (track them only slightly: -0.01em, so nothing looks squeezed)
    static func display(_ size: CGFloat) -> Font {
        // Studio sets its big words in SF Pro Rounded Light (taste/studio); the other looks in Space Grotesk Light
        Look.current == .studio ? .system(size: size, weight: .light, design: .rounded) : .custom("SpaceGrotesk-Light", size: size)
    }

    /// Registers the bundled Inter and Space Grotesk (SIL Open Font License, Fonts/) for this process.
    static func registerFonts() {
        for url in Bundle.main.urls(forResourcesWithExtension: "ttf", subdirectory: nil) ?? [] {
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
    }
}

/// A small label, as written (no capitals): a section's name, a state.
struct Caps: View {
    let text: String
    var color: Color = Violet.inkSoft
    init(_ text: String, color: Color = Violet.inkSoft) { self.text = text; self.color = color }
    var body: some View {
        Text(text)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(color)
    }
}

/// A pill, 26 high: the one shape of every small control and label (gentle.systems). Its fill fades in under the
/// pointer and it goes to 0.98 when pressed.
struct Pill: ButtonStyle {
    enum Kind { case plain, dark, raised }
    var kind: Kind = .plain
    var height: CGFloat = 28

    func makeBody(configuration: Configuration) -> some View {
        PillBody(configuration: configuration, kind: kind, height: height)
    }

    private struct PillBody: View {
        let configuration: Configuration
        let kind: Kind
        let height: CGFloat
        @State private var hover = false
        @Environment(\.isEnabled) private var enabled

        var body: some View {
            configuration.label
                .font(Violet.text(studio ? 14 : 13))
                .lineLimit(1)
                .padding(.horizontal, studio ? 16 : 13)
                .frame(height: height)
                .foregroundStyle(kind == .dark && !studio ? Violet.onKey : Violet.ink)
                // The hover lives in the key's own fill, with its own animation: an animation on the whole key would
                // re-time its words whenever the key moved under the pointer (a list opening), and they would trail.
                .background {
                    ZStack {
                        shape.fill(fill)
                        // Studio: a tile that steps one tone darker under the pointer (no black keys with words)
                        if studio && hover { shape.fill(Violet.hoverTint) }
                    }
                    .animation(Violet.hover, value: hover)
                }
                .overlay { if kind == .raised && Look.current != .studio { Violet.pill.stroke(Violet.line, lineWidth: 1).padding(0.5) } }
                .contentShape(shape)
                .scaleEffect(configuration.isPressed ? (studio ? 0.985 : 0.98) : 1)
                .animation(Violet.press, value: configuration.isPressed)
                .opacity(enabled ? 1 : 0.4)
                // a key moves as one: its words never travel apart from its tile when the key moves
                .geometryGroup()
                .onHover { hover = $0 }
        }

        private var studio: Bool { Look.current == .studio }
        /// studio: a tile with corners at ~0.3 of its height (19 at 63); elsewhere the pill
        private var shape: AnyShape {
            studio ? AnyShape(RoundedRectangle(cornerRadius: (height * 0.3).rounded(), style: .continuous)) : Violet.pill
        }

        private var fill: Color {
            // studio: every key with words is the same grey tile (black 6%), which reads on the page and on a tile
            if studio { return Violet.fill }
            switch kind {
            case .plain: return Look.current == .studio ? Violet.fill : (hover ? Violet.raised : Violet.fill)
            case .raised: return Look.current == .studio ? Violet.raised : (hover ? Violet.fillHover : Violet.raised)
            case .dark: return Violet.key
            }
        }
    }
}

/// A round key with one symbol: send, stop.
struct RoundKey: ButtonStyle {
    var dark = true
    var size: CGFloat = 32

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: size * 0.44, weight: .semibold))
            .foregroundStyle(dark ? Violet.onKey : Violet.inkSoft)
            .frame(width: size, height: size)
            .background(Violet.round.fill(dark ? Violet.key : Violet.fill))
            .contentShape(Violet.round)
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .animation(Violet.press, value: configuration.isPressed)
    }
}

extension View {
    /// Apple's material where the system has it (Liquid Glass, macOS 26), a frosted raised surface where it does not.
    @ViewBuilder func glass(radius: CGFloat) -> some View {
        if Look.current == .studio {
            // Studio: a flat tile, no glass and no line
            self
        } else if Look.current == .violet || Theme.current != .aluminium {
            // the Violet look, and every coloured ground: a solid surface and one hairline, no glass (glass over a
            // tinted ground reads as a second, muddier colour)
            self.overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Violet.line, lineWidth: 1))
        } else if #available(macOS 26.0, *) {
            self.glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: radius, style: .continuous))
        } else {
            self.background(.regularMaterial, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
        }
    }

    /// The text resolving out of a 2 px blur, as on neo: opacity and blur only, nothing moves.
    func resolving(_ shown: Bool) -> some View {
        self.blur(radius: shown ? 0 : 2.5).opacity(shown ? 1 : 0)
    }
}

/// Entering by resolving out of a blur (neo), for words and replies.
struct ResolveModifier: ViewModifier {
    let shown: Bool
    func body(content: Content) -> some View { content.resolving(shown) }
}

extension AnyTransition {
    static var resolve: AnyTransition {
        .modifier(active: ResolveModifier(shown: false), identity: ResolveModifier(shown: true))
    }
    /// Your message lifting out of the composer: up from below, a touch small, then settled.
    static var lift: AnyTransition {
        .asymmetric(insertion: .modifier(active: LiftModifier(on: false), identity: LiftModifier(on: true)), removal: .opacity)
    }
}

struct LiftModifier: ViewModifier {
    let on: Bool
    func body(content: Content) -> some View {
        content.offset(y: on ? 0 : 26).scaleEffect(on ? 1 : 0.94, anchor: .bottomTrailing).opacity(on ? 1 : 0)
    }
}

/// Light, dark, or as the Mac is: kept in UserDefaults as `appearance` (so `-appearance dark` sets it for one run).
enum Appearance: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }
    var scheme: ColorScheme? { self == .light ? .light : self == .dark ? .dark : nil }
    var symbol: String { self == .light ? "sun.max" : self == .dark ? "moon" : "circle.lefthalf.filled" }
    var next: Appearance { self == .system ? .light : self == .light ? .dark : .system }
    var name: String { self == .system ? "As the Mac is" : self == .light ? "Light" : "Dark" }
}

/// In-memory cache of appearance `UserDefaults` values, refreshed automatically on
/// `UserDefaults.didChangeNotification` so `Violet.*` style getters avoid per-view defaults I/O.
private final class StyleDefaultsCache {
    static let shared = StyleDefaultsCache()

    private let lock = NSLock()
    private var _look: Look = .studio
    private var _keyTone: KeyTone = .black
    private var _theme: Theme = .aluminium
    private var _texture: Texture = .none
    private var observer: NSObjectProtocol?

    private init() {
        reload()
        observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: AgentIsolation.defaults,
            queue: nil
        ) { [weak self] _ in
            self?.reload()
        }
    }

    private func reload() {
        let d = AgentIsolation.defaults
        let l = Look(rawValue: d.string(forKey: "look") ?? "") ?? .studio
        let k = KeyTone(rawValue: d.string(forKey: "keyTone") ?? "") ?? .black
        let th = Theme(rawValue: d.string(forKey: "theme") ?? "") ?? .aluminium
        let tx = Texture(rawValue: d.string(forKey: "texture") ?? "") ?? .none
        lock.lock()
        _look = l
        _keyTone = k
        _theme = th
        _texture = tx
        lock.unlock()
    }

    var look: Look { lock.lock(); defer { lock.unlock() }; return _look }
    var keyTone: KeyTone { lock.lock(); defer { lock.unlock() }; return _keyTone }
    var theme: Theme { lock.lock(); defer { lock.unlock() }; return _theme }
    var texture: Texture { lock.lock(); defer { lock.unlock() }; return _texture }
}

/// The look: Liquid (rounded, Liquid Glass) or Violet (the brand's: tight corners, solid surfaces, hairlines).
enum Look: String, CaseIterable, Identifiable {
    case studio, liquid, violet
    var id: String { rawValue }
    var name: String { self == .studio ? "Studio" : self == .liquid ? "Liquid glass" : "Violet" }
    /// Studio is the default: white, flat grey tiles, black keys (taste/studio)
    static var current: Look { StyleDefaultsCache.shared.look }
}

/// The talk key's colour.
enum KeyTone: String, CaseIterable, Identifiable {
    case black, red, orange
    var id: String { rawValue }
    var name: String { rawValue.capitalized }
    /// the key in this colour (settings show all three)
    var fill: Color {
        switch self {
        case .black: return Violet.key
        case .red: return Color(red: 0.722, green: 0.161, blue: 0.122)      // #b8291f
        case .orange: return Color(red: 0.925, green: 0.357, blue: 0.141)   // #ec5b24
        }
    }
    /// what stands on it
    var onFill: Color { self == .black ? Violet.onKey : .white }
    static var current: KeyTone { StyleDefaultsCache.shared.keyTone }
}

/// The window as ChatGPT's and Codex's are: an empty unified toolbar under a hidden title, so the Mac draws its own
/// close, minimise and zoom buttons further in from the corner (centred in the 52-point bar) and rounds the
/// window's corners as it rounds every window with a toolbar.
struct WindowChrome: NSViewRepresentable {
    final class ChromeView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let w = window, w.toolbar == nil {
                WindowChrome.apply(to: w)
            }
        }
    }

    func makeNSView(context: Context) -> ChromeView {
        ChromeView()
    }

    func updateNSView(_ view: ChromeView, context: Context) {
        if let w = view.window, w.toolbar == nil {
            Self.apply(to: w)
        }
    }

    static func apply(to w: NSWindow) {
        w.styleMask.insert(.fullSizeContentView)
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        let bar = NSToolbar(identifier: "violet.window")
        bar.showsBaselineSeparator = false
        bar.displayMode = .iconOnly
        w.toolbar = bar
        w.toolbarStyle = .unified
        w.titlebarSeparatorStyle = .none
    }
}


/// The ground: aluminium, or one taken from a photograph (taste/grounds: measured, then lifted to a window's
/// lightness with the contrast checked: ink 13:1, soft 4.6:1, faint 3:1 on every surface).
enum Theme: String, CaseIterable, Identifiable {
    case aluminium, sage, paper, mist, olive, slate, graphite, felt, night
    var id: String { rawValue }
    var name: String { rawValue.capitalized }
    static var current: Theme { StyleDefaultsCache.shared.theme }

    /// light and dark of each tone (the ink's softer levels are its alphas)
    struct Palette {
        let ground: (UInt32, UInt32), raised: (UInt32, UInt32), side: (UInt32, UInt32), ink: (UInt32, UInt32)
        let key: UInt32
    }

    var palette: Palette? {
        switch self {
        case .aluminium: return nil
        case .sage: return Palette(ground: (0xdee9e5, 0x171d1b), raised: (0xeff5f3, 0x222927), side: (0xd3e0db, 0x0f1513), ink: (0x17211d, 0xe4ebe8), key: 0x1c2522)
        case .paper: return Palette(ground: (0xeee9dd, 0x1e1c14), raised: (0xf9f7f0, 0x2a2720), side: (0xe4dfd2, 0x16140d), ink: (0x221e14, 0xece9e2), key: 0x262318)
        case .mist: return Palette(ground: (0xdde9ec, 0x161d1f), raised: (0xeef5f6, 0x22292b), side: (0xd2dfe2, 0x0f1517), ink: (0x162022, 0xe4ebed), key: 0x1b2527)
        case .olive: return Palette(ground: (0xe6e4d3, 0x1e1c13), raised: (0xf2f0e7, 0x29281e), side: (0xdcdac8, 0x16140b), ink: (0x201e12, 0xebeae0), key: 0x252317)
        // dark-first, from the second set of photographs: the dark variant is the photo's own tone
        case .slate: return Palette(ground: (0xdadee2, 0x2b2d30), raised: (0xe9ebed, 0x373a3d), side: (0xd0d4d9, 0x222528), ink: (0x1b1e22, 0xe7eaec), key: 0x202327)
        case .graphite: return Palette(ground: (0xe8e8e8, 0x2d2d2d), raised: (0xf5f5f5, 0x393939), side: (0xdedede, 0x242424), ink: (0x1e1e1e, 0xe9e9e9), key: 0x232323)
        case .felt: return Palette(ground: (0xe3e8e5, 0x2b2e2c), raised: (0xf1f4f2, 0x373b39), side: (0xd8dedb, 0x222624), ink: (0x1b1f1d, 0xe7eae8), key: 0x202422)
        case .night: return Palette(ground: (0xe7e5ec, 0x161419), raised: (0xf4f2f7, 0x222025), side: (0xdedbe3, 0x0e0c11), ink: (0x1f1d23, 0xeae8ed), key: 0x242227)
        }
    }

    /// the ones taken from dark photographs show their dark tone in settings
    var darkFirst: Bool { [.slate, .graphite, .felt, .night].contains(self) }

    /// the swatch in settings
    var swatch: Color {
        guard let p = palette else { return Color(white: 0.969) }
        let hex = darkFirst ? p.ground.1 : p.ground.0
        return Color(red: Double((hex >> 16) & 0xff) / 255, green: Double((hex >> 8) & 0xff) / 255, blue: Double(hex & 0xff) / 255)
    }
}


/// A texture over the ground, drawn in code (taste/grounds): grain, per-pixel noise as in the dark photographs, or
/// pile, short vertical runs as in felt and velvet. White where the noise is above zero, black below, at a few percent.
enum Texture: String, CaseIterable, Identifiable {
    case none, grain, pile
    var id: String { rawValue }
    var name: String { self == .none ? "None" : rawValue.capitalized }
    static var current: Texture { StyleDefaultsCache.shared.texture }

    /// strength, light and dark (taste/grounds: grain .02 / .035, pile .025 / .05)
    func alpha(dark: Bool) -> CGFloat {
        switch self {
        case .none: return 0
        case .grain: return dark ? 0.035 : 0.02
        case .pile: return dark ? 0.05 : 0.025
        }
    }

    private static var tiles: [String: NSImage] = [:]

    /// a 256-pixel tile, made once, drawn at the screen's pixel size so each value is one device pixel
    func tile(dark: Bool) -> NSImage? {
        guard self != .none else { return nil }
        let key = "\(rawValue)-\(dark)"
        if let t = Self.tiles[key] { return t }
        let size = 256
        var seed: UInt64 = self == .pile ? 7 : 3
        func r() -> Double { seed = (seed * 16807) % 2147483647; return Double(seed) / 2147483647 }
        var v = [Double](repeating: 0, count: size * size)
        if self == .pile {
            for x in 0..<size {
                var y = 0
                while y < size {
                    let run = 2 + Int(r() * 3), n = r() * 2 - 1
                    var k = 0
                    while k < run && y < size { v[y * size + x] = n; k += 1; y += 1 }
                }
            }
        } else {
            for i in 0..<v.count { v[i] = r() * 2 - 1 }
        }
        let a = Double(alpha(dark: dark))
        var px = [UInt8](repeating: 0, count: size * size * 4)
        for i in 0..<v.count {
            let n = v[i], w: UInt8 = n > 0 ? 255 : 0, al = UInt8(min(255, abs(n) * a * 255))
            // premultiplied
            let c = UInt8((Double(w) * Double(al)) / 255)
            px[i * 4] = c; px[i * 4 + 1] = c; px[i * 4 + 2] = c; px[i * 4 + 3] = al
        }
        guard let provider = CGDataProvider(data: Data(px) as CFData),
              let cg = CGImage(width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: size * 4,
                               space: CGColorSpace(name: CGColorSpace.sRGB)!,
                               bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                               provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return nil }
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let image = NSImage(cgImage: cg, size: NSSize(width: CGFloat(size) / scale, height: CGFloat(size) / scale))
        Self.tiles[key] = image
        return image
    }
}

/// The texture over the whole window, under the pointer's reach (it takes no clicks).
struct TextureLayer: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        if let tile = Texture.current.tile(dark: scheme == .dark) {
            Image(nsImage: tile).resizable(resizingMode: .tile).interpolation(.none)
                .allowsHitTesting(false)
                .ignoresSafeArea()
        }
    }
}
