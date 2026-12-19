import Foundation

/// Turns scroll-wheel input over the phone's screen into one finger: a scroll gesture is a touch that goes down where
/// the pointer is, follows the scroll, and lifts when the gesture ends. Pure: positions are phone pixels, time is
/// passed in, and the caller sends what comes back.
///
/// Deltas are AppKit's `scrollingDelta`, scaled to phone pixels: the way the content should move, with the Mac's
/// natural-scrolling setting already applied. The finger moves the same way, since a finger drags the content with it.
///
/// Trackpad momentum is dropped, not followed: the finger lifts when the fingers leave the trackpad, still moving, and
/// the phone flings by itself. Following the Mac's glide too would hold the list and then fling it a second time.
///
/// The phone scrolls by how far the finger is from where it went down, and takes the finger's speed from when its
/// events arrive (`input` in apps/lib/violet/src/compositor.rs). So the finger goes down alone and its first move
/// follows a moment later, and a finger that runs into the edge of the screen lets go and takes hold again where it
/// started, so one long stroke keeps scrolling.
struct ScrollTouch {
    enum Phase { case none, began, changed, ended, cancelled }

    enum Out: Equatable {
        case down(x: Int, y: Int)
        case move(x: Int, y: Int)
        case up(x: Int, y: Int)
    }

    var width = 720.0
    var height = 1600.0
    /// How far the scroll must go before the finger touches at all, in phone pixels. Past the phone's own tap slop
    /// (`SLOP` in apps/lib/violet/src/compositor.rs, 28), so a resting finger never taps and every touch is a drag.
    var threshold = 30.0
    /// A wheel with no gesture phases ends once it has been quiet this long, in seconds. Longer than the 80 ms after
    /// which the phone takes a lifted finger as stopped, so a wheel never flings.
    var quietGap = 0.15
    /// How long a wheel's scroll that is still under the threshold is kept, in seconds, for the next nudge to add to.
    var patience = 1.0
    /// The finger's first move comes this long after it went down, in seconds: the phone divides the move by the time
    /// since the down, and both in one instant would read as a flick of enormous speed.
    var settle = 0.008
    /// The finger goes down at least this far from the edge it is heading for, in phone pixels.
    var room = 120.0

    /// points one line of a classic wheel scrolls (its deltas come in lines)
    static let linePoints = 16.0
    /// The least one event of a classic wheel scrolls, in phone pixels. The Mac reports a slow notch as a fraction of
    /// a line; a notch is deliberate, so it always moves the content, and by enough to see.
    static let notch = 48.0

    /// A classic wheel's delta, in lines, as phone pixels. `scale`: phone pixels per point of the view.
    static func wheel(lines: Double, scale: Double) -> Double {
        guard lines != 0 else { return 0 }
        return (lines < 0 ? -1 : 1) * max(abs(lines) * linePoints * scale, notch)
    }

    private enum State {
        case idle
        /// scrolling, not yet past the threshold: nothing has been sent
        case pending
        /// the finger is down
        case down
        /// the rest of a trackpad gesture that was interrupted or began off the screen: ignored until the next begins
        case ignored
    }

    private var state = State.idle
    private var phased = false
    /// where the pointer is
    private var startX = 0.0, startY = 0.0
    /// where the finger went down
    private var gripX = 0.0, gripY = 0.0
    /// how far the scroll has gone since the gesture began (pending) or since the finger went down; it can point past
    /// the edge of the screen, where the finger cannot follow
    private var travelX = 0.0, travelY = 0.0
    private var sentX = 0, sentY = 0
    private var downAt = 0.0
    private var lastEvent = 0.0

    /// whether a scroll gesture over the screen is under way, finger down or not
    var engaged: Bool { state == .pending || state == .down }

    /// when to call `tick`: a move is waiting, or a wheel with no phases may have gone quiet; nil when nothing is
    /// waiting
    var deadline: TimeInterval? {
        var at: TimeInterval?
        if state == .down, target != (sentX, sentY) { at = downAt + settle }
        if engaged, !phased {
            let quiet = lastEvent + (state == .down ? quietGap : patience)
            at = min(at ?? quiet, quiet)
        }
        return at
    }

    /// One scroll event. `px`, `py`: the pointer on the screen, phone pixels; `inside`: whether it is over the screen;
    /// `dx`, `dy`: the scroll, phone pixels; `mouseDown`: a mouse button is held (a real drag owns the touch).
    mutating func scroll(px: Double, py: Double, inside: Bool, dx: Double, dy: Double, phase: Phase,
                         momentum: Bool, mouseDown: Bool, now: TimeInterval) -> [Out] {
        if momentum { return [] }
        // a move that is waiting goes with this event's, as one: two in one instant would read as a flick
        var out = quiet(now: now)
        if mouseDown { return out + stop(ignoreRest: phase != .none && phase != .ended && phase != .cancelled) }
        switch phase {
        case .began:
            out += lift()
            guard inside else { state = .ignored; return out }
            begin(px, py, phased: true)
        case .changed:
            guard engaged, phased else { return out }
            guard inside else { return out + stop(ignoreRest: true) }
        case .ended, .cancelled:
            guard engaged, phased else { state = .idle; return out }
            out += advance(dx, dy, now: now, last: true)
            out += lift()
            return out
        case .none:
            if state == .ignored { state = .idle }
            if engaged, phased { out += lift() }
            guard inside else { return out + lift() }
            if !engaged { begin(px, py, phased: false) }
            if state == .pending { point(px, py) }
            lastEvent = now
        }
        return out + advance(dx, dy, now: now, last: false)
    }

    /// Sends a move that was waiting, and ends a wheel scroll that has gone quiet. Safe to call at any time.
    mutating func tick(now: TimeInterval) -> [Out] {
        follow(now: now, force: false) + quiet(now: now)
    }

    private mutating func quiet(now: TimeInterval) -> [Out] {
        guard engaged, !phased, now >= lastEvent + (state == .down ? quietGap : patience) else { return [] }
        return lift()
    }

    /// Lifts the finger now: a mouse button went down, the pointer left the screen, the view went away or the app
    /// lost focus. What is left of a trackpad gesture is ignored.
    mutating func interrupt() -> [Out] {
        stop(ignoreRest: engaged && phased)
    }

    private mutating func begin(_ px: Double, _ py: Double, phased: Bool) {
        self.phased = phased
        point(px, py)
        travelX = 0
        travelY = 0
        state = .pending
    }

    private mutating func point(_ px: Double, _ py: Double) {
        startX = min(max(px, 0), width - 1)
        startY = min(max(py, 0), height - 1)
    }

    /// where the finger should be: as far as the scroll has gone, but on the screen
    private var target: (Int, Int) {
        (Int(min(max(gripX + travelX, 0), width - 1).rounded()), Int(min(max(gripY + travelY, 0), height - 1).rounded()))
    }

    /// how far past the edge of the screen the scroll has gone
    private var over: (x: Double, y: Double) {
        let x = gripX + travelX, y = gripY + travelY
        return (x - min(max(x, 0), width - 1), y - min(max(y, 0), height - 1))
    }

    private mutating func advance(_ dx: Double, _ dy: Double, now: TimeInterval, last: Bool) -> [Out] {
        guard engaged else { return [] }
        if state == .down {
            // a scroll that turns around at the edge moves the finger at once: what went past the edge is forgotten
            let past = over
            if past.x != 0, dx != 0, (dx > 0) != (past.x > 0) { travelX -= past.x }
            if past.y != 0, dy != 0, (dy > 0) != (past.y > 0) { travelY -= past.y }
        }
        travelX += dx
        travelY += dy
        if state == .pending {
            // a gesture's last event never puts the finger down: it would lift in the same instant
            guard !last, abs(travelX) > threshold || abs(travelY) > threshold else { return [] }
            return [grip(now: now)]
        }
        let past = over
        if !last, abs(past.x) > threshold || abs(past.y) > threshold {
            // The finger is at the edge and the scroll goes on: let go and take hold again where the pointer is. What
            // went past the edge goes into the new hold, so the content misses nothing, and it is past the tap slop, so
            // the new touch is a drag too. The phone may fling for the instant between; the new touch catches it.
            var out = follow(now: now, force: true)
            out.append(.up(x: sentX, y: sentY))
            travelX = past.x
            travelY = past.y
            out.append(grip(now: now))
            return out
        }
        return follow(now: now, force: false)
    }

    /// Puts the finger down: where the pointer is, or far enough from the edge the scroll is heading for.
    private mutating func grip(now: TimeInterval) -> Out {
        gripX = startX
        gripY = startY
        if travelX > threshold { gripX = min(gripX, max(width - 1 - room, 0)) }
        if travelX < -threshold { gripX = max(gripX, min(room, width - 1)) }
        if travelY > threshold { gripY = min(gripY, max(height - 1 - room, 0)) }
        if travelY < -threshold { gripY = max(gripY, min(room, height - 1)) }
        state = .down
        downAt = now
        sentX = Int(gripX.rounded())
        sentY = Int(gripY.rounded())
        return .down(x: sentX, y: sentY)
    }

    /// Moves the finger to where the scroll has gone, unless it only just went down.
    private mutating func follow(now: TimeInterval, force: Bool) -> [Out] {
        guard state == .down, force || now >= downAt + settle else { return [] }
        let (nx, ny) = target
        guard nx != sentX || ny != sentY else { return [] }
        sentX = nx
        sentY = ny
        return [.move(x: nx, y: ny)]
    }

    private mutating func lift() -> [Out] {
        // a finger that went down always moves before it lifts, so it is never a tap
        var out = follow(now: 0, force: true)
        if state == .down { out.append(.up(x: sentX, y: sentY)) }
        state = .idle
        return out
    }

    private mutating func stop(ignoreRest: Bool) -> [Out] {
        let out = lift()
        if ignoreRest { state = .ignored }
        return out
    }
}

/// Whose scroll gesture it is, decided when it begins: the phone's screen takes a trackpad gesture that begins over
/// it, all of it and the glide after it, and no part of one that began elsewhere, even when the screen comes under the
/// pointer halfway (the page it sits in scrolled, or its panel opened).
struct ScrollOwner {
    private var owned = false

    /// Whether the event is the screen's. `begins`: a gesture begins (or may begin) with it; `phased`: it is part of
    /// a trackpad gesture or its momentum; `inside`: the pointer is over the screen.
    mutating func owns(begins: Bool, phased: Bool, inside: Bool) -> Bool {
        if begins { owned = inside }
        // a wheel with no phases has no gesture: each notch goes to what is under the pointer
        return begins || phased ? owned : inside
    }
}
