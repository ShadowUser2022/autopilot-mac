import AppKit

/// All look-and-feel of the second cursor in ONE place. Change colors/shape/label here.
enum Theme {
    static let accentA = NSColor(calibratedRed: 0.25, green: 0.95, blue: 1.0, alpha: 1)   // gradient start (cyan)
    static let accentB = NSColor(calibratedRed: 0.62, green: 0.38, blue: 1.0, alpha: 1)   // gradient end (violet)
    static let glow    = NSColor(calibratedRed: 0.2, green: 0.9, blue: 1.0, alpha: 1)
    static let fxListen = NSColor(calibratedRed: 1.0, green: 0.35, blue: 0.35, alpha: 1)   // listening rings + mic dot
    static let fxOK     = NSColor(calibratedRed: 0.24, green: 0.82, blue: 0.47, alpha: 1)  // done
    static let fxFail   = NSColor(calibratedRed: 1.0, green: 0.35, blue: 0.42, alpha: 1)   // not found
    static let fxThink  = NSColor(calibratedRed: 0.62, green: 0.38, blue: 1.0, alpha: 1)   // orbiting dots
    static let glowRadius: CGFloat = 12
    static let tagText = "Autopilot"
    static let showDemoTour = false   // set true to bring "Demo tour" back in the menu
    static let showTag = false
    /// Cursor sizes shown in the menu: (name, scale)
    static let sizes: [(name: String, scale: CGFloat)] = [("Small", 0.8), ("Medium", 1.0), ("Large", 1.5)]
    static let defaultSize = 1
    /// How long you can pause while speaking before the recording is sent (tap mode)
    static let pauses: [(name: String, seconds: Double)] = [("Short  0.8 s", 0.8), ("Normal  1.5 s", 1.5), ("Long  2.5 s", 2.5)]
    /// Cursor travel speed shown in the menu: factor multiplies the glide time (lower = faster)
    static let speeds: [(name: String, factor: Double)] = [("Slow", 1.5), ("Normal", 1.0), ("Fast", 0.4)]
    static let menuBarSymbol = "cursorarrow.rays"   // SF Symbol in the menu bar
}
