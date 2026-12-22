import AppKit
import Observation
import Foundation
import UniformTypeIdentifiers

@MainActor
@Observable
final class RecorderTelemetry {
    private(set) var visuals: CaptureVisuals?
    private(set) var status: LiveCapture?
    private var statusSecond: Int?

    func update(_ snapshot: LiveCapture) {
        if visuals?.timestamp != snapshot.visuals?.timestamp { visuals = snapshot.visuals }
        let second = Int(snapshot.duration)
        if statusSecond != second || status?.capture.degraded != snapshot.capture.degraded ||
            status?.formatWarning != snapshot.formatWarning {
            statusSecond = second
            // Keep diagnostic readouts independent of the waveform buffer's lifetime.
            var status = snapshot
            status.visuals = nil
            self.status = status
        }
    }

    func suspend() {
        if visuals != nil { visuals = nil }
        if status != nil { status = nil }
        statusSecond = nil
    }
}

@MainActor
@Observable
final class MenuElapsed {
    private(set) var seconds = 0

    func update(_ elapsed: Double) {
        let whole = Int(elapsed)
        if seconds != whole { seconds = whole }
    }
}

@MainActor
@Observable
final class AppController: NSObject {
    private(set) var state = RecordingState()
    private(set) var sources: [ApplicationSource] = []
    private(set) var sourceError: String?
    private(set) var restartRequired = false
    @ObservationIgnored private(set) var live: LiveCapture?
    private(set) var recordingFormat: FormatDetails?
    private(set) var recordingStart: Date?
    let recorderTelemetry = RecorderTelemetry()
    let menuElapsed = MenuElapsed()
    private(set) var result: SessionResult? { didSet { refreshCompletionFiles() } }
    private(set) var directory = UserDefaults.standard.url(forKey: "RecordingDirectory")
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies/VoxTap", isDirectory: true)
    var sourceID: String?
    var processID: AudioProcess.ID?
    var exportError: String?
    var preferences = (try? JSONDecoder().decode(AppPreferences.self,
        from: UserDefaults.standard.data(forKey: "PhaseCPreferences") ?? Data())) ?? AppPreferences() {
        didSet {
            guard oldValue != preferences else { return }
            if let data = try? JSONEncoder().encode(preferences) {
                UserDefaults.standard.set(data, forKey: "PhaseCPreferences")
            }
            updatePresentation()
        }
    }
    var sessionName = "" {
        didSet {
            guard phase.canStop, let draft, oldValue != sessionName else { return }
            let title = sessionName
            draft.update { $0.title = title }
        }
    }
    private(set) var activeSource: String?
    private(set) var activeMarkers: [SessionMarker] = []
    private(set) var storage: StorageForecast?
    var showLibrary = false {
        didSet {
            updatePresentation()
            if !showLibrary { refreshCompletionFiles() }
        }
    }
    private(set) var windowVisible = false
    private(set) var compactVisible = false
    var recorderVisible: Bool { windowVisible && !showLibrary }
    var captureUIVisible: Bool { recorderVisible || compactVisible }
    let presentation = PresentationAccess()
    let playback = PlaybackController()
    let metadata = MetadataAutosave()
    let processing = ProcessingQueue()
    /// The automatic delivery job for the most recent recording, if one was queued.
    private(set) var deliveryJob: UUID?
    /// nil inherits the persistent preference; a recorder toggle affects only the next capture.
    var deleteOriginalOverride: Bool?
    var deletesOriginalForRecording: Bool { activeDelivery?.deleteOriginal ?? deleteOriginalOverride ?? !preferences.keepsOriginal }
    private var activeDelivery: DeliveryConfiguration?

    struct CompletionFiles: Equatable {
        var source: RecordingFile?
        var delivery: RecordingFile?
        var duration: Double?
        var bytes: Int64?
        var canonical: URL? { source?.url }
        var delivered: URL? { delivery?.url }
        /// What the user receives: the delivery when there is one, otherwise the primary file.
        var final: URL? { delivered ?? canonical }
    }

    /// The format the current or next recording will be delivered in. Fixed once capture starts.
    var recordingDeliveryFormat: AudioOutputFormat { activeDelivery?.format ?? preferences.deliveryFormat }
    var recordingConverts: Bool { activeDelivery?.automatic ?? preferences.convertsAfterRecording }

    private struct DeliveryConfiguration {
        let format: AudioOutputFormat
        let automatic: Bool
        let deleteOriginal: Bool
        let flacLevel: Int
    }

    static func completionFiles(for result: SessionResult) -> CompletionFiles {
        var files = CompletionFiles()
        if let native = result.audioURL {
            let directory = native.deletingLastPathComponent()
            files.duration = result.manifest.duration
            let item = result.storedMetadata(in: directory)
            files.source = result.canonicalFile(in: directory, metadata: item)
            if let derivation = item?.derivation, derivation.sourceSampleRate > 0 {
                files.duration = Double(derivation.outputFrameCount) / derivation.sourceSampleRate
            }
            if let delivery = item?.renditions?.last(where: { $0.role == .delivery }),
               let url = SessionFiles.child(delivery.filename, of: directory), let identity = delivery.identity {
                files.delivery = RecordingFile(url: url, identity: identity).available
            }
            files.bytes = files.final.flatMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize }.map(Int64.init)
        }
        return files
    }

    func refreshCompletionFiles() {
        let files = result.map(Self.completionFiles(for:)) ?? CompletionFiles()
        if completionFiles != files { completionFiles = files }
    }
    /// Incremented when processing changes files in the library folder.
    private(set) var libraryRevision = 0 { didSet { refreshCompletionFiles() } }
    /// Files belonging to the recording shown as just completed. Resolved from the saved metadata when
    /// something changes, so playback redraws never read sidecars from disk.
    private(set) var completionFiles = CompletionFiles()
    /// Lets recovery tests interrupt delivery at a transaction boundary.
    @ObservationIgnored var deliveryCheckpoint: @Sendable (DeliveryPublication.Stage) throws -> Void = { _ in }
    /// The batch shown in the library, if any.
    var activeBatch: UUID?
    /// A recording the library should select when it next appears.
    var libraryRequest: UUID?
    var fileWorkBusy = false
    @ObservationIgnored private var draft: RecordingDraft?
    private var capacityTask: Task<Void, Never>?
    private var didRestoreSource = false

    private let engine = CaptureEngine()
    private var refreshing = false
    var onSettled: (() -> Void)?

    override convenience init() { self.init(recordingDirectory: nil) }

    init(recordingDirectory: URL?) {
        super.init()
        if let recordingDirectory { directory = recordingDirectory }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(willSleep),
                                                           name: NSWorkspace.willSleepNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(didWake),
                                                           name: NSWorkspace.didWakeNotification, object: nil)
    }

    var phase: RecordingPhase { state.phase }
    var canStart: Bool { phase.canStart && target != nil && sourceError == nil && !restartRequired && !fileWorkBusy }
    var filenamePreview: String {
        let source = activeSource ?? selected?.name ?? "Recording"
        // Between recordings this previews the next one, not the time the last one started.
        let date = (phase.isBusy ? recordingStart : nil) ?? Date()
        let configuration = activeDelivery
        let format = configuration?.automatic == true ? configuration?.format ?? .caf
            : configuration == nil && preferences.convertsAfterRecording ? preferences.deliveryFormat : .caf
        let ext = "." + format.suffix
        return draft?.preview(title: sessionName, date: date, source: source, fileExtension: ext)
            ?? preferences.naming.filename(sessionName, source: source, date: date, extension: ext)
    }
    var activeTitle: String {
        preferences.naming.displayTitle(sessionName, source: activeSource ?? "Recording", date: recordingStart ?? Date())
    }
    var recordingBytesPerSecond: Double {
        guard phase.isBusy, let format = recordingFormat else { return StorageForecast.assumedRate }
        return format.sampleRate * Double(format.channelCount) * Double(format.bitsPerChannel / 8)
    }
    var selected: ApplicationSource? { sources.first { $0.id == sourceID } }

    var target: CaptureTarget? {
        guard let source = selected else { return nil }
        if let processID {
            guard let process = source.processes.first(where: { $0.id == processID }) else { return nil }
            return CaptureTarget(name: process.name, bundleID: process.bundleID ?? source.bundleID, processes: [process])
        }
        guard !source.processes.isEmpty else { return nil }
        return CaptureTarget(name: source.name, bundleID: source.bundleID, processes: source.processes)
    }

    func refresh() async {
        guard !refreshing, !phase.isBusy else { return }
        refreshing = true
        defer { refreshing = false }
        let scan = await Task.detached(priority: .utility) { Result { try AudioProcess.discover() } }.value
        guard !Task.isCancelled, !phase.isBusy else { return }
        switch scan {
        case .success(let processes):
            let updated = ProcessRegistry.group(processes, applications: NSWorkspace.shared.runningApplications)
            if sources != updated { sources = updated }
            if sourceError != nil { sourceError = nil }
            if preferences.restoreSource != false, !didRestoreSource, sourceID == nil, let bundle = preferences.lastBundleID,
               let match = sources.first(where: { $0.bundleID == bundle }) {
                didRestoreSource = true
                sourceID = match.id
            }
        case .failure(let error):
            if sourceError != error.localizedDescription { sourceError = error.localizedDescription }
        }
    }

    func selectSource() {
        didRestoreSource = sourceID != nil
        processID = nil
        if let bundle = selected?.bundleID, preferences.lastBundleID != bundle { preferences.lastBundleID = bundle }
    }

    func setWindowVisible(_ visible: Bool) {
        guard windowVisible != visible else { return }
        windowVisible = visible
        visibilityChanged()
    }

    func setCompactVisible(_ visible: Bool) {
        guard compactVisible != visible else { return }
        compactVisible = visible
        visibilityChanged()
    }

    private func visibilityChanged() {
        updatePresentation()
        if captureUIVisible && capacityTask == nil { monitorCapacity() }
        else if !captureUIVisible && !phase.isBusy { capacityTask?.cancel(); capacityTask = nil }
    }

    private func updatePresentation() {
        let seconds = min(30, max(5, preferences.waveformSeconds))
        let waveVisible = recorderVisible && preferences.showWaveform != false
        presentation.configure(seconds: captureUIVisible ? seconds : nil, waveform: waveVisible)
        if !captureUIVisible { recorderTelemetry.suspend() }
    }

    func start() {
        guard canStart, let target else { return }
        let source = selected?.name ?? target.name
        let draft = RecordingDraft(title: sessionName, source: source, directory: directory, naming: preferences.naming)
        playback.close()
        presentation.resetHolds()
        _ = metadata.flush()
        // Delivery and batch work never competes with active capture.
        processing.pause()
        guard engine.start(target: target, directory: directory, draft: draft, presentation: presentation,
                           report: { [weak self] in self?.receive($0) }) else {
            processing.resume()
            return
        }
        deliveryJob = nil
        activeDelivery = DeliveryConfiguration(format: preferences.deliveryFormat, automatic: preferences.convertsAfterRecording,
                                               deleteOriginal: deletesOriginalForRecording, flacLevel: preferences.flacCompressionLevel)
        showLibrary = false
        self.draft = draft
        if let key = selected?.preferenceKey {
            preferences.recentSources = Array(([key] + (preferences.recentSources ?? []).filter { $0 != key }).prefix(12))
        }
        state.apply(.start)
        activeSource = source
        activeMarkers = []
        result = nil
        live = nil
        recordingFormat = nil
        recordingStart = nil
        recorderTelemetry.suspend()
        menuElapsed.update(0)
        exportError = nil
        monitorCapacity()
    }

    func addMarker() {
        guard phase == .recording, let draft else { return }
        let frame = live?.writer.framesWritten ?? 0
        var value = SessionMetadata(sessionID: draft.id, title: sessionName, source: activeSource ?? "")
        value.markers = activeMarkers
        value.addMarker(frame: frame, estimated: true)
        activeMarkers = value.markers
        let markers = value.markers
        draft.update { $0.markers = markers }
    }

    private func monitorCapacity() {
        capacityTask?.cancel()
        capacityTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let destination = self?.directory else { return }
                let allowParent = self?.phase != .recording
                let capacity = await Task.detached(priority: .utility) {
                    StorageForecast.read(destination, allowParent: allowParent)
                }.value
                guard !Task.isCancelled, let self, directory == destination else { return }
                if self.storage?.availableBytes != capacity?.availableBytes { self.storage = capacity }
                if phase == .recording, let capacity, capacity.isCritical(bytesPerSecond: recordingBytesPerSecond) {
                    stop(reason: "Recording stopped because the destination is critically low on free space.")
                }
                if !captureUIVisible && !phase.isBusy {
                    capacityTask = nil
                    return
                }
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
            }
        }
    }

    func stop(reason: String? = nil) {
        guard state.apply(.stop) else { return }
        engine.stop(reason: reason)
    }

    private func activeTitleForResult(_ result: SessionResult) -> String {
        result.manifest.outputFilename.map { ($0 as NSString).deletingPathExtension } ?? "Recording"
    }

    /// Queues post-recording delivery of a finalized, verified native recording. The native file stays
    /// authoritative: a failed or cancelled conversion leaves it untouched.
    func enqueueDelivery(_ audio: URL, session: UUID, title: String, format requestedFormat: AudioOutputFormat? = nil,
                         deleteOriginal: Bool? = nil, flacLevel: Int? = nil, sourceIdentity: RecordingIdentity? = nil) {
        let format = requestedFormat ?? preferences.deliveryFormat
        let directory = audio.deletingLastPathComponent()
        guard format != .caf, let identity = sourceIdentity ?? (try? SessionFiles.load(session, in: directory))?.audioIdentity,
              RecordingIdentity.read(audio) == identity else { return }
        let destination = Self.availableName(stem: Self.stem(audio), extension: format.suffix, in: directory)
        let intent = DeliveryPublication.Intent(session: session, source: audio, sourceIdentity: identity,
                                                destination: destination, deleteOriginal: deleteOriginal ?? !preferences.keepsOriginal,
                                                checkpoint: deliveryCheckpoint)
        let request = AudioProcessingRequest(source: audio, sourceSessionID: session, sourceIdentity: identity,
                                             format: format, destination: destination,
                                             flacCompressionLevel: format.container == .flac ? (flacLevel ?? preferences.flacCompressionLevel) : nil)
        deliveryJob = processing.enqueue(request, title: title, kind: .delivery, completion: { [weak self] _, outcome in
            defer { ProcessingStaging.release(intent.journalURL) }
            guard let self else { return }
            defer { self.libraryRevision += 1 }
            guard case .success = outcome else { return }
            do {
                try intent.checkpoint(.published)
                let journal = try DeliveryPublication.read(intent.journalURL, directory: directory)
                // Release only a player that holds the original; other library playback continues.
                if journal.deleteOriginal { self.playback.close(ifPlaying: audio) }
                // Commit the verified output and canonical reference atomically BEFORE Trash.
                try self.updateSession(session, in: directory) { item in
                    try DeliveryPublication.attach(journal, directory: directory, to: &item, promote: journal.deleteOriginal)
                }
                try intent.checkpoint(.committed)
                if journal.deleteOriginal {
                    // Recheck identity after the metadata commit; never Trash an unrelated path.
                    guard RecordingIdentity.read(audio) == identity else {
                        throw CaptureError("The original moved or changed before cleanup. It was not removed.")
                    }
                    try FileManager.default.trashItem(at: audio, resultingItemURL: nil)
                    try intent.checkpoint(.originalTrashed)
                    try self.updateSession(session, in: directory) { item in
                        item.retainedOriginal = nil
                        item.originalArchive = "Trash"
                    }
                }
                try intent.checkpoint(.cleanupRecorded)
                try FileManager.default.removeItem(at: intent.journalURL)
            } catch {
                self.exportError = "Delivery needs attention. The verified output and recoverable original are preserved where available. \(error.localizedDescription)"
            }
        }, staged: { staging, temporary, result in
            try DeliveryPublication.publish(intent, staging: staging, temporary: temporary, result: result)
        })
    }

    /// Adds a verified, non-destructive alternative rendition to its session.
    func recordRendition(_ result: AudioProcessingResult, at url: URL, source: RecordingFile,
                         fallback: SessionMetadata, directory: URL) {
        defer { libraryRevision += 1 }
        let key = MetadataAutosave.Key(directory: directory, recording: fallback.sessionID.uuidString)
        var saved = true
        do {
            let item = try SessionFiles.exclusively {
                guard RecordingIdentity.read(url) == result.outputIdentity else {
                    throw CaptureError("The converted file changed before it could be linked.")
                }
                var item = try SessionFiles.establishCanonical(source, fallback: fallback, in: directory) {
                    saved = self.metadata.flush(key)
                }
                var renditions = item.renditions ?? []
                renditions.append(AudioRendition(role: .alternative, url: url, result: result))
                item.renditions = renditions
                item.updatedAt = Date()
                try SessionFiles.save(item, in: directory)
                return item
            }
            if saved { metadata.adopt(item, for: key) }
        } catch {
            exportError = "The converted file was saved, but the library could not record it. \(error.localizedDescription)"
        }
    }

    /// Read-modify-write of a session's editable metadata that keeps pending inspector edits.
    func updateSession(_ id: UUID, in directory: URL, _ edit: (inout SessionMetadata) throws -> Void) throws {
        let key = MetadataAutosave.Key(directory: directory, recording: id.uuidString)
        // A transaction can commit independently of a failed autosave. Keep the staged edits for retry.
        let saved = metadata.flush(key)
        let item = try SessionFiles.exclusively {
            var item = try SessionFiles.load(id, in: directory)
            try edit(&item)
            item.updatedAt = Date()
            try SessionFiles.save(item, in: directory)
            return item
        }
        if saved { metadata.adopt(item, for: key) }
    }

    /// Calls back once no automatic delivery is unfinished, so quitting does not abandon the requested format.
    func finishDeliveries(_ done: @escaping @MainActor () -> Void) {
        Task {
            while processing.hasDelivery { try? await Task.sleep(for: .milliseconds(50)) }
            done()
        }
    }

    func noteLibraryChanged() { libraryRevision += 1 }

    static func stem(_ audio: URL) -> String {
        audio.deletingPathExtension().lastPathComponent
    }

    static func availableName(stem: String, extension ext: String, in directory: URL) -> URL {
        for number in 1...100 {
            let suffix = number == 1 ? "" : " (\(number))"
            let candidate = directory.appendingPathComponent(SessionNaming.fit(stem, suffix: suffix + "." + ext))
            if !FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        }
        return directory.appendingPathComponent(SessionNaming.fit(stem, suffix: " (\(UUID().uuidString.prefix(8))).\(ext)"))
    }

    var deliveryState: ProcessingQueue.State? {
        deliveryJob.flatMap { id in processing.jobs.first { $0.id == id }?.state }
    }

    func clear() {
        guard state.apply(.clear) else { return }
        result = nil
        live = nil
        recordingFormat = nil
        recordingStart = nil
        recorderTelemetry.suspend()
        menuElapsed.update(0)
        exportError = nil
        sessionName = ""
        activeSource = nil
        activeMarkers = []
        deliveryJob = nil
    }

    func chooseDirectory() {
        guard !phase.isBusy else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Choose Folder"
        panel.directoryURL = directory
        panel.begin { [weak self] reply in
            guard reply == .OK, let self, let url = panel.url, !self.phase.isBusy else { return }
            self.directory = url
            UserDefaults.standard.set(url, forKey: "RecordingDirectory")
            self.storage = nil
            self.monitorCapacity()
        }
    }

    func exportDiagnostics() {
        guard let result else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "VoxTap-\(result.manifest.id.uuidString).json"
        panel.allowedContentTypes = [.json]
        panel.prompt = "Export"
        panel.begin { [weak self] reply in
            guard reply == .OK, let url = panel.url else { return }
            do { try result.manifest.write(to: url, exclusive: true) }
            catch { self?.exportError = error.localizedDescription }
        }
    }

    func openSystemSettings() {
        if let settings = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.systempreferences") {
            NSWorkspace.shared.open(settings)
        }
    }

    @objc nonisolated private func willSleep() {
        handleInterruption("Recording stopped because the Mac was preparing to sleep.")
    }

    @objc nonisolated private func didWake() {
        handleInterruption("Recording was still active when the Mac woke. Continuity across sleep is unknown.")
    }

    private nonisolated func handleInterruption(_ reason: String) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { stop(reason: reason) }
        } else {
            Task { @MainActor [weak self] in self?.stop(reason: reason) }
        }
    }

    func receive(_ event: CaptureEngine.Event) {
        switch event {
        case .started: state.apply(.started)
        case .live(let snapshot):
            live = snapshot
            if recordingFormat == nil { recordingFormat = snapshot.format }
            if recordingStart == nil, let started = snapshot.startedAt { recordingStart = started }
            menuElapsed.update(snapshot.duration)
            if captureUIVisible { recorderTelemetry.update(snapshot) }
        case .finalizing: state.apply(.stop)
        case .finished(let result):
            self.result = result
            draft = nil
            activeSource = nil
            if preferences.reuseTitle != true, result.audioURL != nil { sessionName = "" }
            recorderTelemetry.suspend()
            restartRequired = result.manifest.restartRequired
            state.apply(result.manifest.finishedNormally ? .complete : .fail)
            processing.resume()
            let configuration = activeDelivery
            activeDelivery = nil
            deleteOriginalOverride = nil
            if let audio = result.audioURL, let identity = result.audioIdentity, configuration?.automatic == true,
               result.manifest.finishedNormally, result.manifest.containerFinalized {
                enqueueDelivery(audio, session: result.manifest.id, title: activeTitleForResult(result),
                                format: configuration?.format,
                                deleteOriginal: result.manifest.status == .complete && configuration?.deleteOriginal == true,
                                flacLevel: configuration?.flacLevel, sourceIdentity: identity)
            }
            onSettled?()
            onSettled = nil
        }
    }
}
