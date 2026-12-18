import AppKit

/// Feeds scroll-wheel events over a phone screen view to `ScrollTouch` and sends the touches it answers with.
///
/// It watches the app's events instead of overriding `scrollWheel` on the view: SwiftUI's gestures sit over the view
/// and decide who is hit, and the mouse-down that must lift a scrolling finger goes to them, not to the view.
final class ScrollTouchInput: NSResponder {
    private weak var view: NSView?
    private let send: (ScrollTouch.Out) -> Void
    private var touch = ScrollTouch()
    private var owner = ScrollOwner()
    private var monitor: Any?
    private var observers: [NSObjectProtocol] = []
    private var tracking: NSTrackingArea?
    private var quiet: Timer?

    init(view: NSView, width: Int, height: Int, send: @escaping (ScrollTouch.Out) -> Void) {
        self.view = view
        self.send = send
        touch.width = Double(width)
        touch.height = Double(height)
        super.init()
    }
    required init?(coder: NSCoder) { fatalError() }

    deinit { stop() }

    /// Call when the view joins or leaves a window.
    func windowChanged(_ window: NSWindow?) {
        stop()
        guard let window, let view else { return }
        monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.scrollWheel, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] event in
            guard let self else { return event }
            return self.handle(event)
        }
        let center = NotificationCenter.default
        for (name, object) in [(NSApplication.didResignActiveNotification, nil),
                               (NSWindow.didResignKeyNotification, window),
                               (NSWindow.didMiniaturizeNotification, window)] as [(Notification.Name, AnyObject?)] {
            observers.append(center.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                self?.release()
            })
        }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        view.addTrackingArea(area)
        tracking = area
    }

    /// Lifts the finger, if a scroll has one down.
    func release() {
        emit(touch.interrupt())
    }

    /// Lifts the finger and stops watching.
    func stop() {
        release()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        if let tracking { view?.removeTrackingArea(tracking) }
        tracking = nil
    }

    override func mouseEntered(with event: NSEvent) {}

    override func mouseExited(with event: NSEvent) {
        release()
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard event.type == .scrollWheel else {
            // a real press owns the touch: lift the scrolling finger before the press reaches the screen
            release()
            return event
        }
        guard let view, let window = view.window, view.bounds.width > 0, view.bounds.height > 0 else {
            release()
            return event
        }
        let at = view.convert(event.locationInWindow, from: nil)
        let inside = event.window === window && view.bounds.contains(at) && !view.isHiddenOrHasHiddenAncestor
        let begins = event.phase.contains(.began) || event.phase.contains(.mayBegin)
        guard owner.owns(begins: begins, phased: event.phase != [] || event.momentumPhase != [], inside: inside) else {
            // not the screen's: a wheel that left it, or a gesture that began elsewhere, which goes on where it was
            release()
            return event
        }
        if event.phase == .mayBegin || event.phase == .stationary { return nil }

        let scale = touch.width / Double(view.bounds.width)
        func pixels(_ delta: CGFloat) -> Double {
            event.hasPreciseScrollingDeltas ? Double(delta) * scale : ScrollTouch.wheel(lines: Double(delta), scale: scale)
        }
        let fromTop = view.isFlipped ? at.y : view.bounds.height - at.y
        let phase: ScrollTouch.Phase
        if event.phase.contains(.began) { phase = .began }
        else if event.phase.contains(.changed) { phase = .changed }
        else if event.phase.contains(.ended) { phase = .ended }
        else if event.phase.contains(.cancelled) { phase = .cancelled }
        else { phase = .none }
        emit(touch.scroll(
            px: Double(at.x) * scale, py: Double(fromTop) * scale, inside: inside,
            dx: pixels(event.scrollingDeltaX), dy: pixels(event.scrollingDeltaY),
            phase: phase, momentum: event.momentumPhase != [],
            mouseDown: NSEvent.pressedMouseButtons != 0, now: ProcessInfo.processInfo.systemUptime
        ))
        return nil
    }

    private func emit(_ out: [ScrollTouch.Out]) {
        out.forEach(send)
        quiet?.invalidate()
        quiet = nil
        guard let deadline = touch.deadline else { return }
        let wait = max(0.01, deadline - ProcessInfo.processInfo.systemUptime)
        quiet = Timer.scheduledTimer(withTimeInterval: wait, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.emit(self.touch.tick(now: ProcessInfo.processInfo.systemUptime))
        }
    }
}
