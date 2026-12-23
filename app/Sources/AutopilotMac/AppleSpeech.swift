import Foundation
import Speech

/// Apple Speech engine. ON-DEVICE ONLY: a language is used only if macOS can recognise it without the network,
/// so the audio never leaves this Mac. Returns nil when it cannot (caller falls back to Whisper).
enum AppleSpeech {
    static let locales: [String: String] = ["en": "en-US", "uk": "uk-UA", "ru": "ru-RU"]

    /// Blocking: call off the main thread.
    static func transcribe(_ wav: URL, lang: String, hints: [String]) -> String? {
        guard authorized() else { return nil }
        let ids = lang == "auto" ? ["en-US", "uk-UA", "ru-RU"] : [locales[lang] ?? "en-US"]
        var results: [(text: String, score: Float)] = []
        let lock = NSLock(), group = DispatchGroup()
        var keep: [AnyObject] = []
        for id in ids {
            guard let rec = SFSpeechRecognizer(locale: Locale(identifier: id)), rec.isAvailable, rec.supportsOnDeviceRecognition else { continue }
            let req = SFSpeechURLRecognitionRequest(url: wav)
            req.requiresOnDeviceRecognition = true                      // never the network
            req.shouldReportPartialResults = false
            req.contextualStrings = hints
            group.enter()
            var done = false
            let task = rec.recognitionTask(with: req) { r, err in
                lock.lock(); defer { lock.unlock() }
                guard !done else { return }
                if let r = r, r.isFinal {
                    done = true
                    let segs = r.bestTranscription.segments
                    let score = segs.isEmpty ? 0 : segs.map { $0.confidence }.reduce(0, +) / Float(segs.count)
                    results.append((r.bestTranscription.formattedString, score)); group.leave()
                } else if err != nil { done = true; group.leave() }
            }
            keep.append(rec); keep.append(task)
        }
        if keep.isEmpty { return nil }                                  // no language available on-device
        if group.wait(timeout: .now() + 20) == .timedOut { keep.compactMap { $0 as? SFSpeechRecognitionTask }.forEach { $0.cancel() } }
        lock.lock(); defer { lock.unlock() }
        let best = results.filter { !$0.text.isEmpty }.max { ($0.score, $0.text.count) < ($1.score, $1.text.count) }
        return best?.text
    }

    private static func authorized() -> Bool {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: return true
        case .notDetermined:
            let sem = DispatchSemaphore(value: 0); var ok = false
            SFSpeechRecognizer.requestAuthorization { ok = ($0 == .authorized); sem.signal() }
            _ = sem.wait(timeout: .now() + 60)
            return ok
        default: return false
        }
    }
}
