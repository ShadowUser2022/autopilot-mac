import AppKit

/// SkyDive-style human priority: if the user moves their physical mouse during SkyDive Flow,
/// Autopilot immediately yields and pauses instead of fighting for the cursor.
final class UserYieldMonitor {
    static let shared = UserYieldMonitor()

    private var monitor: Any?
    private var lastPoint: CGPoint?
    private var windowStart: Date = .distantPast
    private var accumulatedDist: CGFloat = 0
    private var onYieldCallback: (() -> Void)?

    private(set) var isYielded = false
    var pausedForBackgroundSafari = false

    func start(onYield: @escaping () -> Void) {
        stop()
        isYielded = false
        lastPoint = nil
        accumulatedDist = 0
        windowStart = Date()
        onYieldCallback = onYield
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged,
                                                              .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]) { [weak self] ev in
            self?.handleEvent(ev)
        }
    }

    /// True when the user has not touched the mouse or keyboard for `seconds`. The agent's own events do not count.
    func userIdle(for seconds: TimeInterval) -> Bool {
        if NSEvent.pressedMouseButtons != 0 { return false }
        let types: [CGEventType] = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .leftMouseDown, .rightMouseDown,
                                    .otherMouseDown, .scrollWheel, .keyDown, .flagsChanged]
        return types.allSatisfy { type in
            let age = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: type)
            return age >= seconds || Date().addingTimeInterval(-age) <= ActionRunner.lastSyntheticAt.addingTimeInterval(0.2)
        }
    }

    /// Did the user press a key after `date`? (Called while the agent itself is not typing.)
    func keyPressed(since date: Date) -> Bool {
        Date().addingTimeInterval(-CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)) > date
    }

    /// Pause as if the user had moved the mouse: the agent is about to need the real pointer.
    func markYielded() { isYielded = true }

    func clearYield() {
        isYielded = false
        lastPoint = nil
        accumulatedDist = 0
        windowStart = Date()
    }

    func stop() {
        if let m = monitor {
            NSEvent.removeMonitor(m)
            monitor = nil
        }
        onYieldCallback = nil
        isYielded = false
        lastPoint = nil
        accumulatedDist = 0
    }

    private func handleEvent(_ ev: NSEvent) {
        if pausedForBackgroundSafari { return }
        guard !isYielded else { return }
        // Ignore our own synthetic CGEvent moves/drags
        if Date().timeIntervalSince(ActionRunner.lastSyntheticAt) < 0.16 { return }
        if let cg = ev.cgEvent, cg.getIntegerValueField(.eventSourceUserData) == ActionRunner.syntheticTag { return }

        // A click or a scroll is the user taking the mouse, however little the pointer moved.
        if [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel].contains(ev.type) {
            if ev.type == .scrollWheel && Date().timeIntervalSince(ActionRunner.lastSyntheticScrollAt) < 0.3 { return }
            return takeOver()
        }

        let loc = NSEvent.mouseLocation
        let now = Date()
        if now.timeIntervalSince(windowStart) > 0.45 {
            windowStart = now
            accumulatedDist = 0
            lastPoint = loc
            return
        }
        if let prev = lastPoint {
            accumulatedDist += hypot(loc.x - prev.x, loc.y - prev.y)
        }
        lastPoint = loc

        if accumulatedDist > 42 { takeOver() }
    }

    private func takeOver() {
        isYielded = true
        let cb = onYieldCallback
        DispatchQueue.main.async { cb?() }
    }
}
