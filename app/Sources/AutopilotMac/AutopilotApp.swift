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
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        MenuBarExtra("Autopilot", systemImage: Theme.menuBarSymbol) {
            Text(agent.status)
            if agent.stopped {
                Button("Resume") { agent.resume() }.keyboardShortcut("r")
            } else {
                Button("Stop everything") { agent.stop() }.keyboardShortcut(".")
            }
            Divider()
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
            Picker("Mode", selection: $agent.executionMode) { ForEach(ExecutionMode.allCases, id: \.self) { Text($0.title).tag($0) } }
            Divider()
            Button("Settings…") { NSApp.activate(ignoringOtherApps: true); openWindow(id: "settings") }.keyboardShortcut(",")
            Divider()
            Button("Quit") { NSApp.terminate(nil) }.keyboardShortcut("q")
        }
        .menuBarExtraStyle(.menu)

        Window("Autopilot Settings", id: "settings") { SettingsView() }
            .windowResizability(.contentSize)
    }
}
