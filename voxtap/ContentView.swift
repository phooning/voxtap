import SwiftUI

struct ContentView: View {
    @Bindable var controller: AppController
    @State private var requested: UUID?

    var body: some View {
        Group {
            if controller.showLibrary {
                RecordingLibraryView(controller: controller, requested: controller.libraryRequest ?? requested)
            } else {
                RecorderView(controller: controller) {
                    if controller.libraryRequest == nil { controller.libraryRequest = controller.result?.manifest.id }
                    requested = controller.libraryRequest
                    controller.showLibrary = true
                }
            }
        }
        .frame(minWidth: 690, minHeight: 465)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Workspace", selection: $controller.showLibrary) {
                    Label("Recorder", systemImage: "waveform").tag(false)
                    Label("Library", systemImage: "music.note.list").tag(true)
                }
                .pickerStyle(.segmented)
                .disabled(controller.phase.isBusy || controller.fileWorkBusy)
            }
        }
        .alert("VoxTap", isPresented: Binding(
            get: { controller.exportError != nil }, set: { if !$0 { controller.exportError = nil } }
        )) {} message: {
            Text(controller.exportError ?? "")
        }
        .background(WindowVisibility(closed: {
            controller.playback.close()
            _ = controller.metadata.flush()
        }) { controller.setWindowVisible($0) })
    }
}
