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

/// Full SkyDive mouse & keyboard execution via Accessibility and CGEvent.
enum ActionRunner {
    static let syntheticTag: Int64 = 0x4150_4D43   // "APMC"
    private(set) static var lastSyntheticAt: Date = .distantPast

    private static func post(_ ev: CGEvent?) {
        guard let ev = ev, !AgentModel.shared.stopped else { return }
        ev.setIntegerValueField(.eventSourceUserData, value: syntheticTag)
        lastSyntheticAt = Date()
        ev.post(tap: .cghidEventTap)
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
        app.activate()
    }

    static func isElementEnabled(_ el: AXUIElement?) -> Bool {
        guard let el = el else { return true }
        var ref: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, kAXEnabledAttribute as CFString, &ref) == .success,
           let flag = ref as? Bool {
            return flag
        }
        return true
    }

    private static func verifyTargetStillFrontmost(_ expectedPID: pid_t?) -> Bool {
        guard let expected = expectedPID else { return true }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == expected
    }

    static func execute(_ action: AgentAction,
                        element: AXUIElement?,
                        appBundleID: String,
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
        if action.kind == .key {
            let norm = action.text.lowercased().split(whereSeparator: { $0 == "+" || $0 == " " || $0 == "-" }).map(String.init).joined(separator: "+")
            if (norm == "cmd+v" || norm == "command+v") && !Guard.validateClipboardPaste().ok {
                completion(false); return
            }
        }
        switch action.kind {
        case .click:
            click(element, at: action.point, app: appBundleID)
            completion(true)
        case .doubleClick:
            doubleClick(at: action.point, app: appBundleID)
            completion(true)
        case .rightClick:
            rightClick(at: action.point, app: appBundleID)
            completion(true)
        case .hover:
            if let p = action.point { hover(at: p) }
            completion(true)
        case .drag:
            guard let from = action.point, let to = action.toPoint else { completion(false); return }
            drag(from: from, to: to, app: appBundleID, abortCheck: abortCheck, completion: completion)
        case .scroll:
            scroll(at: action.point, dx: action.dx, dy: action.dy, app: appBundleID, completion: completion)
        case .type:
            typeText(action.text, into: element, at: action.point, app: appBundleID, completion: completion)
        case .key:
            completion(pressKey(action.text, app: appBundleID))
        case .wait:
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
                completion(!AgentModel.shared.stopped && !abortCheck())
            }
        case .done, .askUser:
            completion(true)
        }
    }

    static func click(_ el: AXUIElement?, at p: CGPoint?, app bundleID: String) {
        activateApp(bundleID)
        if let el = el, AXUIElementPerformAction(el, kAXPressAction as CFString) == .success { return }
        guard let p = p, let src = CGEventSource(stateID: .hidSystemState) else { return }
        post(CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left))
        post(CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: p, mouseButton: .left))
        post(CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: p, mouseButton: .left))
    }

    static func doubleClick(at p: CGPoint?, app bundleID: String) {
        activateApp(bundleID)
        guard let p = p, let src = CGEventSource(stateID: .hidSystemState) else { return }
        post(CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left))
        for clickState in [Int64(1), Int64(2)] {
            if let down = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: p, mouseButton: .left) {
                down.setIntegerValueField(.mouseEventClickState, value: clickState)
                post(down)
            }
            if let up = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: p, mouseButton: .left) {
                up.setIntegerValueField(.mouseEventClickState, value: clickState)
                post(up)
            }
        }
    }

    static func rightClick(at p: CGPoint?, app bundleID: String) {
        activateApp(bundleID)
        guard let p = p, let src = CGEventSource(stateID: .hidSystemState) else { return }
        post(CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .right))
        post(CGEvent(mouseEventSource: src, mouseType: .rightMouseDown, mouseCursorPosition: p, mouseButton: .right))
        post(CGEvent(mouseEventSource: src, mouseType: .rightMouseUp, mouseCursorPosition: p, mouseButton: .right))
    }

    static func hover(at p: CGPoint) {
        guard let src = CGEventSource(stateID: .hidSystemState) else { return }
        post(CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left))
    }

    static func drag(from: CGPoint, to: CGPoint, app bundleID: String,
                     abortCheck: @escaping () -> Bool, completion: @escaping (Bool) -> Void) {
        activateApp(bundleID)
        guard let src = CGEventSource(stateID: .hidSystemState) else { completion(false); return }
        post(CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: from, mouseButton: .left))
        post(CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: from, mouseButton: .left))

        let steps = 16
        func step(_ i: Int) {
            if AgentModel.shared.stopped || abortCheck() {
                let frac = CGFloat(i) / CGFloat(steps)
                let cur = CGPoint(x: from.x + (to.x - from.x) * frac, y: from.y + (to.y - from.y) * frac)
                post(CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: cur, mouseButton: .left))
                completion(false)
                return
            }
            if i > steps {
                post(CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: to, mouseButton: .left))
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

    static func scroll(at p: CGPoint?, dx: Double, dy: Double, app bundleID: String, completion: @escaping (Bool) -> Void) {
        activateApp(bundleID)
        guard let src = CGEventSource(stateID: .hidSystemState) else { completion(false); return }
        if let p = p {
            post(CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left))
        }
        let ticks = 6
        let stepY = Int32((dy == 0 && dx == 0 ? -360 : dy) / Double(ticks))
        let stepX = Int32(dx / Double(ticks))
        func tick(_ i: Int) {
            if AgentModel.shared.stopped { completion(false); return }
            if i >= ticks { completion(true); return }
            if let ev = CGEvent(scrollWheelEvent2Source: src, units: .pixel, wheelCount: 2, wheel1: stepY, wheel2: stepX, wheel3: 0) {
                post(ev)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { tick(i + 1) }
        }
        tick(0)
    }

    static func typeText(_ text: String, into el: AXUIElement?, at p: CGPoint?, app bundleID: String, completion: @escaping (Bool) -> Void) {
        activateApp(bundleID)
        let expectedPID: pid_t? = ScopeLock.shared.current?.pid
            ?? (bundleID.isEmpty ? nil : NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bundleID })?.processIdentifier)
        if let el = el {
            _ = AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        }
        if let p = p {
            click(el, at: p, app: bundleID)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + (p != nil ? 0.09 : 0.03)) {
            guard !AgentModel.shared.stopped,
                  verifyTargetStillFrontmost(expectedPID),
                  let src = CGEventSource(stateID: .hidSystemState) else { completion(false); return }
            let utf16 = Array(text.utf16)
            var idx = 0
            while idx < utf16.count {
                if AgentModel.shared.stopped || !verifyTargetStillFrontmost(expectedPID) { completion(false); return }
                let end = min(idx + 16, utf16.count)
                var chunk = Array(utf16[idx..<end])
                if let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true),
                   let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false) {
                    down.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
                    up.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
                    post(down)
                    post(up)
                }
                idx = end
                Thread.sleep(forTimeInterval: 0.008)
            }
            completion(true)
        }
    }

    @discardableResult
    static func pressKey(_ combo: String, app bundleID: String) -> Bool {
        activateApp(bundleID)
        let expectedPID: pid_t? = ScopeLock.shared.current?.pid
            ?? (bundleID.isEmpty ? nil : NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bundleID })?.processIdentifier)
        if expectedPID != nil && !verifyTargetStillFrontmost(expectedPID) {
            Thread.sleep(forTimeInterval: 0.03)
        }
        guard verifyTargetStillFrontmost(expectedPID) else { return false }
        let parts = combo.lowercased().split(whereSeparator: { $0 == "+" || $0 == " " || $0 == "-" }).map(String.init)
        var flags: CGEventFlags = []
        var keyToken = ""
        for p in parts {
            switch p {
            case "cmd", "command": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "alt", "opt", "option": flags.insert(.maskAlternate)
            case "ctrl", "control": flags.insert(.maskControl)
            default: keyToken = p
            }
        }
        guard let code = keyCode(for: keyToken), let src = CGEventSource(stateID: .hidSystemState) else { return false }
        if let down = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true),
           let up = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false) {
            down.flags = flags
            up.flags = flags
            post(down)
            post(up)
            return true
        }
        return false
    }

    private static func keyCode(for token: String) -> CGKeyCode? {
        let map: [String: Int] = [
            "return": kVK_Return, "enter": kVK_Return, "esc": kVK_Escape, "escape": kVK_Escape,
            "tab": kVK_Tab, "space": kVK_Space, "delete": kVK_Delete, "backspace": kVK_Delete,
            "forwarddelete": kVK_ForwardDelete, "left": kVK_LeftArrow, "right": kVK_RightArrow,
            "up": kVK_UpArrow, "down": kVK_DownArrow, "home": kVK_Home, "end": kVK_End,
            "pageup": kVK_PageUp, "pagedown": kVK_PageDown,
            "f1": kVK_F1, "f2": kVK_F2, "f3": kVK_F3, "f4": kVK_F4, "f5": kVK_F5, "f6": kVK_F6,
            "f7": kVK_F7, "f8": kVK_F8, "f9": kVK_F9, "f10": kVK_F10, "f11": kVK_F11, "f12": kVK_F12,
            "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E,
            "f": kVK_ANSI_F, "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J,
            "k": kVK_ANSI_K, "l": kVK_ANSI_L, "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O,
            "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T,
            "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X, "y": kVK_ANSI_Y,
            "z": kVK_ANSI_Z, "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3,
            "4": kVK_ANSI_4, "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8,
            "9": kVK_ANSI_9, "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, "[": kVK_ANSI_LeftBracket,
            "]": kVK_ANSI_RightBracket, "/": kVK_ANSI_Slash, ".": kVK_ANSI_Period,
            ",": kVK_ANSI_Comma, ";": kVK_ANSI_Semicolon, "'": kVK_ANSI_Quote, "`": kVK_ANSI_Grave
        ]
        return map[token].map { CGKeyCode($0) }
    }
}
