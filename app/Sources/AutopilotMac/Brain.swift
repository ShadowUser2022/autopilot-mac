import AppKit
import Foundation

/// Pluggable "smarter brain" for hard multi-step goals. Local (Ollama) stays the default and never leaves this Mac.
/// A CLI brain only RETURNS TEXT (no tools, no files, no session saved); Autopilot itself does every click, after your Enter.
enum Brain {
    static let options: [(id: String, name: String)] = [("claude", "Claude (CLI subscription)"), ("agy", "Antigravity (CLI subscription)"), ("custom", "Custom (Local / API / CLI)")]
    static var current: String {
        let raw = SharedConfig.read()["brain"] as? String ?? "custom"
        return raw == "local" ? "custom" : raw
    }
    static var customSpecString: String {
        SharedConfig.read()["custom_brain_spec"] as? String ?? "ollama:\(CustomBrainSpec.defaultOllamaModel())"
    }
    static var customSpec: CustomBrainSpec { CustomBrainSpec.parse(customSpecString) }
    static var isLocalOnly: Bool { current == "custom" && customSpec.isLocalOnly }
    static var cloudName: String {
        switch current {
        case "claude": return "Claude"
        case "agy": return "Antigravity"
        default: return customSpec.shortName
        }
    }
    /// How hard the cloud brain thinks: low|medium|high|xhigh|max. Low is fast and enough for commands.
    static let efforts = ["low", "medium", "high", "xhigh", "max"]
    static var effort: String { let e = SharedConfig.read()["brain_effort"] as? String ?? "low"; return efforts.contains(e) ? e : "low" }
    static var isCloud: Bool { !isLocalOnly }

    static var agyModel: String { SharedConfig.read()["agy_model"] as? String ?? "gemini-4-hydrogen-low" }
    static var claudeModel: String { SharedConfig.read()["claude_model"] as? String ?? "haiku" }
    static let claudeModels: [(id: String, name: String)] = [
        ("haiku", "Claude Haiku (fast)"),
        ("sonnet", "Claude Sonnet (balanced)"),
        ("opus", "Claude Opus (deep)")
    ]

    private static let procLock = NSLock()
    private static var activeProcess: Process?
    private static var managedOllama: Process?

    static func registerActiveProcess(_ p: Process) {
        procLock.lock(); activeProcess = p; procLock.unlock()
    }

    static func clearActiveProcess(_ p: Process) {
        procLock.lock(); if activeProcess === p { activeProcess = nil }; procLock.unlock()
    }

    static func extractJSON(_ text: String) -> String {
        if let a = text.firstIndex(of: "{"), let b = text.lastIndex(of: "}"), a <= b {
            return String(text[a...b])
        }
        return text
    }

    static func fetchAgyModels() async -> [(id: String, name: String)] {
        guard let exe = agyPath() else { return [] }
        return await Task.detached(priority: .userInitiated) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: exe)
            p.arguments = ["models"]
            p.currentDirectoryURL = FileManager.default.temporaryDirectory
            let out = Pipe()
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return [] }
            let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: killer)
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit(); killer.cancel()
            let raw = String(data: data, encoding: .utf8) ?? ""
            var list: [(id: String, name: String)] = []
            for rawLine in raw.components(separatedBy: .newlines) {
                let line = rawLine.components(separatedBy: "\r").last?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !line.isEmpty, !line.contains("Fetching available models") else { continue }
                let parts = line.split(maxSplits: 1, omittingEmptySubsequences: true, whereSeparator: { $0.isWhitespace })
                guard let first = parts.first else { continue }
                let id = String(first)
                let name = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : id
                if !list.contains(where: { $0.id == id }) { list.append((id, name.isEmpty ? id : name)) }
            }
            return list
        }.value
    }

    static func activate(_ target: String) {
        let normalized = target == "local" ? "custom" : target
        let needsLocalOllama: Bool
        if normalized == "custom", case .ollama = customSpec.kind { needsLocalOllama = true } else { needsLocalOllama = false }

        procLock.lock()
        if let p = activeProcess, p.isRunning { p.terminate() }
        activeProcess = nil
        let ollamaProc = !needsLocalOllama ? managedOllama : nil
        if !needsLocalOllama { managedOllama = nil }
        procLock.unlock()
        if let op = ollamaProc, op.isRunning { op.terminate() }

        if !needsLocalOllama {
            // Unload local Ollama models from RAM so they don't compete with the active brain
            DispatchQueue.global(qos: .utility).async {
                let cfg = SharedConfig.read()
                for key in ["task_model", "ollama_model"] {
                    if let m = cfg[key] as? String, !m.isEmpty,
                       let url = URL(string: "http://127.0.0.1:11434/api/generate") {
                        var r = URLRequest(url: url); r.httpMethod = "POST"; r.timeoutInterval = 2
                        r.setValue("application/json", forHTTPHeaderField: "content-type")
                        r.httpBody = try? JSONSerialization.data(withJSONObject: ["model": m, "keep_alive": 0])
                        URLSession.shared.dataTask(with: r).resume()
                    }
                }
            }
            let readyMsg: String
            if normalized == "agy" {
                if let exe = agyPath() {
                    readyMsg = "Antigravity ready"
                    DispatchQueue.global(qos: .utility).async {
                        let p = Process(); p.executableURL = URL(fileURLWithPath: exe)
                        p.arguments = ["server", "start"]
                        p.standardInput = FileHandle.nullDevice
                        p.standardOutput = FileHandle.nullDevice
                        p.standardError = FileHandle.nullDevice
                        try? p.run()
                    }
                } else {
                    readyMsg = "Antigravity CLI not found"
                }
            } else if normalized == "claude" {
                readyMsg = claudePath() != nil ? "Claude ready" : "Claude CLI not found"
            } else {
                readyMsg = "\(customSpec.shortName) ready"
            }
            DispatchQueue.main.async { AgentModel.shared.status = readyMsg }
            return
        }

        DispatchQueue.main.async { AgentModel.shared.status = "Starting Ollama…" }
        DispatchQueue.global(qos: .userInitiated).async {
            func isUp() -> Bool {
                guard let url = URL(string: "http://127.0.0.1:11434/api/tags") else { return false }
                var req = URLRequest(url: url); req.timeoutInterval = 1
                let sem = DispatchSemaphore(value: 0); var ok = false
                URLSession.shared.dataTask(with: req) { _, resp, _ in
                    ok = (resp as? HTTPURLResponse)?.statusCode == 200; sem.signal()
                }.resume()
                _ = sem.wait(timeout: .now() + 1.2)
                return ok
            }
            if !isUp() {
                if let exe = ["/opt/homebrew/bin/ollama", "/usr/local/bin/ollama"].first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
                    let p = Process()
                    p.executableURL = URL(fileURLWithPath: exe)
                    p.arguments = ["serve"]
                    p.standardOutput = FileHandle.nullDevice
                    p.standardError = FileHandle.nullDevice
                    if (try? p.run()) != nil {
                        procLock.lock(); managedOllama = p; procLock.unlock()
                        for _ in 0..<20 {
                            if isUp() { break }
                            Thread.sleep(forTimeInterval: 0.2)
                        }
                    }
                } else {
                    DispatchQueue.main.async { AgentModel.shared.status = "Ollama not found" }
                    return
                }
            }
            if isUp() {
                VoiceController.shared.warmUpOllama()
                DispatchQueue.main.async { AgentModel.shared.status = "Local ready" }
            } else {
                DispatchQueue.main.async { AgentModel.shared.status = "Ollama did not start" }
            }
        }
    }

    static func shutdown() {
        procLock.lock()
        let ap = activeProcess; activeProcess = nil
        let op = managedOllama; managedOllama = nil
        procLock.unlock()
        if let ap, ap.isRunning { ap.terminate() }
        if let op, op.isRunning { op.terminate() }
    }

    static func claudePath() -> String? {
        let home = NSHomeDirectory()
        return ["\(home)/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Screenshot + question to the active brain slot.
    static func askWithImage(_ prompt: String, jpeg: Data, json: Bool, timeout: TimeInterval = 120) -> (String?, String?) {
        if current == "custom" {
            return CustomBrainProvider(spec: customSpec).askWithImage(prompt: prompt, jpeg: jpeg, json: json, timeout: timeout)
        }
        if current == "agy" {
            guard let exe = agyPath() else { return (nil, "Antigravity CLI not found.") }
            let shotDir = FileManager.default.temporaryDirectory.appendingPathComponent("autopilot-shot-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: shotDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let shotFile = shotDir.appendingPathComponent("screen.jpg")
            defer { try? FileManager.default.removeItem(at: shotDir) }
            guard (try? jpeg.write(to: shotFile)) != nil else { return (nil, "Could not prepare screenshot.") }
            let p = Process(); p.executableURL = URL(fileURLWithPath: exe)
            let m = agyModel
            let suffix = json ? "\nReply with the JSON only." : "\nReply in plain text only."
            var args = ["--mode", "plan", "--output-format", "text", "--add-dir", shotDir.path]
            args += m.isEmpty ? ["--effort", effort] : ["--model", m]
            args += ["-p", "Inspect the screenshot image file at \(shotFile.path) using view_file, then answer.\n" + prompt + suffix]
            p.arguments = args
            p.currentDirectoryURL = shotDir
            let out = Pipe(), err = Pipe()
            p.standardInput = FileHandle.nullDevice; p.standardOutput = out; p.standardError = err
            do {
                procLock.lock(); activeProcess = p; procLock.unlock()
                try p.run()
            } catch {
                procLock.lock(); if activeProcess === p { activeProcess = nil }; procLock.unlock()
                return (nil, "Could not start Antigravity CLI.")
            }
            let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
            var errData = Data()
            let errGroup = DispatchGroup(); errGroup.enter()
            DispatchQueue.global(qos: .utility).async { errData = err.fileHandleForReading.readDataToEndOfFile(); errGroup.leave() }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            errGroup.wait(); p.waitUntilExit(); killer.cancel()
            procLock.lock(); if activeProcess === p { activeProcess = nil }; procLock.unlock()
            let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if p.terminationStatus != 0 || text.isEmpty {
                let e = (String(data: errData, encoding: .utf8) ?? "") + text
                if e.lowercased().contains("auth") || e.lowercased().contains("login") { return (nil, "Antigravity CLI is signed out. Run agy login in Terminal.") }
                return (nil, "Antigravity CLI did not answer.")
            }
            if json, let a = text.firstIndex(of: "{"), let b = text.lastIndex(of: "}"), a <= b { return (String(text[a...b]), nil) }
            return (json ? text : plain(text), nil)
        }
        guard let exe = claudePath() else { return (nil, "Claude CLI not found.") }
        let msg: [String: Any] = ["type": "user", "message": ["role": "user", "content": [
            ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": jpeg.base64EncodedString()]],
            ["type": "text", "text": prompt]]]]
        guard var line = try? JSONSerialization.data(withJSONObject: msg) else { return (nil, "Could not build the request.") }
        line.append(0x0A)
        let p = Process(); p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--tools", "", "--no-session-persistence",
                       "--model", SharedConfig.read()["claude_model"] as? String ?? "haiku", "--setting-sources", ""]
        p.currentDirectoryURL = FileManager.default.temporaryDirectory
        let inp = Pipe(), out = Pipe(), err = Pipe()
        p.standardInput = inp; p.standardOutput = out; p.standardError = err
        do {
            procLock.lock(); activeProcess = p; procLock.unlock()
            try p.run()
        } catch {
            procLock.lock(); if activeProcess === p { activeProcess = nil }; procLock.unlock()
            return (nil, "Could not start Claude CLI.")
        }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        let errGroup = DispatchGroup(); errGroup.enter()
        DispatchQueue.global(qos: .utility).async { _ = err.fileHandleForReading.readDataToEndOfFile(); errGroup.leave() }
        inp.fileHandleForWriting.write(line); try? inp.fileHandleForWriting.close()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        errGroup.wait(); p.waitUntilExit(); killer.cancel()
        procLock.lock(); if activeProcess === p { activeProcess = nil }; procLock.unlock()
        var result: String?
        for l in (String(data: data, encoding: .utf8) ?? "").split(separator: "\n") {
            if let d = l.data(using: .utf8), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any], j["type"] as? String == "result" { result = j["result"] as? String }
        }
        guard var text = result?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return (nil, "Claude CLI did not answer (signed out?).") }
        if json, let a = text.firstIndex(of: "{"), let b = text.lastIndex(of: "}"), a <= b { text = String(text[a...b]) } else if !json { text = plain(text) }
        return (text, nil)
    }

    /// Safety net for chat answers: strip ``` fences, and if the model still answered with a JSON object, show its "reply"/"answer" text.
    static func plain(_ t: String) -> String {
        var x = t.replacingOccurrences(of: "```json", with: "").replacingOccurrences(of: "```", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        if x.hasPrefix("{"), let d = x.data(using: .utf8), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            for k in ["reply", "answer", "text", "message", "response"] { if let v = j[k] as? String, !v.isEmpty { x = v; break } }
        }
        return x
    }

    static func agyPath() -> String? {
        let home = NSHomeDirectory()
        return ["\(home)/.local/bin/agy", "/opt/homebrew/bin/agy", "/usr/local/bin/agy"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Returns (text, error). Blocking: call off the main thread.
    static func ask(_ prompt: String, json: Bool = true, timeout: TimeInterval = 90, effortOverride: String? = nil) -> (String?, String?) {
        if current == "custom" {
            return CustomBrainProvider(spec: customSpec).ask(prompt: prompt, json: json, timeout: timeout, effort: effortOverride)
        }
        let useAgy = current == "agy"
        guard let exe = useAgy ? agyPath() : claudePath() else { return (nil, "\(cloudName) CLI not found. Install it, or switch Brain to Custom in Settings > Models.") }
        let rawEff = effortOverride ?? effort
        let safeEff = (rawEff == "none" || !efforts.contains(rawEff)) ? "low" : rawEff
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        if useAgy {
            // plan mode = read-only; no skip-permissions flag, so it cannot change files or run commands on its own
            let suffix = json ? "\nAnswer with the JSON only. Do not use any tools." : "\nAnswer in plain text only: no JSON, no markdown code blocks. Do not use any tools."
            let m = agyModel
            var args = ["-p", prompt + suffix, "--mode", "plan", "--output-format", "text"]
            args += m.isEmpty ? ["--effort", safeEff] : ["--model", m]
            p.arguments = args
        } else {
            let model = claudeModel
            p.arguments = ["-p", prompt, "--tools", "", "--no-session-persistence", "--output-format", "text", "--model", model, "--effort", safeEff,
                           "--system-prompt", json ? "You only answer with the JSON the user asks for. No explanations." : "You are a helpful assistant. Answer in plain text only: no JSON, no code blocks, no markdown fences.", "--setting-sources", ""]
        }
        p.currentDirectoryURL = FileManager.default.temporaryDirectory      // never read a project folder
        let out = Pipe(), err = Pipe()
        p.standardInput = FileHandle.nullDevice              // otherwise the CLI waits ~3 s for stdin
        p.standardOutput = out; p.standardError = err
        do {
            procLock.lock(); activeProcess = p; procLock.unlock()
            try p.run()
        } catch {
            procLock.lock(); if activeProcess === p { activeProcess = nil }; procLock.unlock()
            return (nil, "Could not start \(cloudName) CLI.")
        }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        var errData = Data()
        let errGroup = DispatchGroup(); errGroup.enter()
        DispatchQueue.global(qos: .utility).async { errData = err.fileHandleForReading.readDataToEndOfFile(); errGroup.leave() }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        errGroup.wait(); p.waitUntilExit(); killer.cancel()
        procLock.lock(); if activeProcess === p { activeProcess = nil }; procLock.unlock()
        let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if p.terminationStatus != 0 || text.isEmpty {
            let e = (String(data: errData, encoding: .utf8) ?? "") + text
            if e.lowercased().contains("auth") || e.lowercased().contains("login") { return (nil, "\(cloudName) CLI is signed out. Run  \(useAgy ? "agy login" : "claude  (then /login)")  in Terminal, then try again.") }
            return (nil, "\(cloudName) CLI did not answer.")
        }
        // keep just the JSON object if the model wrapped it
        if json, let s = text.firstIndex(of: "{"), let e = text.lastIndex(of: "}"), s <= e { return (String(text[s...e]), nil) }
        return (json ? text : plain(text), nil)
    }

    static func testConnection() async -> (ok: Bool, message: String) {
        let t0 = Date()
        return await Task.detached(priority: .userInitiated) {
            let (reply, err) = ask("Reply with {\"ok\":true} only.", json: true, timeout: 18, effortOverride: "low")
            let dt = Date().timeIntervalSince(t0)
            if let r = reply, !r.isEmpty {
                return (true, String(format: "Connected (%@ · %.1f s)", cloudName, dt))
            }
            return (false, err ?? "No response from \(cloudName).")
        }.value
    }
}

/// One click from the menu bar: open the real CLI in Terminal (interactive), starting in ~/Projects.
enum CLILauncher {
    static let items: [(id: String, name: String, cmd: String)] = [("claude", "Claude Code CLI", "claude"), ("agy", "Antigravity CLI", "agy")]

    static func launch(_ id: String) {
        guard let it = items.first(where: { $0.id == id }) else { return }
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("autopilot-mac/launch", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("\(it.id).command")
        let script = "#!/bin/zsh\nexport PATH=\"$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\"\ncd ~/Projects\nclear\n\(it.cmd)\n"
        try? script.write(to: file, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        NSWorkspace.shared.open([file], withApplicationAt: URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app"), configuration: NSWorkspace.OpenConfiguration())
    }
}
