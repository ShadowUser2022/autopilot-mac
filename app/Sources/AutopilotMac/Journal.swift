import Foundation
import SQLite3
import LocalAuthentication
import SwiftUI

/// History of what you said and what the app did. Local SQLite file (readable only by your user).
/// Viewing it in Settings needs Touch ID (or your Mac password), and it locks itself again after 90 s.
final class Journal: ObservableObject {
    static let shared = Journal()
    struct Row: Identifiable { var id: Int64; var time: Date; var heard: String; var action: String; var target: String; var result: String }

    @Published private(set) var unlocked = false
    @Published private(set) var rows: [Row] = []
    @Published var message = ""
    @Published var recording: Bool = UserDefaults.standard.object(forKey: "journalRecording") as? Bool ?? true {
        didSet { UserDefaults.standard.set(recording, forKey: "journalRecording") }
    }

    private var db: OpaquePointer?
    private let queue = DispatchQueue(label: "autopilot.journal")
    private var lockTimer: Timer?
    let fileURL: URL

    private init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("autopilot-mac")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        fileURL = dir.appendingPathComponent("history.sqlite")
        if sqlite3_open(fileURL.path, &db) == SQLITE_OK {
            sqlite3_exec(db, "CREATE TABLE IF NOT EXISTS log (id INTEGER PRIMARY KEY AUTOINCREMENT, ts REAL, heard TEXT, action TEXT, target TEXT, result TEXT)", nil, nil, nil)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        }
    }

    // MARK: writing (always works, no prompt; text only)
    func log(heard: String, action: String, target: String = "", result: String) {
        guard recording else { return }
        queue.async {
            var st: OpaquePointer?
            guard sqlite3_prepare_v2(self.db, "INSERT INTO log (ts, heard, action, target, result) VALUES (?,?,?,?,?)", -1, &st, nil) == SQLITE_OK else { return }
            let T = unsafeBitCast(-1, to: sqlite3_destructor_type.self)       // SQLITE_TRANSIENT
            sqlite3_bind_double(st, 1, Date().timeIntervalSince1970)
            sqlite3_bind_text(st, 2, heard, -1, T); sqlite3_bind_text(st, 3, action, -1, T)
            sqlite3_bind_text(st, 4, target, -1, T); sqlite3_bind_text(st, 5, result, -1, T)
            sqlite3_step(st); sqlite3_finalize(st)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: self.fileURL.path)
        }
    }

    // MARK: reading (behind Touch ID)
    func unlock() {
        let ctx = LAContext()
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) else {
            message = "This Mac cannot ask for Touch ID or a password."; return
        }
        ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Show your Autopilot history") { ok, _ in
            DispatchQueue.main.async {
                guard ok else { self.message = "Not unlocked."; return }
                self.message = ""; self.unlocked = true; self.reload(); self.armLock()
            }
        }
    }

    func lock() {
        lockTimer?.invalidate(); lockTimer = nil
        unlocked = false; rows = []
    }

    private func armLock() {
        lockTimer?.invalidate()
        lockTimer = Timer.scheduledTimer(withTimeInterval: 90, repeats: false) { [weak self] _ in self?.lock() }
    }

    func touch() { if unlocked { armLock() } }

    func reload() {
        guard unlocked else { return }
        queue.async {
            var out: [Row] = []
            var st: OpaquePointer?
            if sqlite3_prepare_v2(self.db, "SELECT id, ts, heard, action, target, result FROM log ORDER BY id DESC LIMIT 300", -1, &st, nil) == SQLITE_OK {
                func s(_ i: Int32) -> String { sqlite3_column_text(st, i).map { String(cString: $0) } ?? "" }
                while sqlite3_step(st) == SQLITE_ROW {
                    out.append(Row(id: sqlite3_column_int64(st, 0), time: Date(timeIntervalSince1970: sqlite3_column_double(st, 1)),
                                   heard: s(2), action: s(3), target: s(4), result: s(5)))
                }
            }
            sqlite3_finalize(st)
            DispatchQueue.main.async { if self.unlocked { self.rows = out } }
        }
    }

    func delete(_ id: Int64) {
        guard unlocked else { return }
        _ = queue.sync { sqlite3_exec(self.db, "DELETE FROM log WHERE id = \(id)", nil, nil, nil) }
        reload(); armLock()
    }

    func clearAll() {
        guard unlocked else { return }
        queue.sync { sqlite3_exec(self.db, "DELETE FROM log", nil, nil, nil); sqlite3_exec(self.db, "VACUUM", nil, nil, nil) }
        reload(); armLock()
    }
}

struct HistoryPane: View {
    @ObservedObject private var j = Journal.shared
    @State private var confirmClear = false
    private static let fmt: DateFormatter = { let f = DateFormatter(); f.dateFormat = "d MMM  HH:mm:ss"; return f }()

    var body: some View {
        Card {
            SettingRow(symbol: "record.circle", title: "Record history", subtitle: "What you said, when, and what it did. Text only: no audio, no screenshots.") {
                Toggle("", isOn: $j.recording).labelsHidden().toggleStyle(.switch)
            }
            SettingRow(symbol: j.unlocked ? "lock.open" : "lock", title: j.unlocked ? "Unlocked" : "Locked",
                       subtitle: j.unlocked ? "Locks again by itself after 90 seconds" : (j.message.isEmpty ? "Touch ID or your Mac password is needed to look inside" : j.message), divider: false) {
                if j.unlocked { Button("Lock") { j.lock() } }
                else { Button { j.unlock() } label: { Label("Unlock", systemImage: "touchid") }.buttonStyle(.borderedProminent) }
            }
        }.padding(.bottom, 14)
        if j.unlocked {
            Card {
                if j.rows.isEmpty {
                    SettingRow(symbol: "tray", title: "Nothing yet", subtitle: "Say something to Autopilot and it will show up here.", divider: false) { EmptyView() }
                }
                ForEach(j.rows) { r in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: icon(r.result)).foregroundStyle(color(r.result)).frame(width: 16).padding(.top, 2)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(r.heard.isEmpty ? "—" : "“\(r.heard)”").font(.system(size: 12, weight: .medium)).lineLimit(2)
                            Text("\(r.action)\(r.target.isEmpty ? "" : " · " + r.target) · \(r.result)").font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                            Text(Self.fmt.string(from: r.time)).font(.system(size: 10.5)).foregroundStyle(.tertiary)
                        }
                        Spacer()
                        Button { j.delete(r.id) } label: { Image(systemName: "trash").foregroundStyle(.secondary) }.buttonStyle(.plain)
                    }.padding(.horizontal, 14).padding(.vertical, 7)
                }
                HStack {
                    Button("Refresh") { j.reload(); j.touch() }
                    Spacer()
                    Button("Clear all history…", role: .destructive) { confirmClear = true }.disabled(j.rows.isEmpty)
                }.padding(14)
            }
            .confirmationDialog("Delete all history? This cannot be undone.", isPresented: $confirmClear) {
                Button("Delete everything", role: .destructive) { j.clearAll() }
            }
        }
    }
    private func icon(_ r: String) -> String { r.hasPrefix("done") ? "checkmark.circle.fill" : ((r.hasPrefix("declined") || r.hasPrefix("refused")) ? "xmark.circle" : "questionmark.circle") }
    private func color(_ r: String) -> Color { r.hasPrefix("done") ? .green : .secondary }
}
