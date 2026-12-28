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
    private var goalID = 0                       // changes on Stop and new goals only (not steer / pause)
    private var loopCancel = CancelToken()       // replaced with `token`: aborts model calls and Safari JS
    private var actGate = CancelToken()          // Stop and new goals cancel queued bridge actions
    /// A step waiting for the user; `plate` is what it showed, `voiceOK` only for the resume after a mouse pause.
    private var pending: (run: () -> Void, drop: () -> Void, plate: String, voiceOK: Bool)?
    private var promptSeq = 0
    private var prompt: (seq: Int, isLoop: Bool)?   // our Touch ID sheet, while it is up or about to be
    private var awaitingApp = false
    private var history: [String] = []           // real step tags (repeat check, bridge reply)
    private var sentHistory: [(plain: String, redacted: String)] = []   // what the brain is told
    private var steeringNotes: [String] = []
    private var currentGoal = ""
    private var taskContext = ""
    private var pinnedApp: NSRunningApplication?
    private var taskMaxSteps = 20
    private var taskDoneCallback: (([String: Any]) -> Void)?
    private let maxSteps = 20
    private let collectLock = NSLock()

    private(set) var isActive = false
    private var startedByBridge = false          // only such a task may be steered over the socket

    struct Item {
        let el: AXUIElement?
        let role: String
        let label: String
        let frame: CGRect
        let dom: SafariBridge.DOMItem?
        let isFileTrigger: Bool
        /// The label is what is on screen (a value, OCR text, a data row), not the name of a control.
        let fromContent: Bool

        init(el: AXUIElement?, role: String, label: String, frame: CGRect, dom: SafariBridge.DOMItem? = nil,
             isFileTrigger: Bool = false, fromContent: Bool = false) {
            self.el = el
            self.role = role
            self.label = label
            self.frame = frame
            self.dom = dom
            self.isFileTrigger = isFileTrigger
            self.fromContent = fromContent
        }
    }

    // MARK: - Cancellation, pending step, Touch ID prompt
    private func bumpToken() {
        token += 1
        loopCancel.cancel()
        loopCancel = CancelToken()
    }

    /// Stop or a new goal: nothing queued for the old one may still run.
    private func supersede() {
        goalID += 1
        awaitingApp = false
        dropPending()
        dismissPrompt()
        actGate.cancel()
        actGate = CancelToken()
        bumpToken()
    }

    /// `onDrop` runs if the step is replaced or cleared instead of confirmed.
    private func setPending(_ run: @escaping () -> Void, voiceOK: Bool = false, onDrop: @escaping () -> Void = {}) {
        dropPending()
        var plate = ""
        if case .agentStep(let text) = agent.voice { plate = text }
        pending = (run, onDrop, plate, voiceOK)
    }

    private func dropPending() {
        let p = pending
        pending = nil
        p?.drop()
    }

    /// What the plate of a step still waiting for Enter showed.
    var pendingPlate: String? { pending.flatMap { $0.plate.isEmpty ? nil : $0.plate } }

    /// A message or a recording that ends must not take a waiting step's plate (and its Enter key) with it.
    static func settled(_ voice: VoiceState, pendingPlate: String?) -> VoiceState {
        guard voice == .idle, let plate = pendingPlate else { return voice }
        return .agentStep(plate)
    }

    /// A Touch ID sheet is up or about to be: a second one must wait, never replace it.
    var isTouchIDBusy: Bool { prompt != nil || Biometric.isPrompting }

    private func beginPrompt(isLoop: Bool) -> Int {
        promptSeq += 1
        prompt = (promptSeq, isLoop)
        return promptSeq
    }

    /// False for a stale prompt, which must not touch the newer prompt's UI.
    @discardableResult
    private func endPrompt(_ seq: Int) -> Bool {
        guard prompt?.seq == seq else { return false }
        prompt = nil
        agent.touchIDPromptActive = false
        agent.touchIDGraceChoice = 0
        agent.clearCallout()
        return true
    }

    private func dismissPrompt(loopOnly: Bool = false) {
        guard let p = prompt, !loopOnly || p.isLoop else { return }
        endPrompt(p.seq)
        Biometric.cancelActive()
    }

    private func record(_ tag: String, kind: ActionKind, isContent: Bool, unverified: Bool = false, partial: Bool = false) {
        let note = partial ? " (interrupted, partly typed; clear the field before retyping)"
            : (unverified ? " (sent, no visible change; check before repeating)" : "")
        history.append(tag)
        sentHistory.append((tag + note, (isContent ? "\(kind.rawValue):(hidden)" : tag) + note))
    }

    private func canUseSafariJS(for app: NSRunningApplication?) -> Bool {
        guard let app = app, SafariBridge.isSafari(app) else { return false }
        return !SafariBridge.shared.hasNativeSheetOrMinimized(
            safariPID: app.processIdentifier,
            preferredWindowID: ScopeLock.shared.current?.windowID
        ).hasSheet
    }

    /// Bridge "goal": runs on the app the access gate approved, not on whatever is in front. Returns an error text.
    func startBridgeGoal(_ goal: String, appName: String?) -> String? {
        guard !agent.stopped else { return "Autopilot is stopped." }
        guard AX.trusted else {
            AX.askPermission()
            return "Allow Accessibility for Autopilot first."
        }
        var target: NSRunningApplication?
        if appName != nil || ScopeLock.shared.isLocked {
            guard let app = resolveTargetApp(appName) else { return "The approved app is not available." }
            target = app
        }
        start(goal: goal, app: target, fromBridge: true)
        return nil
    }

    /// Bridge "steer": false when there is no running task that the bridge started.
    func steerBridgeTask(_ note: String) -> Bool {
        guard isActive, startedByBridge, !agent.stopped else { return false }
        steer(note)
        return true
    }

    func start(goal: String, app: NSRunningApplication? = nil, fromBridge: Bool = false) {
        guard AX.trusted else {
            AX.askPermission()
            return VoiceController.shared.say("Allow Accessibility for Autopilot (System Settings > Privacy & Security), then ask again.", seconds: 7)
        }
        resolveTaskCallback(status: "cancelled", appName: "", message: "Replaced by a new goal.")
        SafariBridge.shared.clearPin()
        supersede()
        history = []
        sentHistory = []
        steeringNotes = []
        taskContext = ""
        pinnedApp = app
        startedByBridge = fromBridge
        taskMaxSteps = maxSteps
        currentGoal = goal
        isActive = true
        if agent.executionMode == .skydiveFlow {
            UserYieldMonitor.shared.start { [weak self] in self?.pauseOnYield() }
        }
        step(goal, 1, token)
    }

    func cancel() {
        resolveTaskCallback(status: "stopped", appName: pinnedApp?.localizedName ?? "", message: "Stopped by user.")
        SafariBridge.shared.clearPin()
        UserYieldMonitor.shared.pausedForBackgroundSafari = false
        supersede()
        isActive = false
        taskContext = ""
        pinnedApp = nil
        UserYieldMonitor.shared.stop()
        Biometric.cancelActive()
    }

    /// Enter pressed: confirm proposed step (or resume after yield).
    func confirm() {
        UserYieldMonitor.shared.clearYield()
        let p = pending
        pending = nil
        p?.run()
    }

    /// "continue" by voice only resumes after a mouse pause: running a proposed step takes ⏎ or a click.
    func confirmByVoice() {
        guard let p = pending, !p.voiceOK else { return confirm() }
        agent.voice = .agentStep(p.plate)
        agent.status = "Press ⏎ to run this step (not by voice)."
    }

    /// Live voice/text steering while the loop is running.
    func steer(_ note: String) {
        guard isActive, !agent.stopped else { return }
        steeringNotes.append(note)
        if awaitingApp { return }   // the first step has not started yet and will see the note
        dropPending()
        dismissPrompt(loopOnly: true)
        UserYieldMonitor.shared.clearYield()
        bumpToken()
        let t = token
        agent.voice = .agentThinking("Steering: \(note)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self = self, t == self.token, !self.agent.stopped else { return }
            self.step(self.currentGoal, self.history.count + 1, t)
        }
    }

    private func pauseOnYield() {
        // Touching the sensor or picking a grace pill moves the mouse: nothing runs without Touch ID anyway.
        guard isActive, agent.executionMode == .skydiveFlow, !agent.stopped, prompt?.isLoop != true else {
            return UserYieldMonitor.shared.clearYield()
        }
        // A step already waiting for Enter runs nothing by itself: moving to its button must not replace it.
        guard pending == nil else { return UserYieldMonitor.shared.clearYield() }
        bumpToken()
        let t = token
        let resumeGoal = currentGoal
        agent.voice = .agentStep("Paused (you moved the mouse) · ⏎ Resume")
        setPending({ [weak self] in
            guard let self = self, t == self.token, !self.agent.stopped else { return }
            UserYieldMonitor.shared.clearYield()
            self.step(resumeGoal, self.history.count + 1, t)
        }, voiceOK: true)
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
        SafariBridge.shared.clearPin()
        UserYieldMonitor.shared.pausedForBackgroundSafari = false
        dropPending()
        dismissPrompt(loopOnly: true)
        bumpToken()
        isActive = false
        taskContext = ""
        pinnedApp = nil
        UserYieldMonitor.shared.stop()
        agent.cursorVisible = false
        VoiceController.shared.say(message, seconds: 5)
    }

    /// nil = the app did not answer in time; callers must treat that as blocked or risky.
    func hasOpenSheetDialog(for pid: pid_t?) -> Bool? {
        guard let pid = pid else { return false }
        let appAX = AXUIElementCreateApplication(pid)
        var focusedWinRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appAX, kAXFocusedWindowAttribute as CFString, &focusedWinRef) == .cannotComplete { return nil }
        let focusedWinEl = focusedWinRef.map { $0 as! AXUIElement }
        var sheetsRef: CFTypeRef?
        if let fw = focusedWinEl,
           AXUIElementCopyAttributeValue(fw, "AXSheets" as CFString, &sheetsRef) == .cannotComplete { return nil }
        return ((sheetsRef as? [AXUIElement])?.isEmpty == false)
            || (focusedWinEl.flatMap { AX.string($0, kAXRoleAttribute) } == "AXSheet")
            || (focusedWinEl.flatMap { AX.string($0, kAXSubroleAttribute) } == "AXDialog")
    }

    private func frontApp(goalHint: String = "") -> NSRunningApplication? {
        if let s = ScopeLock.shared.current {
            return ScopeLock.shared.isTargetAlive(s) ? NSRunningApplication(processIdentifier: s.pid) : nil
        }
        return FrontApp.visibleOrFrontmost(goalHint: goalHint.isEmpty ? currentGoal : goalHint)
    }

    private func resolveTargetApp(_ nameOrEmpty: String?, activate: Bool = false) -> NSRunningApplication? {
        if let s = ScopeLock.shared.current {
            guard ScopeLock.shared.matchesLockedApp(nameOrEmpty, scope: s),
                  ScopeLock.shared.isTargetAlive(s),
                  let app = NSRunningApplication(processIdentifier: s.pid) else { return nil }
            if activate {
                app.activate(options: [.activateIgnoringOtherApps])
                if s.mode == .window {
                    let root = AXUIElementCreateApplication(s.pid)
                    if let axWin = ScopeLock.shared.matchingAXWindow(in: root, scope: s) {
                        _ = AXUIElementPerformAction(axWin, kAXRaiseAction as CFString)
                    }
                }
            }
            return app
        }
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
        if let s = ScopeLock.shared.current, !ScopeLock.shared.isTargetAlive(s) {
            return finish("Blocked: locked target “\(s.shortTitle)” is closed or off-screen.", status: "blocked", appName: s.appName)
        }
        guard n <= taskMaxSteps else { return finish("Stopped after \(taskMaxSteps) steps.", status: "max_steps") }
        // Never carry on in another app when the task's own app is gone.
        if pinnedApp?.isTerminated == true { return finish("The target app was closed.", status: "error") }
        guard let app = (pinnedApp?.isTerminated == false ? pinnedApp : nil) ?? frontApp(goalHint: goal) else {
            return finish("No app in front to work with.", status: "error")
        }
        let useSafariJS = canUseSafariJS(for: app)
        UserYieldMonitor.shared.pausedForBackgroundSafari = useSafariJS
        let needActivate = !useSafariJS && (NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier) && !UserYieldMonitor.shared.isYielded
        if needActivate {
            app.activate(options: [.activateIgnoringOtherApps])
        }
        let appName = app.localizedName ?? "the app"
        let bundleID = app.bundleIdentifier ?? ""
        let screen = NSScreen.active ?? NSScreen.main

        let cloudNote = Brain.isCloud ? "  ☁︎ \(Brain.cloudName)" + (agent.screenToCloud ? "" : " · screen text hidden") : ""
        agent.voice = .agentThinking("Step \(n): looking at \(appName)…" + cloudNote)
        let hist = history
        let sent = sentHistory
        let steers = steeringNotes
        let cancel = loopCancel

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            if needActivate { Thread.sleep(forTimeInterval: 0.15) }
            let (items, winTitle) = self.collect(app)
            let (action, brainError) = items.isEmpty || cancel.isCancelled ? (nil, nil)
                : self.decide(goal: goal, app: appName, windowTitle: winTitle, items: items, history: sent, steering: steers, screen: screen, cancel: cancel)

            DispatchQueue.main.async { [weak self] in
                guard let self = self, t == self.token, !self.agent.stopped else { return }
                if items.isEmpty {
                    return self.finish(!CGPreflightScreenCaptureAccess()
                        ? "Allow Screen Recording for Autopilot (System Settings > Privacy & Security) so I can read text on screen, then ask again."
                        : "I could not read buttons or text in \(appName).")
                }
                guard var act = action else {
                    return self.finish(brainError ?? "The model did not answer (is \(Brain.cloudName) ready?).")
                }
                if act.kind == .done { return self.finish("Done ✓ \(act.text.isEmpty ? goal : act.text)", status: "done", appName: appName) }
                if act.kind == .askUser { return self.finish(act.text.isEmpty ? "Need your input to continue." : act.text, status: "needs_user", appName: appName) }

                // A pick that is not in the list the model was shown must not fall through to something else.
                let listed = min(items.count, 60)
                if [ActionKind.click, .doubleClick, .rightClick, .hover, .drag, .type].contains(act.kind),
                   [act.pick, act.toPick].contains(where: { $0.map { $0 < 1 || $0 > listed } ?? false }) {
                    return self.finish("The model picked an element that is not in the list. Stopped.", status: "error", appName: appName)
                }

                // Resolve target element & point
                var targetEl: AXUIElement? = nil
                var targetRole = ""
                var targetLabel = ""
                var labelIsContent = false
                var guardWindow = winTitle
                var matchedDOMItem: SafariBridge.DOMItem? = nil
                if let pIdx = act.pick, items.indices.contains(pIdx - 1) {
                    let it = items[pIdx - 1]
                    targetEl = it.el
                    targetRole = it.role
                    targetLabel = it.label
                    labelIsContent = it.fromContent
                    act.point = CGPoint(x: it.frame.midX, y: it.frame.midY)
                    matchedDOMItem = it.dom
                } else if let rawPt = act.point {
                    if useSafariJS, let domHit = SafariBridge.shared.cachedItem(matchingPoint: rawPt) {
                        matchedDOMItem = domHit
                        targetRole = domHit.axRole
                        targetLabel = domHit.label
                        labelIsContent = domHit.fromValue || Self.isPageText(nil, role: domHit.axRole, label: domHit.label)
                        act.point = CGPoint(x: domHit.frame.midX, y: domHit.frame.midY)
                    } else if let snapped = self.snapToAX(point: rawPt, pid: app.processIdentifier) {
                        let it = snapped.item
                        targetEl = it.el
                        targetRole = it.role
                        targetLabel = it.label
                        labelIsContent = it.fromContent
                        if !snapped.window.isEmpty { guardWindow = snapped.window }
                        // Center only small controls: the middle of a large one can be covered by something else.
                        if it.frame.width < 280 && it.frame.height < 100 {
                            act.point = CGPoint(x: it.frame.midX, y: it.frame.midY)
                        }
                    }
                }
                var dropLabel = ""
                if let tpIdx = act.toPick, items.indices.contains(tpIdx - 1) {
                    let it2 = items[tpIdx - 1]
                    act.toPoint = CGPoint(x: it2.frame.midX, y: it2.frame.midY)
                    dropLabel = it2.label
                } else if act.kind == .drag, let to = act.toPoint {
                    dropLabel = self.snapToAX(point: to, pid: app.processIdentifier)?.item.label ?? ""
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

                let scopeCheck: (ok: Bool, reason: String)
                if useSafariJS && act.kind != .drag {
                    scopeCheck = act.point.map { ScopeLock.shared.validateInAppBounds($0, targetAppPID: app.processIdentifier) }
                        ?? ScopeLock.shared.validateAction(act, targetAppPID: app.processIdentifier)
                } else {
                    scopeCheck = ScopeLock.shared.validateAction(act, targetAppPID: app.processIdentifier)
                }
                if !scopeCheck.ok {
                    Journal.shared.log(heard: goal, action: act.kind.rawValue, target: act.summary, result: "scope_blocked")
                    return self.finish("Blocked by Scope Lock: \(scopeCheck.reason)", status: "blocked", appName: appName)
                }

                if (act.kind == .click || act.kind == .doubleClick || act.kind == .type),
                   targetEl != nil, !ActionRunner.isElementEnabled(targetEl) {
                    return self.finish("Target control “\(targetLabel)” is disabled (grayed out) or not responding.", status: "blocked", appName: appName)
                }

                guard let hasSheetDialog = self.hasOpenSheetDialog(for: app.processIdentifier) else {
                    return self.finish("Blocked: \(appName) is not responding.", status: "blocked", appName: appName)
                }

                let focusedRole = Guard.inputFocusRole(act, pid: app.processIdentifier, targetLabel: targetLabel)
                let focused = self.focusedTarget(of: act, pid: app.processIdentifier)
                let guardLabel = [targetLabel, dropLabel, focused?.label ?? ""].filter { !$0.isEmpty }.joined(separator: " ")
                let guardRole = targetRole.isEmpty ? (focused?.role ?? "") : targetRole
                let controlNames = [Guard.controlName(targetLabel, role: targetRole, isContent: labelIsContent),
                                    focused.flatMap { Guard.controlName($0.label, role: $0.role, isContent: $0.isContent) }].compactMap { $0 }
                let risk = Guard.classifyAction(act, targetRole: guardRole, targetLabel: guardLabel, windowTitle: guardWindow, appBundleID: bundleID, appName: appName, isInsideFileDialog: hasSheetDialog, focusedRole: focusedRole, controlNames: controlNames)
                if risk == .never {
                    Journal.shared.log(heard: goal, action: act.kind.rawValue, target: act.summary, result: "blocked")
                    return self.finish("Blocked for safety: \(act.summary)")
                }

                let desc = targetLabel.isEmpty ? act.summary : "\(act.summary) “\(targetLabel)”"
                if !useSafariJS || ScopeLock.shared.validatePoint(cursorPt).ok {
                    self.agent.pointCursor(cursorPt)
                }

                // Dry-run mode: never clicks/types
                if self.agent.executionMode == .dryRun {
                    if self.taskDoneCallback != nil {
                        if !useSafariJS || ScopeLock.shared.validatePoint(cursorPt).ok { self.agent.rippleCursor(cursorPt) }
                        return self.finish("Dry-run: would \(desc). Switch Mode to Step-by-step or SkyDive Flow to execute.", status: "dry_run", appName: appName)
                    }
                    self.agent.voice = .agentStep("Dry-run \(n): would \(desc)")
                    self.setPending { [weak self] in
                        guard let self = self, t == self.token, !self.agent.stopped else { return }
                        if !useSafariJS || ScopeLock.shared.validatePoint(cursorPt).ok { self.agent.rippleCursor(cursorPt) }
                        self.record(stepTag, kind: act.kind, isContent: labelIsContent)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { self.step(goal, n + 1, t) }
                    }
                    return
                }

                // Risky actions: highlight target for 0.6s, then prompt strict Touch ID directly (or use active publishing grace)
                if risk == .risky {
                    let graceEligible = Guard.canUsePublishingGrace(act, targetLabel: guardLabel, windowTitle: guardWindow, appBundleID: bundleID, isInsideFileDialog: hasSheetDialog, focusedRole: focusedRole, targetRole: guardRole)
                    if graceEligible && Biometric.isGraceActive(forPID: app.processIdentifier) {
                        let highlightRect = targetEl.flatMap { AX.frame($0) } ?? CGRect(x: cursorPt.x - 24, y: cursorPt.y - 16, width: 48, height: 32)
                        let graceLabel = Biometric.formattedGrace(Biometric.remainingGraceSeconds)
                        if !useSafariJS || ScopeLock.shared.validatePoint(cursorPt).ok {
                            self.agent.showCallout(targetGlobalRect: highlightRect, text: "Touch ID grace (\(graceLabel)): \(desc)", seconds: 0.7)
                        }
                        self.agent.voice = .agentThinking("Touch ID grace: \(desc)")
                        self.agent.status = "Touch ID grace (\(graceLabel)): \(desc)"
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                            guard let self = self, t == self.token, !self.agent.stopped else { return }
                            self.agent.clearCallout()
                            self.runConfirmedStep(act: act, el: targetEl, domItem: matchedDOMItem, safariPID: useSafariJS ? app.processIdentifier : nil, cursorPt: cursorPt, bundleID: bundleID, stepTag: stepTag, isContent: labelIsContent, desc: desc, goal: goal, n: n, t: t)
                        }
                        return
                    }
                    guard !self.isTouchIDBusy else {
                        return self.finish("Another Touch ID prompt is open. Stopped.", status: "blocked", appName: appName)
                    }
                    self.agent.voice = .agentThinking("Critical step — Touch ID: \(desc)")
                    self.agent.status = "Critical step — Touch ID: \(desc)"
                    let highlightRect = targetEl.flatMap { AX.frame($0) } ?? CGRect(x: cursorPt.x - 24, y: cursorPt.y - 16, width: 48, height: 32)
                    if !useSafariJS || ScopeLock.shared.validatePoint(cursorPt).ok {
                        self.agent.showCallout(targetGlobalRect: highlightRect, text: "Touch ID: \(desc)", seconds: 4.0)
                    }
                    self.agent.touchIDGraceChoice = 0
                    self.agent.touchIDPromptActive = graceEligible
                    let seq = self.beginPrompt(isLoop: true)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                        guard let self = self, t == self.token, !self.agent.stopped else { return }
                        Biometric.require(
                            reason: "confirm critical step: \(desc)",
                            forPID: graceEligible ? app.processIdentifier : nil,
                            graceSeconds: { [weak self] in self?.agent.touchIDGraceChoice ?? 0 }
                        ) { ok in
                            let chosenGrace = self.agent.touchIDGraceChoice
                            self.endPrompt(seq)
                            // A sheet from a replaced, steered or stopped step answers late: ignore it.
                            guard t == self.token, !self.agent.stopped else { return }
                            guard ok else {
                                Journal.shared.log(heard: goal, action: act.kind.rawValue, target: desc, result: "declined")
                                return self.finish("Touch ID not confirmed. Stopped.")
                            }
                            if chosenGrace > 0 && graceEligible {
                                self.agent.startGraceCountdown()
                            }
                            self.runConfirmedStep(act: act, el: targetEl, domItem: matchedDOMItem, safariPID: useSafariJS ? app.processIdentifier : nil, cursorPt: cursorPt, bundleID: bundleID, stepTag: stepTag, isContent: labelIsContent, desc: desc, goal: goal, n: n, t: t)
                        }
                    }
                    return
                }

                // Step-by-step mode, or a SkyDive step that can send / run / submit: wait for Enter
                if self.agent.executionMode == .stepByStep || Guard.canSubmit(act, focusedRole: focusedRole, targetRole: guardRole) {
                    self.agent.voice = .agentStep("Step \(n): \(desc) in \(appName)")
                    self.setPending { [weak self] in
                        guard let self = self, t == self.token, !self.agent.stopped else { return }
                        self.runConfirmedStep(act: act, el: targetEl, domItem: matchedDOMItem, safariPID: useSafariJS ? app.processIdentifier : nil, cursorPt: cursorPt, bundleID: bundleID, stepTag: stepTag, isContent: labelIsContent, desc: desc, goal: goal, n: n, t: t)
                    }
                    return
                }

                // SkyDive Flow mode: glide, check yield, execute, advance
                self.agent.voice = .agentThinking("SkyDive \(n): \(desc)")
                let speed = Theme.speeds[min(max(self.agent.speedIndex, 0), Theme.speeds.count - 1)].factor
                let glideDelay = max(0.32, 0.45 * speed)
                DispatchQueue.main.asyncAfter(deadline: .now() + glideDelay) { [weak self] in
                    guard let self = self, t == self.token, !self.agent.stopped, !UserYieldMonitor.shared.isYielded else { return }
                    self.runConfirmedStep(act: act, el: targetEl, domItem: matchedDOMItem, safariPID: useSafariJS ? app.processIdentifier : nil, cursorPt: cursorPt, bundleID: bundleID, stepTag: stepTag, isContent: labelIsContent, desc: desc, goal: goal, n: n, t: t)
                }
            }
        }
    }

    private func runConfirmedStep(act: AgentAction, el: AXUIElement?, domItem: SafariBridge.DOMItem?, safariPID: pid_t?,
                                  cursorPt: CGPoint, bundleID: String, stepTag: String, isContent: Bool, desc: String, goal: String, n: Int, t: Int) {
        // The mode may have been switched to Dry-run while this step waited for Enter or Touch ID.
        guard agent.executionMode != .dryRun else { return finish("Dry-run: would \(desc).", status: "dry_run") }
        if safariPID == nil || ScopeLock.shared.validatePoint(cursorPt).ok {
            agent.rippleCursor(cursorPt, double: act.kind == .doubleClick)
        }
        let goalAtStart = goalID
        let cancel = loopCancel
        let abort = { cancel.isCancelled || UserYieldMonitor.shared.isYielded }
        var typedSome = false
        let textPosted = { typedSome = true }
        let finishStep: (Bool, Bool) -> Void = { [weak self] ok, verified in
            DispatchQueue.main.async {
                guard let self = self else { return }
                // An action that already happened stays in this goal's history, even if the loop paused meanwhile.
                if ok {
                    Journal.shared.log(heard: goal, action: act.kind.rawValue, target: desc, result: verified ? "done" : "unverified")
                    if goalAtStart == self.goalID { self.record(stepTag, kind: act.kind, isContent: isContent, unverified: !verified) }
                } else if typedSome && goalAtStart == self.goalID {
                    // Part of the text is in the field: the brain must know before it types again.
                    Journal.shared.log(heard: goal, action: act.kind.rawValue, target: desc, result: "partial")
                    self.record(stepTag, kind: act.kind, isContent: isContent, partial: true)
                }
                guard t == self.token, !self.agent.stopped else { return }
                guard ok else {
                    // A mouse yield sets up its own Resume; anything else must end the loop, not leave it hanging.
                    if !UserYieldMonitor.shared.isYielded {
                        Journal.shared.log(heard: goal, action: act.kind.rawValue, target: desc, result: "failed")
                        self.finish("Could not perform: \(desc)", status: "error")
                    }
                    return
                }
                self.agent.voice = .agentThinking(verified ? "Waiting for the app…" : "Click sent, not confirmed. Looking again…")
                let settle = self.agent.executionMode == .skydiveFlow ? 0.55 : 0.95
                DispatchQueue.main.asyncAfter(deadline: .now() + settle) {
                    self.step(goal, n + 1, t)
                }
            }
        }
        if let spid = safariPID, act.kind != .drag {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let res = SafariBridge.shared.executeAction(act, domItem: domItem, safariPID: spid, enforceTaskPin: true,
                                                            isCancelled: { cancel.isCancelled })
                DispatchQueue.main.async {
                    if res.ok { return finishStep(true, res.error == nil) }
                    // Cancelled: no fallback, and no error that would end a newer loop.
                    guard let self = self, t == self.token, !self.agent.stopped else { return }
                    if res.needsAXFallback {
                        ActionRunner.execute(act, element: el, appBundleID: bundleID, onTextPosted: textPosted, abortCheck: abort) { finishStep($0, true) }
                        return
                    }
                    self.finish(res.error ?? "Safari action failed.", status: "error", appName: "Safari")
                }
            }
            return
        }
        ActionRunner.execute(act, element: el, appBundleID: bundleID, onTextPosted: textPosted, abortCheck: abort) { finishStep($0, true) }
    }

    // MARK: - Decide next SkyDive action
    private func decide(goal: String, app: String, windowTitle: String, items: [Item],
                        history: [(plain: String, redacted: String)], steering: [String], screen: NSScreen?,
                        cancel: CancelToken) -> (action: AgentAction?, error: String?) {
        let limited = Array(items.prefix(60))
        // Cloud brain with screenshots OFF gets control names only. Numbering stays, and Guard keeps the real labels.
        let hide = !Brain.isLocalOnly && !agent.screenToCloud
        let list = limited.enumerated().map {
            "\($0.offset + 1). [\($0.element.role.replacingOccurrences(of: "AX", with: ""))] \(hide && $0.element.fromContent ? "(text hidden)" : $0.element.label)"
        }.joined(separator: "\n")
        let done = history.map { hide ? $0.redacted : $0.plain }
        let window = windowTitle.isEmpty ? "untitled" : (hide ? "title hidden" : windowTitle)
        let steerBlock = steering.isEmpty ? "" : "\nUser steering mid-task: \(steering.joined(separator: " -> "))"
        let ctxBlock = taskContext.isEmpty ? "" : "\nTask context from chat: \(taskContext)"
        let prompt = """
        You operate a Mac app step by step like OpenAI SkyDive.
        Goal: \(goal)\(ctxBlock)\(steerBlock)
        Front app: \(app) (window: \(window))
        Already done: \(done.isEmpty ? "nothing yet" : done.joined(separator: "; "))
        Visible UI elements (numbered):
        \(list)

        Reply with ONE JSON object only:
        {"done": false, "action": "click|double_click|right_click|hover|drag|scroll|type|key|wait|ask_user", "pick": <number or null>, "point": [nx, ny] or null, "to_pick": <number or null>, "to_point": [nx, ny] or null, "text": "", "dx": 0, "dy": -360, "reason": "short 3-6 word label"}
        Rules:
        - Prefer "pick" (the element number from the list) whenever possible.
        - Use "point": [nx, ny] (0..1000 normalized to screen) only if the target is an unlabeled icon/canvas spot visible in the image.
        - For "type": set "pick" (the text field) and "text". Never put a Tab before other text; send "tab" as its own "key" step.
        - For "key": set "text" like "cmd+c", "return", "esc", "tab".
        - For "scroll": negative "dy" scrolls down, positive "dy" scrolls up.
        - If the goal is achieved: {"done": true, "reason": "short summary"}.
        """

        var error: String? = nil
        var captureRect: CGRect? = nil
        var reply: String? = nil
        if agent.screenToCloud, CGPreflightScreenCaptureAccess(),
           let som = annotateScreenshot(items: limited, screen: screen) {
            captureRect = som.rect
            let (t, e) = Brain.askWithImage(prompt + "\nAn annotated screenshot with numbered [id] badges is attached.", jpeg: som.jpeg, json: true, cancel: cancel)
            reply = t; error = e
        }
        // A cancelled image call returns nil: do not start a fresh text request after Stop or steer.
        guard !cancel.isCancelled else { return (nil, nil) }
        if reply == nil {
            let (t, e) = Brain.ask(prompt, json: true, cancel: cancel)
            reply = t; if error == nil { error = e }
        }
        guard let r = reply,
              let d = r.data(using: .utf8),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return (nil, error) }
        return parseActionJSON(j, screen: screen, captureRect: captureRect)
    }

    private func parseActionJSON(_ j: [String: Any], screen: NSScreen?, captureRect: CGRect?) -> (action: AgentAction?, error: String?) {
        if (j["done"] as? Bool) == true {
            return (AgentAction(kind: .done, text: (j["reason"] as? String) ?? (j["text"] as? String) ?? ""), nil)
        }
        var kind = ActionKind.click   // only a missing "action" means click
        if let raw = j["action"] {
            guard let name = raw as? String, let known = ActionKind(rawValue: name.lowercased()) else {
                return (nil, "The model asked for an unknown action “\(String("\(raw)".prefix(30)))”. Stopped.")
            }
            kind = known
        }
        let pick = (j["pick"] as? Int) ?? Int("\(j["pick"] ?? "")")
        let toPick = (j["to_pick"] as? Int) ?? Int("\(j["to_pick"] ?? "")")
        let pt = parseNormPoint(j["point"], screen: screen, captureRect: captureRect)
        let toPt = parseNormPoint(j["to_point"], screen: screen, captureRect: captureRect)
        let text = (j["text"] as? String) ?? ""
        let dx = (j["dx"] as? Double) ?? Double("\(j["dx"] ?? 0)") ?? 0
        let dy = (j["dy"] as? Double) ?? Double("\(j["dy"] ?? 0)") ?? 0
        let reason = (j["reason"] as? String) ?? ""
        return (AgentAction(kind: kind, pick: pick, point: pt, toPick: toPick, toPoint: toPt, text: text, dx: dx, dy: dy, reason: reason), nil)
    }

    private func parseNormPoint(_ any: Any?, screen: NSScreen?, captureRect: CGRect?) -> CGPoint? {
        guard let arr = any as? [Any], arr.count == 2 else { return nil }
        let nums = arr.compactMap { ($0 as? Double) ?? Double("\($0)") }
        guard nums.count == 2 else { return nil }
        let nx = max(0, min(1000, nums[0])), ny = max(0, min(1000, nums[1]))
        if let rect = captureRect ?? ScopeLock.shared.liveWindowBounds(), rect.width > 1, rect.height > 1 {
            return CGPoint(x: rect.minX + (nx / 1000.0) * rect.width, y: rect.minY + (ny / 1000.0) * rect.height)
        }
        guard let scr = screen ?? NSScreen.active ?? NSScreen.main else { return nil }
        return ScreenCoords.fromNormalized(nx, ny, on: scr)
    }

    // MARK: - Hybrid Grounding (AX + Menus + OCR + Set-of-Marks)
    private func collect(_ app: NSRunningApplication) -> ([Item], String) {
        collectLock.lock()   // the loop, observe/som and act can ask at once; they share the Safari cache
        defer { collectLock.unlock() }
        if let s = ScopeLock.shared.current {
            guard app.processIdentifier == s.pid, ScopeLock.shared.isTargetAlive(s) else { return ([], "") }
        }
        if SafariBridge.isSafari(app),
           let sRes = SafariBridge.shared.collectElements(app: app, enforceTaskPin: isActive),
           sRes.error == nil, !sRes.items.isEmpty {
            let mapped = sRes.items.map {
                Item(el: nil, role: $0.axRole, label: $0.label, frame: $0.frame, dom: $0, isFileTrigger: $0.isFileTrigger,
                     fromContent: $0.fromValue || Self.isPageText(nil, role: $0.axRole, label: $0.label))
            }
            return (Array(mapped.prefix(90)), sRes.windowTitle)
        }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        var out: [Item] = []

        if ScopeLock.shared.current?.mode != .window, let mb = AX.element(root, kAXMenuBarAttribute) {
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
                                out.append(Item(el: mi, role: "AXMenuItem", label: ml, frame: mf,
                                                fromContent: Self.isPageText(mi, role: "AXMenuItem", label: ml)))
                            }
                        }
                    }
                }
            }
        }

        let win: AXUIElement?
        if let s = ScopeLock.shared.current, s.mode == .window {
            win = ScopeLock.shared.matchingAXWindow(in: root, scope: s)
        } else {
            win = AX.element(root, kAXFocusedWindowAttribute) ?? AX.element(root, kAXMainWindowAttribute)
        }
        let winTitle = win.flatMap { AX.string($0, kAXTitleAttribute) } ?? (ScopeLock.shared.current?.windowTitle ?? "")
        guard let winEl = win else {
            if let s = ScopeLock.shared.current, s.mode == .window, let lb = ScopeLock.shared.liveWindowBounds(for: s) {
                return (ocrItems(lb), winTitle)
            }
            return (out, winTitle)
        }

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
                var l = AX.itemLabel(el, role: role)
                var content = !AX.textInputRoles.contains(role) && AX.labelIsValue(el)
                if l.isEmpty { l = AX.string(el, kAXPlaceholderValueAttribute) ?? ""; content = false }
                if role == "AXRow" || role == "AXCell" {   // data rows: whatever names them is content
                    if l.isEmpty { l = deepLabel(el, 3) }
                    content = true
                }
                if Self.isPageText(el, role: role, label: l) { content = true }
                // Password fields carry the secure role from here on, so Guard refuses them.
                if !l.isEmpty { found.append(Item(el: el, role: AX.isSecure(el) ? AX.secureRole : role, label: l, frame: f, fromContent: content)) }
            }
            queue.append(contentsOf: AX.children(el))
        }
        found.sort { $0.frame.minY != $1.frame.minY ? $0.frame.minY < $1.frame.minY : $0.frame.minX < $1.frame.minX }
        if let lockedRect = ScopeLock.shared.liveWindowBounds() {
            found = found.filter { lockedRect.insetBy(dx: -2, dy: -2).contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }
        }

        if found.count < 12 {
            let ocr = ocrItems(ScopeLock.shared.liveWindowBounds() ?? AX.frame(winEl)).filter { o in
                let mid = CGPoint(x: o.frame.midX, y: o.frame.midY)
                return !found.contains { $0.frame.insetBy(dx: -4, dy: -4).contains(mid) }
            }
            return (Array((out + found + ocr).prefix(90)), winTitle)
        }
        return (Array((out + found).prefix(90)), winTitle)
    }

    /// Tab names and long link, button or menu texts are usually page titles or mail subjects, not control names.
    private static func isPageText(_ el: AXUIElement?, role: String, label: String) -> Bool {
        if role == "AXTab" { return true }
        if let el = el, AX.string(el, kAXSubroleAttribute) == "AXTabButton"
            || AX.element(el, kAXParentAttribute).flatMap({ AX.string($0, kAXRoleAttribute) }) == "AXTabGroup" { return true }
        return label.count > 30 && ["AXLink", "AXButton", "AXRadioButton", "AXMenuItem"].contains(role)
    }

    /// Besides pressable controls: text inputs and password fields count at any size, anything else only when
    /// small, so that a whole container's text is not matched.
    static func snapAccepts(role: String, secure: Bool, size: CGSize) -> Bool {
        secure || AX.textInputRoles.contains(role) || (size.width < 280 && size.height < 100)
    }

    /// Names what is under a point, asked from the target app itself (another window may be on top of it).
    private func snapToAX(point p: CGPoint, pid: pid_t?) -> (item: Item, window: String)? {
        if !ScopeLock.shared.validatePoint(p).ok { return nil }
        guard var el = AX.element(at: p, in: pid) else { return nil }
        func found(_ item: Item) -> (item: Item, window: String) {
            let win = item.el.flatMap { AX.element($0, kAXWindowAttribute) }.flatMap { AX.string($0, kAXTitleAttribute) }
            return (item, win ?? "")
        }
        var small: Item? = nil
        for _ in 0..<4 {
            let role = AX.string(el, kAXRoleAttribute) ?? ""
            let secure = AX.isSecure(el)
            if let f = AX.frame(el), f.width > 4, f.height > 4 {
                if Guard.pressableRoles.contains(role) {
                    var label = AX.itemLabel(el, role: role)
                    var content = !label.isEmpty && AX.labelIsValue(el)
                    if label.isEmpty { label = deepLabel(el, 3) }
                    if let inner = small, !label.contains(inner.label) {   // keep the text that was actually hit
                        label = label.isEmpty ? inner.label : "\(label) \(inner.label)"
                        content = content || inner.fromContent
                    }
                    content = content || Self.isPageText(el, role: role, label: label)
                    return found(Item(el: el, role: role, label: label, frame: f, fromContent: content))
                }
                if small == nil, Self.snapAccepts(role: role, secure: secure, size: f.size) {
                    let label = AX.itemLabel(el, role: role)
                    if !label.isEmpty || role == "AXTextField" {
                        let input = secure || AX.textInputRoles.contains(role)
                        let item = Item(el: el, role: secure ? AX.secureRole : role, label: label, frame: f,
                                        fromContent: !input && AX.labelIsValue(el))
                        if input { return found(item) }
                        small = item   // it may sit inside a button or link
                    }
                }
            }
            guard let parent = AX.element(el, kAXParentAttribute) else { break }
            el = parent
        }
        return small.map(found)
    }

    /// The element keyboard input would land in, for actions that do not click their own target first.
    private func focusedTarget(of act: AgentAction, pid: pid_t?) -> (role: String, label: String, isContent: Bool)? {
        let key = act.kind == .key ? KeyCombo(act.text)?.key : nil
        let submitKey = act.kind == .key && Guard.canSubmit(act, focusedRole: "")
        guard (act.kind == .type && act.point == nil) || submitKey, let pid = pid,
              let el = AX.element(AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute) else { return nil }
        let role = AX.guardRole(el)
        if key == "space" && AX.textInputRoles.contains(role) { return nil }   // just types a space
        return (role, AX.itemLabel(el, role: AX.string(el, kAXRoleAttribute) ?? ""),
                !AX.textInputRoles.contains(role) && AX.labelIsValue(el))
    }

    private func focusedWindowTitle(pid: pid_t?) -> String {
        guard let pid = pid else { return "" }
        let win = AX.element(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute)
        return win.flatMap { AX.string($0, kAXTitleAttribute) } ?? ""
    }

    /// Draws numbered Set-of-Marks badges onto an in-memory screenshot (never touches disk).
    private func annotateScreenshot(items: [Item], screen: NSScreen?) -> (jpeg: Data, rect: CGRect)? {
        guard let shot = ScreenGrab.capture(maxWidth: 1280) else { return nil }
        let capRect = shot.captureRect
        let plain = shot.jpeg.map { (jpeg: $0, rect: capRect) }
        guard capRect.width > 1, capRect.height > 1 else { return plain }
        let cg = shot.cgImage
        let w = cg.width, h = cg.height

        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        guard let ctx = rep.flatMap({ NSGraphicsContext(bitmapImageRep: $0) }) else { return plain }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        let cgCtx = ctx.cgContext
        cgCtx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))

        let sx = CGFloat(w) / capRect.width
        let sy = CGFloat(h) / capRect.height
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .bold),
            .foregroundColor: NSColor.white
        ]

        for (idx, it) in items.enumerated() {
            let rectX = (it.frame.minX - capRect.minX) * sx
            let rectW = it.frame.width * sx
            let rectH = it.frame.height * sy
            let rectYTop = (it.frame.minY - capRect.minY) * sy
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
        return rep?.representation(using: .jpeg, properties: [.compressionFactor: 0.78]).map { (jpeg: $0, rect: capRect) } ?? plain
    }

    private func ocrItems(_ window: CGRect?) -> [Item] {
        guard CGPreflightScreenCaptureAccess() else { CGRequestScreenCaptureAccess(); return [] }
        guard let screen = NSScreen.active ?? NSScreen.main else { return [] }
        var cgImage: CGImage? = nil
        var capRect: CGRect? = nil
        if let shot = ScreenGrab.capture(maxWidth: nil) {
            cgImage = shot.cgImage
            capRect = shot.captureRect
        }
        if cgImage == nil {
            var captureArgs = ["-x", "-t", "png"]
            if let s = ScopeLock.shared.current {
                guard s.mode == .window, let wid = s.windowID, let lb = ScopeLock.shared.liveWindowBounds(for: s) else {
                    return []
                }
                captureArgs = ["-x", "-l", "\(wid)", "-t", "png"]
                capRect = lb
            } else {
                let f = screen.frame
                let h0 = NSScreen.screens.first?.frame.height ?? f.height
                capRect = CGRect(x: f.minX, y: h0 - f.maxY, width: f.width, height: f.height)
            }
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("autopilot-ocr.png").path
            let cap = Process(); cap.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture"); cap.arguments = captureArgs + [tmp]
            guard (try? ProcessRunner.run(cap, timeout: 10)) != nil else { return [] }
            defer { try? FileManager.default.removeItem(atPath: tmp) }
            cgImage = NSImage(contentsOfFile: tmp)?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        }
        guard let cg = cgImage, let cr = capRect, cr.width > 1, cr.height > 1 else { return [] }
        let req = VNRecognizeTextRequest(); req.recognitionLevel = .accurate; req.usesLanguageCorrection = false
        try? VNImageRequestHandler(cgImage: cg, options: [:]).perform([req])
        var out: [Item] = []
        for o in (req.results ?? []) {
            guard let t = o.topCandidates(1).first?.string.trimmingCharacters(in: .whitespaces), t.count >= 2 else { continue }
            let b = o.boundingBox
            let r = CGRect(x: cr.minX + b.minX * cr.width, y: cr.minY + (1 - b.maxY) * cr.height, width: b.width * cr.width, height: b.height * cr.height)
            if let w = window, !w.insetBy(dx: -4, dy: -4).contains(CGPoint(x: r.midX, y: r.midY)) { continue }
            out.append(Item(el: nil, role: "Text", label: String(t.prefix(60)), frame: r, fromContent: true))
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
        if let s = ScopeLock.shared.current {
            if !ScopeLock.shared.matchesLockedApp(appName, scope: s) {
                return ["ok": false, "blocked": true, "error": "Blocked by Scope Lock: locked to “\(s.shortTitle)”."]
            }
            if !ScopeLock.shared.isTargetAlive(s) {
                return ["ok": false, "blocked": true, "error": "Locked target “\(s.shortTitle)” is closed or off-screen."]
            }
        }
        let candidate = resolveTargetApp(appName, activate: false)
        let useSafariJS = canUseSafariJS(for: candidate)
        let needFocus = !useSafariJS && ((appName != nil && !appName!.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) || ScopeLock.shared.isLocked)
        guard let app = resolveTargetApp(appName, activate: needFocus) else {
            return ["ok": false, "error": appName == nil ? "No frontmost application." : "App not running: \(appName!)"]
        }
        if needFocus { Thread.sleep(forTimeInterval: 0.22) }
        let (items, winTitle) = collect(app)
        let limited = Array(items.prefix(60))
        if showOverlay {
            DispatchQueue.main.async {
                AgentModel.shared.showSoMOverlay(limited, duration: 4.5)
            }
        }
        let screen = NSScreen.active ?? NSScreen.main
        let jpeg = CGPreflightScreenCaptureAccess() ? annotateScreenshot(items: limited, screen: screen)?.jpeg : nil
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
        if let s = ScopeLock.shared.current {
            if !ScopeLock.shared.matchesLockedApp(appName, scope: s) {
                return ["ok": false, "blocked": true, "error": "Blocked by Scope Lock: locked to “\(s.shortTitle)”."]
            }
            if !ScopeLock.shared.isTargetAlive(s) {
                return ["ok": false, "blocked": true, "error": "Locked target “\(s.shortTitle)” is closed or off-screen."]
            }
        }
        let candidate = resolveTargetApp(appName, activate: false)
        let useSafariJS = canUseSafariJS(for: candidate)
        let needFocus = !useSafariJS && ((appName != nil && !appName!.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) || ScopeLock.shared.isLocked)
        guard let app = resolveTargetApp(appName, activate: needFocus) else {
            return ["ok": false, "error": appName == nil ? "No frontmost application." : "App not running: \(appName!)"]
        }
        if needFocus { Thread.sleep(forTimeInterval: 0.22) }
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
        if let s = ScopeLock.shared.current {
            if !ScopeLock.shared.matchesLockedApp(appName, scope: s) {
                return ["ok": false, "blocked": true, "error": "Blocked by Scope Lock: locked to “\(s.shortTitle)”."]
            }
            if !ScopeLock.shared.isTargetAlive(s) {
                return ["ok": false, "blocked": true, "error": "Locked target “\(s.shortTitle)” is closed or off-screen."]
            }
        }
        let candidate = resolveTargetApp(appName, activate: false)
        let useSafariJS = canUseSafariJS(for: candidate)
        let needFocus = !useSafariJS && ((appName != nil && !appName!.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) || ScopeLock.shared.isLocked)
        let app = resolveTargetApp(appName, activate: needFocus)
        if needFocus { Thread.sleep(forTimeInterval: 0.2) }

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
        if !ScopeLock.shared.validatePoint(CGPoint(x: finalRect.midX, y: finalRect.midY)).ok {
            return ["ok": false, "blocked": true, "error": "Target is outside locked scope."]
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
            if let s = ScopeLock.shared.current {
                if !ScopeLock.shared.matchesLockedApp(appName, scope: s) {
                    completion(["ok": false, "blocked": true, "error": "Blocked by Scope Lock: locked to “\(s.shortTitle)”."])
                    return
                }
                if !ScopeLock.shared.isTargetAlive(s) {
                    completion(["ok": false, "blocked": true, "error": "Locked target “\(s.shortTitle)” is closed or off-screen."])
                    return
                }
            }
            let requestedSteps = (dict["max_steps"] as? Int) ?? Int("\(dict["max_steps"] ?? "")") ?? 12

            self.resolveTaskCallback(status: "cancelled", appName: "", message: "Replaced by a new task.")
            SafariBridge.shared.clearPin()
            self.supersede()
            let goalAtAccept = self.goalID
            self.history = []
            self.sentHistory = []
            self.steeringNotes = []
            self.currentGoal = goal
            self.taskContext = ctx
            self.taskMaxSteps = max(1, min(self.maxSteps, requestedSteps))
            self.taskDoneCallback = completion
            self.isActive = true
            self.startedByBridge = true

            func beginLoop(with targetApp: NSRunningApplication?) {
                guard goalAtAccept == self.goalID else { return }   // replaced or stopped; already answered
                self.awaitingApp = false
                self.pinnedApp = targetApp
                targetApp?.activate(options: [.activateIgnoringOtherApps])
                if self.agent.executionMode == .skydiveFlow {
                    UserYieldMonitor.shared.start { [weak self] in self?.pauseOnYield() }
                }
                let delay = targetApp != nil ? 0.25 : 0.05
                let tok = self.token
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    self.step(goal, 1, tok)   // no-op if the token moved on (Stop, new goal, steer)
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
                self.awaitingApp = true
                func waitApp() {
                    guard !self.agent.stopped, goalAtAccept == self.goalID, self.taskDoneCallback != nil else { return }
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

    /// The bridge reply must go out exactly once, however the action ends.
    private static func once(_ completion: @escaping ([String: Any]) -> Void) -> ([String: Any]) -> Void {
        let lock = NSLock()
        var sent = false
        return { res in
            lock.lock()
            let first = !sent
            sent = true
            lock.unlock()
            if first { completion(res) }
        }
    }

    func executeExternalAction(_ dict: [String: Any], completion: @escaping ([String: Any]) -> Void) {
        let completion = Self.once(completion)
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { completion(["ok": false, "error": "deallocated"]); return }
            guard !self.agent.stopped else { completion(["ok": false, "error": "Autopilot is stopped."]); return }
            let gate = self.actGate

            var kind = ActionKind.click   // only a missing "action" means click
            if let raw = dict["action"] {
                guard let name = raw as? String, let known = ActionKind(rawValue: name.lowercased()) else {
                    completion(["ok": false, "error": "Unknown action: \(String("\(raw)".prefix(40)))"])
                    return
                }
                kind = known
            }
            let rawPick = dict["pick"].flatMap { $0 is NSNull ? nil : $0 }
            let pick = rawPick.flatMap { ($0 as? Int) ?? Int("\($0)") }
            if rawPick != nil && pick == nil {
                completion(["ok": false, "error": "Invalid pick. Use an element id from observe."])
                return
            }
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
            let needsTarget = [ActionKind.click, .doubleClick, .rightClick, .hover, .drag].contains(kind)
            if needsTarget && pick == nil && (act.point == nil || (kind == .drag && act.toPoint == nil)) {
                completion(["ok": false, "error": "This action needs a pick or coordinates."])
                return
            }

            let appName = dict["app"] as? String
            if let s = ScopeLock.shared.current {
                if !ScopeLock.shared.matchesLockedApp(appName, scope: s) {
                    completion(["ok": false, "blocked": true, "error": "Blocked by Scope Lock: locked to “\(s.shortTitle)”."])
                    return
                }
                if !ScopeLock.shared.isTargetAlive(s) {
                    completion(["ok": false, "blocked": true, "error": "Locked target “\(s.shortTitle)” is closed or off-screen."])
                    return
                }
            }
            let candidate = self.resolveTargetApp(appName, activate: false)
            let useSafariJS = self.canUseSafariJS(for: candidate)
            let needFocus = !useSafariJS && ((appName != nil && !appName!.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) || ScopeLock.shared.isLocked)
            let preFrontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
            let app = self.resolveTargetApp(appName, activate: needFocus)
            if app == nil, appName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
                completion(["ok": false, "error": "App not running: \(appName!)"])
                return
            }
            let wasFront = (app != nil && preFrontPID == app?.processIdentifier)
            let delay: Double = (needFocus && !wasFront) ? 0.22 : 0.0

            // `items` is the fresh list for `pick`, empty when the action has none.
            let proceed: ([Item], String) -> Void = { [weak self] items, collectedTitle in
                guard let self = self, !self.agent.stopped, !gate.isCancelled, app?.isTerminated != true else {
                    completion(["ok": false, "stopped": true, "error": "Stopped before execution."])
                    return
                }
                let bundleID = app?.bundleIdentifier ?? ""
                var targetEl: AXUIElement? = nil
                var targetRole = ""
                var targetLabel = ""
                var labelIsContent = false
                var winTitle = collectedTitle
                var matchedDOMItem: SafariBridge.DOMItem? = nil

                if let pickId = pick {
                    guard items.indices.contains(pickId - 1) else {
                        completion(["ok": false, "error": "Stale pick \(pickId): observe again."])
                        return
                    }
                    let it = items[pickId - 1]
                    if let expected = dict["expect_label"] as? String, expected != it.label {
                        completion(["ok": false, "error": "Element \(pickId) is now “\(it.label)”, not “\(expected)”: observe again."])
                        return
                    }
                    targetEl = it.el; targetRole = it.role; targetLabel = it.label
                    labelIsContent = it.fromContent
                    matchedDOMItem = it.dom
                    act.point = CGPoint(x: it.frame.midX, y: it.frame.midY)
                } else if let pt = act.point {
                    if useSafariJS, let domHit = SafariBridge.shared.cachedItem(matchingPoint: pt) {
                        matchedDOMItem = domHit
                        targetRole = domHit.axRole
                        targetLabel = domHit.label
                        labelIsContent = domHit.fromValue || Self.isPageText(nil, role: domHit.axRole, label: domHit.label)
                        act.point = CGPoint(x: domHit.frame.midX, y: domHit.frame.midY)
                    } else if let snapped = self.snapToAX(point: pt, pid: app?.processIdentifier) {
                        targetEl = snapped.item.el; targetRole = snapped.item.role; targetLabel = snapped.item.label
                        labelIsContent = snapped.item.fromContent
                        winTitle = snapped.window
                    }
                }
                if winTitle.isEmpty { winTitle = self.focusedWindowTitle(pid: app?.processIdentifier) }
                let dropLabel = act.kind == .drag
                    ? act.toPoint.flatMap { self.snapToAX(point: $0, pid: app?.processIdentifier) }?.item.label ?? "" : ""

                let scopeCheck: (ok: Bool, reason: String)
                if useSafariJS && act.kind != .drag {
                    scopeCheck = act.point.map { ScopeLock.shared.validateInAppBounds($0, targetAppPID: app?.processIdentifier) }
                        ?? ScopeLock.shared.validateAction(act, targetAppPID: app?.processIdentifier)
                } else {
                    scopeCheck = ScopeLock.shared.validateAction(act, targetAppPID: app?.processIdentifier)
                }
                if !scopeCheck.ok {
                    completion(["ok": false, "blocked": true, "error": "Blocked by Scope Lock: \(scopeCheck.reason)"])
                    return
                }

                if (act.kind == .click || act.kind == .doubleClick || act.kind == .type),
                   targetEl != nil, !ActionRunner.isElementEnabled(targetEl) {
                    completion(["ok": false, "blocked": true, "error": "Target control “\(targetLabel)” is disabled (grayed out) or not responding."])
                    return
                }

                guard let hasSheetDialog = self.hasOpenSheetDialog(for: app?.processIdentifier) else {
                    completion(["ok": false, "blocked": true, "error": "Blocked: the target app is not responding."])
                    return
                }
                let focusedRole = Guard.inputFocusRole(act, pid: app?.processIdentifier, targetLabel: targetLabel)
                let focused = self.focusedTarget(of: act, pid: app?.processIdentifier)
                let guardLabel = [targetLabel, dropLabel, focused?.label ?? ""].filter { !$0.isEmpty }.joined(separator: " ")
                let guardRole = targetRole.isEmpty ? (focused?.role ?? "") : targetRole
                let controlNames = [Guard.controlName(targetLabel, role: targetRole, isContent: labelIsContent),
                                    focused.flatMap { Guard.controlName($0.label, role: $0.role, isContent: $0.isContent) }].compactMap { $0 }
                var risk = Guard.classifyAction(act, targetRole: guardRole, targetLabel: guardLabel, windowTitle: winTitle, appBundleID: bundleID, appName: app?.localizedName ?? "", isInsideFileDialog: hasSheetDialog, focusedRole: focusedRole, controlNames: controlNames)
                if risk == .never {
                    completion(["ok": false, "blocked": true, "error": "Blocked by safety guard: \(act.summary)"])
                    return
                }
                // Raw coordinates that press something we cannot name: fail closed.
                let presses = [ActionKind.click, .doubleClick, .rightClick, .drag, .type].contains(act.kind)
                // (A drag's destination is always raw coordinates.)
                let unnamed = (pick == nil && act.point != nil && presses && targetLabel.isEmpty) || (act.kind == .drag && dropLabel.isEmpty)
                if unnamed { risk = .risky }

                let cursorPt = act.point ?? CGPoint(x: 500, y: 340)
                if !useSafariJS || ScopeLock.shared.validatePoint(cursorPt).ok {
                    self.agent.pointCursor(cursorPt)
                }
                let desc = targetLabel.isEmpty ? act.summary : "\(act.summary) “\(targetLabel)”"
                let riskName = risk.rawValue
                let wouldDo: () -> Void = { [weak self] in
                    self?.agent.status = "Dry-run: \(desc)"
                    completion(["ok": true, "dryRun": true, "would": desc, "risk": riskName])
                }

                if self.agent.executionMode == .dryRun {
                    if !useSafariJS || ScopeLock.shared.validatePoint(cursorPt).ok { self.agent.rippleCursor(cursorPt) }
                    wouldDo()
                    return
                }

                let stoppedReply: [String: Any] = ["ok": false, "stopped": true, "error": "Stopped before execution."]
                let performNow: () -> Void = { [weak self] in
                    guard let self = self, !self.agent.stopped, !gate.isCancelled, app?.isTerminated != true else {
                        completion(stoppedReply)
                        return
                    }
                    // The mode may have been switched to Dry-run while this waited.
                    guard self.agent.executionMode != .dryRun else { return wouldDo() }
                    if !useSafariJS || ScopeLock.shared.validatePoint(cursorPt).ok {
                        self.agent.rippleCursor(cursorPt, double: act.kind == .doubleClick)
                    }
                    let runNative = {
                        var typedSome = false
                        ActionRunner.execute(act, element: targetEl, appBundleID: bundleID, onTextPosted: { typedSome = true },
                                             abortCheck: { gate.isCancelled }) { ok in
                            let partial = !ok && typedSome
                            Journal.shared.log(heard: "MCP/Bridge", action: act.kind.rawValue, target: desc, result: ok ? "done" : (partial ? "partial" : "failed"))
                            var out: [String: Any] = ["ok": ok, "executed": ok, "action": act.kind.rawValue, "target": desc]
                            if partial { out["note"] = "Interrupted: part of the text was typed. Clear the field before retyping." }
                            completion(out)
                        }
                    }
                    if useSafariJS, let spid = app?.processIdentifier, act.kind != .drag {
                        DispatchQueue.global(qos: .userInitiated).async {
                            let res = SafariBridge.shared.executeAction(act, domItem: matchedDOMItem, safariPID: spid, enforceTaskPin: false,
                                                                        isCancelled: { gate.isCancelled })
                            if res.ok {
                                let verified = res.error == nil
                                Journal.shared.log(heard: "MCP/Bridge", action: act.kind.rawValue, target: desc, result: verified ? "done" : "unverified")
                                var out: [String: Any] = ["ok": true, "executed": true, "verified": verified, "mode": "safari_js", "action": act.kind.rawValue, "target": desc]
                                if let note = res.error { out["note"] = note }
                                completion(out)
                                return
                            }
                            DispatchQueue.main.async {
                                if gate.isCancelled { completion(stoppedReply) }
                                else if res.needsAXFallback { runNative() }
                                else { completion(["ok": false, "error": res.error ?? "Safari JS action failed."]) }
                            }
                        }
                        return
                    }
                    runNative()
                }

                if risk == .risky {
                    let graceEligible = !unnamed && Guard.canUsePublishingGrace(act, targetLabel: guardLabel, windowTitle: winTitle, appBundleID: bundleID, isInsideFileDialog: hasSheetDialog, focusedRole: focusedRole, targetRole: guardRole)
                    if graceEligible && Biometric.isGraceActive(forPID: app?.processIdentifier) {
                        let graceLabel = Biometric.formattedGrace(Biometric.remainingGraceSeconds)
                        let highlightRect = targetEl.flatMap { AX.frame($0) } ?? CGRect(x: cursorPt.x - 24, y: cursorPt.y - 16, width: 48, height: 32)
                        if !useSafariJS || ScopeLock.shared.validatePoint(cursorPt).ok {
                            self.agent.showCallout(targetGlobalRect: highlightRect, text: "Touch ID grace (\(graceLabel)): \(desc)", seconds: 0.7)
                        }
                        self.agent.voice = .agentThinking("Touch ID grace: \(desc)")
                        self.agent.status = "Touch ID grace (\(graceLabel)): \(desc)"
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                            guard let self = self, !self.agent.stopped, !gate.isCancelled else {
                                completion(stoppedReply)
                                return
                            }
                            self.agent.clearCallout()
                            self.agent.voice = .idle
                            performNow()
                        }
                        return
                    }
                    guard !self.isTouchIDBusy else {
                        completion(["ok": false, "declined": true, "error": "Another Touch ID prompt is open. Try again after it closes."])
                        return
                    }
                    self.agent.voice = .agentThinking("Critical MCP step — Touch ID: \(desc)")
                    self.agent.status = "Critical step — Touch ID: \(desc)"
                    let highlightRect = targetEl.flatMap { AX.frame($0) } ?? CGRect(x: cursorPt.x - 24, y: cursorPt.y - 16, width: 48, height: 32)
                    if !useSafariJS || ScopeLock.shared.validatePoint(cursorPt).ok {
                        self.agent.showCallout(targetGlobalRect: highlightRect, text: "Touch ID: \(desc)", seconds: 4.0)
                    }
                    self.agent.touchIDGraceChoice = 0
                    self.agent.touchIDPromptActive = graceEligible
                    let seq = self.beginPrompt(isLoop: false)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                        guard let self = self, !self.agent.stopped, !gate.isCancelled else {
                            self?.endPrompt(seq)
                            completion(["ok": false, "stopped": true, "error": "Stopped before Touch ID."])
                            return
                        }
                        Biometric.require(
                            reason: "confirm critical action: \(desc)",
                            forPID: graceEligible ? app?.processIdentifier : nil,
                            graceSeconds: { [weak self] in self?.agent.touchIDGraceChoice ?? 0 }
                        ) { ok in
                            let chosenGrace = self.agent.touchIDGraceChoice
                            if self.endPrompt(seq) { self.agent.voice = .idle }
                            if ok && !self.agent.stopped && !gate.isCancelled {
                                if chosenGrace > 0 && graceEligible {
                                    self.agent.startGraceCountdown()
                                }
                                performNow()
                            } else {
                                Journal.shared.log(heard: "MCP/Bridge", action: act.kind.rawValue, target: desc, result: "declined")
                                completion(["ok": false, "declined": true, "error": "Touch ID declined or cancelled."])
                            }
                        }
                    }
                    return
                }

                if self.agent.executionMode == .stepByStep || Guard.canSubmit(act, focusedRole: focusedRole, targetRole: guardRole) {
                    // A running goal owns Enter; taking it over would leave that loop stuck.
                    guard !self.isActive else {
                        completion(["ok": false, "error": "A goal is running and this action needs Enter. Try again after it ends."])
                        return
                    }
                    self.agent.voice = .agentStep("MCP step: \(desc)")
                    self.setPending({ [weak self] in
                        self?.agent.voice = .idle
                        performNow()
                    }, onDrop: {
                        completion(["ok": false, "stopped": true, "error": "Cancelled before it was confirmed."])
                    })
                    return
                }

                // SkyDive Flow
                self.agent.status = "MCP: \(desc)"
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { performNow() }
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self = self, pick != nil, let app = app, !self.agent.stopped, !gate.isCancelled else {
                    return proceed([], "")
                }
                // Reading the screen can take seconds: off the main thread, so Stop and Esc keep working.
                DispatchQueue.global(qos: .userInitiated).async {
                    let (items, title) = self.collect(app)
                    DispatchQueue.main.async { proceed(items, title) }
                }
            }
        }
    }
}
