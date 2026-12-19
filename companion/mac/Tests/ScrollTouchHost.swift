// Compile alongside VioletAgent/ScrollTouch.swift and run the resulting host executable.
import Foundation

@main
enum ScrollTouchHost {
    typealias Out = ScrollTouch.Out

    /// the time of the last event; one with no time of its own comes 10 ms after it
    static var clock = 0.0

    /// one scroll event over the middle of the screen, unless said otherwise
    static func scroll(_ t: inout ScrollTouch, _ phase: ScrollTouch.Phase, dx: Double = 0, dy: Double = 0,
                       at: (Double, Double) = (360, 800), inside: Bool = true, momentum: Bool = false,
                       mouseDown: Bool = false, now: Double? = nil) -> [Out] {
        clock = now ?? clock + 0.01
        return t.scroll(px: at.0, py: at.1, inside: inside, dx: dx, dy: dy, phase: phase, momentum: momentum,
                        mouseDown: mouseDown, now: clock)
    }

    static func check(_ got: [Out], _ want: [Out], _ what: String) {
        guard got == want else { fatalError("\(what): got \(got), want \(want)") }
    }

    /// What the phone makes of the touches, as `input` in apps/lib/violet/src/compositor.rs does: how far the content
    /// was dragged, and whether any touch was a tap (it lifted within the slop of where it went down).
    static func phone(_ touches: [Out]) -> (dragged: Int, taps: Int) {
        var dragged = 0, taps = 0
        var press: (x: Int, y: Int, dragging: Bool, last: Int)?
        for touch in touches {
            switch touch {
            case .down(let x, let y):
                precondition(press == nil, "down twice")
                press = (x, y, false, y)
            case .move(let x, let y):
                guard var p = press else { fatalError("move with no finger down") }
                if abs(y - p.y) > 28 || abs(x - p.x) > 28 { p.dragging = true }
                if p.dragging { dragged += y - p.last; p.last = y } else { p.last = p.y }
                press = p
            case .up:
                guard let p = press else { fatalError("up with no finger down") }
                if !p.dragging { taps += 1 }
                press = nil
            }
        }
        precondition(press == nil, "the finger is still down")
        return (dragged, taps)
    }

    static func main() {
        // 1. A trackpad gesture is one touch: down where the pointer is, moves that follow the sum, one up. The down
        // goes alone; the event after it carries the first move.
        var t = ScrollTouch()
        var all: [Out] = []
        all += scroll(&t, .began, dy: 10)
        check(all, [], "nothing is sent before the threshold")
        all += scroll(&t, .changed, dy: 25)
        check(all, [.down(x: 360, y: 800)], "the down goes alone")
        all += scroll(&t, .changed, dy: 40)
        all += scroll(&t, .changed, dx: -5, dy: 40)
        all += scroll(&t, .ended)
        check(all, [.down(x: 360, y: 800), .move(x: 360, y: 875), .move(x: 355, y: 915), .up(x: 355, y: 915)],
              "one gesture")
        precondition(!t.engaged && t.deadline == nil)
        // Momentum after the fingers lift is dropped: the phone flings by itself.
        check(scroll(&t, .none, dy: 50, momentum: true), [], "momentum")
        check(scroll(&t, .none, dy: 50, momentum: true), [], "momentum")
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

        // 3. The first move never comes in the same instant as the down: the phone takes the finger's speed from the
        // time between them. Events that arrive at once wait for the tick.
        t = ScrollTouch()
        all = scroll(&t, .began, dy: 50, now: 5) + scroll(&t, .changed, dy: 50, now: 5)
        check(all, [.down(x: 360, y: 800)], "a burst")
        precondition(t.deadline == 5 + t.settle)
        check(t.tick(now: 5.001), [], "too soon")
        check(t.tick(now: 5 + t.settle), [.move(x: 360, y: 900)], "the move that waited")
        precondition(t.deadline == nil)
        check(t.tick(now: 6), [], "sent once")
        check(scroll(&t, .ended, now: 6), [.up(x: 360, y: 900)], "up")
        // A gesture that crosses the threshold only as it ends never touches: it would be down and up at once.
        check(scroll(&t, .began, dy: 20) + scroll(&t, .ended, dy: 20), [], "crossed on the last event")

        // 4. A wheel with no phases: the touch ends once the wheel has been quiet for the gap.
        t = ScrollTouch()
        all = scroll(&t, .none, dy: -40, now: 10.00)
        check(all, [.down(x: 360, y: 800)], "the first notch puts the finger down")
        precondition(t.deadline == 10 + t.settle)
        all += scroll(&t, .none, dy: -40, now: 10.05)
        check(all, [.down(x: 360, y: 800), .move(x: 360, y: 720)], "wheel")
        precondition(t.deadline == 10.05 + t.quietGap)
        check(t.tick(now: 10.10), [], "not quiet long enough")
        check(t.tick(now: 10.05 + t.quietGap), [.up(x: 360, y: 720)], "quiet")
        check(t.tick(now: 11), [], "up is sent once")
        precondition(t.deadline == nil)
        // One notch and nothing more: the move comes with the tick, the up after the gap.
        all = scroll(&t, .none, dy: 48, now: 12) + t.tick(now: 12.01) + t.tick(now: 12.2)
        check(all, [.down(x: 360, y: 800), .move(x: 360, y: 848), .up(x: 360, y: 848)], "one notch")
        // A late timer: the next notch ends the old touch before it starts its own.
        all = scroll(&t, .none, dy: -40, now: 20) + scroll(&t, .none, dy: -40, at: (100, 200), now: 21)
        check(all, [.down(x: 360, y: 800), .move(x: 360, y: 760), .up(x: 360, y: 760), .down(x: 100, y: 200)],
              "late timer")
        check(t.tick(now: 22), [.move(x: 100, y: 160), .up(x: 100, y: 160)], "quiet again")
        // A classic wheel's notch always scrolls, however little the Mac says it turned and however large the screen
        // is drawn: at least 48 px, past the threshold. A fast spin scrolls by its lines.
        precondition(ScrollTouch.wheel(lines: 0.1, scale: 2.4) == 48 && ScrollTouch.wheel(lines: -0.1, scale: 1) == -48)
        precondition(ScrollTouch.wheel(lines: 1, scale: 1.5) == 48 && ScrollTouch.wheel(lines: 0, scale: 2.4) == 0)
        precondition(ScrollTouch.wheel(lines: -5, scale: 2.5) == -200)
        precondition(ScrollTouch.notch > t.threshold)
        all = []
        for n in 0..<3 {
            all += scroll(&t, .none, dy: ScrollTouch.wheel(lines: -0.1, scale: 1), now: 100 + Double(n))
            all += t.tick(now: 100.5 + Double(n))
        }
        precondition(phone(all) == (-144, 0), "three slow notches: \(phone(all))")

        // 5. An interrupted gesture lets go, once, and what is left of it is ignored.
        t = ScrollTouch()
        all = scroll(&t, .began, dy: 50) + scroll(&t, .changed, dy: 10)
        all += t.interrupt()
        check(all, [.down(x: 360, y: 800), .move(x: 360, y: 860), .up(x: 360, y: 860)], "interrupt")
        check(t.interrupt(), [], "interrupt twice")
        check(scroll(&t, .changed, dy: 50) + scroll(&t, .ended), [], "rest of an interrupted gesture")
        // Interrupted the instant the finger went down: it still moves before it lifts, so it is no tap.
        all = scroll(&t, .began, dy: 50) + t.interrupt()
        check(all, [.down(x: 360, y: 800), .move(x: 360, y: 850), .up(x: 360, y: 850)], "interrupted at once")
        check(scroll(&t, .began, dy: 50) + scroll(&t, .changed), [.down(x: 360, y: 800), .move(x: 360, y: 850)],
              "next gesture")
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

        // 6. Jitter under the threshold sends nothing: a resting finger must not tap.
        t = ScrollTouch()
        all = scroll(&t, .began, dy: 3)
        for d in [2.0, -4, 5, -3, 6, -2] { all += scroll(&t, .changed, dx: d, dy: -d) }
        all += scroll(&t, .ended)
        check(all, [], "trackpad jitter")
        // A smooth wheel's small steps add up, across pauses too: turned slowly, it still scrolls.
        all = scroll(&t, .none, dy: 12, now: 40) + scroll(&t, .none, dy: 12, now: 40.5)
        check(all, [], "under the threshold")
        precondition(t.deadline == 40.5 + t.patience)
        all += scroll(&t, .none, dy: 12, now: 41) + t.tick(now: 42)
        check(all, [.down(x: 360, y: 800), .move(x: 360, y: 836), .up(x: 360, y: 836)], "slow steps add up")
        // Not for ever: a nudge left alone is forgotten, and never touches.
        all = scroll(&t, .none, dy: 20, now: 50) + t.tick(now: 50 + t.patience) + scroll(&t, .none, dy: 20, now: 52)
        all += t.tick(now: 54)
        check(all, [], "nudges far apart")
        precondition(!t.engaged && t.deadline == nil)

        // 7. The edge. The finger stops there, and comes back as soon as the scroll turns around.
        t = ScrollTouch()
        all = scroll(&t, .began, dy: 50, at: (360, 1500)) + scroll(&t, .changed, dy: 60)
        check(all, [.down(x: 360, y: 1479), .move(x: 360, y: 1589)], "down with room before the edge")
        all = scroll(&t, .changed, dy: 30) + scroll(&t, .changed, dy: -100) + scroll(&t, .ended)
        check(all, [.move(x: 360, y: 1599), .move(x: 360, y: 1499), .up(x: 360, y: 1499)], "turned around")
        // A scroll that goes on at the edge lets go and takes hold again where the pointer is, with what went past the
        // edge: one long stroke scrolls all the way, every touch a drag.
        t = ScrollTouch()
        all = scroll(&t, .began, dy: -40) + scroll(&t, .changed, dy: -700)
        check(all, [.down(x: 360, y: 800), .move(x: 360, y: 60)], "towards the top")
        all = scroll(&t, .changed, dy: -80)
        check(all, [.move(x: 360, y: 0)], "at the top")
        all = scroll(&t, .changed, dy: -20)
        check(all, [.up(x: 360, y: 0), .down(x: 360, y: 800)], "takes hold again")
        all = scroll(&t, .changed, dy: -10) + scroll(&t, .ended)
        check(all, [.move(x: 360, y: 750), .up(x: 360, y: 750)], "and goes on")
        t = ScrollTouch()
        all = scroll(&t, .began, dy: -10, at: (360, 300))
        for _ in 0..<299 { all += scroll(&t, .changed, dx: 0.5, dy: -10) }
        all += scroll(&t, .ended)
        precondition(phone(all) == (-3000, 0), "a long stroke: \(phone(all))")
        precondition(all.filter { if case .down = $0 { return true } else { return false } }.count == 10)
        // The pointer at the very edge the scroll heads for: the finger goes down with room to move.
        t = ScrollTouch()
        all = scroll(&t, .began, dy: -100, at: (-4, 3)) + scroll(&t, .cancelled)
        check(all, [.down(x: 0, y: 120), .move(x: 0, y: 20), .up(x: 0, y: 20)], "clamped start")
        // One enormous event stays on the screen.
        all = scroll(&t, .began, dx: -900, dy: 5000, at: (700, 1500)) + scroll(&t, .ended)
        check(all, [.down(x: 700, y: 1479), .move(x: 0, y: 1599), .up(x: 0, y: 1599)], "clamp")

        // 8. With a mouse drag. While a button is held the scroll sends nothing: the drag owns the touch.
        t = ScrollTouch()
        all = scroll(&t, .began, dy: 50, mouseDown: true) + scroll(&t, .changed, dy: 50, mouseDown: true)
        all += scroll(&t, .none, dy: 50, mouseDown: true)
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
        all = scroll(&t, .none, dy: 50) + scroll(&t, .none, dy: 50, mouseDown: true)
        check(all, [.down(x: 360, y: 800), .move(x: 360, y: 850), .up(x: 360, y: 850)], "unseen press, wheel")
        // After the drag, scrolling works again.
        check(scroll(&t, .began, dy: 50) + scroll(&t, .ended),
              [.down(x: 360, y: 800), .move(x: 360, y: 850), .up(x: 360, y: 850)], "after the drag")

        // 9. Whose gesture it is, decided when it begins. One that begins over the screen is the screen's to the end,
        // its glide too.
        var owner = ScrollOwner()
        precondition(owner.owns(begins: true, phased: true, inside: true))
        precondition(owner.owns(begins: false, phased: true, inside: true))
        precondition(owner.owns(begins: false, phased: true, inside: false), "the pointer left: still the screen's")
        // One that begins elsewhere is never the screen's, though the screen comes under the pointer (the page it
        // sits in scrolled, or its panel opened): the page keeps its scroll and its glide.
        precondition(!owner.owns(begins: true, phased: true, inside: false))
        precondition(!owner.owns(begins: false, phased: true, inside: true), "began elsewhere")
        precondition(!owner.owns(begins: false, phased: true, inside: true), "its glide")
        // A wheel with no phases goes to what is under the pointer, notch by notch, and changes nothing else.
        precondition(owner.owns(begins: false, phased: false, inside: true))
        precondition(!owner.owns(begins: false, phased: false, inside: false))
        precondition(!owner.owns(begins: false, phased: true, inside: true), "still the page's glide")
        // Before any gesture began (the app opened in the middle of a glide), nothing is the screen's.
        owner = ScrollOwner()
        precondition(!owner.owns(begins: false, phased: true, inside: true))

        print("ScrollTouchHost: OK")
    }
}
