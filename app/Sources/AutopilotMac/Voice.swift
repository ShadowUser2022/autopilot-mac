import AVFoundation
import AppKit
import ScreenCaptureKit

/// In-memory screenshot helper (macOS 14+ ScreenCaptureKit, zero disk writes).
enum ScreenGrab {
    static func capture(maxWidth: Int? = nil, targetPID: pid_t? = nil) -> (cgImage: CGImage, jpeg: Data?, captureRect: CGRect)? {
        guard #available(macOS 14.0, *) else { return nil }
        let sem = DispatchSemaphore(value: 0)
        var result: (CGImage, Data?, CGRect)?
        let targetDisplayID = (NSScreen.active ?? NSScreen.main)?
            .deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        let lockedScope = ScopeLock.shared.current
        Task {
            defer { sem.signal() }
            guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else { return }

            if let s = lockedScope, s.mode == .window, let wid = s.windowID {
                guard let scWin = content.windows.first(where: { $0.windowID == wid }),
                      scWin.frame.width > 4, scWin.frame.height > 4 else { return }
                let cfg = SCStreamConfiguration()
                cfg.showsCursor = false
                let scale = Double((NSScreen.active ?? NSScreen.main)?.backingScaleFactor ?? 2.0)
                let rawW = max(1, Int(Double(scWin.frame.width) * (maxWidth == nil ? scale : 1.0)))
                if let mw = maxWidth, Int(scWin.frame.width) > mw {
                    cfg.width = mw
                    cfg.height = max(1, Int(Double(scWin.frame.height) * Double(mw) / Double(scWin.frame.width)))
                } else if maxWidth != nil {
                    cfg.width = max(1, Int(scWin.frame.width))
                    cfg.height = max(1, Int(scWin.frame.height))
                } else {
                    cfg.width = rawW
                    cfg.height = max(1, Int(Double(scWin.frame.height) * scale))
                }
                let filter = SCContentFilter(desktopIndependentWindow: scWin)
                guard let cg = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) else { return }
                let jpeg = maxWidth != nil ? NSBitmapImageRep(cgImage: cg).representation(using: .jpeg, properties: [.compressionFactor: 0.82]) : nil
                result = (cg, jpeg, scWin.frame)
                return
            }

            let effectiveAppPID: pid_t? = targetPID ?? lockedScope?.pid
            if let pid = effectiveAppPID,
               let scApp = content.applications.first(where: { $0.processID == pid }) {
                let appWinDisplay = content.windows.first(where: { $0.owningApplication?.processID == pid && $0.isOnScreen })
                    .flatMap { w in content.displays.first { $0.frame.intersects(w.frame) } }
                let display = appWinDisplay ?? content.displays.first { $0.displayID == targetDisplayID } ?? content.displays.first
                guard let d = display else { return }
                let cfg = SCStreamConfiguration()
                cfg.showsCursor = false
                if let mw = maxWidth, d.width > mw {
                    cfg.width = mw
                    cfg.height = max(1, Int(Double(d.height) * Double(mw) / Double(d.width)))
                } else {
                    cfg.width = d.width
                    cfg.height = d.height
                }
                let filter = SCContentFilter(display: d, including: [scApp], exceptingWindows: [])
                guard let cg = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) else { return }
                let jpeg = maxWidth != nil ? NSBitmapImageRep(cgImage: cg).representation(using: .jpeg, properties: [.compressionFactor: 0.82]) : nil
                result = (cg, jpeg, d.frame)
                return
            }

            let display = content.displays.first { $0.displayID == targetDisplayID } ?? content.displays.first
            guard let d = display else { return }
            let cfg = SCStreamConfiguration()
            cfg.showsCursor = false
            if let mw = maxWidth, d.width > mw {
                cfg.width = mw
                cfg.height = max(1, Int(Double(d.height) * Double(mw) / Double(d.width)))
            } else {
                cfg.width = d.width
                cfg.height = d.height
            }
            let filter = SCContentFilter(display: d, excludingWindows: [])
            guard let cg = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) else { return }
            let jpeg = maxWidth != nil ? NSBitmapImageRep(cgImage: cg).representation(using: .jpeg, properties: [.compressionFactor: 0.82]) : nil
            result = (cg, jpeg, d.frame)
        }
        _ = sem.wait(timeout: .now() + 5)
        return result
    }
}

/// Keeps a warm local whisper-server on 127.0.0.1:18178 so voice commands skip model cold-load.
final class WhisperServer {
    static let shared = WhisperServer()
    private let lock = NSLock()
    private var process: Process?
    private var currentModel = ""
    private var currentLang = ""
    private var ready = false          // the port of the current process has answered
    private let port = 18178
    private var exe: String { NSString(string: "~/whisper.cpp/build/bin/whisper-server").expandingTildeInPath }

    func warmUp() {
        let cfg = SharedConfig.read()
        guard (cfg["speech_engine"] as? String ?? "whisper") == "whisper" else { return }
        let model = cfg["whisper_model"] as? String ?? NSString(string: "~/whisper.cpp/models/ggml-small.bin").expandingTildeInPath
        let rawLang = (cfg["whisper_lang"] as? String ?? "auto").trimmingCharacters(in: .whitespacesAndNewlines)
        let lang = rawLang.isEmpty ? "auto" : rawLang
        DispatchQueue.global(qos: .utility).async { _ = self.ensureRunning(model: model, lang: lang) }
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        if let p = process, p.isRunning { p.terminate() }
        process = nil; currentModel = ""; currentLang = ""; ready = false
    }

    private func ensureRunning(model: String, lang: String) -> Bool {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: exe), fm.fileExists(atPath: model) else { return false }
        lock.lock()
        if let p = process, p.isRunning, currentModel == model, currentLang == lang {
            let isReady = ready
            lock.unlock()
            return isReady || waitUntilReady(p)      // another caller may still be loading it
        }
        if let p = process, p.isRunning { p.terminate() }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = ["-m", model, "-l", lang, "-nt", "-bs", "1", "-bo", "1", "-sns", "--host", "127.0.0.1", "--port", "\(port)"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch {
            process = nil; currentModel = ""; currentLang = ""; lock.unlock()
            return false
        }
        process = p; currentModel = model; currentLang = lang; ready = false
        lock.unlock()
        return waitUntilReady(p)
    }

    /// True only once 127.0.0.1:port answers; false if the process exits or nothing answers within ~10 s.
    private func waitUntilReady(_ p: Process) -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(port)/") else { return false }
        let deadline = Date().addingTimeInterval(10)
        while p.isRunning && Date() < deadline {
            var req = URLRequest(url: url); req.timeoutInterval = 0.25
            let s = DispatchSemaphore(value: 0); var up = false
            URLSession.shared.dataTask(with: req) { _, resp, _ in up = (resp != nil); s.signal() }.resume()
            _ = s.wait(timeout: .now() + 0.3)
            if up {
                lock.lock(); if process === p { ready = true }; lock.unlock()
                return true
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return false
    }

    func transcribe(wav: URL, prompt: String, model: String, lang: String) -> String? {
        guard ensureRunning(model: model, lang: lang),
              let wavData = try? Data(contentsOf: wav),
              let url = URL(string: "http://127.0.0.1:\(port)/inference") else { return nil }
        let boundary = "AutopilotBoundary-\(UUID().uuidString)"
        var body = Data()
        func addField(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        addField("response_format", "text")
        addField("temperature", "0.0")
        addField("prompt", prompt)
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"voice.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
        body.append(wavData)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 15
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = body

        let sem = DispatchSemaphore(value: 0)
        var text: String?
        URLSession.shared.dataTask(with: req) { d, resp, _ in
            if let http = resp as? HTTPURLResponse, http.statusCode == 200, let d = d {
                text = String(decoding: d, as: UTF8.self)
            }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 16)
        return text
    }
}

/// Short spoken notices (the resume countdown). Silent while the microphone is in use.
enum Speaker {
    private static let synth = AVSpeechSynthesizer()
    private static var used = false   // no speech engine is created just to stop it

    static func say(_ text: String) {
        guard !VoiceController.shared.isCapturing else { return }
        used = true
        synth.stopSpeaking(at: .immediate)
        let u = AVSpeechUtterance(string: text)
        u.voice = AVSpeechSynthesisVoice(language: "en-US")
        synth.speak(u)
    }

    static var isSpeaking: Bool { used && synth.isSpeaking }
    static func stop() { if used { synth.stopSpeaking(at: .immediate) } }
}

enum VoiceState: Equatable {
    case idle, listening, thinking
    case confirmDictation(String)
    case confirm(app: String, heard: String)
    case confirmTask(name: String, heard: String)
    case confirmPath(path: String, heard: String)
    case confirmReveal(path: String, heard: String)
    case confirmQuit(app: String, heard: String)
    case confirmURL(title: String, url: String, heard: String)
    case answer(String)
    case message(String)
    case recording(Int)
    case step(text: String, real: Bool)
    case suggest([Suggestion])
    case agentStep(String)
    case agentThinking(String)
    case countdown(text: String)
}

struct Suggestion: Equatable {
    var label: String
    var intent: String     // open_app | open_folder | select_file | run_task
    var target: String     // app name / task name
    var path: String       // resolved folder or file path ("" otherwise)
    var note: String = ""  // plan remarks: refused steps, verifier concerns
    var risk: Risk { Risk.of(intent: intent) }
}

/// Hold the talk hotkey (Option+Space) -> record -> local Whisper -> ONE proposed action -> you press Yes/No.
/// Only action for now: open an app. Nothing leaves this Mac.
extension VoiceState {
    var isSuggest: Bool { if case .suggest = self { return true }; return false }
    var isDryStep: Bool { if case .step(_, let real) = self { return !real }; return false }
}

final class VoiceController {
    static let shared = VoiceController()
    private var recorder: AVAudioRecorder?
    private var started: Date?
    private var timeout: DispatchWorkItem?
    private var agent: AgentModel { .shared }
    private var lastHeard = ""
    private var lastChatContext: ChatContext?
    private struct ChatContext { let user, assistant: String; let at: Date; let fromScreen: Bool }
    // A result that arrives after Stop, a new command or a new recording is dropped, and its model call is killed.
    private var generation = 0
    private var request = CancelToken()
    /// The token of the request this worker thread is serving.
    @TaskLocal private static var requestCancel: CancelToken?
    private var lastBrainError: String?
    private var tVoice = 0.0, tUnderstand = 0.0
    private let appCacheLock = NSLock()
    private var cachedApps: [String] = []
    private var cachedAppsAt: Date = .distantPast
    /// "1.9 s (voice 0.7, understanding 0.0)": shown in History so you can see where the time goes.
    private var timing: String { String(format: " · %.1f s (voice %.1f, understanding %.1f)", tVoice + tUnderstand, tVoice, tUnderstand) }

    private let aliases = ["файндер": "Finder", "файндир": "Finder", "финдер": "Finder", "файндері": "Finder", "файндере": "Finder",
                           "сафарі": "Safari", "сафари": "Safari", "хром": "Google Chrome", "chrome": "Google Chrome",
                           "нотатки": "Notes", "заметки": "Notes", "календар": "Calendar", "календарь": "Calendar",
                           "термінал": "Terminal", "терминал": "Terminal", "налаштування": "System Settings", "настройки": "System Settings"]

    private var interjecting = false   // this recording, or its transcription, is a word to the running task
    private var pendingDictationForTask = false
    /// The microphone is on, or what was said to a running task is still being recognised.
    var isCapturing: Bool { recorder != nil || interjecting }
    private var transcribing = false
    /// The user is saying a command (not answering a question on screen): recording it, or still recognising it.
    var isTalking: Bool { interjecting || ((recorder != nil || transcribing) && pending == nil) }
    /// A task is starting mid-sentence: the words go to it, and it waits until they are recognised.
    func claimForTask() { if isTalking { interjecting = true } }

    private func newRequest() {
        interjecting = false
        pendingDictationForTask = false
        transcribing = false
        generation += 1
        request.cancel()
        request = CancelToken()
    }

    /// Runs `work` off the main thread; `done` runs on main only if the request is still the current one.
    private func background<T>(_ work: @escaping () -> T, then done: @escaping (T) -> Void) {
        let gen = generation, token = request
        DispatchQueue.global(qos: .userInitiated).async {
            let result = VoiceController.$requestCancel.withValue(token) { work() }
            DispatchQueue.main.async { if gen == self.generation { done(result) } }
        }
    }

    /// The last exchange, for follow-ups. An answer read off the screen goes to a cloud brain only if screenshots may go there too.
    private func recentContext(forCloud: Bool) -> ChatContext? {
        guard let c = lastChatContext, Date().timeIntervalSince(c.at) < 90 else { return nil }
        if forCloud && c.fromScreen && !agent.screenToCloud { return nil }
        return c
    }

    /// At launch: warm local whisper-server (and Ollama only when Brain == custom + local Ollama).
    func warmUp() {
        // recordings left behind by a crash or an earlier version
        let tmp = FileManager.default.temporaryDirectory
        for f in (try? FileManager.default.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil)) ?? []
        where f.lastPathComponent.hasPrefix("autopilot-voice") && f.pathExtension == "wav" { try? FileManager.default.removeItem(at: f) }
        WhisperServer.shared.warmUp()
        if Brain.isLocalOnly, case .ollama = Brain.customSpec.kind { warmUpOllama() }
    }

    func warmUpOllama() {
        DispatchQueue.global(qos: .utility).async {
            let model = SharedConfig.read()["task_model"] as? String ?? "llama3.1:8b-instruct-q8_0"
            guard let url = URL(string: "http://127.0.0.1:11434/api/generate") else { return }
            var r = URLRequest(url: url); r.httpMethod = "POST"; r.timeoutInterval = 120
            r.setValue("application/json", forHTTPHeaderField: "content-type")
            r.httpBody = try? JSONSerialization.data(withJSONObject: ["model": model, "keep_alive": "30m"])
            URLSession.shared.dataTask(with: r).resume()
        }
    }

    // MARK: hotkey: hold-to-talk or tap-to-talk (auto-stop when you stop speaking)
    private var meterTimer: Timer?
    private var dialogueRecording = false
    private var wasQuestion = false

    func talkDown() { startListening(auto: false) }                       // hold mode: key down

    /// Top bar mic button: starts dictation, stops if recording, or re-dictates if waiting for confirmation.
    func toggleDictationFromBar() {
        if agent.stopped { return say("Stopped. Press Resume first.") }
        if case .confirmDictation = agent.voice {
            timeout?.cancel()
            pendingDictationForTask = false
            agent.voice = .idle
            startListening(auto: true)
            return
        }
        if recorder != nil { talkUp() } else { startListening(auto: true) }
    }

    func confirmDictation() {
        guard case .confirmDictation(let text) = agent.voice, !agent.stopped else { return }
        timeout?.cancel()
        let forTask = pendingDictationForTask
        pendingDictationForTask = false
        agent.voice = .thinking
        handle(text, forTask: forTask, preconfirmed: true)
    }

    func cancelDictation() {
        guard case .confirmDictation(let text) = agent.voice else { return }
        timeout?.cancel()
        let forTask = pendingDictationForTask
        pendingDictationForTask = false
        Journal.shared.log(heard: text, action: "dictation", result: "declined")
        agent.voice = .idle
        if forTask || AgentLoop.shared.isPaused {
            AgentLoop.shared.interjectionEnded("Cancelled")
        }
    }

    /// Tap mode: one tap starts, the next tap (or 1.2 s of silence after you spoke) sends.
    func talkToggle() {
        if recorder != nil { talkUp() } else { startListening(auto: true) }
    }

    private func authorizedMic(silent: Bool) -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined:
            if !silent { AVCaptureDevice.requestAccess(for: .audio) { ok in DispatchQueue.main.async { self.say(ok ? "Microphone allowed. Press the talk key again." : "Microphone not allowed.") } } }
            return false
        default:
            if !silent { say("Microphone blocked: System Settings > Privacy > Microphone", seconds: 6) }
            return false
        }
    }

    private func makeRecorder() -> AVAudioRecorder? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("autopilot-voice-\(UUID().uuidString).wav")
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1,
                                       AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false]
        guard let r = try? AVAudioRecorder(url: url, settings: settings) else { return nil }
        r.isMeteringEnabled = true
        guard r.record() else { try? FileManager.default.removeItem(at: url); return nil }
        started = Date()
        return r
    }

    /// Stops the current recording, if any, and deletes its file. A file already handed to transcription is left alone.
    func discardRecording() {
        guard let r = recorder else { return }
        r.stop()
        try? FileManager.default.removeItem(at: r.url)
        recorder = nil
    }

    private func startListening(auto: Bool) {
        if agent.stopped { return say("Stopped. Press Resume first.") }
        Speaker.stop()                                  // our own speech is never recorded
        let toTask = AgentLoop.shared.holdForUser()     // a running task pauses before anything else
        guard authorizedMic(silent: true) else {
            if toTask { AgentLoop.shared.interjectionEnded() }
            _ = authorizedMic(silent: false)
            return
        }
        // A question is on screen (open X? / suggestions / dry-run step): this recording is the spoken ANSWER.
        // Real clicks are excluded: those need the keyboard.
        var realStep = false
        if case .step(_, let real) = agent.voice { realStep = real }
        cancelCountdown()
        endDialogue()
        newRequest()                       // after cancelCountdown: its "answer without looking" must not come back
        if !toTask, !realStep, agent.voice.isConfirm || agent.voice.isSuggest || agent.voice.isDryStep { pending = agent.voice } else { pending = nil }
        cancelPending()
        guard let r = makeRecorder() else {
            if toTask { AgentLoop.shared.interjectionEnded() }
            return say("Could not start the microphone.")
        }
        recorder = r
        interjecting = toTask
        agent.voice = .listening
        if auto { startMeter(maxWait: 6) }
    }

    func talkUp() {
        // Whatever is on screen by now, a running recorder is stopped and what it heard is used.
        guard let r = recorder else { return }
        let url = r.url
        meterTimer?.invalidate(); meterTimer = nil
        let wasDialogue = dialogueRecording
        let isAnswer = (pending != nil)
        dialogueRecording = false; agent.dialogue = false
        let minDur = isAnswer ? 0.25 : 0.45
        if Date().timeIntervalSince(started ?? Date()) < minDur {
            discardRecording()
            if wasDialogue { pending = nil; return }
            if interjecting { return endInterjection("Too short") }
            return say("Too short. Speak, then pause.")
        }
        r.stop(); recorder = nil
        transcribing = true
        agent.voice = .thinking
        background({ () -> (String?, Double) in
            defer { try? FileManager.default.removeItem(at: url) }
            let t0 = Date()
            let text = self.transcribe(url, isAnswer: isAnswer)
            return (text, Date().timeIntervalSince(t0))
        }) { text, seconds in
            self.transcribing = false
            self.tVoice = seconds
            if self.pending != nil { return self.handleAnswer(text) }
            let forTask = self.interjecting || AgentLoop.shared.isActive
            guard let raw = text?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
                if forTask { return self.endInterjection("Did not catch that") }
                return self.say("Did not catch that (is Whisper installed?).")
            }
            let cleaned = Lexicon.shared.apply(raw)
            self.pendingDictationForTask = forTask
            self.interjecting = false
            self.timeout?.cancel()
            self.agent.voice = .confirmDictation(cleaned)
            let w = DispatchWorkItem { [weak self] in
                if case .confirmDictation(let t) = self?.agent.voice, t == cleaned {
                    self?.cancelDictation()
                }
            }
            self.timeout = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 30, execute: w)
        }
    }

    /// Nothing usable was said to the running task.
    private func endInterjection(_ note: String) {
        interjecting = false
        agent.voice = .idle
        AgentLoop.shared.interjectionEnded(note)
    }

    /// Esc while listening or thinking.
    func cancelListening() {
        cancelAll()
        AgentLoop.shared.interjectionEnded()
    }

    /// Watches the microphone level: stops by itself ~1.2 s after you finished speaking.
    private func startMeter(maxWait: Double) {
        meterTimer?.invalidate()
        let start = Date()
        var ambient: [Float] = [], speaking = false, lastLoud = Date()
        let t = Timer(timeInterval: 0.08, repeats: true) { [weak self] timer in
            guard let self = self, let r = self.recorder else { return timer.invalidate() }
            r.updateMeters()
            let db = r.averagePower(forChannel: 0), peak = r.peakPower(forChannel: 0), el = Date().timeIntervalSince(start)
            if self.dialogueRecording { self.agent.dialogueFraction = max(0, 1 - el / maxWait) }
            if el < 0.15 { ambient.append(db); return }                                   // measure room noise quickly
            let amb = min(-35, ambient.isEmpty ? -60 : ambient.reduce(0, +) / Float(ambient.count))
            if db > max(-50, amb + 7) || peak > max(-35, amb + 14) { speaking = true; lastLoud = Date() }          // a quiet or crisp "yes" still counts
            let pause = self.dialogueRecording ? 0.65 : Theme.pauses[min(max(self.agent.pauseIndex, 0), Theme.pauses.count - 1)].seconds
            if speaking && Date().timeIntervalSince(lastLoud) > pause || el > 25 { timer.invalidate(); self.talkUp() }
            else if !speaking && el > maxWait { timer.invalidate(); self.noSpeech() }
        }
        RunLoop.main.add(t, forMode: .common); meterTimer = t
    }

    private func noSpeech() {
        let wasDialogue = dialogueRecording
        discardRecording(); dialogueRecording = false; agent.dialogue = false
        if wasDialogue { pending = nil }
        else if interjecting { endInterjection("Did not hear anything") }
        else { say("Did not hear anything.", seconds: 2) }
    }

    // MARK: dialogue window: after a question appears, listen ~10 s for "yes / no / 1-2-3" without any key
    func voiceChanged(_ v: VoiceState) {
        let isQ = v.isConfirm || v.isSuggest || v.isDryStep
        if !isQ && v != .listening && v != .thinking && !agent.questionHint.isEmpty { agent.questionHint = "" }
        if isQ && !wasQuestion && unclearReplies < Self.maxUnclearReplies && agent.tapMode && agent.dialogueWindow && agent.inputMode != 2 && !agent.stopped {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.startDialogue() }
        }
        if !isQ && dialogueRecording { endDialogue() }
        wasQuestion = isQ
    }

    private func startDialogue() {
        let v = agent.voice
        guard agent.inputMode != 2, v.isConfirm || v.isSuggest || v.isDryStep, recorder == nil, !agent.stopped, authorizedMic(silent: true) else { return }
        pending = v
        guard let r = makeRecorder() else { pending = nil; return }
        recorder = r; dialogueRecording = true; agent.dialogue = true; agent.dialogueFraction = 1
        startMeter(maxWait: 10)
    }

    func endDialogue() {
        guard dialogueRecording else { return }
        meterTimer?.invalidate(); meterTimer = nil
        discardRecording()
        dialogueRecording = false; agent.dialogue = false; pending = nil
    }

    // MARK: spoken yes / no / 1-2-3 (safe: strict phrases + 3 s countdown you can cancel)
    private var pending: VoiceState?
    private var countdownTimer: Timer?
    private var countdownAction: (() -> Void)?
    private var countdownCancel: (() -> Void)?

    enum SpokenReply: Equatable { case yes, no, unclear }
    private static let refusalWords: Set<String> = ["no", "nope", "nah", "not", "cancel", "stop", "wait", "dont", "never", "нет", "не", "ні", "отмена", "отмени", "стоп", "подожди", "скасувати", "скасуй", "відміна", "зачекай"]
    // longest first: "please do it" before "please do", and that before the filler "please"
    private static let yesPhrases: [[String]] = ["all right", "go ahead", "do it", "please do it", "please do", "yes", "yeah", "yep", "yup", "yea", "ya", "ok", "okay", "sure", "alright", "confirm", "go", "да", "ага", "давай", "так", "добре", "ок", "окей", "угу", "делай", "роби"].map { $0.components(separatedBy: " ") }
    private static let fillerPhrases: [[String]] = ["будь ласка", "please", "пожалуйста"].map { $0.components(separatedBy: " ") }

    static func spokenWords(_ text: String) -> [String] {
        text.lowercased().replacingOccurrences(of: "['’]", with: "", options: .regularExpression)
            .replacingOccurrences(of: "[^\\p{L}\\p{N} ]", with: " ", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace).map(String.init)
    }

    /// Yes only when every word is affirmative or a filler; a refusal anywhere wins: "okay, cancel" starts nothing.
    static func spokenReply(_ words: [String]) -> SpokenReply {
        if words.contains(where: refusalWords.contains) { return .no }
        var rest = words[...], affirmed = false
        while !rest.isEmpty {
            if let p = yesPhrases.first(where: { rest.starts(with: $0) }) { affirmed = true; rest = rest.dropFirst(p.count) }
            else if let f = fillerPhrases.first(where: { rest.starts(with: $0) }) { rest = rest.dropFirst(f.count) }
            else { return .unclear }
        }
        return affirmed ? .yes : .unclear
    }

    /// A word to a running task that only means "stop": "Stop.", "stop it please".
    static func isStopCommand(_ text: String) -> Bool {
        let stop: Set<String> = ["stop", "cancel", "halt", "abort", "стоп", "стой", "остановись", "отмена", "отмени", "зупини", "зупинись", "стій"]
        // words that may surround it without asking for anything else: "No, stop", "OK stop the task", "stop, wait"
        let extra: Set<String> = ["it", "that", "this", "the", "task", "everything", "all", "now", "please", "just", "no", "yes", "ok", "okay", "wait",
                                  "пожалуйста", "будь", "ласка", "нет", "не", "ні", "да", "так", "ок", "окей", "подожди", "зачекай",
                                  "задачу", "задание", "завдання", "всё", "все", "это", "це"]
        let words = spokenWords(text)
        return words.contains(where: stop.contains) && words.allSatisfy { stop.contains($0) || extra.contains($0) }
    }

    static func isContinueCommand(_ text: String) -> Bool {
        ["continue", "resume", "go on", "продолжай", "продовжуй"].contains(spokenWords(text).filter { $0 != "please" }.joined(separator: " "))
    }

    private static let maxUnclearReplies = 2
    private var unclearReplies = 0

    /// Says why nothing happened under the question, which stays up together with its ⏎ and Esc keys.
    private func reask(_ q: VoiceState, _ message: String) {
        pending = nil
        agent.voice = q
        agent.questionHint = message
    }

    /// A new question starts with a clean count: replies to the previous one do not carry over.
    func newQuestion() {
        unclearReplies = 0
        agent.questionHint = ""
    }

    private func handleAnswer(_ text: String?) {
        guard agent.voice == .thinking, let q = pending else { return }
        let words = Self.spokenWords(text ?? "")
        let reply = Self.spokenReply(words)
        if reply == .no { pending = nil; unclearReplies = 0; return agent.voice = .idle }
        // After two unclear replies only the keyboard answers.
        if unclearReplies >= Self.maxUnclearReplies { return reask(q, "Press Enter for yes, Esc for no.") }
        if reply == .yes {
            unclearReplies = 0
            if case .confirmTask = q { return reask(q, "Running a task needs the keyboard: press Enter.") }
            pending = nil; agent.voice = q
            switch q {
            case .suggest(let items):
                if agent.planGoal != nil { return startCountdown("Approve the whole plan", then: { [weak self] in self?.approveAll(viaVoice: true) }) }
                guard let f = items.first, f.risk.allowsVoice else { return reask(q, "That needs the keyboard: press 1.") }
                return startCountdown(f.label) { [weak self] in self?.choose(0, viaVoice: true) }
            case .step: return startCountdown("Next step") { TaskRunner.shared.confirmStep() }
            default: return startCountdown(describe(q)) { [weak self] in self?.confirmYes() }
            }
        }
        let numbers: [String: Int] = ["1": 0, "one": 0, "1st": 0, "first": 0, "один": 0, "перший": 0, "первый": 0, "2": 1, "two": 1, "2nd": 1, "second": 1, "два": 1, "другий": 1, "второй": 1,
                                      "3": 2, "three": 2, "3rd": 2, "third": 2, "три": 2, "третій": 2, "третий": 2]
        let phrase = words.filter { !["please", "пожалуйста"].contains($0) }.joined(separator: " ")
        if let n = numbers[phrase], case .suggest(let items) = q, items.indices.contains(n) {
            unclearReplies = 0
            pending = nil; agent.voice = q
            guard items[n].risk.allowsVoice else { return reask(q, "“\(items[n].label)” needs the keyboard\(items[n].risk == .risky ? " and Touch ID" : ""): press \(n + 1).") }
            return startCountdown(items[n].label) { [weak self] in self?.choose(n, viaVoice: true) }
        }
        // not clearly a yes or a no: nothing runs
        unclearReplies += 1
        reask(q, unclearReplies < Self.maxUnclearReplies ? "Yes or no?" : "Press Enter for yes, Esc for no.")
    }

    private func describe(_ q: VoiceState) -> String {
        switch q {
        case .confirm(let app, _): return "Opening \(app)"
        case .confirmTask(let n, _): return "Running “\(n)”"
        case .confirmPath(let p, _): return "Opening “\((p as NSString).lastPathComponent)”"
        case .confirmReveal(let p, _): return "Selecting “\((p as NSString).lastPathComponent)”"
        case .confirmQuit(let a, _): return "Quitting \(a)"
        case .confirmURL(let t, _, _): return "Opening \(t)"
        default: return "Starting"
        }
    }

    /// Shows a 3-second shrinking bar. Esc cancels, Enter does it now; Stop cancels too.
    private func startCountdown(_ text: String, onCancel: (() -> Void)? = nil, then action: @escaping () -> Void) {
        let restore = agent.voice
        countdownCancel = onCancel.map { c in { [weak self] in self?.agent.voice = restore; c() } }
        countdownAction = { [weak self] in self?.agent.voice = restore; action() }
        agent.countdown = 1
        agent.voice = .countdown(text: text)
        let t0 = Date()
        let t = Timer(timeInterval: 0.05, repeats: true) { [weak self] timer in
            guard let self = self else { return timer.invalidate() }
            let left = 1 - Date().timeIntervalSince(t0) / 3.0
            if left <= 0 { self.countdownNow() } else { self.agent.countdown = left }
        }
        RunLoop.main.add(t, forMode: .common); countdownTimer = t
    }

    func countdownNow() {
        countdownTimer?.invalidate(); countdownTimer = nil
        let a = countdownAction; countdownAction = nil; countdownCancel = nil; a?()
    }

    func cancelCountdown() {
        guard countdownTimer != nil else { return }
        countdownTimer?.invalidate(); countdownTimer = nil; countdownAction = nil
        if let c = countdownCancel { countdownCancel = nil; c() } else { agent.voice = .idle }
    }

    // MARK: whisper
    private func transcribe(_ wav: URL, isAnswer: Bool = false) -> String? {
        let cfg = SharedConfig.read()
        let rawLang = (cfg["whisper_lang"] as? String ?? "auto").trimmingCharacters(in: .whitespacesAndNewlines)
        let lang = rawLang.isEmpty ? "auto" : rawLang
        if (cfg["speech_engine"] as? String) == "apple" {
            let hints = isAnswer
                ? ["yes", "yeah", "ok", "okay", "sure", "no", "nope", "cancel", "stop", "one", "two", "three"]
                : ["Finder", "Safari", "Notes", "After Effects", "Final Cut Pro", "Downloads", "Desktop", "Documents", "Autopilot", "open", "quit", "hide", "select"]
                + Lexicon.shared.promptWords.components(separatedBy: ", ").filter { !$0.isEmpty }
            if let t = AppleSpeech.transcribe(wav, lang: lang, hints: hints), !t.isEmpty { return t }
            // not available on-device / not allowed / nothing heard: fall through to Whisper
        }
        let model = cfg["whisper_model"] as? String ?? NSString(string: "~/whisper.cpp/models/ggml-small.bin").expandingTildeInPath
        let promptText = isAnswer
            ? "Yes, yeah, yep, ok, okay, sure, no, nope, cancel, stop, one, two, three."
            : "Open, quit, select, go to, folder, file, Finder, After Effects, Downloads, Desktop, Documents." + (Lexicon.shared.promptWords.isEmpty ? "" : " " + Lexicon.shared.promptWords + ".")
        if let fastText = WhisperServer.shared.transcribe(wav: wav, prompt: promptText, model: model, lang: lang) {
            let cleaned = fastText.replacingOccurrences(of: "[\\[\\(][^\\]\\)]*[\\]\\)]", with: " ", options: .regularExpression)
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if !cleaned.isEmpty { return cleaned }
        }
        let cli = NSString(string: "~/whisper.cpp/build/bin/whisper-cli").expandingTildeInPath
        guard FileManager.default.fileExists(atPath: cli), FileManager.default.fileExists(atPath: model) else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: cli)
        // greedy decoding + short audio context: about twice as fast, same result for short commands
        let secs = Double(((try? FileManager.default.attributesOfItem(atPath: wav.path))?[.size] as? Int ?? 0) - 44) / 32000
        var fast = ["-bs", "1", "-bo", "1"]
        if secs > 0 && secs <= 8 { fast += ["-ac", "512"] }          // 512 ≈ 10 s of audio; longer clips keep full context
        p.arguments = ["-m", model, "-f", wav.path, "-l", lang, "-nt", "-np"] + fast + [
                       "--prompt", promptText]
        // deadline grows with the clip: a long recording on a large model on the CPU is legitimately slow
        guard let res = try? ProcessRunner.run(p, timeout: max(60, 4 * secs), cancel: Self.requestCancel), !res.timedOut else { return nil }
        // Whisper writes [MUSIC], (silence), [BLANK_AUDIO]... for noise: that is not speech
        let raw = String(decoding: res.stdout, as: UTF8.self).replacingOccurrences(of: "[\\[\\(][^\\]\\)]*[\\]\\)]", with: " ", options: .regularExpression)
        return raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    // MARK: understand + confirm
    private func parse(_ text: String) -> String? {
        let t = text.lowercased().replacingOccurrences(of: "[.,!?«»\"']", with: " ", options: .regularExpression)
        let verbs = "(?:open|launch|start|go to|show me|show|відкрий|відкрити|запусти|покажи|перейди до|перейди в|перейди|открой|открыть|перейти в)"
        let pattern = verbs + "\\s+(?:the\\s+|app\\s+|програму\\s+|приложение\\s+)?(.+)$"
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)),
              let r = Range(m.range(at: 1), in: t) else { return nil }
        let name = t[r].trimmingCharacters(in: .whitespaces)
        return aliases[name] ?? name.capitalized
    }

    /// "select <file>", "find …", "виділи …": returns the spoken name.
    private func parseSelect(_ text: String) -> String? {
        let t = text.lowercased().replacingOccurrences(of: "[,!?«»\"']", with: " ", options: .regularExpression)
        let verbs = "(?:select|selekt|celect|choose|highlight|reveal|find|виділи|вибери|обери|знайди|выбери|выдели|найди)"
        guard let re = try? NSRegularExpression(pattern: "^\\s*" + verbs + "\\s+(?:the\\s+|file\\s+|файл\\s+)?(.+)$"),
              let m = re.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)),
              let r = Range(m.range(at: 1), in: t) else { return nil }
        return t[r].trimmingCharacters(in: .whitespaces)
    }

    /// Fuzzy file search (Spotlight): every word of 3+ letters must appear in the file name.
    private func findFile(_ spoken: String) -> String? {
        let home = NSHomeDirectory()
        let stop: Set<String> = ["the", "file", "файл", "and", "для"]
        let tokens = spoken.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count >= 3 && !stop.contains($0) }
        guard !tokens.isEmpty else { return nil }
        let q = "kMDItemKind != 'Folder' && " + tokens.map { "kMDItemFSName == '*\($0.replacingOccurrences(of: "'", with: ""))*'cd" }.joined(separator: " && ")
        var args = ["-onlyin", home]
        for v in (try? FileManager.default.contentsOfDirectory(atPath: "/Volumes")) ?? [] where v != "Macintosh HD" { args += ["-onlyin", "/Volumes/" + v] }
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind"); p.arguments = args + [q]
        guard let data = (try? ProcessRunner.run(p, timeout: 5))?.stdout else { return nil }
        let hits = String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
            .filter { !$0.contains("/Library/") && !$0.contains("/.") && !$0.contains("node_modules") }
        let key = spoken.count
        func mtime(_ path: String) -> Date { ((try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date) ?? .distantPast }
        // closest name length first, then most recently changed
        return hits.prefix(60).sorted {
            let a = abs(($0 as NSString).lastPathComponent.count - key), b = abs(($1 as NSString).lastPathComponent.count - key)
            return a != b ? a < b : mtime($0) > mtime($1)
        }.first
    }

    /// Finds an installed app by a spoken name: "final cut pro" -> "Final Cut Pro Creator Studio", "fcp", "ae"...
    private func resolveApp(_ spoken: String) -> String? {
        func norm(_ x: String) -> String { x.lowercased().filter { $0.isLetter || $0.isNumber } }
        let short: [String: String] = ["fcp": "final cut", "ae": "after effects", "pr": "premiere", "ps": "photoshop", "ai": "illustrator", "dr": "davinci",
                                  "settings": "system settings", "system preferences": "system settings", "preferences": "system settings",
                                  "налаштування": "system settings", "настройки": "system settings", "системні налаштування": "system settings", "системные настройки": "system settings"]
        let q = norm(short[spoken.lowercased().trimmingCharacters(in: .whitespaces)] ?? spoken)
        guard q.count >= 2 else { return nil }
        appCacheLock.lock()
        let now = Date()
        if cachedApps.isEmpty || now.timeIntervalSince(cachedAppsAt) > 30 {
            let fm = FileManager.default, home = NSHomeDirectory()
            var list: [String] = []
            for dir in ["/Applications", "/System/Applications", "/Applications/Utilities", "/System/Applications/Utilities", home + "/Applications"] {
                let entries = (try? fm.contentsOfDirectory(atPath: dir)) ?? []
                for n in entries {
                    if n.hasSuffix(".app") {
                        list.append(String(n.dropLast(4)))
                    } else if (dir == "/Applications" || dir == home + "/Applications") && !n.hasPrefix(".") {
                        for sub in (try? fm.contentsOfDirectory(atPath: dir + "/" + n)) ?? [] where sub.hasSuffix(".app") {
                            list.append(String(sub.dropLast(4)))
                        }
                    }
                }
            }
            list.append("Finder")                                   // lives in CoreServices, which also holds system helpers that must never match
            cachedApps = list
            cachedAppsAt = now
        }
        let names = cachedApps
        appCacheLock.unlock()
        if let e = names.first(where: { norm($0) == q }) { return e }
        if let e = names.filter({ norm($0).hasPrefix(q) }).min(by: { $0.count < $1.count }) { return e }
        if let e = names.filter({ norm($0).contains(q) }).min(by: { $0.count < $1.count }) { return e }
        return nil
    }
    private func appExists(_ name: String) -> Bool { resolveApp(name) != nil }

    enum Outcome { case state(VoiceState), say(String, Double), answer(String, fromScreen: Bool = false, box: CGRect? = nil), suggest([Suggestion], plan: String? = nil), maybeScreen(String), agent(String), action(String, () -> Void) }

    func replyFromCard() {
        guard !agent.stopped else { return }
        timeout?.cancel()
        agent.voice = .idle
        if agent.inputMode == 2 {
            TextBar.shared.toggle()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                guard let self = self else { return }
                self.agent.tapMode ? self.talkToggle() : self.startListening(auto: true)
            }
        }
    }

    private func sanitizeWebURL(target: String, rawURL: String) -> URL? {
        let candidate = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !candidate.isEmpty, let u = URL(string: candidate),
           let scheme = u.scheme?.lowercased(), (scheme == "https" || scheme == "http"), u.host != nil {
            return u
        }
        let t = (candidate.isEmpty ? target : candidate).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        if !t.contains(" ") && t.contains("."), let u = URL(string: "https://" + t), u.host != nil {
            return u
        }
        var comps = URLComponents(string: "https://www.google.com/search")
        comps?.queryItems = [URLQueryItem(name: "q", value: t)]
        return comps?.url
    }

    /// Text typed in the command box goes through exactly the same understanding path as speech.
    func submitText(_ text: String) {
        guard !agent.stopped else { return }
        cancelAll()
        agent.voice = .thinking
        handle(text)
    }

    private func handle(_ text: String?, forTask: Bool = false, preconfirmed: Bool = false) {
        guard agent.voice == .thinking else { return }             // cancelled by Stop meanwhile
        guard var text = text, !text.isEmpty else { return say("Did not catch that (is Whisper installed?).") }
        text = Lexicon.shared.apply(text)                          // your own corrections
        lastHeard = text
        agent.shot = nil
        unclearReplies = 0

        // Live SkyDive steering if an agent loop is currently active
        if forTask || AgentLoop.shared.isActive {
            if Self.isStopCommand(text) {
                agent.stop()
                return
            }
            if Self.isContinueCommand(text) {
                AgentLoop.shared.confirmByVoice()
                return
            }
            AgentLoop.shared.steer(text)
            return
        }

        background({ () -> (Outcome, Double) in
            let t0 = Date()
            let out = self.resolve(text)
            return (out, Date().timeIntervalSince(t0))
        }) { out, seconds in self.tUnderstand = seconds; self.deliver(out, text, preconfirmed: preconfirmed) }
    }

    private func deliver(_ out: Outcome, _ text: String, preconfirmed: Bool = false) {
        guard agent.voice == .thinking else { return }
        switch out {
        case .state(let s):
            if preconfirmed && s.isConfirm {
                if case .confirmTask = s {
                    ask(s)
                } else {
                    agent.voice = s
                    confirmYes()
                }
            } else {
                ask(s)
            }
        case .say(let m, let t): Journal.shared.log(heard: text, action: "no action", target: m, result: "not understood"); say(m, seconds: t)
        case .answer(let a, let fromScreen, let box): Journal.shared.log(heard: text, action: "answer", result: "done" + timing); showAnswer(a, fromScreen: fromScreen, box: box)
        case .suggest(let items, let plan): Journal.shared.log(heard: text, action: "suggestions", target: items.map { $0.label }.joined(separator: " | "), result: "shown"); showSuggestions(items, plan: plan)
        case .action(let label, let run): Journal.shared.log(heard: text, action: label, result: "done"); run()
        case .agent(let g): Journal.shared.log(heard: text, action: "do on screen", target: g, result: "started"); AgentLoop.shared.start(goal: g)
        case .maybeScreen(let q):
            // The model is not sure whether it needs to look. Screenshot is read-only and stays in memory,
            // so: ask, and if you do not answer in 3 s, take it. Esc = answer without looking.
            startCountdown("Look at the screen to answer?  (Esc = answer without it)", onCancel: { [weak self] in self?.runAsync(text) { $0.chatAnswer(q) } }) { [weak self] in
                self?.runAsync(text) { $0.askScreen(q) }
            }
        }
    }

    /// Back to "thinking", compute off the main thread, deliver the result.
    private func runAsync(_ text: String, _ work: @escaping (VoiceController) -> Outcome) {
        agent.voice = .thinking
        background({ work(self) }) { self.deliver($0, text) }
    }

    /// 1) simple commands by rules (instant)  2) anything else: local model understands the sentence.
    private func resolve(_ text: String) -> Outcome {
        if let o = ruleResolve(text) {
            // rule could not find the app (misheard name) and the screenshot mode is ON: let Claude look at the screen instead of giving up
            if case .say(let m, _) = o, m.hasPrefix("No app called"), agent.screenToCloud {} else { return o }
        }
        let tasks = TaskRunner.list()
        guard let r = route(text, tasks) else {
            if Brain.isCloud {
                return .say(lastBrainError ?? "\(Brain.cloudName) did not answer.", 6)
            }
            return .say("Smart mode is off (is Ollama running?). I can still: open <app>, quit <app>, select <file>.", 6)
        }
        let target = r.target, heard = text
        switch r.intent {
        case "quit_app": return quitTarget(target)
        case "hide_app": return hideTarget(target)
        case "window": if let k = WindowActions.Kind(rawValue: target.lowercased()) { return windowTarget(k, r.question.lowercased()) } else { return chatAnswer(text) }
        case "open_app", "open_folder":
            if let o = openTarget(target, heard) { return o }
            if r.question.lowercased().hasPrefix("http"), let u = sanitizeWebURL(target: target, rawURL: r.question) {
                return .state(.confirmURL(title: target.isEmpty ? "website" : target, url: u.absoluteString, heard: heard))
            }
            return .say("No app, folder or file called \"\(target)\".", 4)
        case "open_url":
            if let s = ScopeLock.shared.current, !ScopeLock.shared.isLockedToBrowser(s) {
                return .say("Blocked: locked to \(s.shortTitle) (not a browser).", 4)
            }
            let title = target.isEmpty ? "website" : target
            guard let url = sanitizeWebURL(target: title, rawURL: r.question) else { return .say("Could not build URL for \"\(title)\".", 4) }
            return .state(.confirmURL(title: title, url: url.absoluteString, heard: heard))
        case "clarify":
            let title = target.isEmpty ? text : target
            var opts: [Suggestion] = []
            if let app = resolveApp(title) {
                if ScopeLock.shared.matchesLockedApp(app) {
                    opts.append(Suggestion(label: "Open \(app)", intent: "open_app", target: app, path: ""))
                }
            } else if let url = sanitizeWebURL(target: title, rawURL: r.question) {
                if ScopeLock.shared.current == nil || ScopeLock.shared.isLockedToBrowser() {
                    opts.append(Suggestion(label: "Open \(title) in browser", intent: "open_url", target: title, path: url.absoluteString))
                }
            }
            opts.append(Suggestion(label: "Explain \(title)", intent: "ask_topic", target: title, path: ""))
            return .suggest(opts)
        case "select_file":
            if let s = ScopeLock.shared.current, s.bundleID != "com.apple.finder" {
                return .say("Blocked: Autopilot is locked to \(s.shortTitle).", 4)
            }
            if let f = findFile(target) { return .state(.confirmReveal(path: f, heard: heard)) }
            return .say("No file found for \"\(target)\".", 4)
        case "run_task":
            if let t = tasks.first(where: { $0.caseInsensitiveCompare(target) == .orderedSame }) { return .state(.confirmTask(name: t, heard: heard)) }
            return .say("No saved task called \"\(target)\".", 4)
        case "ask_screen":
            // only a real question about the screen goes to the screenshot path; anything general is answered by the text model
            let t = text.lowercased()
            let about = ["screen", "экран", "екран", "see ", "look", "видиш", "видишь", "бачиш", "window", "окно", "вікно", "what is open", "read this"].contains { t.contains($0) }
            return about ? askScreen(r.question.isEmpty ? text : r.question) : chatAnswer(text)
        case "suggest": return suggestScreen(tasks)
        case "do_ui": return .agent(text)
        case "other_action":
            // never a bare "I can't": offer what can be done instead (keys 1 / 2, Enter = first)
            return .suggest([Suggestion(label: "Try it by clicking, step by step", intent: "do_ui", target: text, path: ""),
                             Suggestion(label: "Show me how to do it myself", intent: "howto", target: text, path: "")])
        case "maybe_screen": return .maybeScreen(r.question.isEmpty ? text : r.question)
        case "plan": return planGoal(text, tasks)
        case "trash_file":
            if let f = findFile(target), isSafeTrashTarget(f) {
                let name = (f as NSString).lastPathComponent
                return .suggest([Suggestion(label: "Move “\(name)” to Trash", intent: "trash_file", target: name, path: f)])
            }
            return .say("No safe file found to move to Trash for \"\(target)\".", 4)
        default:
            if !r.reply.isEmpty {
                return .answer(r.reply + tag(r.who, Brain.isCloud ? "cloud chat" : "chat"), fromScreen: r.fromScreen)
            }
            return chatAnswer(text)
        }
    }

    /// Anything that is not an action: the command model simply ANSWERS in text. It can talk, it cannot do anything.
    func chatAnswer(_ text: String) -> Outcome {
        let model = SharedConfig.read()["task_model"] as? String ?? "llama3.1:8b-instruct-q8_0"
        let cloudContext = recentContext(forCloud: true), localContext = recentContext(forCloud: false)
        func prompt(_ context: ChatContext?) -> String {
            let prev = context.map { "\nRecent exchange: User asked \"\($0.user)\" and you answered \"\($0.assistant.prefix(180))\"." } ?? ""
            return """
            You are Autopilot, a small voice assistant that lives on the user's Mac. What you can DO: open, hide or quit apps, open websites in the browser, open folders and disks, show a file in Finder, run the user's saved tasks, look at the screen and answer, suggest next steps.
            If the user asks for something Autopilot cannot do directly (delete, send, type, install, change settings, resize windows...), do NOT just say you cannot: give the exact shortcut or menu path in one sentence and say that Autopilot can also try it by clicking step by step if they say so. Never pretend you did it.
            Otherwise just answer the question helpfully. At most 3 short sentences, in English. Speech recognition may contain small mistakes.\(prev)
            User: \(text)
            """
        }
        let cloud: String? = Brain.isCloud ? Brain.ask(prompt(cloudContext), json: false, cancel: Self.requestCancel).0 : nil
        let who = cloud != nil ? Brain.cloudName : model
        guard let a = cloud ?? ollamaChat(model: model, content: prompt(localContext), json: false, timeout: 120, keepAlive: "10m"),
              !a.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .say("I can open or quit apps, open folders and files, run your tasks, and look at your screen.", 5)
        }
        // an answer built on a screen answer is screen content too
        let fromScreen = (cloud != nil ? cloudContext : localContext)?.fromScreen == true
        return .answer(a.trimmingCharacters(in: .whitespacesAndNewlines) + tag(who, cloud != nil ? "cloud chat" : "chat"), fromScreen: fromScreen)
    }

    /// "quit Final Cut", "close FCP", "закрий Safari" -> a RUNNING app to quit politely.
    private func parseQuit(_ text: String) -> String? {
        let t = text.lowercased().replacingOccurrences(of: "[.,!?«»\"']", with: " ", options: .regularExpression)
        let pattern = "(?:^|\\s)(?:quit|exit|close|закрий|закрити|закрой|закрыть|вийди з|вийти з|выйди из|выйти из)\\s+(?:from\\s+|out of\\s+|the\\s+|app\\s+|програму\\s+|приложение\\s+|з\\s+|из\\s+)*(.+)$"
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)),
              let r = Range(m.range(at: 1), in: t) else { return nil }
        let name = t[r].trimmingCharacters(in: .whitespaces)
        return aliases[name] ?? name
    }

    /// Only an app that is running right now; Finder and Autopilot itself are never quit.
    private func quitTarget(_ spoken: String) -> Outcome {
        if let s = ScopeLock.shared.current {
            return .say("Blocked: Autopilot is locked to \(s.shortTitle).", 4)
        }
        guard let app = resolveApp(spoken) else { return .say("No app called \"\(spoken)\".", 4) }
        let running = NSWorkspace.shared.runningApplications.contains { $0.localizedName == app && $0.activationPolicy == .regular }
        if app == "Finder" || app == "Autopilot" { return .say("I do not quit \(app).", 3) }
        return running ? .state(.confirmQuit(app: app, heard: lastHeard)) : .say("\(app) is not running.", 3)
    }

    /// "hide Safari", "hide this window", "сховай вікно": Cmd+H style hide. Reversible (click the Dock icon), so no question asked.
    private func parseHide(_ text: String) -> String? {
        // speech often glues words together ("ActiveWindow", "OpenFinder"): split at capitals first
        let t = text.replacingOccurrences(of: "([a-z])([A-Z])", with: "$1 $2", options: .regularExpression)
            .lowercased().replacingOccurrences(of: "[.,!?«»\"']", with: " ", options: .regularExpression)
        let pattern = "(?:^|\\s)(?:hide|скрой|скрыть|спрячь|спрятать|сховай|сховати|приховай)(?:\\s+(.*))?$"
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)) else { return nil }
        var rest = m.range(at: 1).location != NSNotFound ? (Range(m.range(at: 1), in: t).map { String(t[$0]) } ?? "") : ""
        rest = rest.replacingOccurrences(of: "\\b(could|can|would|you|please|my|the|a|app|application|window|windows|this|that|current|active|it|folder|folders|open|окно|окна|вікно|это|цей|це|приложение|програму)\\b", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        return rest
    }

    private func hideTarget(_ spoken: String) -> Outcome {
        let app: NSRunningApplication?
        if spoken.isEmpty {
            app = FrontApp.visibleOrFrontmost()
        } else if let name = resolveApp(spoken) {
            app = NSWorkspace.shared.runningApplications.first { $0.localizedName == name && $0.activationPolicy == .regular }
            if app == nil { return .say("\(name) is not running.", 3) }
        } else { return .say("No app called \"\(spoken)\".", 4) }
        guard let a = app, a.processIdentifier != getpid() else { return .say("No app to hide.", 3) }
        if let s = ScopeLock.shared.current, (s.mode == .window || a.processIdentifier != s.pid) {
            return .say("Blocked: Autopilot is locked to \(s.shortTitle).", 4)
        }
        let name = a.localizedName ?? "app"
        return .action("hide app") { [weak self] in
            // the second cursor travels to the app's Dock icon, pulses, then the app hides
            let moved = DockLaunch.glide(to: name, status: "Hiding \(name)…") { _ in a.hide(); self?.say("Hidden \(name)", seconds: 2) }
            if !moved { a.hide(); self?.say("Hidden \(name)  (no cursor: \(DockLaunch.lastFailure))", seconds: 5) }
        }
    }

    /// "minimize / maximize / put on the left|right / center" + optional app. Returns nil when the sentence is not about a window.
    private func parseWindow(_ text: String) -> (WindowActions.Kind, String)? {
        let t = text.replacingOccurrences(of: "([a-z])([A-Z])", with: "$1 $2", options: .regularExpression)
            .lowercased().replacingOccurrences(of: "[.,!?«»\"']", with: " ", options: .regularExpression)
        let kind: WindowActions.Kind
        if t.range(of: "\\bclose\\b.*\\b(?:window|windows|you lose|the lose)\\b", options: .regularExpression) != nil { kind = .close }
        else if t.range(of: "\\bminimi[sz]e", options: .regularExpression) != nil { kind = .minimize }
        else if t.range(of: "\\bmaximi[sz]e|fill the screen|full screen|fullscreen|make (?:it|this|the window) (?:bigger|larger)", options: .regularExpression) != nil { kind = .maximize }
        else if t.range(of: "\\b(?:left half|left side|on the left|to the left|snap left)\\b", options: .regularExpression) != nil { kind = .left }
        else if t.range(of: "\\b(?:right half|right side|on the right|to the right|snap right)\\b", options: .regularExpression) != nil { kind = .right }
        else if t.range(of: "\\b(?:center|centre) (?:this|the|my|it)?\\s*window\\b|\\bwindow (?:to the )?(?:center|centre)\\b", options: .regularExpression) != nil { kind = .center }
        else { return nil }
        var rest = t.replacingOccurrences(of: "\\b(could|can|would|will|you|please|my|the|a|window|windows|this|that|current|active|actual|it|both|of|them|you|lose|put|make|move|snap|on|to|side|half|screen|fill|full|fullscreen|bigger|larger|left|right|center|centre|in|app|application|minimi[sz]e|maximi[sz]e|and|then)\\b", with: " ", options: .regularExpression)
        rest = rest.split(separator: " ").joined(separator: " ")
        return (kind, rest)
    }

    private func windowTarget(_ kind: WindowActions.Kind, _ spoken: String) -> Outcome {
        let app: NSRunningApplication?
        if spoken.isEmpty { app = FrontApp.visibleOrFrontmost() }
        else if let name = resolveApp(spoken) { app = NSWorkspace.shared.runningApplications.first { $0.localizedName == name && $0.activationPolicy == .regular }
            if app == nil { return .say("\(name) is not running.", 3) } }
        else { return .say("Which window? Say \"\(kind.rawValue) this window\" or \"\(kind.rawValue) Safari\".", 5) }
        guard let a = app, a.processIdentifier != getpid() else { return .say("No window to \(kind.rawValue).", 3) }
        if let s = ScopeLock.shared.current, a.processIdentifier != s.pid {
            return .say("Blocked: Autopilot is locked to \(s.shortTitle).", 4)
        }
        return .action("\(kind.rawValue) window") { [weak self] in
            WindowActions.apply(kind, to: a) { msg in self?.say(msg, seconds: 3) }
        }
    }

    private func scrollOutcome(_ label: String, at point: CGPoint?, dy: Double, app: String) -> Outcome {
        .action(label) { [weak self] in
            guard AgentModel.shared.executionMode != .dryRun else {
                self?.say("Dry-run: would \(label). Switch Mode to do it.", seconds: 4)
                return
            }
            ActionRunner.scroll(at: point, dx: 0, dy: dy, app: app) { _ in }
        }
    }

    private func ruleResolve(_ text: String) -> Outcome? {
        let lower = text.lowercased()
        if ["what's on my screen", "what is on my screen", "look at my screen", "can you see my screen", "see my screen", "read my screen", "what do you see", "what is open on my screen", "що на екрані", "что на экране", "подивись на екран", "посмотри на экран"].contains(where: { lower.contains($0) }) {
            return askScreen(text)
        }
        if ["what should i do", "suggest something", "give me suggestions", "що робити далі", "что делать дальше"].contains(where: { lower.contains($0) }) {
            return suggestScreen(TaskRunner.list())
        }
        if lower == "scroll down" || lower == "scroll down please" {
            if let s = ScopeLock.shared.current {
                guard ScopeLock.shared.isTargetAlive(s) else { return .say("Locked target “\(s.shortTitle)” is not visible.", 4) }
                let pt = ScopeLock.shared.liveWindowBounds(for: s).map { CGPoint(x: $0.midX, y: $0.midY) }
                return scrollOutcome("scroll down", at: pt, dy: -360, app: s.bundleID)
            }
            return scrollOutcome("scroll down", at: nil, dy: -360, app: "")
        }
        if lower == "scroll up" || lower == "scroll up please" {
            if let s = ScopeLock.shared.current {
                guard ScopeLock.shared.isTargetAlive(s) else { return .say("Locked target “\(s.shortTitle)” is not visible.", 4) }
                let pt = ScopeLock.shared.liveWindowBounds(for: s).map { CGPoint(x: $0.midX, y: $0.midY) }
                return scrollOutcome("scroll up", at: pt, dy: 360, app: s.bundleID)
            }
            return scrollOutcome("scroll up", at: nil, dy: 360, app: "")
        }
        if let (k, rest) = parseWindow(text) { return windowTarget(k, rest) }
        if let h = parseHide(text) { return hideTarget(h) }
        if let q = parseQuit(text) { return quitTarget(q) }
        if let name = parseSelect(text) {
            if let s = ScopeLock.shared.current, s.bundleID != "com.apple.finder" {
                return .say("Blocked: Autopilot is locked to \(s.shortTitle).", 4)
            }
            if let f = findFile(name) { return .state(.confirmReveal(path: f, heard: text)) }
        }
        if let app = parse(text) { return openTarget(app, text) }
        return nil
    }

    /// app -> folder/disk -> file. nil if nothing matches.
    private func openTarget(_ name: String, _ heard: String) -> Outcome? {
        if let app = resolveApp(name) {
            if !ScopeLock.shared.matchesLockedApp(app) {
                return .say("Blocked: Autopilot is locked to \(ScopeLock.shared.current?.shortTitle ?? "another app").", 4)
            }
            return .state(.confirm(app: app, heard: heard))
        }
        if let s = ScopeLock.shared.current, s.bundleID != "com.apple.finder" {
            return .say("Blocked: Autopilot is locked to \(s.shortTitle).", 4)
        }
        if let p = findFolder(name) { return .state(.confirmPath(path: p, heard: heard)) }
        // a file is only SHOWN in Finder (never opened or run) so a script can never start by a misheard word
        if let f = findFile(name) { return .state(.confirmReveal(path: f, heard: heard)) }
        return nil
    }

    // MARK: local models (Ollama on 127.0.0.1 only)
    func ollamaChat(model: String, content: String, images: [String] = [], json: Bool, timeout: Double, keepAlive: String) -> String? {
        var msg: [String: Any] = ["role": "user", "content": content]
        if !images.isEmpty { msg["images"] = images }
        var body: [String: Any] = ["model": model, "stream": false, "keep_alive": keepAlive,
                                   "options": ["temperature": 0], "messages": [msg]]
        if json { body["format"] = "json" }
        var req = URLRequest(url: Ollama.base.appendingPathComponent("api/chat"))
        req.httpMethod = "POST"; req.timeoutInterval = timeout
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        if Self.requestCancel?.isCancelled == true { return nil }
        let sem = DispatchSemaphore(value: 0); var reply: String?
        let task = URLSession.shared.dataTask(with: req) { d, _, _ in
            if let d = d, let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
               let m = j["message"] as? [String: Any] { reply = m["content"] as? String }
            sem.signal()
        }
        Self.requestCancel?.onCancel { task.cancel() }
        task.resume()
        sem.wait()
        return reply
    }

    private func route(_ text: String, _ tasks: [String]) -> (intent: String, target: String, question: String, reply: String, who: String, fromScreen: Bool)? {
        let model = SharedConfig.read()["task_model"] as? String ?? "llama3.1:8b-instruct-q8_0"
        let cloudContext = recentContext(forCloud: true), localContext = recentContext(forCloud: false)
        func prompt(_ context: ChatContext?) -> String {
        let prev = context.map { "\nRecent context (if user says 'yes', 'open it', etc.): User previously said \"\($0.user)\" and Autopilot answered \"\($0.assistant.prefix(180))\"." } ?? ""
        return """
        You are the brain of a Mac voice assistant. Decide what the user wants.
        Intents:
        - quit_app: quit / close a running application (target = app name)
        - hide_app: hide an application's windows without quitting it (target = app name, or empty for the app in front)
        - open_app: open an installed Mac application (target = app name, e.g. Finder, Safari, Notes)
        - open_url: open a website, web console, online service, or web search in the user's browser when it is not an installed Mac app (e.g. "open Google Play Console", "open YouTube", "open github.com"; target = short site title, question = full https:// URL)
        - clarify: when the user names a service/topic without saying whether to open it or ask about it (e.g. just "Google Play Console"; target = short name, question = full https:// URL if it is a web service)
        - open_folder: open a folder or disk (target = its name, e.g. Downloads, G)
        - select_file: find a file and show it in Finder (target = words of its name)
        - trash_file: move a single user file to the Trash (NEVER permanent delete; target = words of the file name)
        - run_task: run one of the saved tasks (target = EXACT task name from the list)
        - ask_screen: ONLY when the user explicitly asks about what is visible on their screen, e.g. "can you see my screen", "what is open", "read this" (question = the user's question)
        - maybe_screen: a question that MIGHT be about what is on screen but is not explicit (e.g. "what is this", "help me with this", "what does this mean", "що це")
        - suggest: the user asks what to do next, for ideas or suggestions for the current screen (e.g. "what should I do", "suggest something", "що робити далі")
        - plan: the user states a GOAL that needs several steps (e.g. "prepare my editing setup", "get ready to work on the wedding project")
        - do_ui: the user wants you to operate the interface of the app in front: click, double-click, right-click, drag, scroll, type text, or press a shortcut (e.g. "turn on dark mode", "click Save", "type hello in search", "scroll down", "включи ...")
        - window: resize or move a window (target = minimize | maximize | left | right | center | close, question = app name or empty for the app in front)
        - other_action: the user asks you to DO something harmless in an app that is not in this list (e.g. maximize / resize / move a window, switch a setting, press a button). NEVER for delete, send, pay, install, passwords: those are chat
        - chat: anything else (questions, conversation, and anything that permanently deletes, sends, pays or installs). Never pick the nearest action; a harmless action that is not listed is other_action. IMPORTANT: NEVER ask "Did you want to open X or have a question?" in chat! If they asked to open/go to a web service, return open_url. If ambiguous, return clarify so they get clickable buttons. When intent is "chat", put your helpful answer (at most 3 short sentences, in English) directly in "reply". Otherwise leave "reply" empty.
        Saved tasks: \(tasks.isEmpty ? "(none)" : tasks.map { "\"\($0)\"" }.joined(separator: ", "))\(prev)
        User said (English; speech recognition may contain small mistakes): "\(text)"
        Reply with JSON only: {"intent": "...", "target": "...", "question": "...", "reply": "..."}
        """
        }
        // local model first; if Ollama is down and a cloud brain is chosen, the cloud brain understands the sentence instead
        // Claude / Antigravity subscription chosen: it understands the sentence (no Ollama needed). Otherwise local first.
        // "Send screenshots to Claude" is ON: the command goes with a screenshot (kept in memory, shown on the card) and the names of running apps,
        // so Claude can fix misheard names ("Kilogram" -> Telegram) and understand "this chat". OFF: text only, as before.
        var reply: String? = nil
        var who = model
        var fromScreen = false      // the reply saw the screen, or an earlier answer that did
        lastBrainError = nil
        if agent.screenToCloud, CGPreflightScreenCaptureAccess(), let shot = captureScreen().0 {
            let apps = ScopeLock.shared.current.map { $0.appName }
                ?? NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.compactMap { $0.localizedName }.joined(separator: ", ")
            let withShot = prompt(cloudContext) + "\nAn image of the user's screen is attached: use it for context (what is open, which chat or button \"this\" means) and to correct misheard app names. Running apps: \(apps)."
            let res = Brain.askWithImage(withShot, jpeg: shot, json: true, cancel: Self.requestCancel)
            reply = res.0; lastBrainError = res.1
            if reply != nil { who = Brain.cloudName; fromScreen = true }
        }
        if reply == nil && Brain.isCloud {
            let res = Brain.ask(prompt(cloudContext), json: true, effortOverride: "low", cancel: Self.requestCancel)
            reply = res.0; lastBrainError = res.1
            if reply != nil { who = Brain.cloudName; fromScreen = cloudContext?.fromScreen == true }
        }
        if reply == nil {
            reply = ollamaChat(model: model, content: prompt(localContext), json: true, timeout: 120, keepAlive: "10m")
            who = model; fromScreen = localContext?.fromScreen == true
        }
        guard let r = reply,
              let d = r.data(using: .utf8), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let intent = j["intent"] as? String else { return nil }
        let replyText = (j["reply"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return (intent, (j["target"] as? String) ?? "", (j["question"] as? String) ?? "", replyText, who, fromScreen)
    }

    // MARK: look at the screen: answer a question, or suggest next actions
    /// Screenshot kept only in memory. Returns JPEG data, or an outcome explaining what is missing.
    private func captureScreen() -> (Data?, Outcome?) {
        if !CGPreflightScreenCaptureAccess() {
            CGRequestScreenCaptureAccess()
            return (nil, .say("Allow Screen Recording for Autopilot (System Settings > Privacy & Security), then ask again.", 8))
        }
        var data: Data? = ScreenGrab.capture(maxWidth: 1280)?.jpeg
        if data == nil {
            var captureArgs = ["-x", "-t", "jpg"]
            if let s = ScopeLock.shared.current {
                guard s.mode == .window, let wid = s.windowID else {
                    return (nil, .say("Locked app window could not be captured.", 4))
                }
                captureArgs = ["-x", "-l", "\(wid)", "-t", "jpg"]
            }
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("autopilot-screen.jpg").path
            let cap = Process(); cap.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture"); cap.arguments = captureArgs + [tmp]
            let rs = Process(); rs.executableURL = URL(fileURLWithPath: "/usr/bin/sips"); rs.arguments = ["-Z", "1280", tmp]
            guard (try? ProcessRunner.run(cap, timeout: 10)) != nil else { return (nil, .say("Could not take a screenshot.", 4)) }
            _ = try? ProcessRunner.run(rs, timeout: 10)
            data = try? Data(contentsOf: URL(fileURLWithPath: tmp))
            try? FileManager.default.removeItem(atPath: tmp)
        }
        // kept in memory only, so the card can show exactly what the model saw; cleared the moment the card is dismissed
        if let d = data { DispatchQueue.main.async { if self.agent.voice == .thinking { self.agent.shot = NSImage(data: d) } } }
        return data == nil ? (nil, .say("Could not take a screenshot.", 4)) : (data, nil)
    }

    private var screenModel: String { SharedConfig.read()["ollama_model"] as? String ?? "qwen2.5vl:3b" }

    /// Optional "who answered" line under an answer (Settings > Voice).
    private func tag(_ model: String, _ route: String) -> String { agent.showModelTag ? "\n— \(model) · \(route)" : "" }

    /// Screen model call: local Ollama by default; cloud only when cloud screenshots are ON.
    private func visionChat(_ prompt: String, _ image: Data, json: Bool) -> (String?, String) {
        if agent.screenToCloud { return (Brain.askWithImage(prompt, jpeg: image, json: json, cancel: Self.requestCancel).0, Brain.cloudName) }
        return (ollamaChat(model: screenModel, content: prompt, images: [image.base64EncodedString()], json: json, timeout: 600, keepAlive: "3m"), screenModel)
    }

    func askScreen(_ question: String) -> Outcome {
        let (img, err) = captureScreen()
        guard let image = img else { return err! }
        var box: CGRect?     // what the model pointed at, as fractions of the screenshot (0...1): drawn when the answer appears
        let rep = NSBitmapImageRep(data: image)
        let w = Double(rep?.pixelsWide ?? 1280), h = Double(rep?.pixelsHigh ?? 800)
        let prompt = """
        This is a screenshot (\(Int(w))x\(Int(h)) pixels) of the user's Mac screen. Answer the question.
        Reply with JSON only: {"answer": "...", "box": [x1,y1,x2,y2]}
        - answer: 2-4 short bullet lines, each starting with "• ", key names in **bold**, same language as the question. If they only ask whether you can see the screen, say yes and list the main things visible. No intro.
        - box: pixel coordinates in THIS image of the single place on screen the answer is mostly about (tight rectangle). Use null if the answer is not about one place.
        Question: \(question)
        """
        let (reply, who) = visionChat(prompt, image, json: true)
        guard let r = reply, let d = r.data(using: .utf8), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else {
            return .say(agent.screenToCloud ? "\(Brain.cloudName) did not answer (is the CLI signed in?)." : "Screen model unavailable (start Ollama, or enable cloud screenshots in Settings > Models).", 6)
        }
        var a = ""
        if let t = j["answer"] as? String { a = t } else if let arr = j["answer"] as? [String] { a = arr.joined(separator: "\n") }
        guard !a.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .say("The screen model gave an empty answer.", 4) }
        if let bx = j["box"] as? [Any], bx.count == 4 {
            let v = bx.compactMap { ($0 as? Double) ?? Double("\($0)") }
            if v.count == 4 {
                // values up to 1000 on a bigger image are probably 0-1000 normalised; otherwise pixels
                let norm = v.max()! <= 1000 && (w > 1000 || h > 1000) && v.max()! > max(w, h) * 0.98
                let fx: (Double) -> Double = { norm ? $0 / 1000 : $0 / w }, fy: (Double) -> Double = { norm ? $0 / 1000 : $0 / h }
                let r = CGRect(x: fx(min(v[0], v[2])), y: fy(min(v[1], v[3])), width: fx(abs(v[2] - v[0])), height: fy(abs(v[3] - v[1])))
                if r.width > 0.01, r.height > 0.01, r.width <= 1, r.height <= 1, r.minX >= -0.02, r.minY >= -0.02, r.maxX <= 1.02, r.maxY <= 1.02,
                   r.width * r.height < 0.6 { box = r }
            }
        }
        return .answer(a.trimmingCharacters(in: .whitespacesAndNewlines) + tag(who, agent.screenToCloud ? "cloud screen" : "screen"), fromScreen: true, box: box)
    }

    /// Real actions this app can do right now (apps that are running, common folders and disks, recent files, saved tasks).
    private func candidateActions(_ tasks: [String]) -> [Suggestion] {
        var c: [Suggestion] = []
        let fm = FileManager.default, home = NSHomeDirectory()
        for t in tasks { c.append(Suggestion(label: "Run task “\(t)”", intent: "run_task", target: t, path: "")) }
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular && app.bundleIdentifier != Bundle.main.bundleIdentifier {
            if let n = app.localizedName { c.append(Suggestion(label: "Switch to \(n)", intent: "open_app", target: n, path: "")) }
        }
        for f in ["Downloads", "Desktop", "Documents", "Projects"] where fm.fileExists(atPath: home + "/" + f) {
            c.append(Suggestion(label: "Open folder \(f)", intent: "open_folder", target: f, path: home + "/" + f))
        }
        for v in ((try? fm.contentsOfDirectory(atPath: "/Volumes")) ?? []) where v != "Macintosh HD" && !v.hasPrefix(".") {
            c.append(Suggestion(label: "Open disk \(v)", intent: "open_folder", target: v, path: "/Volumes/" + v))
        }
        // newest files in the usual places
        var files: [(String, Date)] = []
        for f in ["Downloads", "Desktop", "Documents"] {
            let dir = home + "/" + f
            for n in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where !n.hasPrefix(".") {
                let path = dir + "/" + n
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue,
                      let d = (try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date else { continue }
                files.append((path, d))
            }
        }
        for (path, _) in files.sorted(by: { $0.1 > $1.1 }).prefix(4) {
            let n = (path as NSString).lastPathComponent
            c.append(Suggestion(label: "Show “\(n)” in Finder", intent: "select_file", target: n, path: path))
        }
        return c
    }

    /// The screen model PICKS up to 3 from real actions (it cannot invent one), so every suggestion works.
    private func suggestScreen(_ tasks: [String]) -> Outcome {
        let (img, err) = captureScreen()
        guard let image = img else { return err! }
        let cands = candidateActions(tasks)
        guard !cands.isEmpty else { return .say("Nothing to suggest yet.", 3) }
        // File names stay on this Mac: a cloud brain sees "Show recent file 1" (same numbering; the card shows the real name).
        let hideFiles = !Brain.isLocalOnly
        var files = 0
        let list = cands.enumerated().map { i, c -> String in
            var label = c.label
            if hideFiles && c.intent == "select_file" { files += 1; label = "Show recent file \(files) in Finder" }
            return "\(i + 1). \(label)"
        }.joined(separator: "\n")
        let prompt = """
        This is a screenshot of the user's Mac screen. Choose up to 3 of the actions below that would be most useful for the user next, given what is on screen. Most useful first.
        Actions:
        \(list)
        Reply with JSON only, numbers from the list: {"picks":[1,2,3]}
        """
        guard let r = visionChat(prompt, image, json: true).0,
              let d = r.data(using: .utf8), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let picks = j["picks"] as? [Any] else {
            return .say(agent.screenToCloud ? "\(Brain.cloudName) did not answer (is the CLI signed in?)." : "Screen model unavailable (start Ollama, or enable cloud screenshots in Settings > Models).", 6)
        }
        var out: [Suggestion] = []
        for p in picks {
            let n = (p as? Int) ?? Int("\(p)") ?? 0
            if n >= 1, n <= cands.count, !out.contains(cands[n - 1]), out.count < 3 { out.append(cands[n - 1]) }
        }
        return out.isEmpty ? .say("No clear suggestions for this screen.", 4) : .suggest(out)
    }

    /// The model PROPOSES a short plan; it never executes. Each step is risk-rated by code, validated against the real Mac, and a second pass reviews it.
    private func planGoal(_ goal: String, _ tasks: [String]) -> Outcome {
        let model = SharedConfig.read()["task_model"] as? String ?? "llama3.1:8b-instruct-q8_0"
        let prompt = """
        You plan steps for a Mac voice assistant. Propose at most 3 steps that move the user toward the goal.
        Allowed intents ONLY: open_app, quit_app, open_folder, select_file, trash_file, run_task (target = EXACT name from: \(tasks.isEmpty ? "(none)" : tasks.map { "\"\($0)\"" }.joined(separator: ", "))), do_ui (target = short UI instruction to click in the app, e.g. "open the most recent project").
        If the goal needs anything else (delete, send, type, install, pay), do NOT invent a step: put it in "needs_user".
        Goal (English, Russian or Ukrainian; speech recognition may contain mistakes): "\(goal)"
        Reply with JSON only: {"steps":[{"label":"short phrase, max 6 words","intent":"...","target":"..."}],"needs_user":"what the user must do themselves, or empty"}
        """
        let reply: String? = Brain.isCloud ? Brain.ask(prompt, json: true, cancel: Self.requestCancel).0 : ollamaChat(model: model, content: prompt, json: true, timeout: 120, keepAlive: "10m")
        guard let r = reply,
              let d = r.data(using: .utf8), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let list = j["steps"] as? [[String: Any]] else { return chatAnswer(goal) }
        var out: [Suggestion] = [], skipped: [String] = []
        for item in list {
            guard let label = item["label"] as? String, let intent = item["intent"] as? String, let target = item["target"] as? String else { continue }
            let risk = Risk.of(intent: intent)
            if risk == .never || (risk == .risky && intent != "trash_file") { skipped.append(label); continue }
            var path = "", name = target
            switch intent {
            case "open_app", "quit_app": guard let a = resolveApp(target) else { skipped.append(label); continue }; name = a
            case "open_folder": guard let p = findFolder(target) else { skipped.append(label); continue }; path = p
            case "select_file": guard let p = findFile(target) else { skipped.append(label); continue }; path = p
            case "trash_file":
                guard let p = findFile(target), isSafeTrashTarget(p) else { skipped.append(label); continue }
                path = p; name = (p as NSString).lastPathComponent
            case "run_task": guard tasks.contains(target) else { skipped.append(label); continue }
            case "do_ui": guard !target.trimmingCharacters(in: .whitespaces).isEmpty else { skipped.append(label); continue }
            default: continue
            }
            if out.count < 3 { out.append(Suggestion(label: label, intent: intent, target: name, path: path)) }
        }
        guard !out.isEmpty else { return .say((j["needs_user"] as? String).flatMap { $0.isEmpty ? nil : "You need to do this yourself: " + $0 } ?? "I cannot plan that with the actions I have.", 6) }
        // second pass (local model only): re-read its own plan for anything off
        var note = ""
        if !Brain.isCloud {
            let plan = out.map { "\($0.intent): \($0.target)" }.joined(separator: "; ")
            let check = "Goal: \"\(goal)\". Proposed steps: \(plan). Do these steps match the goal and do nothing else? Reply JSON only: {\"ok\":true|false,\"concern\":\"one short sentence or empty\"}"
            if let c = ollamaChat(model: model, content: check, json: true, timeout: 60, keepAlive: "10m"),
               let cd = c.data(using: .utf8), let cj = try? JSONSerialization.jsonObject(with: cd) as? [String: Any],
               let concern = cj["concern"] as? String, !concern.isEmpty, (cj["ok"] as? Bool) == false { note = "Check: " + concern }
        }
        if let n = j["needs_user"] as? String, !n.isEmpty { note += (note.isEmpty ? "" : "  ") + "You do yourself: " + n }
        if !skipped.isEmpty { note += (note.isEmpty ? "" : "  ") + "Skipped (not available): " + skipped.joined(separator: ", ") }
        out[0].note = note
        return .suggest(out, plan: goal)
    }

    private func showSuggestions(_ items: [Suggestion], plan: String?) {
        agent.planGoal = plan      // set when the suggestions are a multi-step PLAN (shown in the centre window)
        newQuestion()
        agent.voice = .suggest(items)
        let w = DispatchWorkItem { [weak self] in if case .suggest = self?.agent.voice { self?.agent.voice = .idle } }
        timeout = w; DispatchQueue.main.asyncAfter(deadline: .now() + 45, execute: w)
    }

    /// Enter in the plan window: do ALL steps in order. Voice may approve only when every step is safe.
    func approveAll(viaVoice: Bool = false) {
        guard case .suggest(let items) = agent.voice, agent.planGoal != nil, !agent.stopped else { return }
        if items.contains(where: { $0.risk == .never || $0.risk == .risky }) { return say("A step needs Touch ID or is not allowed. Choose steps one by one.", seconds: 4) }
        if viaVoice, items.contains(where: { !$0.risk.allowsVoice }) { return say("This plan has a step that needs the keyboard: press Enter.", seconds: 4) }
        timeout?.cancel()
        agent.planGoal = nil
        let immediate = items.filter { $0.intent != "run_task" && $0.intent != "do_ui" }
        let trailing = items.filter { $0.intent == "run_task" || $0.intent == "do_ui" }
        for it in immediate { perform(it) }
        if trailing.isEmpty {
            say("Done: \(items.count) step\(items.count == 1 ? "" : "s")", seconds: 3)
        } else if immediate.isEmpty {
            for it in trailing { perform(it) }
        } else {
            let launchApp = immediate.last(where: { $0.intent == "open_app" })?.target
            waitForAppThenRun(appName: launchApp, steps: trailing, started: Date(), firstTick: true)
        }
    }

    private func waitForAppThenRun(appName: String?, steps: [Suggestion], started: Date, firstTick: Bool) {
        guard !agent.stopped else { return }
        let elapsed = Date().timeIntervalSince(started)
        if let name = appName {
            if firstTick { agent.voice = .agentThinking("Waiting for \(name) to open…") }
            let running = NSWorkspace.shared.runningApplications.first { $0.localizedName == name }
            var hasWindow = false
            if let app = running, AX.trusted {
                let root = AXUIElementCreateApplication(app.processIdentifier)
                hasWindow = AX.element(root, kAXFocusedWindowAttribute) != nil || AX.element(root, kAXMainWindowAttribute) != nil
            }
            if hasWindow || elapsed >= 18 {
                running?.activate()
                for it in steps { perform(it) }
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                self?.waitForAppThenRun(appName: name, steps: steps, started: started, firstTick: false)
            }
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self = self, !self.agent.stopped else { return }
                for it in steps { self.perform(it) }
            }
        }
    }

    /// Key 1/2/3 (or Enter = the first one) picked a suggestion. Risk rules are enforced here, whoever asked.
    func choose(_ index: Int, viaVoice: Bool = false) {
        guard case .suggest(let items) = agent.voice, items.indices.contains(index), !agent.stopped else { return }
        let it = items[index]
        switch it.risk {
        case .never:
            Journal.shared.log(heard: lastHeard, action: it.intent, target: it.target, result: "refused")
            return say("I do not do that. Please do it yourself.", seconds: 4)
        case .risky:
            guard !viaVoice else { return say("This needs Touch ID, not voice.", seconds: 3) }
            timeout?.cancel()
            agent.voice = .message("Touch ID: \(it.label)")
            return Biometric.require(reason: it.label) { [weak self] ok in
                guard let self = self else { return }
                guard ok, !self.agent.stopped else {
                    Journal.shared.log(heard: self.lastHeard, action: it.intent, target: it.target, result: "declined")
                    return self.say("Not confirmed. Nothing was done.", seconds: 3)
                }
                self.perform(it)
            }
        case .medium:
            guard !viaVoice else { return say("This needs the keyboard: press \(index + 1).", seconds: 3) }
            perform(it)
        case .safe:
            perform(it)
        }
    }

    private func perform(_ it: Suggestion) {
        timeout?.cancel()
        if let s = ScopeLock.shared.current {
            switch it.intent {
            case "open_app":
                if !ScopeLock.shared.matchesLockedApp(it.target, scope: s) {
                    say("Blocked: locked to \(s.shortTitle).", seconds: 4); return
                }
            case "quit_app", "open_folder", "select_file", "trash_file":
                say("Blocked: locked to \(s.shortTitle).", seconds: 4); return
            default:
                break
            }
        }
        Journal.shared.log(heard: lastHeard, action: it.intent.replacingOccurrences(of: "_", with: " "), target: it.path.isEmpty ? it.target : it.path, result: "done")
        func run(_ args: [String]) { let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/open"); p.arguments = args; try? p.run() }
        switch it.intent {
        case "open_app": run(["-a", it.target]); say("Opened \(it.target)", seconds: 2)
        case "open_url":
            if let u = URL(string: it.path), ["https", "http"].contains(u.scheme?.lowercased() ?? "") {
                if let s = ScopeLock.shared.current {
                    guard ScopeLock.shared.isLockedToBrowser(s) else {
                        say("Blocked: locked to \(s.shortTitle).", seconds: 4); return
                    }
                    if let appURL = NSRunningApplication(processIdentifier: s.pid)?.bundleURL {
                        NSWorkspace.shared.open([u], withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration())
                    } else {
                        say("Blocked: locked browser is not running.", seconds: 4); return
                    }
                } else {
                    NSWorkspace.shared.open(u)
                }
                say("Opened \(it.target)", seconds: 2)
            } else {
                say("Blocked unsafe URL.", seconds: 3)
            }
        case "ask_topic": runAsync(it.target) { $0.chatAnswer("Briefly explain or help with: \(it.target)") }
        case "quit_app": NSWorkspace.shared.runningApplications.first { $0.localizedName == it.target }?.terminate(); say("Asked \(it.target) to quit", seconds: 2)
        case "open_folder": run([it.path]); say("Opened \((it.path as NSString).lastPathComponent)", seconds: 2)
        case "select_file": run(["-R", it.path]); say("Selected \((it.path as NSString).lastPathComponent)", seconds: 2)
        case "run_task": agent.voice = .idle; TaskRunner.shared.replay(it.target)     // dry-run unless real clicks are on
        case "do_ui": agent.voice = .idle; AgentLoop.shared.start(goal: it.target)
        case "trash_file":
            guard isSafeTrashTarget(it.path) else { return say("Refused: unsafe path.", seconds: 4) }
            do {
                try FileManager.default.trashItem(at: URL(fileURLWithPath: it.path), resultingItemURL: nil)
                say("Moved “\((it.path as NSString).lastPathComponent)” to Trash", seconds: 3)
            } catch {
                say("Could not move file to Trash.", seconds: 4)
            }
        case "howto": runAsync(it.target) { $0.chatAnswer("Give the exact keyboard shortcut or menu path to do this myself on a Mac, in one or two short sentences, no apologies: \($0.lastHeard)") }
        default: agent.voice = .idle                                                   // risky types have no executor yet: nothing can run
        }
    }

    private func isSafeTrashTarget(_ path: String) -> Bool {
        let p = URL(fileURLWithPath: path).standardizedFileURL.path
        let home = NSHomeDirectory()
        guard p.hasPrefix(home + "/"), !p.contains("/Library/"), !p.contains("/."), !p.hasPrefix("/Applications") else { return false }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: p, isDirectory: &isDir), !isDir.boolValue else { return false }
        return true
    }

    private func showAnswer(_ a: String, fromScreen: Bool, box: CGRect?) {
        lastChatContext = ChatContext(user: lastHeard, assistant: a, at: Date(), fromScreen: fromScreen)
        agent.voice = .answer(a)
        if let b = box { agent.highlight(b) }
        let w = DispatchWorkItem { [weak self] in if case .answer = self?.agent.voice { self?.agent.voice = .idle } }
        timeout = w; DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: w)
    }

    // MARK: folders / disks
    private func findFolder(_ spoken: String) -> String? {
        let fm = FileManager.default, home = NSHomeDirectory()
        var n = spoken.lowercased()
        for w in ["folder", "directory", "drive", "disk", "volume", "папку", "папка", "папки", "теку", "тека", "директорію", "диск", "том"] {
            n = n.replacingOccurrences(of: "\\b\(w)\\b", with: " ", options: .regularExpression)
        }
        n = n.replacingOccurrences(of: "-", with: " ").split(separator: " ").joined(separator: " ")
        guard !n.isEmpty else { return nil }
        let known: [String: String] = [
            "downloads": home + "/Downloads", "завантаження": home + "/Downloads", "загрузки": home + "/Downloads", "завантажень": home + "/Downloads",
            "desktop": home + "/Desktop", "робочий стіл": home + "/Desktop", "рабочий стол": home + "/Desktop",
            "documents": home + "/Documents", "документи": home + "/Documents", "документы": home + "/Documents",
            "applications": "/Applications", "програми": "/Applications", "приложения": "/Applications",
            "home": home, "домашня": home, "projects": home + "/Projects", "проекти": home + "/Projects", "проекты": home + "/Projects"]
        if let k = known[n], fm.fileExists(atPath: k) { return k }
        // disks
        if let vols = try? fm.contentsOfDirectory(atPath: "/Volumes"),
           let v = vols.first(where: { $0.lowercased() == n }) ?? vols.first(where: { $0.lowercased().hasPrefix(n) }) { return "/Volumes/" + v }
        // anywhere in your home folder: Spotlight, exact folder name
        let base = n.replacingOccurrences(of: "'", with: "")
        let variants = Set([base, base.replacingOccurrences(of: " ", with: "-"), base.replacingOccurrences(of: " ", with: "_"),
                            base.replacingOccurrences(of: " ", with: "")])
        let nameQuery = variants.map { "kMDItemFSName == '\($0)'cd" }.joined(separator: " || ")
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
        p.arguments = ["-onlyin", home, "kMDItemContentType == 'public.folder' && (\(nameQuery))"]
        guard let data = (try? ProcessRunner.run(p, timeout: 4))?.stdout else { return nil }
        let hits = String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
            .filter { !$0.contains("/Library/") && !$0.contains("/.") && !$0.contains("node_modules") }
        return hits.min { $0.split(separator: "/").count < $1.split(separator: "/").count }   // shallowest wins
    }

    private func ask(_ s: VoiceState) {
        newQuestion()
        agent.voice = s
        let w = DispatchWorkItem { [weak self] in
            switch self?.agent.voice { case .confirm?, .confirmTask?, .confirmPath?, .confirmReveal?, .confirmQuit?, .confirmURL?: self?.agent.voice = .idle; default: break }
        }
        timeout = w; DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: w)
    }

    /// You said OK: remember the real name (and what was heard) so next time it is recognised better.
    private func learnFrom(_ st: VoiceState) {
        let heard: String, meant: String
        switch st {
        case .confirm(let a, let h): heard = h; meant = a
        case .confirmPath(let p, let h), .confirmReveal(let p, let h): heard = h; meant = (p as NSString).lastPathComponent
        default: return
        }
        let said = parse(heard) ?? parseSelect(heard) ?? ""
        Lexicon.shared.learn(said: said, meant: meant)
    }

    private func journalDone(_ st: VoiceState) {
        switch st {
        case .confirm(let a, let h): Journal.shared.log(heard: h, action: "open app", target: a, result: "done" + timing)
        case .confirmQuit(let a, let h): Journal.shared.log(heard: h, action: "quit app", target: a, result: "done" + timing)
        case .confirmPath(let p, let h): Journal.shared.log(heard: h, action: "open folder", target: p, result: "done" + timing)
        case .confirmReveal(let p, let h): Journal.shared.log(heard: h, action: "show in Finder", target: p, result: "done" + timing)
        case .confirmTask(let n, let h): Journal.shared.log(heard: h, action: "run task", target: n, result: "done" + timing)
        case .confirmURL(let t, let u, let h): Journal.shared.log(heard: h, action: "open url", target: "\(t) (\(u))", result: "done" + timing)
        default: break
        }
    }

    func confirmYes() {
        if !agent.stopped { journalDone(agent.voice) }
        learnFrom(agent.voice)
        if case .confirmQuit(let app, _) = agent.voice, !agent.stopped {
            timeout?.cancel()
            if let s = ScopeLock.shared.current {
                return say("Blocked: Autopilot is locked to \(s.shortTitle).", seconds: 4)
            }
            // polite quit: the app itself asks to save unsaved work. Never a force-quit.
            let quit = { [weak self] in
                NSWorkspace.shared.runningApplications.first { $0.localizedName == app }?.terminate()
                self?.say("Asked \(app) to quit", seconds: 2)
            }
            if !DockLaunch.glide(to: app, status: "Closing \(app)…", then: { _ in quit() }) { quit(); self.say("Asked \(app) to quit  (no cursor: \(DockLaunch.lastFailure))", seconds: 5) }
            return
        }
        if case .confirmTask(let name, _) = agent.voice, !agent.stopped {
            timeout?.cancel(); agent.voice = .idle
            return TaskRunner.shared.replay(name)                   // dry-run unless "Allow real clicks" is on
        }
        if case .confirmReveal(let path, _) = agent.voice, !agent.stopped {
            timeout?.cancel()
            if let s = ScopeLock.shared.current, s.bundleID != "com.apple.finder" {
                return say("Blocked: Autopilot is locked to \(s.shortTitle).", seconds: 4)
            }
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/open"); p.arguments = ["-R", path]   // select in Finder, nothing is opened
            try? p.run()
            return say("Selected \((path as NSString).lastPathComponent)", seconds: 2)
        }
        if case .confirmPath(let path, _) = agent.voice, !agent.stopped {
            timeout?.cancel()
            if let s = ScopeLock.shared.current, s.bundleID != "com.apple.finder" {
                return say("Blocked: Autopilot is locked to \(s.shortTitle).", seconds: 4)
            }
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/open"); p.arguments = [path]   // folders and disks only
            try? p.run()
            return say("Opened \((path as NSString).lastPathComponent)", seconds: 2)
        }
        if case .confirmURL(let title, let urlStr, _) = agent.voice, !agent.stopped {
            timeout?.cancel()
            if let u = URL(string: urlStr), let sc = u.scheme?.lowercased(), (sc == "https" || sc == "http") {
                if let s = ScopeLock.shared.current {
                    guard ScopeLock.shared.isLockedToBrowser(s),
                          let appURL = NSRunningApplication(processIdentifier: s.pid)?.bundleURL else {
                        return say("Blocked: locked to \(s.shortTitle).", seconds: 4)
                    }
                    NSWorkspace.shared.open([u], withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration())
                } else {
                    NSWorkspace.shared.open(u)
                }
                return say("Opened \(title)", seconds: 2)
            }
            return say("Blocked unsafe URL.", seconds: 3)
        }
        guard case .confirm(let app, _) = agent.voice, !agent.stopped else { return }
        timeout?.cancel()
        if !ScopeLock.shared.matchesLockedApp(app) {
            return say("Blocked: Autopilot is locked to \(ScopeLock.shared.current?.shortTitle ?? "another app").", seconds: 4)
        }
        if DockLaunch.open(app, then: { [weak self] in self?.say("Opened \(app)", seconds: 2) }) { return }
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/open"); p.arguments = ["-a", app]
        try? p.run()
        say("Opened \(app)  (no cursor: \(DockLaunch.lastFailure))", seconds: 5)
    }

    func confirmNo() {
        switch agent.voice {
        case .confirm(let a, let h): Journal.shared.log(heard: h, action: "open app", target: a, result: "declined")
        case .confirmQuit(let a, let h): Journal.shared.log(heard: h, action: "quit app", target: a, result: "declined")
        case .confirmPath(let p, let h): Journal.shared.log(heard: h, action: "open folder", target: p, result: "declined")
        case .confirmReveal(let p, let h): Journal.shared.log(heard: h, action: "show in Finder", target: p, result: "declined")
        case .confirmTask(let n, let h): Journal.shared.log(heard: h, action: "run task", target: n, result: "declined")
        case .confirmURL(let t, let u, let h): Journal.shared.log(heard: h, action: "open url", target: "\(t) (\(u))", result: "declined")
        default: break
        }
        cancelPending(); agent.voice = .idle
    }

    /// Used by Stop: drop recording / pending question at once.
    func cancelAll() { newRequest(); meterTimer?.invalidate(); meterTimer = nil; dialogueRecording = false; agent.dialogue = false; countdownTimer?.invalidate(); countdownTimer = nil; countdownAction = nil; countdownCancel = nil; pending = nil; newQuestion(); cancelPending(); TaskRunner.shared.cancelAll(); agent.voice = .idle }

    private func cancelPending() {
        timeout?.cancel(); discardRecording()
    }

    func say(_ m: String, seconds: Double = 3) {
        agent.voice = .message(m)
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            if self?.agent.voice == .message(m) { self?.agent.voice = .idle }
        }
    }
}
