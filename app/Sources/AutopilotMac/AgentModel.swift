import AppKit
import SwiftUI
import Combine

struct AppAccessPrompt: Equatable {
    var appName: String
    var selectedApps: [String]
    var isDefaultApp: Bool
    let isManualPicker: Bool
    var remainingSeconds: Int
    var totalSeconds: Int
    var makeDefault: Bool = false
    var graceSeconds: Int = 0
    var additiveSession: Bool = true
    var reasonNote: String = ""

    init(
        appName: String,
        selectedApps: [String]? = nil,
        isDefaultApp: Bool,
        isManualPicker: Bool,
        remainingSeconds: Int,
        totalSeconds: Int,
        makeDefault: Bool = false,
        graceSeconds: Int = 0,
        additiveSession: Bool = true,
        reasonNote: String = ""
    ) {
        self.appName = appName
        self.selectedApps = (selectedApps?.isEmpty == false) ? selectedApps! : [appName]
        self.isDefaultApp = isDefaultApp
        self.isManualPicker = isManualPicker
        self.remainingSeconds = remainingSeconds
        self.totalSeconds = totalSeconds
        self.makeDefault = makeDefault
        self.graceSeconds = graceSeconds
        self.additiveSession = additiveSession
        self.reasonNote = reasonNote
    }
}

enum AccessGateDecision: Equatable {
    case allowImmediately
    case promptAutoAllow(appName: String, seconds: Int)
    case promptRequireTouchID(appName: String, timeoutSeconds: Int)
    case deny(String)
}

/// Owns the overlay, the second cursor and the local control server.
/// STOP is the emergency brake: cancels everything pending, hides the cursor and
/// refuses new commands until you press Resume.
final class AgentModel: ObservableObject {
    static let shared = AgentModel()

    @Published var cursorVisible = false {
        didSet { if !syncing { cursorVisible ? cursor?.show() : cursor?.hide() } }
    }
    // Settings (remembered between launches)
    @Published var sizeIndex = UserDefaults.standard.object(forKey: "sizeIndex") as? Int ?? Theme.defaultSize {
        didSet { UserDefaults.standard.set(sizeIndex, forKey: "sizeIndex"); applySettings() }
    }
    @Published var showTag = UserDefaults.standard.object(forKey: "showTag") as? Bool ?? Theme.showTag {
        didSet { UserDefaults.standard.set(showTag, forKey: "showTag"); applySettings() }
    }
    @Published var showTopBar = UserDefaults.standard.object(forKey: "showTopBar") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showTopBar, forKey: "showTopBar"); refreshBadgeVisibility() }
    }
    @Published var showHints = UserDefaults.standard.object(forKey: "showHints") as? Bool ?? false {
        didSet { UserDefaults.standard.set(showHints, forKey: "showHints"); refreshBadgeVisibility() }
    }
    @Published var speedIndex = UserDefaults.standard.object(forKey: "speedIndex") as? Int ?? 1 {
        didSet { UserDefaults.standard.set(speedIndex, forKey: "speedIndex"); applySettings() }
    }
    @Published var status = "Idle"
    @Published var stopped = false
    @Published var voice: VoiceState = .idle {
        didSet {
            let next = AgentLoop.settled(voice, pendingPlate: AgentLoop.shared.pendingPlate)
            if next != voice { voice = next }
        }
    }
    @Published var planGoal: String?          // non-nil while a multi-step plan waits in the centre window
    @Published var showModelTag = UserDefaults.standard.object(forKey: "showModelTag") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showModelTag, forKey: "showModelTag") }
    }
    @Published var shot: NSImage? {             // what the screen model saw; memory only
        didSet {
            badge?.relayout(); hints?.relayout()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in if let s = self, s.fxActive, !s.wasVisible { s.parkCursor() } }
        }
    }
    @Published var dialogue = false             // listening for yes/no after a question (no key pressed)
    @Published var questionHint = ""            // why a spoken reply did nothing, shown under the question
    @Published var dialogueFraction: Double = 1
    @Published var tapMode = UserDefaults.standard.object(forKey: "tapMode") as? Bool ?? true {          // tap once to talk (auto-stop) vs hold
        didSet { UserDefaults.standard.set(tapMode, forKey: "tapMode") }
    }
    @Published var dialogueWindow = UserDefaults.standard.object(forKey: "dialogueWindow") as? Bool ?? true {
        didSet { UserDefaults.standard.set(dialogueWindow, forKey: "dialogueWindow") }
    }
    @Published var countdown: Double = 1      // 1 -> 0 during the 3 s spoken-confirmation countdown
    // Shortcuts (remembered). Change them in Settings.
    @Published var talkKey: HotKeySpec = AgentModel.loadKey("talkKey") ?? .defaultTalk { didSet { AgentModel.saveKey("talkKey", talkKey); rebind() } }
    @Published var stopKey: HotKeySpec = AgentModel.loadKey("stopKey") ?? .defaultStop { didSet { AgentModel.saveKey("stopKey", stopKey); rebind() } }
    @Published var typeKey: HotKeySpec = AgentModel.loadKey("typeKey") ?? .defaultType { didSet { AgentModel.saveKey("typeKey", typeKey); rebind() } }
    @Published var claudeKey: HotKeySpec = AgentModel.loadKey("claudeCLIKey") ?? .defaultClaudeCLI { didSet { AgentModel.saveKey("claudeCLIKey", claudeKey); rebind() } }
    @Published var agyKey: HotKeySpec = AgentModel.loadKey("agyCLIKey") ?? .defaultAgyCLI { didSet { AgentModel.saveKey("agyCLIKey", agyKey); rebind() } }
    /// 0 = voice + text, 1 = voice only, 2 = text only
    @Published var inputMode = UserDefaults.standard.integer(forKey: "inputMode") {
        didSet {
            UserDefaults.standard.set(inputMode, forKey: "inputMode"); rebind()
            if inputMode == 2 { VoiceController.shared.endDialogue() }   // Text only: the microphone goes off now
        }
    }
    /// Which brain does "do it for me": claude | agy | custom (kept in settings.json so the Python side can read it too)
    @Published var brain: String = Brain.current {
        didSet {
            let norm = brain == "local" ? "custom" : brain
            if norm != brain { brain = norm; return }
            SharedConfig.set("brain", norm)
            Brain.activate(norm)
        }
    }
    /// OFF by default. When ON and Brain = Claude, screen questions and suggestions send a screenshot to Claude instead of the local model.
    @Published var cloudScreenshots = UserDefaults.standard.bool(forKey: "cloudScreenshots") {
        didSet { UserDefaults.standard.set(cloudScreenshots, forKey: "cloudScreenshots") }
    }
    /// OFF by default. When ON and Brain = Antigravity, screen questions inspect a temporary screenshot in read-only mode (deleted right after).
    @Published var agyScreenshots = UserDefaults.standard.bool(forKey: "agyScreenshots") {
        didSet { UserDefaults.standard.set(agyScreenshots, forKey: "agyScreenshots") }
    }
    /// OFF by default for remote Custom API/CLI. Local Custom (Ollama / 127.0.0.1) stays on Mac and is always allowed.
    @Published var customScreenshots = UserDefaults.standard.bool(forKey: "customScreenshots") {
        didSet {
            UserDefaults.standard.set(customScreenshots, forKey: "customScreenshots")
            UserDefaults.standard.set(customScreenshots ? Brain.customSpec.endpointID : nil, forKey: "customScreenshotsFor")
        }
    }
    /// Screenshot consent counts only for the server or command it was given for.
    var customScreenshotsAllowed: Bool {
        customScreenshots && UserDefaults.standard.string(forKey: "customScreenshotsFor") == Brain.customSpec.endpointID
    }
    var screenToCloud: Bool {
        switch Brain.current {
        case "claude": return cloudScreenshots
        case "agy": return agyScreenshots
        default: return Brain.customSpec.isLocalOnly ? true : customScreenshotsAllowed
        }
    }
    @Published var pauseIndex = UserDefaults.standard.object(forKey: "pauseIndex") as? Int ?? 1 {
        didSet { UserDefaults.standard.set(pauseIndex, forKey: "pauseIndex") }
    }
    @Published var taskNames: [String] = TaskRunner.list()
    var allowRealClicks: Bool { executionMode != .dryRun }
    /// Changed only by requestExecutionMode: a loosened mode survives a restart only if confirmed there.
    @Published private(set) var executionMode: ExecutionMode = SafetyStore.savedMode() {
        didSet {
            UserDefaults.standard.set(executionMode.rawValue, forKey: "executionMode")
            SharedConfig.set("execution_mode", executionMode.rawValue)
        }
    }
    @Published private(set) var strictTouchID: Bool = SafetyStore.savedStrict() {
        didSet {
            UserDefaults.standard.set(strictTouchID, forKey: "strictTouchID")
            SharedConfig.set("strict_touch_id", strictTouchID ? "true" : "false")
        }
    }
    static let maxCustomTouchIDGraceMinutes = 300 // 5 hours hard cap
    @Published var touchIDPromptActive: Bool = false
    @Published var touchIDGraceChoice: Int = 0
    @Published var touchIDGraceRemaining: Int = 0
    @Published var customTouchIDGraceMinutes: Int = {
        let saved = UserDefaults.standard.integer(forKey: "customTouchIDGraceMinutes")
        return saved > 0 ? min(max(saved, 1), 300) : 120
    }() {
        didSet {
            let clamped = min(max(customTouchIDGraceMinutes, 1), Self.maxCustomTouchIDGraceMinutes)
            if customTouchIDGraceMinutes != clamped {
                customTouchIDGraceMinutes = clamped
                return
            }
            UserDefaults.standard.set(clamped, forKey: "customTouchIDGraceMinutes")
        }
    }
    var customTouchIDGraceSeconds: Int { customTouchIDGraceMinutes * 60 }

    func adjustCustomTouchIDGrace(increase: Bool) {
        let cur = customTouchIDGraceMinutes
        let next: Int
        if increase {
            if cur < 15 { next = 15 }
            else if cur < 60 { next = ((cur / 15) + 1) * 15 }
            else { next = ((cur / 30) + 1) * 30 }
        } else {
            if cur <= 15 { next = max(1, cur - 5) }
            else if cur <= 60 { next = ((cur - 1) / 15) * 15 }
            else { next = ((cur - 1) / 30) * 30 }
        }
        customTouchIDGraceMinutes = min(max(next, 1), Self.maxCustomTouchIDGraceMinutes)
    }

    static func parseGraceMinutes(_ raw: String) -> Int? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: ",", with: ".")
        guard !s.isEmpty else { return nil }
        if s.contains(":") {
            let parts = s.split(separator: ":")
            if parts.count == 2, let h = Int(parts[0]), let m = Int(parts[1]), h >= 0, m >= 0 {
                let total = h * 60 + m
                return total > 0 ? min(total, maxCustomTouchIDGraceMinutes) : nil
            }
        }
        let pattern = #"(\d+(?:\.\d+)?)\s*(ч|h|час[а-я]*|hr[s]?|м|m|мин[а-я]*|min[s]?)?"#
        guard let rx = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = s as NSString
        let matches = rx.matches(in: s, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return nil }
        var total = 0.0
        for m in matches {
            let numStr = ns.substring(with: m.range(at: 1))
            guard let val = Double(numStr) else { continue }
            let unit = m.range(at: 2).location != NSNotFound ? ns.substring(with: m.range(at: 2)) : ""
            if unit.hasPrefix("ч") || unit.hasPrefix("h") {
                total += val * 60.0
            } else {
                total += val
            }
        }
        let mins = Int(round(total))
        guard mins > 0 else { return nil }
        return min(mins, maxCustomTouchIDGraceMinutes)
    }
    // The access gate, like the mode: a loosened value counts only when confirmed with Touch ID (SafetyStore).
    @Published private(set) var defaultSafariOnly: Bool = SafetyStore.savedSafariOnly() {
        didSet { UserDefaults.standard.set(defaultSafariOnly, forKey: "defaultSafariOnly") }
    }
    @Published private(set) var defaultAllowedApp: String = SafetyStore.savedDefaultApp() {
        didSet { UserDefaults.standard.set(defaultAllowedApp, forKey: "defaultAllowedApp") }
    }
    @Published var accessPrompt: AppAccessPrompt? = nil
    private var accessPromptTimer: Timer?
    private var accessPromptCompletions: [(Bool, String?) -> Void] = []
    private var graceCountdownTimer: Timer?

    /// Changes execution mode: switching to a safer mode is instant; loosening restrictions requires Touch ID.
    func requestExecutionMode(_ target: ExecutionMode) {
        guard target != executionMode else { return }
        if target.safetyRank >= executionMode.safetyRank {
            SafetyStore.confirm(mode: target)
            executionMode = target
            return
        }
        Biometric.require(reason: "switch execution mode to \(target.title)") { [weak self] ok in
            guard let self = self else { return }
            if ok {
                SafetyStore.confirm(mode: target)
                self.executionMode = target
                self.status = "Mode: \(target.title)"
            } else {
                self.status = "Touch ID required to change mode"
            }
        }
    }

    /// Toggles strict Touch ID: turning ON is instant; disabling (allowing Mac password fallback) requires Touch ID.
    func requestStrictTouchID(_ enabled: Bool) {
        guard enabled != strictTouchID else { return }
        if enabled {
            SafetyStore.confirm(strict: true)
            strictTouchID = true
            return
        }
        Biometric.require(reason: "allow Mac password fallback instead of strict Touch ID", allowPasswordFallback: false) { [weak self] ok in
            guard let self = self else { return }
            if ok {
                SafetyStore.confirm(strict: false)
                self.strictTouchID = false
            } else {
                self.status = "Touch ID required to weaken biometric security"
            }
        }
    }

    func requestDefaultSafariOnly(_ enabled: Bool) {
        guard enabled != defaultSafariOnly else { return }
        if enabled {
            SafetyStore.confirm(safariOnly: true)
            defaultSafariOnly = true
            return
        }
        Biometric.require(reason: "disable default app access popup gate") { [weak self] ok in
            guard let self = self else { return }
            if ok {
                SafetyStore.confirm(safariOnly: false)
                self.defaultSafariOnly = false
                self.status = "Default app access gate disabled"
            } else {
                self.status = "Touch ID required to disable default app gate"
            }
        }
    }

    func requestDefaultAllowedApp(_ newApp: String) {
        let clean = newApp.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty,
              clean.lowercased() != defaultAllowedApp.lowercased(),
              !Guard.isNeverApp(bundleID: "", appName: clean) else { return }
        Biometric.require(reason: "set \(clean) as default allowed app") { [weak self] ok in
            guard let self = self else { return }
            if ok {
                SafetyStore.confirm(defaultApp: clean)
                self.defaultAllowedApp = clean
                self.status = "Default app: \(clean)"
            } else {
                self.status = "Touch ID required to change default app"
            }
        }
    }

    func openManualAppAccessPopup() {
        let work = { [weak self] in
            guard let self = self, !self.stopped else { return }
            self.accessPromptTimer?.invalidate()
            self.accessPromptTimer = nil
            if self.accessPrompt != nil {
                self.denyAccessPrompt(reason: "Replaced by manual app picker.")
            }
            self.accessPrompt = AppAccessPrompt(
                appName: self.defaultAllowedApp,
                isDefaultApp: false,
                isManualPicker: true,
                remainingSeconds: 0,
                totalSeconds: 0,
                makeDefault: false,
                graceSeconds: 0
            )
            self.refreshBadgeVisibility()
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    func availableSelectableApps() -> [String] {
        var seen = Set<String>()
        var list: [String] = []
        func add(_ raw: String) {
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return }
            let low = name.lowercased()
            guard low != "autopilot",
                  !Guard.isNeverApp(bundleID: "", appName: name),
                  seen.insert(low).inserted else { return }
            list.append(name)
        }
        add(defaultAllowedApp)
        add("Safari")
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular && app.processIdentifier != getpid() {
            if let name = app.localizedName { add(name) }
        }
        let fm = FileManager.default
        for dir in ["/Applications", "/System/Applications"] {
            if let items = try? fm.contentsOfDirectory(atPath: dir) {
                for item in items where item.hasSuffix(".app") {
                    add(String(item.dropLast(4)))
                }
            }
        }
        let head = Array(list.prefix(2))
        let tail = list.dropFirst(2).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        return head + tail
    }

    func runningTileApps(ensuring requested: String) -> [String] {
        var seen = Set<String>()
        var list: [String] = []
        func add(_ raw: String) {
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return }
            let low = name.lowercased()
            guard low != "autopilot",
                  !Guard.isNeverApp(bundleID: "", appName: name),
                  seen.insert(low).inserted else { return }
            list.append(name)
        }
        let running = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0.processIdentifier != getpid()
        }
        if running.contains(where: { Self.matchesAppName($0.localizedName ?? "", defaultAllowedApp) }) {
            add(defaultAllowedApp)
        }
        add(requested)
        for app in running {
            if let name = app.localizedName { add(name) }
        }
        return list
    }

    func selectAccessPromptApp(_ appName: String) {
        let work = { [weak self] in
            guard let self = self, var prompt = self.accessPrompt else { return }
            self.accessPromptTimer?.invalidate()
            self.accessPromptTimer = nil
            prompt.totalSeconds = 0
            prompt.remainingSeconds = 0
            prompt.appName = appName
            prompt.selectedApps = [appName]
            prompt.isDefaultApp = Self.matchesAppName(appName, self.defaultAllowedApp)
            self.accessPrompt = prompt
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    func toggleAccessPromptApp(_ appName: String) {
        let work = { [weak self] in
            guard let self = self, var prompt = self.accessPrompt else { return }
            guard !Guard.isNeverApp(bundleID: "", appName: appName) else { return }
            self.accessPromptTimer?.invalidate()
            self.accessPromptTimer = nil
            prompt.totalSeconds = 0
            prompt.remainingSeconds = 0
            if let idx = prompt.selectedApps.firstIndex(where: { Self.matchesAppName($0, appName) }) {
                if prompt.selectedApps.count > 1 {
                    prompt.selectedApps.remove(at: idx)
                }
            } else {
                prompt.selectedApps.append(appName)
            }
            if let first = prompt.selectedApps.first {
                prompt.appName = first
                prompt.isDefaultApp = prompt.selectedApps.count == 1 && Self.matchesAppName(first, self.defaultAllowedApp)
            }
            self.accessPrompt = prompt
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    func openWindowPickerFromAccessPrompt() {
        denyAccessPrompt(reason: "Switched to macOS Window Picker.")
        _ = ScopeLock.shared.presentSystemPicker()
    }

    func appIcon(for appName: String) -> NSImage {
        let q = appName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let running = NSWorkspace.shared.runningApplications.first(where: {
            ($0.localizedName ?? "").lowercased() == q || ($0.bundleIdentifier ?? "").lowercased() == q
        }), let icon = running.icon {
            return icon
        }
        let fm = FileManager.default
        for dir in ["/Applications", "/System/Applications"] {
            let p = "\(dir)/\(appName).app"
            if fm.fileExists(atPath: p) {
                return NSWorkspace.shared.icon(forFile: p)
            }
        }
        return NSImage(systemSymbolName: "app.dashed", accessibilityDescription: nil) ?? NSImage()
    }

    static func matchesAppName(_ a: String, _ b: String) -> Bool {
        let la = a.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let lb = b.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !la.isEmpty && !lb.isEmpty else { return false }
        if la == lb { return true }
        if (la == "safari" || la == "com.apple.safari") && (lb == "safari" || lb == "com.apple.safari") { return true }
        return false
    }

    static func evaluateAccessDecision(
        requestedApp: String?,
        scope: ScopeTarget?,
        defaultSafariOnly: Bool,
        defaultApp: String = "Safari",
        approvedApps: [ScopeLock.ApprovedApp] = []
    ) -> AccessGateDecision {
        let trimmedDefault = defaultApp.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = trimmedDefault.isEmpty ? "Safari" : trimmedDefault
        let trimmed = (requestedApp ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let targetName = trimmed.isEmpty ? fallback : trimmed
        if let s = scope {
            if ScopeLock.shared.matchesLockedApp(requestedApp, scope: s) {
                return .allowImmediately
            }
            if s.mode == .app {
                if approvedApps.contains(where: {
                    let al = $0.appName.lowercased(), bl = $0.bundleID.lowercased(), ql = targetName.lowercased()
                    return al == ql || al.contains(ql) || ql.contains(al) || (!bl.isEmpty && bl.contains(ql))
                }) {
                    return .allowImmediately
                }
                if Guard.isNeverApp(bundleID: "", appName: targetName) {
                    return .deny("Blocked for safety: “\(targetName)” is a protected app.")
                }
                return .promptRequireTouchID(appName: targetName, timeoutSeconds: 30)
            }
            return .deny("Blocked by Scope Lock: locked to “\(s.shortTitle)”.")
        }
        guard defaultSafariOnly else { return .allowImmediately }
        if Guard.isNeverApp(bundleID: "", appName: targetName) {
            return .deny("Blocked for safety: “\(targetName)” is a protected app.")
        }
        if matchesAppName(targetName, fallback) {
            return .promptAutoAllow(appName: fallback, seconds: 3)
        }
        return .promptRequireTouchID(appName: targetName, timeoutSeconds: 30)
    }

    func ensureAppAccess(requestedApp: String?, completion: @escaping (Bool, String?) -> Void) {
        let work = { [weak self] in
            guard let self = self else { completion(false, "Autopilot unavailable."); return }
            guard !self.stopped else { completion(false, "Autopilot is stopped."); return }
            switch Self.evaluateAccessDecision(
                requestedApp: requestedApp,
                scope: ScopeLock.shared.current,
                defaultSafariOnly: self.defaultSafariOnly,
                defaultApp: self.defaultAllowedApp,
                approvedApps: ScopeLock.shared.approvedApps
            ) {
            case .allowImmediately:
                _ = ScopeLock.shared.switchToApprovedAppIfNeeded(requestedApp)
                if let s = ScopeLock.shared.current, !ScopeLock.shared.isTargetAlive(s) {
                    completion(false, "Locked target “\(s.shortTitle)” is closed or off-screen.")
                } else {
                    completion(true, nil)
                }
            case .deny(let msg):
                completion(false, msg)
            case .promptAutoAllow(let appName, let secs):
                self.presentAccessPrompt(appName: appName, isDefaultApp: true, seconds: secs, completion: completion)
            case .promptRequireTouchID(let appName, let secs):
                let defaultGrace = Biometric.remainingGraceSeconds > 0 ? Biometric.remainingGraceSeconds : 900
                self.presentAccessPrompt(appName: appName, isDefaultApp: false, seconds: secs, graceSeconds: defaultGrace, additiveSession: true, completion: completion)
            }
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    private func presentAccessPrompt(
        appName: String,
        selectedApps: [String]? = nil,
        isDefaultApp: Bool,
        seconds: Int,
        graceSeconds: Int = 0,
        additiveSession: Bool = true,
        reasonNote: String = "",
        completion: @escaping (Bool, String?) -> Void
    ) {
        let chosenList = (selectedApps?.isEmpty == false) ? selectedApps! : [appName]
        if let cur = accessPrompt,
           cur.appName.lowercased() == appName.lowercased(),
           cur.selectedApps.map({ $0.lowercased() }) == chosenList.map({ $0.lowercased() }) {
            accessPromptCompletions.append(completion)
            return
        }
        if accessPrompt != nil {
            denyAccessPrompt(reason: "Replaced by a new access request.")
        }
        accessPrompt = AppAccessPrompt(
            appName: appName,
            selectedApps: chosenList,
            isDefaultApp: isDefaultApp,
            isManualPicker: false,
            remainingSeconds: seconds,
            totalSeconds: seconds,
            graceSeconds: graceSeconds,
            additiveSession: additiveSession,
            reasonNote: reasonNote
        )
        accessPromptCompletions = [completion]
        refreshBadgeVisibility()
        accessPromptTimer?.invalidate()
        accessPromptTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] timer in
            DispatchQueue.main.async {
                guard let self = self, var prompt = self.accessPrompt else { timer.invalidate(); return }
                prompt.remainingSeconds -= 1
                if prompt.remainingSeconds <= 0 {
                    timer.invalidate()
                    self.accessPromptTimer = nil
                    if prompt.isDefaultApp {
                        self.approveAccessPrompt(auto: true)
                    } else {
                        self.denyAccessPrompt(reason: "Access to “\(prompt.appName)” timed out (default is \(self.defaultAllowedApp)).")
                    }
                } else {
                    self.accessPrompt = prompt
                }
            }
        }
    }

    /// Bumped when an access request ends: a late Touch ID or app launch for an older one changes nothing.
    private var accessGeneration = 0
    private var accessTouchIDPending = false
    private var accessLaunching = false   // approved, app still starting: a second Enter must not approve again

    func approveAccessPrompt(auto: Bool, requireTouchID: Bool = false) {
        let work = { [weak self] in
            guard let self = self, let prompt = self.accessPrompt, !self.accessTouchIDPending, !self.accessLaunching else { return }
            self.accessPromptTimer?.invalidate()
            self.accessPromptTimer = nil
            let generation = self.accessGeneration

            func runningMatch(for targetName: String) -> NSRunningApplication? {
                let running = NSWorkspace.shared.runningApplications.filter {
                    $0.activationPolicy == .regular && $0.processIdentifier != getpid()
                }
                let q = targetName.lowercased()
                if Self.matchesAppName(targetName, "Safari") {
                    return running.first {
                        ($0.bundleIdentifier ?? "").lowercased() == "com.apple.safari"
                            || ($0.localizedName ?? "").lowercased() == "safari"
                    }
                }
                return running.first { ($0.localizedName ?? "").lowercased() == q }
                    ?? running.first { ($0.localizedName ?? "").lowercased().hasPrefix(q) }
                    ?? running.first { ($0.localizedName ?? "").lowercased().contains(q) }
            }

            func resolveOrLaunchApps(names: [String], done: @escaping ([NSRunningApplication], String?) -> Void) {
                var resolved: [NSRunningApplication] = []
                func step(_ idx: Int) {
                    guard generation == self.accessGeneration else { return }
                    guard !self.stopped else {
                        done([], "Autopilot stopped.")
                        return
                    }
                    guard idx < names.count else {
                        done(resolved, resolved.isEmpty ? "No apps could be launched." : nil)
                        return
                    }
                    let targetName = names[idx]
                    if let app = runningMatch(for: targetName) {
                        if !resolved.contains(where: { $0.processIdentifier == app.processIdentifier }) {
                            resolved.append(app)
                        }
                        step(idx + 1)
                        return
                    }
                    let proc = Process()
                    proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                    proc.arguments = ["-g", "-a", targetName]
                    try? proc.run()
                    let deadline = Date().addingTimeInterval(4.0)
                    func poll() {
                        guard generation == self.accessGeneration else { return }
                        guard !self.stopped else {
                            done([], "Autopilot stopped.")
                            return
                        }
                        if let app = runningMatch(for: targetName) {
                            if !resolved.contains(where: { $0.processIdentifier == app.processIdentifier }) {
                                resolved.append(app)
                            }
                            step(idx + 1)
                        } else if Date() >= deadline {
                            done(resolved, "Could not launch “\(targetName)”.")
                        } else {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { poll() }
                        }
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { poll() }
                }
                step(0)
            }

            func findOrLaunchAndLock(targetNames: [String], graceSec: Int, setAsDefault: Bool, additive: Bool) {
                self.accessLaunching = true
                resolveOrLaunchApps(names: targetNames) { apps, err in
                    guard generation == self.accessGeneration else { return }
                    self.accessLaunching = false
                    self.accessGeneration += 1
                    guard !apps.isEmpty, let primary = apps.first else {
                        let waiters = self.accessPromptCompletions
                        self.accessPromptCompletions = []
                        self.accessPrompt = nil
                        self.refreshBadgeVisibility()
                        let msg = err ?? "Could not launch “\(targetNames.first ?? "app")”."
                        self.status = msg
                        waiters.forEach { $0(false, msg) }
                        return
                    }
                    if additive {
                        _ = ScopeLock.shared.approveSessionApps(apps)
                    } else {
                        _ = ScopeLock.shared.lockToPID(primary.processIdentifier, preferWindow: false)
                    }
                    let finalName = primary.localizedName ?? (targetNames.first ?? "App")
                    let allNames = apps.compactMap { $0.localizedName }.joined(separator: ", ")
                    if setAsDefault && targetNames.count == 1 {
                        SafetyStore.confirm(defaultApp: finalName)
                        self.defaultAllowedApp = finalName
                    }
                    if graceSec > 0 {
                        Biometric.armPublishingGraceForApps(
                            seconds: graceSec,
                            apps: apps.map { ($0.processIdentifier, $0.bundleIdentifier ?? "", $0.localizedName ?? "") }
                        )
                    }
                    Journal.shared.log(
                        heard: targetNames.count > 1 ? "preflight" : "access_gate",
                        action: auto ? "auto_allow_3s" : "user_allow",
                        target: allNames.isEmpty ? finalName : allNames,
                        result: "locked"
                    )
                    let waiters = self.accessPromptCompletions
                    self.accessPromptCompletions = []
                    self.accessPrompt = nil
                    self.refreshBadgeVisibility()
                    waiters.forEach { $0(true, nil) }
                }
            }

            let targetList = prompt.selectedApps.isEmpty ? [prompt.appName] : prompt.selectedApps
            if prompt.isDefaultApp && targetList.count == 1 && !requireTouchID && prompt.graceSeconds == 0 && !prompt.isManualPicker && (prompt.totalSeconds > 0 || auto) {
                findOrLaunchAndLock(targetNames: targetList, graceSec: 0, setAsDefault: false, additive: prompt.additiveSession)
            } else {
                self.accessTouchIDPending = true
                let label = targetList.count > 1 ? "\(targetList.count) apps (\(targetList.joined(separator: ", ")))" : prompt.appName
                Biometric.require(reason: "allow Autopilot access to \(label)") { [weak self] ok in
                    guard let self = self, generation == self.accessGeneration else { return }
                    self.accessTouchIDPending = false
                    if ok && !self.stopped {
                        findOrLaunchAndLock(targetNames: targetList, graceSec: prompt.graceSeconds, setAsDefault: prompt.makeDefault, additive: prompt.additiveSession)
                    } else {
                        let reason = prompt.isManualPicker ? "Touch ID declined." : "Touch ID declined for “\(label)”."
                        self.denyAccessPrompt(reason: reason)
                    }
                }
            }
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    func denyAccessPrompt(reason: String) {
        let work = { [weak self] in
            guard let self = self else { return }
            self.accessPromptTimer?.invalidate()
            self.accessPromptTimer = nil
            self.accessGeneration += 1
            self.accessLaunching = false
            if self.accessTouchIDPending {
                self.accessTouchIDPending = false
                Biometric.cancelActive()
            }
            let waiters = self.accessPromptCompletions
            self.accessPromptCompletions = []
            if self.accessPrompt != nil {
                self.accessPrompt = nil
                self.refreshBadgeVisibility()
            }
            waiters.forEach { $0(false, reason) }
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }
    func enterPressed() {
        if accessPrompt != nil { approveAccessPrompt(auto: false); return }
        if case .step = voice { TaskRunner.shared.confirmStep() } else if case .answer = voice { voice = .idle } else if case .confirmDictation = voice { VoiceController.shared.confirmDictation() } else if case .agentStep = voice { AgentLoop.shared.confirm() } else if case .suggest = voice { if planGoal != nil { VoiceController.shared.approveAll() } else { VoiceController.shared.choose(0) } } else if case .countdown = voice { VoiceController.shared.countdownNow() } else if voice.isConfirm { VoiceController.shared.confirmYes() }
    }
    private var lastEscAt: Date = .distantPast
    private var escGraceWork: DispatchWorkItem?
    func escPressed() {
        if accessPrompt != nil { denyAccessPrompt(reason: "Access cancelled by user."); return }
        escGraceWork?.cancel(); escGraceWork = nil
        let now = Date()
        if now.timeIntervalSince(lastEscAt) <= 0.5 {
            lastEscAt = .distantPast
            stop()
            return
        }
        lastEscAt = now
        if case .step = voice { stop() } else if case .agentStep = voice { stop() } else if case .agentThinking = voice { stop() } else if case .answer = voice { voice = .idle } else if case .confirmDictation = voice { VoiceController.shared.cancelDictation() } else if case .suggest = voice { voice = .idle } else if case .countdown = voice { VoiceController.shared.cancelCountdown() } else if voice == .listening || voice == .thinking { VoiceController.shared.cancelListening() } else if voice.isConfirm { VoiceController.shared.confirmNo() }
        if !stopped {
            GlobalHotKeys.setKeys(enter: false, esc: true, digits: false)
            let w = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                GlobalHotKeys.setKeys(enter: self.voice.wantsEnter && !self.stopped, esc: self.voice.wantsEsc && !self.stopped, digits: self.voice.isSuggest && !self.stopped)
            }
            escGraceWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: w)
        }
    }
    // MARK: voice effects on the second cursor
    private var fxActive = false
    /// Parks the second cursor just under the plate + key hints, so it is visible and never hidden behind them.
    // MARK: circle the place on screen the answer is about
    private var hiLayer: CAShapeLayer?
    func highlight(_ f: CGRect) {
        clearHighlight()
        if let screen = NSScreen.active ?? NSScreen.main {
            overlay?.sync(to: screen)
            if ScopeLock.shared.isLocked {
                let h0 = NSScreen.screens.first?.frame.height ?? screen.frame.height
                let scrTopQuartz = h0 - screen.frame.maxY
                let midGlobal = CGPoint(x: screen.frame.minX + f.midX * screen.frame.width, y: scrTopQuartz + f.midY * screen.frame.height)
                guard ScopeLock.shared.validatePoint(midGlobal).ok else { return }
            }
        }
        guard let host = overlay?.contentView, let layer = host.layer else { return }
        let W = host.bounds.width, H = host.bounds.height
        let r = CGRect(x: f.minX * W, y: (1 - f.maxY) * H, width: f.width * W, height: f.height * H).insetBy(dx: -8, dy: -8)
        let sh = CAShapeLayer()
        sh.path = CGPath(roundedRect: r, cornerWidth: 12, cornerHeight: 12, transform: nil)
        sh.fillColor = Theme.glow.withAlphaComponent(0.10).cgColor
        sh.strokeColor = Theme.glow.cgColor
        sh.lineWidth = 3; sh.lineCap = .round
        sh.shadowColor = Theme.glow.cgColor; sh.shadowOpacity = 1; sh.shadowRadius = 10; sh.shadowOffset = .zero
        layer.addSublayer(sh); hiLayer = sh
        let draw = CABasicAnimation(keyPath: "strokeEnd"); draw.fromValue = 0; draw.toValue = 1; draw.duration = 0.7
        draw.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        sh.add(draw, forKey: "draw")
        let pulse = CABasicAnimation(keyPath: "shadowRadius"); pulse.fromValue = 6; pulse.toValue = 16; pulse.duration = 0.9
        pulse.autoreverses = true; pulse.repeatCount = .infinity; sh.add(pulse, forKey: "pulse")
        let fadeIn = CABasicAnimation(keyPath: "opacity"); fadeIn.fromValue = 0; fadeIn.toValue = 1; fadeIn.duration = 0.25; sh.add(fadeIn, forKey: "in")
    }
    func clearHighlight() {
        guard let sh = hiLayer else { return }
        hiLayer = nil
        let f = CABasicAnimation(keyPath: "opacity"); f.fromValue = 1; f.toValue = 0; f.duration = 0.3
        sh.opacity = 0; sh.add(f, forKey: "out")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { sh.removeFromSuperlayer() }
    }

    // MARK: Set-of-Marks live visual overlay (boxes + numbered badges)
    private var somLayers: [CALayer] = []
    private var somClearWork: DispatchWorkItem?

    func clearSoMOverlay() {
        somClearWork?.cancel(); somClearWork = nil
        let old = somLayers
        somLayers = []
        old.forEach { $0.removeFromSuperlayer() }
    }

    func showSoMOverlay(_ items: [AgentLoop.Item], duration: Double = 4.5) {
        clearSoMOverlay()
        let allowedItems = ScopeLock.shared.isLocked
            ? items.filter { ScopeLock.shared.validatePoint(CGPoint(x: $0.frame.midX, y: $0.frame.midY)).ok }
            : items
        guard let screen = NSScreen.active ?? NSScreen.main else { return }
        overlay?.sync(to: screen)
        guard let host = overlay?.contentView, let rootLayer = host.layer else { return }
        let H = host.bounds.height
        let scale = screen.backingScaleFactor

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (idx, it) in allowedItems.enumerated() {
            let (scr, local) = ScreenCoords.toOverlay(globalQuartz: it.frame.origin)
            guard scr == screen else { continue }
            let r = CGRect(x: local.x, y: H - local.y - it.frame.height, width: max(4, it.frame.width), height: max(4, it.frame.height))

            let box = CAShapeLayer()
            box.path = CGPath(roundedRect: r, cornerWidth: 5, cornerHeight: 5, transform: nil)
            box.fillColor = Theme.glow.withAlphaComponent(0.07).cgColor
            box.strokeColor = Theme.glow.withAlphaComponent(0.85).cgColor
            box.lineWidth = 1.5
            rootLayer.addSublayer(box)
            somLayers.append(box)

            let bw: CGFloat = idx >= 9 ? 24 : 18
            let bh: CGFloat = 16
            let bx = max(2, min(host.bounds.width - bw - 2, r.minX - 2))
            let by = max(2, min(H - bh - 2, r.maxY + 2))
            let badgeRect = CGRect(x: bx, y: by, width: bw, height: bh)
            let badgeBg = CAShapeLayer()
            badgeBg.path = CGPath(roundedRect: badgeRect, cornerWidth: 4, cornerHeight: 4, transform: nil)
            badgeBg.fillColor = NSColor.black.withAlphaComponent(0.84).cgColor
            badgeBg.strokeColor = Theme.glow.withAlphaComponent(0.95).cgColor
            badgeBg.lineWidth = 1
            rootLayer.addSublayer(badgeBg)
            somLayers.append(badgeBg)

            let badgeFont = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .bold)
            let lineH = ceil(badgeFont.ascender - badgeFont.descender)
            let txt = CATextLayer()
            txt.frame = CGRect(x: bx, y: by + floor((bh - lineH) / 2), width: bw, height: lineH + 1)
            txt.string = "\(idx + 1)"
            txt.font = badgeFont
            txt.fontSize = 10.5
            txt.alignmentMode = .center
            txt.foregroundColor = NSColor.white.cgColor
            txt.contentsScale = scale
            rootLayer.addSublayer(txt)
            somLayers.append(txt)
        }
        CATransaction.commit()

        let w = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            let fading = self.somLayers
            self.somLayers = []
            for l in fading {
                let anim = CABasicAnimation(keyPath: "opacity")
                anim.fromValue = 1; anim.toValue = 0; anim.duration = 0.3
                l.opacity = 0; l.add(anim, forKey: "out")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                fading.forEach { $0.removeFromSuperlayer() }
            }
        }
        somClearWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: w)
    }

    // MARK: Visual pointer arrow + caption callout (independent of mouse cursor)
    private var calloutLayers: [CALayer] = []
    private var calloutClearWork: DispatchWorkItem?

    func clearCallout() {
        calloutClearWork?.cancel(); calloutClearWork = nil
        let old = calloutLayers
        calloutLayers = []
        old.forEach { $0.removeFromSuperlayer() }
    }

    func showCallout(targetGlobalRect: CGRect, text: String, seconds: Double = 6.0) {
        clearCallout()
        guard ScopeLock.shared.validatePoint(CGPoint(x: targetGlobalRect.midX, y: targetGlobalRect.midY)).ok else { return }
        let (screen, localTopLeft) = ScreenCoords.toOverlay(globalQuartz: targetGlobalRect.origin)
        overlay?.sync(to: screen)
        guard let host = overlay?.contentView, let rootLayer = host.layer else { return }
        let W = host.bounds.width, H = host.bounds.height
        let scale = screen.backingScaleFactor

        let target = CGRect(
            x: localTopLeft.x,
            y: H - localTopLeft.y - targetGlobalRect.height,
            width: max(16, targetGlobalRect.width),
            height: max(16, targetGlobalRect.height)
        ).insetBy(dx: -5, dy: -4)

        let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let caption = text.isEmpty ? "Look here" : text
        let attrStr = NSAttributedString(string: caption, attributes: [.font: font])
        let measured = attrStr.boundingRect(with: CGSize(width: 260, height: 120), options: [.usesLineFragmentOrigin, .usesFontLeading])
        let pillW = min(284, max(96, ceil(measured.width) + 24))
        let pillH = max(32, ceil(measured.height) + 14)

        let vis = screen.visibleFrame
        let sf = screen.frame
        let minX = max(16, vis.minX - sf.minX + 16)
        let maxX = min(W - 16, vis.maxX - sf.minX - 16)
        let minY = max(16, vis.minY - sf.minY + 16)
        let maxY = min(H - 16, vis.maxY - sf.minY - 12)

        let goRight = target.midX < W * 0.62
        let goDown = target.midY > H * 0.38
        var pillX = goRight ? (target.maxX + 64) : (target.minX - 64 - pillW)
        if pillX < minX || pillX + pillW > maxX {
            pillX = max(minX, min(maxX - pillW, target.midX - pillW / 2))
        }
        var pillY = goDown ? (target.minY - 68 - pillH) : (target.maxY + 68)
        pillY = max(minY, min(maxY - pillH, pillY))
        let pillRect = CGRect(x: pillX, y: pillY, width: pillW, height: pillH)

        func edgePoint(of rect: CGRect, toward p: CGPoint) -> CGPoint {
            let cx = rect.midX, cy = rect.midY
            let dx = p.x - cx, dy = p.y - cy
            if abs(dx) < 0.001 && abs(dy) < 0.001 { return CGPoint(x: cx, y: cy) }
            let sx = abs(dx) > 0.001 ? (rect.width / 2) / abs(dx) : .greatestFiniteMagnitude
            let sy = abs(dy) > 0.001 ? (rect.height / 2) / abs(dy) : .greatestFiniteMagnitude
            let t = min(sx, sy)
            return CGPoint(x: cx + dx * t, y: cy + dy * t)
        }

        let startPt = edgePoint(of: pillRect, toward: CGPoint(x: target.midX, y: target.midY))
        let rawEnd = edgePoint(of: target, toward: startPt)
        let dirLen = max(1, hypot(rawEnd.x - startPt.x, rawEnd.y - startPt.y))
        let ux = (rawEnd.x - startPt.x) / dirLen, uy = (rawEnd.y - startPt.y) / dirLen
        let endPt = CGPoint(x: rawEnd.x - ux * 6, y: rawEnd.y - uy * 6)

        let mid = CGPoint(x: (startPt.x + endPt.x) / 2, y: (startPt.y + endPt.y) / 2)
        let nx = -uy, ny = ux
        let bulge: CGFloat = (goRight == goDown) ? 26 : -26
        let ctrl = CGPoint(x: mid.x + nx * bulge, y: mid.y + ny * bulge)

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        // 1. Target frame
        let frameLayer = CAShapeLayer()
        frameLayer.path = CGPath(roundedRect: target, cornerWidth: 8, cornerHeight: 8, transform: nil)
        frameLayer.strokeColor = Theme.glow.cgColor
        frameLayer.fillColor = Theme.glow.withAlphaComponent(0.10).cgColor
        frameLayer.lineWidth = 2.2
        frameLayer.shadowColor = Theme.glow.cgColor
        frameLayer.shadowOpacity = 0.9
        frameLayer.shadowRadius = 8
        frameLayer.shadowOffset = .zero
        rootLayer.addSublayer(frameLayer)
        calloutLayers.append(frameLayer)

        // 2. Curved pointer shaft
        let shaftPath = CGMutablePath()
        shaftPath.move(to: startPt)
        shaftPath.addQuadCurve(to: endPt, control: ctrl)
        let shaftLayer = CAShapeLayer()
        shaftLayer.path = shaftPath
        shaftLayer.strokeColor = Theme.glow.cgColor
        shaftLayer.fillColor = nil
        shaftLayer.lineWidth = 2.6
        shaftLayer.lineCap = .round
        shaftLayer.shadowColor = Theme.glow.cgColor
        shaftLayer.shadowOpacity = 0.85
        shaftLayer.shadowRadius = 6
        shaftLayer.shadowOffset = .zero
        rootLayer.addSublayer(shaftLayer)
        calloutLayers.append(shaftLayer)

        // 3. Vector arrowhead
        let ang = atan2(endPt.y - ctrl.y, endPt.x - ctrl.x)
        let wingLen: CGFloat = 11
        let spread: CGFloat = 0.48
        let headPath = CGMutablePath()
        headPath.move(to: CGPoint(x: endPt.x - cos(ang - spread) * wingLen, y: endPt.y - sin(ang - spread) * wingLen))
        headPath.addLine(to: endPt)
        headPath.addLine(to: CGPoint(x: endPt.x - cos(ang + spread) * wingLen, y: endPt.y - sin(ang + spread) * wingLen))
        let headLayer = CAShapeLayer()
        headLayer.path = headPath
        headLayer.strokeColor = Theme.glow.cgColor
        headLayer.fillColor = nil
        headLayer.lineWidth = 2.6
        headLayer.lineCap = .round
        headLayer.lineJoin = .round
        headLayer.shadowColor = Theme.glow.cgColor
        headLayer.shadowOpacity = 0.85
        headLayer.shadowRadius = 6
        headLayer.shadowOffset = .zero
        rootLayer.addSublayer(headLayer)
        calloutLayers.append(headLayer)

        // 4. Frosted dark caption pill + text
        let pillBg = CAShapeLayer()
        pillBg.path = CGPath(roundedRect: pillRect, cornerWidth: 10, cornerHeight: 10, transform: nil)
        pillBg.fillColor = NSColor(calibratedWhite: 0.08, alpha: 0.92).cgColor
        pillBg.strokeColor = Theme.glow.withAlphaComponent(0.9).cgColor
        pillBg.lineWidth = 1.4
        pillBg.shadowColor = NSColor.black.cgColor
        pillBg.shadowOpacity = 0.45
        pillBg.shadowRadius = 10
        pillBg.shadowOffset = CGSize(width: 0, height: -3)
        rootLayer.addSublayer(pillBg)
        calloutLayers.append(pillBg)

        let textH = ceil(measured.height)
        let txt = CATextLayer()
        txt.frame = CGRect(x: pillRect.minX + 12, y: pillRect.minY + floor((pillH - textH) / 2), width: pillW - 24, height: textH + 2)
        txt.string = caption
        txt.font = font
        txt.fontSize = 13
        txt.isWrapped = true
        txt.alignmentMode = .center
        txt.foregroundColor = NSColor.white.cgColor
        txt.contentsScale = scale
        rootLayer.addSublayer(txt)
        calloutLayers.append(txt)

        CATransaction.commit()

        let pulse = CABasicAnimation(keyPath: "shadowRadius")
        pulse.fromValue = 5; pulse.toValue = 14; pulse.duration = 0.9
        pulse.autoreverses = true; pulse.repeatCount = .infinity
        frameLayer.add(pulse, forKey: "pulse")

        let draw = CABasicAnimation(keyPath: "strokeEnd")
        draw.fromValue = 0; draw.toValue = 1; draw.duration = 0.38
        draw.timingFunction = CAMediaTimingFunction(name: .easeOut)
        shaftLayer.add(draw, forKey: "draw")

        let headIn = CABasicAnimation(keyPath: "opacity")
        headIn.fromValue = 0; headIn.toValue = 1; headIn.duration = 0.16; headIn.beginTime = CACurrentMediaTime() + 0.25
        headIn.fillMode = .backwards
        headLayer.add(headIn, forKey: "in")

        let fadeDuration = max(1.5, seconds)
        let w = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            let fading = self.calloutLayers
            self.calloutLayers = []
            for l in fading {
                let anim = CABasicAnimation(keyPath: "opacity")
                anim.fromValue = 1; anim.toValue = 0; anim.duration = 0.3
                l.opacity = 0; l.add(anim, forKey: "out")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                fading.forEach { $0.removeFromSuperlayer() }
            }
        }
        calloutClearWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + fadeDuration, execute: w)
    }

    func parkCursor() {
        if let s = ScopeLock.shared.current {
            guard let cursor = cursor, let rect = ScopeLock.shared.primaryBounds(for: s) else {
                self.cursor?.hide(); sync(); return
            }
            let safeGlobal = CGPoint(x: rect.midX, y: min(rect.maxY - 20, rect.minY + max(40, rect.height * 0.28)))
            guard ScopeLock.shared.validatePoint(safeGlobal, scope: s).ok else {
                cursor.hide(); sync(); return
            }
            let (scr, local) = ScreenCoords.toOverlay(globalQuartz: safeGlobal)
            overlay?.sync(to: scr)
            cursor.move(to: local)
            return
        }
        guard let cursor = cursor, let screen = NSScreen.active ?? NSScreen.main else { return }
        overlay?.sync(to: screen)
        guard let w = overlay?.contentView?.bounds.width else { return }
        // upper-middle of the screen: answers and questions appear right next to it, the top bar stays free for commands
        cursor.move(to: CGPoint(x: w * 0.42, y: max(screen.frame.height * 0.28, 200)))
    }
    var cursorLivePoint: CGPoint? { cursor?.isVisible == true ? cursor?.livePoint : nil }
    /// Gets the plate out of the way of the spots the agent is about to post to. Call the result once posted.
    func clearPlate(for points: [CGPoint]) -> () -> Void { badge?.makeWay(for: points) ?? {} }
    private var wasVisible = false
    func applyVoiceFx(_ v: VoiceState) {
        guard let cursor = cursor, !stopped else { return }
        func begin() {
            guard !fxActive else { return }
            fxActive = true; wasVisible = cursor.isVisible
            if !wasVisible { parkCursor() }                                                                                       // park BELOW the plate and its key hints
            cursor.show(); sync()
        }
        func end() {
            cursor.setMode(.none)
            if fxActive { fxActive = false; if !wasVisible { cursor.hide() }; sync() }
        }
        switch v {
        case .idle: end()
        case .listening: begin(); cursor.setMode(.listening)
        case .thinking: begin(); cursor.setMode(.thinking)
        case .confirmDictation: if cursor.isVisible { cursor.setMode(.ask) }
        case .confirm, .confirmTask, .confirmPath, .confirmReveal, .confirmQuit, .confirmURL: begin(); cursor.setMode(.ask)
        case .step: cursor.setMode(.ask)
        case .recording: break
        case .answer: begin(); cursor.setMode(.none)                      // the answer bubble sits next to the orb
        case .agentStep: cursor.setMode(.ask)
        case .agentThinking: cursor.show(); cursor.setMode(.thinking); sync()
        case .suggest: begin(); cursor.setMode(.ask)
        case .countdown: begin(); cursor.setMode(.ask)
        case .message(let m):
            let ok = ["Opened", "Selected", "Done", "Saved", "Hidden"].contains { m.hasPrefix($0) }
            let bad = ["No ", "Could not", "Did not", "Too short", "Heard:", "Microphone"].contains { m.hasPrefix($0) || m.contains($0) }
            if ok { begin(); cursor.setMode(.ok) } else if bad { begin(); cursor.setMode(.fail) } else { begin(); cursor.setMode(.none) }
        }
    }
    func refreshTasks() { taskNames = TaskRunner.list() }
    /// Used by task replay and AgentLoop: show the second cursor at a global Quartz screen point.
    func pointCursor(_ p: CGPoint) {
        guard ScopeLock.shared.validatePoint(p).ok else { return }
        let (screen, local) = ScreenCoords.toOverlay(globalQuartz: p)
        overlay?.sync(to: screen)
        cursor?.move(to: local); sync()
    }
    func rippleCursor(_ p: CGPoint, double: Bool = false) {
        guard ScopeLock.shared.validatePoint(p).ok else { return }
        let (screen, local) = ScreenCoords.toOverlay(globalQuartz: p)
        overlay?.sync(to: screen)
        if double { cursor?.move(to: local) { [weak self] in self?.cursor?.doubleRipple() } }
        else { cursor?.click(at: local) }
        sync()
    }
    var isRecording: Bool { if case .recording = voice { return true } else { return false } }
    @Published var talkKeyNote = ""
    @Published var stopKeyNote = ""
    @Published var typeKeyNote = ""
    @Published var claudeKeyNote = ""
    @Published var agyKeyNote = ""
    private var hotkeysReady = false
    static func loadKey(_ k: String) -> HotKeySpec? {
        UserDefaults.standard.data(forKey: k).flatMap { try? JSONDecoder().decode(HotKeySpec.self, from: $0) }
    }
    static func saveKey(_ k: String, _ v: HotKeySpec) { UserDefaults.standard.set(try? JSONEncoder().encode(v), forKey: k) }
    func rebind() {
        guard hotkeysReady else { return }
        stopKeyNote = GlobalHotKeys.bind(slot: 0, stopKey)
        talkKeyNote = GlobalHotKeys.bind(slot: 1, talkKey)
        typeKeyNote = GlobalHotKeys.bind(slot: 2, typeKey)
        claudeKeyNote = GlobalHotKeys.bind(slot: 3, claudeKey)
        agyKeyNote = GlobalHotKeys.bind(slot: 4, agyKey)
    }

    private var overlay: OverlayWindow?
    private var cursor: AgentCursor?
    private var server: ControlServer?
    private var pending: [DispatchWorkItem] = []
    private var syncing = false
    private var badge: StopBadge?
    private var hints: HintBar?
    fileprivate var planWin: PlanWindow?
    fileprivate var accessWin: AccessGateWindow?
    private var bag = Set<AnyCancellable>()

    func refreshBadgeVisibility() {
        accessWin?.update(visible: accessPrompt != nil && !stopped)
        guard let b = badge, let h = hints else { return }
        let active = showTopBar || cursorVisible || voice != .idle || touchIDPromptActive || touchIDGraceRemaining > 0
        b.update(active: active, stopped: stopped)
        h.update(active: showHints && (cursorVisible || voice != .idle) && !voice.isMessage)
        GlobalHotKeys.setKeys(
            enter: (voice.wantsEnter || accessPrompt != nil) && !stopped,
            esc: (voice.wantsEsc || accessPrompt != nil) && !stopped,
            digits: voice.isSuggest && !stopped
        )
    }

    func start() {
        guard cursor == nil, let screen = NSScreen.active ?? NSScreen.main else { return }
        Biometric.installSafetyObservers()
        let overlay = OverlayWindow(screen: screen)
        overlay.orderFrontRegardless()
        self.overlay = overlay
        cursor = AgentCursor(host: overlay.contentView!, scale: screen.backingScaleFactor)
        applySettings()
        FrontApp.start()
        VoiceController.shared.warmUp()
        Brain.activate(brain)
        let b = StopBadge(agent: self); badge = b
        b.cursorPoint = { [weak self] in self?.cursorLivePoint }
        let h = HintBar(agent: self); hints = h
        h.anchor = { [weak b] in b?.frame }
        b.onFrameChange = { [weak h] in h?.placeIfActive() }
        let pw = PlanWindow(agent: self); planWin = pw
        let aw = AccessGateWindow(agent: self); accessWin = aw
        $status.removeDuplicates()
            .sink { [weak self] _ in DispatchQueue.main.async {
                self?.badge?.refreshLayout()
            } }
            .store(in: &bag)
        Publishers.CombineLatest3($cursorVisible, $stopped, $voice)
            .sink { [weak self] _, stopped, voice in DispatchQueue.main.async {
                guard let self = self else { return }
                self.refreshBadgeVisibility()
                if !voice.isSuggest && AgentModel.shared.planGoal != nil { AgentModel.shared.planGoal = nil }
                AgentModel.shared.planWin?.update(visible: voice.isSuggest && AgentModel.shared.planGoal != nil)
                AgentModel.shared.applyVoiceFx(voice)
                VoiceController.shared.voiceChanged(voice)
                var keep = false
                switch voice { case .thinking, .answer: keep = true; default: break }
                if !keep && AgentModel.shared.shot != nil { AgentModel.shared.shot = nil }
                if !keep || AgentModel.shared.stopped { AgentModel.shared.clearHighlight() }
            } }
            .store(in: &bag)
        Publishers.CombineLatest3($touchIDPromptActive, $touchIDGraceRemaining, $accessPrompt)
            .sink { [weak self] _, _, _ in DispatchQueue.main.async {
                self?.refreshBadgeVisibility()
            } }
            .store(in: &bag)
        GlobalHotKeys.install(
            onStop: { [weak self] in DispatchQueue.main.async { self?.stop() } },
            onTalkDown: { DispatchQueue.main.async { if AgentModel.shared.inputMode == 2 { TextBar.shared.toggle(); return }; AgentModel.shared.tapMode ? VoiceController.shared.talkToggle() : VoiceController.shared.talkDown() } },
            onTalkUp: { DispatchQueue.main.async { if AgentModel.shared.inputMode != 2 && !AgentModel.shared.tapMode { VoiceController.shared.talkUp() } } },
            onEnter: { DispatchQueue.main.async { AgentModel.shared.enterPressed() } },
            onEsc: { DispatchQueue.main.async { AgentModel.shared.escPressed() } })
        GlobalHotKeys.launchCLI = { id in DispatchQueue.main.async { CLILauncher.launch(id) } }
        GlobalHotKeys.typeOpen = { DispatchQueue.main.async { if AgentModel.shared.inputMode != 1 { TextBar.shared.toggle() } } }
        GlobalHotKeys.digit = { i in DispatchQueue.main.async { VoiceController.shared.choose(i) } }
        hotkeysReady = true
        rebind()
        server = ControlServer(onListening: { [weak self] ok in
            DispatchQueue.main.async {
                let busy = "Control port 8765 is busy: MCP cannot connect, retrying"
                if !ok { self?.status = busy } else if self?.status == busy { self?.status = "Idle" }
            }
        }) { [weak self] line, reply in
            self?.handleBridgeLine(line, reply: reply)
        }
        server?.start()
        adoptResolvedSafetySettings()
    }

    /// A looser saved value without its Keychain record (first run after an update, or an edited preference)
    /// is not used: say so once, and save what is really in force.
    private func adoptResolvedSafetySettings() {
        let d = UserDefaults.standard
        let reset = SafetyStore.wasReset(
            modePreference: d.string(forKey: "executionMode"), mode: executionMode,
            strictPreference: d.object(forKey: "strictTouchID") as? Bool, strict: strictTouchID,
            gatePreference: d.object(forKey: "defaultSafariOnly") as? Bool, gate: defaultSafariOnly,
            appPreference: d.string(forKey: "defaultAllowedApp"), app: defaultAllowedApp)
        d.set(executionMode.rawValue, forKey: "executionMode")
        d.set(strictTouchID, forKey: "strictTouchID")
        d.set(defaultSafariOnly, forKey: "defaultSafariOnly")
        d.set(defaultAllowedApp, forKey: "defaultAllowedApp")
        SharedConfig.set("execution_mode", executionMode.rawValue)
        SharedConfig.set("strict_touch_id", strictTouchID ? "true" : "false")
        guard reset else { return }
        let note = "Safety settings were reset to the safe defaults: choose them again in Settings."
        status = note
        VoiceController.shared.say(note, seconds: 10)
    }

    private func applySettings() {
        let i = min(max(sizeIndex, 0), Theme.sizes.count - 1)
        cursor?.setSize(Theme.sizes[i].scale)
        cursor?.setTagVisible(showTag)
        cursor?.speed = Theme.speeds[min(max(speedIndex, 0), Theme.speeds.count - 1)].factor
    }

    // MARK: stop / resume
    func stop() {
        escGraceWork?.cancel(); escGraceWork = nil; lastEscAt = .distantPast
        pending.forEach { $0.cancel() }; pending.removeAll()
        clearSoMOverlay()
        clearCallout()
        UserYieldMonitor.shared.stop()
        Biometric.cancelActive()
        Biometric.revokeGrace()
        denyAccessPrompt(reason: "Autopilot stopped.")
        touchIDPromptActive = false
        touchIDGraceChoice = 0
        cursor?.stopNow()
        AgentLoop.shared.cancel()
        VoiceController.shared.cancelAll()
        Speaker.stop()
        fxActive = false
        stopped = true
        status = "Stopped"
        sync()
    }

    func resume() { stopped = false; status = "Idle" }

    // MARK: - Two-way JSON & legacy control bridge (127.0.0.1:8765)
    private static let resumeRefusal = "Resume is only available in the Autopilot menu bar."

    /// The app a granted request may touch: what it asked for, else the lock's own app (nil),
    /// else the gate's default app. Nil with no lock means the gate is off.
    private func gatedApp(_ requested: String?) -> String? {
        if let name = requested, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return name }
        if ScopeLock.shared.isLocked { return nil }
        return defaultSafariOnly ? defaultAllowedApp : nil
    }

    /// Moving or removing the scope lock from the socket loosens safety: only Touch ID allows it.
    private func confirmScopeChange(_ reason: String, reply: @escaping (String) -> Void, _ change: @escaping () -> [String: Any]) {
        guard !stopped else { reply(Self.jsonLine(["ok": false, "error": "Autopilot is stopped."])); return }
        // Never replace a sheet that is already up: the user could confirm the wrong thing.
        guard !AgentLoop.shared.isTouchIDBusy else { reply(Self.jsonLine(["ok": false, "error": "Another Touch ID prompt is open."])); return }
        Biometric.require(reason: reason) { [weak self] ok in
            guard let self = self, ok, !self.stopped else {
                reply(Self.jsonLine(["ok": false, "declined": true, "error": "Touch ID declined or cancelled."]))
                return
            }
            reply(Self.jsonLine(change()))
        }
    }

    private func handleBridgeLine(_ line: String, reply: @escaping (String) -> Void) {
        guard line.hasPrefix("{") else {
            let parts = line.split(separator: " ").map(String.init)
            DispatchQueue.main.async { [weak self] in
                reply(self?.run(parts) ?? "ok")
            }
            return
        }
        guard let data = line.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cmd = (dict["cmd"] as? String)?.lowercased() else {
            reply(Self.jsonLine(["ok": false, "error": "Invalid JSON command"]))
            return
        }
        switch cmd {
        case "ping", "status":
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { reply("{\"ok\":false}"); return }
                let front = FrontApp.visibleOrFrontmost()
                reply(Self.jsonLine([
                    "ok": true,
                    "status": self.status,
                    "stopped": self.stopped,
                    "executionMode": self.executionMode.rawValue,
                    "strictTouchID": self.strictTouchID,
                    "touchIDAvailable": Biometric.isTouchIDAvailable,
                    "publishingGraceSeconds": Biometric.remainingGraceSeconds,
                    "publishingGraceLabel": Biometric.remainingGraceSeconds > 0 ? Biometric.formattedGrace(Biometric.remainingGraceSeconds) : "",
                    "defaultSafariOnly": self.defaultSafariOnly,
                    "defaultAllowedApp": self.defaultAllowedApp,
                    "accessPromptActive": self.accessPrompt != nil,
                    "brain": Brain.current,
                    "brainDetail": Brain.cloudName,
                    "frontApp": front?.localizedName ?? "",
                    "axTrusted": AX.trusted,
                    "screenAccess": CGPreflightScreenCaptureAccess(),
                    "scopeLock": ScopeLock.shared.statusDict
                ]))
            }
        case "scope":
            let action = (dict["action"] as? String ?? "status").lowercased()
            switch action {
            case "status":
                reply(Self.jsonLine(["ok": true, "scopeLock": ScopeLock.shared.statusDict]))
            case "pick":
                DispatchQueue.main.async {
                    reply(Self.jsonLine(ScopeLock.shared.presentSystemPicker()))
                }
            case "lock_front":
                DispatchQueue.main.async { [weak self] in
                    self?.confirmScopeChange("let a local program lock Autopilot to the front window", reply: reply) {
                        ScopeLock.shared.lockToFrontWindow()
                    }
                }
            case "lock_app":
                let app = dict["app"] as? String ?? ""
                let win = dict["window"] as? String
                DispatchQueue.main.async { [weak self] in
                    self?.confirmScopeChange("let a local program lock Autopilot to “\(app.prefix(40))”", reply: reply) {
                        ScopeLock.shared.lockToApp(name: app, windowTitleSubstring: win)
                    }
                }
            case "lock_pid":
                let pidVal = (dict["pid"] as? Int32) ?? Int32("\(dict["pid"] ?? "")") ?? 0
                let preferWin = (dict["prefer_window"] as? Bool) ?? true
                let win = dict["window"] as? String
                DispatchQueue.main.async { [weak self] in
                    let name = NSRunningApplication(processIdentifier: pid_t(pidVal))?.localizedName ?? "process \(pidVal)"
                    self?.confirmScopeChange("let a local program lock Autopilot to “\(name)”", reply: reply) {
                        ScopeLock.shared.lockToPID(pid_t(pidVal), preferWindow: preferWin, windowTitleSubstring: win)
                    }
                }
            case "preflight":
                var rawApps: [String] = []
                if let arr = dict["apps"] as? [String] {
                    rawApps = arr
                } else if let str = dict["app"] as? String {
                    rawApps = str.split(separator: ",").map(String.init)
                }
                var seen = Set<String>()
                let apps = rawApps.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter {
                    !$0.isEmpty && seen.insert($0.lowercased()).inserted
                }
                guard !apps.isEmpty else {
                    reply(Self.jsonLine(["ok": false, "error": "Provide 'apps' list for preflight."]))
                    return
                }
                if let blocked = apps.first(where: { Guard.isNeverApp(bundleID: "", appName: $0) }) {
                    reply(Self.jsonLine(["ok": false, "blocked": true, "error": "Blocked for safety: “\(blocked)” is a protected app."]))
                    return
                }
                if ScopeLock.shared.current?.mode == .window {
                    reply(Self.jsonLine(["ok": false, "blocked": true, "error": "Cannot run multi-app preflight while locked to a single window. Unlock window scope first."]))
                    return
                }
                let rawMinutes = (dict["grace_minutes"] as? Int) ?? Int("\(dict["grace_minutes"] ?? "")") ?? 15
                let clampedMinutes = min(max(rawMinutes, 0), AgentModel.maxCustomTouchIDGraceMinutes)
                let requestedGraceSec = clampedMinutes * 60
                let reason = (dict["reason"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    guard !self.stopped else {
                        reply(Self.jsonLine(["ok": false, "error": "Autopilot is stopped."]))
                        return
                    }
                    let allApproved = apps.allSatisfy { !self.defaultSafariOnly || ScopeLock.shared.findApprovedRunningApp($0) != nil }
                    let graceSatisfied = requestedGraceSec == 0 || Biometric.remainingGraceSeconds >= min(requestedGraceSec, 60)
                    if allApproved && graceSatisfied {
                        reply(Self.jsonLine([
                            "ok": true,
                            "preflight": true,
                            "alreadyApproved": true,
                            "publishingGraceSeconds": Biometric.remainingGraceSeconds,
                            "scopeLock": ScopeLock.shared.statusDict
                        ]))
                        return
                    }
                    self.presentAccessPrompt(
                        appName: apps[0],
                        selectedApps: apps,
                        isDefaultApp: false,
                        seconds: 45,
                        graceSeconds: requestedGraceSec,
                        additiveSession: true,
                        reasonNote: reason
                    ) { granted, err in
                        var out: [String: Any] = [
                            "ok": granted,
                            "preflight": true,
                            "publishingGraceSeconds": Biometric.remainingGraceSeconds,
                            "scopeLock": ScopeLock.shared.statusDict
                        ]
                        if !granted { out["blocked"] = true; out["error"] = err ?? "Preflight declined." }
                        reply(Self.jsonLine(out))
                    }
                }
            case "unlock":
                DispatchQueue.main.async { [weak self] in
                    self?.confirmScopeChange("let a local program remove Autopilot's scope lock", reply: reply) {
                        ScopeLock.shared.unlock()
                        return ["ok": true, "scopeLock": ScopeLock.shared.statusDict]
                    }
                }
            default:
                reply(Self.jsonLine(["ok": false, "error": "Unknown scope action: \(action)"]))
            }
        case "observe":
            let appName = dict["app"] as? String
            ensureAppAccess(requestedApp: appName) { [weak self] granted, err in
                guard let self = self else { return }
                guard granted else {
                    reply(Self.jsonLine(["ok": false, "blocked": true, "error": err ?? "Access denied."]))
                    return
                }
                let effectiveApp = self.gatedApp(appName)
                DispatchQueue.global(qos: .userInitiated).async {
                    let res = AgentLoop.shared.observeFrontApp(appName: effectiveApp)
                    reply(Self.jsonLine(res))
                }
            }
        case "som":
            let showOverlay = (dict["overlay"] as? Bool) ?? true
            let appName = dict["app"] as? String
            ensureAppAccess(requestedApp: appName) { [weak self] granted, err in
                guard let self = self else { return }
                guard granted else {
                    reply(Self.jsonLine(["ok": false, "blocked": true, "error": err ?? "Access denied."]))
                    return
                }
                let effectiveApp = self.gatedApp(appName)
                DispatchQueue.global(qos: .userInitiated).async {
                    let res = AgentLoop.shared.captureSoMPreview(showOverlay: showOverlay, appName: effectiveApp)
                    reply(Self.jsonLine(res))
                }
            }
        case "annotate":
            let appName = dict["app"] as? String
            ensureAppAccess(requestedApp: appName) { granted, err in
                guard granted else {
                    reply(Self.jsonLine(["ok": false, "blocked": true, "error": err ?? "Access denied."]))
                    return
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    let res = AgentLoop.shared.annotateTarget(dict)
                    reply(Self.jsonLine(res))
                }
            }
        case "run_task":
            let appName = dict["app"] as? String
            ensureAppAccess(requestedApp: appName) { [weak self] granted, err in
                guard let self = self else { return }
                guard granted else {
                    reply(Self.jsonLine(["ok": false, "blocked": true, "error": err ?? "Access denied."]))
                    return
                }
                var gated = dict
                gated["app"] = self.gatedApp(appName)
                AgentLoop.shared.runExternalTask(gated) { res in
                    reply(Self.jsonLine(res))
                }
            }
        case "act":
            let appName = dict["app"] as? String
            let replyBy = Date().addingTimeInterval(55)   // the bridge client gives up at 60 s
            ensureAppAccess(requestedApp: appName) { [weak self] granted, err in
                guard let self = self else { return }
                guard granted else {
                    reply(Self.jsonLine(["ok": false, "blocked": true, "error": err ?? "Access denied."]))
                    return
                }
                var gated = dict
                gated["app"] = self.gatedApp(appName)
                gated["replyBy"] = replyBy
                AgentLoop.shared.executeExternalAction(gated) { res in
                    reply(Self.jsonLine(res))
                }
            }
        case "goal":
            let text = (dict["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { reply(Self.jsonLine(["ok": false, "error": "Missing goal text"])); return }
            let appName = dict["app"] as? String
            ensureAppAccess(requestedApp: appName) { [weak self] granted, err in
                guard let self = self else { return }
                guard granted else {
                    reply(Self.jsonLine(["ok": false, "blocked": true, "error": err ?? "Access denied."]))
                    return
                }
                if let error = AgentLoop.shared.startBridgeGoal(text, appName: self.gatedApp(appName)) {
                    reply(Self.jsonLine(["ok": false, "error": error]))
                } else {
                    reply(Self.jsonLine(["ok": true, "started": text, "mode": self.executionMode.rawValue]))
                }
            }
        case "steer":
            let text = (dict["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { reply(Self.jsonLine(["ok": false, "error": "Missing steer text"])); return }
            DispatchQueue.main.async {
                reply(Self.jsonLine(AgentLoop.shared.steerBridgeTask(text)
                    ? ["ok": true, "steered": text]
                    : ["ok": false, "error": "No running task that was started over the bridge."]))
            }
        case "stop":
            DispatchQueue.main.async { [weak self] in
                self?.stop()
                reply(Self.jsonLine(["ok": true, "stopped": true]))
            }
        case "resume":
            reply(Self.jsonLine(["ok": false, "error": Self.resumeRefusal]))
        case "selftest":
            let checks = Self.runSelfTests()
            let allOK = checks.allSatisfy { ($0["ok"] as? Bool) == true }
            reply(Self.jsonLine(["ok": allOK, "checks": checks]))
        default:
            reply(Self.jsonLine(["ok": false, "error": "Unknown cmd: \(cmd)"]))
        }
    }

    private static func jsonLine(_ obj: [String: Any]) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: obj),
              let s = String(data: d, encoding: .utf8) else { return "{\"ok\":false}" }
        return s
    }

    static func emitSelfTestAndExit() -> Never {
        let checks = runSelfTests()
        let allOK = checks.allSatisfy { ($0["ok"] as? Bool) == true }
        print(jsonLine(["ok": allOK, "checks": checks]))
        fflush(stdout)
        exit(allOK ? 0 : 1)
    }

    static func runSelfTests() -> [[String: Any]] {
        var out: [[String: Any]] = []
        let s1 = CustomBrainSpec.parse("ollama:qwen2.5vl:7b")
        out.append(["name": "parse_ollama", "ok": s1.isLocalOnly && !s1.needsAPIKey])
        let s2 = CustomBrainSpec.parse("https://openrouter.ai/api/v1 | google/gemini-2.5-flash")
        out.append(["name": "parse_openrouter", "ok": !s2.isLocalOnly && s2.needsAPIKey])
        let s3 = CustomBrainSpec.parse("cli: codex exec --skip-git-repo-check")
        out.append(["name": "parse_cli", "ok": !s3.isLocalOnly && !s3.needsAPIKey])
        let e1 = CustomBrainSpec.parse("https://api.openai.com/v1 | m"), e2 = CustomBrainSpec.parse("https://API.openai.com:443/x | n")
        let e3 = CustomBrainSpec.parse("https://api.openai.com.evil.example/v1 | m"), e4 = CustomBrainSpec.parse("http://api.openai.com/v1 | m")
        let e5 = CustomBrainSpec.parse("http://127.0.0.1:1234/v1 | m"), e6 = CustomBrainSpec.parse("http://127.0.0.1@evil.example/v1 | m")
        out.append(["name": "api_key_bound_to_server", "ok": e1.keyAccount == e2.keyAccount && e1.keyAccount != e3.keyAccount
            && e1.keyAccount != e4.keyAccount && e1.keyAccount != KeychainStore.defaultAccount
            && !e1.isInsecureRemote && e4.isInsecureRemote && !e5.isInsecureRemote && e6.isInsecureRemote])

        let rSafe = Guard.classifyAction(AgentAction(kind: .hover, reason: "hover menu"), targetRole: "AXButton", targetLabel: "View", windowTitle: "Notes")
        let rMed = Guard.classifyAction(AgentAction(kind: .click, reason: "click View"), targetRole: "AXButton", targetLabel: "View", windowTitle: "Notes")
        let rRisky = Guard.classifyAction(AgentAction(kind: .click, reason: "click Send"), targetRole: "AXButton", targetLabel: "Send", windowTitle: "Mail")
        let rNever = Guard.classifyAction(AgentAction(kind: .type, text: "secret"), targetRole: "AXSecureTextField", targetLabel: "Password", windowTitle: "Login")
        out.append(["name": "guard_tiers", "ok": rSafe == .safe && rMed == .medium && rRisky == .risky && rNever == .never])

        let fakeScope = ScopeTarget(mode: .window, pid: 4242, bundleID: "com.test.vault", appName: "Chrome", windowTitle: "Vault", windowID: 777)
        let wDock = ScopeLock.WindowSnapshot(windowID: 19, ownerPID: 667, layer: 20, title: "Dock", bounds: CGRect(x: 0, y: 0, width: 1800, height: 1169), alpha: 1.0, ownerName: "Dock")
        let wMenubar = ScopeLock.WindowSnapshot(windowID: 11, ownerPID: 411, layer: 24, title: "Menubar", bounds: CGRect(x: 0, y: 0, width: 1800, height: 39), alpha: 1.0, ownerName: "Window Server")
        let wOverlapForeign = ScopeLock.WindowSnapshot(windowID: 901, ownerPID: 9999, layer: 0, title: "Popup", bounds: CGRect(x: 120, y: 120, width: 80, height: 80), alpha: 1.0)
        let wLocked = ScopeLock.WindowSnapshot(windowID: 777, ownerPID: 4242, layer: 0, title: "Vault", bounds: CGRect(x: 100, y: 100, width: 500, height: 400), alpha: 1.0)
        let wOtherSameApp = ScopeLock.WindowSnapshot(windowID: 778, ownerPID: 4242, layer: 0, title: "Personal", bounds: CGRect(x: 650, y: 100, width: 500, height: 400), alpha: 1.0)
        let wins = [wDock, wMenubar, wOverlapForeign, wLocked, wOtherSameApp]

        let c1 = ScopeLock.shared.validateAction(AgentAction(kind: .click, point: CGPoint(x: 350, y: 300)), targetAppPID: 4242, scope: fakeScope, windowList: wins).ok
        let c2 = !ScopeLock.shared.validateAction(AgentAction(kind: .click, point: CGPoint(x: 150, y: 150)), targetAppPID: 4242, scope: fakeScope, windowList: wins).ok
        let c3 = !ScopeLock.shared.validateAction(AgentAction(kind: .click, point: CGPoint(x: 750, y: 200)), targetAppPID: 4242, scope: fakeScope, windowList: wins).ok
        let c4 = !ScopeLock.shared.validateAction(AgentAction(kind: .click, point: CGPoint(x: 50, y: 50)), targetAppPID: 4242, scope: fakeScope, windowList: wins).ok
        let c5 = !ScopeLock.shared.validateAction(AgentAction(kind: .key, text: "cmd+tab"), targetAppPID: 4242, scope: fakeScope, windowList: wins).ok
            && !ScopeLock.shared.validateAction(AgentAction(kind: .key, text: "cmd+q"), targetAppPID: 4242, scope: fakeScope, windowList: wins).ok
        let c6 = !ScopeLock.shared.validateAction(AgentAction(kind: .click, point: CGPoint(x: 350, y: 300)), targetAppPID: 9999, scope: fakeScope, windowList: wins).ok
        out.append(["name": "scope_window_fence", "ok": c1 && c2 && c3 && c4 && c5 && c6])

        let appScope = ScopeTarget(mode: .app, pid: 5555, bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "", windowID: nil)
        let wTgFront = ScopeLock.WindowSnapshot(windowID: 13, ownerPID: 7777, layer: 0, title: "Telegram", bounds: CGRect(x: 150, y: 150, width: 100, height: 100), alpha: 1.0)
        let wSaf1 = ScopeLock.WindowSnapshot(windowID: 10, ownerPID: 5555, layer: 0, title: "Safari 1", bounds: CGRect(x: 100, y: 100, width: 600, height: 500), alpha: 1.0)
        let wSaf2 = ScopeLock.WindowSnapshot(windowID: 11, ownerPID: 5555, layer: 0, title: "Safari 2", bounds: CGRect(x: 750, y: 100, width: 500, height: 500), alpha: 1.0)
        let wFinder = ScopeLock.WindowSnapshot(windowID: 12, ownerPID: 6666, layer: 0, title: "Finder", bounds: CGRect(x: 1300, y: 100, width: 400, height: 400), alpha: 1.0)
        let appWins = [wDock, wMenubar, wTgFront, wSaf1, wSaf2, wFinder]

        let a1 = ScopeLock.shared.validateAction(AgentAction(kind: .click, point: CGPoint(x: 400, y: 300)), targetAppPID: 5555, scope: appScope, windowList: appWins).ok
        let a2 = ScopeLock.shared.validateAction(AgentAction(kind: .click, point: CGPoint(x: 900, y: 300)), targetAppPID: 5555, scope: appScope, windowList: appWins).ok
        let a3 = !ScopeLock.shared.validateAction(AgentAction(kind: .click, point: CGPoint(x: 1400, y: 300)), targetAppPID: 5555, scope: appScope, windowList: appWins).ok
        let a4 = !ScopeLock.shared.validateAction(AgentAction(kind: .click, point: CGPoint(x: 180, y: 180)), targetAppPID: 5555, scope: appScope, windowList: appWins).ok

        let wPopup = ScopeLock.WindowSnapshot(windowID: 801, ownerPID: 5048, layer: 0, title: "Translate this page?", bounds: CGRect(x: 900, y: 120, width: 240, height: 90), alpha: 1.0)
        let wMain = ScopeLock.WindowSnapshot(windowID: 802, ownerPID: 5048, layer: 0, title: "YouTube Studio", bounds: CGRect(x: 100, y: 80, width: 1200, height: 800), alpha: 1.0)
        let pickedMain = ScopeLock.pickMainWindow(from: [wPopup, wMain])?.windowID == 802
        out.append(["name": "scope_app_and_popup_filter", "ok": a1 && a2 && a3 && a4 && pickedMain])

        let authBlocked = SafariBridge.isAuthOrSensitiveURL("https://accounts.google.com/signin/v2")
            && SafariBridge.isAuthOrSensitiveURL("https://checkout.stripe.com/pay")
            && !SafariBridge.isAuthOrSensitiveURL("https://studio.youtube.com/channel/UC123/videos")
        let jsonSafe = SafariBridge.jsonLiteral("a\");alert(1);//") == "\"a\\\");alert(1);//\""
        let inAppBehindOK = ScopeLock.shared.validateInAppBounds(CGPoint(x: 180, y: 180), targetAppPID: 5555, scope: appScope, windowList: appWins).ok
        let physicalBehindBlocked = !ScopeLock.shared.validateAction(AgentAction(kind: .click, point: CGPoint(x: 180, y: 180)), targetAppPID: 5555, scope: appScope, windowList: appWins).ok
        let outsideFinderBlocked = !ScopeLock.shared.validateInAppBounds(CGPoint(x: 1400, y: 300), targetAppPID: 5555, scope: appScope, windowList: appWins).ok
        out.append(["name": "safari_js_bridge_guards", "ok": authBlocked && jsonSafe && inAppBehindOK && physicalBehindBlocked && outsideFinderBlocked])

        let d1 = Guard.containsRestrictedPath("~/.ssh/id_ed25519")
        let d2 = Guard.containsRestrictedPath("/Users/tolik/Library/Keychains/login.keychain-db")
        let d3 = Guard.containsRestrictedPath("/Users/tolik/Library/Application Support/Google/Chrome/Default/Cookies")
        let d4 = !Guard.containsRestrictedPath("/Users/tolik/Projects/video/thumbnail.png")
            && !Guard.containsRestrictedPath("/Users/tolik/Projects/environment.png")
        let d5 = Guard.classifyAction(AgentAction(kind: .type, text: "~/.ssh/id_rsa"), targetRole: "AXTextField", targetLabel: "Go to Folder", windowTitle: "Open") == .never
        let d6 = Guard.classifyAction(AgentAction(kind: .click, reason: "click"), targetRole: "AXButton", targetLabel: "Allow", windowTitle: "Privacy & Security", appBundleID: "com.apple.systempreferences", appName: "System Settings") == .never
        let d7 = Guard.classifyAction(AgentAction(kind: .click, reason: "click"), targetRole: "AXButton", targetLabel: "Open", windowTitle: "Passwords", appBundleID: "com.apple.keychainaccess", appName: "Keychain Access") == .never
        let d8 = Guard.classifyAction(AgentAction(kind: .type, text: "echo hi"), targetRole: "AXTextArea", targetLabel: "Shell", windowTitle: "zsh", appBundleID: "com.apple.Terminal", appName: "Terminal") == .risky
        out.append(["name": "system_wide_defenses", "ok": d1 && d2 && d3 && d4 && d5 && d6 && d7 && d8])

        // 11. Publishing grace & upload file-dialog safety guards
        let pubAct = AgentAction(kind: .click, point: CGPoint(x: 100, y: 100), text: "", reason: "Publish video")
        let delAct = AgentAction(kind: .click, point: CGPoint(x: 100, y: 100), text: "", reason: "Delete video")
        let rightClickFile = AgentAction(kind: .rightClick, point: CGPoint(x: 100, y: 100), text: "", reason: "Context menu")
        let pdfUpload = AgentAction(kind: .type, point: nil, text: "/Users/tolik/Desktop/secret.pdf", reason: "Select file")
        let mp4Upload = AgentAction(kind: .type, point: nil, text: "/Users/tolik/Movies/cut.mp4", reason: "Select file")
        let gracePubOK = Guard.canUsePublishingGrace(pubAct, targetLabel: "Publish", windowTitle: "YouTube Studio", appBundleID: "com.apple.Safari")
        let graceDelBlocked = !Guard.canUsePublishingGrace(delAct, targetLabel: "Delete", windowTitle: "YouTube Studio", appBundleID: "com.apple.Safari")
        let graceTermBlocked = !Guard.canUsePublishingGrace(pubAct, targetLabel: "Run", windowTitle: "zsh", appBundleID: "com.apple.Terminal")
        let dialogRightBlocked = Guard.classifyAction(rightClickFile, targetRole: "AXOutline", targetLabel: "cut.mp4", windowTitle: "Open", appBundleID: "com.apple.Safari", appName: "Safari", isInsideFileDialog: true) == .never
        let dialogPdfRisky = Guard.classifyAction(pdfUpload, targetRole: "AXTextField", targetLabel: "Open", windowTitle: "Open", appBundleID: "com.apple.Safari", appName: "Safari", isInsideFileDialog: true) == .risky
        let dialogPdfNoGrace = !Guard.canUsePublishingGrace(pdfUpload, targetLabel: "Open", windowTitle: "Open", appBundleID: "com.apple.Safari", isInsideFileDialog: true)
        let dialogMp4Medium = Guard.classifyAction(mp4Upload, targetRole: "AXTextField", targetLabel: "Open", windowTitle: "Open", appBundleID: "com.apple.Safari", appName: "Safari", isInsideFileDialog: true) == .medium
        let graceLabelOK = Biometric.formattedGrace(3600) == "60m" && Biometric.formattedGrace(14400) == "4h" && Biometric.formattedGrace(18000) == "5h" && Biometric.formattedGrace(9000) == "2h 30m" && Biometric.formattedGrace(45) == "45s" && AgentModel.parseGraceMinutes("4h") == 240 && AgentModel.parseGraceMinutes("2h 30m") == 150 && AgentModel.parseGraceMinutes("4ч") == 240 && AgentModel.parseGraceMinutes("2ч 30м") == 150 && AgentModel.parseGraceMinutes("9ч") == 300 && Guard.isNeverApp(bundleID: "", appName: "Keychain Access")
        out.append(["name": "publishing_grace_and_upload_guard", "ok": gracePubOK && graceDelBlocked && graceTermBlocked && dialogRightBlocked && dialogPdfRisky && dialogPdfNoGrace && dialogMp4Medium && graceLabelOK])

        // 10. Default app + 3s access policy + additive app session
        let safariScope = ScopeTarget(mode: .app, pid: 2359, bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "", windowID: nil)
        let winScope = ScopeTarget(mode: .window, pid: 2359, bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Tab", windowID: 123)
        let notesApproved = [ScopeLock.ApprovedApp(pid: 9001, bundleID: "com.apple.Notes", appName: "Notes")]
        let pol1 = AgentModel.evaluateAccessDecision(requestedApp: nil, scope: nil, defaultSafariOnly: true, defaultApp: "Safari") == .promptAutoAllow(appName: "Safari", seconds: 3)
        let pol2 = AgentModel.evaluateAccessDecision(requestedApp: nil, scope: nil, defaultSafariOnly: true, defaultApp: "Final Cut Pro") == .promptAutoAllow(appName: "Final Cut Pro", seconds: 3)
        let pol3 = AgentModel.evaluateAccessDecision(requestedApp: "Final Cut Pro", scope: nil, defaultSafariOnly: true, defaultApp: "Final Cut Pro") == .promptAutoAllow(appName: "Final Cut Pro", seconds: 3)
        let pol4 = AgentModel.evaluateAccessDecision(requestedApp: "Notes", scope: nil, defaultSafariOnly: true, defaultApp: "Safari") == .promptRequireTouchID(appName: "Notes", timeoutSeconds: 30)
        let pol5: Bool = {
            if case .deny = AgentModel.evaluateAccessDecision(requestedApp: "Keychain Access", scope: nil, defaultSafariOnly: true, defaultApp: "Safari") { return true }
            return false
        }()
        let pol6 = AgentModel.evaluateAccessDecision(requestedApp: "Safari", scope: safariScope, defaultSafariOnly: true, defaultApp: "Safari") == .allowImmediately
        let pol7WinDeny: Bool = {
            if case .deny = AgentModel.evaluateAccessDecision(requestedApp: "Notes", scope: winScope, defaultSafariOnly: true, defaultApp: "Safari") { return true }
            return false
        }()
        let pol8AppPrompt = AgentModel.evaluateAccessDecision(requestedApp: "Notes", scope: safariScope, defaultSafariOnly: true, defaultApp: "Safari") == .promptRequireTouchID(appName: "Notes", timeoutSeconds: 30)
        let pol9AppAllowed = AgentModel.evaluateAccessDecision(requestedApp: "Notes", scope: safariScope, defaultSafariOnly: true, defaultApp: "Safari", approvedApps: notesApproved) == .allowImmediately
        out.append(["name": "safari_default_access_policy", "ok": pol1 && pol2 && pol3 && pol4 && pol5 && pol6 && pol7WinDeny && pol8AppPrompt && pol9AppAllowed])

        let key = ControlServer.makeToken() ?? ""
        let other = ControlServer.makeToken() ?? ""
        let json = "{\"cmd\":\"stop\",\"token\":\"\(key)\"}"
        let accepted = key.count == 64 && key != other
            && ControlServer.authorize("\(key) move 1 2", token: key) == "move 1 2"
            && ControlServer.authorize(json, token: key) == json
        let rejected = ["", "status", "stop", key, "\(other) status", "POST / HTTP/1.1", "GET /?t=\(key) HTTP/1.1",
                        "Host: 127.0.0.1:8765", "{\"cmd\":\"stop\"}", "{\"cmd\":\"stop\",\"token\":\"\(other)\"}", "{broken"]
            .allSatisfy { ControlServer.authorize($0, token: key) == nil }
            && ControlServer.authorize("x status", token: "") == nil
        let tokenFile = FileManager.default.temporaryDirectory.appendingPathComponent("autopilot-selftest-\(UUID().uuidString)")
        let wrote = ControlServer.writeToken(other, to: tokenFile) && ControlServer.writeToken(key, to: tokenFile)
        let perms = (try? FileManager.default.attributesOfItem(atPath: tokenFile.path))?[.posixPermissions] as? Int
        let stored = (try? String(contentsOf: tokenFile, encoding: .utf8)) == key
        unlink(tokenFile.path)
        out.append(["name": "control_token", "ok": accepted && rejected && wrote && perms == 0o600 && stored])

        let modes = SafetyStore.resolveMode(preference: "skydiveFlow", confirmed: "skydiveFlow") == .skydiveFlow
            && SafetyStore.resolveMode(preference: "stepByStep", confirmed: "stepByStep") == .stepByStep
            && SafetyStore.resolveMode(preference: "skydiveFlow", confirmed: nil) == .dryRun
            && SafetyStore.resolveMode(preference: "skydiveFlow", confirmed: "stepByStep") == .dryRun
            && SafetyStore.resolveMode(preference: nil, confirmed: "skydiveFlow") == .dryRun
            && SafetyStore.resolveMode(preference: "junk", confirmed: "junk") == .dryRun
        let strict = !SafetyStore.resolveStrict(preference: false, confirmed: "off")
            && SafetyStore.resolveStrict(preference: false, confirmed: nil)
            && SafetyStore.resolveStrict(preference: true, confirmed: "off")
            && SafetyStore.resolveStrict(preference: nil, confirmed: "off")
        out.append(["name": "safety_state_confirmation", "ok": modes && strict])

        let gate = !SafetyStore.resolveSafariOnly(preference: false, confirmed: "off")
            && SafetyStore.resolveSafariOnly(preference: false, confirmed: nil)
            && SafetyStore.resolveSafariOnly(preference: true, confirmed: "off")
            && SafetyStore.resolveSafariOnly(preference: nil, confirmed: "off")
            && SafetyStore.resolveDefaultApp(preference: "Notes", confirmed: "Notes") == "Notes"
            && SafetyStore.resolveDefaultApp(preference: "Notes", confirmed: nil) == "Safari"
            && SafetyStore.resolveDefaultApp(preference: "Terminal", confirmed: "Notes") == "Safari"
            && SafetyStore.resolveDefaultApp(preference: nil, confirmed: "Notes") == "Safari"
            && SafetyStore.resolveDefaultApp(preference: "  ", confirmed: "  ") == "Safari"
        out.append(["name": "access_gate_confirmation", "ok": gate])

        func reset(_ mode: String?, _ resolved: ExecutionMode, strict: Bool? = nil, gate: Bool? = nil, app: String? = nil) -> Bool {
            SafetyStore.wasReset(modePreference: mode, mode: resolved, strictPreference: strict, strict: true,
                                 gatePreference: gate, gate: true, appPreference: app, app: "Safari")
        }
        out.append(["name": "safety_reset_notice", "ok": reset("skydiveFlow", .dryRun) && reset("stepByStep", .dryRun)
            && reset(nil, .dryRun, strict: false) && reset(nil, .dryRun, gate: false) && reset(nil, .dryRun, app: "Notes")
            && !reset(nil, .dryRun) && !reset("dryRun", .dryRun, strict: true, gate: true, app: "safari")
            && !reset("skydiveFlow", .skydiveFlow) && !reset("junk", .dryRun)])

        let large = CGSize(width: 900, height: 600), line = CGSize(width: 500, height: 22)
        out.append(["name": "snap_large_text_inputs", "ok": AgentLoop.snapAccepts(role: "AXTextField", secure: false, size: line)
            && AgentLoop.snapAccepts(role: "AXTextArea", secure: false, size: large)
            && AgentLoop.snapAccepts(role: "AXGroup", secure: true, size: large)
            && !AgentLoop.snapAccepts(role: "AXGroup", secure: false, size: large)
            && !AgentLoop.snapAccepts(role: "AXStaticText", secure: false, size: line)])

        out.append(["name": "waiting_step_keeps_plate", "ok": AgentLoop.settled(.idle, pendingPlate: "Step 1") == .agentStep("Step 1")
            && AgentLoop.settled(.idle, pendingPlate: nil) == .idle
            && AgentLoop.settled(.listening, pendingPlate: "Step 1") == .listening])

        out.append(["name": "ax_timeout_is_secure", "ok": AX.readsAsSecure(.cannotComplete, nil)
            && AX.readsAsSecure(.success, AX.secureRole) && !AX.readsAsSecure(.success, "AXTextField")
            && !AX.readsAsSecure(.noValue, nil) && !AX.readsAsSecure(.attributeUnsupported, nil)])

        let open = (authorized: true, ended: false), done = (authorized: true, ended: true)
        let silent = (authorized: false, ended: false)
        out.append(["name": "control_connection_cap", "ok": ControlServer.victim([open, silent, done, silent]) == 1
            && ControlServer.victim([open, done, done]) == 1 && ControlServer.victim([open, open]) == 0])
        func reply(_ text: String) -> VoiceController.SpokenReply { VoiceController.spokenReply(VoiceController.spokenWords(text)) }
        out.append(["name": "spoken_yes_no", "ok":
            ["Yes.", "yes please", "Yeah, do it!", "okay, go ahead", "all right", "please do", "Please do it", "Yes, please do it", "please go ahead", "так будь ласка", "Да, давай"].allSatisfy { reply($0) == .yes }
            && ["no thanks", "okay, cancel", "yes, stop", "don't", "never mind", "ні", "yes but wait"].allSatisfy { reply($0) == .no }
            && ["", "please", "будь ласка", "yes but open Safari", "okay open it", "so I think", "yesterday", "do", "one"].allSatisfy { reply($0) == .unclear }])

        out.append(["name": "task_stop_words", "ok": ["Stop.", "stop it please", "Стоп!", "cancel", "No, stop.", "OK stop", "Stop the task", "Stop, wait", "Нет, стоп", "Ні, стоп"].allSatisfy { VoiceController.isStopCommand($0) }
            && ["stop scrolling and click Save", "please", "open Safari", "no, wait", "don't stop", "stop the video"].allSatisfy { !VoiceController.isStopCommand($0) }
            && VoiceController.isContinueCommand("Continue.") && !VoiceController.isContinueCommand("continue to the next page")])

        func resume(idle: Bool = true, app: Bool = false, typed: Bool = false, bar: Bool = false, voice: Bool = false, breaks: Int = 0) -> AgentLoop.ResumeGate {
            AgentLoop.resumeGate(idle: idle, switchedApp: app, typed: typed, textBarOpen: bar, voiceBusy: voice, breaks: breaks)
        }
        out.append(["name": "resume_gate", "ok": resume() == .countdown && resume(idle: false) == .wait && resume(breaks: 2) == .countdown
            && [resume(app: true), resume(typed: true), resume(bar: true), resume(voice: true), resume(breaks: 3), resume(idle: false, typed: true)].allSatisfy { $0 == .enterOnly }
            && [0, 0.9, 1.2, 2.0, 2.7].map { AgentLoop.countdownNumber($0) } == [3, 3, 2, 1, 0]])
        out.append(["name": "ownui_and_scroll_overflow_guards", "ok": OwnUI.validWindowID(NSNotFound) == nil
            && OwnUI.validWindowID(-1) == nil && OwnUI.validWindowID(123) == 123
            && ActionRunner.clampedScrollStep(.nan, ticks: 6) == 0
            && ActionRunner.clampedScrollStep(1e15, ticks: 6) == 32_000])

        let spot = CGPoint(x: 10, y: 10)
        func unnamed(_ a: AgentAction, _ target: String = "", drop: String = "") -> Bool { Guard.isUnnamedPress(a, targetLabel: target, dropLabel: drop) }
        out.append(["name": "unnamed_click", "ok": unnamed(AgentAction(kind: .click, point: spot))
            && unnamed(AgentAction(kind: .doubleClick, point: spot)) && unnamed(AgentAction(kind: .rightClick, point: spot))
            && unnamed(AgentAction(kind: .type, point: spot, text: "a"))
            && unnamed(AgentAction(kind: .drag, pick: 1, point: spot, toPoint: spot), "File")
            && !unnamed(AgentAction(kind: .drag, pick: 1, point: spot, toPoint: spot), "File", drop: "Folder")
            && !unnamed(AgentAction(kind: .click, point: spot), "OK") && !unnamed(AgentAction(kind: .click, pick: 1, point: spot))
            && !unnamed(AgentAction(kind: .hover, point: spot)) && !unnamed(AgentAction(kind: .scroll, point: spot))
            && !unnamed(AgentAction(kind: .type, text: "a"))])

        let plate = CGRect(x: 100, y: 100, width: 200, height: 40)
        let own = [OwnUI.Surface(frame: CGRect(x: 0, y: 0, width: 2000, height: 1200), visible: true, clickThrough: true),
                   OwnUI.Surface(frame: plate, visible: true, clickThrough: false),
                   OwnUI.Surface(frame: CGRect(x: 600, y: 600, width: 100, height: 100), visible: false, clickThrough: false)]
        out.append(["name": "own_window_hit", "ok": OwnUI.hit(CGPoint(x: 150, y: 120), own) && !OwnUI.hit(CGPoint(x: 50, y: 50), own)
            && !OwnUI.hit(CGPoint(x: 650, y: 650), own) && !OwnUI.hit(CGPoint(x: 301, y: 120), own) && !OwnUI.hit(spot, [])])

        // A drag 150 pt to the right: the follow plate sits 26 pt right of the source, on the drop point.
        let from = CGPoint(x: 300, y: 400), to = CGPoint(x: 450, y: 400)
        let follow = CGRect(x: 326, y: 386, width: 240, height: 34)
        out.append(["name": "plate_makes_way", "ok": StopBadge.inTheWay(follow, of: [from, to])
            && !StopBadge.inTheWay(follow, of: [from]) && !StopBadge.inTheWay(follow, of: [])
            && StopBadge.inTheWay(nil, of: [from])   // not on screen yet: it cannot be known where it appears
            && !OwnUI.hit(to, [OwnUI.Surface(frame: follow, visible: true, clickThrough: true)])])
        return out + Guard.selfTests()
    }

    func startGraceCountdown() {
        graceCountdownTimer?.invalidate()
        touchIDGraceRemaining = Biometric.remainingGraceSeconds
        guard touchIDGraceRemaining > 0 else { return }
        graceCountdownTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] timer in
            DispatchQueue.main.async {
                let rem = Biometric.remainingGraceSeconds
                self?.touchIDGraceRemaining = rem
                if rem <= 0 {
                    timer.invalidate()
                    self?.graceCountdownTimer = nil
                }
            }
        }
    }

    func promptCustomPublishingGrace() {
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "Custom Touch ID window (max 5h)"
            alert.informativeText = "Enter a duration from 1 minute to 5 hours (for example: 30m, 2h, 2h 30m, 4h)."
            alert.alertStyle = .informational
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
            field.stringValue = Biometric.formattedGrace(self.customTouchIDGraceSeconds)
            field.placeholderString = "for example: 2h 30m"
            alert.accessoryView = field
            alert.addButton(withTitle: "Confirm with Touch ID")
            alert.addButton(withTitle: "Cancel")
            alert.window.initialFirstResponder = field
            let resp = alert.runModal()
            guard resp == .alertFirstButtonReturn else { return }
            guard let mins = Self.parseGraceMinutes(field.stringValue) else {
                self.status = "Invalid duration (max 5h)"
                return
            }
            self.customTouchIDGraceMinutes = mins
            self.requestTimedPublishingGrace(seconds: self.customTouchIDGraceSeconds)
        }
    }

    func requestTimedPublishingGrace(seconds: Int) {
        let targetApp = ScopeLock.shared.current.flatMap { NSRunningApplication(processIdentifier: $0.pid) }
            ?? NSWorkspace.shared.frontmostApplication
        guard let app = targetApp else {
            status = "No active target app for Touch ID grace"
            return
        }
        let name = app.localizedName ?? "App"
        let label = Biometric.formattedGrace(seconds)
        Biometric.require(reason: "enable \(label) publishing grace for \(name)", forPID: app.processIdentifier, graceSeconds: { seconds }) { [weak self] ok in
            if ok {
                self?.status = "Touch ID grace active (\(label)) for \(name)"
            }
        }
    }

    // MARK: commands from the brain: move X Y | click X Y | show | hide | stop | status
    private func run(_ p: [String]) -> String {
        guard let cmd = p.first else { return "ok" }
        switch cmd {
        case "stop": stop(); return "stopped"
        case "resume": return "refused: \(Self.resumeRefusal)"
        case "status": return stopped ? "stopped" : "idle"
        default: break
        }
        if stopped { return "stopped" }          // refuse everything while stopped
        switch cmd {
        case "move" where p.count == 3:
            if let x = Double(p[1]), let y = Double(p[2]) {
                guard ScopeLock.shared.validatePoint(CGPoint(x: x, y: y)).ok else { return "blocked: outside locked scope" }
                status = "Moving to (\(Int(x)), \(Int(y)))"; cursor?.move(to: CGPoint(x: x, y: y)); idleSoon()
            }
        case "click" where p.count == 3:
            if let x = Double(p[1]), let y = Double(p[2]) {
                guard ScopeLock.shared.validatePoint(CGPoint(x: x, y: y)).ok else { return "blocked: outside locked scope" }
                status = "Click at (\(Int(x)), \(Int(y)))"; cursor?.click(at: CGPoint(x: x, y: y)); idleSoon()
            }
        case "fx" where p.count == 2:     // preview an effect: fx listening|thinking|ask|ok|fail|none
            let modes: [String: AgentCursor.Mode] = ["listening": .listening, "thinking": .thinking, "ask": .ask, "ok": .ok, "fail": .fail, "none": .none]
            if let m = modes[p[1]] { cursor?.show(); cursor?.setMode(m) }
        case "dock" where p.count >= 2:   // test: glide to an app's Dock icon (no action afterwards). Replies with the reason if it cannot.
            if let s = ScopeLock.shared.current { return "blocked: locked to \(s.shortTitle)" }
            let name = p.dropFirst().joined(separator: " ")
            return DockLaunch.glide(to: name, status: "Test: \(name) in the Dock", then: { _ in VoiceController.shared.say("Test done", seconds: 2) }) ? "ok" : "no: \(DockLaunch.lastFailure)"
        case "show": cursor?.show()
        case "hide": cursor?.hide()
        default: break
        }
        sync()
        return "ok"
    }

    private func schedule(after t: Double, _ block: @escaping () -> Void) {
        let w = DispatchWorkItem(block: block)
        pending.append(w)
        DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: w)
    }

    private func idleSoon() { schedule(after: 1.5) { [weak self] in if self?.stopped == false { self?.status = "Idle" } } }

    /// Keep the menu checkmark in step with the real state (without re-triggering didSet).
    private func sync() {
        let v = cursor?.isVisible ?? false
        if v != cursorVisible { syncing = true; cursorVisible = v; syncing = false }
    }

    func demo() {
        if let s = ScopeLock.shared.current { status = "Blocked: locked to \(s.shortTitle)"; return }
        guard !stopped, let f = NSScreen.main?.frame else { return }
        let stops: [(Double, Double)] = [(0.2, 0.25), (0.75, 0.3), (0.7, 0.75), (0.25, 0.7), (0.5, 0.5)]
        for (i, s) in stops.enumerated() {
            schedule(after: Double(i) * 1.1) { [weak self] in
                guard let self = self, !self.stopped else { return }
                self.status = "Demo tour: step \(i + 1) of \(stops.count)"
                let pt = CGPoint(x: f.width * s.0, y: f.height * s.1)
                if i == stops.count - 1 { self.cursor?.click(at: pt) } else { self.cursor?.move(to: pt) }
                self.sync()
            }
        }
        schedule(after: Double(stops.count) * 1.1 + 0.5) { [weak self] in if self?.stopped == false { self?.status = "Idle" } }
    }
}
