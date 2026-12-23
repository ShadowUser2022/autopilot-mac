import Foundation
import SwiftUI

/// Personal vocabulary: learns ONLY from things you confirmed (OK / Enter). Text only, no audio, no screenshots.
/// Stored in one file, readable by your user only (0600), never sent anywhere.
final class Lexicon: ObservableObject {
    static let shared = Lexicon()
    struct Fix: Codable, Identifiable, Equatable { var said: String; var meant: String; var id: String { said } }
    private struct Store: Codable { var fixes: [Fix] = []; var words: [String] = [] }

    @Published private(set) var fixes: [Fix] = []
    @Published private(set) var words: [String] = []
    @Published var learning: Bool = UserDefaults.standard.object(forKey: "lexiconLearning") as? Bool ?? true {
        didSet { UserDefaults.standard.set(learning, forKey: "lexiconLearning") }
    }

    private let url: URL
    private init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("autopilot-mac")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        url = dir.appendingPathComponent("lexicon.json")
        if let d = try? Data(contentsOf: url), let s = try? JSONDecoder().decode(Store.self, from: d) { fixes = s.fixes; words = s.words }
    }

    private func save() {
        guard let d = try? JSONEncoder().encode(Store(fixes: fixes, words: words)) else { return }
        try? d.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// Fix what Whisper usually gets wrong for you (whole-word, case-insensitive).
    func apply(_ text: String) -> String {
        var t = text
        for f in fixes.sorted(by: { $0.said.count > $1.said.count }) {
            let pat = "(?<![\\p{L}\\p{N}])" + NSRegularExpression.escapedPattern(for: f.said) + "(?![\\p{L}\\p{N}])"
            t = t.replacingOccurrences(of: pat, with: f.meant, options: [.regularExpression, .caseInsensitive])
        }
        return t
    }

    /// Extra words for Whisper's --prompt (your own names), newest first, kept short.
    var promptWords: String { words.suffix(40).reversed().joined(separator: ", ") }

    /// Called after you confirmed an action. said = what was heard as the target, meant = what it really is.
    func learn(said: String, meant: String) {
        guard learning else { return }
        let m = meant.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = (m as NSString).deletingPathExtension
        guard base.count >= 2 else { return }
        DispatchQueue.main.async {
            if !self.words.contains(where: { $0.caseInsensitiveCompare(base) == .orderedSame }) { self.words.append(base); if self.words.count > 200 { self.words.removeFirst() } }
            let s = said.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            if s.count >= 2, s != m.lowercased(), s != base.lowercased(), !self.fixes.contains(where: { $0.said == s }) {
                self.fixes.append(Fix(said: s, meant: m)); if self.fixes.count > 100 { self.fixes.removeFirst() }
            }
            self.save()
        }
    }

    func addFix(said: String, meant: String) {
        let s = said.lowercased().trimmingCharacters(in: .whitespacesAndNewlines), m = meant.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, !m.isEmpty else { return }
        fixes.removeAll { $0.said == s }; fixes.append(Fix(said: s, meant: m)); save()
    }
    func removeFix(_ f: Fix) { fixes.removeAll { $0 == f }; save() }
    func removeWord(_ w: String) { words.removeAll { $0 == w }; save() }
    func addWord(_ w: String) {
        let t = w.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count >= 2, !words.contains(t) else { return }
        words.append(t); save()
    }
    func eraseAll() { fixes = []; words = []; try? FileManager.default.removeItem(at: url) }
}
