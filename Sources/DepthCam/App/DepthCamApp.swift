import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Started as a bare executable (swift run, scripts/run.sh --foreground), the process is not yet a regular app.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
struct DepthCamApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel()

    var body: some Scene {
        Window("DepthCam", id: "main") {
            ContentView()
                .environment(model)
                .environment(model.library)
                .frame(minWidth: 980, minHeight: 600)
                .task { await model.start() }
        }
        .defaultSize(width: 1400, height: 820)
        .commands {
            ModelCommands()
        }

        Window("Models", id: "models") {
            ModelManagerView()
                .environment(model)
                .environment(model.library)
                .frame(minWidth: 720, minHeight: 480)
        }
        .defaultSize(width: 820, height: 620)
    }
}

struct ModelCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(after: .windowArrangement) {
            Button("Manage Models…") { openWindow(id: "models") }
                .keyboardShortcut("m", modifiers: [.command, .shift])
        }
    }
}
