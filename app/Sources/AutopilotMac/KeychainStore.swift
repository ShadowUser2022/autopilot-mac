import Foundation
import Security

/// Stores API keys for the 3rd Custom brain slot in macOS Keychain (never in settings.json or git).
enum KeychainStore {
    static let service = "local.autopilot-mac"
    static let defaultAccount = "custom_brain_api_key"

    @discardableResult
    static func save(account: String = defaultAccount, secret: String) -> Bool {
        let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return false }
        delete(account: account)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    static func load(account: String = defaultAccount) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let str = String(data: data, encoding: .utf8),
              !str.isEmpty else { return nil }
        return str
    }

    static func delete(account: String = defaultAccount) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }

    static func hasSecret(account: String = defaultAccount) -> Bool {
        load(account: account) != nil
    }

    /// Links the single key of earlier versions (`defaultAccount`, no server) to one server. Only on the user's click.
    @discardableResult
    static func adoptLegacyKey(for account: String) -> Bool {
        guard let key = load(), save(account: account, secret: key) else { return false }
        delete()
        return true
    }

    /// A `cli:` line runs a program, so editing settings.json alone must not be enough: the app records what you allowed.
    private static let cliAccount = "custom_brain_allowed_cli"
    static func allowCLI(_ commandLine: String) { save(account: cliAccount, secret: commandLine) }
    static func isAllowedCLI(_ commandLine: String) -> Bool { load(account: cliAccount) == commandLine }
}

/// A loosened safety setting counts only when the app recorded it in the Keychain as well (after Touch ID).
/// Editing preferences alone therefore gives the safest state: Dry-run and strict Touch ID.
enum SafetyStore {
    static let modeAccount = "safety_execution_mode"
    static let strictOffAccount = "safety_strict_touch_id_off"
    static let gateOffAccount = "safety_access_gate_off"
    static let defaultAppAccount = "safety_default_allowed_app"
    private static let safestApp = "Safari"

    static func resolveMode(preference: String?, confirmed: String?) -> ExecutionMode {
        guard let p = preference, p == confirmed, let mode = ExecutionMode(rawValue: p) else { return .dryRun }
        return mode
    }

    static func resolveStrict(preference: Bool?, confirmed: String?) -> Bool {
        !(preference == false && confirmed == "off")
    }

    static func resolveSafariOnly(preference: Bool?, confirmed: String?) -> Bool {
        !(preference == false && confirmed == "off")
    }

    static func resolveDefaultApp(preference: String?, confirmed: String?) -> String {
        let p = preference?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return !p.isEmpty && p == confirmed ? p : safestApp
    }

    /// True when a saved preference is looser than the value actually in force.
    static func wasReset(modePreference: String?, mode: ExecutionMode, strictPreference: Bool?, strict: Bool,
                         gatePreference: Bool?, gate: Bool, appPreference: String?, app: String) -> Bool {
        let looserMode = modePreference.flatMap(ExecutionMode.init(rawValue:)).map { $0.safetyRank < mode.safetyRank } ?? false
        let wanted = appPreference?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return looserMode || (strictPreference == false && strict) || (gatePreference == false && gate)
            || (!wanted.isEmpty && wanted.caseInsensitiveCompare(app) != .orderedSame)
    }

    // The Keychain is read only when the preference asks for something looser than the default.
    static func savedMode() -> ExecutionMode {
        let p = UserDefaults.standard.string(forKey: "executionMode")
        let loose = p != nil && p != ExecutionMode.dryRun.rawValue
        return resolveMode(preference: p, confirmed: loose ? KeychainStore.load(account: modeAccount) : nil)
    }

    static func savedStrict() -> Bool {
        let p = UserDefaults.standard.object(forKey: "strictTouchID") as? Bool
        return resolveStrict(preference: p, confirmed: p == false ? KeychainStore.load(account: strictOffAccount) : nil)
    }

    static func savedSafariOnly() -> Bool {
        let p = UserDefaults.standard.object(forKey: "defaultSafariOnly") as? Bool
        return resolveSafariOnly(preference: p, confirmed: p == false ? KeychainStore.load(account: gateOffAccount) : nil)
    }

    static func savedDefaultApp() -> String {
        let p = UserDefaults.standard.string(forKey: "defaultAllowedApp")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let loose = p != nil && p != safestApp
        return resolveDefaultApp(preference: p, confirmed: loose ? KeychainStore.load(account: defaultAppAccount) : nil)
    }

    static func confirm(safariOnly: Bool) {
        if safariOnly { KeychainStore.delete(account: gateOffAccount) }
        else { KeychainStore.save(account: gateOffAccount, secret: "off") }
    }

    static func confirm(defaultApp: String) {
        if defaultApp == safestApp { KeychainStore.delete(account: defaultAppAccount) }
        else { KeychainStore.save(account: defaultAppAccount, secret: defaultApp) }
    }

    static func confirm(mode: ExecutionMode) {
        if mode == .dryRun { KeychainStore.delete(account: modeAccount) }
        else { KeychainStore.save(account: modeAccount, secret: mode.rawValue) }
    }

    static func confirm(strict: Bool) {
        if strict { KeychainStore.delete(account: strictOffAccount) }
        else { KeychainStore.save(account: strictOffAccount, secret: "off") }
    }
}
