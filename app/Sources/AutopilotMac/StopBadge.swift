import SwiftUI
import Carbon.HIToolbox

/// Always-visible, clickable STOP pill (top-center of the screen) while the agent cursor is on screen.
/// Also registers a global hotkey (Option+Esc) that stops everything; needs no macOS permission.
struct StopBadgeView: View {
    @ObservedObject var agent: AgentModel
    @State private var pulse = false

    private var isAnswer: Bool { if case .answer = agent.voice { return true }; return false }

    private var title: String {
        if agent.stopped { return "Stopped" }
        switch agent.voice {
        case .listening: return agent.tapMode ? "Listening…  (pause to send)" : "Listening…  (release \(agent.talkKey.label))"
        case .thinking: return "Thinking…"
        case .confirm(let app, _): return "Open \(app)?"
        case .confirmTask(let name, _): return "Run “\(name)”?"
        case .confirmQuit(let a, _): return "Quit \(a)?"
        case .confirmReveal(let path, _): return "Select “\((path as NSString).lastPathComponent)” in Finder?"
        case .confirmPath(let path, _): return "Open “\((path as NSString).lastPathComponent)” in Finder?"
        case .confirmURL(let title, _, _): return "Open \(title) in browser?"
        case .message(let m): return m
        case .answer(let a): return a
        case .suggest: return "Suggestions"
        case .agentStep(let t): return t
        case .agentThinking(let t): return t
        case .countdown(let t): return t
        case .recording(let n): return "Recording…  \(n) step\(n == 1 ? "" : "s")"
        case .step(let t, let real): return (real ? "" : "Dry-run  ") + t
        case .idle: return agent.status == "Idle" ? "Autopilot active" : agent.status
        }
    }

    @ViewBuilder private var leadingIcon: some View {
        if agent.stopped {
            Image(systemName: "pause.circle.fill").font(.system(size: 11)).foregroundStyle(.secondary)
        } else {
            switch agent.voice {
            case .listening, .recording:
                Circle().fill(Color.red).frame(width: 8, height: 8)
                    .opacity(pulse ? 0.35 : 1)
                    .animation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true), value: pulse)
            case .thinking, .agentThinking:
                ProgressView().controlSize(.mini).frame(width: 12, height: 12)
            case .message(let m):
                let ok = ["Opened", "Selected", "Done", "Saved", "Hidden"].contains { m.hasPrefix($0) }
                Image(systemName: ok ? "checkmark.circle.fill" : "info.circle.fill")
                    .font(.system(size: 11.5))
                    .foregroundStyle(ok ? Color.green.opacity(0.9) : Color.secondary)
            default:
                Image(systemName: "sparkles").font(.system(size: 11, weight: .semibold)).foregroundStyle(Color(Theme.accentA))
            }
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            leadingIcon
            VStack(alignment: .leading, spacing: 2) {
                if let h = agent.voice.heard, !agent.stopped {
                    Text("Heard: “\(h)”").font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                if case .answer(let a) = agent.voice, let img = agent.shot {
                    AnswerCard(text: a, image: img)
                } else if case .thinking = agent.voice, let img = agent.shot {
                    HStack(spacing: 12) {
                        ScanThumb(image: img, scanning: true)
                        Text("Looking at the screen…").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                    }
                } else if case .suggest = agent.voice, agent.planGoal != nil {
                    Text("Plan ready — see the window in the centre").font(.system(size: 12, weight: .medium))
                } else if case .suggest(let items) = agent.voice {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Suggestions · press 1–3, Esc cancels").font(.system(size: 11)).foregroundStyle(.secondary)
                        ForEach(items.indices, id: \.self) { i in
                            Button { VoiceController.shared.choose(i) } label: {
                                HStack(spacing: 8) {
                                    Text("\(i + 1)").font(.system(size: 11, weight: .bold, design: .rounded)).frame(width: 18, height: 18)
                                        .background(Circle().fill(Color.primary.opacity(0.16)))
                                    Text(items[i].label).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                                    if items[i].risk != .safe {
                                        Label(items[i].risk.label, systemImage: items[i].risk.symbol).font(.system(size: 10.5)).foregroundStyle(.orange).labelStyle(.titleAndIcon)
                                    }
                                }
                                .padding(.vertical, 2).padding(.horizontal, 4)
                                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.05)))
                                .contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                        if let n = items.first?.note, !n.isEmpty {
                            Text(n).font(.system(size: 10.5)).foregroundStyle(.orange).lineLimit(3).frame(width: 380, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                } else if case .countdown = agent.voice {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(title).font(.system(size: 12, weight: .medium)).lineLimit(1)
                        ProgressView(value: agent.countdown).progressViewStyle(.linear).tint(.green).frame(width: 190)
                    }
                } else {
                Text(title).font(.system(size: 12, weight: .medium))
                    .lineLimit(isAnswer ? 10 : 2)
                    .multilineTextAlignment(.leading)
                    .frame(width: isAnswer ? 470 : nil, alignment: .leading)     // fixed width so the height is computed correctly
                    .fixedSize(horizontal: !isAnswer, vertical: true)
                }
            }
            if !agent.stopped {
                if agent.voice.isConfirm {
                    pill("OK  ⏎", .green) { VoiceController.shared.confirmYes() }
                    pill("No  Esc", .gray) { VoiceController.shared.confirmNo() }
                } else if case .countdown = agent.voice {
                    pill("Now  ⏎", .green) { VoiceController.shared.countdownNow() }
                    pill("Cancel  Esc", .gray) { VoiceController.shared.cancelCountdown() }
                } else if case .agentStep = agent.voice {
                    pill("Click  ⏎", .green) { AgentLoop.shared.confirm() }
                    pill("Stop  Esc", .red) { agent.stop() }
                } else if case .suggest = agent.voice {
                    pill("Cancel  Esc", .gray) { agent.voice = .idle }
                } else if isAnswer {
                    pill("Reply", Color(Theme.accentB)) { VoiceController.shared.replyFromCard() }
                    pill("Close  ⏎", .gray) { agent.voice = .idle }
                } else if case .recording = agent.voice {
                    pill("Finish", .green) { TaskRunner.shared.finishRecording() }
                    pill("Discard", .gray) { TaskRunner.shared.discardRecording() }
                } else if case .step(_, let real) = agent.voice {
                    pill((real ? "Click" : "Next") + "  ⏎", .green) { TaskRunner.shared.confirmStep() }
                    pill("Cancel  Esc", .gray) { agent.stop() }
                } else if case .message = agent.voice {
                    EmptyView()
                } else {
                    if agent.touchIDPromptActive {
                        pill("1 раз", agent.touchIDGraceChoice == 0 ? .blue : .secondary) {
                            agent.touchIDGraceChoice = 0
                        }
                        pill("+15с", agent.touchIDGraceChoice == 15 ? .blue : .secondary) {
                            agent.touchIDGraceChoice = 15
                        }
                        pill("+1м", agent.touchIDGraceChoice == 60 ? .blue : .secondary) {
                            agent.touchIDGraceChoice = 60
                        }
                        pill("+1ч", agent.touchIDGraceChoice == 3600 ? .blue : .secondary) {
                            agent.touchIDGraceChoice = 3600
                        }
                    } else if agent.touchIDGraceRemaining > 0 {
                        pill("Touch ID \(Biometric.formattedGrace(agent.touchIDGraceRemaining)) ×", .green) {
                            Biometric.revokeGrace()
                        }
                    }
                    pill("Stop  \(agent.stopKey.label)", .red) { agent.stop() }
                }
            }
        }
        .padding(.horizontal, 13).padding(.vertical, 8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.primary.opacity(0.12)))
        .shadow(color: .black.opacity(0.22), radius: 10, y: 3)
        .fixedSize()
        .onAppear { pulse = true }
    }

    private func pill(_ t: String, _ c: Color, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(t).font(.system(size: 11.5, weight: .semibold))
                .padding(.horizontal, 9).padding(.vertical, 3.5)
                .background(Capsule().fill(c.opacity(0.88))).foregroundStyle(.white)
        }.buttonStyle(.plain)
    }
}

extension VoiceState {
    /// Answers, questions, choices and steps appear next to the orb; listening / thinking / stop stay in the top bar.
    var nearCursor: Bool {
        switch self {
        case .idle, .listening, .thinking, .recording: return false
        default: return true
        }
    }
}

final class StopBadge {
    private var panel: NSPanel?
    private var hideWork: DispatchWorkItem?
    private let agent: AgentModel
    var cursorPoint: (() -> CGPoint?)?
    private var follow: Timer?
    private var lastCursorPos: CGPoint?
    private var lastVoiceState: VoiceState?

    private func syncFollow() {
        let near = agent.voice.nearCursor && !agent.stopped
        if near && follow == nil {
            follow = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
                guard let self = self, let p = self.panel, p.isVisible else { return }
                let cur = self.cursorPoint?()
                let voiceChanged = self.agent.voice != self.lastVoiceState
                let moved: Bool
                if let c = cur, let prev = self.lastCursorPos {
                    moved = abs(c.x - prev.x) >= 0.5 || abs(c.y - prev.y) >= 0.5
                } else {
                    moved = (cur != nil) != (self.lastCursorPos != nil)
                }
                guard voiceChanged || moved else { return }
                self.lastCursorPos = cur
                self.lastVoiceState = self.agent.voice
                self.place(p, resize: voiceChanged)
            }
        } else if !near {
            follow?.invalidate(); follow = nil
            lastCursorPos = nil; lastVoiceState = nil
        }
    }

    init(agent: AgentModel) {
        self.agent = agent
        let host = NSHostingView(rootView: StopBadgeView(agent: agent))
        host.frame = CGRect(origin: .zero, size: host.fittingSize.width > 0 ? host.fittingSize : CGSize(width: 260, height: 36))
        let p = NSPanel(contentRect: host.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.contentView = host
        p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = false
        p.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)   // above the cursor overlay
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        p.hidesOnDeactivate = false
        p.isMovableByWindowBackground = false
        panel = p
    }

    var frame: NSRect? { (panel?.isVisible ?? false) ? panel?.frame : nil }
    /// The plate changes size when content arrives (screenshot, answer): re-centre a few times while it settles.
    func relayout() {
        for d in [0.03, 0.15, 0.4, 0.8] { DispatchQueue.main.asyncAfter(deadline: .now() + d) { [weak self] in if let p = self?.panel, p.isVisible { self?.place(p, resize: true) } } }
    }

    /// active: agent cursor is on screen. stopped: show "Stopped" for 2 s, then hide.
    func update(active: Bool, stopped: Bool) {
        hideWork?.cancel()
        syncFollow()
        guard let p = panel else { return }
        if stopped {
            place(p, resize: true); p.orderFrontRegardless()
            let w = DispatchWorkItem { [weak p] in p?.orderOut(nil) }
            hideWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: w)
        } else if active {
            lastVoiceState = agent.voice
            lastCursorPos = cursorPoint?()
            place(p, resize: true); p.orderFrontRegardless()
            for d in [0.05, 0.25, 0.6] { DispatchQueue.main.asyncAfter(deadline: .now() + d) { [weak self] in self?.place(p, resize: true) } }
        } else {
            p.orderOut(nil)
        }
    }

    private func place(_ p: NSPanel, resize: Bool = true) {
        guard let s = NSScreen.active ?? NSScreen.main else { return }
        if resize, let host = p.contentView as? NSHostingView<StopBadgeView> {
            host.layoutSubtreeIfNeeded()
            let f = host.fittingSize
            p.setContentSize(CGSize(width: max(f.width, 60), height: max(f.height, 36)))
        }
        let f = s.visibleFrame
        if agent.voice.nearCursor, !agent.stopped, let c = cursorPoint?() {
            // right of the orb (flips to the left near the edge), top of the bubble just above the orb's centre
            let w = p.frame.width, h = p.frame.height, sf = s.frame
            var x = sf.minX + c.x + 26
            if x + w > f.maxX - 8 { x = sf.minX + c.x - 26 - w }
            x = max(f.minX + 8, min(x, f.maxX - w - 8))
            var y = sf.maxY - c.y + 14 - h
            y = max(f.minY + 70, min(y, f.maxY - h - 8))
            p.setFrameOrigin(CGPoint(x: x, y: y))
            return
        }
        p.setFrameOrigin(CGPoint(x: f.midX - p.frame.width / 2, y: f.maxY - p.frame.height - 8))
    }
}

/// Bottom-of-screen cheat sheet: which keys work RIGHT NOW. Click-through, never takes focus.
struct HintBarView: View {
    @ObservedObject var agent: AgentModel
    private var items: [(keys: [String], label: String)] {
        let talk = agent.talkKey.label, stop = agent.stopKey.label
        if agent.stopped { return [(["Resume"], "from the menu bar icon")] }
        switch agent.voice {
        case .listening: return [agent.tapMode ? ([talk], "send") : ([talk], "release to send"), (["Esc"], "cancel")]
        case .thinking: return [(["Esc"], "cancel")]
        case .confirm, .confirmTask, .confirmPath, .confirmReveal, .confirmQuit, .confirmURL: return [(["⏎"], "OK"), (["Esc"], "No"), agent.dialogue ? (["● listening"], "say yes / no") : ([talk], agent.tapMode ? "tap and say yes / no" : "hold and say yes / no")]
        case .suggest where agent.planGoal != nil: return [(["⏎"], "approve all"), (["1", "2", "3"], "only that step"), (["Esc"], "cancel")]
        case .suggest: return [(["1", "2", "3"], "choose"), (["⏎"], "first"), (["Esc"], "cancel"), agent.dialogue ? (["● listening"], "say a number") : ([talk], "say a number")]
        case .answer: return [(["⏎"], "close"), ([talk], "reply")]
        case .countdown: return [(["⏎"], "do it now"), (["Esc"], "cancel")]
        case .step(_, let real): return real ? [(["⏎"], "click"), (["Esc"], "stop")] : [(["⏎"], "next"), (["Esc"], "stop"), agent.dialogue ? (["● listening"], "say yes") : ([talk], "say yes")]
        case .agentStep: return [(["⏎"], "click"), (["Esc"], "stop")]
        case .agentThinking: return [(["Esc"], "cancel")]
        case .recording: return [([stop], "stop")]
        case .message: return []
        case .idle: return [([talk], agent.tapMode ? "tap to talk" : "hold to talk"), ([stop], "stop")]
        }
    }
    var body: some View {
        HStack(spacing: 8) {
            ForEach(items.indices, id: \.self) { i in
                HStack(spacing: 6) {
                    ForEach(items[i].keys, id: \.self) { k in
                        Text(k).font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .padding(.horizontal, 5).padding(.vertical, 1.5)
                            .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(Color.primary.opacity(0.10)))
                            .foregroundStyle(.primary)
                    }
                    Text(items[i].label).font(.system(size: 11, weight: .medium))
                }
                .padding(.horizontal, 9).padding(.vertical, 4)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.14)))
                .foregroundStyle(.primary.opacity(0.9))
                .shadow(color: .black.opacity(0.18), radius: 5, y: 2)
            }
        }
        .fixedSize()
    }
}

final class HintBar {
    private let panel: NSPanel
    private let host: NSHostingView<HintBarView>
    init(agent: AgentModel) {
        host = NSHostingView(rootView: HintBarView(agent: agent))
        panel = NSPanel(contentRect: CGRect(origin: .zero, size: CGSize(width: 400, height: 30)), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = host
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        panel.ignoresMouseEvents = true                  // purely informational
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.hidesOnDeactivate = false
    }
    var frameBottom: CGFloat? { panel.isVisible ? panel.frame.minY : nil }
    var anchor: (() -> NSRect?)?                         // the dialog plate: the keys sit right under it
    private var active = false
    func update(active: Bool) {
        self.active = active
        guard active else { return panel.orderOut(nil) }
        place(); panel.orderFrontRegardless()
        relayout()
    }
    func relayout() {
        for d in [0.03, 0.15, 0.4, 0.8] { DispatchQueue.main.asyncAfter(deadline: .now() + d) { [weak self] in if self?.active == true { self?.place() } } }
    }
    private func place() {
        guard let s = NSScreen.active ?? NSScreen.main else { return }
        host.layoutSubtreeIfNeeded()
        let f = host.fittingSize
        panel.setContentSize(CGSize(width: max(f.width, 60), height: max(f.height, 26)))
        let v = s.visibleFrame
        if let a = anchor?(), a.height > 0 {
            panel.setFrameOrigin(CGPoint(x: a.midX - panel.frame.width / 2, y: a.minY - panel.frame.height - 8))
        } else {
            panel.setFrameOrigin(CGPoint(x: v.midX - panel.frame.width / 2, y: v.maxY - panel.frame.height - 52))
        }
    }
}

/// Screenshot thumbnail the model saw. While `scanning`, a light bar sweeps over it.
struct ScanThumb: View {
    let image: NSImage
    var scanning: Bool
    @State private var sweep = false
    var body: some View {
        Image(nsImage: image).resizable().aspectRatio(contentMode: .fit).frame(width: 210)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.18)))
            .overlay {
                if scanning {
                    GeometryReader { g in
                        LinearGradient(colors: [.clear, Color(Theme.accentA).opacity(0.55), .clear], startPoint: .top, endPoint: .bottom)
                            .frame(height: 36).offset(y: sweep ? g.size.height : -36)
                            .animation(.easeInOut(duration: 1.3).repeatForever(autoreverses: false), value: sweep)
                    }.clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous)).allowsHitTesting(false)
                }
            }
            .shadow(color: .black.opacity(0.25), radius: 5, y: 2)
            .onAppear { sweep = true }
    }
}

/// Answer as a card: thumbnail left, bullet lines right (fade in one by one), model tag at the bottom.
struct AnswerCard: View {
    let text: String
    let image: NSImage
    @State private var shown = false
    private var lines: [String] { text.split(separator: "\n").map(String.init).filter { !$0.hasPrefix("— ") && !$0.trimmingCharacters(in: .whitespaces).isEmpty } }
    private var tag: String? { text.split(separator: "\n").map(String.init).last { $0.hasPrefix("— ") } }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 14) {
                ScanThumb(image: image, scanning: false)
                    .scaleEffect(shown ? 1 : 0.92).opacity(shown ? 1 : 0).animation(.spring(response: 0.45, dampingFraction: 0.8), value: shown)
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(lines.indices, id: \.self) { i in
                        let l = lines[i]
                        let bullet = l.hasPrefix("• ") || l.hasPrefix("- ") || l.hasPrefix("* ")
                        let body = bullet ? String(l.dropFirst(2)) : l
                        HStack(alignment: .top, spacing: 7) {
                            if bullet { Circle().fill(Color(Theme.accentA)).frame(width: 5, height: 5).padding(.top, 6) }
                            Text((try? AttributedString(markdown: body, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(body))
                                .font(.system(size: 12.5)).fixedSize(horizontal: false, vertical: true)
                        }
                        .opacity(shown ? 1 : 0).offset(y: shown ? 0 : 6)
                        .animation(.easeOut(duration: 0.35).delay(0.15 + Double(i) * 0.12), value: shown)
                    }
                }.frame(width: 330, alignment: .leading)
            }
            if let t = tag { Text(t).font(.system(size: 10.5)).foregroundStyle(.tertiary) }
        }
        .onAppear { shown = true }
    }
}

struct HotKeySpec: Codable, Equatable {
    var key: UInt32      // virtual key code
    var mods: UInt32     // Carbon modifier flags (cmdKey, optionKey, controlKey, shiftKey)
    var label: String    // e.g. "⌥ Space"

    static let defaultTalk = HotKeySpec(key: UInt32(kVK_Space), mods: UInt32(optionKey), label: "⌥ Space")
    static let defaultType = HotKeySpec(key: UInt32(kVK_Return), mods: UInt32(optionKey), label: "⌥ Return")
    static let defaultClaudeCLI = HotKeySpec(key: UInt32(kVK_ANSI_C), mods: UInt32(controlKey | optionKey), label: "⌃⌥ C")
    static let defaultAgyCLI = HotKeySpec(key: UInt32(kVK_ANSI_A), mods: UInt32(controlKey | optionKey), label: "⌃⌥ A")
    static let defaultStop = HotKeySpec(key: UInt32(kVK_Escape), mods: UInt32(optionKey), label: "⌥ Esc")

    static func from(event e: NSEvent) -> HotKeySpec? {
        let f = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var mods: UInt32 = 0, sym = ""
        if f.contains(.control) { mods |= UInt32(controlKey); sym += "⌃" }
        if f.contains(.option)  { mods |= UInt32(optionKey);  sym += "⌥" }
        if f.contains(.shift)   { mods |= UInt32(shiftKey);   sym += "⇧" }
        if f.contains(.command) { mods |= UInt32(cmdKey);     sym += "⌘" }
        guard mods != 0 else { return nil }                  // a global shortcut needs at least one modifier
        let names: [UInt16: String] = [49: "Space", 53: "Esc", 36: "Return", 48: "Tab", 51: "Delete",
            123: "←", 124: "→", 125: "↓", 126: "↑", 122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5",
            97: "F6", 98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12"]
        let name = names[e.keyCode] ?? (e.charactersIgnoringModifiers ?? "?").uppercased()
        return HotKeySpec(key: UInt32(e.keyCode), mods: mods, label: "\(sym) \(name)")
    }
}

enum GlobalHotKeys {
    private static var refs: [EventHotKeyRef?] = [nil, nil, nil, nil, nil]
    private static var stop: (() -> Void)?, down: (() -> Void)?, up: (() -> Void)?
    private static var enter: (() -> Void)?, esc: (() -> Void)?
    static var digit: ((Int) -> Void)?
    static var typeOpen: (() -> Void)?
    static var launchCLI: ((String) -> Void)?

    /// Installs the handlers once. Shortcuts themselves are set with bind().
    static func install(onStop: @escaping () -> Void, onTalkDown: @escaping () -> Void, onTalkUp: @escaping () -> Void,
                        onEnter: @escaping () -> Void, onEsc: @escaping () -> Void) {
        stop = onStop; down = onTalkDown; up = onTalkUp; enter = onEnter; esc = onEsc
        var specs = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                     EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &hk)
            let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            if hk.id == 1 && pressed { GlobalHotKeys.stop?() }
            if hk.id == 2 { pressed ? GlobalHotKeys.down?() : GlobalHotKeys.up?() }
            if (hk.id == 3 || hk.id == 5) && pressed { GlobalHotKeys.enter?() }
            if hk.id == 10 && pressed { GlobalHotKeys.launchCLI?("claude") }
            if hk.id == 11 && pressed { GlobalHotKeys.launchCLI?("agy") }
            if hk.id == 9 && pressed { GlobalHotKeys.typeOpen?() }
            if hk.id == 4 && pressed { GlobalHotKeys.esc?() }
            if (6...8).contains(hk.id) && pressed { GlobalHotKeys.digit?(Int(hk.id) - 6) }
            return noErr
        }, 2, &specs, nil, nil)
    }

    private static var keyRefs: [String: [EventHotKeyRef?]] = [:]

    /// Enter / Esc / 1-3 are grabbed ONLY while they mean something on screen and released right after.
    static func setKeys(enter: Bool, esc: Bool, digits: Bool) {
        func set(_ group: String, _ on: Bool, _ keys: [(Int, Int)]) {
            if on && keyRefs[group] == nil {
                var refs: [EventHotKeyRef?] = []
                for (code, id) in keys {
                    var r: EventHotKeyRef?
                    RegisterEventHotKey(UInt32(code), 0, EventHotKeyID(signature: OSType(0x4150_4B53), id: UInt32(id)), GetApplicationEventTarget(), 0, &r)
                    refs.append(r)
                }
                keyRefs[group] = refs
            } else if !on, let refs = keyRefs[group] {
                refs.forEach { if let r = $0 { UnregisterEventHotKey(r) } }
                keyRefs[group] = nil
            }
        }
        set("enter", enter, [(kVK_Return, 3), (kVK_ANSI_KeypadEnter, 5)])
        set("esc", esc, [(kVK_Escape, 4)])
        set("digits", digits, [(kVK_ANSI_1, 6), (kVK_ANSI_2, 7), (kVK_ANSI_3, 8), (kVK_ANSI_Keypad1, 6), (kVK_ANSI_Keypad2, 7), (kVK_ANSI_Keypad3, 8)])
    }

    /// slot 0 = stop, 1 = talk, 2 = type. Returns "" if OK, else a short reason (e.g. already used by another app).
    @discardableResult
    static func bind(slot: Int, _ spec: HotKeySpec) -> String {
        if let r = refs[slot] { UnregisterEventHotKey(r); refs[slot] = nil }
        var ref: EventHotKeyRef?
        let st = RegisterEventHotKey(spec.key, spec.mods, EventHotKeyID(signature: OSType(0x4150_4B53), id: UInt32(slot == 2 ? 9 : slot == 3 ? 10 : slot == 4 ? 11 : slot + 1)),
                                     GetApplicationEventTarget(), 0, &ref)
        if st == noErr { refs[slot] = ref; return "" }
        return st == OSStatus(eventHotKeyExistsErr) ? "Already used by another app. Pick a different shortcut." : "Could not register (error \(st))."
    }
}

extension VoiceState {
    var heard: String? {
        switch self {
        case .confirm(_, let h), .confirmTask(_, let h), .confirmPath(_, let h), .confirmReveal(_, let h), .confirmQuit(_, let h), .confirmURL(_, _, let h): return h
        default: return nil
        }
    }
    var wantsEnter: Bool { switch self { case .step, .answer, .suggest, .countdown, .agentStep: return true; default: return isConfirm } }
    var wantsEsc: Bool { switch self { case .listening, .thinking, .agentThinking: return true; default: return wantsEnter } }
    var isConfirm: Bool { switch self { case .confirm, .confirmTask, .confirmPath, .confirmReveal, .confirmQuit, .confirmURL: return true; default: return false } }
    var isMessage: Bool { if case .message = self { return true }; return false }
}


/// Full plan in a centre window: goal, every step with its risk, notes, and the keys.
struct PlanView: View {
    @ObservedObject var agent: AgentModel
    var body: some View {
        if case .suggest(let items) = agent.voice, let goal = agent.planGoal {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    Image(systemName: "list.bullet.clipboard").foregroundStyle(Color(Theme.accentA))
                    Text("Plan").font(.system(size: 16, weight: .semibold))
                    Spacer()
                    Text("nothing runs until you approve").font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Text("“\(goal)”").font(.system(size: 12.5)).foregroundStyle(.secondary).lineLimit(2)
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(items.indices, id: \.self) { i in
                        HStack(spacing: 10) {
                            Text("\(i + 1)").font(.system(size: 12, weight: .bold, design: .rounded)).frame(width: 24, height: 24)
                                .background(Circle().fill(Color.primary.opacity(0.14)))
                            VStack(alignment: .leading, spacing: 1) {
                                Text(items[i].label).font(.system(size: 13.5, weight: .medium))
                                Text(items[i].path.isEmpty ? items[i].target : items[i].path).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            }
                            Spacer()
                            Label(items[i].risk == .safe ? "safe" : items[i].risk.label, systemImage: items[i].risk.symbol)
                                .font(.system(size: 11)).foregroundStyle(items[i].risk == .safe ? Color.green : Color.orange)
                            Button("Only this") { VoiceController.shared.choose(i) }.controlSize(.small)
                        }
                        .padding(10).background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.06)))
                    }
                }
                if let n = items.first?.note, !n.isEmpty {
                    Label(n, systemImage: "exclamationmark.triangle").font(.system(size: 11)).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Spacer()
                    Button("Cancel  Esc") { agent.voice = .idle }
                    Button("Approve all  ⏎") { VoiceController.shared.approveAll() }.buttonStyle(.borderedProminent).tint(.green)
                }
            }
            .padding(20).frame(width: 520)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Color.primary.opacity(0.12)))
            .shadow(radius: 24, y: 8)
            .padding(30)
        }
    }
}

final class PlanWindow {
    private let panel: NSPanel
    private let host: NSHostingView<PlanView>
    init(agent: AgentModel) {
        host = NSHostingView(rootView: PlanView(agent: agent))
        panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 580, height: 300), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = host
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.hidesOnDeactivate = false
    }
    func update(visible: Bool) {
        guard visible else { return panel.orderOut(nil) }
        for d in [0.0, 0.1, 0.3] {
            DispatchQueue.main.asyncAfter(deadline: .now() + d) { [weak self] in
                guard let self = self, let s = NSScreen.active ?? NSScreen.main else { return }
                self.host.layoutSubtreeIfNeeded()
                let f = self.host.fittingSize
                self.panel.setContentSize(f)
                let v = s.visibleFrame
                self.panel.setFrameOrigin(CGPoint(x: v.midX - f.width / 2, y: v.midY - f.height / 2 + 40))
                self.panel.orderFrontRegardless()
            }
        }
    }
}

struct AccessGateView: View {
    @ObservedObject var agent: AgentModel

    private var tileColumns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 10), count: 4)
    }

    @ViewBuilder private func tileGrid(for prompt: AppAccessPrompt, apps: [String]) -> some View {
        LazyVGrid(columns: tileColumns, spacing: 10) {
            ForEach(apps, id: \.self) { appName in
                let selected = AgentModel.matchesAppName(appName, prompt.appName)
                let isDef = AgentModel.matchesAppName(appName, agent.defaultAllowedApp)
                let accent: Color = (selected && prompt.isDefaultApp && prompt.totalSeconds > 0) ? .green : (selected ? .blue : .clear)
                Button {
                    agent.selectAccessPromptApp(appName)
                } label: {
                    VStack(spacing: 6) {
                        ZStack(alignment: .topTrailing) {
                            Image(nsImage: agent.appIcon(for: appName))
                                .resizable()
                                .interpolation(.high)
                                .frame(width: 36, height: 36)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            if isDef {
                                Image(systemName: "star.fill")
                                    .font(.system(size: 8.5, weight: .bold))
                                    .foregroundStyle(.secondary)
                                    .offset(x: 5, y: -4)
                            }
                        }
                        Text(appName)
                            .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .padding(.horizontal, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(selected ? accent.opacity(0.16) : Color.primary.opacity(0.06))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(selected ? accent.opacity(0.85) : Color.primary.opacity(0.08), lineWidth: selected ? 1.5 : 1)
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    var body: some View {
        if let prompt = agent.accessPrompt, !agent.stopped {
            let apps = agent.runningTileApps(ensuring: prompt.appName)
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Разрешить Autopilot доступ к программе")
                        .font(.system(size: 15, weight: .semibold))
                    if prompt.isDefaultApp && prompt.totalSeconds > 0 {
                        Text("По умолчанию «\(prompt.appName)» · продолжение через \(prompt.remainingSeconds)с")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    } else if prompt.totalSeconds > 0 {
                        Text("Запрос доступа к «\(prompt.appName)» · подтвердите Touch ID (\(prompt.remainingSeconds)с)")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Выбрано «\(prompt.appName)» · подтвердите Touch ID")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                }

                if prompt.totalSeconds > 0 {
                    ProgressView(value: Double(prompt.remainingSeconds) / Double(max(1, prompt.totalSeconds)))
                        .progressViewStyle(.linear)
                        .tint(prompt.isDefaultApp ? .green : .orange)
                }

                if apps.count > 8 {
                    ScrollView {
                        tileGrid(for: prompt, apps: apps)
                    }
                    .frame(maxHeight: 210)
                } else {
                    tileGrid(for: prompt, apps: apps)
                }

                HStack(spacing: 6) {
                    Label("Touch ID окно:", systemImage: "touchid")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    ForEach([(0, "1 раз"), (15, "+15с"), (60, "+1м"), (3600, "+1ч")], id: \.0) { secs, label in
                        Button {
                            agent.accessPrompt?.graceSeconds = secs
                        } label: {
                            Text(label)
                                .font(.system(size: 11.5, weight: .semibold))
                                .padding(.horizontal, 9).padding(.vertical, 4)
                                .background(Capsule().fill(prompt.graceSeconds == secs ? Color.blue : Color.primary.opacity(0.10)))
                                .foregroundStyle(prompt.graceSeconds == secs ? .white : .primary)
                        }.buttonStyle(.plain)
                    }
                }

                if !AgentModel.matchesAppName(prompt.appName, agent.defaultAllowedApp) {
                    Toggle("Сделать «\(prompt.appName)» программой по умолчанию", isOn: Binding(
                        get: { agent.accessPrompt?.makeDefault ?? false },
                        set: { agent.accessPrompt?.makeDefault = $0 }
                    ))
                    .font(.system(size: 12.5))
                }

                HStack(spacing: 8) {
                    Button("Отмена  Esc") {
                        agent.denyAccessPrompt(reason: "Access cancelled by user.")
                    }
                    Button("Окно…") {
                        agent.openWindowPickerFromAccessPrompt()
                    }
                    Spacer()
                    if prompt.isDefaultApp && prompt.totalSeconds > 0 && prompt.graceSeconds == 0 {
                        Button("Разрешить  ⏎") {
                            agent.approveAccessPrompt(auto: false)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.green)
                    } else {
                        Button {
                            agent.approveAccessPrompt(auto: false, requireTouchID: true)
                        } label: {
                            Label("Подтвердить Touch ID", systemImage: "touchid")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.blue)
                    }
                }
            }
            .padding(20)
            .frame(width: 500)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Color.primary.opacity(0.14)))
            .shadow(radius: 24, y: 8)
            .padding(24)
        }
    }
}

final class AccessGateWindow {
    private let panel: NSPanel
    private let host: NSHostingView<AccessGateView>
    private var isShown = false

    init(agent: AgentModel) {
        host = NSHostingView(rootView: AccessGateView(agent: agent))
        panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 548, height: 320), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = host
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 2)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.hidesOnDeactivate = false
    }

    func update(visible: Bool) {
        guard visible else {
            if isShown {
                isShown = false
                panel.orderOut(nil)
            }
            return
        }
        guard !isShown else { return }
        isShown = true
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.isShown, let s = NSScreen.active ?? NSScreen.main else { return }
            self.host.layoutSubtreeIfNeeded()
            let f = self.host.fittingSize
            self.panel.setContentSize(CGSize(width: max(f.width, 500), height: max(f.height, 240)))
            let v = s.visibleFrame
            self.panel.setFrameOrigin(CGPoint(x: v.midX - self.panel.frame.width / 2, y: v.midY - self.panel.frame.height / 2 + 30))
            self.panel.orderFrontRegardless()
        }
    }
}
