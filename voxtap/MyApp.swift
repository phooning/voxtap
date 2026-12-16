import AppKit
import SwiftUI

@MainActor
final class VoxTapDelegate: NSObject, NSApplicationDelegate {
    let controller = AppController()

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if !controller.metadata.flush() {
            let alert = NSAlert()
            alert.messageText = "Some recording edits couldn’t be saved"
            alert.informativeText = "Keep VoxTap open to retry saving from the recording inspector."
            alert.addButton(withTitle: "Keep VoxTap Open")
            alert.addButton(withTitle: "Quit Without Saving")
            guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        }
        let controller = self.controller
        guard controller.phase.isBusy else {
            guard controller.processing.hasDelivery else { return .terminateNow }
            let alert = NSAlert()
            alert.messageText = "A recording is still being converted"
            alert.informativeText = "If you quit now, VoxTap keeps the original CAF and does not create the converted file."
            alert.addButton(withTitle: "Finish and Quit")
            alert.addButton(withTitle: "Quit Now")
            alert.addButton(withTitle: "Cancel")
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                controller.finishDeliveries { sender.reply(toApplicationShouldTerminate: true) }
                return .terminateLater
            case .alertSecondButtonReturn: return .terminateNow
            default: return .terminateCancel
            }
        }
        controller.onSettled = {
            controller.finishDeliveries { sender.reply(toApplicationShouldTerminate: true) }
        }
        controller.stop()
        return .terminateLater
    }
}

@main
struct VoxTapApp: App {
    @NSApplicationDelegateAdaptor(VoxTapDelegate.self) private var delegate

    var body: some Scene {
        Window("VoxTap", id: "recorder") {
            ContentView(controller: delegate.controller)
                .preferredColorScheme(delegate.controller.preferences.colorScheme)
        }
        .defaultSize(width: 820, height: 620)
        .windowResizability(.contentMinSize)
        .commands {
            CommandMenu("Recording") {
                RecordingCommands(controller: delegate.controller)
            }
        }

        Window("Compact Recorder", id: "compact") {
            CompactRecorder(controller: delegate.controller)
                .preferredColorScheme(delegate.controller.preferences.colorScheme)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.topTrailing)

        Settings {
            RecorderSettings(controller: delegate.controller)
                .preferredColorScheme(delegate.controller.preferences.colorScheme)
        }

        MenuBarExtra {
            RecordingMenu(controller: delegate.controller, elapsed: delegate.controller.menuElapsed)
        } label: {
            RecordingMenuLabel(controller: delegate.controller)
        }
    }
}

private struct RecordingMenuLabel: View {
    @Bindable var controller: AppController

    var body: some View {
        Image(systemName: menuSymbol)
            .accessibilityLabel("VoxTap · \(controller.phase.rawValue)")
    }

    private var menuSymbol: String {
        switch controller.phase {
        case .recording: "record.circle.fill"
        case .preparing, .finalizing: "record.circle"
        default: "waveform"
        }
    }
}

private struct RecordingMenu: View {
    @Bindable var controller: AppController
    var elapsed: MenuElapsed
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(controller.restartRequired ? "Restart required" : controller.phase.rawValue)
        if controller.phase.isBusy {
            if let source = controller.activeSource { Text(source) }
            Text(controller.activeTitle)
            if controller.phase == .recording { Text(clockLabel(Double(elapsed.seconds))) }
            Button("Add Marker") { controller.addMarker() }.disabled(controller.phase != .recording)
            Button("Stop Recording") { controller.stop() }
                .disabled(!controller.phase.canStop)
            Divider()
        }
        Button("Open Recorder") {
            openWindow(id: "recorder")
            NSApplication.shared.activate()
        }
        Button("Open Compact Recorder") {
            openWindow(id: "compact")
            NSApplication.shared.activate()
        }
        Button("Open Recording Folder") { NSWorkspace.shared.open(controller.directory) }
        Button("Quit VoxTap") { NSApplication.shared.terminate(nil) }
    }
}

private struct RecordingCommands: View {
    @Bindable var controller: AppController
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Start Recording") {
            openWindow(id: "recorder")
            controller.start()
        }
        .keyboardShortcut("r", modifiers: .command).disabled(!controller.canStart)
        Button("Stop Recording") { controller.stop() }
            .keyboardShortcut("r", modifiers: [.command, .shift]).disabled(!controller.phase.canStop)
        Button("Open Compact Recorder") { openWindow(id: "compact") }
        Button("Add Marker") { controller.addMarker() }
            .keyboardShortcut("m", modifiers: [.command, .shift]).disabled(controller.phase != .recording)
    }
}
