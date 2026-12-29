import AppKit
import SwiftUI

/// Spotlight-style one-line command box: type what you would say. Enter sends, Esc closes, mic switches to voice.
struct TextBarView: View {
    static let shadowPad = NSEdgeInsets(top: 28, left: 34, bottom: 40, right: 34)
    var send: (String) -> Void
    var mic: () -> Void
    var close: () -> Void
    @State private var text = ""
    @FocusState private var focused: Bool
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        HStack(spacing: 10) {
            Image(systemName: "text.cursor").foregroundStyle(.secondary)
            TextField("Type a command…  e.g. open Finder", text: $text)
                .textFieldStyle(.plain).font(.system(size: 16))
                .focused($focused)
                .onSubmit { let t = text.trimmingCharacters(in: .whitespacesAndNewlines); if !t.isEmpty { send(t) } }
                .onExitCommand { close() }
            Button(action: mic) { Image(systemName: "mic.fill").font(.system(size: 14)).frame(width: 28, height: 28) }
                .buttonStyle(.plain).foregroundStyle(.secondary).help("Speak instead")
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .frame(width: 460)
        .background(.regularMaterial, in: shape)
        .clipShape(shape)
        .overlay(shape.strokeBorder(Color.primary.opacity(0.13), lineWidth: 1))
        .shadow(color: .black.opacity(0.24), radius: 16, x: 0, y: 6)
        .padding(EdgeInsets(
            top: Self.shadowPad.top,
            leading: Self.shadowPad.left,
            bottom: Self.shadowPad.bottom,
            trailing: Self.shadowPad.right
        ))
        .onAppear { focused = true }
    }
}

private final class KeyPanel: NSPanel {
    var onResignKey: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override func resignKey() {
        super.resignKey()
        onResignKey?()
    }
}

final class TextBar {
    static let shared = TextBar()
    private var panel: NSPanel?

    func toggle() { panel == nil ? open() : close() }

    var isOpen: Bool { panel != nil }

    func open() {
        guard panel == nil, !AgentModel.shared.stopped else { return }
        // A running task pauses while you type.
        if AgentLoop.shared.holdForUser() { AgentModel.shared.voice = .message("Paused while you type  ·  Esc closes") }
        let view = TextBarView(
            send: { [weak self] t in self?.close(); VoiceController.shared.submitText(t) },
            mic: { [weak self] in self?.close(); VoiceController.shared.talkToggle() },
            close: { [weak self] in self?.close() })
        let host = HUDHostingView(rootView: view)
        host.hitInsets = TextBarView.shadowPad
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        let p = KeyPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.onResignKey = { [weak self] in self?.close() }
        p.contentView = host
        p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = false
        p.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 2)
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        if let f = (NSScreen.active ?? NSScreen.main)?.visibleFrame {
            let pad = TextBarView.shadowPad
            let vh = size.height - pad.top - pad.bottom
            p.setFrameOrigin(CGPoint(x: f.midX - size.width / 2, y: f.maxY - vh - 90 - pad.bottom))
        }
        panel = p
        NSApp.activate(ignoringOtherApps: true)
        p.makeKeyAndOrderFront(nil)
    }

    func close() {
        guard let p = panel else { return }
        panel = nil
        p.orderOut(nil)
        // After whatever closed it (send, mic) has run: if nothing was asked of the task, it carries on.
        DispatchQueue.main.async { AgentLoop.shared.interjectionEnded() }
    }
}
