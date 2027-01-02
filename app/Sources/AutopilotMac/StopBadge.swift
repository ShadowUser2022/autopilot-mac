import AppKit
import SwiftUI
import Carbon.HIToolbox

/// NSHostingView for transparent HUD panels:
/// 1) Ignores mouse clicks inside outer shadow-bleed margins (`hitInsets`) so shadows never block apps underneath.
/// 2) Notifies `onLayoutSizeChange` on the exact frame SwiftUI updates intrinsic content size (zero stale/clipped panel frames).
protocol HitPadded { var hitInsets: NSEdgeInsets { get } }

final class HUDHostingView<Content: View>: NSHostingView<Content>, HitPadded {
    var hitInsets = NSEdgeInsets()
    var onLayoutSizeChange: ((CGSize) -> Void)?
    private var lastReportedSize: CGSize = .zero

    override func layout() {
        super.layout()
        let fit = fittingSize
        if abs(fit.width - lastReportedSize.width) >= 0.5 || abs(fit.height - lastReportedSize.height) >= 0.5 {
            lastReportedSize = fit
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.onLayoutSizeChange?(self.fittingSize)
            }
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = superview != nil ? convert(point, from: superview) : point
        let minY = isFlipped ? hitInsets.top : hitInsets.bottom
        let maxY = bounds.height - (isFlipped ? hitInsets.bottom : hitInsets.top)
        let active = NSRect(
            x: hitInsets.left,
            y: minY,
            width: max(0, bounds.width - hitInsets.left - hitInsets.right),
            height: max(0, maxY - minY)
        )
        guard active.contains(local) else { return nil }
        return super.hitTest(point)
    }
}

/// Always-visible, clickable STOP pill (top-center of the screen) while the agent cursor is on screen.
/// Also registers a global hotkey (Option+Esc) that stops everything; needs no macOS permission.
struct StopBadgeView: View {
    static let shadowPad = NSEdgeInsets(top: 18, left: 22, bottom: 24, right: 22)

    @ObservedObject var agent: AgentModel
    @State private var pulse = false
    @State private var customGraceSelected = false

    private var isAnswer: Bool { if case .answer = agent.voice { return true }; return false }

    private var isExpandedCard: Bool {
        if isAnswer { return true }
        if case .thinking = agent.voice, agent.shot != nil { return true }
        if case .suggest = agent.voice, agent.planGoal == nil { return true }
        if case .countdown = agent.voice { return true }
        return wrapsTitle
    }

    private var wrapsTitle: Bool {
        guard !isAnswer else { return true }
        let w = (title as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium)]).width
        return w > 420
    }

    private var title: String {
        if agent.stopped { return "Stopped" }
        switch agent.voice {
        case .listening: return "Listening…"
        case .thinking: return "Thinking…"
        case .confirmDictation(let t): return "“\(t)”"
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
        case .idle: return agent.status == "Idle" ? (ScopeLock.shared.activeScope?.shortTitle ?? "Autopilot") : agent.status
        }
    }

    private var hasActiveWork: Bool {
        AgentLoop.shared.isActive || agent.cursorVisible || agent.voice != .idle || agent.touchIDPromptActive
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
            case .confirmDictation:
                Image(systemName: "mic.fill").font(.system(size: 11, weight: .semibold)).foregroundStyle(Color(Theme.accentA))
            case .thinking, .agentThinking:
                ProgressView().controlSize(.mini).frame(width: 12, height: 12)
            case .message(let m):
                let ok = ["Opened", "Selected", "Done", "Saved", "Hidden"].contains { m.hasPrefix($0) }
                Image(systemName: ok ? "checkmark.circle.fill" : "info.circle.fill")
                    .font(.system(size: 11.5))
                    .foregroundStyle(ok ? Color.green.opacity(0.9) : Color.secondary)
            default:
                Image(systemName: "cursorarrow").font(.system(size: 11, weight: .semibold)).foregroundStyle(Color(Theme.accentA))
            }
        }
    }

    var body: some View {
        let corner: CGFloat = isExpandedCard ? 16 : 18.5
        let shape = RoundedRectangle(cornerRadius: corner, style: .continuous)
        HStack(spacing: 10) {
            leadingIcon
            VStack(alignment: .leading, spacing: 2) {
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
                        .frame(width: isAnswer ? 470 : (wrapsTitle ? 420 : nil), alignment: .leading)
                        .fixedSize(horizontal: !isAnswer && !wrapsTitle, vertical: true)
                }
                if !agent.questionHint.isEmpty && !agent.stopped {
                    Text(agent.questionHint).font(.system(size: 11, weight: .medium)).foregroundStyle(.orange).lineLimit(2)
                }
            }
            if !agent.stopped {
                if case .listening = agent.voice {
                    pill("Done", Color(Theme.accentA)) { VoiceController.shared.talkUp() }
                    iconPill("xmark", .gray, help: "Cancel") { VoiceController.shared.cancelListening() }
                } else if case .confirmDictation = agent.voice {
                    pill("OK", .green) { VoiceController.shared.confirmDictation() }
                    iconPill("xmark", .gray, help: "Cancel") { VoiceController.shared.cancelDictation() }
                } else if agent.voice.isConfirm {
                    pill("OK", .green) { VoiceController.shared.confirmYes() }
                    pill("No", .gray) { VoiceController.shared.confirmNo() }
                } else if case .countdown = agent.voice {
                    pill("Now", .green) { VoiceController.shared.countdownNow() }
                    pill("Cancel", .gray) { VoiceController.shared.cancelCountdown() }
                } else if case .agentStep = agent.voice {
                    pill(AgentLoop.shared.isCountingDown ? "Now" : (AgentLoop.shared.isPaused ? "Resume" : "Click"), .green) { AgentLoop.shared.confirm() }
                    pill("Stop", .red) { agent.stop() }
                } else if case .suggest = agent.voice {
                    pill("Cancel", .gray) { agent.voice = .idle }
                } else if isAnswer {
                    pill("Reply", Color(Theme.accentB)) { VoiceController.shared.replyFromCard() }
                    pill("Close", .gray) { agent.voice = .idle }
                } else if case .recording = agent.voice {
                    pill("Finish", .green) { TaskRunner.shared.finishRecording() }
                    pill("Discard", .gray) { TaskRunner.shared.discardRecording() }
                } else if case .step(_, let real) = agent.voice {
                    pill(real ? "Click" : "Next", .green) { TaskRunner.shared.confirmStep() }
                    pill("Cancel", .gray) { agent.stop() }
                } else if case .message = agent.voice {
                    EmptyView()
                } else {
                    if agent.inputMode != 2 && !agent.touchIDPromptActive {
                        iconPill("mic.fill", Color(Theme.accentA), help: "Dictate command (asks to confirm)") {
                            VoiceController.shared.toggleDictationFromBar()
                        }
                    }
                    if agent.touchIDPromptActive {
                        pill("Once", !customGraceSelected && agent.touchIDGraceChoice == 0 ? Color(Theme.accentA) : .secondary) {
                            customGraceSelected = false
                            agent.touchIDGraceChoice = 0
                        }
                        pill("15m", !customGraceSelected && agent.touchIDGraceChoice == 900 ? Color(Theme.accentA) : .secondary) {
                            customGraceSelected = false
                            agent.touchIDGraceChoice = 900
                        }
                        pill("1h", !customGraceSelected && agent.touchIDGraceChoice == 3600 ? Color(Theme.accentA) : .secondary) {
                            customGraceSelected = false
                            agent.touchIDGraceChoice = 3600
                        }
                        pill("Custom \(Biometric.formattedGrace(agent.customTouchIDGraceSeconds))", customGraceSelected ? Color(Theme.accentA) : .secondary) {
                            customGraceSelected = true
                            agent.touchIDGraceChoice = agent.customTouchIDGraceSeconds
                        }
                    } else if agent.touchIDGraceRemaining > 0 {
                        pill("Touch ID \(Biometric.formattedGrace(agent.touchIDGraceRemaining)) ×", .green) {
                            Biometric.revokeGrace()
                        }
                    }
                    if hasActiveWork {
                        pill("Stop", .red) { agent.stop() }
                    }
                }
            }
        }
        .padding(.horizontal, 13).padding(.vertical, 8)
        .background(.regularMaterial, in: shape)
        .clipShape(shape)
        .overlay(shape.strokeBorder(Color.primary.opacity(0.12), lineWidth: 1))
        .shadow(color: .black.opacity(0.18), radius: 9, x: 0, y: 3)
        .padding(EdgeInsets(
            top: Self.shadowPad.top,
            leading: Self.shadowPad.left,
            bottom: Self.shadowPad.bottom,
            trailing: Self.shadowPad.right
        ))
        .fixedSize()
        .onAppear { pulse = true }
        .onChange(of: agent.touchIDPromptActive) { active in
            if !active { customGraceSelected = false }
        }
    }

    private func pill(_ t: String, _ c: Color, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(t).font(.system(size: 11.5, weight: .semibold))
                .padding(.horizontal, 9).padding(.vertical, 3.5)
                .background(Capsule().fill(c.opacity(0.88))).foregroundStyle(.white)
        }.buttonStyle(.plain)
    }

    private func iconPill(_ symbol: String, _ c: Color, help: String = "", _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 11, weight: .semibold))
                .frame(width: 24, height: 22)
                .background(Capsule().fill(c.opacity(0.88))).foregroundStyle(.white)
        }.buttonStyle(.plain).help(help)
    }
}

extension VoiceState {
    /// Answers, questions, choices and steps appear next to the orb; listening / thinking / stop / dictation stay in the top bar.
    var nearCursor: Bool {
        switch self {
        case .idle, .listening, .thinking, .recording, .confirmDictation: return false
        default: return true
        }
    }
}

final class StopBadge {
    private var panel: NSPanel?
    private var hostView: HUDHostingView<StopBadgeView>?
    private var hideWork: DispatchWorkItem?
    private let agent: AgentModel
    var cursorPoint: (() -> CGPoint?)?
    var onFrameChange: (() -> Void)?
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
        let host = HUDHostingView(rootView: StopBadgeView(agent: agent))
        host.hitInsets = StopBadgeView.shadowPad
        let pad = StopBadgeView.shadowPad
        let fallbackSize = CGSize(width: 260 + pad.left + pad.right, height: 36 + pad.top + pad.bottom)
        host.frame = CGRect(origin: .zero, size: host.fittingSize.width > 0 ? host.fittingSize : fallbackSize)
        let p = NSPanel(contentRect: host.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.contentView = host
        p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = false
        p.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)   // above the cursor overlay
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        p.hidesOnDeactivate = false
        p.isMovableByWindowBackground = false
        panel = p
        hostView = host
        host.onLayoutSizeChange = { [weak self] _ in
            guard let self = self, let p = self.panel, p.isVisible else { return }
            self.place(p, resize: true)
        }
    }

    /// Visual pill rect in screen coordinates (excluding transparent shadow-bleed margins).
    var frame: NSRect? {
        guard let p = panel, p.isVisible else { return nil }
        let pad = StopBadgeView.shadowPad
        return NSRect(
            x: p.frame.minX + pad.left,
            y: p.frame.minY + pad.bottom,
            width: max(0, p.frame.width - pad.left - pad.right),
            height: max(0, p.frame.height - pad.top - pad.bottom)
        )
    }

    func refreshLayout() {
        if let p = panel, p.isVisible {
            place(p, resize: true)
        }
    }

    /// The plate changes size when content arrives (screenshot, answer): re-centre a few times while it settles.
    func relayout() {
        refreshLayout()
        for d in [0.04, 0.18, 0.45] { DispatchQueue.main.asyncAfter(deadline: .now() + d) { [weak self] in self?.refreshLayout() } }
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

    private var holds = 0   // posted actions in progress: the plate stays where it is

    static func inTheWay(_ plate: CGRect?, of points: [CGPoint]) -> Bool {
        guard let r = plate else { return true }
        return points.contains { r.contains($0) }
    }

    /// The plate follows the orb and can sit on the very spot an action needs. While the agent posts, it stays put
    /// and, only if it covers one of `points` (Quartz), lets events through. Call the result once posted.
    func makeWay(for points: [CGPoint]) -> () -> Void {
        guard let p = panel else { return {} }
        holds += 1
        let plate = frame.map { CGRect(origin: OwnUI.quartz(CGPoint(x: $0.minX, y: $0.maxY)), size: $0.size) }
        if Self.inTheWay(plate, of: points) { p.ignoresMouseEvents = true }
        return { [weak self] in
            // posted events are delivered a moment after posting
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                guard let self = self else { return }
                self.holds -= 1
                guard self.holds == 0 else { return }
                p.ignoresMouseEvents = false
                if p.isVisible { self.place(p, resize: true) }
            }
        }
    }

    private func place(_ p: NSPanel, resize: Bool = true) {
        guard holds == 0 || !p.isVisible else { return }
        guard let s = NSScreen.active ?? NSScreen.main else { return }
        let pad = StopBadgeView.shadowPad
        if resize, let host = hostView {
            host.layoutSubtreeIfNeeded()
            let f = host.fittingSize
            p.setContentSize(CGSize(
                width: max(f.width, 60 + pad.left + pad.right),
                height: max(f.height, 34 + pad.top + pad.bottom)
            ))
        }
        let f = s.visibleFrame
        let vw = max(60, p.frame.width - pad.left - pad.right)
        let vh = max(34, p.frame.height - pad.top - pad.bottom)
        if agent.voice.nearCursor, !agent.stopped, let c = cursorPoint?() {
            // right of the orb (flips to the left near the edge), top of the bubble just above the orb's centre
            let sf = s.frame
            var vx = sf.minX + c.x + 26
            if vx + vw > f.maxX - 8 { vx = sf.minX + c.x - 26 - vw }
            vx = max(f.minX + 8, min(vx, f.maxX - vw - 8))
            var vy = sf.maxY - c.y + 14 - vh
            vy = max(f.minY + 70, min(vy, f.maxY - vh - 8))
            p.setFrameOrigin(CGPoint(x: vx - pad.left, y: vy - pad.bottom))
            onFrameChange?()
            return
        }
        let vx = f.midX - vw / 2
        let vy = f.maxY - vh - 8
        p.setFrameOrigin(CGPoint(x: vx - pad.left, y: vy - pad.bottom))
        onFrameChange?()
    }
}

/// Bottom-of-screen cheat sheet: which keys work RIGHT NOW. Click-through, never takes focus.
struct HintBarView: View {
    static let shadowPad = NSEdgeInsets(top: 12, left: 16, bottom: 16, right: 16)
    @ObservedObject var agent: AgentModel
    private var items: [(keys: [String], label: String)] {
        let talk = agent.talkKey.label, stop = agent.stopKey.label
        if agent.stopped { return [(["Resume"], "from the menu bar icon")] }
        switch agent.voice {
        case .listening: return [agent.tapMode ? ([talk], "send") : ([talk], "release to send"), (["Esc"], "cancel")]
        case .thinking: return [(["Esc"], "cancel")]
        case .confirmDictation: return [(["⏎"], "OK"), (["Esc"], "cancel")]
        case .confirm, .confirmTask, .confirmPath, .confirmReveal, .confirmQuit, .confirmURL: return [(["⏎"], "OK"), (["Esc"], "No"), agent.dialogue ? (["● listening"], "say yes / no") : ([talk], agent.tapMode ? "tap and say yes / no" : "hold and say yes / no")]
        case .suggest where agent.planGoal != nil: return [(["⏎"], "approve all"), (["1", "2", "3"], "only that step"), (["Esc"], "cancel")]
        case .suggest: return [(["1", "2", "3"], "choose"), (["⏎"], "first"), (["Esc"], "cancel"), agent.dialogue ? (["● listening"], "say a number") : ([talk], "say a number")]
        case .answer: return [(["⏎"], "close"), ([talk], "reply")]
        case .countdown: return [(["⏎"], "do it now"), (["Esc"], "cancel")]
        case .step(_, let real): return real ? [(["⏎"], "click"), (["Esc"], "stop")] : [(["⏎"], "next"), (["Esc"], "stop"), agent.dialogue ? (["● listening"], "say yes") : ([talk], "say yes")]
        case .agentStep: return [(["⏎"], AgentLoop.shared.isPaused ? "resume" : "click"), (["Esc"], "stop")]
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
                .clipShape(Capsule())
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.13), lineWidth: 1))
                .foregroundStyle(.primary.opacity(0.9))
                .shadow(color: .black.opacity(0.15), radius: 5, x: 0, y: 2)
            }
        }
        .padding(EdgeInsets(
            top: Self.shadowPad.top,
            leading: Self.shadowPad.left,
            bottom: Self.shadowPad.bottom,
            trailing: Self.shadowPad.right
        ))
        .fixedSize()
    }
}

final class HintBar {
    private let panel: NSPanel
    private let host: HUDHostingView<HintBarView>
    init(agent: AgentModel) {
        host = HUDHostingView(rootView: HintBarView(agent: agent))
        host.hitInsets = HintBarView.shadowPad
        panel = NSPanel(contentRect: CGRect(origin: .zero, size: CGSize(width: 432, height: 56)), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = host
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        panel.ignoresMouseEvents = true                  // purely informational
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.hidesOnDeactivate = false
        host.onLayoutSizeChange = { [weak self] _ in
            self?.placeIfActive()
        }
    }
    var frameBottom: CGFloat? { panel.isVisible ? (panel.frame.minY + HintBarView.shadowPad.bottom) : nil }
    var anchor: (() -> NSRect?)?                         // the dialog plate: the keys sit right under it
    private var active = false
    func update(active: Bool) {
        self.active = active
        guard active else { return panel.orderOut(nil) }
        place(); panel.orderFrontRegardless()
        relayout()
    }
    func placeIfActive() {
        if active && panel.isVisible { place() }
    }
    func relayout() {
        placeIfActive()
        for d in [0.04, 0.18, 0.45] { DispatchQueue.main.asyncAfter(deadline: .now() + d) { [weak self] in self?.placeIfActive() } }
    }
    private func place() {
        guard let s = NSScreen.active ?? NSScreen.main else { return }
        let pad = HintBarView.shadowPad
        host.layoutSubtreeIfNeeded()
        let f = host.fittingSize
        panel.setContentSize(CGSize(
            width: max(f.width, 60 + pad.left + pad.right),
            height: max(f.height, 24 + pad.top + pad.bottom)
        ))
        let v = s.visibleFrame
        let vh = max(24, panel.frame.height - pad.top - pad.bottom)
        if let a = anchor?(), a.height > 0 {
            let vy = a.minY - vh - 8
            panel.setFrameOrigin(CGPoint(x: a.midX - panel.frame.width / 2, y: vy - pad.bottom))
        } else {
            let vy = v.maxY - vh - 52
            panel.setFrameOrigin(CGPoint(x: v.midX - panel.frame.width / 2, y: vy - pad.bottom))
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
    var wantsEnter: Bool { switch self { case .step, .answer, .suggest, .countdown, .agentStep, .confirmDictation: return true; default: return isConfirm } }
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
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Color.primary.opacity(0.12), lineWidth: 1))
            .shadow(color: .black.opacity(0.24), radius: 18, x: 0, y: 6)
            .padding(EdgeInsets(top: 32, leading: 38, bottom: 44, trailing: 38))
        }
    }
}

final class PlanWindow {
    private static let shadowPad = NSEdgeInsets(top: 32, left: 38, bottom: 44, right: 38)
    private let panel: NSPanel
    private let host: HUDHostingView<PlanView>
    private var wantVisible = false
    init(agent: AgentModel) {
        host = HUDHostingView(rootView: PlanView(agent: agent))
        host.hitInsets = Self.shadowPad
        panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 596, height: 340), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = host
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.hidesOnDeactivate = false
        host.onLayoutSizeChange = { [weak self] _ in
            guard let self = self, self.wantVisible else { return }
            self.place()
        }
    }
    func update(visible: Bool) {
        wantVisible = visible
        guard visible else { return panel.orderOut(nil) }
        place()
        panel.orderFrontRegardless()
        for d in [0.05, 0.2] {
            DispatchQueue.main.asyncAfter(deadline: .now() + d) { [weak self] in
                guard let self = self, self.wantVisible else { return }
                self.place()
            }
        }
    }
    private func place() {
        guard let s = NSScreen.active ?? NSScreen.main else { return }
        host.layoutSubtreeIfNeeded()
        let f = host.fittingSize
        guard f.width > 0, f.height > 0 else { return }
        panel.setContentSize(f)
        let v = s.visibleFrame
        panel.setFrameOrigin(CGPoint(x: v.midX - f.width / 2, y: v.midY - f.height / 2 + 40))
    }
}

struct AccessGateView: View {
    @ObservedObject var agent: AgentModel
    @State private var customAccessGraceSelected = false

    private var tileColumns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 10), count: 4)
    }

    @ViewBuilder private func tileGrid(for prompt: AppAccessPrompt, apps: [String]) -> some View {
        let activeApproved = ScopeLock.shared.approvedApps
        LazyVGrid(columns: tileColumns, spacing: 10) {
            ForEach(apps, id: \.self) { appName in
                let selected = prompt.selectedApps.contains { AgentModel.matchesAppName($0, appName) }
                let isDef = AgentModel.matchesAppName(appName, agent.defaultAllowedApp)
                let isActiveInSession = activeApproved.contains { AgentModel.matchesAppName($0.appName, appName) }
                let accent: Color = (selected && prompt.isDefaultApp && prompt.totalSeconds > 0 && prompt.selectedApps.count == 1) ? .green : (selected ? .blue : .clear)
                Button {
                    agent.toggleAccessPromptApp(appName)
                } label: {
                    VStack(spacing: 6) {
                        ZStack(alignment: .topTrailing) {
                            Image(nsImage: agent.appIcon(for: appName))
                                .resizable()
                                .interpolation(.high)
                                .frame(width: 36, height: 36)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            if selected {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 12, weight: .bold))
                                    .foregroundStyle(accent)
                                    .background(Circle().fill(.background))
                                    .offset(x: 6, y: -5)
                            } else if isActiveInSession {
                                Circle()
                                    .fill(Color.green)
                                    .frame(width: 8, height: 8)
                                    .offset(x: 5, y: -4)
                            } else if isDef {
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
                            .strokeBorder(selected ? accent.opacity(0.85) : (isActiveInSession ? Color.green.opacity(0.45) : Color.primary.opacity(0.08)), lineWidth: selected ? 1.5 : 1)
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    var body: some View {
        if let prompt = agent.accessPrompt, !agent.stopped {
            let extraRequested = prompt.selectedApps.filter { !AgentModel.matchesAppName($0, prompt.appName) }
            let apps = {
                var list = agent.runningTileApps(ensuring: prompt.appName)
                for extra in extraRequested where !list.contains(where: { AgentModel.matchesAppName($0, extra) }) {
                    list.insert(extra, at: min(1, list.count))
                }
                return list
            }()
            let isAdditiveExisting = ScopeLock.shared.current?.mode == .app && prompt.selectedApps.count == 1 && !prompt.isDefaultApp
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    if prompt.selectedApps.count > 1 {
                        Text("Allow Autopilot pre-flight access (\(prompt.selectedApps.count) apps)")
                            .font(.system(size: 15, weight: .semibold))
                        Text(prompt.selectedApps.joined(separator: " + ") + (prompt.reasonNote.isEmpty ? "" : " · \(prompt.reasonNote)"))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    } else if isAdditiveExisting {
                        Text("Add “\(prompt.appName)” to active session")
                            .font(.system(size: 15, weight: .semibold))
                        Text("Keeps existing approved apps & Touch ID grace · tip: click more tiles to approve upfront")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Allow Autopilot to access this app")
                            .font(.system(size: 15, weight: .semibold))
                        if prompt.isDefaultApp && prompt.totalSeconds > 0 {
                            Text("Default “\(prompt.appName)” · continues in \(prompt.remainingSeconds)s")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        } else if prompt.totalSeconds > 0 {
                            Text("Access to “\(prompt.appName)” requested · confirm with Touch ID (\(prompt.remainingSeconds)s)")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        } else {
                            Text("Selected “\(prompt.appName)” · confirm with Touch ID")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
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

                VStack(alignment: .leading, spacing: 8) {
                    let isCustom = ![0, 60, 900, 3600].contains(prompt.graceSeconds) || customAccessGraceSelected
                    HStack(spacing: 6) {
                        Label("Touch ID window:", systemImage: "touchid")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                        Spacer()
                        ForEach([(0, "Once"), (60, "1m"), (900, "15m"), (3600, "1h")], id: \.0) { secs, label in
                            let selected = !isCustom && prompt.graceSeconds == secs
                            Button {
                                customAccessGraceSelected = false
                                agent.accessPrompt?.graceSeconds = secs
                            } label: {
                                Text(label)
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .padding(.horizontal, 9).padding(.vertical, 4)
                                    .background(Capsule().fill(selected ? Color.blue : Color.primary.opacity(0.10)))
                                    .foregroundStyle(selected ? .white : .primary)
                            }.buttonStyle(.plain)
                        }
                        Button {
                            customAccessGraceSelected = true
                            agent.accessPrompt?.graceSeconds = agent.customTouchIDGraceSeconds
                        } label: {
                            Text("Custom \(Biometric.formattedGrace(agent.customTouchIDGraceSeconds))")
                                .font(.system(size: 11.5, weight: .semibold))
                                .padding(.horizontal, 9).padding(.vertical, 4)
                                .background(Capsule().fill(isCustom ? Color.blue : Color.primary.opacity(0.10)))
                                .foregroundStyle(isCustom ? .white : .primary)
                        }.buttonStyle(.plain)
                    }
                    if isCustom {
                        HStack(spacing: 8) {
                            Text("1m")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                            Slider(
                                value: Binding(
                                    get: { Double(agent.customTouchIDGraceMinutes) },
                                    set: {
                                        let m = min(max(Int($0.rounded()), 1), AgentModel.maxCustomTouchIDGraceMinutes)
                                        agent.customTouchIDGraceMinutes = m
                                        agent.accessPrompt?.graceSeconds = m * 60
                                    }
                                ),
                                in: 1...Double(AgentModel.maxCustomTouchIDGraceMinutes),
                                step: 1
                            )
                            Text("5h")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                            Stepper("", value: Binding(
                                get: { agent.customTouchIDGraceMinutes },
                                set: {
                                    let m = min(max($0, 1), AgentModel.maxCustomTouchIDGraceMinutes)
                                    agent.customTouchIDGraceMinutes = m
                                    agent.accessPrompt?.graceSeconds = m * 60
                                }
                            ), in: 1...AgentModel.maxCustomTouchIDGraceMinutes, step: 15)
                                .labelsHidden()
                        }
                    }
                }

                if prompt.selectedApps.count == 1 && !AgentModel.matchesAppName(prompt.appName, agent.defaultAllowedApp) {
                    Toggle("Make “\(prompt.appName)” the default app", isOn: Binding(
                        get: { agent.accessPrompt?.makeDefault ?? false },
                        set: { agent.accessPrompt?.makeDefault = $0 }
                    ))
                    .font(.system(size: 12.5))
                }

                HStack(spacing: 8) {
                    Button("Cancel  Esc") {
                        agent.denyAccessPrompt(reason: "Access cancelled by user.")
                    }
                    Button("Window…") {
                        agent.openWindowPickerFromAccessPrompt()
                    }
                    Spacer()
                    if prompt.isDefaultApp && prompt.selectedApps.count == 1 && prompt.totalSeconds > 0 && prompt.graceSeconds == 0 {
                        Button("Allow  ⏎") {
                            agent.approveAccessPrompt(auto: false)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.green)
                    } else {
                        Button {
                            agent.approveAccessPrompt(auto: false, requireTouchID: true)
                        } label: {
                            Label("Confirm with Touch ID", systemImage: "touchid")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.blue)
                    }
                }
            }
            .onChange(of: agent.accessPrompt?.appName) { _ in
                if agent.accessPrompt?.graceSeconds == 0 {
                    customAccessGraceSelected = false
                }
            }
            .onChange(of: agent.accessPrompt == nil) { isNil in
                if isNil { customAccessGraceSelected = false }
            }
            .padding(20)
            .frame(width: 500)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Color.primary.opacity(0.14), lineWidth: 1))
            .shadow(color: .black.opacity(0.24), radius: 18, x: 0, y: 6)
            .padding(EdgeInsets(top: 32, leading: 38, bottom: 44, trailing: 38))
        }
    }
}

final class AccessGateWindow {
    private static let shadowPad = NSEdgeInsets(top: 32, left: 38, bottom: 44, right: 38)
    private let panel: NSPanel
    private let host: HUDHostingView<AccessGateView>
    private var isShown = false

    init(agent: AgentModel) {
        host = HUDHostingView(rootView: AccessGateView(agent: agent))
        host.hitInsets = Self.shadowPad
        panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 576, height: 360), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = host
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 2)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.hidesOnDeactivate = false
        host.onLayoutSizeChange = { [weak self] _ in
            guard let self = self, self.isShown else { return }
            self.place(keepTopAnchor: true)
        }
    }

    func update(visible: Bool) {
        guard visible else {
            if isShown {
                isShown = false
                panel.orderOut(nil)
            }
            return
        }
        let firstShow = !isShown
        isShown = true
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.isShown else { return }
            self.place(keepTopAnchor: !firstShow)
            if firstShow { self.panel.orderFrontRegardless() }
        }
    }

    private func place(keepTopAnchor: Bool) {
        guard let s = NSScreen.active ?? NSScreen.main else { return }
        let pad = Self.shadowPad
        let prevMaxY = panel.frame.maxY
        host.layoutSubtreeIfNeeded()
        let f = host.fittingSize
        let w = max(f.width, 500 + pad.left + pad.right)
        let h = max(f.height, 220 + pad.top + pad.bottom)
        panel.setContentSize(CGSize(width: w, height: h))
        let v = s.visibleFrame
        let y = (keepTopAnchor && panel.isVisible) ? (prevMaxY - h) : (v.midY - h / 2 + 30)
        panel.setFrameOrigin(CGPoint(x: v.midX - w / 2, y: max(v.minY + 8, min(v.maxY - h - 8, y))))
    }
}
