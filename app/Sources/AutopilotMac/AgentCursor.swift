import AppKit
import QuartzCore

/// The agent's own cursor: a crisp Codex Computer Use–style orange pointer arrow with a white border, optional tag, and click ripple.
/// Coordinates you pass in are screen points, origin TOP-LEFT (same as CGEvent / screenshots).
final class AgentCursor {
    private let host: NSView
    private let container = CALayer()       // position == arrow tip hotspot (0, 0)
    private let body = CALayer()            // arrow layers; scaled for "size", anchored at the tip
    private let haloLayer = CAShapeLayer()
    private let borderLayer = CAShapeLayer()
    private let gradientLayer = CAGradientLayer()
    private let tagLayer = CALayer()
    var speed: Double = 1.0                 // multiplies glide time (Theme.speeds)
    private var fxTimer: Timer?
    private var fxLayers: [CALayer] = []
    private let center = CGPoint(x: 0, y: 0)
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
        // y points UP in layer space; tip hotspot strictly at (0, 0), body hangs down-right (~21pt tall).
        let p = CGMutablePath()
        p.move(to: CGPoint(x: 0, y: 0))
        p.addLine(to: CGPoint(x: 0.2, y: -18.2))
        p.addLine(to: CGPoint(x: 4.5, y: -13.9))
        p.addLine(to: CGPoint(x: 8.1, y: -21.0))
        p.addLine(to: CGPoint(x: 11.1, y: -19.6))
        p.addLine(to: CGPoint(x: 7.5, y: -12.6))
        p.addLine(to: CGPoint(x: 13.6, y: -12.4))
        p.closeSubpath()
        return p
    }

    private func buildLayers() {
        container.bounds = CGRect(x: 0, y: 0, width: 1, height: 1)
        body.bounds = CGRect(x: 0, y: 0, width: 1, height: 1)
        body.anchorPoint = .zero
        body.position = .zero
        body.shadowColor = NSColor.black.cgColor
        body.shadowOpacity = 0.32
        body.shadowRadius = 4
        body.shadowOffset = CGSize(width: 0, height: -1.5)
        container.addSublayer(body)

        let path = arrowPath()

        // 1. Soft warm orange outer halo
        haloLayer.path = path
        haloLayer.fillColor = Theme.glow.withAlphaComponent(0.18).cgColor
        haloLayer.strokeColor = nil
        haloLayer.shadowColor = Theme.glow.cgColor
        haloLayer.shadowOpacity = 0.72
        haloLayer.shadowRadius = Theme.glowRadius
        haloLayer.shadowOffset = .zero
        body.addSublayer(haloLayer)

        // 2. Crisp white outer border for contrast over both light and dark UIs
        borderLayer.path = path
        borderLayer.fillColor = NSColor.white.cgColor
        borderLayer.strokeColor = NSColor.white.cgColor
        borderLayer.lineWidth = 2.4
        borderLayer.lineJoin = .round
        borderLayer.lineCap = .round
        body.addSublayer(borderLayer)

        // 3. Warm orange linear gradient fill masked to the exact arrow silhouette
        gradientLayer.type = .axial
        gradientLayer.frame = CGRect(x: -2, y: -24, width: 19, height: 26)
        gradientLayer.colors = AgentCursor.arrowColors(Theme.accentA, Theme.accentB)
        gradientLayer.startPoint = CGPoint(x: 0.1, y: 0.95)
        gradientLayer.endPoint = CGPoint(x: 0.9, y: 0.05)

        var tx = CGAffineTransform(translationX: 2, y: 24)
        let maskLayer = CAShapeLayer()
        maskLayer.path = path.copy(using: &tx)
        maskLayer.fillColor = NSColor.black.cgColor
        gradientLayer.mask = maskLayer
        body.addSublayer(gradientLayer)

        // 4. Optional compact Codex-style pill tag (hidden by default via Theme.showTag)
        let font = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
        let label = Theme.tagText as NSString
        let sz = label.size(withAttributes: [.font: font])
        let pw = ceil(sz.width) + 14
        let ph = max(18, ceil(sz.height) + 6)
        tagLayer.bounds = CGRect(x: 0, y: 0, width: pw, height: ph)
        tagLayer.anchorPoint = CGPoint(x: 0, y: 1)
        tagLayer.position = CGPoint(x: 14, y: -22)
        tagLayer.backgroundColor = Theme.accentB.withAlphaComponent(0.95).cgColor
        tagLayer.cornerRadius = ph / 2
        tagLayer.borderWidth = 1
        tagLayer.borderColor = NSColor.white.withAlphaComponent(0.85).cgColor
        tagLayer.shadowColor = NSColor.black.cgColor
        tagLayer.shadowOpacity = 0.28
        tagLayer.shadowRadius = 4
        tagLayer.shadowOffset = CGSize(width: 0, height: -1.5)
        let textLayer = CATextLayer()
        textLayer.string = Theme.tagText
        textLayer.font = font
        textLayer.fontSize = 10.5
        textLayer.alignmentMode = .center
        textLayer.foregroundColor = NSColor.white.cgColor
        textLayer.contentsScale = scale
        let lineH = ceil(font.ascender - font.descender)
        textLayer.frame = CGRect(x: 0, y: floor((ph - lineH) / 2), width: pw, height: lineH + 1)
        tagLayer.addSublayer(textLayer)
        tagLayer.isHidden = !Theme.showTag
        container.addSublayer(tagLayer)
    }

    /// Subtle halo breathing only while visible so the overlay does not burn GPU when idle.
    private func startBreathing() {
        guard haloLayer.animation(forKey: "breathe") == nil else { return }
        let breathe = CABasicAnimation(keyPath: "shadowRadius")
        breathe.fromValue = Theme.glowRadius * 0.75
        breathe.toValue = Theme.glowRadius * 1.45
        breathe.duration = 1.6
        breathe.autoreverses = true
        breathe.repeatCount = .infinity
        breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        haloLayer.add(breathe, forKey: "breathe")
    }

    static func arrowColors(_ a: NSColor, _ b: NSColor) -> [CGColor] { [a.cgColor, b.cgColor] }

    // MARK: state effects (what is happening right now)
    enum Mode { case none, listening, thinking, ask, ok, fail }

    func setMode(_ m: Mode) {
        fxTimer?.invalidate(); fxTimer = nil
        fxLayers.forEach { $0.removeFromSuperlayer() }; fxLayers = []
        body.removeAnimation(forKey: "shake")
        gradientLayer.colors = AgentCursor.arrowColors(Theme.accentA, Theme.accentB)
        haloLayer.shadowColor = Theme.glow.cgColor
        haloLayer.fillColor = Theme.glow.withAlphaComponent(0.18).cgColor
        switch m {
        case .none:
            break
        case .listening:
            addDot(color: Theme.fxListen, at: CGPoint(x: 18, y: -10), radius: 3.5, pulse: true)
            emitRing(color: Theme.fxListen, inward: true)
            let t = Timer(timeInterval: 0.65, repeats: true) { [weak self] _ in self?.emitRing(color: Theme.fxListen, inward: true) }
            RunLoop.main.add(t, forMode: .common); fxTimer = t
        case .thinking:
            let ring = CAShapeLayer()
            let d: CGFloat = 24
            ring.path = CGPath(ellipseIn: CGRect(x: -d / 2, y: -d / 2, width: d, height: d), transform: nil)
            ring.fillColor = nil
            ring.strokeColor = Theme.fxThink.withAlphaComponent(0.85).cgColor
            ring.lineWidth = 1.8
            ring.position = center
            let sc = CABasicAnimation(keyPath: "transform.scale")
            sc.fromValue = 0.72; sc.toValue = 1.38
            let op = CABasicAnimation(keyPath: "opacity")
            op.fromValue = 0.85; op.toValue = 0.12
            let g = CAAnimationGroup()
            g.animations = [sc, op]
            g.duration = 1.15
            g.repeatCount = .infinity
            g.timingFunction = CAMediaTimingFunction(name: .easeOut)
            ring.add(g, forKey: "pulse")
            container.insertSublayer(ring, below: body)
            fxLayers.append(ring)
        case .ask:
            let halo = CAShapeLayer()
            let d: CGFloat = 34
            halo.path = CGPath(ellipseIn: CGRect(x: -d / 2, y: -d / 2, width: d, height: d), transform: nil)
            halo.fillColor = Theme.glow.withAlphaComponent(0.14).cgColor
            halo.strokeColor = Theme.accentA.withAlphaComponent(0.35).cgColor
            halo.lineWidth = 1
            halo.position = center
            let br = CABasicAnimation(keyPath: "transform.scale")
            br.fromValue = 0.84; br.toValue = 1.14
            br.duration = 1.0; br.autoreverses = true; br.repeatCount = .infinity
            br.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            halo.add(br, forKey: "breathe")
            container.insertSublayer(halo, below: body)
            fxLayers.append(halo)
        case .ok:
            haloLayer.shadowColor = Theme.fxOK.cgColor
            haloLayer.fillColor = Theme.fxOK.withAlphaComponent(0.18).cgColor
            gradientLayer.colors = AgentCursor.arrowColors(NSColor(calibratedRed: 0.36, green: 0.90, blue: 0.56, alpha: 1), Theme.fxOK)
            emitRing(color: Theme.fxOK, inward: false)
            addCheck()
        case .fail:
            haloLayer.shadowColor = Theme.fxFail.cgColor
            haloLayer.fillColor = Theme.fxFail.withAlphaComponent(0.18).cgColor
            gradientLayer.colors = AgentCursor.arrowColors(NSColor(calibratedRed: 1.0, green: 0.52, blue: 0.52, alpha: 1), Theme.fxFail)
            emitRing(color: Theme.fxFail, inward: false)
            let sh = CAKeyframeAnimation(keyPath: "position.x")
            sh.values = [0, -5, 5, -4, 4, -2, 0]; sh.isAdditive = true; sh.duration = 0.45
            body.add(sh, forKey: "shake")
        }
    }

    private func addDot(color: NSColor, at p: CGPoint, radius r: CGFloat, pulse: Bool) {
        let d = CAShapeLayer()
        d.path = CGPath(ellipseIn: CGRect(x: -r, y: -r, width: 2 * r, height: 2 * r), transform: nil)
        d.fillColor = color.cgColor
        d.strokeColor = NSColor.white.withAlphaComponent(0.9).cgColor
        d.lineWidth = 1
        d.position = p
        if pulse {
            let a = CABasicAnimation(keyPath: "opacity"); a.fromValue = 1; a.toValue = 0.35
            a.duration = 0.6; a.autoreverses = true; a.repeatCount = .infinity; d.add(a, forKey: "pulse")
        }
        container.addSublayer(d); fxLayers.append(d)
    }

    /// inward: rings flow INTO the cursor tip (listening). outward: burst (done / fail).
    private func emitRing(color: NSColor, inward: Bool) {
        let r = CAShapeLayer(); let d: CGFloat = 56
        r.path = CGPath(ellipseIn: CGRect(x: -d / 2, y: -d / 2, width: d, height: d), transform: nil)
        r.fillColor = nil; r.strokeColor = color.cgColor; r.lineWidth = 1.8; r.position = center
        container.insertSublayer(r, below: body)
        let sc = CABasicAnimation(keyPath: "transform.scale")
        sc.fromValue = inward ? 1.0 : 0.2; sc.toValue = inward ? 0.2 : 1.0
        let op = CAKeyframeAnimation(keyPath: "opacity"); op.values = inward ? [0, 0.72, 0] : [0.75, 0]
        let g = CAAnimationGroup(); g.animations = [sc, op]; g.duration = inward ? 0.85 : 0.65
        g.isRemovedOnCompletion = false; g.fillMode = .forwards
        CATransaction.begin(); CATransaction.setCompletionBlock { r.removeFromSuperlayer() }
        r.add(g, forKey: "ring"); CATransaction.commit()
    }

    private func addCheck() {
        let b = CALayer(); b.position = CGPoint(x: 18, y: -10); b.bounds = CGRect(x: -9, y: -9, width: 18, height: 18)
        let c = CAShapeLayer(); c.path = CGPath(ellipseIn: CGRect(x: -9, y: -9, width: 18, height: 18), transform: nil)
        c.fillColor = Theme.fxOK.cgColor
        c.strokeColor = NSColor.white.withAlphaComponent(0.9).cgColor
        c.lineWidth = 1.2
        b.addSublayer(c)
        let k = CAShapeLayer(); let p = CGMutablePath()
        p.move(to: CGPoint(x: -3.5, y: 0)); p.addLine(to: CGPoint(x: -0.8, y: -2.8)); p.addLine(to: CGPoint(x: 4.2, y: 3.4))
        k.path = p; k.strokeColor = NSColor.white.cgColor; k.fillColor = nil; k.lineWidth = 2.0; k.lineCap = .round; k.lineJoin = .round
        b.addSublayer(k)
        let pop = CAKeyframeAnimation(keyPath: "transform.scale"); pop.values = [0.25, 1.18, 1.0]; pop.duration = 0.28
        b.add(pop, forKey: "pop")
        container.addSublayer(b); fxLayers.append(b)
    }

    // MARK: settings
    func setSize(_ k: CGFloat) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        body.setAffineTransform(CGAffineTransform(scaleX: k, y: k))
        CATransaction.commit()
    }

    func setTagVisible(_ v: Bool) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        tagLayer.isHidden = !v
        CATransaction.commit()
    }

    /// Where the pointer tip is right now (also mid-glide), screen points, origin TOP-LEFT.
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
            self.haloLayer.removeAnimation(forKey: "breathe")
        }
    }

    private func fade(to value: Float) {
        let a = CABasicAnimation(keyPath: "opacity")
        a.fromValue = container.presentation()?.opacity ?? container.opacity
        a.toValue = value
        a.duration = 0.18
        container.opacity = value
        container.add(a, forKey: "fade")
    }

    /// Smooth Codex-style glide with a subtle human curve and responsive ease-out.
    func move(to p: CGPoint, completion: (() -> Void)? = nil) {
        show()
        let from = container.presentation()?.position ?? container.position
        let to = layerPoint(p)
        let dx = to.x - from.x, dy = to.y - from.y
        let dist = hypot(dx, dy)
        let duration = min(0.85, max(0.18, Double(dist) / 1450)) * speed
        point = p
        let ctrl = CGPoint(x: (from.x + to.x) / 2 - dy * 0.045, y: (from.y + to.y) / 2 + dx * 0.045)
        let path = CGMutablePath(); path.move(to: from); path.addQuadCurve(to: to, control: ctrl)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [weak self] in self?.settle(); completion?() }
        let a = CAKeyframeAnimation(keyPath: "position")
        a.path = path
        a.duration = duration
        a.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
        container.position = to
        container.add(a, forKey: "move")
        CATransaction.commit()
    }

    private func settle() {
        let a = CAKeyframeAnimation(keyPath: "transform.scale")
        a.values = [1.0, 1.05, 0.99, 1.0]; a.duration = 0.22
        container.add(a, forKey: "settle")
    }

    /// Emergency stop: freeze where it is, kill animations, hide.
    func stopNow() {
        if let pos = container.presentation()?.position { container.position = pos }
        container.removeAllAnimations()
        haloLayer.removeAllAnimations()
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
        let d: CGFloat = 32
        r.path = CGPath(ellipseIn: CGRect(x: -d / 2, y: -d / 2, width: d, height: d), transform: nil)
        r.fillColor = Theme.glow.withAlphaComponent(0.24).cgColor
        r.strokeColor = Theme.accentA.withAlphaComponent(0.95).cgColor
        r.lineWidth = 2
        r.position = container.position
        host.layer?.insertSublayer(r, below: container)

        let grow = CABasicAnimation(keyPath: "transform.scale")
        grow.fromValue = 0.22; grow.toValue = 1.45
        let fadeOut = CABasicAnimation(keyPath: "opacity")
        fadeOut.fromValue = 0.95; fadeOut.toValue = 0
        let g = CAAnimationGroup()
        g.animations = [grow, fadeOut]
        g.duration = 0.42
        g.isRemovedOnCompletion = false
        g.fillMode = .forwards
        CATransaction.begin()
        CATransaction.setCompletionBlock { r.removeFromSuperlayer() }
        r.add(g, forKey: "ripple")
        CATransaction.commit()

        let press = CAKeyframeAnimation(keyPath: "transform.scale")
        press.values = [1.0, 0.86, 1.0]
        press.duration = 0.22
        container.add(press, forKey: "press")
    }
}
