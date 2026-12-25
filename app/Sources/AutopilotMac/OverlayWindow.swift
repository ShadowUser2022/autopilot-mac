import AppKit

extension NSScreen {
    /// Active screen under the mouse cursor (falling back to main or first screen).
    static var active: NSScreen? {
        let m = NSEvent.mouseLocation
        return screens.first { NSMouseInRect(m, $0.frame, false) } ?? main ?? screens.first
    }
}

/// Transparent, click-through window that covers one screen and floats above everything.
/// Your real mouse is never touched: this only DRAWS the agent's cursor.
final class OverlayWindow: NSWindow {
    init(screen: NSScreen) {
        super.init(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 2)   // above the plate and key hints: the cursor is never hidden
        ignoresMouseEvents = true          // clicks pass straight through to apps below
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let v = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        v.wantsLayer = true
        v.layer?.contentsScale = screen.backingScaleFactor
        contentView = v
        setFrame(screen.frame, display: true)
    }
    func sync(to screen: NSScreen) {
        contentView?.layer?.contentsScale = screen.backingScaleFactor
        if frame != screen.frame {
            setFrame(screen.frame, display: true)
            contentView?.frame = NSRect(origin: .zero, size: screen.frame.size)
        }
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
