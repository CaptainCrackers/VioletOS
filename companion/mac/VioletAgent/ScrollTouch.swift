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
    /// (`SLOP` in apps/lib/violet/src/compositor.rs, 28), so a resting finger or a nudge of the wheel never taps.
    var threshold = 30.0
    /// A wheel with no gesture phases ends once it has been quiet this long, in seconds.
    var quietGap = 0.15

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
    private var startX = 0.0, startY = 0.0
    private var x = 0.0, y = 0.0
    private var sentX = 0, sentY = 0
    private var lastEvent = 0.0

    /// whether a scroll gesture over the screen is under way, finger down or not
    var engaged: Bool { state == .pending || state == .down }

    /// when to call `tick`, for a wheel with no phases; nil when nothing is waiting
    var deadline: TimeInterval? { engaged && !phased ? lastEvent + quietGap : nil }

    /// One scroll event. `px`, `py`: the pointer on the screen, phone pixels; `inside`: whether it is over the screen;
    /// `dx`, `dy`: the scroll, phone pixels; `mouseDown`: a mouse button is held (a real drag owns the touch).
    mutating func scroll(px: Double, py: Double, inside: Bool, dx: Double, dy: Double, phase: Phase,
                         momentum: Bool, mouseDown: Bool, now: TimeInterval) -> [Out] {
        if momentum { return [] }
        var out = tick(now: now)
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
            out += advance(dx, dy)
            out += lift()
            return out
        case .none:
            if state == .ignored { state = .idle }
            if engaged, phased { out += lift() }
            guard inside else { return out + lift() }
            if !engaged { begin(px, py, phased: false) }
            lastEvent = now
        }
        return out + advance(dx, dy)
    }

    /// Ends a wheel scroll that has gone quiet. Safe to call at any time.
    mutating func tick(now: TimeInterval) -> [Out] {
        guard let deadline, now >= deadline else { return [] }
        return lift()
    }

    /// Lifts the finger now: a mouse button went down, the pointer left the screen, the view went away or the app
    /// lost focus. What is left of a trackpad gesture is ignored.
    mutating func interrupt() -> [Out] {
        stop(ignoreRest: engaged && phased)
    }

    private mutating func begin(_ px: Double, _ py: Double, phased: Bool) {
        self.phased = phased
        startX = min(max(px, 0), width - 1)
        startY = min(max(py, 0), height - 1)
        x = startX
        y = startY
        state = .pending
    }

    private mutating func advance(_ dx: Double, _ dy: Double) -> [Out] {
        guard engaged else { return [] }
        x = min(max(x + dx, 0), width - 1)
        y = min(max(y + dy, 0), height - 1)
        var out: [Out] = []
        if state == .pending {
            guard abs(x - startX) > threshold || abs(y - startY) > threshold else { return [] }
            state = .down
            sentX = Int(startX.rounded())
            sentY = Int(startY.rounded())
            out.append(.down(x: sentX, y: sentY))
        }
        let nx = Int(x.rounded()), ny = Int(y.rounded())
        if nx != sentX || ny != sentY {
            sentX = nx
            sentY = ny
            out.append(.move(x: nx, y: ny))
        }
        return out
    }

    private mutating func lift() -> [Out] {
        let was = state
        state = .idle
        return was == .down ? [.up(x: sentX, y: sentY)] : []
    }

    private mutating func stop(ignoreRest: Bool) -> [Out] {
        let out = lift()
        if ignoreRest { state = .ignored }
        return out
    }
}
