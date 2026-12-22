import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct RecordingInspector: View {
    let entry: LibraryRecording
    @Bindable var controller: AppController
    let playback: PlaybackController
    let save: (SessionMetadata) -> Void
    let rename: () -> Void
    var trim: () -> Void = {}
    var convert: () -> Void = {}
    var showDiagnostics = false
    @State private var diagnosticsExpanded = false

    @State private var waveform: WaveformData?
    @State private var waveformError: String?
    @State private var region: Range<UInt64>?
    @State private var editingMarker: SessionMarker?
    @State private var markerLabel = ""
    @State private var markerNotes = ""
    @State private var tagInput = ""
    @State private var viewport: WaveformViewport?
    @State private var detail: WaveformData?
    @State private var selectedMarker: UUID?
    @State private var loadedFile: RecordingFile?
    @State private var playbackDrag = false
    @State private var sliderValue = 0.0
    @State private var showExport = false
    @State private var exportChoice = ExportFormat.wav
    @State private var exportRange = false
    @State private var exportJob: Task<Void, Never>?
    @State private var exportProgress: Double?
    @State private var exported: URL?
    @State private var failure: String?

    private var metadataKey: MetadataAutosave.Key { .init(directory: controller.directory, recording: entry.id) }
    private var editable: SessionMetadata { controller.metadata.value(for: metadataKey) ?? entry.editable() }
    private var markers: [SessionMarker] { editable.markers }
    private var displayedWaveform: WaveformData? {
        guard let overview = waveform, let visible = viewport?.visible else { return waveform }
        if let detail, detail.timeline == visible { return detail }
        return WaveformData(bins: overview.bins, timeline: visible, rate: overview.rate, channels: overview.channels,
                            sampleBytes: overview.sampleBytes)
    }
    private var rate: Double { waveform?.rate ?? entry.capture?.format?.sampleRate ?? 0 }
    private var frameCount: UInt64 { waveform?.timeline.upperBound ?? entry.capture?.fileVerification?.storedFrames ?? 0 }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 17) {
                heading
                if entry.audio != nil {
                    PlaybackReadout { review }
                    exportStatus
                }
                provenance
                versions
                annotations
                markerList
                diagnostics
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: LoadKey(file: entry.recordingFile, visible: controller.windowVisible)) {
            if loadedFile != entry.recordingFile {
                loadedFile = entry.recordingFile
                waveform = nil
                waveformError = nil
                viewport = nil
                detail = nil
                region = nil
            }
            guard controller.windowVisible else { return }
            let file = entry.recordingFile
            playback.load(recording: file, duration: waveform.map { Double($0.timeline.upperBound) / $0.rate } ?? entry.duration)
            configurePlayback()
            guard let file, waveform == nil else { return }
            let session = entry.sessionID
            do {
                let result = try await reviewWork {
                    try file.check()
                    let waveform = try WaveformAnalyzer.load(file.url, sessionID: session)
                    try file.check()
                    return waveform
                }
                guard !Task.isCancelled else { return }
                waveform = result
                viewport = WaveformViewport(total: result.timeline.upperBound)
                playback.load(recording: file, duration: Double(result.timeline.upperBound) / result.rate)
            } catch is CancellationError {
            } catch {
                waveformError = error.localizedDescription
            }
        }
        .task(id: DetailKey(file: entry.recordingFile, visible: controller.windowVisible, frames: viewport?.visible)) {
            guard controller.windowVisible, let visible = viewport?.visible, let file = entry.recordingFile,
                  visible != waveform?.timeline, detail?.timeline != visible else { return }
            do {
                try await Task.sleep(for: .milliseconds(90))
                let refined = try await reviewWork {
                    try file.check()
                    let waveform = try WaveformAnalyzer.detail(file.url, range: visible)
                    try file.check()
                    return waveform
                }
                guard !Task.isCancelled else { return }
                detail = refined
            } catch is CancellationError {
            } catch {
                waveformError = error.localizedDescription
            }
        }
        .onChange(of: controller.preferences.playbackSpeed) { _, _ in configurePlayback() }
        .onChange(of: controller.preferences.playbackVolume) { _, _ in configurePlayback() }
        .onDisappear {
            controller.metadata.flush(metadataKey)
            playback.close()
            exportJob?.cancel()
        }
        .sheet(item: $editingMarker) { marker in
            Form {
                TextField("Label", text: $markerLabel)
                TextField("Notes", text: $markerNotes, axis: .vertical).lineLimit(3...6)
                HStack {
                    Spacer()
                    Button("Cancel") { editingMarker = nil }.keyboardShortcut(.cancelAction)
                    Button("Save") {
                        var item = editable
                        if let index = item.markers.firstIndex(where: { $0.id == marker.id }) {
                            let label = markerLabel.trimmingCharacters(in: .whitespacesAndNewlines)
                            item.markers[index].label = label.isEmpty ? marker.label : label
                            item.markers[index].notes = markerNotes
                            save(item)
                        }
                        editingMarker = nil
                    }.keyboardShortcut(.defaultAction)
                }
            }.padding(20).frame(width: 400)
        }
        .sheet(isPresented: $showExport) { exportOptions }
        .alert("Recording Review", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {} message: {
            Text(failure ?? "")
        }
    }

    private struct LoadKey: Hashable {
        let file: RecordingFile?
        let visible: Bool
    }

    private struct DetailKey: Hashable {
        let file: RecordingFile?
        let visible: Bool
        let frames: Range<UInt64>?
    }

    private struct PlaybackReadout<Content: View>: View {
        @ViewBuilder let content: () -> Content
        var body: some View { content() }
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(entry.title).font(.title2.bold()).textSelection(.enabled)
                Spacer()
                Button {
                    var item = editable; item.favorite.toggle(); save(item)
                } label: {
                    Label(editable.favorite ? "Remove Favorite" : "Favorite",
                          systemImage: editable.favorite ? "star.fill" : "star")
                        .labelStyle(.iconOnly)
                }
                .disabled(controller.fileWorkBusy)
                Button("Rename…", action: rename).disabled(controller.fileWorkBusy)
            }
            if entry.audio != nil {
                HStack {
                    Button { playback.pause(); trim() } label: { Label("Trim…", systemImage: "scissors") }
                    Button { playback.pause(); convert() } label: { Label("Convert Format…", systemImage: "arrow.triangle.2.circlepath") }
                }
                .controlSize(.small)
                .disabled(controller.fileWorkBusy || controller.phase.isBusy)
            }
            HStack {
                Label(entry.status.rawValue, systemImage: entry.status.icon)
                    .foregroundStyle(entry.status == .complete ? Color.secondary : Color.orange)
                if let format = entry.formatLabel { Text(format).foregroundStyle(.secondary) }
                if !entry.source.isEmpty { Text(entry.source).foregroundStyle(.secondary) }
                if entry.date != .distantPast { Text(entry.date, format: .dateTime.month(.abbreviated).day().year()) }
            }.font(.callout)
            if let audio = entry.audio {
                Text(audio.lastPathComponent).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            }
            if let warning = entry.metadataWarning {
                Text(warning).font(.callout).foregroundStyle(.orange)
            }
        }
    }

    private var review: some View {
        VStack(alignment: .leading, spacing: 9) {
            waveformToolbar
            WaveformView(data: displayedWaveform, separated: controller.preferences.separateStereo,
                         playhead: rate > 0 ? playbackFrame : nil, markers: markers, selection: region,
                         selectedMarker: selectedMarker,
                         seek: { frame in
                             if rate > 0 { playback.seek(Double(frame) / rate) }
                             selectedMarker = nil
                         }, select: { region = $0 }, pan: { viewport?.pan(direction: $0) },
                         chooseMarker: { jump(to: $0, center: false) })
                .frame(height: 142)
                .overlay {
                    if waveform == nil {
                        if let waveformError {
                            Text(waveformError).foregroundStyle(.secondary).font(.callout).padding()
                        } else { ProgressView().controlSize(.small) }
                    }
                }
                .focusable()
                .onKeyPress(.space) {
                    guard !controller.phase.isBusy else { return .ignored }
                    playback.toggle()
                    return .handled
                }
            Slider(value: Binding(get: { playbackDrag ? sliderValue : playback.position }, set: { value in
                sliderValue = value
                if !playbackDrag { playback.seek(value) }
            }), in: 0...max(0.001, playback.duration), onEditingChanged: { editing in
                if editing { sliderValue = playback.position }
                playbackDrag = editing
                if !editing { playback.seek(sliderValue) }
            })
            .accessibilityLabel("Playback position")
            HStack(spacing: 9) {
                Button { playback.seek(playback.position - 5) } label: {
                    Label("Back 5 seconds", systemImage: "gobackward.5").labelStyle(.iconOnly)
                }
                Button { playback.toggle() } label: {
                    Label(playback.loading ? "Cancel Loading" : (playback.playing ? "Pause" : "Play"),
                          systemImage: playback.loading ? "xmark" : (playback.playing ? "pause.fill" : "play.fill"))
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.borderedProminent)
                Button { playback.seek(playback.position + 5) } label: {
                    Label("Forward 5 seconds", systemImage: "goforward.5").labelStyle(.iconOnly)
                }
                Text("\(clockLabel(playback.position)) / \(clockLabel(playback.duration))")
                    .font(.caption.monospacedDigit()).lineLimit(1)
                Spacer()
                Menu("\(controller.preferences.playbackSpeed.formatted())×") {
                    ForEach([0.75, 1, 1.25, 1.5, 2], id: \.self) { speed in
                        Button("\(speed.formatted())×") { controller.preferences.playbackSpeed = speed }
                    }
                }.fixedSize().accessibilityLabel("Playback speed")
            }
            HStack {
                Slider(value: $controller.preferences.playbackVolume, in: 0...1) {
                    Label("Volume", systemImage: "speaker.wave.2")
                }.frame(maxWidth: 190)
                Spacer()
                Button("Export Audio…") {
                    exportChoice = ExportFormat(rawValue: controller.preferences.exportFormat) ?? .wav
                    exportRange = region != nil
                    showExport = true
                }.disabled(controller.fileWorkBusy || waveform == nil)
            }
            if let region, rate > 0 {
                let start = Double(region.lowerBound) / rate, end = Double(region.upperBound) / rate
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(clockLabel(start, fractional: true)) – \(clockLabel(end, fractional: true))")
                        Text((end - start).formatted(.number.precision(.fractionLength(2))) + " s selected")
                            .foregroundStyle(.secondary)
                    }.font(.caption.monospacedDigit())
                    Spacer()
                    Button("Play Selection") { playback.play(range: start..<end) }
                        .help("Preview is timed. Export uses the selected audio frames.")
                    Button("Clear") { self.region = nil }
                }.controlSize(.small)
            }
            if let error = playback.error { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
        }
        .disabled(controller.phase.isBusy)
    }

    private var playbackFrame: UInt64 {
        let frame = (playback.position * rate).rounded()
        return frame.isFinite && frame > 0 ? UInt64(min(Double(frameCount), frame)) : 0
    }

    private var waveformToolbar: some View {
        HStack(spacing: 8) {
            Button { moveMarker(forward: false) } label: { Label("Previous Marker", systemImage: "backward.end") }
                .disabled(adjacentMarker(forward: false) == nil)
            Button { moveMarker(forward: true) } label: { Label("Next Marker", systemImage: "forward.end") }
                .disabled(adjacentMarker(forward: true) == nil)
            Spacer()
            Button { viewport?.zoom(inward: false, around: zoomAnchor, minimumSpan: 1) } label: {
                Label("Zoom Out", systemImage: "minus.magnifyingglass")
            }.disabled(viewport?.visible == waveform?.timeline)
            Button { viewport?.zoom(inward: true, around: zoomAnchor, minimumSpan: UInt64(max(1, rate / 4))) } label: {
                Label("Zoom In", systemImage: "plus.magnifyingglass")
            }.disabled(frameCount < 2)
            Menu {
                Button("Fit Recording") { viewport = WaveformViewport(total: frameCount) }
                Button("Fit Selection") { if let region { viewport?.fit(region) } }.disabled(region == nil)
                Button("Scroll Left") { viewport?.pan(direction: -1) }
                Button("Scroll Right") { viewport?.pan(direction: 1) }
            } label: { Label("Waveform View", systemImage: "ellipsis.circle") }
                .menuStyle(.borderlessButton).fixedSize()
        }
        .labelStyle(.iconOnly).controlSize(.small)
    }

    private var zoomAnchor: UInt64 {
        guard let visible = viewport?.visible else { return playbackFrame }
        return visible.contains(playbackFrame) ? playbackFrame : visible.lowerBound + (visible.upperBound - visible.lowerBound) / 2
    }

    private func adjacentMarker(forward: Bool) -> SessionMarker? {
        let frame = playbackFrame
        return SessionMarkers.adjacent(to: frame, markers: markers, frameCount: frameCount, forward: forward)
    }

    private func moveMarker(forward: Bool) {
        if let marker = adjacentMarker(forward: forward) { jump(to: marker) }
    }

    private func jump(to marker: SessionMarker, center: Bool = true) {
        guard rate > 0, marker.framePosition < frameCount else { return }
        playback.seek(Double(marker.framePosition) / rate)
        selectedMarker = marker.id
        if center, viewport?.visible.contains(marker.framePosition) == false { viewport?.center(at: marker.framePosition) }
    }

    private var annotations: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Notes").font(.headline)
                Spacer()
                switch controller.metadata.state(for: metadataKey) {
                case .savedWithMarkerConflict:
                    Text("Marker changes were discarded because the recording timeline changed.").foregroundStyle(.orange)
                case .saving: Text("Saving…").foregroundStyle(.secondary)
                case .saved: Text("Saved").foregroundStyle(.secondary)
                case .failed(let reason):
                    Button("Save failed · Retry") { controller.metadata.flush(metadataKey) }.help(reason)
                case nil: EmptyView()
                }
            }.font(.caption)
            TextEditor(text: Binding(get: { editable.notes }, set: { notes in
                var item = editable
                item.notes = notes
                save(item)
            })).font(.body).frame(minHeight: 65, maxHeight: 120)
                .padding(4).overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.quaternary))
                .accessibilityLabel("Session notes")
            if !editable.tags.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 95), alignment: .leading)], alignment: .leading) {
                    ForEach(Array(editable.tags.enumerated()), id: \.offset) { index, tag in
                        Button {
                            var item = editable
                            item.tags.remove(at: index)
                            save(item)
                        } label: {
                            Label(tag, systemImage: "xmark.circle").lineLimit(1)
                        }.accessibilityLabel("Remove tag \(tag)").controlSize(.small)
                    }
                }
            }
            HStack {
                TextField("Add tag", text: $tagInput).onSubmit(addTag)
                Button("Add", action: addTag).disabled(tagInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.disabled(controller.fileWorkBusy)
    }

    private func addTag() {
        var item = editable
        if item.addTag(tagInput) { save(item) }
        tagInput = ""
    }

    private var markerList: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Markers").font(.headline)
                Spacer()
                Button("Add Marker") {
                    guard rate > 0, frameCount > 0 else { return }
                    var item = editable
                    item.addMarker(frame: min(frameCount - 1, UInt64((playback.position * rate).rounded())))
                    save(item)
                }.disabled(controller.fileWorkBusy || frameCount == 0 || rate <= 0)
            }
            ForEach(markers) { marker in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Button { jump(to: marker) } label: {
                            Text(rate > 0 ? clockLabel(Double(marker.framePosition) / rate, fractional: true) : "Frame \(marker.framePosition)")
                                .font(.caption.monospacedDigit())
                        }
                        .buttonStyle(.borderless)
                        .disabled(rate <= 0 || marker.framePosition >= frameCount)
                        Text(marker.label).lineLimit(1).fontWeight(selectedMarker == marker.id ? .semibold : .regular)
                        if marker.estimated { Text("Estimated").font(.caption2).foregroundStyle(.secondary) }
                        if frameCount > 0, marker.framePosition >= frameCount {
                            Text("Outside audio").font(.caption2).foregroundStyle(.orange)
                        }
                        Spacer()
                        Menu {
                            Button("Edit Marker…") {
                                markerLabel = marker.label
                                markerNotes = marker.notes
                                editingMarker = marker
                            }
                            Button("Delete Marker", role: .destructive) {
                                var item = editable
                                item.markers.removeAll { $0.id == marker.id }
                                save(item)
                            }
                        } label: { Image(systemName: "ellipsis.circle") }
                        .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("Actions for \(marker.label)")
                        .disabled(controller.fileWorkBusy)
                    }
                    if !marker.notes.isEmpty { Text(marker.notes).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
                }
            }
            if !markers.isEmpty {
                Button("Export Markers…") { exportMarkers() }.disabled(controller.fileWorkBusy)
            }
        }
    }

    @ViewBuilder private var provenance: some View {
        if let derivation = entry.derivation {
            GroupBox {
                VStack(alignment: .leading, spacing: 5) {
                    Label("\(derivation.operation.label) from “\(derivation.sourceTitle)”", systemImage: "scissors").fontWeight(.medium)
                    let rate = derivation.sourceSampleRate
                    LabeledContent("Source range", value: "\(TrimRange.timestamp(derivation.sourceFrameRange.lowerBound, rate: rate)) – \(TrimRange.timestamp(derivation.sourceFrameRange.upperBound, rate: rate))")
                    LabeledContent("Source frames", value: "\(derivation.sourceFrameRange.lowerBound.formatted()) ..< \(derivation.sourceFrameRange.upperBound.formatted()) of \(derivation.sourceFrameCount.formatted())")
                    LabeledContent("Source capture integrity", value: derivation.sourceCaptureStatus)
                    LabeledContent("Processing integrity", value: derivation.processingComplete && derivation.verification.level == "full"
                                   ? "Verified · \(derivation.outputFrameCount.formatted()) frames decoded and compared" : "Not verified")
                    LabeledContent("Samples", value: derivation.policy.label)
                    if derivation.counters.saturatedSamples > 0 || derivation.counters.nonfiniteSamples > 0 {
                        Text("\(derivation.counters.saturatedSamples.formatted()) saturated and \(derivation.counters.nonfiniteSamples.formatted()) nonfinite samples during conversion.")
                            .foregroundStyle(.orange)
                    }
                    ForEach(Array(derivation.sourceCaptureNotes.enumerated()), id: \.offset) { _, note in
                        Text(note).foregroundStyle(.secondary)
                    }
                    if let archive = entry.metadata?.originalArchive {
                        Text(archive == "Trash" ? "The original was moved to the Trash." : "The original is preserved in “\(archive)”.")
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.caption)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    @ViewBuilder private var versions: some View {
        if !entry.renditions.isEmpty || entry.retainedOriginal != nil || (entry.metadata?.originalArchive == "Trash" && entry.derivation == nil) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Versions").font(.headline)
                if let audio = entry.audio {
                    let primaryIsDelivery = entry.renditions.contains { $0.url == audio }
                    versionRow(role: primaryIsDelivery ? "Delivery" : entry.derivation == nil ? "Original" : "Recording", label: entry.formatLabel ?? audio.pathExtension.uppercased(),
                               detail: entry.metadata?.originalArchive == "Trash" ? "Native original moved to the Trash" : nil, url: audio)
                }
                if let original = entry.retainedOriginal {
                    versionRow(role: "Original", label: "Native CAF", detail: "Retained after interrupted or unsuccessful cleanup", url: original)
                }
                ForEach(entry.renditions.filter { $0.url == nil || $0.url != entry.audio }) { item in
                    let rendition = item.rendition
                    let detail = (item.url == nil ? "File missing · " : "") + (rendition.policy.isExact ? "Exact samples" : "Quantized")
                        + " · verified" + (rendition.counters.saturatedSamples > 0 ? " · \(rendition.counters.saturatedSamples.formatted()) saturated" : "")
                    versionRow(role: rendition.role.rawValue, label: "\(rendition.format.shortLabel) · \(AudioReader.rateLabel(rendition.sampleRate))",
                               detail: detail, url: item.url)
                }
            }
        }
    }

    private func versionRow(role: String, label: String, detail: String?, url: URL?) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(role).fontWeight(.medium).frame(width: 78, alignment: .leading)
            VStack(alignment: .leading, spacing: 1) {
                Text(label)
                if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer()
            if let url {
                Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: {
                    Label("Reveal \(role) in Finder", systemImage: "magnifyingglass").labelStyle(.iconOnly)
                }.buttonStyle(.borderless)
            }
        }
        .font(.callout)
    }

    private var diagnostics: some View {
        DisclosureGroup("Files and Diagnostics", isExpanded: Binding(get: { diagnosticsExpanded || showDiagnostics },
                                                                     set: { diagnosticsExpanded = $0 })) {
            VStack(alignment: .leading, spacing: 8) {
                if let report = entry.capture {
                    if let frames = report.fileVerification?.storedFrames { LabeledContent("Verified stored frames", value: frames.formatted()) }
                    LabeledContent("Timing evidence", value: report.sampleContinuityObserved == true ? "Observed" : "Limited or unavailable")
                    if let format = report.format {
                        LabeledContent("Capture format", value: "\(format.sampleRate.formatted()) Hz · \(format.channelCount) ch")
                    }
                    ForEach(Array(((report.errors ?? []) + (report.warnings ?? [])).enumerated()), id: \.offset) { _, message in
                        Text(message).font(.caption).textSelection(.enabled)
                    }
                }
                if let audio = entry.audio {
                    LabeledContent("Size", value: ByteCountFormatter.string(fromByteCount: entry.bytes, countStyle: .file))
                    ViewThatFits {
                        HStack { fileActions(audio) }
                        VStack(alignment: .leading) { fileActions(audio) }
                    }
                }
                if let url = entry.diagnostics {
                    Button("Export Capture Diagnostics…") { exportJSON(url: url) }
                }
            }
            .padding(.top, 7)
        }
    }

    @ViewBuilder
    private func fileActions(_ audio: URL) -> some View {
        Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([audio]) }
            .keyboardShortcut("f", modifiers: [.command, .shift])
        Button("Copy Path") { copy(audio.path) }
        Button("Open in Default App") { NSWorkspace.shared.open(audio) }
    }

    private var exportOptions: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("Export Audio").font(.headline)
            Picker("Format", selection: $exportChoice) {
                ForEach(ExportFormat.available) { Text($0.title).tag($0) }
            }
            Text(exportChoice.detail).font(.callout).foregroundStyle(.secondary)
            if region != nil { Toggle("Export selected range only", isOn: $exportRange) }
            if let estimate = estimateBytes {
                let name = exportChoice.isCompressed ? "PCM before compression" : "Estimated size"
                LabeledContent(name, value: ByteCountFormatter.string(fromByteCount: Int64(clamping: estimate), countStyle: .file))
            }
            HStack {
                Spacer()
                Button("Cancel") { showExport = false }.keyboardShortcut(.cancelAction)
                Button("Choose Destination…") {
                    showExport = false
                    selectExportDestination()
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 420)
    }

    private var estimateBytes: UInt64? {
        guard let waveform else { return nil }
        let frames = exportRange ? (region?.upperBound ?? 0) - (region?.lowerBound ?? 0) : frameCount
        let width = exportChoice.integerBits.map { $0 / 8 } ??
            (waveform.sampleBytes ?? Int(entry.capture?.format?.bitsPerChannel ?? 32) / 8)
        let (size, overflow) = frames.multipliedReportingOverflow(by: UInt64(waveform.channels * width))
        return overflow ? nil : size
    }

    @ViewBuilder private var exportStatus: some View {
        if let progress = exportProgress {
            HStack {
                ProgressView("Exporting", value: progress)
                Button("Cancel Export") { exportJob?.cancel() }
            }
        } else if let exported {
            HStack {
                Label("Export complete", systemImage: "checkmark.circle")
                Spacer()
                Button("Reveal Export") { NSWorkspace.shared.activateFileViewerSelecting([exported]) }
            }.font(.callout)
        }
    }

    private func selectExportDestination() {
        guard !controller.fileWorkBusy, let input = entry.recordingFile else { return }
        let choice = exportChoice
        let frames = exportRange ? region : nil
        let panel = NSSavePanel()
        panel.nameFieldStringValue = SessionNaming.fit(SessionNaming.sanitize(entry.title), suffix: ".\(choice.suffix)")
        if let type = UTType(filenameExtension: choice.suffix) { panel.allowedContentTypes = [type] }
        panel.begin { response in
            guard response == .OK, let output = panel.url, !controller.fileWorkBusy, !controller.phase.isBusy else { return }
            controller.fileWorkBusy = true
            exportProgress = 0
            exported = nil
            exportJob = Task {
                defer { controller.fileWorkBusy = false; exportProgress = nil; exportJob = nil }
                let stream = AsyncStream<Double>.makeStream(bufferingPolicy: .bufferingNewest(1))
                let observer = Task { for await value in stream.stream { exportProgress = value } }
                defer { stream.continuation.finish(); observer.cancel() }
                do {
                    _ = try await reviewWork {
                        try AudioExporter.export(input.url, to: output, format: choice, range: frames,
                                                 sourceIdentity: input.identity) { stream.continuation.yield($0) }
                    }
                    exported = output
                } catch is CancellationError {
                } catch {
                    failure = error.localizedDescription
                }
            }
        }
    }

    private func exportJSON(url: URL) {
        saveDocument(name: url.lastPathComponent) { output in
            let staging = output.deletingLastPathComponent().appendingPathComponent(".voxtap-\(UUID()).json")
            try Data(contentsOf: url).write(to: staging, options: .withoutOverwriting)
            defer { try? FileManager.default.removeItem(at: staging) }
            try moveRecordingExclusively(from: staging, to: output)
        }
    }

    private func exportMarkers() {
        let values = markers
        saveDocument(name: SessionNaming.fit(SessionNaming.sanitize(entry.title), suffix: " — Markers.json")) { output in
            let staging = output.deletingLastPathComponent().appendingPathComponent(".voxtap-\(UUID()).json")
            try SessionFiles.write(values, to: staging)
            defer { try? FileManager.default.removeItem(at: staging) }
            try moveRecordingExclusively(from: staging, to: output)
        }
    }

    private func saveDocument(name: String, operation: @escaping @Sendable (URL) throws -> Void) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        panel.allowedContentTypes = [.json]
        panel.begin { response in
            guard response == .OK, let output = panel.url else { return }
            Task { do { try await reviewWork { try operation(output) } } catch { failure = error.localizedDescription } }
        }
    }

    private func configurePlayback() {
        playback.configure(speed: controller.preferences.playbackSpeed, volume: controller.preferences.playbackVolume)
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
