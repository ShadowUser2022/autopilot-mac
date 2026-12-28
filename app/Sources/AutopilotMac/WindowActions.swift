import AppKit
import ApplicationServices

/// "minimize this window", "maximize Safari", "put this window on the left": reversible, so no question asked.
/// The second cursor glides to the window's title bar first, so you see which window it is about to move.
enum WindowActions {
    enum Kind: String { case minimize, maximize, left, right, center, close }

    static func apply(_ kind: Kind, to app: NSRunningApplication, then done: @escaping (String) -> Void) {
        let agent = AgentModel.shared
        if let s = ScopeLock.shared.current {
            guard app.processIdentifier == s.pid, ScopeLock.shared.isTargetAlive(s) else {
                return done("Blocked: Autopilot is locked to \(s.shortTitle).")
            }
        }
        guard AX.trusted else { AX.askPermission(); return done("Turn on Accessibility for Autopilot to move windows.") }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        let win: AXUIElement?
        if let s = ScopeLock.shared.current, s.mode == .window {
            win = ScopeLock.shared.matchingAXWindow(in: root, scope: s)
        } else {
            win = AX.element(root, kAXFocusedWindowAttribute) ?? AX.element(root, kAXMainWindowAttribute)
        }
        guard let win = win, let f = AX.frame(win) else {
            return done("\(app.localizedName ?? "That app") has no open window.")
        }
        let name = app.localizedName ?? "window"
        let closeBtn = AX.element(win, kAXCloseButtonAttribute)
        let target = (kind == .close ? closeBtn.flatMap { AX.frame($0) }.map { CGPoint(x: $0.midX, y: $0.midY) } : nil) ?? CGPoint(x: f.midX, y: f.minY + 14)   // close button, else title bar
        agent.voice = .agentThinking("\(kind.rawValue.capitalized) \(name)…")
        agent.pointCursor(target)
        let speed = Theme.speeds[min(max(agent.speedIndex, 0), Theme.speeds.count - 1)].factor
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 * speed + 0.2) {
            guard !agent.stopped, case .agentThinking = agent.voice else { return }
            agent.rippleCursor(target)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                guard !agent.stopped else { return }
                // Dry-run never presses or moves anything: the cursor has shown which window it would be.
                guard agent.executionMode != .dryRun else { return done("Dry-run: would \(kind.rawValue) \(name). Switch Mode to do it.") }
                if kind == .close { if let b = closeBtn { AXUIElementPerformAction(b, kAXPressAction as CFString) } }   // apps ask about unsaved work themselves
                else { perform(kind, win, f) }
                done("Done: \(kind.rawValue) \(name)")
            }
        }
    }

    private static func perform(_ kind: Kind, _ win: AXUIElement, _ cur: CGRect) {
        if kind == .minimize { AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanTrue); return }
        // the screen that holds the window, in AX coordinates (origin top-left of the main display)
        let primaryH = NSScreen.screens.first?.frame.height ?? 0
        let screen = NSScreen.screens.first { $0.frame.intersects(CGRect(x: cur.minX, y: primaryH - cur.maxY, width: cur.width, height: cur.height)) } ?? NSScreen.main
        guard let v = screen?.visibleFrame else { return }
        let area = CGRect(x: v.minX, y: primaryH - v.maxY, width: v.width, height: v.height)
        var r = area
        switch kind {
        case .maximize: break
        case .left: r.size.width = area.width / 2
        case .right: r.origin.x = area.midX; r.size.width = area.width / 2
        case .center: r = CGRect(x: area.midX - area.width * 0.35, y: area.midY - area.height * 0.35, width: area.width * 0.7, height: area.height * 0.7)
        case .minimize, .close: return
        }
        var size = r.size, pos = r.origin
        if let s = AXValueCreate(.cgSize, &size) { AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, s) }
        if let p = AXValueCreate(.cgPoint, &pos) { AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, p) }
        if let s = AXValueCreate(.cgSize, &size) { AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, s) }   // size again: some apps clamp on the first call
    }
}
