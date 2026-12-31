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
    /// Process-wide cap for every AX call, so a hung target app cannot freeze Stop for ~6 s per call.
    static func limitMessagingTimeout() { _ = AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 1.5) }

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
            if a == kAXValueAttribute && isSecure(el) { break }
            if let s = string(el, a), !s.trimmingCharacters(in: .whitespaces).isEmpty { return String(s.prefix(80)) }
        }
        return ""
    }
    /// True when `label(el)` has no title or description and falls back to the value: on-screen content, not a name.
    static func labelIsValue(_ el: AXUIElement) -> Bool {
        [kAXTitleAttribute, kAXDescriptionAttribute].allSatisfy {
            (string(el, $0) ?? "").trimmingCharacters(in: .whitespaces).isEmpty
        }
    }
    /// Label for the item list the brain sees: never what is typed into a field.
    static func itemLabel(_ el: AXUIElement, role: String) -> String {
        guard textInputRoles.contains(role) else { return label(el) }
        for a in [kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute] {
            if let s = string(el, a), !s.trimmingCharacters(in: .whitespaces).isEmpty { return String(s.prefix(80)) }
        }
        return "Text field"
    }

    static let secureRole = "AXSecureTextField"
    static let textInputRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]
    /// macOS reports password fields as role AXTextField + SUBrole AXSecureTextField.
    /// A read that timed out counts as secure: nothing is typed into what could be a password field.
    static func isSecure(_ el: AXUIElement) -> Bool {
        [kAXSubroleAttribute, kAXRoleAttribute].contains { attr in
            var v: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(el, attr as CFString, &v)
            return readsAsSecure(err, v as? String)
        }
    }
    static func readsAsSecure(_ err: AXError, _ value: String?) -> Bool { err == .cannotComplete || value == secureRole }
    /// Role as Guard has to see it: `secureRole` for password fields, else the plain AX role.
    static func guardRole(_ el: AXUIElement) -> String {
        isSecure(el) ? secureRole : (string(el, kAXRoleAttribute) ?? "")
    }
    /// Role of the element that has keyboard focus in the app (front app if `pid` is nil); "" if it reports none,
    /// `secureRole` if it did not answer in time.
    static func focusedRole(pid: pid_t?) -> String {
        guard let pid = pid ?? NSWorkspace.shared.frontmostApplication?.processIdentifier else { return "" }
        var v: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute as CFString, &v)
        if readsAsSecure(err, nil) { return secureRole }
        guard err == .success, let el = v else { return "" }
        return guardRole(el as! AXUIElement)
    }
    static func focusedIsSecure(pid: pid_t?) -> Bool { focusedRole(pid: pid) == secureRole }
    /// Topmost element at the point; with `pid`, that app's element there even if another window covers it.
    static func element(at p: CGPoint, in pid: pid_t? = nil) -> AXUIElement? {
        var hit: AXUIElement?
        let root = pid.map { AXUIElementCreateApplication($0) } ?? AXUIElementCreateSystemWide()
        guard AXUIElementCopyElementAtPosition(root, Float(p.x), Float(p.y), &hit) == .success else { return nil }
        return hit
    }
    /// The element or its nearest parent that has a visible label (text inside a button -> the button).
    static func nearestLabelled(_ start: AXUIElement) -> AXUIElement {
        var el = start
        for _ in 0..<4 {
            if !label(el).isEmpty { return el }
            guard let up = element(el, kAXParentAttribute) else { break }
            el = up
        }
        return start
    }
    static func pid(_ el: AXUIElement) -> pid_t { var p: pid_t = 0; AXUIElementGetPid(el, &p); return p }
    static func firstStandardWindow(in appRoot: AXUIElement) -> AXUIElement? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appRoot, kAXWindowsAttribute as CFString, &ref) == .success,
              let wins = ref as? [AXUIElement] else { return nil }
        return wins.first { w in
            guard (string(w, kAXRoleAttribute) ?? "") == "AXWindow",
                  let f = frame(w) else { return false }
            return f.width > 80 && f.height > 60
        }
    }
    static func dialogDefaultButtonLabel(for pid: pid_t?) -> String? {
        guard let pid = pid else { return nil }
        let appAX = AXUIElementCreateApplication(pid)
        guard let fw = element(appAX, kAXFocusedWindowAttribute) ?? element(appAX, kAXMainWindowAttribute) else { return nil }
        func firstSheet(of container: AXUIElement) -> AXUIElement? {
            var ref: CFTypeRef?
            guard AXUIElementCopyAttributeValue(container, "AXSheets" as CFString, &ref) == .success else { return nil }
            return (ref as? [AXUIElement])?.first
        }
        var candidates: [AXUIElement] = []
        if let s1 = firstSheet(of: fw) {
            if let s2 = firstSheet(of: s1) { candidates.append(s2) }
            candidates.append(s1)
        }
        candidates.append(fw)
        for c in candidates {
            if let btn = element(c, kAXDefaultButtonAttribute) {
                let l = label(btn).trimmingCharacters(in: .whitespacesAndNewlines)
                if !l.isEmpty { return l }
            }
        }
        return nil
    }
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
        guard let el = AX.element(at: pt) else { return }
        let pid = AX.pid(el)
        if pid == getpid() { return }                                   // our own Finish/Stop buttons
        if let s = ScopeLock.shared.current {
            guard pid == s.pid, ScopeLock.shared.validatePoint(pt, scope: s).ok else { return }
        }
        let chosen = AX.nearestLabelled(el)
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
        let risk = risk(of: s, element: found?.element, at: target)
        if risk == .never {
            agent.voice = .idle
            Journal.shared.log(heard: "task “\(task.name)”", action: "click", target: "\(what) in \(s.appName)", result: "blocked")
            return note("Blocked for safety: step \(i + 1), \(what) in \(s.appName).", 6)
        }
        // A spoken "yes" still counting down for an earlier dry step must not confirm this one.
        if real { VoiceController.shared.cancelCountdown() }
        VoiceController.shared.newQuestion()
        agent.voice = .step(text: "\(i + 1)/\(task.steps.count): \(what) in \(s.appName)", real: real)
        advance = { [weak self] in
            guard let self = self, token == self.runToken, !self.agent.stopped else { return }
            let next = { (delay: Double) in
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { self.runStep(task, i + 1, token: token) }
            }
            guard real else { return next(0.2) }
            // Judge again: what is at a saved position may have changed while the step waited for you.
            let risk = self.risk(of: s, element: found?.element, at: target)
            guard risk != .never else {
                self.agent.voice = .idle
                return self.note("Blocked for safety: step \(i + 1), \(what) in \(s.appName).", 6)
            }
            let go = {
                // The mode may have been switched to Dry-run while the step waited.
                guard self.agent.executionMode != .dryRun else {
                    self.agent.voice = .idle
                    return self.note("Dry-run: would \(what) in \(s.appName). Stopped.", 6)
                }
                self.click(found?.element, at: target, app: s.bundleID, abortCheck: { token != self.runToken }) { ok in
                    guard token == self.runToken, !self.agent.stopped else { return }
                    guard ok else {
                        self.agent.voice = .idle
                        return self.note("Step \(i + 1): the target changed or is covered. Stopped.", 6)
                    }
                    next(0.8)
                }
            }
            guard risk == .risky else { return go() }
            let desc = "\(what) in \(s.appName)"
            self.agent.voice = .agentThinking("Critical step — Touch ID: \(desc)")
            let rect = found?.frame ?? CGRect(x: target.x - 24, y: target.y - 16, width: 48, height: 32)
            self.agent.showCallout(targetGlobalRect: rect, text: "Touch ID: \(desc)", seconds: 4.0)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                guard token == self.runToken, !self.agent.stopped else { return }
                Biometric.require(reason: "confirm critical task step: \(desc)") { ok in
                    guard token == self.runToken, !self.agent.stopped else { return }
                    self.agent.clearCallout()
                    guard ok else {
                        self.agent.voice = .idle
                        Journal.shared.log(heard: "task “\(task.name)”", action: "click", target: desc, result: "declined")
                        return self.note("Touch ID not confirmed. Stopped.")
                    }
                    go()
                }
            }
        }
    }

    /// Guard's verdict for a recorded click, judged by the recording AND by what is at the target right now.
    private func risk(of s: TaskStep, element: AXUIElement?, at target: CGPoint) -> Risk {
        let pid = ScopeLock.shared.current?.pid
            ?? NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == s.bundleID })?.processIdentifier
        // Position-only step: ask the target app itself, another window may be on top until it is activated.
        let live = element ?? pid.flatMap { AX.element(at: target, in: $0) }.map { AX.nearestLabelled($0) }
        let liveRole = live.map { AX.guardRole($0) } ?? ""
        let liveLabel = live.map { AX.label($0) } ?? ""
        let liveIsContent = live.map { !AX.textInputRoles.contains(liveRole) && AX.labelIsValue($0) } ?? false
        let liveWindow = live.flatMap { AX.element($0, kAXWindowAttribute) }.flatMap { AX.string($0, kAXTitleAttribute) } ?? ""
        let sheet = AgentLoop.shared.hasOpenSheetDialog(for: pid)
        let focusedRole = Guard.inputFocusRole(AgentAction(kind: .click), pid: pid, targetLabel: "\(s.title) \(liveLabel)")
        let verdict = Guard.classifyAction(
            AgentAction(kind: .click, point: target),
            targetRole: liveRole == AX.secureRole ? liveRole : s.role,
            targetLabel: s.title == liveLabel ? s.title : "\(s.title) \(liveLabel)",
            windowTitle: liveWindow.isEmpty ? s.window : liveWindow,
            appBundleID: s.bundleID, appName: s.appName,
            isInsideFileDialog: sheet ?? false,
            focusedRole: focusedRole,
            controlNames: [Guard.controlName(s.title, role: s.role),
                           Guard.controlName(liveLabel, role: liveRole, isContent: liveIsContent)].compactMap { $0 })
        return sheet == nil && verdict != .never ? .risky : verdict   // app not answering: ask for Touch ID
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

    /// Scope-checked click used by replay and the Dock; the shared runner re-verifies the target before posting.
    func click(_ el: AXUIElement?, at p: CGPoint, app bundleID: String,
               abortCheck: @escaping () -> Bool = { false }, completion: @escaping (Bool) -> Void = { _ in }) {
        guard ScopeLock.shared.validatePoint(p).ok else { return completion(false) }
        ActionRunner.click(el, at: p, app: bundleID, abortCheck: abortCheck, completion: completion)
    }

    private func note(_ m: String, _ seconds: Double = 3) {
        agent.voice = .message(m)
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            if self?.agent.voice == .message(m) { self?.agent.voice = .idle }
        }
    }
}
