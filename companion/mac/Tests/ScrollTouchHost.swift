// Compile alongside VioletAgent/ScrollTouch.swift and run the resulting host executable.
import Foundation

@main
enum ScrollTouchHost {
    typealias Out = ScrollTouch.Out

    /// one scroll event over the middle of the screen, unless said otherwise
    static func scroll(_ t: inout ScrollTouch, _ phase: ScrollTouch.Phase, dx: Double = 0, dy: Double = 0,
                       at: (Double, Double) = (360, 800), inside: Bool = true, momentum: Bool = false,
                       mouseDown: Bool = false, now: Double = 0) -> [Out] {
        t.scroll(px: at.0, py: at.1, inside: inside, dx: dx, dy: dy, phase: phase, momentum: momentum,
                 mouseDown: mouseDown, now: now)
    }

    static func check(_ got: [Out], _ want: [Out], _ what: String) {
        guard got == want else { fatalError("\(what): got \(got), want \(want)") }
    }

    static func main() {
        // 1. A trackpad gesture is one touch: down where the pointer is, moves that follow the sum, one up.
        var t = ScrollTouch()
        var all: [Out] = []
        all += scroll(&t, .began, dy: 10)
        check(all, [], "nothing is sent before the threshold")
        all += scroll(&t, .changed, dy: 25)
        all += scroll(&t, .changed, dy: 40)
        all += scroll(&t, .changed, dx: -5, dy: 40)
        all += scroll(&t, .ended)
        check(all, [.down(x: 360, y: 800), .move(x: 360, y: 835), .move(x: 360, y: 875), .move(x: 355, y: 915),
                    .up(x: 355, y: 915)], "one gesture")
        precondition(!t.engaged && t.deadline == nil)
        // Momentum after the fingers lift is dropped: the phone flings by itself.
        check(scroll(&t, .none, dy: 50, momentum: true), [], "momentum")
        check(scroll(&t, .none, dy: 50, momentum: true, now: 1), [], "momentum")
        precondition(!t.engaged)

        // 2. Direction. AppKit's delta is the way the content moves, the natural-scrolling setting already applied:
        // fingers down under natural scrolling, or the wheel rolled up under classic, is a positive delta, and the
        // content and the finger go down. The other way for both is negative, and they go up.
        t = ScrollTouch()
        all = scroll(&t, .began, dy: 50) + scroll(&t, .ended)
        check(all, [.down(x: 360, y: 800), .move(x: 360, y: 850), .up(x: 360, y: 850)], "content down")
        all = scroll(&t, .began, dy: -50) + scroll(&t, .ended)
        check(all, [.down(x: 360, y: 800), .move(x: 360, y: 750), .up(x: 360, y: 750)], "content up")
        // Sideways works the same way, for the phone's horizontal lists and pages.
        all = scroll(&t, .began, dx: 60) + scroll(&t, .ended)
        check(all, [.down(x: 360, y: 800), .move(x: 420, y: 800), .up(x: 420, y: 800)], "content right")
        all = scroll(&t, .began, dx: -60) + scroll(&t, .ended)
        check(all, [.down(x: 360, y: 800), .move(x: 300, y: 800), .up(x: 300, y: 800)], "content left")

        // 3. A wheel with no phases: the touch ends once the wheel has been quiet for the gap.
        t = ScrollTouch()
        all = scroll(&t, .none, dy: -40, now: 10.00)
        all += scroll(&t, .none, dy: -40, now: 10.05)
        check(all, [.down(x: 360, y: 800), .move(x: 360, y: 760), .move(x: 360, y: 720)], "wheel")
        precondition(t.deadline == 10.05 + t.quietGap)
        check(t.tick(now: 10.10), [], "not quiet long enough")
        check(t.tick(now: 10.05 + t.quietGap), [.up(x: 360, y: 720)], "quiet")
        check(t.tick(now: 11), [], "up is sent once")
        precondition(t.deadline == nil)
        // A late timer: the next notch ends the old touch before it starts its own.
        all = scroll(&t, .none, dy: -40, now: 20) + scroll(&t, .none, dy: -40, at: (100, 200), now: 21)
        check(all, [.down(x: 360, y: 800), .move(x: 360, y: 760), .up(x: 360, y: 760),
                    .down(x: 100, y: 200), .move(x: 100, y: 160)], "late timer")
        check(t.tick(now: 22), [.up(x: 100, y: 160)], "quiet again")

        // 4. An interrupted gesture lets go, once, and what is left of it is ignored.
        t = ScrollTouch()
        all = scroll(&t, .began, dy: 50)
        all += t.interrupt()
        check(all, [.down(x: 360, y: 800), .move(x: 360, y: 850), .up(x: 360, y: 850)], "interrupt")
        check(t.interrupt(), [], "interrupt twice")
        check(scroll(&t, .changed, dy: 50) + scroll(&t, .ended), [], "rest of an interrupted gesture")
        check(scroll(&t, .began, dy: 50), [.down(x: 360, y: 800), .move(x: 360, y: 850)], "next gesture")
        // The pointer leaves the screen in the middle of a gesture.
        check(scroll(&t, .changed, dy: 50, inside: false), [.up(x: 360, y: 850)], "pointer left")
        check(scroll(&t, .changed, dy: 50) + scroll(&t, .ended), [], "after the pointer left")
        // A gesture that begins off the screen never touches it, even if the pointer comes over it.
        check(scroll(&t, .began, dy: 50, inside: false) + scroll(&t, .changed, dy: 50) + scroll(&t, .ended), [],
              "began outside")
        // A wheel off the screen, and a wheel touch when the pointer leaves or something interrupts.
        check(scroll(&t, .none, dy: 50, inside: false), [], "wheel outside")
        all = scroll(&t, .none, dy: 50, now: 30) + scroll(&t, .none, dy: 50, inside: false, now: 30.01)
        check(all, [.down(x: 360, y: 800), .move(x: 360, y: 850), .up(x: 360, y: 850)], "wheel leaves")
        all = scroll(&t, .none, dy: 50, now: 31) + t.interrupt()
        check(all, [.down(x: 360, y: 800), .move(x: 360, y: 850), .up(x: 360, y: 850)], "wheel interrupted")
        precondition(t.deadline == nil)

        // 5. Jitter under the threshold sends nothing: a resting finger must not tap.
        t = ScrollTouch()
        all = scroll(&t, .began, dy: 3)
        for d in [2.0, -4, 5, -3, 6, -2] { all += scroll(&t, .changed, dx: d, dy: -d) }
        all += scroll(&t, .ended)
        check(all, [], "trackpad jitter")
        all = scroll(&t, .none, dy: 12, now: 40) + scroll(&t, .none, dy: 12, now: 40.05) + t.tick(now: 41)
        check(all, [], "a wheel nudge")
        // What was under the threshold does not add up across the gap.
        all = scroll(&t, .none, dy: 20, now: 42) + scroll(&t, .none, dy: 20, now: 43) + t.tick(now: 44)
        check(all, [], "nudges apart")

        // 6. The touch stays on the screen, and comes back from the edge as soon as the scroll turns around.
        t = ScrollTouch()
        all = scroll(&t, .began, dx: -900, dy: 5000, at: (700, 1500))
        all += scroll(&t, .changed, dx: 0, dy: 5000)
        all += scroll(&t, .changed, dx: 10, dy: -100)
        all += scroll(&t, .ended)
        check(all, [.down(x: 700, y: 1500), .move(x: 0, y: 1599), .move(x: 10, y: 1499), .up(x: 10, y: 1499)], "clamp")
        // A pointer reported just off the edge starts on it.
        check(scroll(&t, .began, dy: -100, at: (-4, 1700)) + scroll(&t, .cancelled),
              [.down(x: 0, y: 1599), .move(x: 0, y: 1499), .up(x: 0, y: 1499)], "clamped start")

        // 7. With a mouse drag. While a button is held the scroll sends nothing: the drag owns the touch.
        t = ScrollTouch()
        all = scroll(&t, .began, dy: 50, mouseDown: true) + scroll(&t, .changed, dy: 50, mouseDown: true)
        all += scroll(&t, .none, dy: 50, mouseDown: true, now: 50)
        check(all, [], "scroll during a drag")
        // The button comes up in the middle of that trackpad gesture: the rest of it still sends nothing.
        check(scroll(&t, .began, dy: 50, mouseDown: true) + scroll(&t, .changed, dy: 50) + scroll(&t, .ended), [],
              "gesture that began during a drag")
        // A press in the middle of a scroll: the scroll's finger lifts first (the view calls interrupt before the
        // press reaches the screen), and the rest of the gesture stays out of the drag's way.
        all = scroll(&t, .began, dy: 50)
        all += t.interrupt()
        all += scroll(&t, .changed, dy: 50, mouseDown: true) + scroll(&t, .changed, dy: 50) + scroll(&t, .ended)
        check(all, [.down(x: 360, y: 800), .move(x: 360, y: 850), .up(x: 360, y: 850)], "press during a scroll")
        // A press the view did not see: the next scroll event lifts the finger.
        all = scroll(&t, .began, dy: 50) + scroll(&t, .changed, dy: 50, mouseDown: true) + scroll(&t, .changed, dy: 50)
        check(all, [.down(x: 360, y: 800), .move(x: 360, y: 850), .up(x: 360, y: 850)], "unseen press")
        all = scroll(&t, .none, dy: 50, now: 60) + scroll(&t, .none, dy: 50, mouseDown: true, now: 60.01)
        check(all, [.down(x: 360, y: 800), .move(x: 360, y: 850), .up(x: 360, y: 850)], "unseen press, wheel")
        // After the drag, scrolling works again.
        check(scroll(&t, .began, dy: 50) + scroll(&t, .ended),
              [.down(x: 360, y: 800), .move(x: 360, y: 850), .up(x: 360, y: 850)], "after the drag")

        print("ScrollTouchHost: OK")
    }
}
