import AppKit
import SwiftUI
import Combine

/// Owns the overlay, the second cursor and the local control server.
/// STOP is the emergency brake: cancels everything pending, hides the cursor and
/// refuses new commands until you press Resume.
final class AgentModel: ObservableObject {
    static let shared = AgentModel()

    @Published var cursorVisible = false {
        didSet { if !syncing { cursorVisible ? cursor?.show() : cursor?.hide() } }
    }
    // Settings (remembered between launches)
    @Published var sizeIndex = UserDefaults.standard.object(forKey: "sizeIndex") as? Int ?? Theme.defaultSize {
        didSet { UserDefaults.standard.set(sizeIndex, forKey: "sizeIndex"); applySettings() }
    }
    @Published var showTag = UserDefaults.standard.object(forKey: "showTag") as? Bool ?? Theme.showTag {
        didSet { UserDefaults.standard.set(showTag, forKey: "showTag"); applySettings() }
    }
    @Published var speedIndex = UserDefaults.standard.object(forKey: "speedIndex") as? Int ?? 1 {
        didSet { UserDefaults.standard.set(speedIndex, forKey: "speedIndex"); applySettings() }
    }
    @Published var status = "Idle"
    @Published var stopped = false
    @Published var voice: VoiceState = .idle
    @Published var planGoal: String?          // non-nil while a multi-step plan waits in the centre window
    @Published var showModelTag = UserDefaults.standard.object(forKey: "showModelTag") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showModelTag, forKey: "showModelTag") }
    }
    @Published var shot: NSImage? {             // what the screen model saw; memory only
        didSet {
            badge?.relayout(); hints?.relayout()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in if let s = self, s.fxActive, !s.wasVisible { s.parkCursor() } }
        }
    }
    @Published var dialogue = false             // listening for yes/no after a question (no key pressed)
    @Published var dialogueFraction: Double = 1
    @Published var tapMode = UserDefaults.standard.object(forKey: "tapMode") as? Bool ?? true {          // tap once to talk (auto-stop) vs hold
        didSet { UserDefaults.standard.set(tapMode, forKey: "tapMode") }
    }
    @Published var dialogueWindow = UserDefaults.standard.object(forKey: "dialogueWindow") as? Bool ?? true {
        didSet { UserDefaults.standard.set(dialogueWindow, forKey: "dialogueWindow") }
    }
    @Published var countdown: Double = 1      // 1 -> 0 during the 3 s spoken-confirmation countdown
    // Shortcuts (remembered). Change them in Settings.
    @Published var talkKey: HotKeySpec = AgentModel.loadKey("talkKey") ?? .defaultTalk { didSet { AgentModel.saveKey("talkKey", talkKey); rebind() } }
    @Published var stopKey: HotKeySpec = AgentModel.loadKey("stopKey") ?? .defaultStop { didSet { AgentModel.saveKey("stopKey", stopKey); rebind() } }
    @Published var typeKey: HotKeySpec = AgentModel.loadKey("typeKey") ?? .defaultType { didSet { AgentModel.saveKey("typeKey", typeKey); rebind() } }
    @Published var claudeKey: HotKeySpec = AgentModel.loadKey("claudeCLIKey") ?? .defaultClaudeCLI { didSet { AgentModel.saveKey("claudeCLIKey", claudeKey); rebind() } }
    @Published var agyKey: HotKeySpec = AgentModel.loadKey("agyCLIKey") ?? .defaultAgyCLI { didSet { AgentModel.saveKey("agyCLIKey", agyKey); rebind() } }
    /// 0 = voice + text, 1 = voice only, 2 = text only
    @Published var inputMode = UserDefaults.standard.integer(forKey: "inputMode") {
        didSet { UserDefaults.standard.set(inputMode, forKey: "inputMode"); rebind() }
    }
    /// Which brain does "do it for me": claude | agy | custom (kept in settings.json so the Python side can read it too)
    @Published var brain: String = Brain.current {
        didSet {
            let norm = brain == "local" ? "custom" : brain
            if norm != brain { brain = norm; return }
            SharedConfig.set("brain", norm)
            Brain.activate(norm)
        }
    }
    /// OFF by default. When ON and Brain = Claude, screen questions and suggestions send a screenshot to Claude instead of the local model.
    @Published var cloudScreenshots = UserDefaults.standard.bool(forKey: "cloudScreenshots") {
        didSet { UserDefaults.standard.set(cloudScreenshots, forKey: "cloudScreenshots") }
    }
    /// OFF by default. When ON and Brain = Antigravity, screen questions inspect a temporary screenshot in read-only mode (deleted right after).
    @Published var agyScreenshots = UserDefaults.standard.bool(forKey: "agyScreenshots") {
        didSet { UserDefaults.standard.set(agyScreenshots, forKey: "agyScreenshots") }
    }
    /// OFF by default for remote Custom API/CLI. Local Custom (Ollama / 127.0.0.1) stays on Mac and is always allowed.
    @Published var customScreenshots = UserDefaults.standard.bool(forKey: "customScreenshots") {
        didSet { UserDefaults.standard.set(customScreenshots, forKey: "customScreenshots") }
    }
    var screenToCloud: Bool {
        switch Brain.current {
        case "claude": return cloudScreenshots
        case "agy": return agyScreenshots
        default: return Brain.customSpec.isLocalOnly ? true : customScreenshots
        }
    }
    @Published var pauseIndex = UserDefaults.standard.object(forKey: "pauseIndex") as? Int ?? 1 {
        didSet { UserDefaults.standard.set(pauseIndex, forKey: "pauseIndex") }
    }
    @Published var taskNames: [String] = TaskRunner.list()
    @Published var allowRealClicks = UserDefaults.standard.bool(forKey: "allowRealClicks") {   // synced with executionMode
        didSet {
            UserDefaults.standard.set(allowRealClicks, forKey: "allowRealClicks")
            if !syncingMode {
                syncingMode = true
                if !allowRealClicks { executionMode = .dryRun }
                else if executionMode == .dryRun { executionMode = .stepByStep }
                syncingMode = false
            }
        }
    }
    @Published var executionMode: ExecutionMode = {
        if let raw = UserDefaults.standard.string(forKey: "executionMode"), let m = ExecutionMode(rawValue: raw) { return m }
        return UserDefaults.standard.bool(forKey: "allowRealClicks") ? .stepByStep : .dryRun
    }() {
        didSet {
            UserDefaults.standard.set(executionMode.rawValue, forKey: "executionMode")
            SharedConfig.set("execution_mode", executionMode.rawValue)
            if !syncingMode {
                syncingMode = true
                allowRealClicks = (executionMode != .dryRun)
                syncingMode = false
            }
        }
    }
    private var syncingMode = false
    func enterPressed() {
        if case .step = voice { TaskRunner.shared.confirmStep() } else if case .answer = voice { voice = .idle } else if case .agentStep = voice { AgentLoop.shared.confirm() } else if case .suggest = voice { if planGoal != nil { VoiceController.shared.approveAll() } else { VoiceController.shared.choose(0) } } else if case .countdown = voice { VoiceController.shared.countdownNow() } else if voice.isConfirm { VoiceController.shared.confirmYes() }
    }
    private var lastEscAt: Date = .distantPast
    private var escGraceWork: DispatchWorkItem?
    func escPressed() {
        escGraceWork?.cancel(); escGraceWork = nil
        let now = Date()
        if now.timeIntervalSince(lastEscAt) <= 0.5 {
            lastEscAt = .distantPast
            stop()
            return
        }
        lastEscAt = now
        if case .step = voice { stop() } else if case .agentStep = voice { stop() } else if case .agentThinking = voice { stop() } else if case .answer = voice { voice = .idle } else if case .suggest = voice { voice = .idle } else if case .countdown = voice { VoiceController.shared.cancelCountdown() } else if voice == .listening || voice == .thinking { VoiceController.shared.cancelAll() } else if voice.isConfirm { VoiceController.shared.confirmNo() }
        if !stopped {
            GlobalHotKeys.setKeys(enter: false, esc: true, digits: false)
            let w = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                GlobalHotKeys.setKeys(enter: self.voice.wantsEnter && !self.stopped, esc: self.voice.wantsEsc && !self.stopped, digits: self.voice.isSuggest && !self.stopped)
            }
            escGraceWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: w)
        }
    }
    // MARK: voice effects on the second cursor
    private var fxActive = false
    /// Parks the second cursor just under the plate + key hints, so it is visible and never hidden behind them.
    // MARK: circle the place on screen the answer is about
    private var hiLayer: CAShapeLayer?
    func highlight(_ f: CGRect) {
        clearHighlight()
        if let screen = NSScreen.active ?? NSScreen.main { overlay?.sync(to: screen) }
        guard let host = overlay?.contentView, let layer = host.layer else { return }
        let W = host.bounds.width, H = host.bounds.height
        let r = CGRect(x: f.minX * W, y: (1 - f.maxY) * H, width: f.width * W, height: f.height * H).insetBy(dx: -8, dy: -8)
        let sh = CAShapeLayer()
        sh.path = CGPath(roundedRect: r, cornerWidth: 12, cornerHeight: 12, transform: nil)
        sh.fillColor = Theme.glow.withAlphaComponent(0.10).cgColor
        sh.strokeColor = Theme.glow.cgColor
        sh.lineWidth = 3; sh.lineCap = .round
        sh.shadowColor = Theme.glow.cgColor; sh.shadowOpacity = 1; sh.shadowRadius = 10; sh.shadowOffset = .zero
        layer.addSublayer(sh); hiLayer = sh
        let draw = CABasicAnimation(keyPath: "strokeEnd"); draw.fromValue = 0; draw.toValue = 1; draw.duration = 0.7
        draw.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        sh.add(draw, forKey: "draw")
        let pulse = CABasicAnimation(keyPath: "shadowRadius"); pulse.fromValue = 6; pulse.toValue = 16; pulse.duration = 0.9
        pulse.autoreverses = true; pulse.repeatCount = .infinity; sh.add(pulse, forKey: "pulse")
        let fadeIn = CABasicAnimation(keyPath: "opacity"); fadeIn.fromValue = 0; fadeIn.toValue = 1; fadeIn.duration = 0.25; sh.add(fadeIn, forKey: "in")
    }
    func clearHighlight() {
        guard let sh = hiLayer else { return }
        hiLayer = nil
        let f = CABasicAnimation(keyPath: "opacity"); f.fromValue = 1; f.toValue = 0; f.duration = 0.3
        sh.opacity = 0; sh.add(f, forKey: "out")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { sh.removeFromSuperlayer() }
    }

    // MARK: Set-of-Marks live visual overlay (boxes + numbered badges)
    private var somLayers: [CALayer] = []
    private var somClearWork: DispatchWorkItem?

    func clearSoMOverlay() {
        somClearWork?.cancel(); somClearWork = nil
        let old = somLayers
        somLayers = []
        old.forEach { $0.removeFromSuperlayer() }
    }

    func showSoMOverlay(_ items: [AgentLoop.Item], duration: Double = 4.5) {
        clearSoMOverlay()
        guard let screen = NSScreen.active ?? NSScreen.main else { return }
        overlay?.sync(to: screen)
        guard let host = overlay?.contentView, let rootLayer = host.layer else { return }
        let H = host.bounds.height
        let scale = screen.backingScaleFactor

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (idx, it) in items.enumerated() {
            let (scr, local) = ScreenCoords.toOverlay(globalQuartz: it.frame.origin)
            guard scr == screen else { continue }
            let r = CGRect(x: local.x, y: H - local.y - it.frame.height, width: max(4, it.frame.width), height: max(4, it.frame.height))

            let box = CAShapeLayer()
            box.path = CGPath(roundedRect: r, cornerWidth: 5, cornerHeight: 5, transform: nil)
            box.fillColor = Theme.glow.withAlphaComponent(0.07).cgColor
            box.strokeColor = Theme.glow.withAlphaComponent(0.85).cgColor
            box.lineWidth = 1.5
            rootLayer.addSublayer(box)
            somLayers.append(box)

            let bw: CGFloat = idx >= 9 ? 24 : 18
            let bh: CGFloat = 16
            let bx = max(2, min(host.bounds.width - bw - 2, r.minX - 2))
            let by = max(2, min(H - bh - 2, r.maxY + 2))
            let badgeRect = CGRect(x: bx, y: by, width: bw, height: bh)
            let badgeBg = CAShapeLayer()
            badgeBg.path = CGPath(roundedRect: badgeRect, cornerWidth: 4, cornerHeight: 4, transform: nil)
            badgeBg.fillColor = NSColor.black.withAlphaComponent(0.84).cgColor
            badgeBg.strokeColor = Theme.glow.withAlphaComponent(0.95).cgColor
            badgeBg.lineWidth = 1
            rootLayer.addSublayer(badgeBg)
            somLayers.append(badgeBg)

            let txt = CATextLayer()
            txt.frame = CGRect(x: bx, y: by + 1, width: bw, height: bh - 2)
            txt.string = "\(idx + 1)"
            txt.font = NSFont.systemFont(ofSize: 11, weight: .bold)
            txt.fontSize = 11
            txt.alignmentMode = .center
            txt.foregroundColor = NSColor.white.cgColor
            txt.contentsScale = scale
            rootLayer.addSublayer(txt)
            somLayers.append(txt)
        }
        CATransaction.commit()

        let w = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            let fading = self.somLayers
            self.somLayers = []
            for l in fading {
                let anim = CABasicAnimation(keyPath: "opacity")
                anim.fromValue = 1; anim.toValue = 0; anim.duration = 0.3
                l.opacity = 0; l.add(anim, forKey: "out")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                fading.forEach { $0.removeFromSuperlayer() }
            }
        }
        somClearWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: w)
    }

    // MARK: Visual pointer arrow + caption callout (independent of mouse cursor)
    private var calloutLayers: [CALayer] = []
    private var calloutClearWork: DispatchWorkItem?

    func clearCallout() {
        calloutClearWork?.cancel(); calloutClearWork = nil
        let old = calloutLayers
        calloutLayers = []
        old.forEach { $0.removeFromSuperlayer() }
    }

    func showCallout(targetGlobalRect: CGRect, text: String, seconds: Double = 6.0) {
        clearCallout()
        let (screen, localTopLeft) = ScreenCoords.toOverlay(globalQuartz: targetGlobalRect.origin)
        overlay?.sync(to: screen)
        guard let host = overlay?.contentView, let rootLayer = host.layer else { return }
        let W = host.bounds.width, H = host.bounds.height
        let scale = screen.backingScaleFactor

        let target = CGRect(
            x: localTopLeft.x,
            y: H - localTopLeft.y - targetGlobalRect.height,
            width: max(16, targetGlobalRect.width),
            height: max(16, targetGlobalRect.height)
        ).insetBy(dx: -5, dy: -4)

        let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let caption = text.isEmpty ? "Look here" : text
        let attrStr = NSAttributedString(string: caption, attributes: [.font: font])
        let measured = attrStr.boundingRect(with: CGSize(width: 260, height: 120), options: [.usesLineFragmentOrigin, .usesFontLeading])
        let pillW = min(284, max(96, ceil(measured.width) + 24))
        let pillH = max(32, ceil(measured.height) + 14)

        let goRight = target.midX < W * 0.62
        let goDown = target.midY > H * 0.38
        var pillX = goRight ? (target.maxX + 64) : (target.minX - 64 - pillW)
        if pillX < 16 || pillX + pillW > W - 16 {
            pillX = max(16, min(W - pillW - 16, target.midX - pillW / 2))
        }
        var pillY = goDown ? (target.minY - 68 - pillH) : (target.maxY + 68)
        pillY = max(24, min(H - pillH - 24, pillY))
        let pillRect = CGRect(x: pillX, y: pillY, width: pillW, height: pillH)

        func edgePoint(of rect: CGRect, toward p: CGPoint) -> CGPoint {
            let cx = rect.midX, cy = rect.midY
            let dx = p.x - cx, dy = p.y - cy
            if abs(dx) < 0.001 && abs(dy) < 0.001 { return CGPoint(x: cx, y: cy) }
            let sx = abs(dx) > 0.001 ? (rect.width / 2) / abs(dx) : .greatestFiniteMagnitude
            let sy = abs(dy) > 0.001 ? (rect.height / 2) / abs(dy) : .greatestFiniteMagnitude
            let t = min(sx, sy)
            return CGPoint(x: cx + dx * t, y: cy + dy * t)
        }

        let startPt = edgePoint(of: pillRect, toward: CGPoint(x: target.midX, y: target.midY))
        let rawEnd = edgePoint(of: target, toward: startPt)
        let dirLen = max(1, hypot(rawEnd.x - startPt.x, rawEnd.y - startPt.y))
        let ux = (rawEnd.x - startPt.x) / dirLen, uy = (rawEnd.y - startPt.y) / dirLen
        let endPt = CGPoint(x: rawEnd.x - ux * 6, y: rawEnd.y - uy * 6)

        let mid = CGPoint(x: (startPt.x + endPt.x) / 2, y: (startPt.y + endPt.y) / 2)
        let nx = -uy, ny = ux
        let bulge: CGFloat = (goRight == goDown) ? 26 : -26
        let ctrl = CGPoint(x: mid.x + nx * bulge, y: mid.y + ny * bulge)

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        // 1. Target frame
        let frameLayer = CAShapeLayer()
        frameLayer.path = CGPath(roundedRect: target, cornerWidth: 8, cornerHeight: 8, transform: nil)
        frameLayer.strokeColor = Theme.glow.cgColor
        frameLayer.fillColor = Theme.glow.withAlphaComponent(0.10).cgColor
        frameLayer.lineWidth = 2.2
        frameLayer.shadowColor = Theme.glow.cgColor
        frameLayer.shadowOpacity = 0.9
        frameLayer.shadowRadius = 8
        frameLayer.shadowOffset = .zero
        rootLayer.addSublayer(frameLayer)
        calloutLayers.append(frameLayer)

        // 2. Curved pointer shaft
        let shaftPath = CGMutablePath()
        shaftPath.move(to: startPt)
        shaftPath.addQuadCurve(to: endPt, control: ctrl)
        let shaftLayer = CAShapeLayer()
        shaftLayer.path = shaftPath
        shaftLayer.strokeColor = Theme.glow.cgColor
        shaftLayer.fillColor = nil
        shaftLayer.lineWidth = 2.6
        shaftLayer.lineCap = .round
        shaftLayer.shadowColor = Theme.glow.cgColor
        shaftLayer.shadowOpacity = 0.85
        shaftLayer.shadowRadius = 6
        shaftLayer.shadowOffset = .zero
        rootLayer.addSublayer(shaftLayer)
        calloutLayers.append(shaftLayer)

        // 3. Vector arrowhead
        let ang = atan2(endPt.y - ctrl.y, endPt.x - ctrl.x)
        let wingLen: CGFloat = 11
        let spread: CGFloat = 0.48
        let headPath = CGMutablePath()
        headPath.move(to: CGPoint(x: endPt.x - cos(ang - spread) * wingLen, y: endPt.y - sin(ang - spread) * wingLen))
        headPath.addLine(to: endPt)
        headPath.addLine(to: CGPoint(x: endPt.x - cos(ang + spread) * wingLen, y: endPt.y - sin(ang + spread) * wingLen))
        let headLayer = CAShapeLayer()
        headLayer.path = headPath
        headLayer.strokeColor = Theme.glow.cgColor
        headLayer.fillColor = nil
        headLayer.lineWidth = 2.6
        headLayer.lineCap = .round
        headLayer.lineJoin = .round
        headLayer.shadowColor = Theme.glow.cgColor
        headLayer.shadowOpacity = 0.85
        headLayer.shadowRadius = 6
        headLayer.shadowOffset = .zero
        rootLayer.addSublayer(headLayer)
        calloutLayers.append(headLayer)

        // 4. Frosted dark caption pill + text
        let pillBg = CAShapeLayer()
        pillBg.path = CGPath(roundedRect: pillRect, cornerWidth: 10, cornerHeight: 10, transform: nil)
        pillBg.fillColor = NSColor(calibratedWhite: 0.08, alpha: 0.92).cgColor
        pillBg.strokeColor = Theme.glow.withAlphaComponent(0.9).cgColor
        pillBg.lineWidth = 1.4
        pillBg.shadowColor = NSColor.black.cgColor
        pillBg.shadowOpacity = 0.45
        pillBg.shadowRadius = 10
        pillBg.shadowOffset = CGSize(width: 0, height: -3)
        rootLayer.addSublayer(pillBg)
        calloutLayers.append(pillBg)

        let txt = CATextLayer()
        txt.frame = pillRect.insetBy(dx: 12, dy: 7)
        txt.string = caption
        txt.font = font
        txt.fontSize = 13
        txt.isWrapped = true
        txt.alignmentMode = .center
        txt.foregroundColor = NSColor.white.cgColor
        txt.contentsScale = scale
        rootLayer.addSublayer(txt)
        calloutLayers.append(txt)

        CATransaction.commit()

        let pulse = CABasicAnimation(keyPath: "shadowRadius")
        pulse.fromValue = 5; pulse.toValue = 14; pulse.duration = 0.9
        pulse.autoreverses = true; pulse.repeatCount = .infinity
        frameLayer.add(pulse, forKey: "pulse")

        let draw = CABasicAnimation(keyPath: "strokeEnd")
        draw.fromValue = 0; draw.toValue = 1; draw.duration = 0.38
        draw.timingFunction = CAMediaTimingFunction(name: .easeOut)
        shaftLayer.add(draw, forKey: "draw")

        let headIn = CABasicAnimation(keyPath: "opacity")
        headIn.fromValue = 0; headIn.toValue = 1; headIn.duration = 0.16; headIn.beginTime = CACurrentMediaTime() + 0.25
        headIn.fillMode = .backwards
        headLayer.add(headIn, forKey: "in")

        let fadeDuration = max(1.5, seconds)
        let w = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            let fading = self.calloutLayers
            self.calloutLayers = []
            for l in fading {
                let anim = CABasicAnimation(keyPath: "opacity")
                anim.fromValue = 1; anim.toValue = 0; anim.duration = 0.3
                l.opacity = 0; l.add(anim, forKey: "out")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                fading.forEach { $0.removeFromSuperlayer() }
            }
        }
        calloutClearWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + fadeDuration, execute: w)
    }

    func parkCursor() {
        guard let cursor = cursor, let screen = NSScreen.active ?? NSScreen.main else { return }
        overlay?.sync(to: screen)
        guard let w = overlay?.contentView?.bounds.width else { return }
        // upper-middle of the screen: answers and questions appear right next to it, the top bar stays free for commands
        cursor.move(to: CGPoint(x: w * 0.42, y: max(screen.frame.height * 0.28, 200)))
    }
    var cursorLivePoint: CGPoint? { cursor?.isVisible == true ? cursor?.livePoint : nil }
    private var wasVisible = false
    func applyVoiceFx(_ v: VoiceState) {
        guard let cursor = cursor, !stopped else { return }
        func begin() {
            guard !fxActive else { return }
            fxActive = true; wasVisible = cursor.isVisible
            if !wasVisible { parkCursor() }                                                                                       // park BELOW the plate and its key hints
            cursor.show(); sync()
        }
        func end() {
            cursor.setMode(.none)
            if fxActive { fxActive = false; if !wasVisible { cursor.hide() }; sync() }
        }
        switch v {
        case .idle: end()
        case .listening: begin(); cursor.setMode(.listening)
        case .thinking: begin(); cursor.setMode(.thinking)
        case .confirm, .confirmTask, .confirmPath, .confirmReveal, .confirmQuit, .confirmURL: begin(); cursor.setMode(.ask)
        case .step: cursor.setMode(.ask)
        case .recording: break
        case .answer: begin(); cursor.setMode(.none)                      // the answer bubble sits next to the orb
        case .agentStep: cursor.setMode(.ask)
        case .agentThinking: cursor.show(); cursor.setMode(.thinking); sync()
        case .suggest: begin(); cursor.setMode(.ask)
        case .countdown: begin(); cursor.setMode(.ask)
        case .message(let m):
            let ok = ["Opened", "Selected", "Done", "Saved", "Hidden"].contains { m.hasPrefix($0) }
            let bad = ["No ", "Could not", "Did not", "Too short", "Heard:", "Microphone"].contains { m.hasPrefix($0) || m.contains($0) }
            if ok { begin(); cursor.setMode(.ok) } else if bad { begin(); cursor.setMode(.fail) } else { begin(); cursor.setMode(.none) }
        }
    }
    func refreshTasks() { taskNames = TaskRunner.list() }
    /// Used by task replay and AgentLoop: show the second cursor at a global Quartz screen point.
    func pointCursor(_ p: CGPoint) {
        let (screen, local) = ScreenCoords.toOverlay(globalQuartz: p)
        overlay?.sync(to: screen)
        cursor?.move(to: local); sync()
    }
    func rippleCursor(_ p: CGPoint, double: Bool = false) {
        let (screen, local) = ScreenCoords.toOverlay(globalQuartz: p)
        overlay?.sync(to: screen)
        if double { cursor?.move(to: local) { [weak self] in self?.cursor?.doubleRipple() } }
        else { cursor?.click(at: local) }
        sync()
    }
    var isRecording: Bool { if case .recording = voice { return true } else { return false } }
    @Published var talkKeyNote = ""
    @Published var stopKeyNote = ""
    @Published var typeKeyNote = ""
    @Published var claudeKeyNote = ""
    @Published var agyKeyNote = ""
    private var hotkeysReady = false
    static func loadKey(_ k: String) -> HotKeySpec? {
        UserDefaults.standard.data(forKey: k).flatMap { try? JSONDecoder().decode(HotKeySpec.self, from: $0) }
    }
    static func saveKey(_ k: String, _ v: HotKeySpec) { UserDefaults.standard.set(try? JSONEncoder().encode(v), forKey: k) }
    func rebind() {
        guard hotkeysReady else { return }
        stopKeyNote = GlobalHotKeys.bind(slot: 0, stopKey)
        talkKeyNote = GlobalHotKeys.bind(slot: 1, talkKey)
        typeKeyNote = GlobalHotKeys.bind(slot: 2, typeKey)
        claudeKeyNote = GlobalHotKeys.bind(slot: 3, claudeKey)
        agyKeyNote = GlobalHotKeys.bind(slot: 4, agyKey)
    }

    private var overlay: OverlayWindow?
    private var cursor: AgentCursor?
    private var server: ControlServer?
    private var pending: [DispatchWorkItem] = []
    private var syncing = false
    private var badge: StopBadge?
    private var hints: HintBar?
    fileprivate var planWin: PlanWindow?
    private var bag = Set<AnyCancellable>()

    func start() {
        guard cursor == nil, let screen = NSScreen.active ?? NSScreen.main else { return }
        let overlay = OverlayWindow(screen: screen)
        overlay.orderFrontRegardless()
        self.overlay = overlay
        cursor = AgentCursor(host: overlay.contentView!, scale: screen.backingScaleFactor)
        applySettings()
        FrontApp.start()
        VoiceController.shared.warmUp()
        Brain.activate(brain)
        let b = StopBadge(agent: self); badge = b
        b.cursorPoint = { [weak self] in self?.cursorLivePoint }
        let h = HintBar(agent: self); hints = h
        h.anchor = { [weak b] in b?.frame }
        let pw = PlanWindow(agent: self); planWin = pw
        Publishers.CombineLatest3($cursorVisible, $stopped, $voice)
            .sink { visible, stopped, voice in DispatchQueue.main.async {
                b.update(active: visible || voice != .idle, stopped: stopped)
                h.update(active: (visible || voice != .idle) && !voice.isMessage)
                if !voice.isSuggest && AgentModel.shared.planGoal != nil { AgentModel.shared.planGoal = nil }
                AgentModel.shared.planWin?.update(visible: voice.isSuggest && AgentModel.shared.planGoal != nil)
                AgentModel.shared.applyVoiceFx(voice)
                VoiceController.shared.voiceChanged(voice)
                var keep = false
                switch voice { case .thinking, .answer: keep = true; default: break }
                if !keep && AgentModel.shared.shot != nil { AgentModel.shared.shot = nil }
                if !keep || AgentModel.shared.stopped { AgentModel.shared.clearHighlight() }
                GlobalHotKeys.setKeys(enter: voice.wantsEnter && !stopped, esc: voice.wantsEsc && !stopped, digits: voice.isSuggest && !stopped)   // only while they mean something
            } }
            .store(in: &bag)
        GlobalHotKeys.install(
            onStop: { [weak self] in DispatchQueue.main.async { self?.stop() } },
            onTalkDown: { DispatchQueue.main.async { if AgentModel.shared.inputMode == 2 { TextBar.shared.toggle(); return }; AgentModel.shared.tapMode ? VoiceController.shared.talkToggle() : VoiceController.shared.talkDown() } },
            onTalkUp: { DispatchQueue.main.async { if AgentModel.shared.inputMode != 2 && !AgentModel.shared.tapMode { VoiceController.shared.talkUp() } } },
            onEnter: { DispatchQueue.main.async { AgentModel.shared.enterPressed() } },
            onEsc: { DispatchQueue.main.async { AgentModel.shared.escPressed() } })
        GlobalHotKeys.launchCLI = { id in DispatchQueue.main.async { CLILauncher.launch(id) } }
        GlobalHotKeys.typeOpen = { DispatchQueue.main.async { if AgentModel.shared.inputMode != 1 { TextBar.shared.toggle() } } }
        GlobalHotKeys.digit = { i in DispatchQueue.main.async { VoiceController.shared.choose(i) } }
        hotkeysReady = true
        rebind()
        server = ControlServer { [weak self] line, reply in
            self?.handleBridgeLine(line, reply: reply)
        }
        server?.start()
    }

    private func applySettings() {
        let i = min(max(sizeIndex, 0), Theme.sizes.count - 1)
        cursor?.setSize(Theme.sizes[i].scale)
        cursor?.setTagVisible(showTag)
        cursor?.speed = Theme.speeds[min(max(speedIndex, 0), Theme.speeds.count - 1)].factor
    }

    // MARK: stop / resume
    func stop() {
        escGraceWork?.cancel(); escGraceWork = nil; lastEscAt = .distantPast
        pending.forEach { $0.cancel() }; pending.removeAll()
        clearSoMOverlay()
        clearCallout()
        UserYieldMonitor.shared.stop()
        cursor?.stopNow()
        AgentLoop.shared.cancel()
        VoiceController.shared.cancelAll()
        fxActive = false
        stopped = true
        status = "Stopped"
        sync()
    }

    func resume() { stopped = false; status = "Idle" }

    // MARK: - Two-way JSON & legacy control bridge (127.0.0.1:8765)
    private func handleBridgeLine(_ line: String, reply: @escaping (String) -> Void) {
        guard line.hasPrefix("{") else {
            let parts = line.split(separator: " ").map(String.init)
            DispatchQueue.main.async { [weak self] in
                reply(self?.run(parts) ?? "ok")
            }
            return
        }
        guard let data = line.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cmd = (dict["cmd"] as? String)?.lowercased() else {
            reply(Self.jsonLine(["ok": false, "error": "Invalid JSON command"]))
            return
        }
        switch cmd {
        case "ping", "status":
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { reply("{\"ok\":false}"); return }
                let front = FrontApp.visibleOrFrontmost()
                reply(Self.jsonLine([
                    "ok": true,
                    "status": self.status,
                    "stopped": self.stopped,
                    "executionMode": self.executionMode.rawValue,
                    "brain": Brain.current,
                    "brainDetail": Brain.cloudName,
                    "frontApp": front?.localizedName ?? "",
                    "axTrusted": AX.trusted,
                    "screenAccess": CGPreflightScreenCaptureAccess()
                ]))
            }
        case "observe":
            let appName = dict["app"] as? String
            DispatchQueue.global(qos: .userInitiated).async {
                let res = AgentLoop.shared.observeFrontApp(appName: appName)
                reply(Self.jsonLine(res))
            }
        case "som":
            let showOverlay = (dict["overlay"] as? Bool) ?? true
            let appName = dict["app"] as? String
            DispatchQueue.global(qos: .userInitiated).async {
                let res = AgentLoop.shared.captureSoMPreview(showOverlay: showOverlay, appName: appName)
                reply(Self.jsonLine(res))
            }
        case "annotate":
            DispatchQueue.global(qos: .userInitiated).async {
                let res = AgentLoop.shared.annotateTarget(dict)
                reply(Self.jsonLine(res))
            }
        case "run_task":
            AgentLoop.shared.runExternalTask(dict) { res in
                reply(Self.jsonLine(res))
            }
        case "act":
            AgentLoop.shared.executeExternalAction(dict) { res in
                reply(Self.jsonLine(res))
            }
        case "goal":
            let text = (dict["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { reply(Self.jsonLine(["ok": false, "error": "Missing goal text"])); return }
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                guard !self.stopped else { reply(Self.jsonLine(["ok": false, "error": "Autopilot is stopped"])); return }
                AgentLoop.shared.start(goal: text)
                reply(Self.jsonLine(["ok": true, "started": text, "mode": self.executionMode.rawValue]))
            }
        case "steer":
            let text = (dict["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { reply(Self.jsonLine(["ok": false, "error": "Missing steer text"])); return }
            DispatchQueue.main.async {
                AgentLoop.shared.steer(text)
                reply(Self.jsonLine(["ok": true, "steered": text]))
            }
        case "stop":
            DispatchQueue.main.async { [weak self] in
                self?.stop()
                reply(Self.jsonLine(["ok": true, "stopped": true]))
            }
        case "resume":
            DispatchQueue.main.async { [weak self] in
                self?.resume()
                reply(Self.jsonLine(["ok": true, "stopped": false]))
            }
        case "selftest":
            let checks = Self.runSelfTests()
            let allOK = checks.allSatisfy { ($0["ok"] as? Bool) == true }
            reply(Self.jsonLine(["ok": allOK, "checks": checks]))
        default:
            reply(Self.jsonLine(["ok": false, "error": "Unknown cmd: \(cmd)"]))
        }
    }

    private static func jsonLine(_ obj: [String: Any]) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: obj),
              let s = String(data: d, encoding: .utf8) else { return "{\"ok\":false}" }
        return s
    }

    private static func runSelfTests() -> [[String: Any]] {
        var out: [[String: Any]] = []
        let s1 = CustomBrainSpec.parse("ollama:qwen2.5vl:7b")
        out.append(["name": "parse_ollama", "ok": s1.isLocalOnly && !s1.needsAPIKey])
        let s2 = CustomBrainSpec.parse("https://openrouter.ai/api/v1 | google/gemini-2.5-flash")
        out.append(["name": "parse_openrouter", "ok": !s2.isLocalOnly && s2.needsAPIKey])
        let s3 = CustomBrainSpec.parse("cli: codex exec --skip-git-repo-check")
        out.append(["name": "parse_cli", "ok": !s3.isLocalOnly && !s3.needsAPIKey])

        let rSafe = Guard.classifyAction(AgentAction(kind: .hover, reason: "hover menu"), targetRole: "AXButton", targetLabel: "View", windowTitle: "Notes")
        let rMed = Guard.classifyAction(AgentAction(kind: .click, reason: "click View"), targetRole: "AXButton", targetLabel: "View", windowTitle: "Notes")
        let rRisky = Guard.classifyAction(AgentAction(kind: .click, reason: "click Send"), targetRole: "AXButton", targetLabel: "Send", windowTitle: "Mail")
        let rNever = Guard.classifyAction(AgentAction(kind: .type, text: "secret"), targetRole: "AXSecureTextField", targetLabel: "Password", windowTitle: "Login")
        out.append(["name": "guard_tiers", "ok": rSafe == .safe && rMed == .medium && rRisky == .risky && rNever == .never])
        return out
    }

    // MARK: commands from the brain: move X Y | click X Y | show | hide | stop | resume | status
    private func run(_ p: [String]) -> String {
        guard let cmd = p.first else { return "ok" }
        switch cmd {
        case "stop": stop(); return "stopped"
        case "resume": resume(); return "ok"
        case "status": return stopped ? "stopped" : "idle"
        default: break
        }
        if stopped { return "stopped" }          // refuse everything while stopped
        switch cmd {
        case "move" where p.count == 3:
            if let x = Double(p[1]), let y = Double(p[2]) { status = "Moving to (\(Int(x)), \(Int(y)))"; cursor?.move(to: CGPoint(x: x, y: y)); idleSoon() }
        case "click" where p.count == 3:
            if let x = Double(p[1]), let y = Double(p[2]) { status = "Click at (\(Int(x)), \(Int(y)))"; cursor?.click(at: CGPoint(x: x, y: y)); idleSoon() }
        case "fx" where p.count == 2:     // preview an effect: fx listening|thinking|ask|ok|fail|none
            let modes: [String: AgentCursor.Mode] = ["listening": .listening, "thinking": .thinking, "ask": .ask, "ok": .ok, "fail": .fail, "none": .none]
            if let m = modes[p[1]] { cursor?.show(); cursor?.setMode(m) }
        case "dock" where p.count >= 2:   // test: glide to an app's Dock icon (no action afterwards). Replies with the reason if it cannot.
            let name = p.dropFirst().joined(separator: " ")
            return DockLaunch.glide(to: name, status: "Test: \(name) in the Dock", then: { _ in VoiceController.shared.say("Test done", seconds: 2) }) ? "ok" : "no: \(DockLaunch.lastFailure)"
        case "show": cursor?.show()
        case "hide": cursor?.hide()
        default: break
        }
        sync()
        return "ok"
    }

    private func schedule(after t: Double, _ block: @escaping () -> Void) {
        let w = DispatchWorkItem(block: block)
        pending.append(w)
        DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: w)
    }

    private func idleSoon() { schedule(after: 1.5) { [weak self] in if self?.stopped == false { self?.status = "Idle" } } }

    /// Keep the menu checkmark in step with the real state (without re-triggering didSet).
    private func sync() {
        let v = cursor?.isVisible ?? false
        if v != cursorVisible { syncing = true; cursorVisible = v; syncing = false }
    }

    func demo() {
        guard !stopped, let f = NSScreen.main?.frame else { return }
        let stops: [(Double, Double)] = [(0.2, 0.25), (0.75, 0.3), (0.7, 0.75), (0.25, 0.7), (0.5, 0.5)]
        for (i, s) in stops.enumerated() {
            schedule(after: Double(i) * 1.1) { [weak self] in
                guard let self = self, !self.stopped else { return }
                self.status = "Demo tour: step \(i + 1) of \(stops.count)"
                let pt = CGPoint(x: f.width * s.0, y: f.height * s.1)
                if i == stops.count - 1 { self.cursor?.click(at: pt) } else { self.cursor?.move(to: pt) }
                self.sync()
            }
        }
        schedule(after: Double(stops.count) * 1.1 + 0.5) { [weak self] in if self?.stopped == false { self?.status = "Idle" } }
    }
}
