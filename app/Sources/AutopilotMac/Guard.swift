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
    static func classifyAction(_ action: AgentAction, targetRole: String, targetLabel: String, windowTitle: String) -> Risk {
        let lowerLabel = targetLabel.lowercased()
        let lowerText = action.text.lowercased()
        let lowerReason = action.reason.lowercased()
        let combined = "\(lowerLabel) \(lowerReason)"

        // 1. NEVER: password fields, destructive shell commands, permanent delete / payments
        if targetRole == "AXSecureTextField" { return .never }
        if action.kind == .type || action.kind == .key {
            let shellDanger = ["rm -rf", "rm -fr", "mkfs", "dd if=", ":(){", "sudo rm"]
            if shellDanger.contains(where: { lowerText.contains($0) }) { return .never }
            if action.kind == .key && normalizeCombo(lowerText) == "cmd+shift+delete" { return .never }
        }
        let neverPhrases = [
            "pay now", "buy now", "place order", "complete purchase", "checkout",
            "empty trash", "delete permanently", "permanently delete",
            "оплатить", "купить", "очистить корзину", "сплатити"
        ]
        if neverPhrases.contains(where: { combined.contains($0) }) { return .never }

        // 2. RISKY: irreversible actions (delete, send, publish, overwrite, trash) -> Touch ID every time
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

        // 3. SAFE vs MEDIUM
        switch action.kind {
        case .hover, .scroll, .wait, .done, .askUser:
            return .safe
        case .click, .doubleClick, .rightClick, .drag, .type, .key:
            return .medium
        }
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
    /// Touch ID, or the Mac password if there is no fingerprint. Calls back on the main queue.
    static func require(reason: String, _ done: @escaping (Bool) -> Void) {
        let ctx = LAContext()
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) else { return done(false) }
        ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { ok, _ in DispatchQueue.main.async { done(ok) } }
    }
}
