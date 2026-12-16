import AppKit
import SwiftUI

struct RecorderSettings: View {
    @Bindable var controller: AppController
    @State var tab = "general"

    var body: some View {
        TabView(selection: $tab) {
            Form {
                LabeledContent("Recording folder") {
                    Button(controller.directory.displayLocation) { controller.chooseDirectory() }
                        .help(controller.directory.path).disabled(controller.phase.isBusy)
                }
                Toggle("Restore the last application", isOn: preference(\.restoreSource, default: true))
                Toggle("Reuse the previous session title", isOn: preference(\.reuseTitle, default: false))
                Button("Restore Defaults…") { confirmingReset = true }
                    .confirmationDialog("Restore VoxTap preferences?", isPresented: $confirmingReset) {
                        Button("Restore Defaults") { controller.preferences = AppPreferences() }
                    } message: {
                        Text("This resets naming, source, waveform, playback and export preferences. Your recording folder is kept.")
                    }
            }.formStyle(.grouped).tabItem { Label("General", systemImage: "gearshape") }.tag("general")

            Form {
                Toggle("Append recording date", isOn: preference(\.appendRecordingDate, default: false))
                Picker("Date placement", selection: Binding(get: {
                    controller.preferences.order == SessionNaming.Order.titleFirst.rawValue
                        ? SessionNaming.Order.titleFirst.rawValue : SessionNaming.Order.dateFirst.rawValue
                }, set: { controller.preferences.order = $0 })) {
                    Text(SessionNaming.Order.titleFirst.rawValue).tag(SessionNaming.Order.titleFirst.rawValue)
                    Text(SessionNaming.Order.dateFirst.rawValue).tag(SessionNaming.Order.dateFirst.rawValue)
                }.disabled(controller.preferences.appendRecordingDate != true)
                Toggle("Include source application", isOn: $controller.preferences.includeSource)
                LabeledContent("Filename preview", value: controller.preferences.naming.filename("Practice session", source: "Discord", date: Date()))
                    .font(.callout)
                Picker("Warn when free space is below", selection: $controller.preferences.warningMiB) {
                    ForEach([256, 512, 1_024, 2_048], id: \.self) { Text("\($0) MiB").tag($0) }
                }
            }.formStyle(.grouped).tabItem { Label("Recording", systemImage: "record.circle") }.tag("recording")

            Form {
                Picker("Default output format", selection: Binding(get: { controller.preferences.deliveryFormat },
                                                                   set: { controller.preferences.deliveryFormat = $0 })) {
                    ForEach(AudioOutputFormat.available) { Text($0.title).tag($0) }
                }
                Picker("Default integer bit depth", selection: Binding(get: { controller.preferences.preferredIntegerBits }, set: { bits in
                    controller.preferences.integerBits = bits
                    let mapped: [AudioOutputFormat: AudioOutputFormat] = bits == 16
                        ? [.flac24: .flac16, .wav24: .wav16] : [.flac16: .flac24, .wav16: .wav24]
                    if let next = mapped[controller.preferences.deliveryFormat] { controller.preferences.deliveryFormat = next }
                })) {
                    Text("24-bit").tag(24)
                    Text("16-bit").tag(16)
                }
                Toggle("Automatically convert after recording", isOn: preference(\.autoConvert, default: true))
                    .disabled(controller.preferences.deliveryFormat == .caf)
                Toggle("Delete original after successful conversion", isOn: Binding(get: { !controller.preferences.keepsOriginal }, set: { delete in
                    if delete { confirmingDiscard = true } else { controller.preferences.keepOriginal = true }
                }))
                .disabled(controller.preferences.deliveryFormat == .caf)
                .confirmationDialog("Move native recordings to the Trash after delivery?", isPresented: $confirmingDiscard) {
                    Button("Move to Trash After Verified Delivery", role: .destructive) { controller.preferences.keepOriginal = false }
                } message: {
                    Text("After every delivered sample has been decoded and verified, the native CAF moves to the Trash. Integer formats quantize Float32 audio, so exact floating-point samples are then only in the Trash.")
                }
                Toggle("Open the review when recording completes", isOn: preference(\.openReviewAfterRecording, default: false))
                LabeledContent("Preferred export folder") {
                    Button(controller.preferences.exportDirectory.map { URL(fileURLWithPath: $0).displayLocation } ?? "Recording folder") {
                        chooseExportFolder()
                    }
                }
                if let levels = CodecSupport.flac.compressionLevels {
                    Picker("FLAC compression level", selection: Binding(get: { controller.preferences.flacCompressionLevel },
                                                                        set: { controller.preferences.flacLevel = $0 })) {
                        ForEach(Array(levels), id: \.self) { level in
                            Text(level == 5 ? "\(level) (default)" : level == 0 ? "\(level) (fastest)" : level == 8 ? "\(level) (smallest)" : "\(level)").tag(level)
                        }
                    }
                }
            }.formStyle(.grouped).tabItem { Label("Output", systemImage: "square.and.arrow.down") }.tag("output")

            Form {
                Picker("Window appearance", selection: Binding(get: { controller.preferences.appearance ?? "system" },
                                                               set: { controller.preferences.appearance = $0 })) {
                    Text("Follow System").tag("system")
                    Text("Light").tag("light")
                    Text("Dark").tag("dark")
                }
                Toggle("Show live waveform", isOn: preference(\.showWaveform, default: true))
                Picker("Live history", selection: $controller.preferences.waveformSeconds) {
                    ForEach([5, 15, 30], id: \.self) { Text("\($0) seconds").tag($0) }
                }.disabled(controller.preferences.showWaveform == false)
                Toggle("Separate left and right waveforms", isOn: $controller.preferences.separateStereo)
                Toggle("Show RMS level", isOn: $controller.preferences.showRMS)
            }.formStyle(.grouped).tabItem { Label("Appearance", systemImage: "waveform") }.tag("appearance")

            Form {
                Picker("Playback speed", selection: $controller.preferences.playbackSpeed) {
                    ForEach([0.75, 1, 1.25, 1.5, 2], id: \.self) { Text("\($0.formatted())×").tag($0) }
                }
                Slider(value: $controller.preferences.playbackVolume, in: 0...1) { Text("Playback volume") }
                Picker("Preferred export format", selection: $controller.preferences.exportFormat) {
                    ForEach(AudioOutputFormat.available) { Text($0.title).tag($0.rawValue) }
                }
            }.formStyle(.grouped).tabItem { Label("Playback & Export", systemImage: "play.circle") }.tag("playback")
        }
        .frame(width: 570, height: 400)
    }

    @State private var confirmingReset = false
    @State private var confirmingDiscard = false

    private func chooseExportFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.begin { response in
            if response == .OK, let url = panel.url { controller.preferences.exportDirectory = url.path }
        }
    }

    private func preference(_ path: WritableKeyPath<AppPreferences, Bool?>, default fallback: Bool) -> Binding<Bool> {
        Binding(get: { controller.preferences[keyPath: path] ?? fallback },
                set: { controller.preferences[keyPath: path] = $0 })
    }
}


extension AppPreferences {
    var colorScheme: ColorScheme? {
        switch appearance {
        case "light": .light
        case "dark": .dark
        default: nil
        }
    }
}
