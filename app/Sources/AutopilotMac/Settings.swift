import SwiftUI

/// Shared config so the Python brain uses the same model you pick here.
/// File: ~/Library/Application Support/autopilot-mac/settings.json
enum SharedConfig {
    static var url: URL {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("autopilot-mac", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d.appendingPathComponent("settings.json")
    }
    static func read() -> [String: Any] {
        guard let d = try? Data(contentsOf: url),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return [:] }
        return j
    }
    static func set(_ key: String, _ value: String) {
        var j = read(); j[key] = value
        let data = try? JSONSerialization.data(withJSONObject: j, options: [.prettyPrinted])
        try? data?.write(to: url)
    }
    static func save(model: String) { set("ollama_model", model) }
    static func loadModel() -> String? { read()["ollama_model"] as? String }
}

/// Talks to the LOCAL Ollama only (127.0.0.1:11434).
enum Ollama {
    static let base = URL(string: "http://127.0.0.1:11434")!

    static func models() async -> [String]? {
        guard let (d, _) = try? await URLSession.shared.data(from: base.appendingPathComponent("api/tags")),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let arr = j["models"] as? [[String: Any]] else { return nil }
        return arr.compactMap { $0["name"] as? String }.sorted()
    }

    /// Where Ollama keeps models (~/.ollama/models, following the link) and how much room is left.
    static func folder() -> (path: String, freeGB: Double?) {
        let link = NSString(string: "~/.ollama/models").expandingTildeInPath
        let real = (try? FileManager.default.destinationOfSymbolicLink(atPath: link)) ?? link
        let free = (try? URL(fileURLWithPath: real).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
        return (real, free.map { Double($0) / 1_073_741_824 })
    }

    /// Streams download progress (0...1) and a status text. Cancel by cancelling the Task.
    static func pull(_ name: String, progress: @escaping (Double?, String) -> Void) async throws {
        var req = URLRequest(url: base.appendingPathComponent("api/pull"))
        req.httpMethod = "POST"
        req.timeoutInterval = 3600
        req.httpBody = try JSONSerialization.data(withJSONObject: ["model": name, "stream": true])
        let (bytes, _) = try await URLSession.shared.bytes(for: req)
        for try await line in bytes.lines {
            guard let j = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            if let e = j["error"] as? String { throw NSError(domain: "ollama", code: 1, userInfo: [NSLocalizedDescriptionKey: e]) }
            let st = j["status"] as? String ?? ""
            if let t = j["total"] as? Double, let c = j["completed"] as? Double, t > 0 { progress(c / t, st) } else { progress(nil, st) }
        }
    }
}

final class SettingsModel: ObservableObject {
    static let recommended = "qwen2.5vl:7b"          // ~6 GB, better at pointing at things on screen
    static let recommendedGB = 6.0

    @Published var installed: [String] = []
    @Published var ollamaUp = true
    @Published var model: String = SharedConfig.loadModel() ?? "qwen2.5vl:3b" {
        didSet { SharedConfig.save(model: model) }
    }
    @Published var customName = ""
    @Published var taskModel: String = SharedConfig.read()["task_model"] as? String ?? "llama3.1:8b-instruct-q8_0" {
        didSet { SharedConfig.set("task_model", taskModel) }
    }
    @Published var agyModels: [(id: String, name: String)] = []
    @Published var loadingAgyModels = false
    @Published var agyModel: String = Brain.agyModel {
        didSet { SharedConfig.set("agy_model", agyModel) }
    }
    @Published var claudeModel: String = Brain.claudeModel {
        didSet { SharedConfig.set("claude_model", claudeModel) }
    }
    @Published var customSpec: String = Brain.customSpecString {
        didSet { SharedConfig.set("custom_brain_spec", customSpec); refreshKeychainState() }
    }
    @Published var apiKeyInput = ""
    // Keychain state of the server or command on the line above
    @Published var hasKeychainKey = false
    @Published var hasUnlinkedKey = false      // saved by an earlier version, not tied to a server yet
    @Published var cliAllowed = false
    init() { refreshKeychainState() }
    func refreshKeychainState() {
        let spec = CustomBrainSpec.parse(customSpec)
        hasKeychainKey = KeychainStore.hasSecret(account: spec.keyAccount)
        hasUnlinkedKey = KeychainStore.hasSecret()
        if case .cli(let cmd) = spec.kind { cliAllowed = KeychainStore.isAllowedCLI(cmd) } else { cliAllowed = false }
    }
    @Published var brainTestStatus = ""
    @Published var testingBrain = false
    // Whisper (voice)
    static let whisperDir = NSString(string: "~/whisper.cpp/models").expandingTildeInPath
    @Published var speechEngine: String = SharedConfig.read()["speech_engine"] as? String ?? "whisper" {
        didSet { SharedConfig.set("speech_engine", speechEngine) }
    }
    @Published var whisperModels: [String] = SettingsModel.scanWhisper()
    @Published var whisperModel: String = SharedConfig.read()["whisper_model"] as? String
        ?? (SettingsModel.whisperDir + "/ggml-small.bin") {
        didSet { SharedConfig.set("whisper_model", whisperModel) }
    }
    @Published var whisperLang: String = SharedConfig.read()["whisper_lang"] as? String ?? "auto" {
        didSet { SharedConfig.set("whisper_lang", whisperLang) }
    }
    static func scanWhisper() -> [String] {
        let fm = FileManager.default
        return ((try? fm.contentsOfDirectory(atPath: whisperDir)) ?? [])
            .filter { $0.hasPrefix("ggml-") && $0.hasSuffix(".bin") }.sorted().map { whisperDir + "/" + $0 }
    }
    @Published var downloading: String?
    @Published var progress: Double?
    @Published var statusText = ""
    @Published var folder = Ollama.folder()
    private var task: Task<Void, Never>?

    @MainActor func refresh() async {
        folder = Ollama.folder()
        if let m = await Ollama.models() { installed = m; ollamaUp = true } else { ollamaUp = false }
        if Brain.agyPath() != nil && agyModels.isEmpty { await refreshAgyModels() }
    }

    @MainActor func refreshAgyModels() async {
        guard !loadingAgyModels else { return }
        loadingAgyModels = true
        let list = await Brain.fetchAgyModels()
        if !list.isEmpty { agyModels = list }
        loadingAgyModels = false
    }

    @MainActor func download(_ name: String, sizeGB: Double?) {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty, downloading == nil else { return }
        if let free = folder.freeGB, let need = sizeGB, free < need + 2 {
            statusText = String(format: "Not enough space: %.0f GB free, need about %.0f GB. Connect the drive or free some space.", free, need + 2)
            return
        }
        downloading = n; progress = nil; statusText = "Starting…"
        task = Task { @MainActor in
            do {
                try await Ollama.pull(n) { p, s in
                    Task { @MainActor in self.progress = p; self.statusText = s }
                }
                statusText = "Downloaded \(n)"
                await refresh()
                model = n
            } catch is CancellationError {
                statusText = "Cancelled"
            } catch {
                statusText = Task.isCancelled ? "Cancelled" : "Failed: \(error.localizedDescription)"
            }
            downloading = nil; progress = nil
        }
    }

    @MainActor func cancelDownload() { task?.cancel(); statusText = "Cancelling…" }
}

// MARK: - Look: sidebar + cards, monochrome SF Symbols

enum SettingsTab: String, CaseIterable, Identifiable {
    case cursor = "Cursor", shortcuts = "Shortcuts", voice = "Voice", commands = "Commands", words = "My words", history = "History", models = "Models", tasks = "Tasks"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .cursor: return "cursorarrow.rays"
        case .shortcuts: return "keyboard"
        case .voice: return "waveform"
        case .commands: return "command"
        case .words: return "character.book.closed"
        case .history: return "clock.arrow.circlepath"
        case .models: return "cpu"
        case .tasks: return "checklist"
        }
    }
    var lead: String {
        switch self {
        case .cursor: return "How the agent’s second cursor looks."
        case .shortcuts: return "Global keys. Click one, then press the new combination."
        case .voice: return "Speech is recognised by Whisper on this Mac."
        case .commands: return "What Autopilot can do right now, and phrases it missed."
        case .words: return "Learned only from what you confirm. Text only, stored on this Mac."
        case .history: return "What you said and what Autopilot did. Locked with Touch ID."
        case .models: return ""      // depends on the selected brain: SettingsView.modelsLead
        case .tasks: return "Record clicks once, repeat them by voice."
        }
    }
}

struct IconTile: View {
    let symbol: String
    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.primary.opacity(0.85))
            .frame(width: 24, height: 24)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.07)))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.08)))
    }
}

struct Card<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(spacing: 0) { content }
            .background(RoundedRectangle(cornerRadius: 11).fill(Color.primary.opacity(0.045)))
            .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(Color.primary.opacity(0.09)))
    }
}

struct SettingRow<Trailing: View>: View {
    let symbol: String, title: String
    var subtitle: String = ""
    var divider = true
    @ViewBuilder var trailing: Trailing
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 11) {
                IconTile(symbol: symbol)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 13, weight: .medium))
                    if !subtitle.isEmpty { Text(subtitle).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(2) }
                }
                Spacer(minLength: 12)
                trailing
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            if divider { Divider().opacity(0.5) }
        }
    }
}

struct SettingsView: View {
    @StateObject private var s = SettingsModel()
    @ObservedObject private var agent = AgentModel.shared
    @State private var tab: SettingsTab = .cursor
    @State private var effortSel: String = Brain.effort

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    Text(tab.rawValue).font(.system(size: 20, weight: .semibold))
                    Text(tab == .models ? modelsLead : tab.lead).font(.system(size: 12.5)).foregroundStyle(.secondary).padding(.bottom, 14)
                    content
                }
                .padding(.horizontal, 26).padding(.vertical, 22)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .id(tab)
        }
        .frame(width: 760, height: 560)
        .task { await s.refresh() }
    }

    private var modelsLead: String {
        if Brain.isLocalOnly { return "Local models run on this Mac. Nothing leaves this Mac." }
        let name = agent.brain == "agy" ? "Antigravity" : (agent.brain == "claude" ? "Claude" : CustomBrainSpec.parse(s.customSpec).shortName)
        return "Cloud brain (\(name)): your commands, saved task names and the names of buttons, links and other controls are sent to it. Screenshots and screen text only if you switch screenshots on."
    }

    // MARK: sidebar
    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous).fill(LinearGradient(colors: [Color(white: 0.14), Color(white: 0.05)], startPoint: .top, endPoint: .bottom))
                    Image(systemName: "cursorarrow").font(.system(size: 14, weight: .semibold)).foregroundStyle(Color(Theme.accentA))
                }.frame(width: 30, height: 30).overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.16)))
                VStack(alignment: .leading, spacing: 0) {
                    Text("Autopilot").font(.system(size: 13, weight: .semibold))
                    Text("v0.4 · \(agent.brain == "agy" ? "Antigravity" : (agent.brain == "claude" ? "Claude" : "Custom"))").font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }.padding(.horizontal, 8).padding(.bottom, 14).padding(.top, 4)
            ForEach(SettingsTab.allCases) { t in
                Button { tab = t } label: {
                    HStack(spacing: 10) {
                        IconTile(symbol: t.symbol)
                        Text(t.rawValue).font(.system(size: 13))
                        Spacer()
                    }
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 8).fill(tab == t ? Color.primary.opacity(0.08) : .clear))
                    .contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
            Spacer()
        }
        .padding(.horizontal, 10).padding(.vertical, 14)
        .frame(width: 200)
        .background(Color.primary.opacity(0.035))
    }

    // MARK: panes
    @ViewBuilder private var content: some View {
        switch tab {
        case .cursor:
            Card {
                SettingRow(symbol: "arrow.up.left.and.arrow.down.right", title: "Size", subtitle: "Small, Medium or Large") {
                    Picker("", selection: $agent.sizeIndex) {
                        ForEach(Theme.sizes.indices, id: \.self) { Text(Theme.sizes[$0].name).tag($0) }
                    }.labelsHidden().frame(width: 130)
                }
                SettingRow(symbol: "hare", title: "Speed", subtitle: "How fast the cursor travels between targets") {
                    Picker("", selection: $agent.speedIndex) {
                        ForEach(Theme.speeds.indices, id: \.self) { Text(Theme.speeds[$0].name).tag($0) }
                    }.labelsHidden().frame(width: 130)
                }
                SettingRow(symbol: "menubar.rectangle", title: "Show top bar", subtitle: "Compact floating bar with dictation and stop controls") {
                    Toggle("", isOn: $agent.showTopBar).labelsHidden().toggleStyle(.switch)
                }
                SettingRow(symbol: "tag", title: "Show cursor label", subtitle: "Displays the small “Autopilot” pill beside the pointer") {
                    Toggle("", isOn: $agent.showTag).labelsHidden().toggleStyle(.switch)
                }
                SettingRow(symbol: "keyboard", title: "Show shortcut hints", subtitle: "Extra key cheat-sheet pills below the top bar", divider: false) {
                    Toggle("", isOn: $agent.showHints).labelsHidden().toggleStyle(.switch)
                }
            }
        case .shortcuts:
            Card {
                ShortcutRow(symbol: "mic", title: "Talk (hold)", subtitle: "Hold, speak, release", spec: $agent.talkKey, note: agent.talkKeyNote, reset: .defaultTalk)
                ShortcutRow(symbol: "text.cursor", title: "Type a command", subtitle: "Opens a small text box instead of speaking", spec: $agent.typeKey, note: agent.typeKeyNote, reset: .defaultType)
                ShortcutRow(symbol: "terminal", title: "Open Claude CLI", subtitle: "Starts Claude Code in Terminal", spec: $agent.claudeKey, note: agent.claudeKeyNote, reset: .defaultClaudeCLI)
                ShortcutRow(symbol: "terminal", title: "Open Antigravity CLI", subtitle: "Starts agy in Terminal", spec: $agent.agyKey, note: agent.agyKeyNote, reset: .defaultAgyCLI)
                ShortcutRow(symbol: "stop.circle", title: "Stop everything", subtitle: "Cancels voice and tasks at once", spec: $agent.stopKey, note: agent.stopKeyNote, reset: .defaultStop, divider: false)
            }
            Text("Enter confirms and Esc cancels only while a question is on screen.")
                .font(.system(size: 11.5)).foregroundStyle(.secondary).padding(.top, 8)
        case .voice:
            Card {
                SettingRow(symbol: "keyboard", title: "Input", subtitle: agent.inputMode == 2 ? "The talk key opens the text box" : "Choose how you give commands") {
                    Picker("", selection: $agent.inputMode) { Text("Voice + text").tag(0); Text("Voice only").tag(1); Text("Text only").tag(2) }.labelsHidden().frame(width: 190)
                }
                SettingRow(symbol: "hand.tap", title: "Talk mode", subtitle: agent.tapMode ? "Tap the talk key once, speak, pause: it sends by itself" : "Hold the talk key while you speak") {
                    Picker("", selection: $agent.tapMode) { Text("Tap to talk").tag(true); Text("Hold to talk").tag(false) }.labelsHidden().frame(width: 190)
                }
                SettingRow(symbol: "cpu", title: "Show which model answered", subtitle: "Adds a small line like “llama3.1:8b · chat” under each answer") {
                    Toggle("", isOn: $agent.showModelTag).labelsHidden().toggleStyle(.switch)
                }
                SettingRow(symbol: "timer", title: "Pause before sending", subtitle: "How long you may stay silent mid-sentence before it stops listening (tap mode)") {
                    Picker("", selection: $agent.pauseIndex) { ForEach(Theme.pauses.indices, id: \.self) { Text(Theme.pauses[$0].name).tag($0) } }.labelsHidden().frame(width: 190)
                }.disabled(!agent.tapMode)
                SettingRow(symbol: "bubble.left.and.bubble.right", title: "Dialogue window", subtitle: "After a question, listen ~10 s for yes / no / 1-2-3 without a key (tap mode)") {
                    Toggle("", isOn: $agent.dialogueWindow).labelsHidden().toggleStyle(.switch)
                }.disabled(!agent.tapMode)
                SettingRow(symbol: "ear", title: "Speech engine", subtitle: s.speechEngine == "apple" ? "Apple Speech, on this Mac only. Falls back to Whisper if a language is not available offline" : "Whisper, on this Mac. Switch to Apple Speech to compare") {
                    Picker("", selection: $s.speechEngine) { Text("Whisper").tag("whisper"); Text("Apple Speech (on-device)").tag("apple") }.labelsHidden().frame(width: 190)
                }
                SettingRow(symbol: "waveform", title: "Whisper model", subtitle: "Smaller = faster, bigger = more accurate") {
                    Picker("", selection: $s.whisperModel) {
                        if !s.whisperModels.contains(s.whisperModel) { Text((s.whisperModel as NSString).lastPathComponent + " (missing)").tag(s.whisperModel) }
                        ForEach(s.whisperModels, id: \.self) { Text(($0 as NSString).lastPathComponent).tag($0) }
                    }.labelsHidden().frame(width: 190)
                }
                SettingRow(symbol: "globe", title: "Language", subtitle: "Speech recognition language for dictation & voice", divider: false) {
                    Picker("", selection: $s.whisperLang) {
                        Text("Auto (EN / UK / RU)").tag("auto")
                        Text("English").tag("en")
                        Text("Ukrainian").tag("uk")
                        Text("Russian").tag("ru")
                    }.labelsHidden().frame(width: 190)
                }
            }
        case .commands:
            CommandsPane()
        case .words:
            WordsPane()
        case .history:
            HistoryPane()
        case .models:
            modelsPane
        case .tasks:
            Card {
                SettingRow(symbol: "shield.lefthalf.filled", title: "Execution mode",
                           subtitle: agent.executionMode == .dryRun ? "Dry-run (safe default): previews cursor without clicking or typing" :
                                     agent.executionMode == .stepByStep ? "Step-by-step: every click or key press waits for your Enter" :
                                     "SkyDive Flow: runs continuously, yields if you move your mouse, Touch ID on risky steps") {
                    Picker("", selection: Binding(get: { agent.executionMode }, set: { agent.requestExecutionMode($0) })) {
                        ForEach(ExecutionMode.allCases, id: \.self) { Text($0.title).tag($0) }
                    }.labelsHidden().frame(width: 200)
                }
                SettingRow(symbol: "touchid", title: "Strict Touch ID (no Mac password)",
                           subtitle: agent.strictTouchID
                               ? "ON: critical steps & unlocking looser modes accept Touch ID only (Mac password blocked)"
                               : "Off: falls back to Mac password when Touch ID is unavailable") {
                    Toggle("", isOn: Binding(get: { agent.strictTouchID }, set: { agent.requestStrictTouchID($0) }))
                        .labelsHidden().toggleStyle(.switch)
                }
                SettingRow(symbol: "timer", title: "Custom Touch ID grace (max 5h)",
                           subtitle: "Default duration for the “Custom” option in Touch ID prompts & menu (\(Biometric.formattedGrace(agent.customTouchIDGraceSeconds)))") {
                    HStack(spacing: 8) {
                        Text(Biometric.formattedGrace(agent.customTouchIDGraceSeconds))
                            .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                            .frame(minWidth: 52, alignment: .trailing)
                        Stepper("", value: $agent.customTouchIDGraceMinutes, in: 1...AgentModel.maxCustomTouchIDGraceMinutes, step: 15)
                            .labelsHidden()
                    }
                }
                SettingRow(symbol: "app.badge.checkmark", title: "Default allowed app",
                           subtitle: "Auto-continues after 5s popup; other apps require Touch ID") {
                    Picker("", selection: Binding(get: { agent.defaultAllowedApp }, set: { agent.requestDefaultAllowedApp($0) })) {
                        ForEach(agent.availableSelectableApps(), id: \.self) { Text($0).tag($0) }
                    }.labelsHidden().frame(width: 200)
                }
                SettingRow(symbol: "lock.shield", title: "App access popup gate",
                           subtitle: agent.defaultSafariOnly
                               ? "ON: shows popup before granting access (5s default app, Touch ID for others)"
                               : "Off: allows immediate access when Scope Lock is unlocked") {
                    Toggle("", isOn: Binding(get: { agent.defaultSafariOnly }, set: { agent.requestDefaultSafariOnly($0) }))
                        .labelsHidden().toggleStyle(.switch)
                }
                SettingRow(symbol: "folder", title: "Tasks folder", subtitle: "Saved recordings", divider: false) {
                    Button("Show") { NSWorkspace.shared.open(TaskRunner.dir) }
                }
            }
        }
    }

    @ViewBuilder private var modelsPane: some View {
        let parsedCustom = CustomBrainSpec.parse(s.customSpec)
        Card {
            SettingRow(symbol: "brain", title: "Active Brain",
                       subtitle: agent.brain == "custom" ? parsedCustom.summaryBadge : "Subscription CLI · \(agent.brain == "agy" ? "Antigravity" : "Claude")") {
                HStack(spacing: 8) {
                    Picker("", selection: $agent.brain) {
                        Text("Claude").tag("claude")
                        Text("Antigravity").tag("agy")
                        Text("Custom").tag("custom")
                    }.pickerStyle(.segmented).labelsHidden().frame(width: 240)
                    Button {
                        guard !s.testingBrain else { return }
                        s.testingBrain = true
                        s.brainTestStatus = "Testing…"
                        Task { @MainActor in
                            let res = await Brain.testConnection()
                            s.brainTestStatus = res.message
                            s.testingBrain = false
                        }
                    } label: {
                        if s.testingBrain { ProgressView().controlSize(.small) } else { Text("Test") }
                    }.buttonStyle(.bordered).disabled(s.testingBrain)
                }
            }
            if !s.brainTestStatus.isEmpty {
                HStack {
                    Image(systemName: s.brainTestStatus.hasPrefix("Connected") ? "checkmark.circle.fill" : "exclamationmark.triangle")
                        .font(.system(size: 11))
                        .foregroundStyle(s.brainTestStatus.hasPrefix("Connected") ? Color.green : Color.orange)
                    Text(s.brainTestStatus).font(.system(size: 11.5)).foregroundStyle(.secondary)
                    Spacer()
                }.padding(.horizontal, 14).padding(.vertical, 6)
                Divider().opacity(0.5)
            }
            if agent.brain == "agy" {
                SettingRow(symbol: "cpu", title: "Antigravity model", subtitle: "Fetched live from agy models · lighter models are faster") {
                    HStack(spacing: 8) {
                        Picker("", selection: $s.agyModel) {
                            if !s.agyModels.contains(where: { $0.id == s.agyModel }) {
                                Text(s.agyModel).tag(s.agyModel)
                            }
                            ForEach(s.agyModels, id: \.id) { m in
                                Text(m.name).tag(m.id)
                            }
                        }.labelsHidden().frame(width: 210)
                        if s.loadingAgyModels {
                            ProgressView().controlSize(.small)
                        } else {
                            Button { Task { await s.refreshAgyModels() } } label: {
                                Image(systemName: "arrow.clockwise")
                            }.buttonStyle(.borderless).help("Refresh available models")
                        }
                    }
                }
                SettingRow(symbol: "gauge.with.dots.needle.67percent", title: "Effort", subtitle: "Low = fast for commands; higher = deeper plans") {
                    Picker("", selection: $effortSel) { ForEach(Brain.efforts, id: \.self) { Text($0).tag($0) } }.labelsHidden().frame(width: 130)
                        .onChange(of: effortSel) { SharedConfig.set("brain_effort", $0) }
                }
                SettingRow(symbol: "photo", title: "Send screenshots to Antigravity", subtitle: agent.agyScreenshots ? "ON: temporary screenshot in read-only mode (deleted right after)" : "Off: screen questions use the local model", divider: false) {
                    Toggle("", isOn: $agent.agyScreenshots).labelsHidden().toggleStyle(.switch)
                }
            } else if agent.brain == "claude" {
                SettingRow(symbol: "cpu", title: "Claude model", subtitle: "Haiku is fastest for voice commands") {
                    Picker("", selection: $s.claudeModel) {
                        ForEach(Brain.claudeModels, id: \.id) { m in Text(m.name).tag(m.id) }
                    }.labelsHidden().frame(width: 210)
                }
                SettingRow(symbol: "gauge.with.dots.needle.67percent", title: "Effort", subtitle: "Low = fast, enough for commands; higher = slower, for hard plans") {
                    Picker("", selection: $effortSel) { ForEach(Brain.efforts, id: \.self) { Text($0).tag($0) } }.labelsHidden().frame(width: 130)
                        .onChange(of: effortSel) { SharedConfig.set("brain_effort", $0) }
                }
                SettingRow(symbol: "photo", title: "Send screenshots to Claude", subtitle: agent.cloudScreenshots ? "ON: screen questions and suggestions send a screenshot to Claude" : "Off: screen questions use the local model", divider: false) {
                    Toggle("", isOn: $agent.cloudScreenshots).labelsHidden().toggleStyle(.switch)
                }
            } else {
                SettingRow(symbol: "terminal", title: "One-line brain",
                           subtitle: "ollama:model  ·  https://.../v1 | model  ·  cli: command") {
                    TextField("ollama:qwen2.5vl:7b", text: $s.customSpec)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(width: 290)
                }
                SettingRow(symbol: "slider.horizontal.3", title: "Quick presets", subtitle: "Fill the line in one click", divider: parsedCustom.needsAPIKey || !parsedCustom.isLocalOnly) {
                    HStack(spacing: 6) {
                        Button("Ollama (Free)") { s.customSpec = "ollama:qwen2.5vl:7b"; Brain.activate("custom") }.controlSize(.small)
                        Button("OpenRouter API") { s.customSpec = "https://openrouter.ai/api/v1 | google/gemini-2.5-flash"; Brain.activate("custom") }.controlSize(.small)
                        Button("Custom CLI") { s.customSpec = "cli: codex exec --skip-git-repo-check"; Brain.activate("custom") }.controlSize(.small)
                    }
                }
                if case .cli(let command) = parsedCustom.kind, !command.isEmpty, !s.cliAllowed {
                    SettingRow(symbol: "exclamationmark.shield", title: "Allow this command?",
                               subtitle: "Autopilot will run it on your Mac", divider: false) {
                        Button("Allow") {
                            KeychainStore.allowCLI(command)
                            s.refreshKeychainState()
                        }
                    }
                    // shown in full: a shortened line could hide what it really runs
                    Text(command).font(.system(size: 11.5, design: .monospaced)).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14).padding(.bottom, 10)
                    Divider().opacity(0.5)
                }
                if parsedCustom.isInsecureRemote {
                    SettingRow(symbol: "lock.open", title: "Plain http is blocked",
                               subtitle: "Only 127.0.0.1 / localhost may use http. Use https:// for this server.") { EmptyView() }
                }
                if case .openAICompat(let url, _, _, _) = parsedCustom.kind, parsedCustom.needsAPIKey, !parsedCustom.isInsecureRemote {
                    let server = url.host ?? "this server"
                    if s.hasUnlinkedKey && !s.hasKeychainKey {
                        SettingRow(symbol: "key.radiowaves.forward", title: "Key saved by an earlier version",
                                   subtitle: "Use it for \(server)? Only if this is the server the key belongs to.") {
                            HStack(spacing: 6) {
                                Button("Use saved key") {
                                    s.brainTestStatus = KeychainStore.adoptLegacyKey(for: parsedCustom.keyAccount) ? "API key linked to \(server)" : "Could not link the key"
                                    s.refreshKeychainState()
                                }
                                Button("Delete") {
                                    KeychainStore.delete()
                                    s.refreshKeychainState()
                                    s.brainTestStatus = "Old API key removed from Keychain"
                                }
                            }
                        }
                    }
                    SettingRow(symbol: "key", title: "API key for \(server)",
                               subtitle: s.hasKeychainKey ? "Stored in macOS Keychain, sent to this server only" : "Required for this remote API",
                               divider: !parsedCustom.isLocalOnly) {
                        HStack(spacing: 6) {
                            SecureField(s.hasKeychainKey ? "Saved (paste to replace)" : "Paste API key", text: $s.apiKeyInput)
                                .textFieldStyle(.roundedBorder).frame(width: 170)
                            Button("Save") {
                                if KeychainStore.save(account: parsedCustom.keyAccount, secret: s.apiKeyInput) {
                                    s.apiKeyInput = ""
                                    s.refreshKeychainState()
                                    s.brainTestStatus = "API key saved to Keychain"
                                }
                            }.disabled(s.apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            if s.hasKeychainKey {
                                Button("Clear") {
                                    KeychainStore.delete(account: parsedCustom.keyAccount)
                                    s.refreshKeychainState()
                                    s.brainTestStatus = "API key removed from Keychain"
                                }
                            }
                        }
                    }
                }
                if !parsedCustom.isLocalOnly {
                    SettingRow(symbol: "photo", title: "Send screenshots to Custom brain",
                               subtitle: agent.customScreenshotsAllowed ? "ON: screen questions and SoM send a screenshot to this provider" : "Off: screen questions use local Ollama",
                               divider: false) {
                        Toggle("", isOn: Binding(get: { agent.customScreenshotsAllowed }, set: { agent.customScreenshots = $0 }))
                            .labelsHidden().toggleStyle(.switch)
                    }
                }
            }
        }.padding(.bottom, 14)
        if !s.ollamaUp {
            Card {
                SettingRow(symbol: "exclamationmark.triangle", title: "Ollama is not running", subtitle: "Start it, then press Refresh.", divider: false) {
                    Button("Refresh") { Task { await s.refresh() } }
                }
            }.padding(.bottom, 14)
        }
        Card {
            SettingRow(symbol: "display", title: "Screen model", subtitle: "Looks at your screen and answers questions") {
                modelPicker($s.model)
            }
            SettingRow(symbol: "text.alignleft", title: "Command model", subtitle: "Understands what you ask (3B models like qwen2.5:3b are fastest)") {
                modelPicker($s.taskModel)
            }
            SettingRow(symbol: "externaldrive", title: "Models folder",
                       subtitle: s.folder.path + (s.folder.freeGB.map { String(format: " · %.0f GB free", $0) } ?? ""), divider: false) {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: s.folder.path)]) }
            }
        }
        .padding(.bottom, 16)
        Card {
            SettingRow(symbol: "arrow.down.circle", title: "Download \(SettingsModel.recommended)", subtitle: "about \(Int(SettingsModel.recommendedGB)) GB, fast, best for screen questions") {
                if let d = s.downloading, d == SettingsModel.recommended { progressView } else {
                    Button(s.installed.contains(SettingsModel.recommended) ? "Installed" : "Download") {
                        s.download(SettingsModel.recommended, sizeGB: SettingsModel.recommendedGB)
                    }.disabled(s.downloading != nil || s.installed.contains(SettingsModel.recommended))
                }
            }
            SettingRow(symbol: "square.and.arrow.down", title: "Other model", subtitle: "Type a name, e.g. qwen2.5:3b or llama3.2:3b", divider: false) {
                if let d = s.downloading, d != SettingsModel.recommended { progressView } else {
                    HStack {
                        TextField("model name", text: $s.customName).textFieldStyle(.roundedBorder).frame(width: 150)
                        Button("Download") { s.download(s.customName, sizeGB: nil) }.fixedSize().disabled(s.downloading != nil || s.customName.isEmpty)
                    }
                }
            }
        }
        if !s.statusText.isEmpty { Text(s.statusText).font(.system(size: 11.5)).foregroundStyle(.secondary).padding(.top, 8) }
    }

    private func modelPicker(_ binding: Binding<String>) -> some View {
        Picker("", selection: binding) {
            if !s.installed.contains(binding.wrappedValue) { Text("\(binding.wrappedValue) (not installed)").tag(binding.wrappedValue) }
            ForEach(s.installed, id: \.self) { Text($0).tag($0) }
        }.labelsHidden().frame(width: 210)
    }

    private var progressView: some View {
        HStack(spacing: 10) {
            if let p = s.progress { ProgressView(value: p).frame(width: 120); Text("\(Int(p * 100))%").foregroundStyle(.secondary).monospacedDigit() }
            else { ProgressView().controlSize(.small) }
            Button("Cancel") { s.cancelDownload() }
        }
    }
}

struct ShortcutRow: View {
    let symbol: String, title: String, subtitle: String
    @Binding var spec: HotKeySpec
    let note: String
    let reset: HotKeySpec
    var divider = true
    @State private var recording = false
    @State private var monitor: Any?
    @State private var hint = ""

    var body: some View {
        SettingRow(symbol: symbol, title: title, subtitle: hint.isEmpty ? (note.isEmpty ? subtitle : note) : hint, divider: divider) {
            HStack(spacing: 8) {
                Button(recording ? "Press keys…" : spec.label) { recording ? stopRecording() : startRecording() }
                    .font(.system(size: 12, design: .monospaced)).frame(minWidth: 90)
                Button("Reset") { spec = reset }.disabled(spec == reset)
            }
        }
        .onDisappear { stopRecording() }
    }

    private func startRecording() {
        recording = true; hint = ""
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            if e.keyCode == 53 && e.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty { stopRecording(); return nil }
            if let new = HotKeySpec.from(event: e) { spec = new; stopRecording() }
            else { hint = "Hold at least one of ⌥ ⌃ ⇧ ⌘ together with a key." }
            return nil
        }
    }
    private func stopRecording() {
        recording = false
        if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
    }
}


struct WordsPane: View {
    @ObservedObject private var lex = Lexicon.shared
    @State private var said = ""
    @State private var meant = ""
    @State private var word = ""
    @State private var confirmErase = false
    var body: some View {
        Card {
            SettingRow(symbol: "brain", title: "Learn from my confirmations", subtitle: "After OK / Enter it remembers the real name; Esc teaches nothing") {
                Toggle("", isOn: $lex.learning).labelsHidden().toggleStyle(.switch)
            }
            SettingRow(symbol: "lock.shield", title: "Private", subtitle: "No audio or screenshots kept. One file, readable only by you, never sent anywhere.", divider: false) {
                Button("Show file") { NSWorkspace.shared.activateFileViewerSelecting([FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("autopilot-mac/lexicon.json")]) }
            }
        }.padding(.bottom, 14)
        Card {
            SettingRow(symbol: "arrow.left.arrow.right", title: "Corrections", subtitle: lex.fixes.isEmpty ? "None yet. Added automatically, or add your own." : "“heard” becomes “meant”", divider: !lex.fixes.isEmpty) { EmptyView() }
            ForEach(lex.fixes) { f in
                HStack {
                    Text("“\(f.said)”  →  \(f.meant)").font(.system(size: 12)).lineLimit(1)
                    Spacer()
                    Button { lex.removeFix(f) } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }.buttonStyle(.plain)
                }.padding(.horizontal, 14).padding(.vertical, 6)
                Divider().opacity(0.45)
            }
            HStack {
                TextField("heard", text: $said).textFieldStyle(.roundedBorder)
                Image(systemName: "arrow.right").foregroundStyle(.secondary)
                TextField("meant", text: $meant).textFieldStyle(.roundedBorder)
                Button("Add") { lex.addFix(said: said, meant: meant); said = ""; meant = "" }.disabled(said.isEmpty || meant.isEmpty)
            }.padding(14)
        }.padding(.bottom, 14)
        Card {
            SettingRow(symbol: "textformat", title: "My words", subtitle: lex.words.isEmpty ? "Names of your apps, folders and files help Whisper hear them." : "\(lex.words.count) words are sent to Whisper as hints (on this Mac)", divider: false) { EmptyView() }
            if !lex.words.isEmpty {
                Text(lex.words.suffix(40).reversed().joined(separator: "  ·  ")).font(.system(size: 11.5)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).padding(.bottom, 8)
            }
            Divider().opacity(0.45)
            HStack {
                TextField("Add a word or name", text: $word).textFieldStyle(.roundedBorder)
                Button("Add") { lex.addWord(word); word = "" }.disabled(word.isEmpty)
                Spacer(minLength: 12)
                Button("Erase everything…", role: .destructive) { confirmErase = true }.disabled(lex.fixes.isEmpty && lex.words.isEmpty)
            }.padding(14)
        }
        .confirmationDialog("Erase all learned words and corrections? This cannot be undone.", isPresented: $confirmErase) {
            Button("Erase everything", role: .destructive) { lex.eraseAll() }
        }
    }
}

struct CommandsPane: View {
    @ObservedObject private var j = Journal.shared
    private var missed: [Journal.Row] {
        j.rows.filter { $0.result == "not understood" && !$0.heard.isEmpty }.prefix(10).map { $0 }
    }
    var body: some View {
        Card {
            SettingRow(symbol: "app.badge", title: "Open apps, folders & disks", subtitle: "“open After Effects”, “open Downloads”, “open G”") { EmptyView() }
            SettingRow(symbol: "xmark.app", title: "Quit or hide apps", subtitle: "“quit Safari” (asks first), “hide this window”") { EmptyView() }
            SettingRow(symbol: "macwindow", title: "Window layout", subtitle: "“put on the left”, “maximize”, “minimize”, “close window”") { EmptyView() }
            SettingRow(symbol: "doc.text.magnifyingglass", title: "Find & reveal files", subtitle: "“select report” (shows in Finder, never executes)") { EmptyView() }
            SettingRow(symbol: "eye", title: "Screen & suggestions", subtitle: "“what’s on my screen”, “suggest something”", divider: false) { EmptyView() }
        }.padding(.bottom, 14)
        Card {
            SettingRow(symbol: "list.bullet.clipboard", title: "Multi-step plans", subtitle: "“open my last project in After Effects”") { EmptyView() }
            SettingRow(symbol: "cursorarrow.click", title: "Step-by-step UI clicks", subtitle: "Every click waits for Enter (dry-run by default)") { EmptyView() }
            SettingRow(symbol: "trash", title: "Move file to Trash", subtitle: "macOS Trash only (never permanent delete) · Touch ID every time") { EmptyView() }
            SettingRow(symbol: "stop.circle", title: "Emergency stop", subtitle: "Press ⌥ Esc, or press Esc twice quickly", divider: false) { EmptyView() }
        }.padding(.bottom, 14)
        Card {
            SettingRow(symbol: "questionmark.circle", title: "Phrases Autopilot missed",
                       subtitle: j.unlocked ? (missed.isEmpty ? "None yet — everything recent was understood." : "Recent unrecognized phrases from History") : "Unlock History with Touch ID to view",
                       divider: j.unlocked && !missed.isEmpty) {
                if !j.unlocked {
                    Button { j.unlock() } label: { Label("Unlock", systemImage: "touchid") }.buttonStyle(.borderedProminent)
                } else {
                    Button("Refresh") { j.reload(); j.touch() }
                }
            }
            if j.unlocked {
                ForEach(missed) { r in
                    HStack {
                        Text("“\(r.heard)”").font(.system(size: 12)).lineLimit(1)
                        Spacer()
                        Text(r.target).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                    }.padding(.horizontal, 14).padding(.vertical, 5)
                }
            }
        }
    }
}
