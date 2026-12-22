import AppKit
import SwiftUI

struct RecorderView: View {
    @Bindable var controller: AppController
    var review: () -> Void

    var body: some View {
        HSplitView {
            RecorderSources(controller: controller)
                .frame(minWidth: 190, idealWidth: 226, maxWidth: 260)
            RecorderPanel(controller: controller, review: review)
                .frame(minWidth: 420)
        }
        .frame(minWidth: 650, minHeight: 440)
        .task(id: controller.windowVisible) {
            guard controller.windowVisible else { return }
            while !Task.isCancelled {
                await controller.refresh()
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .onChange(of: controller.sourceID) { _, _ in controller.selectSource() }
    }

}

private struct RecorderSources: View {
    @Bindable var controller: AppController
    @State private var search = ""
    @State private var activeOnly = false
    @State private var includeBackgroundProcesses = false

    private var sections: [ProcessRegistry.Section] {
        let visible = controller.sources.filter {
            includeBackgroundProcesses || $0.id.hasPrefix("app-") || $0.outputRunning || $0.id == controller.sourceID
        }
        return ProcessRegistry.sections(visible, query: search, activeOnly: activeOnly,
                                 favorites: controller.preferences.favoriteSources ?? [],
                                 recents: controller.preferences.recentSources ?? [])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Sources").font(.headline)
                Spacer()
                Menu {
                    Toggle("Running output only", isOn: $activeOnly)
                    Toggle("Show background processes", isOn: $includeBackgroundProcesses)
                } label: { Image(systemName: "line.3.horizontal.decrease") }
                .menuStyle(.borderlessButton).fixedSize()
                .accessibilityLabel("Filter sources")
                Button { Task { await controller.refresh() } } label: {
                    Label("Refresh Sources", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless).help("Refresh Sources")
            }
            .padding([.top, .horizontal], 12)
            TextField("Find an application", text: $search)
                .padding(12)
            Divider()
            List(selection: $controller.sourceID) {
                ForEach(sections) { section in
                    Section(section.id) {
                        ForEach(section.sources) { source in
                            sourceRow(source).tag(source.id)
                        }
                    }
                }
            }
            .overlay {
                if sections.isEmpty {
                    Text(activeOnly ? "No matching apps with running output" : "No matching audio sources")
                        .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).padding()
                }
            }
        }
        .disabled(controller.phase.isBusy)
    }

    private func sourceRow(_ source: ApplicationSource) -> some View {
        let favorite = source.preferenceKey.map { controller.preferences.favoriteSources?.contains($0) == true } ?? false
        return HStack(spacing: 8) {
            Group {
                if let icon = source.icon { Image(nsImage: icon).resizable() }
                else { Image(systemName: "app").resizable().scaledToFit().foregroundStyle(.secondary) }
            }
            .frame(width: 20, height: 20).accessibilityHidden(true)
            Text(source.name).lineLimit(1)
            Spacer(minLength: 3)
            if favorite { Image(systemName: "star.fill").accessibilityLabel("Favorite source") }
            if source.outputRunning {
                Image(systemName: "speaker.wave.2")
                    .accessibilityLabel("Core Audio output running")
                    .help("Core Audio reports running output. The signal may be silent.")
            }
        }
        .contextMenu {
            if let key = source.preferenceKey {
                Button(favorite ? "Remove from Favorites" : "Add to Favorites") {
                    var values = controller.preferences.favoriteSources ?? []
                    if favorite { values.removeAll { $0 == key } }
                    else { values.append(key) }
                    controller.preferences.favoriteSources = values
                }
            }
        }
    }
}

private struct RecorderPanel: View {
    @Bindable var controller: AppController
    let review: () -> Void
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                selection
                controls
                naming
                RecorderOutputFormat(controller: controller)
                if controller.phase == .idle || controller.phase.isBusy {
                    if controller.preferences.showWaveform != false {
                        RecorderWaveform(telemetry: controller.recorderTelemetry, busy: controller.phase.isBusy,
                                         separated: controller.preferences.separateStereo, markers: controller.activeMarkers)
                    }
                    if controller.phase.isBusy {
                        if let channels = controller.recordingFormat?.channelCount {
                            AudioMeterView(access: controller.presentation, channels: channels, showRMS: controller.preferences.showRMS)
                        }
                        RecorderHealth(telemetry: controller.recorderTelemetry, started: controller.recordingStart)
                    }
                }
                if let result = controller.result {
                    completion(result)
                    if result.audioURL != nil {
                        CompletionReview(controller: controller, result: result, review: review)
                    }
                }
                Divider()
                storage
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onChange(of: controller.result?.manifest.id) { _, id in
            if id != nil, controller.result?.audioURL != nil, controller.preferences.openReviewAfterRecording == true { review() }
        }
    }

    @ViewBuilder
    private var selection: some View {
        if let source = controller.selected {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 9) {
                    if let icon = source.icon {
                        Image(nsImage: icon).resizable().frame(width: 27, height: 27)
                            .accessibilityHidden(true)
                    }
                    Text(source.name).font(.title2.bold())
                }
                if source.processes.isEmpty {
                    Text("Start audio in this app to make a Core Audio process available.")
                        .foregroundStyle(.secondary)
                } else {
                    let scope = source.processes.first { $0.id == controller.processID }
                    Text(scope.map { "Process: \($0.name)" } ?? "Application · \(source.processes.count) registered processes")
                        .font(.callout).foregroundStyle(.secondary)
                    DisclosureGroup("Process selection") {
                        Picker("Capture scope", selection: $controller.processID) {
                            Text("Entire application").tag(nil as AudioProcess.ID?)
                            ForEach(source.processes) { process in
                                Text("\(process.name) · PID \(process.pid)").tag(Optional(process.id))
                            }
                        }
                        .disabled(controller.phase.isBusy)
                        if let scope {
                            Text("Core Audio object \(scope.objectID) · \(scope.outputRunning ? "Output running" : "Output idle")")
                                .foregroundStyle(.secondary)
                        }
                    }.font(.caption)
                }
            }
        } else {
            Text("Select an application to record").font(.title2.bold())
        }

        if let error = controller.sourceError {
            Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
        }
    }

    private var naming: some View {
        let preview = controller.filenamePreview
        return VStack(alignment: .leading, spacing: 4) {
            Text(controller.result == nil ? "Session title" : "Next session title")
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            TextField("Session title", text: $controller.sessionName, prompt: Text("Optional"))
                .labelsHidden()
                .disabled(controller.phase == .finalizing)
            if controller.target != nil {
                Text(preview)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    .help(preview)
                    .accessibilityLabel("Output filename: \(preview)")
            }
        }
    }

    private var storage: some View {
        let throughput = controller.recordingBytesPerSecond
        let hourly = ByteCountFormatter.string(fromByteCount: Int64(throughput * 3_600), countStyle: .file)
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                Label(controller.directory.displayLocation, systemImage: "folder")
                    .lineLimit(1).truncationMode(.middle).help(controller.directory.path)
                Spacer()
                Menu {
                    Button("Open in Finder") { NSWorkspace.shared.open(controller.directory) }
                    Button("Copy Path") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(controller.directory.path, forType: .string)
                    }
                    Button("Choose Folder…") { controller.chooseDirectory() }.disabled(controller.phase.isBusy)
                } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("Output folder actions")
            }
            if let storage = controller.storage {
                let available = ByteCountFormatter.string(fromByteCount: storage.availableBytes, countStyle: .file)
                let estimate = clockLabel(Double(storage.availableBytes) / throughput)
                Text("\(available) free · ~\(estimate) remaining · \(hourly)/hr")
                    .foregroundStyle(storage.availableBytes < Int64(controller.preferences.warningMiB) * 1_048_576 ? Color.orange : Color.secondary)
            } else {
                Text("\(hourly)/hr · Destination space unavailable").foregroundStyle(.secondary)
            }
            if controller.recordingFormat == nil {
                Text("Estimate for stereo Float32 at 48 kHz").foregroundStyle(.secondary)
            }
        }
        .font(.caption.monospacedDigit())
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center) {
                RecorderTimer(elapsed: controller.menuElapsed, active: controller.phase.isBusy,
                              completed: controller.result?.manifest.duration)
                Spacer()
                let status = controller.result?.manifest.outcomeLabel ?? (controller.phase == .idle ? "Ready" : controller.phase.rawValue)
                Label(status, systemImage: phaseIcon)
                    .foregroundStyle(controller.phase == .recording ? Color.red : Color.secondary)
                    .fontWeight(.medium)
            }
            HStack {
                if controller.phase.isBusy {
                    Button { controller.stop() } label: { Label("Stop Recording", systemImage: "stop.fill") }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .disabled(!controller.phase.canStop)
                } else {
                    Button { controller.start() } label: { Label("Start Recording", systemImage: "record.circle") }
                        .buttonStyle(.borderedProminent)
                        .disabled(!controller.canStart)
                }
                Button { controller.addMarker() } label: { Label("Add Marker", systemImage: "bookmark") }
                    .disabled(controller.phase != .recording)
                if controller.phase == .recording {
                    Button { openWindow(id: "compact") } label: {
                        Label("Compact Recorder", systemImage: "rectangle.compress.vertical").labelStyle(.iconOnly)
                    }.help("Open Compact Recorder")
                }
                if controller.result != nil {
                    Button("Clear") { controller.clear() }
                }
                Spacer()
                if !controller.activeMarkers.isEmpty { Text(controller.activeMarkers.count == 1 ? "1 marker" : "\(controller.activeMarkers.count) markers").foregroundStyle(.secondary) }
            }
            if controller.restartRequired {
                Label("Restart VoxTap before recording again.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
        }
    }

    private var phaseIcon: String {
        switch controller.phase {
        case .idle: "circle"
        case .preparing, .finalizing: "ellipsis.circle"
        case .recording: "record.circle.fill"
        case .completed: "checkmark.circle"
        case .failed: "exclamationmark.circle"
        }
    }

    private func completion(_ result: SessionResult) -> some View {
        let manifest = result.manifest
        return GroupBox(manifest.outcomeLabel) {
            VStack(alignment: .leading, spacing: 8) {
                if let filename = controller.completionFiles.final?.lastPathComponent {
                    Text(filename).fontWeight(.medium).textSelection(.enabled)
                } else if result.audioURL != nil {
                    Text("Recording file unavailable").foregroundStyle(.secondary)
                }
                if result.audioURL != nil {
                    LabeledContent("Recorded duration", value: clockLabel(controller.completionFiles.duration ?? manifest.duration, fractional: true))
                    if let bytes = controller.completionFiles.bytes {
                        LabeledContent("File size", value: ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                    }
                    if let format = manifest.format { LabeledContent("Captured as", value: "CAF · \(format.summary)") }
                    // Lifecycle, container and capture integrity are separate facts; one never hides another.
                    LabeledContent("Recording", value: manifest.termination == .interrupted ? "Interrupted" : "Stopped normally")
                    LabeledContent("Recording file", value: manifest.containerFinalized
                        ? "Finalized · \(manifest.writer.framesWritten.formatted()) frames verified" : "Not verified")
                    LabeledContent("Capture integrity", value: manifest.errors.isEmpty && !manifest.capture.degraded
                        ? "No detected capture errors" : "Errors detected, listed below")
                }
                ForEach(Array((manifest.errors + manifest.warnings).enumerated()), id: \.offset) { _, message in
                    Text(message).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                }
                if let error = manifest.diagnosticsError {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                if manifest.status == .complete && !manifest.sampleContinuityObserved {
                    Text("Continuous timing could not be established for the full recording.")
                        .foregroundStyle(.secondary)
                }
                if manifest.errors.contains(where: { $0.localizedCaseInsensitiveContains("system audio") }) ||
                    (manifest.writer.framesWritten > 0 && manifest.writer.silentFrames == manifest.writer.framesWritten) {
                    Text("For permission issues, allow VoxTap under Privacy & Security → Screen & System Audio Recording, then reopen the app.")
                        .foregroundStyle(.secondary)
                        .font(.callout)
                    Button("Open System Settings") { controller.openSystemSettings() }
                }
                if let error = result.annotationsError {
                    Label("Session metadata could not be saved. \(error)", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                HStack {
                    if result.audioURL == nil {
                        Button("Done") { controller.clear() }
                    }
                    Button("Export Diagnostics…") { controller.exportDiagnostics() }
                }
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

}


struct RecorderTimer: View {
    let elapsed: MenuElapsed
    let active: Bool
    var completed: Double? = nil

    var body: some View {
        let value = clockLabel(active ? Double(elapsed.seconds) : completed ?? 0)
        Text(value)
            .font(.system(size: 34, weight: .medium, design: .monospaced))
            .accessibilityLabel("Recorded duration").accessibilityValue(value)
    }
}

private struct RecorderWaveform: View {
    let telemetry: RecorderTelemetry
    let busy: Bool
    let separated: Bool
    let markers: [SessionMarker]

    var body: some View {
        LiveWaveformPlot(snapshot: telemetry.visuals, separated: separated, markers: markers)
            .frame(height: 144)
            .background(Color(nsColor: .controlBackgroundColor))
            .clipShape(.rect(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.quaternary).allowsHitTesting(false))
            .overlay {
                if telemetry.visuals?.waveform.bins.isEmpty != false {
                    Text(busy ? "Waiting for waveform samples" : "Live waveform")
                        .font(.callout).foregroundStyle(.secondary).allowsHitTesting(false)
                }
            }
            .accessibilityLabel("Live audio waveform")
            .accessibilityHint("Shaded gaps indicate unavailable samples")
    }
}

struct RecorderHealth: View {
    let telemetry: RecorderTelemetry
    let started: Date?
    var compact = false

    var body: some View {
        if let status = telemetry.status {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(status.format.summary).lineLimit(1)
                    Spacer()
                    Text(ByteCountFormatter.string(fromByteCount: status.approximateBytes, countStyle: .file))
                }
                Label(status.capture.degraded ? "Capture error detected" : "No detected capture errors",
                      systemImage: status.capture.degraded ? "exclamationmark.triangle" : "checkmark.circle")
                    .foregroundStyle(status.capture.degraded ? Color.orange : Color.secondary)
                if !compact {
                    DisclosureGroup("Capture diagnostics") {
                        LabeledContent("Frames received", value: status.capture.framesReceived.formatted())
                        LabeledContent("Frames accepted", value: status.capture.framesAccepted.formatted())
                        LabeledContent("Frames written", value: status.writer.framesWritten.formatted())
                        LabeledContent("Frames dropped", value: status.capture.framesDropped.formatted())
                        LabeledContent("Timestamp gaps", value: status.capture.timestampDiscontinuities.formatted())
                        if let skipped = status.writer.waveformFramesSkipped {
                            LabeledContent("Waveform frames skipped", value: skipped.formatted())
                        }
                        if let started, abs(Date().timeIntervalSince(started) - status.duration) > 1 {
                            LabeledContent("Wall-clock elapsed", value: clockLabel(Date().timeIntervalSince(started)))
                        }
                        if let warning = status.formatWarning { Text(warning).foregroundStyle(.orange) }
                    }.font(.callout)
                }
            }.font(.caption.monospacedDigit())
        }
    }
}

extension URL {
    var displayLocation: String {
        pathComponents.filter { $0 != "/" }.suffix(2).joined(separator: " / ").nonEmpty ?? path
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}


/// The recorder's delivery-format choice. Capture always uses the native PCM CAF pipeline first.
private struct RecorderOutputFormat: View {
    @Bindable var controller: AppController

    var body: some View {
        let format = controller.recordingDeliveryFormat
        let negotiated = controller.recordingFormat
        let rate = negotiated?.sampleRate ?? 48_000
        let channels = negotiated?.channelCount ?? 2
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Output format").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Spacer()
                    Picker("Output format", selection: Binding(get: { controller.recordingDeliveryFormat },
                                                               set: { controller.preferences.deliveryFormat = $0 })) {
                        ForEach(AudioOutputFormat.available) { Text($0.title).tag($0) }
                    }
                    .labelsHidden().fixedSize()
                    .disabled(controller.phase.isBusy)
                    .accessibilityLabel("Output format")
                }
                Text("\(AudioReader.rateLabel(rate)) · \(channels == 2 ? "Stereo" : "\(channels) channels") · \(format.compression)"
                     + (negotiated == nil ? " · provisional until capture starts" : ""))
                    .font(.callout)
                Text(captureLine(negotiated)).font(.caption).foregroundStyle(.secondary)
                Text(deliveryLine(format, rate: rate, channels: channels)).font(.caption).foregroundStyle(.secondary)
                if format != .caf && controller.recordingConverts {
                    Toggle("Delete original after successful conversion", isOn: Binding(get: {
                        controller.deletesOriginalForRecording
                    }, set: { controller.deleteOriginalOverride = $0 }))
                    .controlSize(.small).disabled(controller.phase.isBusy)
                    Text("For this recording only. The CAF moves to Trash after verification and metadata commit.")
                        .font(.caption).foregroundStyle(.secondary)
                    if format.integerBits != nil && controller.deletesOriginalForRecording {
                        Text("Integer delivery may quantize Float32 samples. Keep CAF for exact native PCM.")
                            .font(.caption).foregroundStyle(.orange)
                    }
                }
            }
            .padding(4)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func captureLine(_ negotiated: FormatDetails?) -> String {
        let native = ByteCountFormatter.string(fromByteCount: Int64(controller.recordingBytesPerSecond * 3_600), countStyle: .file)
        let representation = negotiated?.sampleRepresentation ?? "Float32 assumed"
        return "Native PCM captured first (CAF \(representation), \(native)/hr)"
    }

    private func deliveryLine(_ format: AudioOutputFormat, rate: Double, channels: Int) -> String {
        guard format != .caf else { return "No conversion needed · Native CAF is the delivered file" }
        let size: String
        if format.isCompressed {
            size = "Estimated delivery storage: variable"
        } else {
            let perHour = rate * Double(channels) * Double((format.integerBits ?? 32) / 8) * 3_600
            size = "Delivery storage: \(ByteCountFormatter.string(fromByteCount: Int64(perHour), countStyle: .file))/hr"
                + (format.integerBits == nil ? " if Float32" : "")
        }
        let conversion = controller.recordingConverts ? "Converted after recording" : "Automatic conversion is off"
        let original = !controller.deletesOriginalForRecording ? "Original CAF kept" : "Original CAF moved to Trash after verified delivery"
        return "\(conversion) · \(size) · \(original)"
    }
}

/// Compact post-recording review: waveform, playback, trimming and conversion without visiting the library.
struct CompletionReview: View {
    @Bindable var controller: AppController
    let result: SessionResult
    let review: () -> Void
    @State private var waveform: WaveformData?
    @State private var trimSubject: ProcessingSubject?
    @State private var convertSubject: ProcessingSubject?

    private var playback: PlaybackController { controller.playback }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            WaveformView(data: waveform, playhead: waveform.map { UInt64(max(0, (playback.position * $0.rate).rounded())) },
                         markers: [], seek: { frame in if let rate = waveform?.rate { playback.seek(Double(frame) / rate) } })
                .frame(height: 74)
                .overlay { if waveform == nil && files.source != nil { ProgressView().controlSize(.small) } }
            HStack {
                Button { playback.toggle() } label: {
                    Label(playback.playing ? "Pause" : "Play", systemImage: playback.playing ? "pause.fill" : "play.fill")
                }.disabled(files.source == nil)
                Button { open(trim: true) } label: { Label("Trim…", systemImage: "scissors") }
                    .disabled(files.source == nil || controller.deliveryState?.isFinished == false)
                Button { open(trim: false) } label: { Label("Convert…", systemImage: "arrow.triangle.2.circlepath") }
                    .disabled(files.source == nil || controller.deliveryState?.isFinished == false)
                if files.final != nil {
                    Button("Reveal in Finder") {
                        let updated = AppController.completionFiles(for: result)
                        if let url = updated.final { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    }
                }
                Button("Review in Library", action: review)
                Spacer()
                Button("Done") { playback.close(); controller.clear() }
            }
            .controlSize(.small)
            .disabled(controller.phase.isBusy || controller.fileWorkBusy)
            if let error = playback.error { Text(error).font(.callout).foregroundStyle(.secondary) }
            if let state = controller.deliveryState {
                HStack(alignment: .top) {
                    ProcessingStateRow(state: state, format: controller.processing.jobs.first { $0.id == controller.deliveryJob }?.request.format
                        ?? controller.preferences.deliveryFormat)
                    Spacer()
                    if let id = controller.deliveryJob, !state.isFinished {
                        Button("Cancel Conversion") { controller.processing.cancel(id) }.controlSize(.small)
                    }
                }
                .font(.callout)
            }
        }
        .task(id: files.source) {
            waveform = nil
            let source = files.source
            playback.load(recording: source, duration: files.duration)
            guard let source else { return }
            let session = result.manifest.id
            let loaded = try? await reviewWork {
                try source.check()
                let waveform = try WaveformAnalyzer.load(source.url, sessionID: session)
                try source.check()
                return waveform
            }
            if !Task.isCancelled { waveform = loaded }
        }
        .sheet(item: $trimSubject) { subject in
            TrimEditor(subject: subject, controller: controller) { id in
                trimSubject = nil
                if let id { controller.libraryRequest = id; review() }
            }
        }
        .sheet(item: $convertSubject) { subject in
            ConvertSheet(subject: subject, controller: controller) { id in
                convertSubject = nil
                if let id { controller.libraryRequest = id; review() }
            }
        }
    }

    private var files: AppController.CompletionFiles {
        controller.result?.manifest.id == result.manifest.id
            ? controller.completionFiles : AppController.completionFiles(for: result)
    }

    private func open(trim: Bool) {
        playback.pause()
        guard let subject = ProcessingSubject(result: result, directory: result.audioURL?.deletingLastPathComponent() ?? controller.directory) else {
            controller.refreshCompletionFiles()
            return
        }
        if trim { trimSubject = subject } else { convertSubject = subject }
    }
}
