import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)   // menu-bar only, no Dock icon
        AgentModel.shared.start()
    }
    func applicationWillTerminate(_ notification: Notification) {
        WhisperServer.shared.stop()
        Brain.shutdown()
    }
}

@main
struct AutopilotApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var agent = AgentModel.shared
    @StateObject private var scopeLock = ScopeLock.shared
    @Environment(\.openWindow) private var openWindow

    init() {
        if CommandLine.arguments.contains("--selftest") {
            AgentModel.emitSelfTestAndExit()
        }
    }

    var body: some Scene {
        MenuBarExtra("Autopilot", systemImage: scopeLock.activeScope != nil ? "lock.rectangle.on.rectangle" : Theme.menuBarSymbol) {
            Text(agent.status)
            if agent.stopped {
                Button("Resume") { agent.resume() }.keyboardShortcut("r")
            } else {
                Button("Stop everything") { agent.stop() }.keyboardShortcut(".")
            }
            Divider()
            if let scope = scopeLock.activeScope {
                Text("Locked: \(scope.shortTitle) (\(scope.mode == .app ? "App" : "Window"))")
            }
            Menu("Lock to App") {
                ForEach(scopeLock.runningLockableApps(), id: \.processIdentifier) { app in
                    Button(app.localizedName ?? "App") {
                        _ = scopeLock.lockToPID(app.processIdentifier, preferWindow: false)
                    }
                }
            }
            Button("Lock to Window…") { _ = scopeLock.presentSystemPicker() }
            if scopeLock.activeScope != nil {
                Button("Unlock Scope") { scopeLock.unlock() }
            }
            Divider()
            Menu("Publish Grace (Touch ID)") {
                if agent.touchIDGraceRemaining > 0 {
                    Text("Active: \(Biometric.formattedGrace(agent.touchIDGraceRemaining)) remaining")
                    Button("Revoke Grace Now") { Biometric.revokeGrace() }
                    Divider()
                }
                Button("Unlock for 15s (Touch ID)…") { agent.requestTimedPublishingGrace(seconds: 15) }
                Button("Unlock for 1 min (Touch ID)…") { agent.requestTimedPublishingGrace(seconds: 60) }
                Button("Unlock for 1 hour (Touch ID)…") { agent.requestTimedPublishingGrace(seconds: 3600) }
                Button("Unlock for 4 hours (Touch ID)…") { agent.requestTimedPublishingGrace(seconds: 14400) }
                Button("Unlock for 5 hours (Touch ID)…") { agent.requestTimedPublishingGrace(seconds: 18000) }
            }
            Picker("Mode", selection: Binding(get: { agent.executionMode }, set: { agent.requestExecutionMode($0) })) {
                ForEach(ExecutionMode.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Divider()
            Menu("More") {
                Toggle("Show cursor", isOn: $agent.cursorVisible)
                if Theme.showDemoTour { Button("Demo tour") { agent.demo() }.disabled(agent.stopped) }
                Divider()
                if agent.isRecording {
                    Button("Finish recording") { TaskRunner.shared.finishRecording() }
                } else {
                    Button("Record a task…") { TaskRunner.shared.startRecording() }.disabled(agent.stopped)
                }
                Menu("Tasks") {
                    if agent.taskNames.isEmpty { Text("No tasks yet") }
                    ForEach(agent.taskNames, id: \.self) { n in
                        Button("\(n)  (\(agent.allowRealClicks ? "real" : "dry-run"))") { TaskRunner.shared.replay(n) }
                    }
                }
                Picker("Brain", selection: $agent.brain) { ForEach(Brain.options, id: \.id) { Text($0.name).tag($0.id) } }
            }
            Button("Settings…") {
                openWindow(id: "settings")
                DispatchQueue.main.async {
                    NSApp.activate(ignoringOtherApps: true)
                    for w in NSApp.windows where w.title == "Autopilot Settings" {
                        w.makeKeyAndOrderFront(nil)
                    }
                }
            }.keyboardShortcut(",")
            Divider()
            Button("Quit") { NSApp.terminate(nil) }.keyboardShortcut("q")
        }
        .menuBarExtraStyle(.menu)

        Window("Autopilot Settings", id: "settings") { SettingsView() }
            .windowResizability(.contentSize)
    }
}
