import CoreAudio
import Foundation
import OSLog

// Session references and HAL resource ownership are confined to the serial control queue.
final class CaptureEngine: @unchecked Sendable {
    enum Event: Sendable {
        case started
        case live(LiveCapture)
        case finalizing
        case finished(SessionResult)
    }

    enum FaultPoint: Sendable { case ringAllocation, fileCreation, finalRename, manifest }

    typealias Report = @MainActor @Sendable (Event) -> Void

    private final class Session {
        let id: UUID
        let attemptedAt = Date()
        let attemptedClock = ContinuousClock.now
        let liveDelivery = LiveDelivery()
        var startedClock: ContinuousClock.Instant?
        var stopClock: ContinuousClock.Instant?
        var drainDeadline: ContinuousClock.Instant?
        var accountingStable = true
        var restartRequired = false
        let draft: RecordingDraft?
        let presentation: PresentationAccess?
        let target: CaptureTarget
        let directory: URL
        let report: Report
        let hardware: any CaptureHardware
        var format: NativePCM?
        var buffer: CaptureBuffer?
        var writer: PCMWriter?
        var ownedSetupFile: URL?
        var timer: DispatchSourceTimer?
        var start: Date?
        var end: Date?
        var formatChanges = 0
        var errors: [String] = []
        var warnings: [String] = []
        var healthTicks = 0
        var lastFrames: UInt64 = 0
        var lastProgress = ContinuousClock.now
        var outputRunning = false
        /// Set once, when the first finish request wins. A later click on Stop cannot relabel a failure.
        var termination: SessionManifest.Termination?
        var aborted = false

        init(id: UUID, target: CaptureTarget, directory: URL, hardware: any CaptureHardware,
             draft: RecordingDraft?, presentation: PresentationAccess?, report: @escaping Report) {
            self.id = id
            self.target = target
            self.directory = directory
            self.report = report
            self.hardware = hardware
            self.draft = draft
            self.presentation = presentation
        }

        func file(_ suffix: String) -> URL {
            directory.appendingPathComponent("VoxTap-\(id.uuidString)\(suffix)", isDirectory: false)
        }
    }

    private final class LiveDelivery: @unchecked Sendable {
        private let lock = NSLock()
        private var latest: LiveCapture?

        func submit(_ snapshot: LiveCapture, to report: @escaping Report) {
            let schedule = lock.withLock {
                let schedule = latest == nil
                latest = snapshot
                return schedule
            }
            guard schedule else { return }
            DispatchQueue.main.async {
                let current = self.lock.withLock {
                    let current = self.latest
                    self.latest = nil
                    return current
                }
                if let current { report(.live(current)) }
            }
        }
    }

    private struct Request {
        let id: UUID
        var buffer: CaptureBuffer?
        var stopRequested = false
        var stopReason: String?
    }

    private let requestLock = NSLock()
    private var request: Request?
    private var restartRequired = false
    private let control = DispatchQueue(label: "VoxTap capture control", qos: .userInitiated)
    private let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "VoxTap", category: "Capture")
    private var session: Session?
    private let makeHardware: @Sendable () -> any CaptureHardware

    private let fileCalls: PCMWriter.FileCalls
    private let checkpoint: @Sendable (FaultPoint) throws -> Void
    private let quiescenceTimeout: Duration

    init(fileCalls: PCMWriter.FileCalls = .init(), quiescenceTimeout: Duration = .seconds(2),
         checkpoint: @escaping @Sendable (FaultPoint) throws -> Void = { _ in },
         makeHardware: @escaping @Sendable () -> any CaptureHardware = { ProcessTap() }) {
        self.fileCalls = fileCalls
        self.quiescenceTimeout = quiescenceTimeout
        self.checkpoint = checkpoint
        self.makeHardware = makeHardware
    }

    @discardableResult
    func start(target: CaptureTarget, directory: URL, draft: RecordingDraft? = nil,
               presentation: PresentationAccess? = nil, report: @escaping Report) -> Bool {
        requestLock.withLock {
            guard request == nil, !restartRequired else { return false }
            let request = Request(id: draft?.id ?? UUID())
            self.request = request
            control.async {
                let recording = Session(id: request.id, target: target, directory: directory,
                                        hardware: self.makeHardware(), draft: draft, presentation: presentation, report: report)
                self.session = recording
                self.prepare(recording)
            }
            return true
        }
    }

    func stop(reason: String? = nil) {
        requestLock.withLock {
            guard let request, !request.stopRequested else { return }
            self.request?.stopRequested = true
            self.request?.stopReason = reason
            // Close the producer immediately, including while HAL is inside AudioDeviceStart.
            if let buffer = request.buffer { vt_ring_close(buffer.pointer) }
            let id = request.id
            control.async {
                guard let recording = self.session, recording.id == id else { return }
                self.finish(recording)
            }
        }
    }

    private var stopWasRequested: Bool {
        requestLock.withLock { request?.stopRequested == true }
    }

    private func prepare(_ recording: Session) {
        do {
            try FileManager.default.createDirectory(at: recording.directory, withIntermediateDirectories: true)
            guard !stopWasRequested else { finish(recording); return }
            let format = try recording.hardware.create(for: recording.target)
            recording.format = format
            if let warning = recording.hardware.formatWarning { recording.warnings.append(warning) }
            guard format.matches(try recording.hardware.deviceFormat()) else {
                throw CaptureError("The aggregate input format differs from the tap. Capture would require conversion.")
            }
            let deviceFrames = try recording.hardware.bufferFrameSize()
            try checkpoint(.ringAllocation)
            let buffer = try CaptureBuffer(format: format, deviceFrames: deviceFrames)
            recording.buffer = buffer
            let accepted = requestLock.withLock {
                guard request?.stopRequested == false else { return false }
                request?.buffer = buffer
                return true
            }
            guard accepted else { finish(recording); return }
            try checkpoint(.fileCreation)
            let writer = try PCMWriter(url: recording.file(".inprogress.caf"), format: format,
                                       buffer: buffer, calls: fileCalls, presentationAccess: recording.presentation)
            recording.writer = writer
            let stagedIdentity = RecordingIdentity.read(writer.url)
            recording.draft?.update {
                $0.audioFilename = writer.url.lastPathComponent
                $0.audioIdentity = stagedIdentity
            }
            try recording.hardware.register(buffer)

            let sessionID = recording.id
            let warning = recording.hardware.watchFormat(on: control) { [weak self] in
                guard let self, let recording = self.session, recording.id == sessionID, recording.end == nil else { return }
                // The notification itself is evidence of a format transition, even if the
                // ASBD has switched back by the time the control queue reads it.
                recording.formatChanges += 1
                self.fail(recording, "Core Audio notified a tap format change. Start a new recording.")
            }
            if let warning { recording.warnings.append(warning) }

            guard !stopWasRequested else { finish(recording); return }
            writer.start()
            try recording.hardware.start()
            let start = Date()
            recording.start = start
            recording.draft?.update { $0.createdAt = start }
            recording.startedClock = .now
            guard !stopWasRequested else { finish(recording); return }
            recording.lastProgress = .now
            recording.outputRunning = recording.target.processes.contains { $0.isRunningOutput }
            emit(.started, to: recording)
            log.info("Started session \(recording.id.uuidString, privacy: .public)")

            let timer = DispatchSource.makeTimerSource(queue: control)
            timer.schedule(deadline: .now(), repeating: .milliseconds(100), leeway: .milliseconds(15))
            timer.setEventHandler { [weak self] in self?.tick() }
            recording.timer = timer
            timer.resume()
        } catch {
            recording.ownedSetupFile = (error as? PCMWriter.SetupError)?.ownedURL
            recording.aborted = true
            recording.errors.append(error.localizedDescription)
            finish(recording)
        }
    }

    private func tick() {
        guard let recording = session, recording.end == nil, let buffer = recording.buffer,
              let format = recording.format, let writer = recording.writer else { return }
        let writerStats = writer.snapshot()
        let capture = CaptureStats(vt_ring_metrics(buffer.pointer))

        recording.healthTicks += 1
        if recording.healthTicks == 5 {
            recording.healthTicks = 0
            let hardware = recording.hardware
            guard hardware.isAlive else {
                fail(recording, "The capture device became unavailable.")
                return
            }
            do { try recording.target.processes.forEach { try $0.validateCurrent() } }
            catch {
                fail(recording, "A selected audio process exited or disconnected. \(error.localizedDescription)")
                return
            }
            do { try hardware.verifyRoute() }
            catch {
                fail(recording, error.localizedDescription)
                return
            }
            checkFormats(recording)
            guard recording.end == nil else { return }
            recording.outputRunning = recording.target.processes.contains { $0.isRunningOutput }

            if !recording.outputRunning || recording.lastFrames != capture.framesReceived {
                recording.lastProgress = .now
            }
            recording.lastFrames = capture.framesReceived
            if recording.outputRunning && recording.lastProgress.duration(to: .now) > .seconds(8) {
                fail(recording, "The selected process reports audio output, but Core Audio delivered no valid PCM for eight seconds. Check system audio permission and the audio route.")
                return
            }
        }

        if let error = writerStats.fileError {
            fail(recording, error)
        } else if capture.invalidLayouts > 0 {
            fail(recording, "The audio callback layout no longer matches the negotiated PCM format.")
        } else {
            recording.liveDelivery.submit(LiveCapture(format: FormatDetails(format), capture: capture, writer: writerStats,
                                                        targetOutputRunning: recording.outputRunning,
                                                        formatWarning: recording.hardware.formatWarning,
                                                        startedAt: recording.start, visuals: writer.visuals(writer: writerStats)),
                                          to: recording.report)
        }
    }

    private func checkFormats(_ recording: Session) {
        guard let format = recording.format else { return }
        do {
            guard format.matches(try recording.hardware.currentFormat()),
                  format.matches(try recording.hardware.deviceFormat()) else {
                recording.formatChanges += 1
                fail(recording, "The tap or aggregate device changed its PCM format. Start a new recording for the new format.")
                return
            }
        } catch {
            fail(recording, "Core Audio stopped reporting the capture format. \(error.localizedDescription)")
        }
    }

    private func fail(_ recording: Session, _ reason: String) {
        recording.errors.append(reason)
        recording.aborted = true
        finish(recording)
    }

    private func finish(_ recording: Session) {
        guard recording.end == nil else { return }
        recording.end = Date()
        recording.stopClock = .now
        recording.drainDeadline = .now + quiescenceTimeout
        let (requested, reason) = requestLock.withLock { (request?.stopRequested == true, request?.stopReason) }
        if let reason { recording.errors.append(reason) }
        recording.termination = requested && reason == nil && !recording.aborted ? .user : .interrupted
        recording.timer?.cancel()
        recording.timer = nil
        emit(.finalizing, to: recording)
        if let buffer = recording.buffer { vt_ring_close(buffer.pointer) }

        _ = recording.hardware.detachCallback()
        recording.errors += recording.hardware.stop()
        drainWhenQuiescent(recording.id)
    }

    private func drainWhenQuiescent(_ id: UUID) {
        guard let recording = session, recording.id == id else { return }
        let detached = recording.hardware.detachCallback()
        let ringQuiet = recording.buffer.map { vt_ring_quiescent($0.pointer) } ?? true
        let stable = detached && ringQuiet
        if stable {
            let cleanup = recording.hardware.destroy()
            recording.errors += cleanup
            recording.restartRequired = !cleanup.isEmpty || recording.hardware.hasRegisteredIOProc
        } else if let deadline = recording.drainDeadline, ContinuousClock.now < deadline {
            control.asyncAfter(deadline: .now() + .milliseconds(2)) { self.drainWhenQuiescent(id) }
            return
        } else {
            recording.accountingStable = false
            recording.restartRequired = true
            recording.buffer?.quarantine()
            recording.hardware.quarantineOwnership()
            recording.errors.append("Callback quiescence timed out. The ring and HAL resources are quarantined until VoxTap exits.")
        }
        if recording.restartRequired {
            recording.warnings.append("Restart VoxTap before making another recording.")
        }
        if let writer = recording.writer {
            writer.finish(drainPending: stable) { stats in
                self.control.async {
                    guard let recording = self.session, recording.id == id else { return }
                    self.finalize(recording, writerStats: stats)
                }
            }
        } else {
            finalize(recording, writerStats: WriterStats())
        }
    }

    private func finalize(_ recording: Session, writerStats: WriterStats) {
        let capture = recording.buffer.map {
            CaptureStats(vt_ring_metrics($0.pointer), sampleRate: recording.format?.rate)
        } ?? CaptureStats()
        if let error = writerStats.fileError, !recording.errors.contains(error) { recording.errors.append(error) }
        if capture.framesDropped > 0 { recording.errors.append("The bounded capture buffer rejected \(capture.framesDropped) frames.") }
        if capture.invalidLayouts > 0 { recording.errors.append("Received \(capture.invalidLayouts) invalid buffer layouts with unknown frame counts.") }
        if capture.timestampDiscontinuities > 0 { recording.errors.append("Detected \(capture.timestampDiscontinuities) sample timestamp discontinuities.") }
        if capture.hostTimeRegressions > 0 { recording.errors.append("Host timestamps repeated or moved backward \(capture.hostTimeRegressions) times.") }
        if capture.overlappingCallbackEvidence > 0 { recording.errors.append("Concurrent IOProc entry was observed. The rejected callback frame count is unknown.") }
        if capture.callbacksWithoutSampleTime > 0 {
            recording.warnings.append("\(capture.callbacksWithoutSampleTime) callbacks lacked a usable sample timestamp.")
        }
        if capture.callbacksWithoutHostTime > 0 {
            recording.warnings.append("\(capture.callbacksWithoutHostTime) callbacks lacked a usable host timestamp.")
        }
        if writerStats.nonfiniteSamples > 0 {
            recording.warnings.append("PCM contains \(writerStats.nonfiniteSamples) non-finite samples. Their bits were preserved.")
        }
        if capture.emptyCallbacks > 0 {
            recording.warnings.append("HAL provided \(capture.emptyCallbacks) callbacks without audio payloads.")
        }
        let unconfirmedFrames = capture.framesAccepted - min(capture.framesAccepted, writerStats.framesWritten)
        let dequeuedUnconfirmed = writerStats.framesDequeued - min(writerStats.framesDequeued, writerStats.framesWritten)
        if recording.accountingStable {
            let (received, overflow) = capture.framesAccepted.addingReportingOverflow(capture.framesDropped)
            let (accepted, queueOverflow) = writerStats.framesDequeued.addingReportingOverflow(capture.queuedFrames)
            if overflow || queueOverflow || received != capture.framesReceived || accepted != capture.framesAccepted ||
                writerStats.framesWritten > writerStats.framesDequeued {
                recording.errors.append("Capture, queue and writer frame counters disagree.")
            } else if unconfirmedFrames > 0 {
                recording.errors.append("\(unconfirmedFrames) accepted frames were unconfirmed: \(capture.queuedFrames) still queued and \(dequeuedUnconfirmed) dequeued without a confirmed write.")
            }
        }
        if writerStats.framesWritten == 0 && recording.errors.isEmpty {
            recording.errors.append("No PCM was recorded. Play audio in the selected app and check VoxTap's system audio permission.")
        } else if writerStats.framesWritten > 0 && writerStats.silentFrames == writerStats.framesWritten {
            recording.warnings.append("Every written sample is zero. PCM alone cannot distinguish source silence from a zero-filled capture path. Check permission and audio routing if audio was expected.")
        }

        var audioURL: URL?
        var bytes: Int64?
        var verification: CAFVerification?
        if let pending = recording.writer?.url ?? recording.ownedSetupFile {
            if writerStats.closed, let format = recording.format {
                do {
                    let result = try CAFVerification.inspect(pending, expected: try NativePCM(format.fileASBD))
                    verification = result
                    bytes = result.fileBytes
                    if result.storedFrames != writerStats.framesWritten {
                        recording.errors.append("CAF contains \(result.storedFrames) frames and the writer confirmed \(writerStats.framesWritten).")
                    }
                } catch {
                    recording.errors.append(error.localizedDescription)
                }
            }
            do {
                if let verification, verification.storedFrames > 0, writerStats.fileError == nil, recording.accountingStable {
                    // A normal user stop can close a valid container even when capture diagnostics
                    // report gaps. Keep those errors in the manifest, not in the requested filename.
                    // Preserve the legacy suffix for abnormal termination and capture-only tools.
                    let cleanNamedFile = recording.draft != nil && recording.termination == .user && verification.storedFrames == writerStats.framesWritten
                    let suffix = recording.errors.isEmpty || cleanNamedFile ? ".caf" : ".incomplete.caf"
                    try checkpoint(.finalRename)
                    if let draft = recording.draft {
                        audioURL = try draft.publish(pending, started: recording.start ?? recording.attemptedAt, fileExtension: suffix)
                    } else {
                        let output = recording.file(suffix)
                        try moveRecordingExclusively(from: pending, to: output)
                        audioURL = output
                    }
                } else if let verification, verification.storedFrames == 0, writerStats.fileError == nil {
                    try FileManager.default.removeItem(at: pending)
                } else {
                    if FileManager.default.fileExists(atPath: pending.path) { audioURL = pending }
                    if bytes == nil, let size = try audioURL?.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                        bytes = Int64(size)
                    }
                }
            } catch {
                recording.errors.append(error.localizedDescription)
                if FileManager.default.fileExists(atPath: pending.path) { audioURL = pending }
            }
        }

        let audioIdentity = audioURL.flatMap(RecordingIdentity.read)
        let retainedAudio = audioURL != nil && (verification?.storedFrames ?? writerStats.framesWritten) > 0
        let recordedFrames = verification?.storedFrames ?? writerStats.framesWritten
        let format = recording.format
        let manifestURL = recording.file(".json")
        var manifest = SessionManifest(
            schemaVersion: 2, id: recording.id, target: recording.target, attemptedAt: recording.attemptedAt,
            startedAt: recording.start, endedAt: recording.end ?? Date(), format: format.map(FormatDetails.init),
            capture: capture, writer: writerStats, duration: format.map { Double(recordedFrames) / $0.rate } ?? 0,
            unconfirmedFrames: unconfirmedFrames, dequeuedUnconfirmedFrames: dequeuedUnconfirmed,
            effectiveBufferSeconds: format.flatMap { capture.effectiveBufferSeconds(sampleRate: $0.rate) },
            sampleContinuityObserved: recording.accountingStable && capture.sampleContinuityObserved &&
                recording.formatChanges == 0 && unconfirmedFrames == 0,
            accountingStable: recording.accountingStable,
            startLatencySeconds: recording.startedClock.map { Self.seconds(recording.attemptedClock.duration(to: $0)) },
            wallCaptureSeconds: recording.startedClock.flatMap { start in
                recording.stopClock.map { Self.seconds(start.duration(to: $0)) }
            },
            finalizationSeconds: recording.stopClock.map { Self.seconds($0.duration(to: .now)) } ?? 0,
            fileVerification: verification, restartRequired: recording.restartRequired, diagnosticsError: nil,
            formatChanges: recording.formatChanges, outputFilename: audioURL?.lastPathComponent, outputBytes: bytes,
            status: recording.errors.isEmpty && verification != nil && audioURL != nil
                ? .complete : (retainedAudio ? .incomplete : .failed),
            errors: recording.errors, warnings: recording.warnings, termination: recording.termination
        )
        var savedManifest: URL?
        do {
            try checkpoint(.manifest)
            try manifest.write(to: manifestURL, exclusive: true)
            savedManifest = manifestURL
        } catch {
            manifest.diagnosticsError = "Save session diagnostics. \(error.localizedDescription)"
        }
        log.info("Finalized session \(recording.id.uuidString, privacy: .public) with status \(manifest.status.rawValue, privacy: .public) and \(writerStats.framesWritten) confirmed frames")
        for error in manifest.errors { log.error("\(error, privacy: .private)") }
        session = nil
        requestLock.withLock {
            restartRequired = recording.restartRequired
            request = nil
        }
        let annotationsError = recording.draft?.complete(audio: audioURL, identity: audioIdentity)
        emit(.finished(SessionResult(manifest: manifest, audioURL: audioURL, manifestURL: savedManifest,
                                     audioIdentity: audioIdentity, annotationsError: annotationsError)), to: recording)
    }

    private static func seconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }

    private func emit(_ event: Event, to recording: Session) {
        let report = recording.report
        DispatchQueue.main.async { report(event) }
    }
}
