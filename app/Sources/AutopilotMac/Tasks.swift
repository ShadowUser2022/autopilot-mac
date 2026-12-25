import AppKit
import ApplicationServices

/// One recorded click. Found again later by (app, role, label), with the old screen point as fallback.
struct TaskStep: Codable {
    var bundleID: String
    var appName: String
    var role: String
    var title: String       // visible label of the button/menu item/etc. ("" if none)
    var identifier: String  // AXIdentifier if the app provides one
    var window: String
    var x: Double           // where you clicked (screen points, top-left origin)
    var y: Double
}

struct SavedTask: Codable { var name: String; var steps: [TaskStep] }

// MARK: Accessibility helpers
enum AX {
    static var trusted: Bool { AXIsProcessTrusted() }
    static func askPermission() { _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary) }

    static func string(_ el: AXUIElement, _ attr: String) -> String? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success else { return nil }
        return v as? String
    }
    static func element(_ el: AXUIElement, _ attr: String) -> AXUIElement? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success, let v = v else { return nil }
        return (v as! AXUIElement)
    }
    static func children(_ el: AXUIElement) -> [AXUIElement] {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &v) == .success else { return [] }
        return (v as? [AXUIElement]) ?? []
    }
    static func frame(_ el: AXUIElement) -> CGRect? {
        var pv: CFTypeRef?, sv: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &pv) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sv) == .success else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        AXValueGetValue(pv as! AXValue, .cgPoint, &p); AXValueGetValue(sv as! AXValue, .cgSize, &s)
        return CGRect(origin: p, size: s)
    }
    static func label(_ el: AXUIElement) -> String {
        for a in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute] {
            if let s = string(el, a), !s.trimmingCharacters(in: .whitespaces).isEmpty { return String(s.prefix(80)) }
        }
        return ""
    }
    static func pid(_ el: AXUIElement) -> pid_t { var p: pid_t = 0; AXUIElementGetPid(el, &p); return p }
}

/// Records your clicks, replays them step by step. Default is DRY-RUN: it only shows where it would click.
final class TaskRunner {
    static let shared = TaskRunner()
    private var agent: AgentModel { .shared }
    private var monitor: Any?
    private var steps: [TaskStep] = []
    private var runToken = 0                       // bumping this cancels a running replay
    private var advance: (() -> Void)?

    static var dir: URL {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("autopilot-mac/tasks", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    static func list() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
            .filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }.sorted()
    }

    // MARK: record
    func startRecording() {
        guard !agent.stopped else { return note("Stopped. Press Resume first.") }
        guard AX.trusted else {
            AX.askPermission()
            return note("Allow Accessibility for Autopilot (System Settings > Privacy & Security), then try again.", 7)
        }
        steps = []
        agent.voice = .recording(0)
        monitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] _ in self?.captureClick() }
    }

    private func captureClick() {
        let m = NSEvent.mouseLocation
        let top = NSScreen.screens.first?.frame.height ?? 0
        let pt = CGPoint(x: m.x, y: top - m.y)
        var found: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(pt.x), Float(pt.y), &found) == .success,
              var el = found else { return }
        let pid = AX.pid(el)
        if pid == getpid() { return }                                   // our own Finish/Stop buttons
        if let s = ScopeLock.shared.current {
            guard pid == s.pid, ScopeLock.shared.validatePoint(pt, scope: s).ok else { return }
        }
        // climb to the nearest parent that has a visible label (text inside a button -> the button)
        var chosen = el
        for _ in 0..<4 {
            if !AX.label(el).isEmpty { chosen = el; break }
            guard let up = AX.element(el, kAXParentAttribute) else { break }
            el = up
        }
        let app = NSRunningApplication(processIdentifier: pid)
        let win = AX.element(chosen, kAXWindowAttribute).flatMap { AX.string($0, kAXTitleAttribute) } ?? ""
        steps.append(TaskStep(bundleID: app?.bundleIdentifier ?? "", appName: app?.localizedName ?? "?",
                              role: AX.string(chosen, kAXRoleAttribute) ?? "", title: AX.label(chosen),
                              identifier: AX.string(chosen, kAXIdentifierAttribute) ?? "", window: win,
                              x: pt.x, y: pt.y))
        agent.voice = .recording(steps.count)
    }

    func finishRecording() {
        guard case .recording = agent.voice else { return }
        stopMonitor(); agent.voice = .idle
        guard !steps.isEmpty else { return note("Nothing recorded.") }
        let alert = NSAlert()
        alert.messageText = "Name this task (\(steps.count) steps)"
        let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd HH-mm"
        f.stringValue = "Task " + df.string(from: Date())
        alert.accessoryView = f
        alert.addButton(withTitle: "Save"); alert.addButton(withTitle: "Discard")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return note("Discarded.") }
        let name = f.stringValue.replacingOccurrences(of: "/", with: "-").trimmingCharacters(in: .whitespaces)
        let task = SavedTask(name: name.isEmpty ? "Task" : name, steps: steps)
        if let data = try? JSONEncoder().encode(task) {
            try? data.write(to: Self.dir.appendingPathComponent(task.name + ".json"))
        }
        agent.refreshTasks(); note("Saved “\(task.name)”")
    }

    func discardRecording() { stopMonitor(); steps = []; agent.voice = .idle }

    private func stopMonitor() { if let m = monitor { NSEvent.removeMonitor(m); monitor = nil } }

    // MARK: replay (dry-run unless "Allow real clicks" is on)
    func replay(_ name: String) {
        guard !agent.stopped else { return note("Stopped. Press Resume first.") }
        guard AX.trusted else { AX.askPermission(); return note("Allow Accessibility for Autopilot first.", 6) }
        guard let data = try? Data(contentsOf: Self.dir.appendingPathComponent(name + ".json")),
              let task = try? JSONDecoder().decode(SavedTask.self, from: data) else { return note("Could not open “\(name)”.") }
        runToken += 1
        runStep(task, 0, token: runToken)
    }

    private func runStep(_ task: SavedTask, _ i: Int, token: Int) {
        guard token == runToken else { return }
        guard i < task.steps.count else { agent.voice = .idle; return note("Done: “\(task.name)”") }
        let s = task.steps[i]
        if let lock = ScopeLock.shared.current {
            guard ScopeLock.shared.isTargetAlive(lock) else {
                agent.voice = .idle
                return note("Blocked: locked target “\(lock.shortTitle)” is closed.", 5)
            }
            let lockedBundle = NSRunningApplication(processIdentifier: lock.pid)?.bundleIdentifier ?? lock.bundleID
            let sameBundle = !lockedBundle.isEmpty && s.bundleID == lockedBundle
            guard sameBundle || ScopeLock.shared.matchesLockedApp(s.appName, scope: lock) else {
                agent.voice = .idle
                return note("Blocked by Scope Lock: step targets \(s.appName), locked to \(lock.shortTitle).", 5)
            }
        }
        let real = agent.allowRealClicks
        let found = locate(s)
        let target = found?.frame.map { CGPoint(x: $0.midX, y: $0.midY) } ?? CGPoint(x: s.x, y: s.y)
        if found == nil && !s.title.isEmpty {
            return note("Step \(i + 1): could not find “\(s.title)” in \(s.appName). Stopped.", 6)
        }
        if !ScopeLock.shared.validatePoint(target).ok {
            agent.voice = .idle
            return note("Blocked by Scope Lock: step outside \(ScopeLock.shared.current?.shortTitle ?? "locked window").", 5)
        }
        agent.pointCursor(target)
        let what = s.title.isEmpty ? "click (by position)" : "click “\(s.title)”"
        agent.voice = .step(text: "\(i + 1)/\(task.steps.count): \(what) in \(s.appName)", real: real)
        advance = { [weak self] in
            guard let self = self, token == self.runToken, !self.agent.stopped else { return }
            if real { self.click(found?.element, at: target, app: s.bundleID) }
            DispatchQueue.main.asyncAfter(deadline: .now() + (real ? 0.8 : 0.2)) { self.runStep(task, i + 1, token: token) }
        }
    }

    /// Called by the badge button ("Next" in dry-run, "Click" in real mode).
    func confirmStep() { let a = advance; advance = nil; a?() }
    func cancelAll() { runToken += 1; advance = nil; stopMonitor(); steps = [] }

    // MARK: find + click
    private func locate(_ s: TaskStep) -> (element: AXUIElement, frame: CGRect?)? {
        guard !s.title.isEmpty || !s.identifier.isEmpty else { return nil }
        let startElement: AXUIElement
        if let lock = ScopeLock.shared.current {
            guard let app = NSRunningApplication(processIdentifier: lock.pid) else { return nil }
            let appRoot = AXUIElementCreateApplication(app.processIdentifier)
            if lock.mode == .window {
                guard let axWin = ScopeLock.shared.matchingAXWindow(in: appRoot, scope: lock) else { return nil }
                startElement = axWin
            } else {
                startElement = appRoot
            }
        } else {
            guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == s.bundleID }) else { return nil }
            startElement = AXUIElementCreateApplication(app.processIdentifier)
        }
        var queue = [startElement], idx = 0, seen = 0
        var best: (AXUIElement, CGRect?, CGFloat)?
        while idx < queue.count && seen < 4000 {
            let el = queue[idx]; idx += 1; seen += 1
            let idMatch = !s.identifier.isEmpty && AX.string(el, kAXIdentifierAttribute) == s.identifier
            let labelMatch = !s.title.isEmpty && AX.label(el) == s.title && AX.string(el, kAXRoleAttribute) == s.role
            if idMatch || labelMatch {
                let fr = AX.frame(el)
                let d = fr.map { hypot($0.midX - s.x, $0.midY - s.y) } ?? .greatestFiniteMagnitude
                if best == nil || d < best!.2 { best = (el, fr, d) }
            }
            queue.append(contentsOf: AX.children(el))
        }
        return best.map { ($0.0, $0.1) }
    }

    func click(_ el: AXUIElement?, at p: CGPoint, app bundleID: String) {
        guard ScopeLock.shared.validatePoint(p).ok else { return }
        if let s = ScopeLock.shared.current {
            NSRunningApplication(processIdentifier: s.pid)?.activate(options: [.activateIgnoringOtherApps])
        } else {
            NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bundleID })?.activate()
        }
        if let el = el, AXUIElementPerformAction(el, kAXPressAction as CFString) == .success { return }
        let src = CGEventSource(stateID: .hidSystemState)
        for type in [CGEventType.leftMouseDown, .leftMouseUp] {
            CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
        }
    }

    private func note(_ m: String, _ seconds: Double = 3) {
        agent.voice = .message(m)
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            if self?.agent.voice == .message(m) { self?.agent.voice = .idle }
        }
    }
}
