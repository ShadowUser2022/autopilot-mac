import AppKit
import ApplicationServices

/// "Open Finder": the second cursor glides to that app's icon in the Dock and "clicks" it, so you can see what happens.
/// Real click only if "Allow real clicks" is on; otherwise the same result is done with a normal launch after the glide.
enum DockLaunch {
    static func iconFrame(for app: String) -> (AXUIElement, CGRect)? {
        if ScopeLock.shared.isLocked { return nil }
        guard AX.trusted, let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else { return nil }
        let root = AXUIElementCreateApplication(dock.processIdentifier)
        var items: [(AXUIElement, String, CGRect)] = []
        var queue = AX.children(root), seen = 0
        while !queue.isEmpty && seen < 400 {
            let el = queue.removeFirst(); seen += 1
            if AX.string(el, kAXRoleAttribute) == "AXDockItem", let f = AX.frame(el), f.width > 4 { items.append((el, AX.label(el), f)) }
            else { queue.append(contentsOf: AX.children(el)) }
        }
        let want = app.lowercased()
        let hit = items.first { $0.1.lowercased() == want } ?? items.first { !$0.1.isEmpty && ($0.1.lowercased().contains(want) || want.contains($0.1.lowercased())) }
        return hit.map { ($0.0, $0.2) }
    }

    private static var askedAX = false
    /// Why the last glide did not run (shown on the plate, so a missing animation is never a mystery)
    static var lastFailure = ""

    /// Glide the second cursor to the app's Dock icon, pulse, then run `action(iconElement)`. Returns false (and runs nothing)
    /// when the icon cannot be found or Accessibility is missing: the caller then does the action at once.
    @discardableResult
    static func glide(to app: String, status: String, then action: @escaping (AXUIElement) -> Void) -> Bool {
        let agent = AgentModel.shared
        lastFailure = ""
        if let s = ScopeLock.shared.current {
            lastFailure = "locked to \(s.shortTitle)"
            return false
        }
        guard !agent.stopped else { lastFailure = "Autopilot is stopped"; return false }
        guard AX.trusted else {
            if !askedAX { askedAX = true; AX.askPermission() }          // once per launch: needed to find the Dock icon
            lastFailure = "turn on Accessibility for Autopilot"; return false
        }
        guard let (el, frame) = iconFrame(for: app) else { lastFailure = "no Dock icon found for \(app)"; return false }
        let target = CGPoint(x: frame.midX, y: frame.midY)
        agent.voice = .agentThinking(status)
        agent.pointCursor(target)
        let speed = Theme.speeds[min(max(agent.speedIndex, 0), Theme.speeds.count - 1)].factor
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.3 * speed + 0.2) {
            guard !agent.stopped, case .agentThinking = agent.voice else { return }      // Stop or a new command in the meantime
            agent.rippleCursor(target)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                guard !agent.stopped else { return }
                action(el)
            }
        }
        return true
    }

    /// "open <app>": glide to the Dock icon; real Dock click only if "Allow real clicks" is on, otherwise a normal launch.
    @discardableResult
    static func open(_ app: String, then finish: @escaping () -> Void) -> Bool {
        glide(to: app, status: "Opening \(app) from the Dock…") { el in
            if AgentModel.shared.allowRealClicks, let f = AX.frame(el) { TaskRunner.shared.click(el, at: CGPoint(x: f.midX, y: f.midY), app: "") }
            else { let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/open"); p.arguments = ["-a", app]; try? p.run() }
            finish()
        }
    }
}

/// Remembers the last app YOU were in (not Autopilot), so "hide this window" still works after the command box took focus.
enum FrontApp {
    static var last: NSRunningApplication?
    private static var started = false
    static func start() {
        guard !started else { return }; started = true
        func note(_ a: NSRunningApplication?) { if let a = a, a.processIdentifier != getpid(), a.activationPolicy == .regular { last = a } }
        note(NSWorkspace.shared.frontmostApplication)
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { n in
            note(n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)
        }
    }

    /// Returns the frontmost regular app ONLY if it actually owns a visible on-screen window (layer 0, >=160x120),
    /// or if `goalHint` explicitly names that windowless app (e.g. "new window in Safari").
    /// Otherwise falls back to the regular app that owns the topmost visible window on screen.
    static func visibleOrFrontmost(goalHint: String = "") -> NSRunningApplication? {
        let front = NSWorkspace.shared.frontmostApplication.flatMap {
            ($0.processIdentifier == getpid() || $0.activationPolicy != .regular) ? nil : $0
        } ?? last

        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return front
        }

        var pidsWithWindows = Set<pid_t>()
        var topmostVisibleApp: NSRunningApplication? = nil

        for w in list {
            guard (w[kCGWindowLayer as String] as? Int) == 0 else { continue }
            let alpha = (w[kCGWindowAlpha as String] as? Double) ?? 1.0
            guard alpha > 0.05 else { continue }
            guard let pid = w[kCGWindowOwnerPID as String] as? Int32, pid != getpid() else { continue }
            guard let bDict = w[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bDict),
                  rect.width >= 160, rect.height >= 120 else { continue }
            guard let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy == .regular else { continue }
            pidsWithWindows.insert(pid)
            if topmostVisibleApp == nil { topmostVisibleApp = app }
        }

        if let f = front {
            if pidsWithWindows.contains(f.processIdentifier) { return f }
            if let name = f.localizedName?.lowercased(), !name.isEmpty,
               !goalHint.isEmpty, goalHint.lowercased().contains(name) {
                return f
            }
        }
        return topmostVisibleApp ?? front
    }
}
