import AppKit
import ApplicationServices
import Carbon.HIToolbox

enum ScreenCoords {
    /// Converts a global Quartz point (top-left of primary screen) into the target NSScreen and its local overlay top-left point.
    static func toOverlay(globalQuartz p: CGPoint) -> (screen: NSScreen, localTopLeft: CGPoint) {
        let h0 = NSScreen.screens.first?.frame.height ?? NSScreen.main?.frame.height ?? 900
        let appKitPt = CGPoint(x: p.x, y: h0 - p.y)
        let scr = NSScreen.screens.first { $0.frame.contains(appKitPt) } ?? NSScreen.active ?? NSScreen.main ?? NSScreen.screens[0]
        let scrTopQuartz = h0 - scr.frame.maxY
        let local = CGPoint(x: p.x - scr.frame.minX, y: p.y - scrTopQuartz)
        return (scr, local)
    }

    /// Converts normalized [0...1000, 0...1000] coordinates on `screen` into global Quartz screen points.
    static func fromNormalized(_ nx: Double, _ ny: Double, on screen: NSScreen) -> CGPoint {
        let h0 = NSScreen.screens.first?.frame.height ?? screen.frame.height
        let scrTopQuartz = h0 - screen.frame.maxY
        let gx = screen.frame.minX + (nx / 1000.0) * screen.frame.width
        let gy = scrTopQuartz + (ny / 1000.0) * screen.frame.height
        return CGPoint(x: gx, y: gy)
    }
}

enum ActionKind: String, Codable {
    case click
    case doubleClick = "double_click"
    case rightClick = "right_click"
    case hover
    case drag
    case scroll
    case type
    case key
    case wait
    case done
    case askUser = "ask_user"
}

struct AgentAction {
    var kind: ActionKind
    var pick: Int?
    var point: CGPoint?
    var toPick: Int?
    var toPoint: CGPoint?
    var text: String = ""
    var dx: Double = 0
    var dy: Double = 0
    var reason: String = ""

    var summary: String {
        if !reason.isEmpty { return reason }
        switch kind {
        case .click: return "click"
        case .doubleClick: return "double-click"
        case .rightClick: return "right-click"
        case .hover: return "hover"
        case .drag: return "drag"
        case .scroll: return dy < 0 ? "scroll down" : (dy > 0 ? "scroll up" : "scroll")
        case .type: return "type “\(String(text.prefix(24)))”"
        case .key: return "press \(text)"
        case .wait: return "wait"
        case .done: return text.isEmpty ? "done" : text
        case .askUser: return text
        }
    }
}

/// Autopilot's own clickable windows, panels and menu-bar item: the agent must never press or type into them.
/// Click-through overlays are ignored, and nothing here concerns the user's own mouse and keyboard. Main thread only.
enum OwnUI {
    struct Surface {
        let frame: CGRect          // Quartz coordinates, the clickable part only
        let visible: Bool
        let clickThrough: Bool
    }

    static func hit(_ p: CGPoint, _ surfaces: [Surface]) -> Bool {
        surfaces.contains { $0.visible && !$0.clickThrough && $0.frame.contains(p) }
    }

    static func covers(_ p: CGPoint) -> Bool { hit(p, surfaces(at: p)) }

    /// AppKit screen point (bottom-left origin) to Quartz (top-left).
    static func quartz(_ p: CGPoint) -> CGPoint {
        CGPoint(x: p.x, y: (NSScreen.screens.first?.frame.height ?? 0) - p.y)
    }

    private static func ownWindowList() -> [[String: Any]] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.filter { ($0[kCGWindowOwnerPID as String] as? Int32) == getpid() }
    }

    /// An ordinary window (Settings) can lie behind the app being worked on: a click there does not reach it.
    private static func buried(_ number: Int, at p: CGPoint) -> Bool {
        for w in CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? [] {   // front to back
            if (w[kCGWindowNumber as String] as? Int) == number { return false }
            guard (w[kCGWindowLayer as String] as? Int) == 0, (w[kCGWindowOwnerPID as String] as? Int32) != getpid(),
                  ((w[kCGWindowAlpha as String] as? Double) ?? 1) > 0.05,
                  let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b) else { continue }
            if r.contains(p) { return true }
        }
        return false
    }

    static func validWindowID(_ windowNumber: Int) -> CGWindowID? {
        guard windowNumber > 0, let wid = CGWindowID(exactly: windowNumber) else { return nil }
        return wid
    }

    private static func surfaces(at p: CGPoint) -> [Surface] {
        var out: [Surface] = []
        var known = Set<CGWindowID>()
        for w in NSApp.windows {
            if let wid = Self.validWindowID(w.windowNumber) { known.insert(wid) }
            var r = w.frame
            if let pad = (w.contentView as? HitPadded)?.hitInsets {   // shadow margins let clicks through
                r = CGRect(x: r.minX + pad.left, y: r.minY + pad.bottom,
                           width: max(0, r.width - pad.left - pad.right), height: max(0, r.height - pad.top - pad.bottom))
            }
            let topLeft = quartz(CGPoint(x: r.minX, y: r.maxY))
            out.append(Surface(frame: CGRect(origin: topLeft, size: r.size),
                               visible: w.isVisible && w.alphaValue > 0.01 && !(w.level == .normal && buried(w.windowNumber, at: p)),
                               clickThrough: w.ignoresMouseEvents))
        }
        // An open menu is not always in NSApp.windows.
        for w in ownWindowList() where isMenu(w) && !known.contains((w[kCGWindowNumber as String] as? CGWindowID) ?? 0) {
            guard let b = w[kCGWindowBounds as String] as? NSDictionary, let frame = CGRect(dictionaryRepresentation: b) else { continue }
            out.append(Surface(frame: frame, visible: ((w[kCGWindowAlpha as String] as? Double) ?? 1) > 0.01, clickThrough: false))
        }
        return out
    }

    private static func isMenu(_ w: [String: Any]) -> Bool {
        (w[kCGWindowLayer as String] as? Int) == Int(CGWindowLevelForKey(.popUpMenuWindow))
    }

    /// Would a key posted now end up in Autopilot: its text bar, a settings window, an alert, its open menu?
    static var receivesKeys: Bool {
        NSApp.keyWindow?.isVisible == true
            || NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid()
            || ownWindowList().contains(where: isMenu)
    }
}

/// Full SkyDive mouse & keyboard execution via Accessibility and CGEvent.
enum ActionRunner {
    static let syntheticTag: Int64 = 0x4150_4D43   // "APMC"
    private(set) static var lastSyntheticAt: Date = .distantPast   // synthetic mouse events only
    private(set) static var lastSyntheticScrollAt: Date = .distantPast

    /// `release` lets a held mouse button be let go even after Stop. `toPid` skips our own global hotkeys.
    private static func post(_ ev: CGEvent?, toPid: pid_t? = nil, release: Bool = false) {
        guard let ev = ev, release || !AgentModel.shared.stopped else { return }
        ev.setIntegerValueField(.eventSourceUserData, value: syntheticTag)
        // Keys and scrolling move no pointer: stamping them would hide the real mouse from Yield while we type.
        if ![CGEventType.keyDown, .keyUp, .scrollWheel].contains(ev.type) { lastSyntheticAt = Date() }
        if ev.type == .scrollWheel { lastSyntheticScrollAt = Date() }
        if let pid = toPid { ev.postToPid(pid) } else { ev.post(tap: .cghidEventTap) }
    }

    private static func activateApp(_ bundleID: String) {
        if let s = ScopeLock.shared.current {
            guard let lockedApp = NSRunningApplication(processIdentifier: s.pid) else { return }
            lockedApp.activate(options: [.activateIgnoringOtherApps])
            if s.mode == .window {
                let root = AXUIElementCreateApplication(s.pid)
                if let axWin = ScopeLock.shared.matchingAXWindow(in: root, scope: s) {
                    _ = AXUIElementPerformAction(axWin, kAXRaiseAction as CFString)
                    _ = AXUIElementSetAttributeValue(axWin, kAXMainAttribute as CFString, kCFBooleanTrue)
                }
            }
            return
        }
        guard !bundleID.isEmpty,
              let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bundleID }) else { return }
        app.activate(options: [.activateIgnoringOtherApps])
    }

    /// Keeps the follow plate off `points` until the action is over. Its callers wait in `bringForward`
    /// before posting, which gives the window server time to apply it.
    private static func clearingPlate(_ points: [CGPoint], _ completion: @escaping (Bool) -> Void) -> (Bool) -> Void {
        let release = AgentModel.shared.clearPlate(for: points)
        return { ok in release(); completion(ok) }
    }

    /// Brings the target app forward and waits for it. `done` gets the PID to act on, or nil = post nothing.
    /// Dock, menu-bar extras and other agent apps never come to the front: a pointer action may still target them
    /// (ownership of the point is checked before posting); input with no point to check (`mustBeFront`) may not.
    private static func bringForward(_ bundleID: String, element: AXUIElement?, mustBeFront: Bool = false,
                                     abortCheck: @escaping () -> Bool, done: @escaping (pid_t?) -> Void) {
        var pid = ScopeLock.shared.current?.pid
            ?? NSWorkspace.shared.runningApplications.first(where: { !bundleID.isEmpty && $0.bundleIdentifier == bundleID })?.processIdentifier
        if pid == nil && bundleID.isEmpty {
            pid = element.map { AX.pid($0) } ?? NSWorkspace.shared.frontmostApplication?.processIdentifier
        }
        guard let target = pid else { return done(nil) }
        let needsFront = mustBeFront || NSRunningApplication(processIdentifier: target)?.activationPolicy == .regular
        if needsFront { activateApp(bundleID) }
        func check(_ tries: Int) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                guard !AgentModel.shared.stopped, !abortCheck() else { return done(nil) }
                if !needsFront || verifyTargetStillFrontmost(target) { return done(target) }
                if tries > 0 { check(tries - 1) } else { done(nil) }
            }
        }
        check(10)
    }

    /// Re-reads where the target is now and checks the app still owns that spot; nil = do not click.
    private static func verifiedPoint(_ p: CGPoint, element: AXUIElement?, pid: pid_t) -> CGPoint? {
        var point = p
        if let el = element {
            guard let f = AX.frame(el), f.width > 1, f.height > 1 else { return nil }   // gone or hidden
            if !f.insetBy(dx: -2, dy: -2).contains(p) { point = CGPoint(x: f.midX, y: f.midY) }   // it moved
        }
        guard !OwnUI.covers(point), ScopeLock.shared.validatePoint(point).ok, ownsPoint(point, pid: pid, element: element) else { return nil }
        return point
    }

    /// Is the thing under the point part of the target app (its windows, menus, popovers, file panels, web content)?
    private static func ownsPoint(_ p: CGPoint, pid: pid_t, element: AXUIElement?) -> Bool {
        guard var el = AX.element(at: p), AX.pid(el) != getpid() else {
            // No AX answer (canvas apps), or our own overlay: the topmost other window there must be the target's.
            let probe = ScopeTarget(mode: .app, pid: pid, bundleID: "", appName: "target", windowTitle: "", windowID: nil)
            return ScopeLock.shared.validatePoint(p, scope: probe).ok
        }
        let elementPID = element.map { AX.pid($0) }
        let isSafari = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.Safari"
        for _ in 0..<25 {
            let owner = AX.pid(el)
            if owner == pid || owner == elementPID { return true }
            let helper = NSRunningApplication(processIdentifier: owner)?.bundleIdentifier ?? ""
            if helper == "com.apple.appkit.xpc.openAndSavePanelService" || (isSafari && helper.hasPrefix("com.apple.WebKit")) { return true }
            guard let up = AX.element(el, kAXParentAttribute) else { break }
            el = up
        }
        return false
    }

    /// Guard judged a Paste control earlier; the clipboard or the focus may have changed since.
    private static func pasteBlocked(_ el: AXUIElement?, pid: pid_t) -> Bool {
        guard let el = el, Guard.isPasteCommand(AX.itemLabel(el, role: AX.string(el, kAXRoleAttribute) ?? "")) else { return false }
        return AX.focusedIsSecure(pid: pid) || !Guard.validateClipboardPaste().ok
    }

    static func isElementEnabled(_ el: AXUIElement?) -> Bool {
        guard let el = el else { return true }
        var ref: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(el, kAXEnabledAttribute as CFString, &ref)
        if result == .cannotComplete { return false }   // hung app: do not act blind
        if result == .success, let flag = ref as? Bool {
            return flag
        }
        return true
    }

    private static func verifyTargetStillFrontmost(_ expectedPID: pid_t?) -> Bool {
        guard let expected = expectedPID else { return true }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == expected
    }

    /// `onTextPosted` fires once some typed text has really been sent, even if the rest is then interrupted.
    static func execute(_ action: AgentAction,
                        element: AXUIElement?,
                        appBundleID: String,
                        onTextPosted: (() -> Void)? = nil,
                        abortCheck: @escaping () -> Bool,
                        completion: @escaping (Bool) -> Void) {
        guard !AgentModel.shared.stopped && !abortCheck() else { completion(false); return }
        let targetPID: pid_t? = ScopeLock.shared.current != nil
            ? (appBundleID.isEmpty ? ScopeLock.shared.current?.pid : NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == appBundleID })?.processIdentifier)
            : nil
        let scopeCheck = ScopeLock.shared.validateAction(action, targetAppPID: targetPID)
        guard scopeCheck.ok else { completion(false); return }
        if action.kind == .click || action.kind == .doubleClick || action.kind == .type {
            guard isElementEnabled(element) else { completion(false); return }
        }
        if action.kind == .type, let el = element, AX.isSecure(el) { completion(false); return }
        if action.kind == .key {
            guard let combo = KeyCombo(action.text), !combo.isPaste || Guard.validateClipboardPaste().ok else {
                completion(false); return
            }
        }
        switch action.kind {
        case .click:
            click(element, at: action.point, app: appBundleID, abortCheck: abortCheck, completion: completion)
        case .doubleClick:
            doubleClick(at: action.point, element: element, app: appBundleID, abortCheck: abortCheck, completion: completion)
        case .rightClick:
            rightClick(at: action.point, element: element, app: appBundleID, abortCheck: abortCheck, completion: completion)
        case .hover:
            guard let p = action.point else { completion(true); return }
            let done = clearingPlate([p], completion)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                guard !AgentModel.shared.stopped, !abortCheck(), !OwnUI.covers(p) else { return done(false) }
                hover(at: p)
                done(true)
            }
        case .drag:
            guard let from = action.point, let to = action.toPoint else { completion(false); return }
            drag(from: from, to: to, element: element, app: appBundleID, abortCheck: abortCheck, completion: completion)
        case .scroll:
            scroll(at: action.point, dx: action.dx, dy: action.dy, app: appBundleID, abortCheck: abortCheck, completion: completion)
        case .type:
            typeText(action.text, into: element, at: action.point, app: appBundleID, onTextPosted: onTextPosted,
                     abortCheck: abortCheck, completion: completion)
        case .key:
            pressKey(action.text, app: appBundleID, abortCheck: abortCheck, completion: completion)
        case .wait:
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
                completion(!AgentModel.shared.stopped && !abortCheck())
            }
        case .done, .askUser:
            completion(true)
        }
    }

    static func click(_ el: AXUIElement?, at p: CGPoint?, app bundleID: String,
                      abortCheck: @escaping () -> Bool = { false }, completion: @escaping (Bool) -> Void = { _ in }) {
        let done = clearingPlate(p.map { [$0] } ?? [], completion)
        bringForward(bundleID, element: el, abortCheck: abortCheck) { pid in
            guard let pid = pid, !pasteBlocked(el, pid: pid), el.map({ AX.pid($0) }) != getpid() else { return done(false) }
            if let el = el {
                // A press that opens a modal can time out after it already happened: never follow it with a posted click.
                let result = AXUIElementPerformAction(el, kAXPressAction as CFString)
                if result == .success || result == .cannotComplete { return done(true) }
            }
            guard let p = p, let q = verifiedPoint(p, element: el, pid: pid),
                  let src = CGEventSource(stateID: .hidSystemState) else { return done(false) }
            post(CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: q, mouseButton: .left))
            post(CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: q, mouseButton: .left))
            post(CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: q, mouseButton: .left))
            done(true)
        }
    }

    static func doubleClick(at p: CGPoint?, element: AXUIElement?, app bundleID: String,
                            abortCheck: @escaping () -> Bool, completion: @escaping (Bool) -> Void) {
        let done = clearingPlate(p.map { [$0] } ?? [], completion)
        bringForward(bundleID, element: element, abortCheck: abortCheck) { pid in
            guard let pid = pid, !pasteBlocked(element, pid: pid),
                  let p = p, let q = verifiedPoint(p, element: element, pid: pid),
                  let src = CGEventSource(stateID: .hidSystemState) else { return done(false) }
            post(CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: q, mouseButton: .left))
            for clickState in [Int64(1), Int64(2)] {
                if let down = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: q, mouseButton: .left) {
                    down.setIntegerValueField(.mouseEventClickState, value: clickState)
                    post(down)
                }
                if let up = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: q, mouseButton: .left) {
                    up.setIntegerValueField(.mouseEventClickState, value: clickState)
                    post(up)
                }
            }
            done(true)
        }
    }

    static func rightClick(at p: CGPoint?, element: AXUIElement?, app bundleID: String,
                           abortCheck: @escaping () -> Bool, completion: @escaping (Bool) -> Void) {
        let done = clearingPlate(p.map { [$0] } ?? [], completion)
        bringForward(bundleID, element: element, abortCheck: abortCheck) { pid in
            guard let pid = pid, let p = p, let q = verifiedPoint(p, element: element, pid: pid),
                  let src = CGEventSource(stateID: .hidSystemState) else { return done(false) }
            post(CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: q, mouseButton: .right))
            post(CGEvent(mouseEventSource: src, mouseType: .rightMouseDown, mouseCursorPosition: q, mouseButton: .right))
            post(CGEvent(mouseEventSource: src, mouseType: .rightMouseUp, mouseCursorPosition: q, mouseButton: .right))
            done(true)
        }
    }

    static func hover(at p: CGPoint) {
        guard let src = CGEventSource(stateID: .hidSystemState) else { return }
        post(CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left))
    }

    static func drag(from: CGPoint, to: CGPoint, element: AXUIElement?, app bundleID: String,
                     abortCheck: @escaping () -> Bool, completion: @escaping (Bool) -> Void) {
        let done = clearingPlate([from, to], completion)
        bringForward(bundleID, element: element, abortCheck: abortCheck) { pid in
            guard let pid = pid, let a = verifiedPoint(from, element: element, pid: pid),
                  let b = verifiedPoint(to, element: nil, pid: pid) else { return done(false) }
            postDrag(from: a, to: b, abortCheck: abortCheck, completion: done)
        }
    }

    private static func postDrag(from: CGPoint, to: CGPoint,
                                 abortCheck: @escaping () -> Bool, completion: @escaping (Bool) -> Void) {
        guard let src = CGEventSource(stateID: .hidSystemState) else { completion(false); return }
        post(CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: from, mouseButton: .left))
        post(CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: from, mouseButton: .left))

        let steps = 16
        func step(_ i: Int) {
            if AgentModel.shared.stopped || abortCheck() {
                let frac = CGFloat(i) / CGFloat(steps)
                let cur = CGPoint(x: from.x + (to.x - from.x) * frac, y: from.y + (to.y - from.y) * frac)
                post(CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: cur, mouseButton: .left), release: true)
                completion(false)
                return
            }
            if i > steps {
                post(CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: to, mouseButton: .left), release: true)
                completion(true)
                return
            }
            let frac = CGFloat(i) / CGFloat(steps)
            let cur = CGPoint(x: from.x + (to.x - from.x) * frac, y: from.y + (to.y - from.y) * frac)
            DispatchQueue.main.async { AgentModel.shared.pointCursor(cur) }
            post(CGEvent(mouseEventSource: src, mouseType: .leftMouseDragged, mouseCursorPosition: cur, mouseButton: .left))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.018) { step(i + 1) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { step(1) }
    }

    static func clampedScrollStep(_ delta: Double, ticks: Int) -> Int32 {
        guard delta.isFinite, ticks > 0 else { return 0 }
        let perTick = (delta / Double(ticks)).rounded()
        return Int32(min(max(perTick, -32_000), 32_000))
    }

    static func scroll(at p: CGPoint?, dx: Double, dy: Double, app bundleID: String,
                       abortCheck: @escaping () -> Bool = { false }, completion: @escaping (Bool) -> Void) {
        let done = clearingPlate([p ?? OwnUI.quartz(NSEvent.mouseLocation)], completion)
        bringForward(bundleID, element: nil, mustBeFront: p == nil, abortCheck: abortCheck) { pid in
            guard let pid = pid, let src = CGEventSource(stateID: .hidSystemState) else { done(false); return }
            if p == nil && OwnUI.covers(OwnUI.quartz(NSEvent.mouseLocation)) { done(false); return }   // lands under the real pointer
            if let p = p {
                guard let q = verifiedPoint(p, element: nil, pid: pid) else { done(false); return }
                post(CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: q, mouseButton: .left))
            }
            let ticks = 6
            let stepY = clampedScrollStep(dy == 0 && dx == 0 ? -360 : dy, ticks: ticks)
            let stepX = clampedScrollStep(dx, ticks: ticks)
            func tick(_ i: Int) {
                if AgentModel.shared.stopped || abortCheck() { done(false); return }
                if i >= ticks { done(true); return }
                if let ev = CGEvent(scrollWheelEvent2Source: src, units: .pixel, wheelCount: 2, wheel1: stepY, wheel2: stepX, wheel3: 0) {
                    post(ev)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { tick(i + 1) }
            }
            tick(0)
        }
    }

    /// Text in pieces of at most 16 UTF-16 units. Characters are kept whole (no split surrogate pairs), and a piece
    /// ends after Tab or a newline so focus is checked again before anything lands in the next field.
    private static func chunks(_ text: String) -> [[UniChar]] {
        var out: [[UniChar]] = [], current: [UniChar] = []
        for ch in text {
            let units = Array(String(ch).utf16)
            if !current.isEmpty && current.count + units.count > 16 { out.append(current); current = [] }
            current += units
            if ch == "\t" || ch.isNewline { out.append(current); current = [] }
        }
        if !current.isEmpty { out.append(current) }
        return out
    }

    /// One chunk per run-loop turn, so Stop, Esc and mouse yield can interrupt. `completion` is called exactly once.
    static func typeText(_ text: String, into el: AXUIElement?, at p: CGPoint?, app bundleID: String,
                         onTextPosted: (() -> Void)? = nil,
                         abortCheck: @escaping () -> Bool, completion: @escaping (Bool) -> Void) {
        bringForward(bundleID, element: el, mustBeFront: true, abortCheck: abortCheck) { pid in
            guard let pid = pid, el.map({ AX.isSecure($0) }) != true, el.map({ AX.pid($0) }) != getpid(),
                  let src = CGEventSource(stateID: .hidSystemState) else { completion(false); return }
            let pieces = chunks(text)
            func send(_ i: Int) {
                guard i < pieces.count else { completion(true); return }
                guard !AgentModel.shared.stopped, !abortCheck(), verifyTargetStillFrontmost(pid), !OwnUI.receivesKeys,
                      !AX.focusedIsSecure(pid: pid) else { completion(false); return }
                var chunk = pieces[i]
                if let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true),
                   let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false) {
                    down.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
                    up.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
                    post(down)
                    post(up)
                    onTextPosted?()
                }
                // Give focus time to move after Tab / newline before the next check.
                let movesFocus = chunk.last.map { $0 == 9 || $0 == 10 || $0 == 13 } ?? false
                DispatchQueue.main.asyncAfter(deadline: .now() + (movesFocus ? 0.08 : 0.008)) { send(i + 1) }
            }
            let start = { (delay: Double) in DispatchQueue.main.asyncAfter(deadline: .now() + delay) { send(0) } }
            if let el = el {
                _ = AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            }
            guard let p = p else { start(0.03); return }
            click(el, at: p, app: bundleID, abortCheck: abortCheck) { ok in
                guard ok else { completion(false); return }
                start(0.09)
            }
        }
    }

    static func pressKey(_ text: String, app bundleID: String,
                         abortCheck: @escaping () -> Bool, completion: @escaping (Bool) -> Void) {
        guard let combo = KeyCombo(text), let code = combo.code else { completion(false); return }
        bringForward(bundleID, element: nil, mustBeFront: true, abortCheck: abortCheck) { pid in
            guard let pid = pid, !(combo.entersText && AX.focusedIsSecure(pid: pid)),
                  let src = CGEventSource(stateID: .hidSystemState),
                  let down = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true),
                  let up = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false) else { completion(false); return }
            var flags: CGEventFlags = []
            if combo.cmd { flags.insert(.maskCommand) }
            if combo.shift { flags.insert(.maskShift) }
            if combo.alt { flags.insert(.maskAlternate) }
            if combo.ctrl { flags.insert(.maskControl) }
            down.flags = flags
            up.flags = flags
            // Plain Return / Esc are also our own confirm / cancel hotkeys: send them straight to the app.
            let direct: pid_t? = !combo.hasModifiers && (combo.key == "return" || combo.key == "esc") ? pid : nil
            guard direct != nil || !OwnUI.receivesKeys else { completion(false); return }
            post(down, toPid: direct)
            post(up, toPid: direct)
            completion(true)
        }
    }
}
