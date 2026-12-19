// The agent's ring: the agent as dust on a circle, dense on the line and thinning away from it, each grain on its
// own slow orbit. A voice enters at the top and runs round both sides; thinking, a comet goes round.
// Ported from ring() in violet-site/src/osagent.js (the same seed and grains). On the Mac the grains are round, the
// ring breathes on two slow rhythms, and modes blend into each other over a few tenths of a second instead of
// switching, so nothing in it ever jumps.
import SwiftUI

final class RingEngine {
    /// build: it is working through steps (a build, a tool), drawn as it thinks; load: it is waiting for something to arrive
    enum Mode { case idle, listen, think, speak, build, load }

    /// `extra`: one of the grains that join the ring only while it thinks or listens (at rest it is as it always was)
    private struct Grain { let a, o, s, v, ph, k, faint, rate: Double; var extra = false }

    var mode: Mode = .idle
    private var level = 0.0, eased = 0.0, spin = 0.0, acc = 0.0, t = 0.0
    /// how much of each mode is showing, each eased towards 0 or 1
    private var thinkMix = 0.0, idleMix = 1.0, spinRate = 0.2
    /// how many of the extra grains have gathered: 0 at rest, 1 while it thinks or listens
    private var joinMix = 0.0
    /// how much of building and of loading is showing
    private var loadMix = 0.0
    private var history = [Double](repeating: 0, count: 40)
    private var head = 0
    private var grains: [Grain] = []
    private var last: Date?

    init(points: Int = 90) {
        // mulberry32, seeded as the site seeds it
        var state = UInt32(truncatingIfNeeded: points * 7 + 3)
        func rnd() -> Double {
            state = state &+ 0x6d2b79f5
            var x = (state ^ (state >> 15)) &* (1 | state)
            x = (x &+ ((x ^ (x >> 7)) &* (61 | x))) ^ x
            return Double(x ^ (x >> 14)) / 4294967296
        }
        let tau = Double.pi * 2
        for _ in 0..<Int(Double(points) * 3.4) {
            let stray = rnd() < 0.2
            let o = stray ? (rnd() < 0.72 ? 1 : -0.7) * (0.07 + pow(rnd(), 2) * 0.3) : (rnd() + rnd() + rnd() - 1.5) * 0.085
            let a = rnd() * tau
            let s = 0.55 + pow(rnd(), 2) * 1.3
            let v = (0.35 + rnd() * 0.9) * (rnd() < 0.85 ? 1 : -0.5)
            let ph = rnd() * tau
            let k = 0.35 + rnd() * 0.9
            grains.append(Grain(a: a, o: o, s: s, v: v, ph: ph, k: k, faint: stray ? 0.55 : 1, rate: 0.7 + 0.9 * Double(abs(ph.truncatingRemainder(dividingBy: 1)))))
        }
        // more of the same dust, finer and closer to the line, that gathers in while it thinks or listens
        for _ in 0..<Int(Double(points) * 2.4) {
            let o = (rnd() + rnd() + rnd() - 1.5) * 0.06
            let ph = rnd() * tau
            grains.append(Grain(a: rnd() * tau, o: o, s: 0.4 + pow(rnd(), 2) * 0.9, v: 0.3 + rnd() * 0.8, ph: ph,
                                k: 0.4 + rnd() * 0.9, faint: 1, rate: 0.7 + 0.9 * rnd(), extra: true))
        }
    }

    /// How loud the voice is now, 0 to 1 (a real level, or a pulse that decays).
    func push(_ l: Double) { level = max(level, max(0, min(1, l))) }

    /// True when the ring is in `.idle` and all active-mode blends and voice impulses have settled to rest.
    var isSettledIdle: Bool {
        mode == .idle && eased < 0.002 && level < 0.002 && thinkMix < 0.002 && joinMix < 0.002 && loadMix < 0.002
    }

    /// Resets frame-delta tracking before resuming from a paused idle state so `dt` does not jump.
    func resetClock() { last = nil }

    /// Steps by the time that has passed since the last frame.
    func step(to now: Date) {
        let dt = min(0.05, last.map { max(0, now.timeIntervalSince($0)) } ?? 1.0 / 60)
        guard dt > 0 || last == nil else { return }
        last = now
        t += dt
        eased += (level - eased) * (1 - exp(-dt * (level > eased ? 14 : 4.5)))
        level *= exp(-dt * 2.6)
        acc += dt
        while acc > 1.0 / 60 { history[head] = eased; head = (head + 1) % history.count; acc -= 1.0 / 60 }
        let blend = 1 - exp(-dt * 5)   // ≈ 0.4 s to change mode
        // building looks as thinking does: the three comets going round
        let thinking = mode == .think || mode == .build
        thinkMix += ((thinking ? 1 : 0) - thinkMix) * blend
        idleMix += ((mode == .idle ? 1 : 0) - idleMix) * blend
        loadMix += ((mode == .load ? 1 : 0) - loadMix) * blend
        // the extra grains drift in over about half a second and out a little slower
        let wantJoin = (mode == .think || mode == .listen || mode == .build || mode == .load) ? 1.0 : 0.0
        joinMix += (wantJoin - joinMix) * (1 - exp(-dt * (wantJoin > joinMix ? 3.0 : 2.0)))
        let wantSpin = thinking ? 1.3 : mode == .idle || mode == .load ? 0.25 : 0.45 + eased * 1.2
        spinRate += (wantSpin - spinRate) * blend
        spin += dt * spinRate
    }

    private func past(_ u: Double) -> Double {
        let n = history.count
        let back = min(n - 1, max(0, Int((u * Double(n - 1)).rounded())))
        return history[(head - 1 - back + 2 * n) % n]
    }

    /// Draws in a square of `size` about `centre`. `grain` scales the dots: the site draws on a canvas at twice its
    /// size, so on the Mac they are drawn larger to weigh the same.
    /// `fine` scales every dot on top of that (the small rings beside a line of text draw theirs a little finer).
    func draw(_ g: inout GraphicsContext, centre: CGPoint, size: Double, colour: Color, alpha: Double = 1, grain: Double = 1.45, fine: Double = 1) {
        let tau = Double.pi * 2
        // breathing: a slow rhythm and a quicker, smaller one, so it never reads as a metronome
        let breathe = 1 + 0.028 * sin(t * 0.82) + 0.011 * sin(t * 1.93 + 1.3)
        let R = size * 0.33 * (1 + 0.08 * eased) * breathe, px = max(1, size / 170 * grain) * fine
        // thinking: three soft comets chase each other round, a third of the circle apart, each a bright head with a
        // long tail fading behind it (the head's front edge is sharp, its tail long, as a thing in motion leaves it)
        let heads = (0..<3).map { k in t * 2.6 + Double(k) * tau / 3 }
        let every = size < 48 && thinkMix < 0.01 && loadMix < 0.01 ? 2 : 1
        // Resolve the dynamic colour once per frame and batch grain ellipses into 16 opacity buckets
        // so RenderBox issues at most 16 fill ops instead of 306–522 individual colour-resolved ops.
        let resolved = g.resolve(.color(colour))
        var buckets = Array(repeating: Path(), count: 16)
        for (i, d) in grains.enumerated() {
            if d.extra && (joinMix < 0.01 || i % every != 0) { continue }
            let a = d.a + spin * d.v * 0.5, c = cos(a), s = sin(a)
            let from = abs(atan2(c, -s)) / Double.pi
            // the extra grains keep to the line while a voice moves the others: the ring fills out, it does not scatter
            let L = past(from) * (1 - thinkMix) * (d.extra ? 0.45 : 1)
            var near = 0.0
            if thinkMix > 0.001 {
                for h in heads {
                    let behind = ((h - a).truncatingRemainder(dividingBy: tau) + tau).truncatingRemainder(dividingBy: tau)
                    let n = behind < Double.pi ? exp(-behind * 1.25) : exp(-pow(tau - behind, 2) * 22)
                    near = max(near, n)
                }
                near *= thinkMix
            }
            let breath = 0.02 * sin(t * 1.3 * d.rate + d.ph) + 0.008 * sin(t * 0.6 + d.ph * 2)
            // a slow wave runs round while it thinks; near a head the grains pull in tight to the line
            let wave = 0.016 * sin(3 * a - t * 2.2) * thinkMix
            var gather = 1 - 0.6 * near + 0.2 * thinkMix * (1 - near)
            // building and loading: where the grains are "on", from 0 to 1, and a small snap as a step lands
            var lit = 0.0, snap = 0.0
            if loadMix > 0.001 {
                // loading: one arc sweeps round; its head runs ahead and its tail catches up, so it stretches and
                // gathers as it goes (the rhythm of a spinner, in dust)
                let head = t * 3.6 + 0.7 * sin(t * 2.1)
                let len = 1.25 + 0.95 * sin(t * 2.1 + 1.4)
                let behind = ((head - a).truncatingRemainder(dividingBy: tau) + tau).truncatingRemainder(dividingBy: tau)
                if behind <= len { lit += min(1, behind / 0.1) * min(1, (len - behind) / 0.4) * loadMix }
            }
            let other = loadMix
            let on = lit / max(other, 0.001)
            gather = gather * (1 - other) + (1.3 - 1.05 * on) * other
            let r = R * (1 + d.o * gather * (1 + 2.4 * L * d.k + 0.5 * eased) + 0.18 * L + breath + wave + snap)
            // a voice moves the grains outward and brightens them; it barely grows them, so the ring stays fine
            let sz = min(px * 2.6, px * d.s * (0.85 + 0.28 * L + 0.45 * near + 0.35 * on * other ) * (1 + 0.06 * sin(t * 1.1 * d.rate + d.ph)))
            let quiet = 0.8 + 0.2 * L - 0.08 * idleMix
            var base = quiet * (1 - thinkMix) + (0.28 + 0.72 * near / max(thinkMix, 0.001)) * thinkMix
            base = base * (1 - other) + (0.12 + 0.88 * on) * other
            let shimmer = 0.94 + 0.06 * sin(t * 0.9 * d.rate + d.ph * 3)
            let join = d.extra ? joinMix * 0.85 : 1
            let op = alpha * min(1, base * shimmer * (d.faint < 1 ? 0.7 : 1) * (1 - min(0.45, abs(d.o) * 1.2))) * join
            guard op > 0.005 else { continue }
            let bucket = max(0, min(15, Int(op * 15.999)))
            let x = centre.x + c * r, y = centre.y + s * r
            buckets[bucket].addEllipse(in: CGRect(x: x - sz / 2, y: y - sz / 2, width: sz, height: sz))
        }
        let savedOpacity = g.opacity
        for b in 0..<16 where !buckets[b].isEmpty {
            g.opacity = savedOpacity * (Double(b + 1) / 16.0)
            g.fill(buckets[b], with: resolved)
        }
        g.opacity = savedOpacity
    }
}

/// Keep the same space for the live mark as a reply starts, streams and settles.
struct ReplyMark: View {
    let current: Bool
    let mode: RingEngine.Mode
    var pulse = 0
    var engine: RingEngine?
    var name: String?

    var body: some View {
        HStack(spacing: 6) {
            if current {
                AgentRing(mode: mode, pulse: pulse, engine: engine, keepMoving: true)
                    .frame(width: 28, height: 28)
            } else {
                Image(systemName: "circle.dotted").font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Violet.inkSoft).frame(width: 28, height: 28)
            }
            if let name { Text(name).font(Violet.text(12).weight(.medium)).foregroundStyle(Violet.inkSoft) }
        }
        .accessibilityHidden(true)
        .padding(.leading, textInset - 5)
    }
}

/// The ring as a view. Give it an engine to share one ring between places (it then keeps its motion as it moves).
struct AgentRing: View {
    var mode: RingEngine.Mode = .idle
    /// each change is a pulse of voice that decays
    var pulse: Int = 0
    /// a real level, 0 to 1, when there is one
    var level: Double? = nil
    var colour: Color = Violet.ink
    var engine: RingEngine? = nil
    /// Only the current reply keeps breathing. History uses static dots.
    var keepMoving = false
    @State private var own = RingEngine()
    @State private var idlePaused = true
    @Environment(\.accessibilityReduceMotion) private var still
    @ObservedObject private var sight = RingSight.shared
    /// drawn off screen for a picture (--snapshot): its window is never in view, and the ring moves all the same
    private static let photographed = Snapshot.directory != nil

    /// How often it is drawn. At rest it settles at 30 frames a second (then stops); at work, 60, and 30 for a small
    /// ring beside a line of text, where more cannot be seen.
    static func interval(_ mode: RingEngine.Mode, side: Double) -> Double {
        mode == .idle || side <= 44 ? 1.0 / 30 : 1.0 / 60
    }

    var body: some View {
        let e = engine ?? own
        // nobody can see it (the app is hidden, or its windows are covered or in the Dock): it stands still, as
        // drawn. A window that is in view keeps its rings turning, also behind a popover or beside another app.
        let away = !sight.visible && !Self.photographed
        let isPaused = away || still || (!keepMoving && mode == .idle && idlePaused)
        GeometryReader { geo in
            TimelineView(.animation(minimumInterval: Self.interval(mode, side: min(geo.size.width, geo.size.height)), paused: isPaused)) { timeline in
                Canvas { g, size in
                    e.mode = mode
                    if let level { e.push(level) }
                    if !isPaused {
                        e.step(to: timeline.date)
                        if !keepMoving && mode == .idle && e.isSettledIdle && !idlePaused {
                            DispatchQueue.main.async { idlePaused = true }
                        }
                    }
                    // a small ring (beside a line of text) draws its dots a fifth finer, so it reads as light as the text
                    let side = min(size.width, size.height)
                    e.draw(&g, centre: CGPoint(x: size.width / 2, y: size.height / 2), size: side, colour: colour,
                           fine: side <= 44 ? (mode == .idle ? 0.8 : 0.72) : min(1, 0.8 + 0.2 * (side - 44) / 46))
                }
            }
        }
        // back in view: it goes on from now, not from when it was last seen
        .onChange(of: away) { _, now in if !now { e.resetClock() } }
        .onChange(of: mode) { _, next in
            if next != .idle {
                e.resetClock()
                idlePaused = false
            } else if !e.isSettledIdle {
                idlePaused = false
            }
        }
        // a typed or spoken word is a small pulse; a real voice level comes in through `level`
        .onChange(of: pulse) { _, _ in
            // A fast stream can deliver more pulses than frames. Keep the clock moving.
            if idlePaused { e.resetClock() }
            idlePaused = false
            e.push(0.18 + Double.random(in: 0...0.12))
        }
        .onChange(of: level) { _, next in
            if next != nil {
                e.resetClock()
                idlePaused = false
            }
        }
        .accessibilityHidden(true)
    }
}

/// Whether any of the app's windows can be seen, as AppKit reports it: the rings rest while none can.
final class RingSight: ObservableObject {
    static let shared = RingSight()
    @Published private(set) var visible = true
    private var watch: NSObjectProtocol?

    private init() {
        watch = NotificationCenter.default.addObserver(forName: NSApplication.didChangeOcclusionStateNotification,
                                                       object: nil, queue: .main) { [weak self] _ in
            let seen = NSApp.occlusionState.contains(.visible)
            if self?.visible != seen { self?.visible = seen }
        }
    }
}

/// The app's icon: the ring, black dust on a grey gradient tile.
/// `--app-icon DIR` writes it at 1024 px (icon_1024.png); the asset catalog's sizes are scaled from it.
enum RingIcon {
    /// writes agent-<size>.png for every size the asset catalog uses; small sizes get heavier grains to stay legible
    @MainActor static func write(to folder: URL) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for side in [16, 32, 64, 128, 256, 512, 1024] {
            let s = Double(side)
            let view = Canvas { g, size in
                // the macOS icon grid: an 824 tile in 1024, with its continuous corners
                let inset = s * 100 / 1024, tile = s - inset * 2
                let rect = CGRect(x: inset, y: inset, width: tile, height: tile)
                // a grey tile, light at the top and darker towards the bottom, as brushed aluminium in soft light
                g.fill(Path(roundedRect: rect, cornerRadius: tile * 0.225, style: .continuous),
                       with: .linearGradient(Gradient(stops: [
                           .init(color: Color(white: 0.95), location: 0),
                           .init(color: Color(white: 0.87), location: 0.5),
                           .init(color: Color(white: 0.72), location: 1),
                       ]), startPoint: CGPoint(x: s / 2, y: inset), endPoint: CGPoint(x: s / 2, y: s - inset)))
                let e = RingEngine(points: side <= 64 ? 70 : 150)
                e.step(to: Date(timeIntervalSinceReferenceDate: 0))
                e.draw(&g, centre: CGPoint(x: s / 2, y: s / 2), size: tile * 1.02, colour: .black,
                       grain: side <= 32 ? 4.2 : side <= 64 ? 3.2 : 2.3)
            }
            .frame(width: s, height: s)
            let r = ImageRenderer(content: view)
            r.scale = 1
            guard let image = r.cgImage else { continue }
            let rep = NSBitmapImageRep(cgImage: image)
            try? rep.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("agent-\(side).png"))
        }
    }
}

/// `--ring-frames DIR`: the ring stepped through its modes in simulated time, saved as frames to look at.
enum RingFrames {
    @MainActor static func write(to folder: URL) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let e = RingEngine()
        var now = Date(timeIntervalSinceReferenceDate: 0)
        var n = 0
        // (seconds into the run, mode, voice level pushed each frame) and when to save a frame
        let script: [(Double, RingEngine.Mode, Double)] = [(1.5, .idle, 0), (4.5, .think, 0), (2.0, .idle, 0), (4.0, .listen, 0.0),
                                                            (1.5, .idle, 0), (4.5, .build, 0), (1.5, .idle, 0), (4.5, .load, 0), (1.0, .idle, 0)]
        let saves: Set<Int> = [60, 110, 150, 200, 290, 330, 400, 470, 540, 600, 680, 720]
        var frame = 0
        for (seconds, mode, _) in script {
            e.mode = mode
            for _ in 0..<Int(seconds * 60) {
                frame += 1
                now = now.addingTimeInterval(1.0 / 60)
                // listening: a voice in bursts
                if mode == .listen, frame % 40 < 22 { e.push(0.45 + 0.4 * abs(sin(Double(frame) * 0.21))) }
                e.step(to: now)
                // VIOLET_RING_EVERY=N: every Nth frame instead of the chosen ones (for a moving preview)
                let every = Int(ProcessInfo.processInfo.environment["VIOLET_RING_EVERY"] ?? "") ?? 0
                if every > 0 ? frame % every == 0 : saves.contains(frame) {
                    let view = Canvas { g, size in
                        g.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.white))
                        e.draw(&g, centre: CGPoint(x: size.width / 2, y: size.height / 2), size: size.width, colour: .black)
                    }
                    .frame(width: 360, height: 360)
                    let r = ImageRenderer(content: view)
                    r.scale = every > 0 ? 1 : 2
                    if let image = r.cgImage, let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) {
                        try? png.write(to: folder.appendingPathComponent(String(format: "f%04d-%@.png", n, "\(mode)")))
                        n += 1
                    }
                }
            }
        }
    }
}
