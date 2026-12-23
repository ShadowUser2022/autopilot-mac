import AppKit
import SwiftUI

/// Spotlight-style one-line command box: type what you would say. Enter sends, Esc closes, mic switches to voice.
struct TextBarView: View {
    var send: (String) -> Void
    var mic: () -> Void
    var close: () -> Void
    @State private var text = ""
    @FocusState private var focused: Bool
    var body: some View {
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
        .background(RoundedRectangle(cornerRadius: 14).fill(.regularMaterial))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.primary.opacity(0.12)))
        .onAppear { focused = true }
    }
}

private final class KeyPanel: NSPanel { override var canBecomeKey: Bool { true } }

final class TextBar {
    static let shared = TextBar()
    private var panel: NSPanel?

    func toggle() { panel == nil ? open() : close() }

    func open() {
        guard panel == nil, !AgentModel.shared.stopped else { return }
        let view = TextBarView(
            send: { [weak self] t in self?.close(); VoiceController.shared.submitText(t) },
            mic: { [weak self] in self?.close(); VoiceController.shared.talkToggle() },
            close: { [weak self] in self?.close() })
        let host = NSHostingView(rootView: view)
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        let p = KeyPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.contentView = host
        p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = true
        p.level = .screenSaver
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        if let f = NSScreen.main?.visibleFrame { p.setFrameOrigin(CGPoint(x: f.midX - size.width / 2, y: f.maxY - size.height - 90)) }
        NSApp.activate(ignoringOtherApps: true)
        p.makeKeyAndOrderFront(nil)
        panel = p
    }

    func close() { panel?.orderOut(nil); panel = nil }
}
