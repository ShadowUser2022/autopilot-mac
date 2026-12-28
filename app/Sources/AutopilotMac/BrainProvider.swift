import Foundation

/// Unified interface for any brain slot (Claude CLI, Antigravity CLI, or Custom 1-line provider).
protocol BrainProvider {
    var id: String { get }
    var displayName: String { get }
    var isLocalOnly: Bool { get }
    func ask(prompt: String, json: Bool, timeout: TimeInterval, effort: String?, cancel: CancelToken?) -> (String?, String?)
    func askWithImage(prompt: String, jpeg: Data, json: Bool, timeout: TimeInterval, cancel: CancelToken?) -> (String?, String?)
}

/// Parses a single-line string in Settings > Models > Custom into Ollama, OpenAI-compatible API, or a CLI tool.
/// Examples:
///   ollama:qwen2.5vl:7b
///   https://openrouter.ai/api/v1 | google/gemini-2.5-flash
///   https://api.openai.com/v1 | gpt-4.1-mini | env:OPENAI_API_KEY
///   http://127.0.0.1:1234/v1 | qwen2.5-vl-7b
///   cli: codex exec --skip-git-repo-check
struct CustomBrainSpec: Equatable {
    enum Kind: Equatable {
        case ollama(model: String)
        case openAICompat(baseURL: URL, model: String, isLocalhost: Bool, envKeyName: String?)
        case cli(commandLine: String)
    }

    let raw: String
    let kind: Kind

    static func defaultOllamaModel() -> String {
        SharedConfig.read()["task_model"] as? String ?? "llama3.1:8b-instruct-q8_0"
    }

    static func parse(_ rawInput: String) -> CustomBrainSpec {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return CustomBrainSpec(raw: rawInput, kind: .ollama(model: defaultOllamaModel()))
        }

        let lower = trimmed.lowercased()
        if lower.hasPrefix("cli:") {
            let cmd = String(trimmed.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
            return CustomBrainSpec(raw: trimmed, kind: .cli(commandLine: cmd))
        }

        if lower.hasPrefix("ollama:") {
            let m = String(trimmed.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
            return CustomBrainSpec(raw: trimmed, kind: .ollama(model: m.isEmpty ? "qwen2.5vl:7b" : m))
        }

        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            let (urlPart, modelPart, envKey) = splitURLSpec(trimmed)
            if let url = URL(string: urlPart) {
                let host = (url.host ?? "").lowercased()
                let isLocal = host == "127.0.0.1" || host == "localhost" || host == "::1"
                return CustomBrainSpec(
                    raw: trimmed,
                    kind: .openAICompat(
                        baseURL: url,
                        model: modelPart.isEmpty ? "gpt-4o-mini" : modelPart,
                        isLocalhost: isLocal,
                        envKeyName: envKey
                    )
                )
            }
        }

        return CustomBrainSpec(raw: trimmed, kind: .ollama(model: trimmed))
    }

    private static func splitURLSpec(_ input: String) -> (String, String, String?) {
        var parts: [String]
        if input.contains("|") {
            parts = input.split(separator: "|", omittingEmptySubsequences: true)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        } else if input.contains("#") {
            parts = input.split(separator: "#", omittingEmptySubsequences: true)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        } else {
            parts = input.split(whereSeparator: { $0.isWhitespace })
                .map { String($0) }
        }
        let urlPart = parts.first ?? input
        var modelPart = ""
        var envKey: String? = nil
        for token in parts.dropFirst() {
            if token.lowercased().hasPrefix("env:") {
                let k = String(token.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !k.isEmpty { envKey = k }
            } else if modelPart.isEmpty {
                modelPart = token
            }
        }
        return (urlPart, modelPart, envKey)
    }

    var isLocalOnly: Bool {
        switch kind {
        case .ollama: return true
        case .openAICompat(_, _, let isLocal, _): return isLocal
        case .cli: return false
        }
    }

    var needsAPIKey: Bool {
        switch kind {
        case .openAICompat(_, _, let isLocal, let envKey): return !isLocal && envKey == nil
        default: return false
        }
    }

    /// Where this line sends data. A saved API key and the screenshot consent are tied to it.
    var endpointID: String {
        switch kind {
        case .ollama: return "ollama"
        case .openAICompat(let u, _, _, _):
            let scheme = (u.scheme ?? "").lowercased()
            return "\(scheme)://\((u.host ?? "").lowercased()):\(u.port ?? (scheme == "https" ? 443 : 80))"
        case .cli(let cmd): return "cli:\(cmd)"
        }
    }

    var keyAccount: String { "\(KeychainStore.defaultAccount)@\(endpointID)" }

    /// A remote server over plain http would expose the key and the prompt on the network.
    var isInsecureRemote: Bool {
        if case .openAICompat(let u, _, let isLocal, _) = kind { return !isLocal && u.scheme?.lowercased() != "https" }
        return false
    }

    var shortName: String {
        switch kind {
        case .ollama(let m): return "Ollama (\(m))"
        case .openAICompat(let u, let m, _, _):
            let host = u.host ?? "API"
            return m.isEmpty ? host : "\(m)"
        case .cli(let cmd):
            let bin = (cmd.split(separator: " ").first.map(String.init) ?? "CLI") as NSString
            return "CLI (\(bin.lastPathComponent))"
        }
    }

    var summaryBadge: String {
        switch kind {
        case .ollama(let m):
            return "Local Ollama · 127.0.0.1:11434 · model: \(m) · free, stays on Mac"
        case .openAICompat(let u, let m, let isLocal, let envKey):
            let host = u.host ?? u.absoluteString
            if isLocal {
                return "Local OpenAI API · \(host) · model: \(m) · stays on Mac"
            }
            if isInsecureRemote { return "Blocked · \(host) · plain http is allowed only for this Mac, use https://" }
            let auth = envKey.map { "env:\($0)" } ?? (KeychainStore.hasSecret(account: keyAccount) ? "Keychain OK" : "needs API key in Keychain")
            return "OpenAI-compatible API · \(host) · \(m) · \(auth)"
        case .cli(let cmd):
            let bin = cmd.split(separator: " ").first.map(String.init) ?? ""
            if bin.isEmpty { return "Enter a CLI command after cli:" }
            return "Subscription CLI · \(bin) · text/JSON only" + (KeychainStore.isAllowedCLI(cmd) ? "" : " · not allowed yet")
        }
    }
}

final class CustomBrainProvider: BrainProvider {
    let spec: CustomBrainSpec
    var id: String { "custom" }
    var displayName: String { spec.shortName }
    var isLocalOnly: Bool { spec.isLocalOnly }

    init(spec: CustomBrainSpec) { self.spec = spec }

    func ask(prompt: String, json: Bool, timeout: TimeInterval, effort: String?, cancel: CancelToken?) -> (String?, String?) {
        switch spec.kind {
        case .ollama(let model):
            return askOllama(model: model, prompt: prompt, images: [], json: json, timeout: timeout, cancel: cancel)
        case .openAICompat(let baseURL, let model, let isLocalhost, let envKeyName):
            return askOpenAI(baseURL: baseURL, model: model, isLocalhost: isLocalhost, envKeyName: envKeyName,
                             prompt: prompt, jpeg: nil, json: json, timeout: timeout, cancel: cancel)
        case .cli(let commandLine):
            return askCLI(commandLine: commandLine, prompt: prompt, json: json, timeout: timeout, cancel: cancel)
        }
    }

    func askWithImage(prompt: String, jpeg: Data, json: Bool, timeout: TimeInterval, cancel: CancelToken?) -> (String?, String?) {
        switch spec.kind {
        case .ollama(let model):
            let lower = model.lowercased()
            let visionCapable = lower.contains("vl") || lower.contains("vision") || lower.contains("llava") || lower.contains("gemma3")
            let chosen = visionCapable ? model : (SharedConfig.loadModel() ?? model)
            return askOllama(model: chosen, prompt: prompt, images: [jpeg.base64EncodedString()], json: json, timeout: max(timeout, 120), cancel: cancel)
        case .openAICompat(let baseURL, let model, let isLocalhost, let envKeyName):
            return askOpenAI(baseURL: baseURL, model: model, isLocalhost: isLocalhost, envKeyName: envKeyName,
                             prompt: prompt, jpeg: jpeg, json: json, timeout: timeout, cancel: cancel)
        case .cli:
            return (nil, "Custom CLI does not support direct image blocks. Use an Ollama or API vision model.")
        }
    }

    // MARK: - Ollama (127.0.0.1:11434)
    private func askOllama(model: String, prompt: String, images: [String], json: Bool, timeout: TimeInterval, cancel: CancelToken?) -> (String?, String?) {
        var msg: [String: Any] = ["role": "user", "content": prompt]
        if !images.isEmpty { msg["images"] = images }
        var body: [String: Any] = [
            "model": model,
            "stream": false,
            "keep_alive": "10m",
            "options": ["temperature": 0],
            "messages": [msg]
        ]
        if json { body["format"] = "json" }
        var req = URLRequest(url: Ollama.base.appendingPathComponent("api/chat"))
        req.httpMethod = "POST"
        req.timeoutInterval = timeout
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        let sem = DispatchSemaphore(value: 0)
        var outText: String?
        var errMsg: String?
        let task = URLSession.shared.dataTask(with: req) { data, resp, err in
            defer { sem.signal() }
            if let err = err { errMsg = "Ollama error: \(err.localizedDescription)"; return }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard let data = data else { errMsg = "Ollama returned empty data."; return }
            if code >= 400 {
                let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                errMsg = (j?["error"] as? String) ?? "Ollama HTTP \(code)"
                return
            }
            if let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let m = j["message"] as? [String: Any],
               let c = m["content"] as? String {
                outText = c
            } else {
                errMsg = "Unexpected Ollama response."
            }
        }
        cancel?.onCancel { task.cancel() }
        task.resume()
        _ = sem.wait(timeout: .now() + timeout + 2)
        guard let raw = outText?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return (nil, errMsg ?? "Ollama did not answer (is it running?).")
        }
        return (json ? Brain.extractJSON(raw) : Brain.plain(raw), nil)
    }

    // MARK: - OpenAI-Compatible API (OpenRouter, OpenAI, Gemini OpenAI endpoint, LM Studio, etc.)
    private func askOpenAI(baseURL: URL, model: String, isLocalhost: Bool, envKeyName: String?,
                           prompt: String, jpeg: Data?, json: Bool, timeout: TimeInterval, cancel: CancelToken?) -> (String?, String?) {
        if spec.isInsecureRemote {
            return (nil, "Blocked: plain http is allowed only for 127.0.0.1 / localhost. Use https:// in Settings > Models > Custom.")
        }
        var apiKey = ""
        if let env = envKeyName {
            guard let v = ProcessInfo.processInfo.environment[env], !v.isEmpty else {
                return (nil, "Environment variable \(env) is not set.")
            }
            apiKey = v
        } else if !isLocalhost {
            guard let v = KeychainStore.load(account: spec.keyAccount), !v.isEmpty else {
                return (nil, "No API key for this server in macOS Keychain. Open Settings > Models > Custom to add it (or link the key saved earlier).")
            }
            apiKey = v
        }

        let endpoint = Self.chatCompletionsURL(from: baseURL)
        let sysMsg: [String: Any] = [
            "role": "system",
            "content": json ? "Reply with valid JSON only. No markdown fences or commentary." : "Reply concisely in plain text."
        ]
        let userContent: Any
        if let jpeg = jpeg {
            userContent = [
                ["type": "text", "text": prompt],
                ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(jpeg.base64EncodedString())"]]
            ]
        } else {
            userContent = prompt
        }
        let body: [String: Any] = [
            "model": model,
            "temperature": 0,
            "messages": [sysMsg, ["role": "user", "content": userContent]]
        ]

        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = timeout
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !apiKey.isEmpty {
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)

        let sem = DispatchSemaphore(value: 0)
        var outText: String?
        var errMsg: String?
        let task = URLSession.shared.dataTask(with: req) { data, resp, err in
            defer { sem.signal() }
            if let err = err { errMsg = "API error: \(err.localizedDescription)"; return }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard let data = data else { errMsg = "API returned empty response."; return }
            guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                errMsg = "API HTTP \(code): invalid JSON."
                return
            }
            if code >= 400 {
                if let e = j["error"] as? [String: Any], let msg = e["message"] as? String {
                    errMsg = "API (\(code)): \(msg)"
                } else {
                    errMsg = "API error HTTP \(code)"
                }
                return
            }
            if let choices = j["choices"] as? [[String: Any]],
               let first = choices.first,
               let msg = first["message"] as? [String: Any] {
                if let s = msg["content"] as? String {
                    outText = s
                } else if let arr = msg["content"] as? [[String: Any]] {
                    outText = arr.compactMap { $0["text"] as? String }.joined(separator: "\n")
                }
            }
        }
        task.delegate = SameOriginRedirects()
        cancel?.onCancel { task.cancel() }
        task.resume()
        _ = sem.wait(timeout: .now() + timeout + 2)
        guard let raw = outText?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return (nil, errMsg ?? "API did not return a reply.")
        }
        return (json ? Brain.extractJSON(raw) : Brain.plain(raw), nil)
    }

    static func chatCompletionsURL(from base: URL) -> URL {
        let s = base.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if s.hasSuffix("/chat/completions") { return base }
        return URL(string: s + "/chat/completions") ?? base.appendingPathComponent("chat/completions")
    }

    // MARK: - Custom Subscription CLI (safe argument splitting, no shell interpolation of prompt)
    private func askCLI(commandLine: String, prompt: String, json: Bool, timeout: TimeInterval, cancel: CancelToken?) -> (String?, String?) {
        let tokens = Self.splitShellTokens(commandLine)
        guard let rawBin = tokens.first, !rawBin.isEmpty else {
            return (nil, "Custom CLI command is empty (expected e.g. cli: codex exec --skip-git-repo-check).")
        }
        guard KeychainStore.isAllowedCLI(commandLine) else {
            return (nil, "This CLI command is not allowed yet. Open Settings > Models > Custom and press Allow.")
        }
        guard let exePath = Self.resolveExecutable(rawBin) else {
            return (nil, "Executable not found: \(rawBin)")
        }

        let suffix = json ? "\nReply with JSON only." : "\nReply in plain text only."
        let fullPrompt = prompt + suffix

        var args = Array(tokens.dropFirst())
        var useStdin = false
        if let idx = args.firstIndex(of: "{stdin}") {
            args.remove(at: idx)
            useStdin = true
        } else if let idx = args.firstIndex(of: "{prompt}") {
            args[idx] = fullPrompt
        } else {
            args.append(fullPrompt)
        }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: exePath)
        p.arguments = args
        p.currentDirectoryURL = FileManager.default.temporaryDirectory
        var env = ProcessInfo.processInfo.environment
        let home = NSHomeDirectory()
        env["PATH"] = "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:" + (env["PATH"] ?? "")
        p.environment = env

        Brain.registerActiveProcess(p)
        defer { Brain.clearActiveProcess(p) }
        let res: ProcessRunner.Output
        do {
            res = try ProcessRunner.run(p, input: useStdin ? Data(fullPrompt.utf8) : nil, timeout: timeout, cancel: cancel)
        } catch {
            return (nil, "Could not start \(rawBin): \(error.localizedDescription)")
        }
        if res.timedOut { return (nil, "\(rawBin) timed out.") }

        let text = String(data: res.stdout, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if res.status != 0 || text.isEmpty {
            let e = String(data: res.stderr, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return (nil, e.isEmpty ? "\(rawBin) did not answer." : String(e.prefix(160)))
        }
        return (json ? Brain.extractJSON(text) : Brain.plain(text), nil)
    }

    static func resolveExecutable(_ bin: String) -> String? {
        let expanded = NSString(string: bin).expandingTildeInPath
        if expanded.contains("/") {
            return FileManager.default.isExecutableFile(atPath: expanded) ? expanded : nil
        }
        let home = NSHomeDirectory()
        let dirs = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
        for d in dirs {
            let candidate = d + "/" + expanded
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    static func splitShellTokens(_ s: String) -> [String] {
        var result: [String] = []
        var cur = ""
        var quote: Character? = nil
        var escape = false
        for ch in s {
            if escape { cur.append(ch); escape = false; continue }
            if ch == "\\" && quote != "'" { escape = true; continue }
            if let q = quote {
                if ch == q { quote = nil } else { cur.append(ch) }
            } else if ch == "\"" || ch == "'" {
                quote = ch
            } else if ch.isWhitespace {
                if !cur.isEmpty { result.append(cur); cur = "" }
            } else {
                cur.append(ch)
            }
        }
        if !cur.isEmpty { result.append(cur) }
        return result
    }
}

/// A redirect must not carry the prompt or the API key to another server.
private final class SameOriginRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        let a = task.originalRequest?.url, b = request.url
        completionHandler(a?.scheme == b?.scheme && a?.host == b?.host && a?.port == b?.port ? request : nil)
    }
}
