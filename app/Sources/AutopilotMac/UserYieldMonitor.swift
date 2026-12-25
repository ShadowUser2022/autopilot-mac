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
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged]) { [weak self] ev in
            self?.handleEvent(ev)
        }
    }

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

        if accumulatedDist > 42 {
            isYielded = true
            let cb = onYieldCallback
            DispatchQueue.main.async { cb?() }
        }
    }
}
