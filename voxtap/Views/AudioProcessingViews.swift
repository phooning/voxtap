import AppKit
import SwiftUI

/// A recording that can be trimmed or converted, from the recorder's completion or the library.
struct ProcessingSubject: Identifiable, Sendable {
    let id: String
    let file: RecordingFile
    var url: URL { file.url }
    let metadata: SessionMetadata
    let captureStatus: String
    let captureNotes: [String]
    let directory: URL
    let inLibrary: Bool
    let duration: Double?

    var title: String { metadata.titleForDisplay }
    var stem: String { SessionNaming.sanitize(title) }

    @MainActor
    init?(entry: LibraryRecording, controller: AppController) {
        guard let file = entry.recordingFile?.available else { return nil }
        id = entry.id
        self.file = file
        let item = controller.metadata.value(for: .init(directory: controller.directory, recording: entry.id)) ?? entry.processingMetadata()
        guard item.audioIdentity == nil || item.audioIdentity == file.identity else { return nil }
        var source = item
        source.audioIdentity = file.identity
        source.audioFilename = file.url.lastPathComponent
        metadata = source
        captureStatus = entry.captureStatusLabel
        var notes = entry.derivation?.sourceCaptureNotes ?? ((entry.capture?.errors ?? []) + (entry.capture?.warnings ?? []))
        if entry.derivation == nil, entry.capture != nil, entry.capture?.sampleContinuityObserved != true {
            notes.append("Continuous capture timing was not observed for the whole source recording.")
        }
        captureNotes = notes
        directory = controller.directory
        inLibrary = file.url.deletingLastPathComponent().resolvingSymlinksInPath() == controller.directory.resolvingSymlinksInPath()
            && entry.sessionID != nil
        duration = entry.duration
    }

    init?(result: SessionResult, directory: URL) {
        let manifest = result.manifest
        id = manifest.id.uuidString
        let stored = result.storedMetadata(in: directory)
        guard let file = result.canonicalFile(in: directory, metadata: stored) else { return nil }
        self.file = file
        var item = stored
            ?? SessionMetadata(sessionID: manifest.id, title: "", source: manifest.target.name, date: manifest.startedAt ?? manifest.attemptedAt)
        item.audioFilename = file.url.lastPathComponent
        item.audioIdentity = file.identity
        metadata = item
        captureStatus = manifest.outcomeLabel
        var notes = manifest.errors + manifest.warnings
        if !manifest.sampleContinuityObserved { notes.append("Continuous capture timing was not observed for the whole source recording.") }
        captureNotes = notes
        self.directory = directory
        inLibrary = file.url.deletingLastPathComponent().resolvingSymlinksInPath() == directory.resolvingSymlinksInPath()
        if let derivation = item.derivation, derivation.sourceSampleRate > 0 {
            duration = Double(derivation.outputFrameCount) / derivation.sourceSampleRate
        } else { duration = manifest.duration }
    }

    /// The format that keeps a source's representation, for trim-only saves.
    static func matchingFormat(url: URL, bits: Int?) -> AudioOutputFormat {
        switch url.pathExtension.lowercased() {
        case "wav": .wav
        case "flac": bits == 16 ? .flac16 : .flac24
        case "m4a": .alac
        default: .caf
        }
    }
}

// MARK: - Trim

struct TrimEditor: View {
    let subject: ProcessingSubject
    @Bindable var controller: AppController
    var initialRange: Range<UInt64>? = nil
    let finished: (UUID?) -> Void

    @State private var overview: WaveformData?
    @State private var detail: WaveformData?
    @State private var viewport: WaveformViewport?
    @State private var trim = TrimRange(total: 0)
    @State private var loadError: String?
    @State private var startText = ""
    @State private var endText = ""
    @State private var name = ""
    @State private var format = AudioOutputFormat.caf
    @State private var replace = false
    @State private var trashOriginal = true
    @State private var resolvedName = ""
    @State private var working: Task<Void, Never>?
    @State private var progress: Double?
    @State private var failure: String?
    @State private var source: ConvertSheet.ReaderInfo?
    @FocusState private var focused: Field?

    private enum Field: Hashable { case start, end, name }
    private struct OutputName: Equatable { let name: String, format: AudioOutputFormat, replace: Bool }

    private var rate: Double { overview?.rate ?? 0 }
    private var playback: PlaybackController { controller.playback }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            toolbar
            WaveformView(data: displayed, separated: controller.preferences.separateStereo,
                         playhead: rate > 0 ? playheadFrame : nil, markers: subject.metadata.markers,
                         seek: { frame in if rate > 0 { playback.seek(Double(frame) / rate) } },
                         pan: { viewport?.pan(direction: $0) },
                         trim: overview == nil ? nil : trim.retained,
                         adjustTrim: { edge, frame in
                             if edge == .start { trim.setStart(frame) } else { trim.setEnd(frame) }
                             syncText()
                         }, trimStep: max(1, UInt64(rate / 100)))
                .frame(height: 150)
                .focusable()
                .onKeyPress(.space) { playback.toggle(); return .handled }
                .overlay {
                    if overview == nil {
                        if let loadError { Text(loadError).foregroundStyle(.secondary) } else { ProgressView().controlSize(.small) }
                    }
                }
            boundaries
            previewControls
            Divider()
            output
            footer
        }
        .padding(20)
        .frame(width: 760)
        .disabled(working != nil && progress == nil)
        .task { await load() }
        .task(id: viewport?.visible) { await refine() }
        .onChange(of: OutputName(name: name, format: format, replace: replace), initial: true) { _, _ in
            resolvedName = Derivation.resolvedName(name, extension: format.suffix, in: subject.directory,
                                                   replacing: replace ? subject.metadata : nil)
        }
        .onDisappear { playback.pause(); working?.cancel() }
        .alert("Trim Recording", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {} message: {
            Text(failure ?? "")
        }
    }

    private var displayed: WaveformData? {
        guard let overview, let visible = viewport?.visible else { return overview }
        if let detail, detail.timeline == visible { return detail }
        return WaveformData(bins: overview.bins, timeline: visible, rate: overview.rate, channels: overview.channels,
                            sampleBytes: overview.sampleBytes)
    }

    private var playheadFrame: UInt64 {
        let frame = (playback.position * rate).rounded()
        return frame.isFinite && frame > 0 ? UInt64(min(Double(trim.total), frame)) : 0
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Trim Recording").font(.title3.bold())
            Text(subject.title).foregroundStyle(.secondary).lineLimit(1)
            if rate > 0 {
                HStack(spacing: 18) {
                    LabeledContent("Original", value: TrimRange.timestamp(trim.total, rate: rate))
                    LabeledContent("Retained", value: TrimRange.timestamp(trim.count, rate: rate))
                    Text("\(trim.count.formatted()) of \(trim.total.formatted()) frames").foregroundStyle(.secondary)
                }.font(.callout.monospacedDigit())
            }
            if subject.captureStatus != LibraryRecording.Status.complete.rawValue {
                Label("Source capture: \(subject.captureStatus). The trimmed recording keeps this provenance.",
                      systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
            }
        }
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            Button { viewport?.zoom(inward: false, around: anchor, minimumSpan: 1) } label: { Label("Zoom Out", systemImage: "minus.magnifyingglass") }
                .disabled(viewport?.visible == overview?.timeline)
            Button { viewport?.zoom(inward: true, around: anchor, minimumSpan: max(1, UInt64(rate / 50))) } label: {
                Label("Zoom In", systemImage: "plus.magnifyingglass")
            }
            Button("Fit") { if let total = overview?.timeline.upperBound { viewport = WaveformViewport(total: total) } }
            Button("Fit Retained") { viewport?.fit(trim.retained) }
            Button("Zoom to Start") { zoom(to: trim.start) }
            Button("Zoom to End") { zoom(to: trim.end) }
            Spacer()
            Button { viewport?.pan(direction: -1) } label: { Label("Scroll Left", systemImage: "chevron.left") }
            Button { viewport?.pan(direction: 1) } label: { Label("Scroll Right", systemImage: "chevron.right") }
        }
        .controlSize(.small)
        .disabled(overview == nil)
    }

    private var anchor: UInt64 {
        guard let visible = viewport?.visible else { return 0 }
        return visible.contains(playheadFrame) ? playheadFrame : visible.lowerBound + (visible.upperBound - visible.lowerBound) / 2
    }

    private func zoom(to frame: UInt64) {
        guard rate > 0 else { return }
        viewport?.center(at: frame, span: max(1, UInt64(rate * 2)))
    }

    private var boundaries: some View {
        Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
            boundaryRow("Start", text: $startText, field: .start, frame: trim.start, nudge: { trim.nudge(start: $0) }) {
                guard let frame = TrimRange.frame(from: startText, rate: rate, limit: trim.total) else { return false }
                trim.setStart(frame); return true
            }
            boundaryRow("End", text: $endText, field: .end, frame: trim.end, nudge: { trim.nudge(end: $0) }) {
                guard let frame = TrimRange.frame(from: endText, rate: rate, limit: trim.total) else { return false }
                trim.setEnd(frame); return true
            }
        }
        .disabled(overview == nil)
    }

    private func boundaryRow(_ label: String, text: Binding<String>, field: Field, frame: UInt64,
                             nudge: @escaping (Int64) -> Void, commit: @escaping () -> Bool) -> some View {
        GridRow {
            Text(label).frame(width: 40, alignment: .leading)
            TextField(label, text: text, prompt: Text("00:00:00.000"))
                .font(.body.monospacedDigit()).frame(width: 130).labelsHidden()
                .focused($focused, equals: field)
                .onSubmit { if !commit() { failure = "Enter a time such as 01:12.304 or 00:01:12.304." }; syncText() }
                .accessibilityLabel("Trim \(label.lowercased()) time")
            Button { nudge(-1); syncText() } label: { Label("Back one frame", systemImage: "minus") }.labelStyle(.iconOnly)
                .help("Move one frame earlier")
            Button { nudge(1); syncText() } label: { Label("Forward one frame", systemImage: "plus") }.labelStyle(.iconOnly)
                .help("Move one frame later")
            Button("Set to Playhead") {
                if field == .start { trim.setStart(playheadFrame) } else { trim.setEnd(playheadFrame) }
                syncText()
            }
            Text("Frame \(frame.formatted())").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
        .controlSize(.small)
    }

    private var previewControls: some View {
        HStack {
            Button { preview(trim.retained) } label: { Label("Preview", systemImage: "play.fill") }
            Button("Preview Start") { preview(trim.start..<min(trim.end, trim.start + UInt64(rate * 3))) }
            Button("Preview End") { preview((trim.end - min(trim.count, UInt64(rate * 3)))..<trim.end) }
            Button { playback.pause() } label: { Label("Stop", systemImage: "stop.fill") }.disabled(!playback.playing)
            Spacer()
            Button("Select Entire Recording") { trim.reset(); syncText() }.disabled(trim.isWhole)
            Button("Reset") { trim = TrimRange(total: trim.total, retained: initialRange); syncText() }
        }
        .controlSize(.small)
        .disabled(overview == nil)
    }

    private func preview(_ frames: Range<UInt64>) {
        guard rate > 0 else { return }
        playback.play(range: Double(frames.lowerBound) / rate..<Double(frames.upperBound) / rate)
    }

    private var output: some View {
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
            GridRow {
                Text("Name")
                TextField("Name", text: $name).labelsHidden().focused($focused, equals: .name)
            }
            GridRow {
                Text("Format")
                VStack(alignment: .leading, spacing: 3) {
                    Picker("Format", selection: $format) {
                        ForEach(AudioOutputFormat.available) { Text($0.title).tag($0) }
                    }.labelsHidden().fixedSize()
                    Text(formatNote).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            GridRow {
                Text("Save")
                Picker("Save", selection: $replace) {
                    Text("Save as New Recording").tag(false)
                    Text("Replace Recording").tag(true)
                }
                .pickerStyle(.radioGroup).labelsHidden().disabled(!subject.inLibrary)
            }
            if replace {
                GridRow {
                    Text("Original")
                    VStack(alignment: .leading, spacing: 4) {
                        Toggle("Move original to Trash after saving", isOn: $trashOriginal)
                        Text(replaceWarning).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            GridRow {
                Text("Output")
                Text(destinationLabel).font(.callout).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
            }
        }
    }

    private var formatNote: String {
        var parts = [format.compression + "."]
        if let reader = source {
            if format.quantizes(reader.format) {
                parts.append(reader.format.isFloat ? "Float samples are quantized to \(format.integerBits ?? 24)-bit integers." :
                                "Reduces integer depth from \(reader.sourceBits) to \(format.integerBits ?? 24) bits.")
            } else { parts.append("Exact source samples are kept.") }
            if format.container == .flac, trim.count < FLACSupport.minimumFrames {
                parts.append("FLAC needs at least \(FLACSupport.minimumFrames.formatted()) frames.")
            }
        }
        return parts.joined(separator: " ")
    }

    private var destinationLabel: String {
        return "\(resolvedName) in \(subject.directory.displayLocation)" + (replace ? (trashOriginal ? " · original moves to Trash" : " · original archived") : "")
    }

    private var replaceWarning: String {
        guard rate > 0 else { return "" }
        let before = TrimRange.timestamp(trim.total, rate: rate), after = TrimRange.timestamp(trim.count, rate: rate)
        return "The recording changes from \(before) to \(after). Audio outside the selected range is recoverable only from the " + (trashOriginal ? "Trash." : "Replaced Originals archive.")
    }

    private var footer: some View {
        HStack {
            if let progress {
                ProgressView(value: progress).frame(width: 220)
                Button("Cancel Processing") { working?.cancel() }
            }
            Spacer()
            Button("Cancel") { finished(nil) }.keyboardShortcut(.cancelAction).disabled(working != nil)
            Button("Save") {
                save(replace: replace, trashOriginal: replace && trashOriginal)
            }
            .keyboardShortcut(.defaultAction)
            .disabled(overview == nil || working != nil || !trim.isValid || name.trimmingCharacters(in: .whitespaces).isEmpty
                      || controller.phase.isBusy)
        }
    }

    private func syncText() {
        guard rate > 0 else { return }
        if focused != .start { startText = TrimRange.timestamp(trim.start, rate: rate) }
        if focused != .end { endText = TrimRange.timestamp(trim.end, rate: rate) }
        if focused == .start || focused == .end {
            startText = TrimRange.timestamp(trim.start, rate: rate)
            endText = TrimRange.timestamp(trim.end, rate: rate)
        }
    }

    private func load() async {
        name = SessionNaming.audioStem(subject.title)
        let file = subject.file, url = file.url, session = subject.metadata.sessionID
        source = try? await reviewWork {
            try file.check()
            let reader = try AudioReader(url)
            try file.check()
            return ConvertSheet.ReaderInfo(summary: reader.summary, format: reader.format, frames: reader.frames, sourceBits: reader.sourceBits)
        }
        format = ProcessingSubject.matchingFormat(url: url, bits: source?.sourceBits)
        playback.load(recording: file, duration: subject.duration)
        playback.configure(speed: 1, volume: controller.preferences.playbackVolume)
        do {
            let data = try await reviewWork {
                try file.check()
                let waveform = try WaveformAnalyzer.load(url, sessionID: session)
                try file.check()
                return waveform
            }
            overview = data
            viewport = WaveformViewport(total: data.timeline.upperBound)
            trim = TrimRange(total: data.timeline.upperBound, retained: initialRange)
            playback.load(recording: file, duration: Double(data.timeline.upperBound) / data.rate)
            syncText()
        } catch is CancellationError {
        } catch { loadError = error.localizedDescription }
    }

    private func refine() async {
        guard let visible = viewport?.visible, visible != overview?.timeline else { return }
        let file = subject.file
        do {
            try await Task.sleep(for: .milliseconds(90))
            let refined = try await reviewWork {
                try file.check()
                let waveform = try WaveformAnalyzer.detail(file.url, range: visible)
                try file.check()
                return waveform
            }
            if !Task.isCancelled { detail = refined }
        } catch {}
    }

    private func save(replace: Bool, trashOriginal: Bool) {
        guard working == nil, !controller.fileWorkBusy else { return }
        playback.close()
        controller.playback.close()
        let subject = self.subject, range = trim.retained, format = self.format
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let level = format.container == .flac ? controller.preferences.flacCompressionLevel : nil
        controller.fileWorkBusy = true
        progress = 0
        working = Task {
            defer { controller.fileWorkBusy = false; progress = nil; working = nil; controller.noteLibraryChanged() }
            let stream = AsyncStream<Double>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let observer = Task { for await value in stream.stream { progress = value } }
            defer { stream.continuation.finish(); observer.cancel() }
            do {
                let report: @Sendable (ProcessingStage, Double) -> Void = { stage, value in
                    stream.continuation.yield(stage == .converting ? value * 0.7 : 0.7 + value * 0.3)
                }
                let id: UUID
                if replace {
                    guard !controller.processing.jobs.contains(where: { !$0.state.isFinished && $0.request.sourceSessionID == subject.metadata.sessionID }) else {
                        throw CaptureError("Wait for this recording's delivery to finish before replacing it.")
                    }
                    let key = MetadataAutosave.Key(directory: subject.directory, recording: subject.id)
                    guard controller.metadata.flush(key) else { throw CaptureError("Save pending session edits before replacing.") }
                    let metadata = try SessionFiles.load(subject.metadata.sessionID, in: subject.directory)
                    guard metadata.audioIdentity == subject.file.identity else {
                        throw CaptureError("The recording changed while the trim editor was open. Reopen it to select a range.")
                    }
                    let (_, derived) = try await reviewWork {
                        try Replacement.replace(source: subject.url, sourceMetadata: metadata, sourceStatus: subject.captureStatus,
                                                captureNotes: subject.captureNotes, range: range, format: format, title: title,
                                                directory: subject.directory, flacLevel: level, preservingSession: true, progress: report)
                    }
                    id = derived.sessionID
                    controller.metadata.adopt(derived, for: .init(directory: subject.directory, recording: subject.id))
                    if trashOriginal, let archive = derived.originalArchive {
                        // The replacement is already committed, so a Trash failure must not look like a failed save.
                        do {
                            try FileManager.default.trashItem(at: subject.directory.appendingPathComponent(archive), resultingItemURL: nil)
                            try controller.updateSession(id, in: subject.directory) { $0.originalArchive = "Trash" }
                        } catch {
                            controller.exportError = "The recording was replaced. Its original stays in “\(archive)” because it could not be moved to the Trash. \(error.localizedDescription)"
                        }
                    }
                } else {
                    let metadata = subject.metadata
                    let (_, derived, _) = try await reviewWork {
                        try Derivation.saveAsNew(source: subject.url, sourceMetadata: metadata, sourceStatus: subject.captureStatus,
                                                 captureNotes: subject.captureNotes, range: range, format: format, title: title,
                                                 directory: subject.directory, flacLevel: level, progress: report)
                    }
                    id = derived.sessionID
                }
                finished(id)
            } catch is CancellationError {
            } catch {
                // An interrupted replacement may be completed by the next library scan; reread metadata then.
                controller.metadata.forgetSaved(.init(directory: subject.directory, recording: subject.id))
                failure = error.localizedDescription
            }
        }
    }
}

// MARK: - Convert

struct ConvertSheet: View {
    let subject: ProcessingSubject
    @Bindable var controller: AppController
    var range: Range<UInt64>? = nil
    var exportOnly = false
    let finished: (UUID?) -> Void

    @State private var name = ""
    @State private var format = AudioOutputFormat.flac24
    @State private var useRange = false
    @State private var otherFolder: URL?
    @State private var reader: ReaderInfo?
    @State private var job: UUID?
    @State private var working = false
    @State private var failure: String?

    struct ReaderInfo: Sendable {
        let summary: String
        let format: NativePCM
        let frames: UInt64
        let sourceBits: Int
    }

    private var frames: UInt64 {
        guard let reader else { return 0 }
        if useRange, let range { return range.upperBound - range.lowerBound }
        return reader.frames
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(exportOnly ? "Export Audio" : "Convert Format").font(.title3.bold())
            Text(subject.title).foregroundStyle(.secondary).lineLimit(1)
            Form {
                TextField("Name", text: $name)
                if range != nil {
                    Picker("Range", selection: $useRange) {
                        Text("Entire recording").tag(false)
                        Text("Selected range").tag(true)
                    }
                }
                Picker("Format", selection: $format) {
                    ForEach(AudioOutputFormat.available) { Text($0.title).tag($0) }
                }
                LabeledContent("Source", value: reader?.summary ?? "Reading…")
                LabeledContent("Sample rate", value: "Preserve source" + (reader.map { " (\(AudioReader.rateLabel($0.format.rate)))" } ?? ""))
                LabeledContent("Channels", value: "Preserve source" + (reader.map { " (\($0.format.channels))" } ?? ""))
                LabeledContent("Original recording", value: "Keep")
                LabeledContent("Estimated output size", value: estimate)
                LabeledContent("Destination") {
                    HStack {
                        Text(destinationLabel).lineLimit(2).truncationMode(.middle)
                        Button("Choose…") { chooseFolder() }
                        if otherFolder != nil, !exportOnly, subject.inLibrary { Button("Use Library") { otherFolder = nil } }
                    }
                }
                Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .formStyle(.grouped)
            if let state = job.flatMap({ id in controller.processing.jobs.first { $0.id == id }?.state }) {
                ProcessingStateRow(state: state, format: format)
            }
            HStack {
                Spacer()
                if let job, controller.processing.jobs.first(where: { $0.id == job })?.state.isFinished == false {
                    Button("Cancel Conversion") { controller.processing.cancel(job) }
                }
                Button(job == nil ? "Cancel" : "Done") { finished(nil) }.keyboardShortcut(.cancelAction)
                Button(exportOnly ? "Export" : "Convert") { start() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(reader == nil || working || job != nil || name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 560)
        .task {
            name = subject.stem
            format = controller.preferences.deliveryFormat == .caf ? (controller.preferences.preferredIntegerBits == 16 ? .flac16 : .flac24)
                : controller.preferences.deliveryFormat
            useRange = range != nil
            if exportOnly || !subject.inLibrary {
                otherFolder = controller.preferences.exportDirectory.map { URL(fileURLWithPath: $0, isDirectory: true) }
                    ?? subject.directory
            }
            let file = subject.file
            reader = try? await reviewWork {
                try file.check()
                let reader = try AudioReader(file.url)
                try file.check()
                return ReaderInfo(summary: reader.summary, format: reader.format, frames: reader.frames, sourceBits: reader.sourceBits)
            }
            if reader == nil { failure = "The recording could not be read." }
        }
        .alert("Convert Format", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {} message: {
            Text(failure ?? "")
        }
    }

    private var folder: URL { otherFolder ?? subject.directory }
    private var filename: String { SessionNaming.fit(SessionNaming.outputStem(name), suffix: "." + format.suffix) }

    private var destinationLabel: String {
        let place = otherFolder == nil ? "recording library" : folder.displayLocation
        return "\(filename) · \(place)"
    }

    private var estimate: String {
        guard let reader else { return "—" }
        if format.isCompressed { return "Variable (at most about \(bytes(format.estimatedBytes(frames: frames, format: reader.format))))" }
        return bytes(format.estimatedBytes(frames: frames, format: reader.format))
    }

    private func bytes(_ value: UInt64?) -> String {
        value.map { ByteCountFormatter.string(fromByteCount: Int64(clamping: $0), countStyle: .file) } ?? "Too large"
    }

    private var note: String {
        guard let reader else { return format.detail }
        var parts: [String] = []
        if format.quantizes(reader.format) {
            parts.append(reader.format.isFloat
                ? "Float samples are quantized: round to nearest, saturate, no dither. This is not exact floating-point preservation."
                : "Integer depth is reduced from \(reader.sourceBits) to \(format.integerBits ?? 24) bits.")
        } else {
            parts.append("Source sample values are preserved exactly.")
        }
        if otherFolder == nil {
            parts.append(useRange && range != nil ? "The clip becomes a new recording in the library." :
                            "The file is kept with this recording as an alternative version.")
        }
        if format.container == .wav, !AudioProcessor.wavDataFits(frames: frames, frameBytes: (format.integerBits.map { $0 / 8 } ?? reader.format.sampleBytes) * reader.format.channels) {
            parts.append("Too large for standard WAV. Choose CAF or FLAC.")
        }
        return parts.joined(separator: " ")
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = folder
        panel.prompt = "Choose"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            otherFolder = url
            controller.preferences.exportDirectory = url.path
        }
    }

    private func start() {
        let selected = useRange ? range : nil
        let level = format.container == .flac ? controller.preferences.flacCompressionLevel : nil
        if otherFolder == nil, selected != nil, subject.inLibrary {
            // A clip of a different range becomes an independent derivative recording.
            working = true
            let subject = self.subject, format = self.format, title = name
            Task {
                defer { working = false; controller.noteLibraryChanged() }
                do {
                    let metadata = subject.metadata
                    let (_, derived, _) = try await reviewWork {
                        try Derivation.saveAsNew(source: subject.url, sourceMetadata: metadata, sourceStatus: subject.captureStatus,
                                                 captureNotes: subject.captureNotes, range: selected, format: format, title: title,
                                                 directory: subject.directory, flacLevel: level)
                    }
                    finished(derived.sessionID)
                } catch { failure = error.localizedDescription }
            }
            return
        }
        let destination = folder.appendingPathComponent(filename)
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            failure = "“\(filename)” already exists in that folder. Choose another name."
            return
        }
        let request = AudioProcessingRequest(source: subject.url, sourceSessionID: subject.metadata.sessionID,
                                             sourceIdentity: subject.file.identity, frameRange: selected,
                                             format: format, destination: destination, flacCompressionLevel: level)
        let session = subject.metadata.sessionID, directory = subject.directory, library = otherFolder == nil && subject.inLibrary
        job = controller.processing.enqueue(request, title: subject.title, kind: .batch) { job, outcome in
            guard library, case .success(let result) = outcome else { return }
            controller.recordRendition(result, at: job.request.destination, role: .alternative, session: session,
                                       directory: directory, sourceIdentity: subject.file.identity)
        }
    }
}

struct ProcessingStateRow: View {
    let state: ProcessingQueue.State
    let format: AudioOutputFormat

    var body: some View {
        switch state {
        case .pending: Label("Waiting to convert", systemImage: "clock").foregroundStyle(.secondary)
        case .deferred: Label("Conversion deferred while recording", systemImage: "pause.circle").foregroundStyle(.secondary)
        case .running(let stage, let value):
            VStack(alignment: .leading, spacing: 3) {
                Text(stage == .converting ? "Converting to \(format.shortLabel)" : "Verifying output").font(.callout)
                ProgressView(value: value).accessibilityLabel(stage == .converting ? "Conversion progress" : "Verification progress")
            }
        case .complete(let warning):
            VStack(alignment: .leading, spacing: 3) {
                Label("Delivery complete · every sample verified", systemImage: "checkmark.circle")
                if let warning { Text(warning).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            }
        case .failed(let message):
            VStack(alignment: .leading, spacing: 3) {
                Label("Conversion failed — native recording preserved", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
        case .cancelled: Label("Conversion cancelled — native recording preserved", systemImage: "xmark.circle").foregroundStyle(.secondary)
        }
    }
}

// MARK: - Batch

struct BatchConvertSheet: View {
    let entries: [LibraryRecording]
    @Bindable var controller: AppController
    let finished: () -> Void

    @State private var format = AudioOutputFormat.flac24
    @State private var otherFolder: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Convert \(entries.count) Recordings").font(.title3.bold())
            Form {
                Picker("Format", selection: $format) {
                    ForEach(AudioOutputFormat.available) { Text($0.title).tag($0) }
                }
                LabeledContent("Destination") {
                    HStack {
                        Text(otherFolder?.displayLocation ?? "Same folder").lineLimit(1).truncationMode(.middle)
                        Button("Choose…") { chooseFolder() }
                        if otherFolder != nil { Button("Same Folder") { otherFolder = nil } }
                    }
                }
                LabeledContent("Originals", value: "Keep")
                Text("Recordings are converted one at a time. A failure affects only that recording, and completed outputs are kept if you cancel. \(format.detail)")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.formStyle(.grouped)
            HStack {
                Spacer()
                Button("Cancel") { finished() }.keyboardShortcut(.cancelAction)
                Button("Convert") { start() }.keyboardShortcut(.defaultAction).disabled(entries.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 480)
        .task {
            format = controller.preferences.deliveryFormat == .caf ? (controller.preferences.preferredIntegerBits == 16 ? .flac16 : .flac24)
                : controller.preferences.deliveryFormat
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.begin { response in
            if response == .OK, let url = panel.url { otherFolder = url; controller.preferences.exportDirectory = url.path }
        }
    }

    private func start() {
        let batch = UUID()
        let level = format.container == .flac ? controller.preferences.flacCompressionLevel : nil
        var reserved = Set<String>()
        for entry in entries {
            guard let file = entry.recordingFile else { continue }
            let audio = file.url
            let folder = otherFolder ?? audio.deletingLastPathComponent()
            var destination = AppController.availableName(stem: AppController.stem(audio), extension: format.suffix, in: folder)
            var number = 2
            while reserved.contains(destination.path) {
                destination = folder.appendingPathComponent(SessionNaming.fit(AppController.stem(audio), suffix: " (\(number)).\(format.suffix)"))
                number += 1
            }
            reserved.insert(destination.path)
            let request = AudioProcessingRequest(source: audio, sourceSessionID: entry.sessionID, sourceIdentity: file.identity, format: format,
                                                 destination: destination, flacCompressionLevel: level)
            let library = otherFolder == nil && entry.metadata != nil
            let session = entry.sessionID, directory = audio.deletingLastPathComponent()
            controller.processing.enqueue(request, title: entry.title, kind: .batch, batch: batch) { job, outcome in
                guard library, let session, case .success(let result) = outcome else { return }
                controller.recordRendition(result, at: job.request.destination, role: .alternative, session: session,
                                           directory: directory, sourceIdentity: file.identity)
            }
        }
        controller.activeBatch = batch
        finished()
    }
}

/// Batch progress shown above the library list.
struct BatchProgressView: View {
    @Bindable var controller: AppController
    let batch: UUID

    var body: some View {
        let jobs = controller.processing.jobs(in: batch)
        let done = jobs.filter { if case .complete = $0.state { true } else { false } }.count
        let failed = jobs.filter { if case .failed = $0.state { true } else { false } }.count
        let cancelled = jobs.filter { $0.state == .cancelled }.count
        let current = jobs.firstIndex { if case .running = $0.state { true } else { false } }
        let fraction: Double = jobs.isEmpty ? 0 : jobs.reduce(0.0) { sum, job in
            switch job.state {
            case .running(let stage, let value): sum + (stage == .converting ? value * 0.7 : 0.7 + value * 0.3)
            case .complete, .failed, .cancelled: sum + 1
            default: sum
            }
        } / Double(jobs.count)
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(current.map { "Converting \($0 + 1) of \(jobs.count)" } ??
                     (jobs.allSatisfy(\.state.isFinished) ? "Batch finished" : (controller.processing.paused ? "Deferred while recording" : "Waiting")))
                    .font(.caption.weight(.semibold))
                Spacer()
                if jobs.contains(where: { !$0.state.isFinished }) {
                    Button("Cancel") { controller.processing.cancel(batch: batch) }.controlSize(.small)
                } else {
                    Button("Dismiss") { controller.activeBatch = nil }.controlSize(.small)
                }
            }
            ProgressView(value: fraction).accessibilityLabel("Batch conversion progress")
            Text("\(jobs.count) total · \(done) completed · \(failed) failed" + (cancelled > 0 ? " · \(cancelled) cancelled" : ""))
                .font(.caption2).foregroundStyle(.secondary)
            if let index = current { Text(jobs[index].title).font(.caption2).lineLimit(1).foregroundStyle(.secondary) }
            ForEach(jobs.filter { if case .failed = $0.state { true } else { false } }) { job in
                if case .failed(let message) = job.state {
                    Text("\(job.title): \(message)").font(.caption2).foregroundStyle(.orange).lineLimit(2)
                }
            }
        }
        .padding(8)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
    }
}
