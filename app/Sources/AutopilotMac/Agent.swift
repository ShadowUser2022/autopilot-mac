import AppKit
import ApplicationServices
import Vision

/// SkyDive-style UI agent loop:
/// 1) Observe frontmost app via Accessibility + Vision OCR + optional in-memory Set-of-Marks screenshot.
/// 2) Active Brain proposes ONE structured action (click, double_click, right_click, hover, drag, scroll, type, key, wait, done).
/// 3) Guard classifies risk; ExecutionMode determines Dry-run / Step-by-step Enter / SkyDive Flow (with real-mouse yield & Touch ID on risky).
final class AgentLoop {
    static let shared = AgentLoop()
    private var agent: AgentModel { .shared }
    private var token = 0
    private var pending: (() -> Void)?
    private var history: [String] = []
    private var steeringNotes: [String] = []
    private var currentGoal = ""
    private var taskContext = ""
    private var pinnedApp: NSRunningApplication?
    private var taskMaxSteps = 20
    private var taskDoneCallback: (([String: Any]) -> Void)?
    private let maxSteps = 20
    private var lastError: String?
    private var ocrDenied = false

    private(set) var isActive = false

    struct Item {
        let el: AXUIElement?
        let role: String
        let label: String
        let frame: CGRect
    }

    func start(goal: String) {
        guard AX.trusted else {
            AX.askPermission()
            return VoiceController.shared.say("Allow Accessibility for Autopilot (System Settings > Privacy & Security), then ask again.", seconds: 7)
        }
        resolveTaskCallback(status: "cancelled", appName: "", message: "Replaced by a new goal.")
        token += 1
        history = []
        steeringNotes = []
        taskContext = ""
        pinnedApp = nil
        taskMaxSteps = maxSteps
        currentGoal = goal
        pending = nil
        isActive = true
        if agent.executionMode == .skydiveFlow {
            UserYieldMonitor.shared.start { [weak self] in self?.pauseOnYield() }
        }
        step(goal, 1, token)
    }

    func cancel() {
        resolveTaskCallback(status: "stopped", appName: pinnedApp?.localizedName ?? "", message: "Stopped by user.")
        token += 1
        pending = nil
        isActive = false
        taskContext = ""
        pinnedApp = nil
        UserYieldMonitor.shared.stop()
    }

    /// Enter pressed: confirm proposed step (or resume after yield).
    func confirm() {
        UserYieldMonitor.shared.clearYield()
        let p = pending
        pending = nil
        p?()
    }

    /// Live voice/text steering while the loop is running.
    func steer(_ note: String) {
        guard isActive, !agent.stopped else { return }
        steeringNotes.append(note)
        pending = nil
        UserYieldMonitor.shared.clearYield()
        token += 1
        let t = token
        agent.voice = .agentThinking("Steering: \(note)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self = self, t == self.token, !self.agent.stopped else { return }
            self.step(self.currentGoal, self.history.count + 1, t)
        }
    }

    private func pauseOnYield() {
        guard isActive, agent.executionMode == .skydiveFlow, !agent.stopped else { return }
        token += 1
        let t = token
        let resumeGoal = currentGoal
        let nextNum = history.count + 1
        agent.voice = .agentStep("Paused (you moved the mouse) · ⏎ Resume")
        pending = { [weak self] in
            guard let self = self, t == self.token, !self.agent.stopped else { return }
            UserYieldMonitor.shared.clearYield()
            self.step(resumeGoal, nextNum, t)
        }
        if taskDoneCallback != nil {
            let appName = pinnedApp?.localizedName ?? frontApp()?.localizedName ?? ""
            DispatchQueue.main.asyncAfter(deadline: .now() + 8.0) { [weak self] in
                guard let self = self, t == self.token, UserYieldMonitor.shared.isYielded else { return }
                self.finish("Paused because user moved the mouse.", status: "yielded", appName: appName)
            }
        }
    }

    private func resolveTaskCallback(status: String, appName: String, message: String) {
        guard let cb = taskDoneCallback else { return }
        taskDoneCallback = nil
        let ok = (status == "done" || status == "dry_run")
        cb([
            "ok": ok,
            "status": status,
            "app": appName,
            "stepsCount": history.count,
            "steps": history,
            "result": message
        ])
    }

    private func finish(_ message: String, status: String? = nil, appName: String? = nil) {
        let resolvedApp = appName ?? pinnedApp?.localizedName ?? frontApp()?.localizedName ?? ""
        let resolvedStatus = status ?? (message.hasPrefix("Done") ? "done" : (message.hasPrefix("Blocked") ? "blocked" : "stopped"))
        resolveTaskCallback(status: resolvedStatus, appName: resolvedApp, message: message)
        pending = nil
        token += 1
        isActive = false
        taskContext = ""
        pinnedApp = nil
        UserYieldMonitor.shared.stop()
        agent.cursorVisible = false
        VoiceController.shared.say(message, seconds: 5)
    }

    private func frontApp(goalHint: String = "") -> NSRunningApplication? {
        FrontApp.visibleOrFrontmost(goalHint: goalHint.isEmpty ? currentGoal : goalHint)
    }

    private func resolveTargetApp(_ nameOrEmpty: String?, activate: Bool = false) -> NSRunningApplication? {
        let raw = (nameOrEmpty ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty {
            let target = pinnedApp ?? frontApp()
            if activate { target?.activate(options: [.activateIgnoringOtherApps]) }
            return target
        }
        let short: [String: String] = ["fcp": "final cut", "ae": "after effects", "pr": "premiere", "ps": "photoshop"]
        let q = (short[raw.lowercased()] ?? raw).lowercased()
        let running = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0.processIdentifier != getpid()
        }
        let match = running.first { ($0.localizedName ?? "").lowercased() == q }
            ?? running.first { ($0.localizedName ?? "").lowercased().hasPrefix(q) }
            ?? running.first { ($0.localizedName ?? "").lowercased().contains(q) }
        if activate { match?.activate(options: [.activateIgnoringOtherApps]) }
        return match
    }

    private func step(_ goal: String, _ n: Int, _ t: Int) {
        guard t == token, !agent.stopped else { return }
        guard n <= taskMaxSteps else { return finish("Stopped after \(taskMaxSteps) steps.", status: "max_steps") }
        guard let app = (pinnedApp?.isTerminated == false ? pinnedApp : nil) ?? frontApp(goalHint: goal) else {
            return finish("No app in front to work with.", status: "error")
        }
        let needActivate = (NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier) && !UserYieldMonitor.shared.isYielded
        if needActivate {
            app.activate(options: [.activateIgnoringOtherApps])
        }
        let appName = app.localizedName ?? "the app"
        let bundleID = app.bundleIdentifier ?? ""
        let screen = NSScreen.active ?? NSScreen.main

        agent.voice = .agentThinking("Step \(n): looking at \(appName)…" + (Brain.isCloud ? "  ☁︎ \(Brain.cloudName)" : ""))
        let hist = history
        let steers = steeringNotes

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            if needActivate { Thread.sleep(forTimeInterval: 0.15) }
            let (items, winTitle) = self.collect(app)
            let action = items.isEmpty ? nil : self.decide(goal: goal, app: appName, windowTitle: winTitle, items: items, history: hist, steering: steers, screen: screen)
            let brainError = self.lastError

            DispatchQueue.main.async { [weak self] in
                guard let self = self, t == self.token, !self.agent.stopped else { return }
                if items.isEmpty {
                    return self.finish(self.ocrDenied
                        ? "Allow Screen Recording for Autopilot (System Settings > Privacy & Security) so I can read text on screen, then ask again."
                        : "I could not read buttons or text in \(appName).")
                }
                guard var act = action else {
                    return self.finish(brainError ?? "The model did not answer (is \(Brain.cloudName) ready?).")
                }
                if act.kind == .done { return self.finish("Done ✓ \(act.text.isEmpty ? goal : act.text)", status: "done", appName: appName) }
                if act.kind == .askUser { return self.finish(act.text.isEmpty ? "Need your input to continue." : act.text, status: "needs_user", appName: appName) }

                // Resolve target element & point
                var targetEl: AXUIElement? = nil
                var targetRole = ""
                var targetLabel = ""
                if let pIdx = act.pick, items.indices.contains(pIdx - 1) {
                    let it = items[pIdx - 1]
                    targetEl = it.el
                    targetRole = it.role
                    targetLabel = it.label
                    act.point = CGPoint(x: it.frame.midX, y: it.frame.midY)
                } else if let rawPt = act.point, let snapped = self.snapToAX(point: rawPt) {
                    targetEl = snapped.el
                    targetRole = snapped.role
                    targetLabel = snapped.label
                    act.point = CGPoint(x: snapped.frame.midX, y: snapped.frame.midY)
                }
                if let tpIdx = act.toPick, items.indices.contains(tpIdx - 1) {
                    let it2 = items[tpIdx - 1]
                    act.toPoint = CGPoint(x: it2.frame.midX, y: it2.frame.midY)
                }

                // Default point for scroll/key/wait if omitted
                let cursorPt = act.point ?? items.first.map { CGPoint(x: $0.frame.midX, y: $0.frame.midY) } ?? CGPoint(x: 400, y: 300)
                if act.kind == .click || act.kind == .doubleClick || act.kind == .rightClick || act.kind == .hover {
                    guard act.point != nil else { return self.finish("Could not locate target for: \(goal)") }
                }

                let stepTag = "\(act.kind.rawValue):\(targetLabel.isEmpty ? act.text : targetLabel)"
                if hist.last == stepTag && hist.count >= 2 && hist[hist.count - 2] == stepTag {
                    return self.finish("Stuck repeating “\(act.summary)”. Stopped.")
                }

                let risk = Guard.classifyAction(act, targetRole: targetRole, targetLabel: targetLabel, windowTitle: winTitle)
                if risk == .never {
                    Journal.shared.log(heard: goal, action: act.kind.rawValue, target: act.summary, result: "blocked")
                    return self.finish("Blocked for safety: \(act.summary)")
                }

                let desc = targetLabel.isEmpty ? act.summary : "\(act.summary) “\(targetLabel)”"
                self.agent.pointCursor(cursorPt)

                // Dry-run mode: never clicks/types
                if self.agent.executionMode == .dryRun {
                    if self.taskDoneCallback != nil {
                        self.agent.rippleCursor(cursorPt)
                        return self.finish("Dry-run: would \(desc). Switch Mode to Step-by-step or SkyDive Flow to execute.", status: "dry_run", appName: appName)
                    }
                    self.agent.voice = .agentStep("Dry-run \(n): would \(desc)")
                    self.pending = { [weak self] in
                        guard let self = self, t == self.token, !self.agent.stopped else { return }
                        self.agent.rippleCursor(cursorPt)
                        self.history.append(stepTag)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { self.step(goal, n + 1, t) }
                    }
                    return
                }

                // Risky actions ALWAYS pause for Enter + Touch ID
                if risk == .risky {
                    self.agent.voice = .agentStep("Confirm risky step (Touch ID): \(desc)")
                    self.pending = { [weak self] in
                        guard let self = self, t == self.token, !self.agent.stopped else { return }
                        Biometric.require(reason: desc) { ok in
                            guard ok, t == self.token, !self.agent.stopped else {
                                Journal.shared.log(heard: goal, action: act.kind.rawValue, target: desc, result: "declined")
                                return self.finish("Not confirmed. Stopped.")
                            }
                            self.runConfirmedStep(act: act, el: targetEl, cursorPt: cursorPt, bundleID: bundleID, stepTag: stepTag, desc: desc, goal: goal, n: n, t: t)
                        }
                    }
                    return
                }

                // Step-by-step mode: wait for Enter
                if self.agent.executionMode == .stepByStep {
                    self.agent.voice = .agentStep("Step \(n): \(desc) in \(appName)")
                    self.pending = { [weak self] in
                        guard let self = self, t == self.token, !self.agent.stopped else { return }
                        self.runConfirmedStep(act: act, el: targetEl, cursorPt: cursorPt, bundleID: bundleID, stepTag: stepTag, desc: desc, goal: goal, n: n, t: t)
                    }
                    return
                }

                // SkyDive Flow mode: glide, check yield, execute, advance
                self.agent.voice = .agentThinking("SkyDive \(n): \(desc)")
                let speed = Theme.speeds[min(max(self.agent.speedIndex, 0), Theme.speeds.count - 1)].factor
                let glideDelay = max(0.32, 0.45 * speed)
                DispatchQueue.main.asyncAfter(deadline: .now() + glideDelay) { [weak self] in
                    guard let self = self, t == self.token, !self.agent.stopped, !UserYieldMonitor.shared.isYielded else { return }
                    self.runConfirmedStep(act: act, el: targetEl, cursorPt: cursorPt, bundleID: bundleID, stepTag: stepTag, desc: desc, goal: goal, n: n, t: t)
                }
            }
        }
    }

    private func runConfirmedStep(act: AgentAction, el: AXUIElement?, cursorPt: CGPoint, bundleID: String,
                                  stepTag: String, desc: String, goal: String, n: Int, t: Int) {
        agent.rippleCursor(cursorPt, double: act.kind == .doubleClick)
        ActionRunner.execute(act, element: el, appBundleID: bundleID,
                             abortCheck: { UserYieldMonitor.shared.isYielded }) { [weak self] ok in
            DispatchQueue.main.async {
                guard let self = self, t == self.token, !self.agent.stopped else { return }
                guard ok else { return }
                Journal.shared.log(heard: goal, action: act.kind.rawValue, target: desc, result: "done")
                self.history.append(stepTag)
                self.agent.voice = .agentThinking("Waiting for the app…")
                let settle = self.agent.executionMode == .skydiveFlow ? 0.55 : 0.95
                DispatchQueue.main.asyncAfter(deadline: .now() + settle) {
                    self.step(goal, n + 1, t)
                }
            }
        }
    }

    // MARK: - Decide next SkyDive action
    private func decide(goal: String, app: String, windowTitle: String, items: [Item],
                        history: [String], steering: [String], screen: NSScreen?) -> AgentAction? {
        let limited = Array(items.prefix(60))
        let list = limited.enumerated().map {
            "\($0.offset + 1). [\($0.element.role.replacingOccurrences(of: "AX", with: ""))] \($0.element.label)"
        }.joined(separator: "\n")
        let steerBlock = steering.isEmpty ? "" : "\nUser steering mid-task: \(steering.joined(separator: " -> "))"
        let ctxBlock = taskContext.isEmpty ? "" : "\nTask context from chat: \(taskContext)"
        let prompt = """
        You operate a Mac app step by step like OpenAI SkyDive.
        Goal: \(goal)\(ctxBlock)\(steerBlock)
        Front app: \(app) (window: \(windowTitle.isEmpty ? "untitled" : windowTitle))
        Already done: \(history.isEmpty ? "nothing yet" : history.joined(separator: "; "))
        Visible UI elements (numbered):
        \(list)

        Reply with ONE JSON object only:
        {"done": false, "action": "click|double_click|right_click|hover|drag|scroll|type|key|wait|ask_user", "pick": <number or null>, "point": [nx, ny] or null, "to_pick": <number or null>, "to_point": [nx, ny] or null, "text": "", "dx": 0, "dy": -360, "reason": "short 3-6 word label"}
        Rules:
        - Prefer "pick" (the element number from the list) whenever possible.
        - Use "point": [nx, ny] (0..1000 normalized to screen) only if the target is an unlabeled icon/canvas spot visible in the image.
        - For "type": set "pick" (the text field) and "text".
        - For "key": set "text" like "cmd+c", "return", "esc", "tab".
        - For "scroll": negative "dy" scrolls down, positive "dy" scrolls up.
        - If the goal is achieved: {"done": true, "reason": "short summary"}.
        """

        lastError = nil
        var reply: String? = nil
        if agent.screenToCloud, CGPreflightScreenCaptureAccess(),
           let som = annotateScreenshot(items: limited, screen: screen) {
            let (t, e) = Brain.askWithImage(prompt + "\nAn annotated screenshot with numbered [id] badges is attached.", jpeg: som, json: true)
            reply = t; lastError = e
        }
        if reply == nil {
            let (t, e) = Brain.ask(prompt, json: true)
            reply = t; if lastError == nil { lastError = e }
        }
        guard let r = reply,
              let d = r.data(using: .utf8),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        return parseActionJSON(j, screen: screen)
    }

    private func parseActionJSON(_ j: [String: Any], screen: NSScreen?) -> AgentAction? {
        if (j["done"] as? Bool) == true {
            return AgentAction(kind: .done, text: (j["reason"] as? String) ?? (j["text"] as? String) ?? "")
        }
        let rawKind = (j["action"] as? String ?? "click").lowercased()
        let kind = ActionKind(rawValue: rawKind) ?? .click
        let pick = (j["pick"] as? Int) ?? Int("\(j["pick"] ?? "")")
        let toPick = (j["to_pick"] as? Int) ?? Int("\(j["to_pick"] ?? "")")
        let pt = parseNormPoint(j["point"], screen: screen)
        let toPt = parseNormPoint(j["to_point"], screen: screen)
        let text = (j["text"] as? String) ?? ""
        let dx = (j["dx"] as? Double) ?? Double("\(j["dx"] ?? 0)") ?? 0
        let dy = (j["dy"] as? Double) ?? Double("\(j["dy"] ?? 0)") ?? 0
        let reason = (j["reason"] as? String) ?? ""
        return AgentAction(kind: kind, pick: pick, point: pt, toPick: toPick, toPoint: toPt, text: text, dx: dx, dy: dy, reason: reason)
    }

    private func parseNormPoint(_ any: Any?, screen: NSScreen?) -> CGPoint? {
        guard let arr = any as? [Any], arr.count == 2, let scr = screen ?? NSScreen.active ?? NSScreen.main else { return nil }
        let nums = arr.compactMap { ($0 as? Double) ?? Double("\($0)") }
        guard nums.count == 2 else { return nil }
        let nx = max(0, min(1000, nums[0])), ny = max(0, min(1000, nums[1]))
        return ScreenCoords.fromNormalized(nx, ny, on: scr)
    }

    // MARK: - Hybrid Grounding (AX + Menus + OCR + Set-of-Marks)
    private func collect(_ app: NSRunningApplication) -> ([Item], String) {
        ocrDenied = false
        let root = AXUIElementCreateApplication(app.processIdentifier)
        var out: [Item] = []

        if let mb = AX.element(root, kAXMenuBarAttribute) {
            for c in AX.children(mb) where AX.string(c, kAXRoleAttribute) == "AXMenuBarItem" {
                let l = AX.label(c)
                if let f = AX.frame(c), !l.isEmpty, l != "Apple" {
                    out.append(Item(el: c, role: "AXMenuBarItem", label: l, frame: f))
                }
                // Only inspect open dropdown menus (when a menu bar item is selected/expanded)
                var selVal: CFTypeRef?
                let isSel = AXUIElementCopyAttributeValue(c, kAXSelectedAttribute as CFString, &selVal) == .success && (selVal as? Bool) == true
                if isSel {
                    for sub in AX.children(c) where AX.string(sub, kAXRoleAttribute) == "AXMenu" {
                        for mi in AX.children(sub) where AX.string(mi, kAXRoleAttribute) == "AXMenuItem" {
                            let ml = AX.label(mi)
                            if let mf = AX.frame(mi), !ml.isEmpty, mf.width > 4, mf.height > 4 {
                                out.append(Item(el: mi, role: "AXMenuItem", label: ml, frame: mf))
                            }
                        }
                    }
                }
            }
        }

        let win = AX.element(root, kAXFocusedWindowAttribute) ?? AX.element(root, kAXMainWindowAttribute)
        let winTitle = win.flatMap { AX.string($0, kAXTitleAttribute) } ?? ""
        guard let winEl = win else { return (out, winTitle) }

        let roles: Set<String> = [
            "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXMenuItem",
            "AXLink", "AXTab", "AXTextField", "AXSearchField", "AXTextArea", "AXComboBox",
            "AXSlider", "AXRow", "AXCell", "AXDisclosureTriangle"
        ]
        var queue = [winEl], idx = 0, seen = 0
        var found: [Item] = []
        let deadline = Date().addingTimeInterval(2.5)
        while idx < queue.count && seen < 650 && found.count < 90 && Date() < deadline {
            let el = queue[idx]; idx += 1; seen += 1
            let role = AX.string(el, kAXRoleAttribute) ?? ""
            if roles.contains(role), let f = AX.frame(el), f.width > 4, f.height > 4 {
                var l = AX.label(el)
                if l.isEmpty { l = AX.string(el, kAXPlaceholderValueAttribute) ?? "" }
                if l.isEmpty && (role == "AXRow" || role == "AXCell") { l = deepLabel(el, 3) }
                if !l.isEmpty { found.append(Item(el: el, role: role, label: l, frame: f)) }
            }
            queue.append(contentsOf: AX.children(el))
        }
        found.sort { $0.frame.minY != $1.frame.minY ? $0.frame.minY < $1.frame.minY : $0.frame.minX < $1.frame.minX }

        if found.count < 12 {
            let ocr = ocrItems(AX.frame(winEl)).filter { o in
                let mid = CGPoint(x: o.frame.midX, y: o.frame.midY)
                return !found.contains { $0.frame.insetBy(dx: -4, dy: -4).contains(mid) }
            }
            return (Array((out + found + ocr).prefix(90)), winTitle)
        }
        return (Array((out + found).prefix(90)), winTitle)
    }

    private func snapToAX(point p: CGPoint) -> Item? {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(p.x), Float(p.y), &hit) == .success,
              var el = hit else { return nil }
        for _ in 0..<4 {
            let role = AX.string(el, kAXRoleAttribute) ?? ""
            if let f = AX.frame(el), f.width > 4, f.height > 4, f.width < 280, f.height < 100 {
                let label = AX.label(el)
                if !label.isEmpty || role == "AXButton" || role == "AXTextField" {
                    return Item(el: el, role: role, label: label, frame: f)
                }
            }
            guard let parent = AX.element(el, kAXParentAttribute) else { break }
            el = parent
        }
        return nil
    }

    /// Draws numbered Set-of-Marks badges onto an in-memory screenshot (never touches disk).
    private func annotateScreenshot(items: [Item], screen: NSScreen?) -> Data? {
        guard let shot = ScreenGrab.capture(maxWidth: 1280) else { return nil }
        let cg = shot.cgImage
        let w = cg.width, h = cg.height
        guard let scr = screen ?? NSScreen.active ?? NSScreen.main else { return shot.jpeg }

        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        guard let ctx = rep.flatMap({ NSGraphicsContext(bitmapImageRep: $0) }) else { return shot.jpeg }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        let cgCtx = ctx.cgContext
        cgCtx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))

        let h0 = NSScreen.screens.first?.frame.height ?? scr.frame.height
        let scrTopQuartz = h0 - scr.frame.maxY
        let sx = CGFloat(w) / scr.frame.width
        let sy = CGFloat(h) / scr.frame.height
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .bold),
            .foregroundColor: NSColor.white
        ]

        for (idx, it) in items.enumerated() {
            let rectX = (it.frame.minX - scr.frame.minX) * sx
            let rectW = it.frame.width * sx
            let rectH = it.frame.height * sy
            let rectYTop = (it.frame.minY - scrTopQuartz) * sy
            let rectYBottom = CGFloat(h) - rectYTop - rectH
            guard rectX + rectW > 0, rectX < CGFloat(w), rectYBottom + rectH > 0, rectYBottom < CGFloat(h) else { continue }

            // Bounding box around the detected UI element
            let elemRect = CGRect(x: rectX, y: rectYBottom, width: max(4, rectW), height: max(4, rectH))
            let elemPath = NSBezierPath(roundedRect: elemRect, xRadius: 4, yRadius: 4)
            NSColor.cyan.withAlphaComponent(0.06).setFill()
            elemPath.fill()
            NSColor.cyan.withAlphaComponent(0.72).setStroke()
            elemPath.lineWidth = 1.5
            elemPath.stroke()

            // Numbered badge pinned to top-left corner of the bounding box
            let tag = "\(idx + 1)" as NSString
            let sz = tag.size(withAttributes: attrs)
            let bx = max(2, min(CGFloat(w) - sz.width - 10, rectX - 2))
            let by = max(2, min(CGFloat(h) - sz.height - 2, rectYBottom + rectH + 2))
            let box = CGRect(x: bx, y: by, width: sz.width + 8, height: sz.height + 2)
            NSColor.black.withAlphaComponent(0.84).setFill()
            NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4).fill()
            NSColor.cyan.withAlphaComponent(0.95).setStroke()
            let strokePath = NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4)
            strokePath.lineWidth = 1
            strokePath.stroke()
            tag.draw(at: CGPoint(x: box.minX + 4, y: box.minY + 1), withAttributes: attrs)
        }
        NSGraphicsContext.restoreGraphicsState()
        return rep?.representation(using: .jpeg, properties: [.compressionFactor: 0.78]) ?? shot.jpeg
    }

    private func ocrItems(_ window: CGRect?) -> [Item] {
        guard CGPreflightScreenCaptureAccess() else { CGRequestScreenCaptureAccess(); ocrDenied = true; return [] }
        guard let screen = NSScreen.active ?? NSScreen.main else { return [] }
        var cgImage: CGImage? = ScreenGrab.capture(maxWidth: nil)?.cgImage
        if cgImage == nil {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("autopilot-ocr.png").path
            let cap = Process(); cap.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture"); cap.arguments = ["-x", "-t", "png", tmp]
            cap.standardOutput = FileHandle.nullDevice; cap.standardError = FileHandle.nullDevice
            guard (try? cap.run()) != nil else { return [] }
            cap.waitUntilExit()
            defer { try? FileManager.default.removeItem(atPath: tmp) }
            cgImage = NSImage(contentsOfFile: tmp)?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        }
        guard let cg = cgImage else { return [] }
        let req = VNRecognizeTextRequest(); req.recognitionLevel = .accurate; req.usesLanguageCorrection = false
        try? VNImageRequestHandler(cgImage: cg, options: [:]).perform([req])
        let f = screen.frame
        let h0 = NSScreen.screens.first?.frame.height ?? f.height
        let scrTopQuartz = h0 - f.maxY
        var out: [Item] = []
        for o in (req.results ?? []) {
            guard let t = o.topCandidates(1).first?.string.trimmingCharacters(in: .whitespaces), t.count >= 2 else { continue }
            let b = o.boundingBox
            let r = CGRect(x: f.minX + b.minX * f.width, y: scrTopQuartz + (1 - b.maxY) * f.height, width: b.width * f.width, height: b.height * f.height)
            if let w = window, !w.insetBy(dx: -4, dy: -4).contains(CGPoint(x: r.midX, y: r.midY)) { continue }
            out.append(Item(el: nil, role: "Text", label: String(t.prefix(60)), frame: r))
        }
        out.sort { abs($0.frame.minY - $1.frame.minY) > 6 ? $0.frame.minY < $1.frame.minY : $0.frame.minX < $1.frame.minX }
        return out
    }

    private func deepLabel(_ el: AXUIElement, _ depth: Int) -> String {
        guard depth > 0 else { return "" }
        for c in AX.children(el) {
            let l = AX.label(c); if !l.isEmpty { return l }
            let d = deepLabel(c, depth - 1); if !d.isEmpty { return d }
        }
        return ""
    }

    // MARK: - External JSON Bridge Helpers (127.0.0.1:8765 / MCP)
    func captureSoMPreview(showOverlay: Bool = true, appName: String? = nil) -> [String: Any] {
        guard AX.trusted else {
            return ["ok": false, "error": "Accessibility permission not granted for Autopilot."]
        }
        guard let app = resolveTargetApp(appName, activate: appName != nil) else {
            return ["ok": false, "error": appName == nil ? "No frontmost application." : "App not running: \(appName!)"]
        }
        if let n = appName, !n.isEmpty { Thread.sleep(forTimeInterval: 0.22) }
        let (items, winTitle) = collect(app)
        let limited = Array(items.prefix(60))
        if showOverlay {
            DispatchQueue.main.async {
                AgentModel.shared.showSoMOverlay(limited, duration: 4.5)
            }
        }
        let screen = NSScreen.active ?? NSScreen.main
        let jpeg = CGPreflightScreenCaptureAccess() ? annotateScreenshot(items: limited, screen: screen) : nil
        let encoded: [[String: Any]] = limited.enumerated().map { idx, it in
            [
                "id": idx + 1,
                "role": it.role.replacingOccurrences(of: "AX", with: ""),
                "label": it.label,
                "x": Int(it.frame.midX.rounded()),
                "y": Int(it.frame.midY.rounded()),
                "w": Int(it.frame.width.rounded()),
                "h": Int(it.frame.height.rounded())
            ]
        }
        return [
            "ok": true,
            "app": app.localizedName ?? "Unknown",
            "window": winTitle,
            "count": encoded.count,
            "items": encoded,
            "screenAccess": CGPreflightScreenCaptureAccess(),
            "jpegBase64": jpeg?.base64EncodedString() ?? ""
        ]
    }

    func observeFrontApp(appName: String? = nil) -> [String: Any] {
        guard AX.trusted else {
            return ["ok": false, "error": "Accessibility permission not granted for Autopilot."]
        }
        guard let app = resolveTargetApp(appName, activate: appName != nil) else {
            return ["ok": false, "error": appName == nil ? "No frontmost application." : "App not running: \(appName!)"]
        }
        if let n = appName, !n.isEmpty { Thread.sleep(forTimeInterval: 0.22) }
        let (items, winTitle) = collect(app)
        let encoded: [[String: Any]] = items.enumerated().map { idx, it in
            [
                "id": idx + 1,
                "role": it.role.replacingOccurrences(of: "AX", with: ""),
                "label": it.label,
                "x": Int(it.frame.midX.rounded()),
                "y": Int(it.frame.midY.rounded()),
                "w": Int(it.frame.width.rounded()),
                "h": Int(it.frame.height.rounded())
            ]
        }
        return [
            "ok": true,
            "app": app.localizedName ?? "Unknown",
            "bundleId": app.bundleIdentifier ?? "",
            "window": winTitle,
            "count": encoded.count,
            "items": encoded
        ]
    }

    func annotateTarget(_ dict: [String: Any]) -> [String: Any] {
        guard AX.trusted else {
            return ["ok": false, "error": "Accessibility permission not granted for Autopilot."]
        }
        let appName = dict["app"] as? String
        let app = resolveTargetApp(appName, activate: appName != nil)
        if let n = appName, !n.isEmpty { Thread.sleep(forTimeInterval: 0.2) }

        let pick = (dict["pick"] as? Int) ?? Int("\(dict["pick"] ?? "")")
        var rect: CGRect? = nil
        var targetLabel = ""

        if let pickId = pick, let app = app {
            let (items, _) = collect(app)
            if items.indices.contains(pickId - 1) {
                let it = items[pickId - 1]
                rect = it.frame
                targetLabel = it.label
            }
        }
        if rect == nil,
           let x = (dict["x"] as? Double) ?? Double("\(dict["x"] ?? "")"),
           let y = (dict["y"] as? Double) ?? Double("\(dict["y"] ?? "")") {
            let w = (dict["w"] as? Double) ?? Double("\(dict["w"] ?? "")") ?? 44
            let h = (dict["h"] as? Double) ?? Double("\(dict["h"] ?? "")") ?? 28
            rect = CGRect(x: x - w / 2, y: y - h / 2, width: w, height: h)
        }
        guard let finalRect = rect else {
            return ["ok": false, "error": "Provide a valid pick ID or (x, y) coordinates."]
        }
        let caption = ((dict["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? (targetLabel.isEmpty ? "Look here" : targetLabel)
        let secs = (dict["seconds"] as? Double) ?? Double("\(dict["seconds"] ?? "")") ?? 6.0

        DispatchQueue.main.async {
            AgentModel.shared.showCallout(targetGlobalRect: finalRect, text: caption, seconds: secs)
        }
        return [
            "ok": true,
            "app": app?.localizedName ?? "",
            "target": targetLabel,
            "text": caption,
            "x": Int(finalRect.midX.rounded()),
            "y": Int(finalRect.midY.rounded()),
            "seconds": secs
        ]
    }

    func runExternalTask(_ dict: [String: Any], completion: @escaping ([String: Any]) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { completion(["ok": false, "error": "deallocated"]); return }
            guard !self.agent.stopped else { completion(["ok": false, "status": "stopped", "error": "Autopilot is stopped."]); return }
            guard AX.trusted else {
                AX.askPermission()
                completion(["ok": false, "status": "permission_needed", "error": "Allow Accessibility for Autopilot first."])
                return
            }
            let goal = (dict["goal"] as? String ?? dict["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !goal.isEmpty else { completion(["ok": false, "error": "Missing goal"]); return }
            let ctx = (dict["context"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let appName = (dict["app"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let requestedSteps = (dict["max_steps"] as? Int) ?? Int("\(dict["max_steps"] ?? "")") ?? 12

            self.resolveTaskCallback(status: "cancelled", appName: "", message: "Replaced by a new task.")
            self.token += 1
            self.history = []
            self.steeringNotes = []
            self.currentGoal = goal
            self.taskContext = ctx
            self.taskMaxSteps = max(1, min(self.maxSteps, requestedSteps))
            self.taskDoneCallback = completion
            self.pending = nil
            self.isActive = true

            func beginLoop(with targetApp: NSRunningApplication?) {
                self.pinnedApp = targetApp
                targetApp?.activate(options: [.activateIgnoringOtherApps])
                if self.agent.executionMode == .skydiveFlow {
                    UserYieldMonitor.shared.start { [weak self] in self?.pauseOnYield() }
                }
                let delay = targetApp != nil ? 0.25 : 0.05
                let tok = self.token
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    self.step(goal, 1, tok)
                }
            }

            if let name = appName, !name.isEmpty {
                if let running = self.resolveTargetApp(name, activate: true) {
                    beginLoop(with: running)
                    return
                }
                let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/open"); p.arguments = ["-a", name]
                try? p.run()
                let startedAt = Date()
                func waitApp() {
                    guard !self.agent.stopped, self.taskDoneCallback != nil else { return }
                    if let found = self.resolveTargetApp(name, activate: true) {
                        beginLoop(with: found)
                    } else if Date().timeIntervalSince(startedAt) >= 4.5 {
                        self.finish("Could not launch or find app “\(name)”.", status: "error", appName: name)
                    } else {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { waitApp() }
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { waitApp() }
                return
            }

            beginLoop(with: self.frontApp())
        }
    }

    func executeExternalAction(_ dict: [String: Any], completion: @escaping ([String: Any]) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { completion(["ok": false, "error": "deallocated"]); return }
            guard !self.agent.stopped else { completion(["ok": false, "error": "Autopilot is stopped."]); return }

            let rawAction = (dict["action"] as? String ?? "click").lowercased()
            let kind = ActionKind(rawValue: rawAction) ?? .click
            let pick = (dict["pick"] as? Int) ?? Int("\(dict["pick"] ?? "")")
            let x = (dict["x"] as? Double) ?? Double("\(dict["x"] ?? "")")
            let y = (dict["y"] as? Double) ?? Double("\(dict["y"] ?? "")")
            let toX = (dict["to_x"] as? Double) ?? Double("\(dict["to_x"] ?? "")")
            let toY = (dict["to_y"] as? Double) ?? Double("\(dict["to_y"] ?? "")")
            let text = (dict["text"] as? String) ?? ""
            let dx = (dict["dx"] as? Double) ?? Double("\(dict["dx"] ?? 0)") ?? 0
            let dy = (dict["dy"] as? Double) ?? Double("\(dict["dy"] ?? 0)") ?? 0
            let reason = (dict["reason"] as? String) ?? ""

            var act = AgentAction(
                kind: kind,
                pick: pick,
                point: (x != nil && y != nil) ? CGPoint(x: x!, y: y!) : nil,
                toPick: nil,
                toPoint: (toX != nil && toY != nil) ? CGPoint(x: toX!, y: toY!) : nil,
                text: text,
                dx: dx,
                dy: dy,
                reason: reason
            )

            let appName = dict["app"] as? String
            let app = self.resolveTargetApp(appName, activate: appName != nil)
            if let n = appName, !n.isEmpty { Thread.sleep(forTimeInterval: 0.2) }
            let bundleID = app?.bundleIdentifier ?? ""
            var targetEl: AXUIElement? = nil
            var targetRole = ""
            var targetLabel = ""
            var winTitle = ""

            if let pickId = pick, let app = app {
                let (items, wt) = self.collect(app)
                winTitle = wt
                if items.indices.contains(pickId - 1) {
                    let it = items[pickId - 1]
                    targetEl = it.el; targetRole = it.role; targetLabel = it.label
                    act.point = CGPoint(x: it.frame.midX, y: it.frame.midY)
                }
            } else if let pt = act.point, let snapped = self.snapToAX(point: pt) {
                targetEl = snapped.el; targetRole = snapped.role; targetLabel = snapped.label
            }

            let risk = Guard.classifyAction(act, targetRole: targetRole, targetLabel: targetLabel, windowTitle: winTitle)
            if risk == .never {
                completion(["ok": false, "blocked": true, "error": "Blocked by safety guard: \(act.summary)"])
                return
            }

            let cursorPt = act.point ?? CGPoint(x: 500, y: 340)
            self.agent.pointCursor(cursorPt)
            let desc = targetLabel.isEmpty ? act.summary : "\(act.summary) “\(targetLabel)”"

            if self.agent.executionMode == .dryRun {
                self.agent.rippleCursor(cursorPt)
                self.agent.status = "Dry-run: \(desc)"
                completion(["ok": true, "dryRun": true, "would": desc, "risk": risk.rawValue])
                return
            }

            let performNow: () -> Void = { [weak self] in
                guard let self = self, !self.agent.stopped else {
                    completion(["ok": false, "error": "Stopped before execution."])
                    return
                }
                self.agent.rippleCursor(cursorPt, double: act.kind == .doubleClick)
                ActionRunner.execute(act, element: targetEl, appBundleID: bundleID, abortCheck: { false }) { ok in
                    Journal.shared.log(heard: "MCP/Bridge", action: act.kind.rawValue, target: desc, result: ok ? "done" : "failed")
                    completion(["ok": ok, "executed": ok, "action": act.kind.rawValue, "target": desc])
                }
            }

            if risk == .risky {
                self.agent.voice = .agentStep("MCP risky step (Touch ID): \(desc)")
                self.pending = {
                    Biometric.require(reason: desc) { ok in
                        self.agent.voice = .idle
                        if ok { performNow() } else { completion(["ok": false, "declined": true, "error": "Touch ID declined."]) }
                    }
                }
                return
            }

            if self.agent.executionMode == .stepByStep {
                self.agent.voice = .agentStep("MCP step: \(desc)")
                self.pending = {
                    self.agent.voice = .idle
                    performNow()
                }
                return
            }

            // SkyDive Flow
            self.agent.status = "MCP: \(desc)"
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { performNow() }
        }
    }
}
