import AppKit
import Foundation
import LocalAuthentication

/// Execution mode for UI actions:
/// - dryRun: default safe preview (never clicks/types)
/// - stepByStep: asks Enter before every step
/// - skydiveFlow: continuous SkyDive loop with real-mouse yield; risky actions still pause for Touch ID
enum ExecutionMode: String, CaseIterable {
    case dryRun = "dryRun"
    case stepByStep = "stepByStep"
    case skydiveFlow = "skydiveFlow"

    var title: String {
        switch self {
        case .dryRun: return "Dry-run (preview)"
        case .stepByStep: return "Step-by-step (Enter)"
        case .skydiveFlow: return "SkyDive Flow"
        }
    }

    /// Higher rank = more restrictive/safer. Lowering rank (loosening restrictions) requires Touch ID.
    var safetyRank: Int {
        switch self {
        case .dryRun: return 2
        case .stepByStep: return 1
        case .skydiveFlow: return 0
        }
    }
}

/// Safety frame. The RISK of an action is decided HERE, in code, by its type. No model (this one or any you connect later) can lower it.
enum Risk: String {
    case safe      // open / show / polite quit / hover / scroll / wait
    case medium    // run a recorded task, real clicks, drag, typing
    case risky     // move to Trash, rename, overwrite, install, delete/send: Touch ID EVERY time, never by voice
    case never     // permanent delete, passwords, payments, destructive shell: refused

    /// Unknown action types fail closed.
    static func of(intent: String) -> Risk {
        switch intent {
        case "open_app", "open_folder", "open_url", "select_file", "quit_app", "ask_topic": return .safe
        case "run_task", "do_ui": return .medium
        case "howto": return .safe
        case "trash_file", "rename_file", "move_file", "install_app": return .risky
        default: return .never
        }
    }

    var label: String { switch self { case .safe: return "safe"; case .medium: return "keyboard only"; case .risky: return "Touch ID"; case .never: return "not allowed" } }
    var symbol: String { switch self { case .safe: return "checkmark.shield"; case .medium: return "keyboard"; case .risky: return "touchid"; case .never: return "nosign" } }
    var allowsVoice: Bool { self == .safe }
}

enum Guard {
    static func containsRestrictedPath(_ text: String) -> Bool {
        let lower = text.lowercased()
            .replacingOccurrences(of: "%2f", with: "/")
            .replacingOccurrences(of: "\\", with: "/")
        let restrictedTokens = [
            "/.ssh", "~.ssh", "/.aws", "/.gnupg", "/.kube", "/.netrc", "/.npmrc",
            "/library/keychains", ".keychain",
            "/library/application support/google/chrome", "/library/application support/brave",
            "/library/application support/autopilot-mac/vault", "history.sqlite",
            "/library/cookies", "/library/safari", "/library/mail", "/library/messages",
            "/etc/shadow", "/etc/sudoers", "/etc/passwd", "/private/etc/", "/system/library/",
            "id_rsa", "id_ed25519", "-----begin "
        ]
        if restrictedTokens.contains(where: { lower.contains($0) }) { return true }
        if lower.range(of: "(?:^|[\\s/\"'])\\.env(?:\\.|$|[\\s\"'])", options: .regularExpression) != nil {
            return true
        }
        return false
    }

    static func validateClipboardPaste() -> (ok: Bool, reason: String) {
        let pb = NSPasteboard.general
        let secretTypes: Set<String> = [
            "org.nspasteboard.ConcealedType",
            "com.agilebits.onepassword",
            "de.petermaurer.TransientPasteboardType"
        ]
        if let types = pb.types, types.contains(where: { secretTypes.contains($0.rawValue) }) {
            return (false, "Clipboard contains a concealed password/secret.")
        }
        let str = pb.string(forType: .string) ?? ""
        if containsRestrictedPath(str) {
            return (false, "Clipboard contains a restricted system or secret path.")
        }
        return (true, "ok")
    }

    private static let safeMediaExtensions: Set<String> = [
        "mp4", "mov", "m4v", "webm", "mkv", "avi", "prores",
        "png", "jpg", "jpeg", "webp", "heic", "heif", "gif", "tiff", "svg",
        "mp3", "wav", "m4a", "aac", "flac", "aiff",
        "srt", "vtt", "ass"
    ]

    /// Detects explicit file paths or filenames with extensions outside safe media formats (e.g. .pdf, .zip, .json, .docx).
    static func isNonMediaFilePath(_ text: String) -> Bool {
        let lower = text.lowercased()
        let pattern = "(?:^|[\\s\"'(/\\\\])[^\\s\"'<>|]+\\.([a-z0-9]{2,6})(?=$|[\\s\"'),;])"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return false }
        let range = NSRange(lower.startIndex..<lower.endIndex, in: lower)
        let matches = regex.matches(in: lower, range: range)
        for m in matches {
            guard m.numberOfRanges > 1, let extRange = Range(m.range(at: 1), in: lower) else { continue }
            let ext = String(lower[extRange])
            // Ignore common web domains/TLDs when no path separator is present
            let webTLDs: Set<String> = ["com", "org", "net", "io", "ai", "dev", "app", "co", "uk", "ua", "ru", "edu", "gov", "html", "htm"]
            let fullMatch = Range(m.range(at: 0), in: lower).map { String(lower[$0]) } ?? ""
            if !fullMatch.contains("/") && !fullMatch.contains("\\") && webTLDs.contains(ext) {
                continue
            }
            if !safeMediaExtensions.contains(ext) {
                return true
            }
        }
        return false
    }

    static func isFileDialogContext(windowTitle: String, hasSheet: Bool = false) -> Bool {
        if hasSheet { return true }
        let lower = windowTitle.lowercased()
        let tokens = ["open", "choose", "upload", "select file", "attach", "открыть", "выбрать", "вибрати", "загрузить"]
        return tokens.contains(where: { lower == $0 || lower.hasPrefix($0 + " ") || lower.contains("file upload") })
    }

    static func isNeverApp(bundleID: String, appName: String) -> Bool {
        let lowerBundle = bundleID.lowercased()
        let lowerApp = appName.lowercased()
        let neverBundles: Set<String> = [
            "com.apple.keychainaccess", "com.apple.passwords", "com.apple.securityagent",
            "com.apple.coreservices.securityagent", "com.1password.1password", "com.bitwarden.desktop"
        ]
        let neverAppNames: Set<String> = ["keychain access", "passwords", "securityagent", "1password", "bitwarden"]
        return neverBundles.contains(lowerBundle) || neverAppNames.contains(lowerApp)
    }

    static func classifyAction(
        _ action: AgentAction,
        targetRole: String,
        targetLabel: String,
        windowTitle: String,
        appBundleID: String = "",
        appName: String = "",
        isInsideFileDialog: Bool = false
    ) -> Risk {
        let lowerLabel = targetLabel.lowercased()
        let lowerText = action.text.lowercased()
        let lowerReason = action.reason.lowercased()
        let combined = "\(lowerLabel) \(lowerReason)"
        let lowerBundle = appBundleID.lowercased()
        let lowerApp = appName.lowercased()
        let lowerWin = windowTitle.lowercased()

        // 0. NEVER-APPS & TCC self-escalation protection
        if isNeverApp(bundleID: lowerBundle, appName: lowerApp) { return .never }

        if lowerBundle == "com.apple.systempreferences" || lowerBundle == "com.apple.settings" ||
           lowerApp == "system settings" || lowerApp == "system preferences" {
            let privContext = "\(lowerWin) \(lowerLabel)"
            let privTokens = [
                "privacy", "security", "accessibility", "screen recording", "automation", "full disk",
                "touch id", "конфиденциальност", "безопасност", "приватн", "безпек"
            ]
            if privTokens.contains(where: { privContext.contains($0) }) { return .never }
        }

        // 1. NEVER: password fields, destructive shell commands, restricted paths, concealed clipboard, permanent delete / payments
        if targetRole == "AXSecureTextField" { return .never }
        if action.kind == .type && containsRestrictedPath(action.text) { return .never }
        if action.kind == .type || action.kind == .key {
            let shellDanger = ["rm -rf", "rm -fr", "mkfs", "dd if=", ":(){", "sudo rm"]
            if shellDanger.contains(where: { lowerText.contains($0) }) { return .never }
            if action.kind == .key {
                let norm = normalizeCombo(lowerText)
                if norm == "cmd+shift+delete" { return .never }
                if (norm == "cmd+v" || norm == "command+v") && !validateClipboardPaste().ok { return .never }
            }
        }
        let neverPhrases = [
            "pay now", "buy now", "place order", "complete purchase", "checkout",
            "empty trash", "delete permanently", "permanently delete",
            "оплатить", "купить", "очистить корзину", "сплатити"
        ]
        if neverPhrases.contains(where: { combined.contains($0) }) { return .never }

        // 1.5 FILE DIALOG GUARD: allow media selection, block right-click/drag/cmd+delete, elevate non-media files to Touch ID
        let inFileDialog = isInsideFileDialog || isFileDialogContext(windowTitle: windowTitle)
        if inFileDialog {
            if action.kind == .rightClick || action.kind == .drag { return .never }
            if action.kind == .key {
                let norm = normalizeCombo(lowerText)
                if norm == "cmd+delete" || norm == "cmd+backspace" { return .never }
            }
            if isNonMediaFilePath(action.text) || isNonMediaFilePath(targetLabel) || isNonMediaFilePath(action.reason) {
                return .risky
            }
        }

        // 2. RISKY: irreversible actions (delete, send, publish, overwrite, trash) & script/terminal apps -> Touch ID every time
        if action.kind == .key {
            let norm = normalizeCombo(lowerText)
            if norm == "cmd+delete" || norm == "cmd+backspace" || norm == "cmd+return" || norm == "cmd+enter" {
                return .risky
            }
        }
        let riskyWords = [
            "delete", "remove", "move to trash", "trash", "erase", "format", "uninstall",
            "send", "send message", "send mail", "post", "publish", "submit", "overwrite",
            "replace", "don't save", "dont save",
            "удалить", "отправить", "опубликовать", "видалити", "надіслати"
        ]
        for w in riskyWords {
            if matchesWordOrPhrase(w, in: combined) { return .risky }
        }
        let riskyBundles: Set<String> = [
            "com.apple.terminal", "com.googlecode.iterm2", "dev.warp.warp-stable", "com.mitchellh.ghostty",
            "com.apple.scripteditor2", "com.apple.automator", "com.apple.systempreferences", "com.apple.settings"
        ]
        if riskyBundles.contains(lowerBundle) {
            switch action.kind {
            case .click, .doubleClick, .rightClick, .type, .key: return .risky
            default: break
            }
        }

        // 3. SAFE vs MEDIUM
        switch action.kind {
        case .hover, .scroll, .wait, .done, .askUser:
            return .safe
        case .click, .doubleClick, .rightClick, .drag, .type, .key:
            return .medium
        }
    }

    /// Destructive actions, Terminal/Script/Settings apps, and non-media files NEVER qualify for timed Touch ID grace.
    static func canUsePublishingGrace(
        _ action: AgentAction,
        targetLabel: String,
        windowTitle: String,
        appBundleID: String = "",
        isInsideFileDialog: Bool = false
    ) -> Bool {
        let lowerBundle = appBundleID.lowercased()
        let riskyBundles: Set<String> = [
            "com.apple.terminal", "com.googlecode.iterm2", "dev.warp.warp-stable", "com.mitchellh.ghostty",
            "com.apple.scripteditor2", "com.apple.automator", "com.apple.systempreferences", "com.apple.settings"
        ]
        if riskyBundles.contains(lowerBundle) { return false }
        if action.kind == .key {
            let norm = normalizeCombo(action.text.lowercased())
            if norm == "cmd+delete" || norm == "cmd+backspace" { return false }
        }
        let inFileDialog = isInsideFileDialog || isFileDialogContext(windowTitle: windowTitle)
        if inFileDialog && (isNonMediaFilePath(action.text) || isNonMediaFilePath(targetLabel) || isNonMediaFilePath(action.reason)) {
            return false
        }
        let combined = "\(targetLabel.lowercased()) \(action.reason.lowercased())"
        let destructiveWords = [
            "delete", "remove", "move to trash", "trash", "erase", "format", "uninstall",
            "overwrite", "replace", "don't save", "dont save",
            "удалить", "видалити", "очистить"
        ]
        for w in destructiveWords {
            if matchesWordOrPhrase(w, in: combined) { return false }
        }
        return true
    }

    private static func normalizeCombo(_ s: String) -> String {
        let parts = s.split(whereSeparator: { $0 == "+" || $0 == " " || $0 == "-" }).map { String($0) }
        return parts.joined(separator: "+")
    }

    private static func matchesWordOrPhrase(_ needle: String, in haystack: String) -> Bool {
        if needle.contains(" ") { return haystack.contains(needle) }
        let pattern = "\\b" + NSRegularExpression.escapedPattern(for: needle) + "\\b"
        return haystack.range(of: pattern, options: .regularExpression) != nil
    }
}

enum Biometric {
    private static var activeContext: LAContext?
    private static var graceUntil: Date?
    private static var graceAppPID: pid_t?

    /// When true (default), requires Touch ID biometrics only — blocks Mac password fallback.
    static var strictOnly: Bool {
        if UserDefaults.standard.object(forKey: "strictTouchID") == nil { return true }
        return UserDefaults.standard.bool(forKey: "strictTouchID")
    }

    static var isTouchIDAvailable: Bool {
        var err: NSError?
        return LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &err)
    }

    static var remainingGraceSeconds: Int {
        guard let until = graceUntil else { return 0 }
        let rem = Int(ceil(until.timeIntervalSinceNow))
        if rem <= 0 {
            graceUntil = nil
            graceAppPID = nil
            return 0
        }
        return rem
    }

    static func isGraceActive(forPID pid: pid_t?) -> Bool {
        guard let pid = pid, let gPid = graceAppPID, pid == gPid else { return false }
        return remainingGraceSeconds > 0
    }

    static func revokeGrace() {
        let work = {
            graceUntil = nil
            graceAppPID = nil
            AgentModel.shared.touchIDGraceRemaining = 0
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    private static var observersInstalled = false

    static func formattedGrace(_ seconds: Int) -> String {
        let s = max(0, seconds)
        if s > 3600 {
            let totalMin = (s + 59) / 60
            let h = totalMin / 60
            let m = totalMin % 60
            return m == 0 ? "\(h)ч" : "\(h)ч \(m)м"
        }
        if s >= 60 { return "\((s + 59) / 60)м" }
        return "\(s)с"
    }

    static func installSafetyObservers() {
        guard !observersInstalled else { return }
        observersInstalled = true
        let ws = NSWorkspace.shared.notificationCenter
        for name in [
            NSWorkspace.screensDidSleepNotification,
            NSWorkspace.willSleepNotification,
            NSWorkspace.sessionDidResignActiveNotification
        ] {
            ws.addObserver(forName: name, object: nil, queue: .main) { _ in
                revokeGrace()
            }
        }
        ws.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { note in
            if let terminated = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
               let gPid = graceAppPID, terminated.processIdentifier == gPid {
                revokeGrace()
            }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { _ in
            revokeGrace()
        }
    }

    static func armPublishingGrace(seconds: Int, forPID pid: pid_t?, appName: String = "") {
        guard seconds > 0, let pid = pid else { return }
        let clamped = min(max(seconds, 5), 18000)
        let work = {
            installSafetyObservers()
            graceUntil = Date().addingTimeInterval(TimeInterval(clamped))
            graceAppPID = pid
            AgentModel.shared.startGraceCountdown()
            Journal.shared.log(heard: "touch_id_grace", action: "grace_\(clamped)s", target: appName.isEmpty ? "pid:\(pid)" : appName, result: "armed")
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    /// Cancels any currently active Touch ID sheet (e.g. on Stop / Option+Esc or remote approval).
    static func cancelActive() {
        let cancel = {
            activeContext?.invalidate()
            activeContext = nil
        }
        if Thread.isMainThread { cancel() } else { DispatchQueue.main.async(execute: cancel) }
    }

    /// Prompts for Touch ID (biometrics only when strictOnly is true; Mac password fallback disabled).
    /// Always invokes `done` on the main queue.
    static func require(
        reason: String,
        allowPasswordFallback: Bool? = nil,
        forPID: pid_t? = nil,
        graceSeconds: @escaping () -> Int = { 0 },
        _ done: @escaping (Bool) -> Void
    ) {
        let run = {
            let strict = !(allowPasswordFallback ?? !strictOnly)
            let policy: LAPolicy = strict ? .deviceOwnerAuthenticationWithBiometrics : .deviceOwnerAuthentication
            let ctx = LAContext()
            if strict {
                ctx.localizedFallbackTitle = ""   // hide "Use Password…" button
            }
            var err: NSError?
            guard ctx.canEvaluatePolicy(policy, error: &err) else {
                if strict {
                    AgentModel.shared.status = "Touch ID unavailable (Mac password fallback disabled)"
                }
                done(false)
                return
            }
            activeContext?.invalidate()
            activeContext = ctx
            ctx.evaluatePolicy(policy, localizedReason: reason) { ok, _ in
                DispatchQueue.main.async {
                    if activeContext === ctx { activeContext = nil }
                    if ok {
                        let g = graceSeconds()
                        if g > 0, let pid = forPID {
                            armPublishingGrace(seconds: g, forPID: pid)
                        }
                    }
                    done(ok)
                }
            }
        }
        if Thread.isMainThread { run() } else { DispatchQueue.main.async(execute: run) }
    }
}
