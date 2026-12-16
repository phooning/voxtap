import AppKit
import SwiftUI

struct CompactRecorder: View {
    @Bindable var controller: AppController
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(controller.activeSource ?? controller.selected?.name ?? "VoxTap").font(.headline).lineLimit(1)
                Spacer()
                Label(controller.phase == .idle ? "Ready" : controller.phase.rawValue,
                      systemImage: controller.phase == .recording ? "record.circle.fill" : "waveform")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(controller.phase == .recording ? Color.red : Color.secondary)
            }
            if controller.phase.isBusy {
                TextField("Session title", text: $controller.sessionName, prompt: Text("Optional"))
                    .disabled(controller.phase == .finalizing)
            } else if let filename = controller.completionFiles.final?.lastPathComponent ?? controller.result?.manifest.outputFilename {
                Text(filename).font(.callout).lineLimit(1).truncationMode(.middle).help(filename)
            }
            RecorderTimer(elapsed: controller.menuElapsed, active: controller.phase.isBusy,
                          completed: controller.result?.manifest.duration)
                .frame(maxWidth: .infinity)
            if controller.phase.isBusy {
                if !controller.recorderVisible, let channels = controller.recordingFormat?.channelCount {
                    AudioMeterView(access: controller.presentation, channels: channels, showRMS: controller.preferences.showRMS)
                }
                RecorderHealth(telemetry: controller.recorderTelemetry, started: controller.recordingStart, compact: true)
            }
            HStack {
                Button {
                    openWindow(id: "recorder")
                    NSApp.activate()
                } label: {
                    Label("Open Recorder", systemImage: "macwindow").labelStyle(.iconOnly)
                }.help("Open Full Recorder")
                Spacer()
                if controller.phase.isBusy {
                    Button("Add Marker") { controller.addMarker() }.disabled(controller.phase != .recording)
                    Button("Stop Recording") { controller.stop() }
                        .buttonStyle(.borderedProminent).tint(.red).disabled(!controller.phase.canStop)
                } else {
                    Button("Start Recording") { controller.start() }
                        .buttonStyle(.borderedProminent).disabled(!controller.canStart)
                }
            }
        }
        .padding(16)
        .frame(width: 365)
        .background(WindowVisibility { controller.setCompactVisible($0) })
    }
}
