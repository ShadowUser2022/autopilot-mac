import AppKit
import ApplicationServices
import CoreMedia
import Foundation
import ScreenCaptureKit

/// Identifies the single window or application Autopilot is locked to.
struct ScopeTarget: Equatable {
    enum Mode: String, Equatable {
        case window = "window"
        case app = "app"
    }

    let mode: Mode
    let pid: pid_t
    let bundleID: String
    let appName: String
    var windowTitle: String
    let windowID: CGWindowID?

    var shortTitle: String {
        if mode == .app { return appName }
        let trimmed = windowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return "\(appName) (Window #\(windowID ?? 0))"
        }
        let clipped = trimmed.count > 28 ? String(trimmed.prefix(27)) + "…" : trimmed
        return "\(appName) — \(clipped)"
    }
}

/// Enforces a hard single-window or single-app boundary across vision, AX, clicks, and keys.
final class ScopeLock: ObservableObject {
    static let shared = ScopeLock()

    struct WindowSnapshot {
        let windowID: CGWindowID
        let ownerPID: pid_t
        let layer: Int
        let title: String
        let bounds: CGRect
        let alpha: Double
        var ownerName: String = ""
    }

    @Published private(set) var activeScope: ScopeTarget?

    private let stateLock = NSLock()
    private var _scope: ScopeTarget?
    private var coordinatorBox: AnyObject?

    private init() {}

    var current: ScopeTarget? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _scope
    }

    var isLocked: Bool { current != nil }

    var statusDict: [String: Any] {
        guard let s = current else { return ["locked": false] }
        return [
            "locked": true,
            "mode": s.mode.rawValue,
            "pid": Int(s.pid),
            "bundleId": s.bundleID,
            "app": s.appName,
            "window": s.windowTitle,
            "windowId": Int(s.windowID ?? 0),
            "shortTitle": s.shortTitle,
            "alive": isTargetAlive(s)
        ]
    }

    @available(macOS 14.0, *)
    private var coordinator: SharingSessionCoordinator {
        if let existing = coordinatorBox as? SharingSessionCoordinator {
            return existing
        }
        let created = SharingSessionCoordinator()
        coordinatorBox = created
        return created
    }

    private func setScope(_ target: ScopeTarget?) {
        stateLock.lock()
        let oldPID = _scope?.pid
        _scope = target
        stateLock.unlock()
        if oldPID != target?.pid {
            Biometric.revokeGrace()
        }

        let applyUI = { [weak self] in
            self?.activeScope = target
            if !AgentModel.shared.stopped {
                AgentModel.shared.status = target.map { "Locked: \($0.shortTitle)" } ?? "Idle"
            }
        }
        if Thread.isMainThread {
            applyUI()
        } else {
            DispatchQueue.main.async(execute: applyUI)
        }
    }

    fileprivate func applyPickerTarget(_ target: ScopeTarget) {
        setScope(target)
    }

    fileprivate func clearOnStreamStop() {
        setScope(nil)
    }

    // MARK: - Public Lock / Unlock Controls

    func presentSystemPicker() -> [String: Any] {
        guard #available(macOS 14.0, *) else {
            return ["ok": false, "error": "macOS 14+ required for SCContentSharingPicker."]
        }
        if !CGPreflightScreenCaptureAccess() {
            CGRequestScreenCaptureAccess()
            return ["ok": false, "error": "Allow Screen Recording for Autopilot in System Settings > Privacy & Security first."]
        }
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            self.coordinator.presentPicker()
        }
        return ["ok": true, "presenting": true]
    }

    func lockToFrontWindow() -> [String: Any] {
        guard let app = FrontApp.visibleOrFrontmost(), app.processIdentifier != getpid() else {
            return ["ok": false, "error": "No frontmost application to lock."]
        }
        let appWins = Self.onScreenWindows().filter { $0.ownerPID == app.processIdentifier }
        guard let win = Self.pickMainWindow(from: appWins) else {
            return ["ok": false, "error": "\(app.localizedName ?? "App") has no visible window to lock."]
        }
        let target = ScopeTarget(
            mode: .window,
            pid: app.processIdentifier,
            bundleID: app.bundleIdentifier ?? "",
            appName: app.localizedName ?? "App",
            windowTitle: win.title,
            windowID: win.windowID
        )
        setScope(target)
        if #available(macOS 14.0, *) {
            coordinator.attachProgrammaticStream(target: target)
        }
        return ["ok": true, "scopeLock": statusDict]
    }

    func lockToApp(name: String, windowTitleSubstring: String? = nil) -> [String: Any] {
        let raw = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            return ["ok": false, "error": "Missing app name."]
        }
        let q = raw.lowercased()
        let running = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0.processIdentifier != getpid()
        }
        guard let app = running.first(where: { ($0.localizedName ?? "").lowercased() == q || ($0.bundleIdentifier ?? "").lowercased() == q })
            ?? running.first(where: { ($0.localizedName ?? "").lowercased().hasPrefix(q) })
            ?? running.first(where: { ($0.localizedName ?? "").lowercased().contains(q) || ($0.bundleIdentifier ?? "").lowercased().contains(q) }) else {
            return ["ok": false, "error": "App not running: \(name)"]
        }

        if let sub = windowTitleSubstring?.trimmingCharacters(in: .whitespacesAndNewlines), !sub.isEmpty {
            let appWins = Self.onScreenWindows().filter { $0.ownerPID == app.processIdentifier && $0.layer == 0 }
            var matched: WindowSnapshot? = Self.pickMainWindow(from: appWins, matchingTitle: sub)
            var resolvedTitle = matched?.title ?? ""

            if matched == nil, AX.trusted {
                let root = AXUIElementCreateApplication(app.processIdentifier)
                var ref: CFTypeRef?
                if AXUIElementCopyAttributeValue(root, kAXWindowsAttribute as CFString, &ref) == .success,
                   let axWins = ref as? [AXUIElement] {
                    for axW in axWins {
                        let t = AX.string(axW, kAXTitleAttribute) ?? ""
                        guard t.localizedCaseInsensitiveContains(sub), let f = AX.frame(axW) else { continue }
                        if let byFrame = appWins.first(where: {
                            abs($0.bounds.origin.x - f.origin.x) <= 16 &&
                            abs($0.bounds.origin.y - f.origin.y) <= 16 &&
                            abs($0.bounds.width - f.width) <= 16 &&
                            abs($0.bounds.height - f.height) <= 16
                        }) {
                            matched = byFrame
                            resolvedTitle = t
                            break
                        }
                    }
                }
            }

            guard let win = matched else {
                return ["ok": false, "error": "No window matching “\(sub)” in \(app.localizedName ?? name)."]
            }
            let target = ScopeTarget(
                mode: .window,
                pid: app.processIdentifier,
                bundleID: app.bundleIdentifier ?? "",
                appName: app.localizedName ?? name,
                windowTitle: resolvedTitle.isEmpty ? win.title : resolvedTitle,
                windowID: win.windowID
            )
            setScope(target)
            if #available(macOS 14.0, *) {
                coordinator.attachProgrammaticStream(target: target)
            }
            return ["ok": true, "scopeLock": statusDict]
        }

        let target = ScopeTarget(
            mode: .app,
            pid: app.processIdentifier,
            bundleID: app.bundleIdentifier ?? "",
            appName: app.localizedName ?? name,
            windowTitle: "",
            windowID: nil
        )
        setScope(target)
        if #available(macOS 14.0, *) {
            coordinator.attachProgrammaticStream(target: target)
        }
        return ["ok": true, "scopeLock": statusDict]
    }

    func lockToPID(_ pid: pid_t, preferWindow: Bool = true, windowTitleSubstring: String? = nil) -> [String: Any] {
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated, pid != getpid() else {
            return ["ok": false, "error": "Target process \(pid) is not running."]
        }
        let appWins = Self.onScreenWindows().filter { $0.ownerPID == pid }
        if preferWindow {
            let sub = windowTitleSubstring?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if let win = Self.pickMainWindow(from: appWins, matchingTitle: sub.isEmpty ? nil : sub) {
                let target = ScopeTarget(
                    mode: .window,
                    pid: pid,
                    bundleID: app.bundleIdentifier ?? "",
                    appName: app.localizedName ?? "Chrome Vault",
                    windowTitle: win.title,
                    windowID: win.windowID
                )
                setScope(target)
                if #available(macOS 14.0, *) {
                    coordinator.attachProgrammaticStream(target: target)
                }
                return ["ok": true, "scopeLock": statusDict]
            }
        }
        let target = ScopeTarget(
            mode: .app,
            pid: pid,
            bundleID: app.bundleIdentifier ?? "",
            appName: app.localizedName ?? "Chrome Vault",
            windowTitle: "",
            windowID: nil
        )
        setScope(target)
        if #available(macOS 14.0, *) {
            coordinator.attachProgrammaticStream(target: target)
        }
        return ["ok": true, "scopeLock": statusDict]
    }

    func unlock() {
        if #available(macOS 14.0, *) {
            coordinator.stopStream()
        }
        setScope(nil)
    }

    // MARK: - Window Geometry & Boundary Fence

    static func onScreenWindows() -> [WindowSnapshot] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        return list.compactMap { parseWindowSnapshot($0) }
    }

    private static func parseWindowSnapshot(_ dict: [String: Any]) -> WindowSnapshot? {
        guard let wid = (dict[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
              let pid = (dict[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
              let boundsDict = dict[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: boundsDict) else {
            return nil
        }
        let layer = (dict[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
        let title = dict[kCGWindowName as String] as? String ?? ""
        let alpha = (dict[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
        let ownerName = dict[kCGWindowOwnerName as String] as? String ?? ""
        return WindowSnapshot(
            windowID: CGWindowID(wid),
            ownerPID: pid_t(pid),
            layer: layer,
            title: title,
            bounds: bounds,
            alpha: alpha,
            ownerName: ownerName
        )
    }

    func liveWindowBounds(for scope: ScopeTarget? = nil) -> CGRect? {
        guard let s = scope ?? current, s.mode == .window, let wid = s.windowID else { return nil }
        guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], wid) as? [[String: Any]],
              let dict = list.first else {
            return nil
        }
        if (dict[kCGWindowIsOnscreen as String] as? Bool) == false {
            return nil
        }
        guard let boundsDict = dict[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: boundsDict),
              bounds.width > 4, bounds.height > 4 else {
            return nil
        }
        return bounds
    }

    func isTargetAlive(_ scope: ScopeTarget? = nil) -> Bool {
        guard let s = scope ?? current else { return true }
        guard let app = NSRunningApplication(processIdentifier: s.pid), !app.isTerminated else {
            return false
        }
        if s.mode == .window {
            return liveWindowBounds(for: s) != nil
        }
        return true
    }

    static let browserBundleIDs: Set<String> = [
        "com.apple.safari", "com.google.chrome", "com.brave.browser",
        "org.chromium.chromium", "company.thebrowser.browser",
        "com.vivaldi.vivaldi", "org.mozilla.firefox"
    ]

    static func pickMainWindow(from wins: [WindowSnapshot], matchingTitle sub: String? = nil) -> WindowSnapshot? {
        let candidates = wins.filter { $0.layer == 0 && $0.bounds.width > 40 && $0.bounds.height > 40 && $0.alpha > 0.01 }
        if let sub = sub?.trimmingCharacters(in: .whitespacesAndNewlines), !sub.isEmpty {
            let titled = candidates.filter { $0.title.localizedCaseInsensitiveContains(sub) }
            if !titled.isEmpty {
                let largeTitled = titled.filter { $0.bounds.width >= 240 && $0.bounds.height >= 180 }
                return largeTitled.first ?? titled.max(by: { ($0.bounds.width * $0.bounds.height) < ($1.bounds.width * $1.bounds.height) })
            }
        }
        let substantial = candidates.filter { $0.bounds.width >= 260 && $0.bounds.height >= 180 }
        return substantial.first ?? candidates.max(by: { ($0.bounds.width * $0.bounds.height) < ($1.bounds.width * $1.bounds.height) })
    }

    func primaryBounds(for scope: ScopeTarget? = nil) -> CGRect? {
        guard let s = scope ?? current else { return nil }
        if s.mode == .window { return liveWindowBounds(for: s) }
        let appWins = Self.onScreenWindows().filter { $0.ownerPID == s.pid && $0.layer == 0 && $0.alpha > 0.01 }
        return Self.pickMainWindow(from: appWins)?.bounds
    }

    func runningLockableApps() -> [NSRunningApplication] {
        var seen = Set<pid_t>()
        return NSWorkspace.shared.runningApplications.filter { app in
            guard app.processIdentifier != getpid(),
                  app.activationPolicy == .regular || app.bundleIdentifier == "com.apple.finder",
                  !(app.localizedName ?? "").isEmpty else { return false }
            return seen.insert(app.processIdentifier).inserted
        }.sorted { ($0.localizedName ?? "") < ($1.localizedName ?? "") }
    }

    func isLockedToBrowser(_ scope: ScopeTarget? = nil) -> Bool {
        guard let s = scope ?? current else { return false }
        return Self.browserBundleIDs.contains(s.bundleID.lowercased())
    }

    func matchesLockedApp(_ requestedName: String?, scope: ScopeTarget? = nil) -> Bool {
        guard let s = scope ?? current else { return true }
        let raw = (requestedName ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if raw.isEmpty { return true }
        let aliases: [String: String] = ["fcp": "final cut", "ae": "after effects", "pr": "premiere", "ps": "photoshop"]
        let q = aliases[raw] ?? raw
        let appLower = s.appName.lowercased()
        let bundleLower = s.bundleID.lowercased()
        return appLower == q || appLower.contains(q) || q.contains(appLower) || (!bundleLower.isEmpty && bundleLower.contains(q))
    }

    private static let ignoredSystemOwners: Set<String> = [
        "Window Server", "Dock", "Control Center", "SystemUIServer", "Notification Center", "Wallpaper", "Spotlight"
    ]

    /// Validates that `pt` lies inside the locked app/window's own bounds even when another app window is currently in front (used ONLY for non-CGEvent Safari DOM JS execution, which executes inside Safari's tab memory and cannot hit foreground windows).
    func validateInAppBounds(_ pt: CGPoint, targetAppPID: pid_t?, scope overrideScope: ScopeTarget? = nil, windowList overrideWindows: [WindowSnapshot]? = nil) -> (ok: Bool, reason: String) {
        guard let s = overrideScope ?? current else { return (true, "unlocked") }
        if overrideWindows == nil && !isTargetAlive(s) {
            return (false, "Locked target “\(s.shortTitle)” is closed or off-screen.")
        }
        if let tpid = targetAppPID, tpid != s.pid {
            return (false, "Target app does not match locked scope “\(s.shortTitle)”.")
        }
        let wins = (overrideWindows ?? Self.onScreenWindows()).filter {
            $0.ownerPID == s.pid && $0.alpha > 0.01 && $0.layer == 0
        }
        switch s.mode {
        case .window:
            guard let wid = s.windowID, let w = wins.first(where: { $0.windowID == wid }) else {
                return (false, "Locked Safari window is not on screen.")
            }
            return w.bounds.contains(pt)
                ? (true, "ok")
                : (false, "Point (\(Int(pt.x)), \(Int(pt.y))) is outside locked window “\(s.shortTitle)”.")
        case .app:
            return wins.contains(where: { $0.bounds.contains(pt) })
                ? (true, "ok")
                : (false, "Point (\(Int(pt.x)), \(Int(pt.y))) is outside locked app “\(s.appName)”.")
        }
    }

    func validatePoint(_ pt: CGPoint, scope overrideScope: ScopeTarget? = nil, windowList overrideWindows: [WindowSnapshot]? = nil) -> (ok: Bool, reason: String) {
        guard let s = overrideScope ?? current else { return (true, "unlocked") }
        if overrideWindows == nil && !isTargetAlive(s) {
            return (false, "Locked target “\(s.shortTitle)” is closed or off-screen.")
        }

        let myPID = getpid()
        let wins = (overrideWindows ?? Self.onScreenWindows()).filter { w in
            guard w.ownerPID != myPID, w.alpha > 0.01, w.layer >= 0 else { return false }
            if w.ownerPID == s.pid {
                return w.layer < 500
            }
            if Self.ignoredSystemOwners.contains(w.ownerName) { return false }
            return w.layer < 20
        }

        switch s.mode {
        case .window:
            guard let wid = s.windowID, let lockedWin = wins.first(where: { $0.windowID == wid }) else {
                return (false, "Locked window is not visible on screen.")
            }
            guard let top = wins.first(where: { $0.bounds.contains(pt) }) else {
                return (false, "Point (\(Int(pt.x)), \(Int(pt.y))) is outside locked window “\(s.shortTitle)”.")
            }
            if top.ownerPID != s.pid {
                return (false, "Point (\(Int(pt.x)), \(Int(pt.y))) is occluded by another app (PID \(top.ownerPID)).")
            }
            if top.layer == 0 && top.windowID != wid {
                return (false, "Point (\(Int(pt.x)), \(Int(pt.y))) belongs to another window of \(s.appName).")
            }
            if top.layer == 0 && !lockedWin.bounds.contains(pt) {
                return (false, "Point is outside locked window bounds.")
            }
            return (true, "ok")

        case .app:
            if let top = wins.first(where: { $0.bounds.contains(pt) }) {
                return top.ownerPID == s.pid
                    ? (true, "ok")
                    : (false, "Point (\(Int(pt.x)), \(Int(pt.y))) belongs to another app.")
            }
            if pt.y <= 45 && overrideWindows == nil && NSWorkspace.shared.frontmostApplication?.processIdentifier == s.pid {
                return (true, "ok")
            }
            return (false, "Point (\(Int(pt.x)), \(Int(pt.y))) is outside locked app “\(s.appName)”.")
        }
    }

    func validateAction(_ action: AgentAction, targetAppPID: pid_t?, scope overrideScope: ScopeTarget? = nil, windowList overrideWindows: [WindowSnapshot]? = nil) -> (ok: Bool, reason: String) {
        guard let s = overrideScope ?? current else { return (true, "unlocked") }
        if overrideWindows == nil && !isTargetAlive(s) {
            return (false, "Locked target “\(s.shortTitle)” is closed or off-screen.")
        }
        if let tpid = targetAppPID, tpid != s.pid {
            return (false, "Target app does not match locked scope “\(s.shortTitle)”.")
        }

        if action.kind == .key {
            let norm = action.text.lowercased()
                .split(whereSeparator: { $0 == "+" || $0 == " " || $0 == "-" })
                .map(String.init)
                .joined(separator: "+")
            let globalBlocked: Set<String> = [
                "cmd+tab", "command+tab", "cmd+shift+tab",
                "cmd+space", "command+space",
                "ctrl+up", "ctrl+down", "ctrl+left", "ctrl+right",
                "f11", "cmd+alt+esc", "cmd+option+esc", "command+option+escape"
            ]
            if globalBlocked.contains(norm) {
                return (false, "Global shortcut \(action.text) is blocked under Scope Lock.")
            }
            if s.mode == .window && (norm == "cmd+q" || norm == "command+q" || norm == "cmd+h" || norm == "command+h") {
                return (false, "App-wide shortcut \(action.text) is blocked in single-window lock.")
            }
        }

        switch action.kind {
        case .click, .doubleClick, .rightClick, .hover:
            if let p = action.point {
                let c = validatePoint(p, scope: s, windowList: overrideWindows)
                if !c.ok { return c }
            } else if action.pick == nil {
                return (false, "Missing target point under Scope Lock.")
            }
        case .drag:
            guard let p1 = action.point, let p2 = action.toPoint else {
                return (false, "Drag requires start and end points.")
            }
            let c1 = validatePoint(p1, scope: s, windowList: overrideWindows)
            if !c1.ok { return c1 }
            let c2 = validatePoint(p2, scope: s, windowList: overrideWindows)
            if !c2.ok { return c2 }
        case .scroll, .type:
            if let p = action.point {
                let c = validatePoint(p, scope: s, windowList: overrideWindows)
                if !c.ok { return c }
            }
        case .key, .wait, .done, .askUser:
            break
        }
        return (true, "ok")
    }

    func matchingAXWindow(in appRoot: AXUIElement, scope: ScopeTarget? = nil) -> AXUIElement? {
        guard let s = scope ?? current, s.mode == .window, let targetRect = liveWindowBounds(for: s) else {
            return nil
        }
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appRoot, kAXWindowsAttribute as CFString, &ref) == .success,
              let wins = ref as? [AXUIElement] else {
            return nil
        }
        var best: AXUIElement?
        var bestDelta = CGFloat.greatestFiniteMagnitude
        for w in wins {
            guard let f = AX.frame(w) else { continue }
            let dx = abs(f.origin.x - targetRect.origin.x)
            let dy = abs(f.origin.y - targetRect.origin.y)
            let dw = abs(f.width - targetRect.width)
            let dh = abs(f.height - targetRect.height)
            if dx <= 16 && dy <= 16 && dw <= 16 && dh <= 16 {
                let total = dx + dy + dw + dh
                if total < bestDelta {
                    bestDelta = total
                    best = w
                }
            }
        }
        return best
    }
}

// MARK: - macOS 14+ SCContentSharingPicker + Keep-Alive SCStream

@available(macOS 14.0, *)
private final class SharingSessionCoordinator: NSObject, SCContentSharingPickerObserver, SCStreamDelegate, SCStreamOutput {
    private var stream: SCStream?
    private let sampleQueue = DispatchQueue(label: "autopilot.scopelock.stream")

    func presentPicker() {
        let picker = SCContentSharingPicker.shared
        var cfg = SCContentSharingPickerConfiguration()
        cfg.allowedPickerModes = [.singleWindow, .singleApplication]
        cfg.allowsChangingSelectedContent = true
        cfg.excludedBundleIDs = [Bundle.main.bundleIdentifier ?? "local.autopilot-mac"]
        picker.defaultConfiguration = cfg
        picker.maximumStreamCount = 1
        picker.add(self)
        picker.isActive = true
        if let s = stream {
            picker.setConfiguration(cfg, for: s)
            picker.present(for: s, using: .window)
        } else {
            picker.present(using: .window)
        }
    }

    func startOrUpdateStream(with filter: SCContentFilter) {
        if let s = stream {
            Task { try? await s.updateContentFilter(filter) }
            return
        }
        let scCfg = SCStreamConfiguration()
        scCfg.width = 320
        scCfg.height = 200
        scCfg.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        scCfg.queueDepth = 1
        scCfg.showsCursor = false

        let s = SCStream(filter: filter, configuration: scCfg, delegate: self)
        try? s.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        stream = s
        SCContentSharingPicker.shared.isActive = true
        SCContentSharingPicker.shared.add(self)
        Task { try? await s.startCapture() }
    }

    func attachProgrammaticStream(target: ScopeTarget) {
        guard CGPreflightScreenCaptureAccess() else { return }
        Task {
            guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else {
                return
            }
            if target.mode == .window, let wid = target.windowID,
               let scWin = content.windows.first(where: { $0.windowID == wid }) {
                let filter = SCContentFilter(desktopIndependentWindow: scWin)
                await MainActor.run { self.startOrUpdateStream(with: filter) }
            } else if target.mode == .app,
                      let scApp = content.applications.first(where: { $0.processID == target.pid }),
                      let d = content.displays.first {
                let filter = SCContentFilter(display: d, including: [scApp], exceptingWindows: [])
                await MainActor.run { self.startOrUpdateStream(with: filter) }
            }
        }
    }

    func stopStream() {
        let s = stream
        stream = nil
        SCContentSharingPicker.shared.isActive = false
        if let s = s {
            Task { try? await s.stopCapture() }
        }
    }

    func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        if self.stream == nil {
            picker.isActive = false
        }
    }

    func contentSharingPickerStartDidFailWithError(_ error: any Error) {
        DispatchQueue.main.async {
            AgentModel.shared.status = "Picker failed: \(error.localizedDescription)"
        }
    }

    func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        var resolved: ScopeTarget?

        if #available(macOS 15.2, *) {
            if let w = filter.includedWindows.first, let owner = w.owningApplication {
                resolved = ScopeTarget(
                    mode: .window,
                    pid: owner.processID,
                    bundleID: owner.bundleIdentifier,
                    appName: owner.applicationName,
                    windowTitle: w.title ?? "",
                    windowID: w.windowID
                )
            } else if let a = filter.includedApplications.first {
                resolved = ScopeTarget(
                    mode: .app,
                    pid: a.processID,
                    bundleID: a.bundleIdentifier,
                    appName: a.applicationName,
                    windowTitle: "",
                    windowID: nil
                )
            }
        }

        if resolved == nil {
            let targetRect = filter.contentRect
            let myPID = getpid()
            let candidates = ScopeLock.onScreenWindows().filter { $0.ownerPID != myPID && $0.layer == 0 }
            if let match = candidates.min(by: {
                let d0 = abs($0.bounds.origin.x - targetRect.origin.x) + abs($0.bounds.origin.y - targetRect.origin.y) +
                         abs($0.bounds.width - targetRect.width) + abs($0.bounds.height - targetRect.height)
                let d1 = abs($1.bounds.origin.x - targetRect.origin.x) + abs($1.bounds.origin.y - targetRect.origin.y) +
                         abs($1.bounds.width - targetRect.width) + abs($1.bounds.height - targetRect.height)
                return d0 < d1
            }) {
                let delta = abs(match.bounds.width - targetRect.width) + abs(match.bounds.height - targetRect.height)
                if delta <= 16, let app = NSRunningApplication(processIdentifier: match.ownerPID) {
                    resolved = ScopeTarget(
                        mode: .window,
                        pid: match.ownerPID,
                        bundleID: app.bundleIdentifier ?? "",
                        appName: app.localizedName ?? "App",
                        windowTitle: match.title,
                        windowID: match.windowID
                    )
                }
            }
        }

        DispatchQueue.main.async {
            if let t = resolved {
                self.startOrUpdateStream(with: filter)
                ScopeLock.shared.applyPickerTarget(t)
            }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        DispatchQueue.main.async {
            guard stream === self.stream else { return }
            self.stream = nil
            SCContentSharingPicker.shared.isActive = false
            AgentLoop.shared.cancel()
            ScopeLock.shared.clearOnStreamStop()
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {}
}
