import AppKit

/// All look-and-feel of the second cursor in ONE place. Change colors/shape/label here.
enum Theme {
    static let accentA = NSColor(calibratedRed: 1.00, green: 0.48, blue: 0.12, alpha: 1)   // gradient start (warm orange #FF7A1F)
    static let accentB = NSColor(calibratedRed: 0.94, green: 0.33, blue: 0.06, alpha: 1)   // gradient end (deep orange #F0540F)
    static let glow    = NSColor(calibratedRed: 1.00, green: 0.45, blue: 0.10, alpha: 1)   // warm orange halo
    static let fxListen = NSColor(calibratedRed: 1.0, green: 0.35, blue: 0.35, alpha: 1)   // listening rings + mic dot
    static let fxOK     = NSColor(calibratedRed: 0.24, green: 0.82, blue: 0.47, alpha: 1)  // done
    static let fxFail   = NSColor(calibratedRed: 1.0, green: 0.35, blue: 0.42, alpha: 1)   // not found
    static let fxThink  = NSColor(calibratedRed: 1.00, green: 0.58, blue: 0.16, alpha: 1)  // warm amber activity ring
    static let glowRadius: CGFloat = 8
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
