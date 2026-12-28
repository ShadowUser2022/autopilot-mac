import AppKit
import QuartzCore

/// The agent's own cursor: a glowing gradient arrow with a name tag and a click ripple.
/// Coordinates you pass in are screen points, origin TOP-LEFT (same as CGEvent / screenshots).
final class AgentCursor {
    private let host: NSView
    private let container = CALayer()       // position == arrow tip
    private let body = CALayer()            // arrow + label; scaled for "size", anchored at the tip
    private let gradientLayer = CAGradientLayer()
    var speed: Double = 1.0                 // multiplies glide time (Theme.speeds)
    private var fxTimer: Timer?
    private var fxLayers: [CALayer] = []
    private let center = CGPoint(x: 0, y: 0)   // the orb is centred on the target point
    private let scale: CGFloat
    private(set) var isVisible = false
    private(set) var point = CGPoint(x: 200, y: 200)

    init(host: NSView, scale: CGFloat) {
        self.host = host
        self.scale = scale
        buildLayers()
        container.position = layerPoint(point)
        container.opacity = 0
        host.layer?.addSublayer(container)
    }

    // MARK: look
    private func arrowPath() -> CGPath {
        // y points UP in layer space; tip at (0,0), body hangs down-right.
        let p = CGMutablePath()
        p.move(to: CGPoint(x: 0, y: 0))
        p.addLine(to: CGPoint(x: 0, y: -19))
        p.addLine(to: CGPoint(x: 4.6, y: -14.6))
        p.addLine(to: CGPoint(x: 8.2, y: -22))
        p.addLine(to: CGPoint(x: 11.2, y: -20.6))
        p.addLine(to: CGPoint(x: 7.7, y: -13.4))
        p.addLine(to: CGPoint(x: 13.5, y: -13.4))
        p.closeSubpath()
        return p
    }

    private func buildLayers() {
        container.bounds = CGRect(x: 0, y: 0, width: 1, height: 1)
        body.bounds = CGRect(x: 0, y: 0, width: 1, height: 1)
        body.anchorPoint = .zero
        body.position = .zero
        container.addSublayer(body)
        container.shadowColor = Theme.glow.cgColor
        container.shadowOpacity = 0.95
        container.shadowRadius = Theme.glowRadius
        container.shadowOffset = .zero

        // glowing orb: radial highlight, thin white rim, breathing glow
        let gradient = gradientLayer
        gradient.type = .radial
        gradient.frame = CGRect(x: -8, y: -8, width: 16, height: 16)
        gradient.cornerRadius = 8
        gradient.colors = AgentCursor.orbColors(Theme.accentA, Theme.accentB)
        gradient.startPoint = CGPoint(x: 0.38, y: 0.62)
        gradient.endPoint = CGPoint(x: 1.0, y: 0.0)
        gradient.borderWidth = 1
        gradient.borderColor = NSColor.white.withAlphaComponent(0.85).cgColor
        body.addSublayer(gradient)
    }

    /// The glow animates only while the cursor is visible: an endless animation keeps the overlay compositing.
    private func startBreathing() {
        guard container.animation(forKey: "breathe") == nil else { return }
        let breathe = CABasicAnimation(keyPath: "shadowRadius")
        breathe.fromValue = Theme.glowRadius * 0.7; breathe.toValue = Theme.glowRadius * 1.6
        breathe.duration = 1.4; breathe.autoreverses = true; breathe.repeatCount = .infinity
        breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        container.add(breathe, forKey: "breathe")
    }

    static func orbColors(_ a: NSColor, _ b: NSColor) -> [CGColor] { [NSColor.white.cgColor, a.cgColor, b.cgColor] }

    // MARK: state effects (what is happening right now)
    enum Mode { case none, listening, thinking, ask, ok, fail }

    func setMode(_ m: Mode) {
        fxTimer?.invalidate(); fxTimer = nil
        fxLayers.forEach { $0.removeFromSuperlayer() }; fxLayers = []
        body.removeAnimation(forKey: "shake")
        gradientLayer.colors = AgentCursor.orbColors(Theme.accentA, Theme.accentB)
        container.shadowColor = Theme.glow.cgColor
        switch m {
        case .none: break
        case .listening:
            addDot(color: Theme.fxListen, at: CGPoint(x: 24, y: 6), radius: 4, pulse: true)
            emitRing(color: Theme.fxListen, inward: true)
            let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.emitRing(color: Theme.fxListen, inward: true) }
            RunLoop.main.add(t, forMode: .common); fxTimer = t
        case .thinking:
            let orbit = CALayer(); orbit.position = center; orbit.bounds = CGRect(x: -1, y: -1, width: 2, height: 2)
            for i in 0..<3 {
                let d = CAShapeLayer(); d.path = CGPath(ellipseIn: CGRect(x: -3, y: -3, width: 6, height: 6), transform: nil)
                d.fillColor = Theme.fxThink.withAlphaComponent(1 - CGFloat(i) * 0.25).cgColor
                let ang = CGFloat(i) * 2.094; d.position = CGPoint(x: cos(ang) * 22, y: sin(ang) * 22)
                orbit.addSublayer(d)
            }
            let spin = CABasicAnimation(keyPath: "transform.rotation.z")
            spin.fromValue = 0; spin.toValue = -2 * Double.pi; spin.duration = 1.5; spin.repeatCount = .infinity
            orbit.add(spin, forKey: "spin"); container.addSublayer(orbit); fxLayers.append(orbit)
        case .ask:
            let halo = CAShapeLayer(); halo.path = CGPath(ellipseIn: CGRect(x: -24, y: -24, width: 48, height: 48), transform: nil)
            halo.fillColor = Theme.glow.withAlphaComponent(0.12).cgColor; halo.position = center
            let br = CABasicAnimation(keyPath: "transform.scale"); br.fromValue = 0.85; br.toValue = 1.15
            br.duration = 1.0; br.autoreverses = true; br.repeatCount = .infinity; br.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            halo.add(br, forKey: "breathe"); container.insertSublayer(halo, below: body); fxLayers.append(halo)
        case .ok:
            container.shadowColor = Theme.fxOK.cgColor
            gradientLayer.colors = AgentCursor.orbColors(NSColor(calibratedRed: 0.55, green: 1, blue: 0.71, alpha: 1), Theme.fxOK)
            emitRing(color: Theme.fxOK, inward: false)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) { [weak self] in self?.emitRing(color: Theme.fxOK, inward: false) }
            addCheck()
        case .fail:
            container.shadowColor = Theme.fxFail.cgColor
            gradientLayer.colors = AgentCursor.orbColors(NSColor(calibratedRed: 1, green: 0.6, blue: 0.6, alpha: 1), Theme.fxFail)
            emitRing(color: Theme.fxFail, inward: false)
            let sh = CAKeyframeAnimation(keyPath: "position.x")
            sh.values = [0, -6, 6, -5, 5, -2, 0]; sh.isAdditive = true; sh.duration = 0.5
            body.add(sh, forKey: "shake")
        }
    }

    private func addDot(color: NSColor, at p: CGPoint, radius r: CGFloat, pulse: Bool) {
        let d = CAShapeLayer(); d.path = CGPath(ellipseIn: CGRect(x: -r, y: -r, width: 2 * r, height: 2 * r), transform: nil)
        d.fillColor = color.cgColor; d.position = p
        if pulse {
            let a = CABasicAnimation(keyPath: "opacity"); a.fromValue = 1; a.toValue = 0.3
            a.duration = 0.6; a.autoreverses = true; a.repeatCount = .infinity; d.add(a, forKey: "pulse")
        }
        container.addSublayer(d); fxLayers.append(d)
    }

    /// inward: rings flow INTO the cursor (it is listening). outward: burst (done / not found).
    private func emitRing(color: NSColor, inward: Bool) {
        let r = CAShapeLayer(); let d: CGFloat = 92
        r.path = CGPath(ellipseIn: CGRect(x: -d / 2, y: -d / 2, width: d, height: d), transform: nil)
        r.fillColor = nil; r.strokeColor = color.cgColor; r.lineWidth = 2; r.position = center
        container.addSublayer(r)
        let sc = CABasicAnimation(keyPath: "transform.scale")
        sc.fromValue = inward ? 1.0 : 0.15; sc.toValue = inward ? 0.15 : 1.0
        let op = CAKeyframeAnimation(keyPath: "opacity"); op.values = inward ? [0, 0.7, 0] : [0.7, 0]
        let g = CAAnimationGroup(); g.animations = [sc, op]; g.duration = inward ? 0.9 : 0.8
        g.isRemovedOnCompletion = false; g.fillMode = .forwards
        CATransaction.begin(); CATransaction.setCompletionBlock { r.removeFromSuperlayer() }
        r.add(g, forKey: "ring"); CATransaction.commit()
    }

    private func addCheck() {
        let b = CALayer(); b.position = CGPoint(x: 26, y: 10); b.bounds = CGRect(x: -13, y: -13, width: 26, height: 26)
        let c = CAShapeLayer(); c.path = CGPath(ellipseIn: CGRect(x: -13, y: -13, width: 26, height: 26), transform: nil)
        c.fillColor = Theme.fxOK.cgColor; b.addSublayer(c)
        let k = CAShapeLayer(); let p = CGMutablePath()
        p.move(to: CGPoint(x: -5, y: 0)); p.addLine(to: CGPoint(x: -1, y: -4)); p.addLine(to: CGPoint(x: 6, y: 5))
        k.path = p; k.strokeColor = NSColor.white.cgColor; k.fillColor = nil; k.lineWidth = 2.4; k.lineCap = .round; k.lineJoin = .round
        b.addSublayer(k)
        let pop = CAKeyframeAnimation(keyPath: "transform.scale"); pop.values = [0.2, 1.2, 1.0]; pop.duration = 0.3
        b.add(pop, forKey: "pop")
        container.addSublayer(b); fxLayers.append(b)
    }

    // MARK: settings
    func setSize(_ k: CGFloat) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        body.setAffineTransform(CGAffineTransform(scaleX: k, y: k))
        CATransaction.commit()
    }
    func setTagVisible(_ v: Bool) {}   // the "Autopilot" label is gone: state is shown by the orb itself

    /// Where the orb is right now (also mid-glide), screen points, origin TOP-LEFT.
    var livePoint: CGPoint {
        let p = container.presentation()?.position ?? container.position
        return CGPoint(x: p.x, y: host.bounds.height - p.y)
    }

    // MARK: helpers
    private func layerPoint(_ p: CGPoint) -> CGPoint {
        CGPoint(x: p.x, y: host.bounds.height - p.y)   // top-left -> AppKit bottom-left
    }

    // MARK: actions
    func show() {
        guard !isVisible else { return }
        isVisible = true
        startBreathing()
        fade(to: 1)
    }

    func hide() {
        isVisible = false
        fade(to: 0)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self = self, !self.isVisible else { return }
            self.container.removeAnimation(forKey: "breathe")
        }
    }

    private func fade(to value: Float) {
        let a = CABasicAnimation(keyPath: "opacity")
        a.fromValue = container.presentation()?.opacity ?? container.opacity
        a.toValue = value
        a.duration = 0.2
        container.opacity = value
        container.add(a, forKey: "fade")
    }

    /// Curved glide with a fading comet trail and a small settle at the end.
    func move(to p: CGPoint, completion: (() -> Void)? = nil) {
        show()
        let from = container.presentation()?.position ?? container.position
        let to = layerPoint(p)
        let dx = to.x - from.x, dy = to.y - from.y
        let dist = hypot(dx, dy)
        let duration = min(1.4, max(0.35, Double(dist) / 1100)) * speed
        point = p
        let ctrl = CGPoint(x: (from.x + to.x) / 2 - dy * 0.16, y: (from.y + to.y) / 2 + dx * 0.16)   // sideways bulge = arc
        let path = CGMutablePath(); path.move(to: from); path.addQuadCurve(to: to, control: ctrl)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [weak self] in self?.settle(); completion?() }
        let a = CAKeyframeAnimation(keyPath: "position")
        a.path = path
        a.duration = duration
        a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        container.position = to
        container.add(a, forKey: "move")
        CATransaction.commit()
        if dist > 40 { startTrail(for: duration) }
    }

    private func startTrail(for duration: Double) {
        let end = Date().addingTimeInterval(duration)
        let t = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            guard let self = self, Date() < end, let pos = self.container.presentation()?.position else { timer.invalidate(); return }
            let dot = CAShapeLayer()
            dot.path = CGPath(ellipseIn: CGRect(x: -6, y: -6, width: 12, height: 12), transform: nil)
            dot.fillColor = Theme.glow.withAlphaComponent(0.55).cgColor
            dot.position = pos
            self.host.layer?.insertSublayer(dot, below: self.container)
            let g = CAAnimationGroup()
            let f = CABasicAnimation(keyPath: "opacity"); f.fromValue = 0.8; f.toValue = 0
            let sc = CABasicAnimation(keyPath: "transform.scale"); sc.fromValue = 1; sc.toValue = 0.2
            g.animations = [f, sc]; g.duration = 0.5; g.isRemovedOnCompletion = false; g.fillMode = .forwards
            CATransaction.begin(); CATransaction.setCompletionBlock { dot.removeFromSuperlayer() }
            dot.add(g, forKey: "fade"); CATransaction.commit()
        }
        RunLoop.main.add(t, forMode: .common)
    }

    private func settle() {
        let a = CAKeyframeAnimation(keyPath: "transform.scale")
        a.values = [1.0, 1.1, 0.97, 1.0]; a.duration = 0.3
        container.add(a, forKey: "settle")
    }

    /// Emergency stop: freeze where it is, kill animations, hide.
    func stopNow() {
        if let pos = container.presentation()?.position { container.position = pos }
        container.removeAllAnimations()
        setMode(.none)
        isVisible = false
        container.opacity = 0
    }

    func click(at p: CGPoint) {
        move(to: p) { [weak self] in self?.ripple() }
    }

    func doubleRipple() {
        ripple()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { [weak self] in self?.ripple() }
    }

    private func ripple() {
        let r = CAShapeLayer()
        let d: CGFloat = 40
        r.path = CGPath(ellipseIn: CGRect(x: -d / 2, y: -d / 2, width: d, height: d), transform: nil)
        r.fillColor = NSColor(calibratedRed: 0.3, green: 0.9, blue: 1, alpha: 0.25).cgColor
        r.strokeColor = NSColor.white.cgColor
        r.lineWidth = 2
        r.position = container.position
        host.layer?.addSublayer(r)

        let grow = CABasicAnimation(keyPath: "transform.scale")
        grow.fromValue = 0.2; grow.toValue = 1.5
        let fadeOut = CABasicAnimation(keyPath: "opacity")
        fadeOut.fromValue = 1; fadeOut.toValue = 0
        let g = CAAnimationGroup()
        g.animations = [grow, fadeOut]
        g.duration = 0.5
        g.isRemovedOnCompletion = false
        g.fillMode = .forwards
        CATransaction.begin()
        CATransaction.setCompletionBlock { r.removeFromSuperlayer() }
        r.add(g, forKey: "ripple")
        CATransaction.commit()

        let press = CAKeyframeAnimation(keyPath: "transform.scale")
        press.values = [1.0, 0.82, 1.0]
        press.duration = 0.25
        container.add(press, forKey: "press")
    }
}
