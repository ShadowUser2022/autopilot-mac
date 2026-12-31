import AppKit
import Carbon.HIToolbox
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

/// One reading of a key combo, shared by Guard, ScopeLock, ActionRunner and SafariBridge so no spelling slips past a check.
/// `nil` means an unknown token, no key or two keys: callers must refuse it.
struct KeyCombo {
    private(set) var cmd = false, ctrl = false, alt = false, shift = false
    let key: String   // the physical key to post ("forwarddelete" stays distinct from "delete")

    init?(_ text: String) {
        var rest = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        var keys: [String] = []
        if rest.hasSuffix("-") { rest.removeLast(); keys.append("-") }   // "cmd+-": a trailing "-" is the key, not a separator
        for token in rest.split(whereSeparator: { $0 == "+" || $0 == " " || $0 == "-" }).map(String.init) {
            switch token {
            case "cmd", "command": cmd = true
            case "ctrl", "control": ctrl = true
            case "alt", "opt", "option": alt = true
            case "shift": shift = true
            default:
                let name = Self.aliases[token] ?? token
                guard Self.keyCodes[name] != nil else { return nil }
                keys.append(name)
            }
        }
        guard keys.count == 1 else { return nil }
        key = keys[0]
    }

    /// Spelling used by every safety check: fixed modifier order, forward delete counts as delete.
    var canonical: String {
        let mods = [cmd ? "cmd" : nil, ctrl ? "ctrl" : nil, alt ? "alt" : nil, shift ? "shift" : nil].compactMap { $0 }
        return (mods + [isDelete ? "delete" : key]).joined(separator: "+")
    }
    var hasModifiers: Bool { cmd || ctrl || alt || shift }
    var isDelete: Bool { key == "delete" || key == "forwarddelete" }
    var isPaste: Bool { cmd && key == "v" }
    /// Would change the text of a focused field (typing, erasing, pasting).
    var entersText: Bool { isPaste || (!cmd && !ctrl && (key.count == 1 || key == "space" || isDelete)) }
    var code: CGKeyCode? { Self.keyCodes[key].map { CGKeyCode($0) } }

    private static let aliases = [
        "enter": "return", "escape": "esc", "backspace": "delete",
        "arrowup": "up", "arrowdown": "down", "arrowleft": "left", "arrowright": "right"
    ]
    private static let keyCodes: [String: Int] = [
        "return": kVK_Return, "esc": kVK_Escape, "tab": kVK_Tab, "space": kVK_Space, "delete": kVK_Delete,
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
}

enum Guard {
    /// Terminals, script tools and system settings: every click or key press there is risky.
    private static let riskyBundles: Set<String> = [
        "com.apple.terminal", "com.googlecode.iterm2", "dev.warp.warp-stable", "com.mitchellh.ghostty",
        "net.kovidgoyal.kitty", "org.alacritty", "io.alacritty", "com.github.wez.wezterm", "co.zeit.hyper",
        "com.apple.scripteditor2", "com.apple.automator", "com.apple.systempreferences", "com.apple.settings"
    ]
    static func isRiskyBundle(_ bundleID: String) -> Bool {
        riskyBundles.contains(bundleID.lowercased())
    }

    /// IDEs have built-in terminals: there Return or a newline runs a command.
    private static let ideBundles: Set<String> = [
        "com.microsoft.vscode", "com.microsoft.vscodeinsiders", "com.vscodium", "com.todesktop.230313mzl4w4u92",
        "com.exafunction.windsurf", "dev.zed.zed", "com.google.antigravity", "com.apple.dt.xcode",
        "com.google.android.studio", "com.sublimetext.3", "com.sublimetext.4"
    ]
    /// Messengers and mail: there Return or a newline sends.
    private static let messengerBundles: Set<String> = [
        "com.apple.mobilesms", "com.apple.mail", "com.microsoft.outlook", "com.tinyspeck.slackmacgap",
        "ru.keepcoder.telegram", "org.telegram.desktop", "com.tdesktop.telegram", "net.whatsapp.whatsapp",
        "com.hnc.discord", "com.microsoft.teams", "com.microsoft.teams2", "org.whispersystems.signal-desktop",
        "com.viber.osx", "com.facebook.archon", "com.skype.skype", "us.zoom.xos"
    ]
    private static func isIDE(_ bundle: String) -> Bool { ideBundles.contains(bundle) || bundle.hasPrefix("com.jetbrains.") }

    /// Return (also ctrl+J, ctrl+M and zsh's ctrl+O, which run the line in a terminal), Space outside a text input,
    /// a typed newline or Tab, or a typed space that does not land in a text input: can send, run a command,
    /// press a button or move focus. SkyDive Flow asks for Enter before these; Guard makes them risky in
    /// terminals, IDEs, messengers and dialogs.
    static func canSubmit(_ action: AgentAction, focusedRole: String, targetRole: String = "") -> Bool {
        switch action.kind {
        case .type:
            if action.text.unicodeScalars.contains(where: { $0 == "\t" || CharacterSet.newlines.contains($0) }) { return true }
            // Without a target of its own the text goes to whatever has focus.
            let role = action.point == nil ? focusedRole : targetRole
            return action.text.contains(" ") && !AX.textInputRoles.contains(role)
        case .key:
            guard let c = KeyCombo(action.text) else { return false }
            return c.key == "return" || (c.ctrl && !c.cmd && ["j", "m", "o"].contains(c.key))
                || (c.key == "space" && !AX.textInputRoles.contains(focusedRole))
        default:
            return false
        }
    }

    /// Role of whatever keyboard input from this action would reach. "" when the action first focuses its own target.
    /// A click on a Paste command also pastes into the focused element.
    static func inputFocusRole(_ action: AgentAction, pid: pid_t?, targetLabel: String = "") -> String {
        let pastes = (action.kind == .click || action.kind == .doubleClick) && isPasteCommand(targetLabel)
        guard action.kind == .key || (action.kind == .type && action.point == nil) || pastes else { return "" }
        return AX.focusedRole(pid: pid)
    }

    /// A "Paste" / "Paste and Match Style" control (English, Russian, Ukrainian).
    static func isPasteCommand(_ label: String) -> Bool {
        let lower = normalizeLabel(label)
        return ["paste", "вставить", "вставити"].contains { containsWholeWords($0, in: lower) }
    }

    /// A Tab moves focus, so anything typed after it would act on an element nobody judged. Other control
    /// characters are terminal keys (ctrl+O, ctrl+C), not text.
    private static func isPlainText(_ text: String) -> Bool {
        let scalars = Array(text.unicodeScalars)
        if let tab = scalars.firstIndex(of: "\t"), tab != scalars.count - 1 { return false }
        return !scalars.contains { $0.properties.generalCategory == .control && !["\t", "\n", "\r"].contains($0) }
    }

    /// Mail sends with this and no Return.
    private static let sendShortcuts: [String: Set<String>] = ["com.apple.mail": ["cmd+shift+d"]]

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
    private static let localCreativeExtensions: Set<String> = [
        "fcpxml", "fcpxmld", "aep", "prproj", "drp", "psd", "ai", "xml"
    ]

    /// Detects explicit file paths or filenames with extensions outside safe media formats (e.g. .pdf, .zip, .json, .docx).
    static func isNonMediaFilePath(_ text: String, allowLocalProjectFiles: Bool = false) -> Bool {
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
            if allowLocalProjectFiles && localCreativeExtensions.contains(ext) {
                continue
            }
            if !safeMediaExtensions.contains(ext) {
                return true
            }
        }
        return false
    }

    static func isSafeDialogDefaultButton(_ rawLabel: String?) -> Bool {
        guard let raw = rawLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return false }
        let norm = normalizeLabel(raw)
        if hasPaymentWord(norm) { return false }
        let safeExactOrPrefix = [
            "open", "import", "import selected", "go", "choose", "select",
            "открыть", "импорт", "импортировать", "перейти", "выбрать",
            "відкрити", "імпорт", "імпортувати", "вибрати"
        ]
        return safeExactOrPrefix.contains { norm == $0 || norm.hasPrefix($0 + " ") }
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

    /// Roles that are pressed as one control.
    static let pressableRoles: Set<String> = [
        "AXButton", "AXLink", "AXMenuItem", "AXMenuBarItem", "AXMenuButton", "AXPopUpButton",
        "AXCheckBox", "AXRadioButton", "AXDisclosureTriangle"
    ]
    private static let paymentWords = [
        "pay", "buy", "purchase", "donate",
        "оплатить", "купить", "заплатить", "приобрести", "платить", "доплатить", "докупить", "выкупить",
        "сплатити", "сплатить", "оплатити", "заплатити", "купити", "придбати", "доплатити", "докупити", "викупити"
    ]

    /// The label when it is the short name of a pressable control, not content. Only such a name makes a
    /// single payment word `never`; anywhere else the word asks for Touch ID.
    static func controlName(_ label: String, role: String, isContent: Bool = false) -> String? {
        !isContent && pressableRoles.contains(role) && label.count <= 30 ? label : nil
    }

    private static func hasPaymentWord(_ normalized: String) -> Bool {
        paymentWords.contains { word in
            normalized.range(of: "(?<!\\p{L})\(word)(?!\\p{L})", options: .regularExpression) != nil
        }
    }

    /// A press at raw coordinates with no element name under it (a drag's destination is always raw).
    static func isUnnamedPress(_ action: AgentAction, targetLabel: String, dropLabel: String) -> Bool {
        let presses = [ActionKind.click, .doubleClick, .rightClick, .drag, .type].contains(action.kind)
        return (action.pick == nil && action.point != nil && presses && targetLabel.isEmpty)
            || (action.kind == .drag && dropLabel.isEmpty)
    }

    /// `controlNames`: what `controlName` returned for the things this action presses; nil judges `targetLabel`.
    static func classifyAction(
        _ action: AgentAction,
        targetRole: String,
        targetLabel: String,
        windowTitle: String,
        appBundleID: String = "",
        appName: String = "",
        isInsideFileDialog: Bool = false,
        focusedRole: String = "",
        controlNames: [String]? = nil
    ) -> Risk {
        let lowerLabel = normalizeLabel(targetLabel)
        let lowerText = action.text.lowercased()
        let lowerReason = normalizeLabel(action.reason)
        let combined = "\(lowerLabel) \(lowerReason)"
        let combo = action.kind == .key ? KeyCombo(action.text) : nil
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
        if targetRole == AX.secureRole { return .never }
        if focusedRole == AX.secureRole && (action.kind == .type || combo?.entersText == true) { return .never }
        if action.kind == .key && combo == nil { return .never }   // unknown or ambiguous key combo
        if action.kind == .type && (containsRestrictedPath(action.text) || !isPlainText(action.text)) { return .never }
        // Edit > Paste by click (or Return / Space on it) is the same paste as cmd+V.
        let submits = canSubmit(action, focusedRole: focusedRole, targetRole: targetRole)
        let presses = [ActionKind.click, .doubleClick, .rightClick, .drag].contains(action.kind) || submits
        if (action.kind == .click || action.kind == .doubleClick || submits) && isPasteCommand(targetLabel)
            && (focusedRole == AX.secureRole || !validateClipboardPaste().ok) { return .never }
        // Log out and lock screen
        if let c = combo, c.cmd && c.key == "q" && (c.shift || c.ctrl) { return .never }
        if action.kind == .type || action.kind == .key {
            let shellDanger = ["rm -rf", "rm -fr", "mkfs", "dd if=", ":(){", "sudo rm"]
            if shellDanger.contains(where: { lowerText.contains($0) }) { return .never }
            if let c = combo {
                // cmd+shift+delete empties the Trash, cmd+option+delete deletes past it
                if c.cmd && c.isDelete && (c.shift || c.alt) { return .never }
                if c.isPaste && !validateClipboardPaste().ok { return .never }
            }
        }
        let neverPhrases = [
            "pay now", "buy now", "place order", "complete purchase", "checkout",
            "empty trash", "empty bin", "delete permanently", "permanently delete",
            "confirm payment", "make payment", "submit payment", "send payment",
            "очистить корзину"
        ]
        if neverPhrases.contains(where: { combined.contains($0) }) { return .never }
        // A single payment word on the control being pressed, whole words only
        let names = controlNames ?? [controlName(targetLabel, role: targetRole)].compactMap { $0 }
        if names.contains(where: { hasPaymentWord(normalizeLabel($0)) }) { return .never }
        // Russian / Ukrainian payment and permanent delete phrases, whole words only
        let neverCyrillic = [
            "оплата картой", "подтвердить оплату", "оформить заказ", "перевести деньги",
            "підтвердити оплату", "оформити замовлення", "переказати кошти",
            "купить сейчас", "оплатить сейчас", "купить в один клик", "купити зараз", "оплатити зараз", "сплатити зараз", "купити в один клік",
            "отправить платеж", "отправить оплату", "отправить деньги", "отправить перевод", "перевести средства",
            "надіслати платіж", "надіслати оплату", "надіслати гроші", "надіслати кошти",
            "відправити платіж", "відправити кошти", "відправити гроші", "переказати гроші",
            "разместить заказ", "сделать заказ", "подтвердить заказ", "розмістити замовлення", "зробити замовлення", "підтвердити замовлення",
            "подтвердить платеж", "подтвердить покупку", "завершить покупку", "оформить покупку",
            "підтвердити платіж", "підтвердити покупку", "завершити покупку", "оформити покупку",
            "перейти к оплате", "перейти до оплати", "произвести оплату", "внести оплату", "здійснити оплату",
            "удалить навсегда", "стереть навсегда", "удалить безвозвратно", "безвозвратно удалить", "удалить немедленно", "очистить корзину",
            "видалити назавжди", "стерти назавжди", "остаточно видалити", "видалити остаточно", "видалити негайно",
            "спорожнити смітник", "спорожнити кошик", "очистити смітник", "очистити кошик"
        ]
        if neverCyrillic.contains(where: { containsWholeWords($0, in: combined) }) { return .never }

        // 1.5 FILE DIALOG GUARD: allow media selection, block right-click/drag/cmd+delete, elevate non-media files to Touch ID
        let inFileDialog = isInsideFileDialog || isFileDialogContext(windowTitle: windowTitle)
        let isBrowser = ScopeLock.browserBundleIDs.contains(lowerBundle)
        let allowProjectExt = !lowerBundle.isEmpty && !isBrowser && !riskyBundles.contains(lowerBundle)
        if inFileDialog {
            if action.kind == .rightClick || action.kind == .drag { return .never }
            if let c = combo, c.cmd && c.isDelete { return .never }
            if isNonMediaFilePath(action.text, allowLocalProjectFiles: allowProjectExt)
                || isNonMediaFilePath(targetLabel, allowLocalProjectFiles: allowProjectExt)
                || isNonMediaFilePath(action.reason, allowLocalProjectFiles: allowProjectExt) {
                return .risky
            }
        }

        // 2. RISKY: irreversible actions (delete, send, publish, overwrite, trash) & script/terminal apps -> Touch ID every time
        // A payment word in content, in the model's reason or on a focused area. The reason counts only for
        // something that presses: typing "buy milk" into a note pays nothing.
        if hasPaymentWord(presses ? combined : lowerLabel) { return .risky }
        if let c = combo, c.cmd && (c.isDelete || c.key == "return") { return .risky }
        if let c = combo, sendShortcuts[lowerBundle]?.contains(c.canonical) == true { return .risky }
        // cmd+D in a dialog is "Don't Save"
        if inFileDialog && combo?.canonical == "cmd+d" { return .risky }
        if submits, inFileDialog || focusedRole == AX.secureRole || isIDE(lowerBundle) || messengerBundles.contains(lowerBundle) {
            return .risky
        }
        let riskyWords = [
            "delete", "remove", "move to trash", "move to bin", "trash", "erase", "format", "uninstall",
            "subscribe", "send", "send message", "send mail", "post", "publish", "submit", "overwrite",
            "replace", "don't save", "dont save",
            "удалить", "удалите", "удали", "подтвердить удаление", "убрать", "уберите", "стереть", "сотрите",
            "форматировать", "отформатировать", "деинсталлировать", "переместить в корзину", "перенести в корзину", "выбросить",
            "отправить", "отправьте", "отослать", "послать", "опубликовать", "опубликуйте", "опубликуй", "запостить", "разместить",
            "перезаписать", "заменить", "замените", "не сохранять",
            "заказать", "замовити", "перевести", "переказати", "оплата", "к оплате", "до оплати",
            "видалити", "видаліть", "видали", "підтвердити видалення", "вилучити", "прибрати", "стерти", "зітріть",
            "форматувати", "відформатувати", "деінсталювати", "викинути",
            "перемістити в смітник", "перемістити у смітник", "перемістити до смітника",
            "перемістити в кошик", "перемістити до кошика", "в смітник", "у смітник",
            "надіслати", "надішліть", "відправити", "відправте", "опублікувати", "опублікуйте", "оприлюднити", "розмістити",
            "перезаписати", "замінити", "замініть", "не зберігати"
        ]
        for w in riskyWords {
            if matchesWordOrPhrase(w, in: combined) { return .risky }
        }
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
        isInsideFileDialog: Bool = false,
        focusedRole: String = "",
        targetRole: String = "",
        dialogDefaultButton: String? = nil
    ) -> Bool {
        let lowerBundle = appBundleID.lowercased()
        let inFileDialog = isInsideFileDialog || isFileDialogContext(windowTitle: windowTitle)
        let isBrowser = ScopeLock.browserBundleIDs.contains(lowerBundle)
        let allowProjectExt = !lowerBundle.isEmpty && !isBrowser && !riskyBundles.contains(lowerBundle)
        if riskyBundles.contains(lowerBundle) { return false }
        // An unnamed thing under the pointer may be a trash button: always ask.
        if [ActionKind.click, .doubleClick, .rightClick, .drag].contains(action.kind)
            && targetLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return false }
        if action.kind == .key {
            guard let c = KeyCombo(action.text), !(c.cmd && c.isDelete),
                  !(inFileDialog && c.canonical == "cmd+d") else { return false }
        }
        // Return in a dialog presses whatever the default button is; in an IDE it can run a command.
        if canSubmit(action, focusedRole: focusedRole, targetRole: targetRole) {
            if isIDE(lowerBundle) { return false }
            if inFileDialog {
                if isBrowser || !isSafeDialogDefaultButton(dialogDefaultButton) { return false }
            }
        }
        if inFileDialog && (isNonMediaFilePath(action.text, allowLocalProjectFiles: allowProjectExt)
            || isNonMediaFilePath(targetLabel, allowLocalProjectFiles: allowProjectExt)
            || isNonMediaFilePath(action.reason, allowLocalProjectFiles: allowProjectExt)) {
            return false
        }
        let combined = "\(normalizeLabel(targetLabel)) \(normalizeLabel(action.reason))"
        if hasPaymentWord(combined) { return false }   // payments never run on grace
        let destructiveWords = [
            "delete", "remove", "move to trash", "move to bin", "trash", "erase", "format", "uninstall",
            "subscribe", "overwrite", "replace", "don't save", "dont save",
            "удалить", "удалите", "удали", "подтвердить удаление", "убрать", "уберите", "стереть", "сотрите", "очистить",
            "форматировать", "отформатировать", "деинсталлировать", "переместить в корзину", "перенести в корзину", "выбросить",
            "перезаписать", "заменить", "замените", "не сохранять",
            "заказать", "замовити", "перевести", "переказати", "оплата", "к оплате", "до оплати",
            "видалити", "видаліть", "видали", "підтвердити видалення", "вилучити", "прибрати", "стерти", "зітріть", "очистити",
            "форматувати", "відформатувати", "деінсталювати", "викинути",
            "перемістити в смітник", "перемістити у смітник", "перемістити до смітника",
            "перемістити в кошик", "перемістити до кошика", "в смітник", "у смітник",
            "перезаписати", "замінити", "замініть", "не зберігати"
        ]
        for w in destructiveWords {
            if matchesWordOrPhrase(w, in: combined) { return false }
        }
        return true
    }

    /// Lowercase with the variants macOS and websites use folded away ("Don’t Save", "Переместить\u{a0}в…", "ё").
    private static func normalizeLabel(_ s: String) -> String {
        s.precomposedStringWithCanonicalMapping.lowercased()
            .replacingOccurrences(of: "\u{00a0}", with: " ")
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "ё", with: "е")
    }

    private static func containsWholeWords(_ needle: String, in haystack: String) -> Bool {
        let pattern = "\\b" + NSRegularExpression.escapedPattern(for: needle) + "\\b"
        return haystack.range(of: pattern, options: .regularExpression) != nil
    }

    private static func matchesWordOrPhrase(_ needle: String, in haystack: String) -> Bool {
        if needle.contains(" ") { return haystack.contains(needle) }
        return containsWholeWords(needle, in: haystack)
    }
}

/// Run by `AgentModel.runSelfTests()`. Pure checks: no clicks, no keys, no screen access.
extension Guard {
    static func selfTests() -> [[String: Any]] {
        func key(_ text: String, focused: String = "", app: String = "", dialog: Bool = false) -> Risk {
            classifyAction(AgentAction(kind: .key, text: text), targetRole: "", targetLabel: "", windowTitle: "Untitled",
                           appBundleID: app, isInsideFileDialog: dialog, focusedRole: focused)
        }
        func type(_ text: String, focused: String = "", app: String = "") -> Risk {
            classifyAction(AgentAction(kind: .type, text: text), targetRole: "", targetLabel: "", windowTitle: "Untitled",
                           appBundleID: app, focusedRole: focused)
        }
        func click(_ label: String, role: String = "AXButton", app: String = "") -> Risk {
            classifyAction(AgentAction(kind: .click), targetRole: role, targetLabel: label, windowTitle: "Untitled", appBundleID: app)
        }
        let scope = ScopeTarget(mode: .app, pid: 4242, bundleID: "com.test.app", appName: "Test", windowTitle: "", windowID: nil)
        func scopeBlocks(_ text: String) -> Bool {
            !ScopeLock.shared.validateAction(AgentAction(kind: .key, text: text), targetAppPID: 4242, scope: scope, windowList: []).ok
        }

        let aliases = ["command+delete", "delete+cmd", "cmd-backspace", "cmd+forwarddelete", "command+return", "cmd+enter"].allSatisfy { key($0) == .risky }
            && ["shift+cmd+delete", "command+shift+delete", "shift+command+backspace", "option+cmd+delete"].allSatisfy { key($0) == .never }
            && ["meta+delete", "cmd+a+b", "cmd", "page up"].allSatisfy { key($0) == .never && KeyCombo($0) == nil }
            && KeyCombo("cmd+-")?.key == "-" && KeyCombo("-")?.key == "-"
            && KeyCombo("forwarddelete")?.key == "forwarddelete" && KeyCombo("forwarddelete")?.canonical == "delete"
            && KeyCombo("Shift+Option+Control+Command+Escape")?.canonical == "cmd+ctrl+alt+shift+esc"
            && ["shift+cmd+tab", "command+space", "control+up", "option+command+escape", "meta+tab"].allSatisfy(scopeBlocks)
            && !scopeBlocks("cmd+c")

        let secure = AX.secureRole
        let secureFields = click("Password", role: secure) == .never
            && type("x", focused: secure) == .never
            && ["a", "shift+a", "space", "delete", "cmd+v"].allSatisfy { key($0, focused: secure) == .never }
            && key("tab", focused: secure) == .medium && key("return", focused: secure) == .risky
            && type("x", focused: "AXTextField") == .medium

        let cyrillic = ["Оплатить", "Оплатити", "Купити", "Удалить навсегда", "Очистить Корзину", "Спорожнити Смітник", "Видалити негайно"]
                .allSatisfy { click($0) == .never }
            && ["Удалить", "Переместить в Корзину", "Переместить\u{a0}в Корзину", "Перемістити в смітник", "Стереть", "Опублікувати",
                "Опубликовать", "Надіслати", "Отправить", "Видалити", "Не сохранять", "Не зберігати", "Don’t Save"]
                .allSatisfy { click($0) == .risky }
            && ["Очистить фильтр", "Добавить в корзину", "Додати в кошик", "Отправления", "Открыть"].allSatisfy { click($0) == .medium }
            && !canUsePublishingGrace(AgentAction(kind: .click), targetLabel: "Переместить в Корзину", windowTitle: "")

        let returns = key("return") == .medium && canSubmit(AgentAction(kind: .key, text: "enter"), focusedRole: "")
            && key("return", app: "com.tinyspeck.slackmacgap") == .risky
            && key("shift+return", app: "com.microsoft.VSCode") == .risky
            && key("return", dialog: true) == .risky
            && type("ls\n", app: "com.microsoft.VSCode") == .risky && type("a\r\nb", app: "com.jetbrains.intellij") == .risky
            && type("ls", app: "com.microsoft.VSCode") == .medium && type("one\ntwo") == .medium
            && canSubmit(AgentAction(kind: .type, text: "one\ntwo"), focusedRole: "")
            && canSubmit(AgentAction(kind: .key, text: "space"), focusedRole: "AXButton")
            && !canSubmit(AgentAction(kind: .key, text: "space"), focusedRole: "AXTextArea")
            && !canSubmit(AgentAction(kind: .key, text: "tab"), focusedRole: "")
            && click("Run", app: "net.kovidgoyal.kitty") == .risky
            && !canUsePublishingGrace(AgentAction(kind: .key, text: "return"), targetLabel: "", windowTitle: "", isInsideFileDialog: true)

        let payments = ["Pay", "Pay $49.00", "Buy", "Purchase", "Confirm and pay", "Confirm payment", "Donate", "Empty Bin"]
                .allSatisfy { click($0) == .never }
            && click("Move to Bin") == .risky && click("Subscribe") == .risky
            && ["PayPal settings", "Payment history", "Buying guide"].allSatisfy { click($0) == .medium }
            && classifyAction(AgentAction(kind: .type, text: "milk", reason: "type buy milk"), targetRole: "AXTextArea",
                              targetLabel: "Note", windowTitle: "Untitled") == .medium
            && classifyAction(AgentAction(kind: .click, reason: "click buy button"), targetRole: "AXButton",
                              targetLabel: "", windowTitle: "Untitled") == .risky
            && !canUsePublishingGrace(AgentAction(kind: .click), targetLabel: "Move to Bin", windowTitle: "")

        let picked = CGPoint(x: 1, y: 1)
        func typeAt(_ text: String, role: String) -> Bool {
            canSubmit(AgentAction(kind: .type, point: picked, text: text), focusedRole: "", targetRole: role)
        }
        let submits = ["ctrl+j", "ctrl+m", "control+o"].allSatisfy {
                canSubmit(AgentAction(kind: .key, text: $0), focusedRole: "") && key($0, app: "com.microsoft.VSCode") == .risky
            }
            && canSubmit(AgentAction(kind: .type, text: " "), focusedRole: "AXButton")
            && !canSubmit(AgentAction(kind: .type, text: "a b"), focusedRole: "AXTextArea")
            && !typeAt("a b", role: "AXTextField") && typeAt(" ", role: "AXStaticText") && typeAt("name\t", role: "AXTextField")
            && type("\t\t ") == .never && type("a\tb") == .never && type("x\u{0F}") == .never && type("name\t") == .medium

        let shortcuts = key("cmd+shift+d", app: "com.apple.mail") == .risky && key("cmd+shift+d") == .medium
            && key("cmd+d", dialog: true) == .risky && key("cmd+d") == .medium
            && !canUsePublishingGrace(AgentAction(kind: .key, text: "cmd+d"), targetLabel: "", windowTitle: "", isInsideFileDialog: true)
            && ["cmd+shift+q", "cmd+option+shift+q", "ctrl+cmd+q"].allSatisfy { key($0) == .never }

        let paste = ["Paste", "Paste and Match Style", "Вставить", "Вставити"].allSatisfy(isPasteCommand)
            && !isPasteCommand("Pasteboard")
            && classifyAction(AgentAction(kind: .click), targetRole: "AXMenuItem", targetLabel: "Paste", windowTitle: "Untitled",
                              focusedRole: AX.secureRole) == .never

        let unnamedGrace = !canUsePublishingGrace(AgentAction(kind: .click, reason: "click send"), targetLabel: "", windowTitle: "")

        // A payment word outside a control name: Touch ID, never on grace.
        let contentPayments = ["AXRow", "AXCell", "AXStaticText", "AXTextArea", "AXWebArea", "Text"]
                .allSatisfy { click("Buy milk", role: $0) == .risky && click("Купити молоко", role: $0) == .risky }
            && click("Your purchase receipt from the store today", role: "AXLink") == .risky
            && classifyAction(AgentAction(kind: .click), targetRole: "AXLink", targetLabel: "Buy milk",
                              windowTitle: "Untitled", controlNames: []) == .risky
            && classifyAction(AgentAction(kind: .click, reason: "open buy list"), targetRole: "AXButton",
                              targetLabel: "Lists", windowTitle: "Untitled") == .risky
            && classifyAction(AgentAction(kind: .key, text: "space"), targetRole: "AXWebArea", targetLabel: "Buy iPhone",
                              windowTitle: "Untitled", focusedRole: "AXWebArea", controlNames: []) == .risky
            && controlName("Buy", role: "AXButton") == "Buy" && controlName("Buy", role: "AXButton", isContent: true) == nil
            && controlName("Buy", role: "AXRow") == nil
            && !canUsePublishingGrace(AgentAction(kind: .click), targetLabel: "Buy milk", windowTitle: "")
            && !canUsePublishingGrace(AgentAction(kind: .click, reason: "click donate"), targetLabel: "OK", windowTitle: "")

        // Russian words follow the English rule: never on a control's name, Touch ID in content, not inside other words.
        let russianPayments = ["Купить", "Оплатить", "Сплатити", "Купить сейчас за 1 299 грн одним нажатием"]
                .allSatisfy { click($0) == .never }
            && click("Купить молоко", role: "AXRow") == .risky
            && click("Доплатить за багаж", role: "AXRow") == .risky
            && click("Закупить товар", role: "AXRow") == .medium
            && classifyAction(AgentAction(kind: .type, text: "x", reason: "купить молоко"), targetRole: "AXTextArea",
                              targetLabel: "Note", windowTitle: "Untitled") == .medium
        let moneyButtons = [
            "Отправить платёж", "Отправить деньги", "Надіслати кошти", "Разместить заказ", "Розмістити замовлення",
            "Подтвердить платеж", "Підтвердити платіж", "Перейти к оплате", "Оформить покупку", "Завершить покупку",
            "Внести оплату", "Здійснити оплату", "Доплатить", "Купить1 299 ₽", "Сплатить"
        ].allSatisfy { click($0) == .never }
        let maybeMoney = ["Заказать", "Замовити", "Перевести", "Переказати", "Оплата", "К оплате", "До оплати"].allSatisfy {
            click($0) == .risky && !canUsePublishingGrace(AgentAction(kind: .click), targetLabel: $0, windowTitle: "")
        }
        // A file dialog recognised only by its title must not run Return or cmd+D on grace.
        let titledDialog = ["return", "cmd+d"].allSatisfy {
            !canUsePublishingGrace(AgentAction(kind: .key, text: $0), targetLabel: "", windowTitle: "Open")
        }
        // Typing with a space into an IDE editor is not a submit; Return there still is.
        let ide = "com.microsoft.VSCode"
        let ideGrace = canUsePublishingGrace(AgentAction(kind: .type, text: "a b"), targetLabel: "", windowTitle: "",
                                             appBundleID: ide, focusedRole: "AXTextArea")
            && !canUsePublishingGrace(AgentAction(kind: .key, text: "return"), targetLabel: "", windowTitle: "",
                                      appBundleID: ide, focusedRole: "AXTextArea")

        // Smart dialog default button grace & local creative extensions
        let safeDialogGrace = canUsePublishingGrace(AgentAction(kind: .key, text: "return"), targetLabel: "", windowTitle: "Open",
                                                    appBundleID: "com.apple.FinalCut", isInsideFileDialog: true, dialogDefaultButton: "Import Selected")
            && canUsePublishingGrace(AgentAction(kind: .key, text: "return"), targetLabel: "", windowTitle: "Go to Folder",
                                     appBundleID: "com.apple.finder", isInsideFileDialog: true, dialogDefaultButton: "Go")
            && !canUsePublishingGrace(AgentAction(kind: .key, text: "return"), targetLabel: "", windowTitle: "Save",
                                      appBundleID: "com.apple.FinalCut", isInsideFileDialog: true, dialogDefaultButton: "Replace")
            && !canUsePublishingGrace(AgentAction(kind: .key, text: "return"), targetLabel: "", windowTitle: "Open",
                                      appBundleID: "com.apple.Safari", isInsideFileDialog: true, dialogDefaultButton: "Open")
            && !canUsePublishingGrace(AgentAction(kind: .key, text: "return"), targetLabel: "", windowTitle: "Open",
                                      appBundleID: "com.apple.FinalCut", isInsideFileDialog: true, dialogDefaultButton: nil)
            && !isSafeDialogDefaultButton("Don't Save")
            && !isSafeDialogDefaultButton("Delete")
        let creativeExt = classifyAction(AgentAction(kind: .type, text: "/Users/tolik/Projects/cut_v2.fcpxml"), targetRole: "AXTextField",
                                         targetLabel: "Go to Folder", windowTitle: "Open", appBundleID: "com.apple.FinalCut", isInsideFileDialog: true) == .medium
            && classifyAction(AgentAction(kind: .type, text: "/Users/tolik/Projects/cut_v2.fcpxml"), targetRole: "AXTextField",
                              targetLabel: "Open", windowTitle: "Open", appBundleID: "com.apple.Safari", isInsideFileDialog: true) == .risky
            && classifyAction(AgentAction(kind: .type, text: "/Users/tolik/Projects/secret.pdf"), targetRole: "AXTextField",
                              targetLabel: "Go to Folder", windowTitle: "Open", appBundleID: "com.apple.FinalCut", isInsideFileDialog: true) == .risky

        return [
            ["name": "safe_dialog_button_grace", "ok": safeDialogGrace],
            ["name": "local_creative_extensions", "ok": creativeExt],
            ["name": "russian_payment_words", "ok": russianPayments],
            ["name": "ru_uk_money_buttons", "ok": moneyButtons && maybeMoney],
            ["name": "titled_file_dialog_no_grace", "ok": titledDialog],
            ["name": "ide_typing_grace", "ok": ideGrace],
            ["name": "content_payment_words", "ok": contentPayments],
            ["name": "payment_and_bin_labels", "ok": payments],
            ["name": "submit_keys_and_typed_text", "ok": submits],
            ["name": "send_discard_logout_shortcuts", "ok": shortcuts],
            ["name": "paste_command", "ok": paste],
            ["name": "no_grace_for_unnamed", "ok": unnamedGrace],
            ["name": "key_combo_aliases", "ok": aliases],
            ["name": "secure_fields", "ok": secureFields],
            ["name": "ru_uk_labels", "ok": cyrillic],
            ["name": "return_and_newline", "ok": returns]
        ]
    }
}

enum Biometric {
    private static var activeContext: LAContext?
    private static var graceUntil: Date?
    private static var graceAppPIDs: Set<pid_t> = []
    private static var graceBundleIDs: Set<String> = []

    /// When true (default), requires Touch ID biometrics only — blocks Mac password fallback.
    static var strictOnly: Bool { AgentModel.shared.strictTouchID }

    /// A sheet is on screen. Main thread only.
    static var isPrompting: Bool { activeContext != nil }

    static var isTouchIDAvailable: Bool {
        var err: NSError?
        return LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &err)
    }

    static var remainingGraceSeconds: Int {
        guard let until = graceUntil else { return 0 }
        let rem = Int(ceil(until.timeIntervalSinceNow))
        if rem <= 0 {
            graceUntil = nil
            graceAppPIDs.removeAll()
            graceBundleIDs.removeAll()
            return 0
        }
        return rem
    }

    static func isGraceActive(forPID pid: pid_t?, bundleID: String = "") -> Bool {
        guard remainingGraceSeconds > 0 else { return false }
        if let pid = pid, graceAppPIDs.contains(pid) { return true }
        let low = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !low.isEmpty, graceBundleIDs.contains(low),
           !Guard.isRiskyBundle(low), !Guard.isNeverApp(bundleID: low, appName: "") {
            if let pid = pid { graceAppPIDs.insert(pid) }
            return true
        }
        return false
    }

    static func revokeGrace() {
        let work = {
            graceUntil = nil
            graceAppPIDs.removeAll()
            graceBundleIDs.removeAll()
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
            return m == 0 ? "\(h)h" : "\(h)h \(m)m"
        }
        if s >= 60 { return "\((s + 59) / 60)m" }
        return "\(s)s"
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
            if let terminated = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                graceAppPIDs.remove(terminated.processIdentifier)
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

    static func armPublishingGrace(seconds: Int, forPID pid: pid_t?, bundleID: String = "", appName: String = "", additive: Bool = true) {
        guard seconds > 0, let pid = pid else { return }
        let clamped = min(max(seconds, 5), 18000)
        let resolvedBundle = (bundleID.isEmpty ? (NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "") : bundleID)
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let work = {
            installSafetyObservers()
            if !additive {
                graceAppPIDs.removeAll()
                graceBundleIDs.removeAll()
            }
            let newUntil = Date().addingTimeInterval(TimeInterval(clamped))
            graceUntil = additive ? max(graceUntil ?? newUntil, newUntil) : newUntil
            graceAppPIDs.insert(pid)
            if !resolvedBundle.isEmpty, !Guard.isRiskyBundle(resolvedBundle), !Guard.isNeverApp(bundleID: resolvedBundle, appName: appName) {
                graceBundleIDs.insert(resolvedBundle)
            }
            AgentModel.shared.startGraceCountdown()
            Journal.shared.log(heard: "touch_id_grace", action: "grace_\(clamped)s", target: appName.isEmpty ? "pid:\(pid)" : appName, result: "armed")
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    static func armPublishingGraceForApps(seconds: Int, apps: [(pid: pid_t, bundleID: String, name: String)]) {
        guard seconds > 0, !apps.isEmpty else { return }
        let clamped = min(max(seconds, 5), 18000)
        let work = {
            installSafetyObservers()
            let newUntil = Date().addingTimeInterval(TimeInterval(clamped))
            graceUntil = max(graceUntil ?? newUntil, newUntil)
            var names: [String] = []
            for a in apps {
                let low = a.bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !Guard.isRiskyBundle(low), !Guard.isNeverApp(bundleID: low, appName: a.name) else { continue }
                graceAppPIDs.insert(a.pid)
                if !low.isEmpty { graceBundleIDs.insert(low) }
                if !a.name.isEmpty { names.append(a.name) }
            }
            AgentModel.shared.startGraceCountdown()
            Journal.shared.log(heard: "touch_id_grace", action: "grace_\(clamped)s", target: names.isEmpty ? "session" : names.joined(separator: ", "), result: "armed")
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
        bundleID: String = "",
        graceSeconds: @escaping () -> Int = { 0 },
        _ done: @escaping (Bool) -> Void
    ) {
        let run = {
            // Never replace a sheet that is already up: the user could confirm the wrong thing.
            guard activeContext == nil else {
                AgentModel.shared.status = "Another Touch ID prompt is open."
                done(false)
                return
            }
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
            activeContext = ctx
            ctx.evaluatePolicy(policy, localizedReason: reason) { ok, _ in
                DispatchQueue.main.async {
                    if activeContext === ctx { activeContext = nil }
                    if ok {
                        let g = graceSeconds()
                        if g > 0, let pid = forPID {
                            armPublishingGrace(seconds: g, forPID: pid, bundleID: bundleID)
                        }
                    }
                    done(ok)
                }
            }
        }
        if Thread.isMainThread { run() } else { DispatchQueue.main.async(execute: run) }
    }
}
