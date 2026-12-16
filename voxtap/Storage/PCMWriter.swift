import AudioToolbox
import Foundation

// Initial setup runs on the control queue. Once started, only the writer queue touches the file.
final class PCMWriter: @unchecked Sendable {
    struct SetupError: LocalizedError {
        let ownedURL: URL
        let message: String
        var errorDescription: String? { message }
    }

    struct FileCalls: Sendable {
        var write: @Sendable (AudioFileID, UInt32, Int64, inout UInt32, UnsafeRawPointer) -> OSStatus = {
            AudioFileWritePackets($0, false, $1, nil, $2, &$3, $4)
        }
        var close: @Sendable (AudioFileID) -> OSStatus = { AudioFileClose($0) }
    }

    let url: URL
    private let calls: FileCalls
    private let format: NativePCM
    private let buffer: CaptureBuffer
    private let scratch: UnsafeMutableRawPointer
    private let queue = DispatchQueue(label: "VoxTap PCM writer", qos: .userInitiated)
    private let snapshotLock = NSLock()
    private let presentationAccess: PresentationAccess?
    private let presentation: CapturePresentation?
    private var meter: MeterBatch
    private var unpublishedMeter: MeterBatch
    private var cachedSettings: PresentationAccess.Configuration?
    private var meterTime = 0.0
    private var meterRevision = -1
    private var meterReset = -1
    private var clipping: UInt32 = 0
    private var timer: DispatchSourceTimer?
    private var file: AudioFileID?
    private var stats = WriterStats()
    private var published = WriterStats()

    init(url: URL, format: NativePCM, buffer: CaptureBuffer, calls: FileCalls = FileCalls(), presentationAccess: PresentationAccess? = nil) throws {
        self.url = url
        self.format = format
        self.buffer = buffer
        self.calls = calls
        self.presentationAccess = presentationAccess
        self.presentation = presentationAccess.map { _ in CapturePresentation(format) }
        cachedSettings = presentationAccess?.current()
        meter = MeterBatch(channels: presentationAccess == nil ? 0 : format.channels)
        unpublishedMeter = meter
        var fileFormat = format.fileASBD
        var created: AudioFileID?
        do {
            try HAL.check(AudioFileCreateWithURL(url as CFURL, kAudioFileCAFType, &fileFormat, [], &created),
                          "Create in-progress CAF")
            guard let created else { throw CaptureError("AudioToolbox returned no CAF file.") }
            let actual = try CAFVerification.property(created, kAudioFilePropertyDataFormat, AudioStreamBasicDescription())
            let expected = try NativePCM(format.fileASBD)
            guard expected.matches(actual) else {
                throw CaptureError("CAF cannot store this PCM format without conversion.")
            }
            guard let scratch = malloc(buffer.maxPacket * format.frameBytes) else {
                throw CaptureError("Allocate the writer packet scratch space.")
            }
            self.scratch = scratch
            file = created
        } catch {
            guard let created else { throw error }
            let status = calls.close(created)
            // Preserve the in-progress file for inspection, including when closing fails.
            let message: String
            if status == noErr { message = error.localizedDescription }
            else {
                let cleanup = CaptureError("Close CAF after setup failure", status: status)
                message = "\(error.localizedDescription) · \(cleanup.localizedDescription)"
            }
            throw SetupError(ownedURL: url, message: message)
        }
    }

    func start() {
        queue.async { [weak self] in
            guard let self else { return }
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(25), leeway: .milliseconds(5))
            timer.setEventHandler { [weak self] in self?.drain(limit: 256) }
            self.timer = timer
            timer.resume()
        }
    }

    func snapshot() -> WriterStats {
        snapshotLock.withLock { published }
    }

    func visuals(writer: WriterStats) -> CaptureVisuals? {
        guard let settings = presentationAccess?.current(), settings.waveform, let seconds = settings.seconds else { return nil }
        return presentation?.snapshot(seconds: seconds, end: writer.framesWritten)
    }

    private func drain(limit: Int) {
        guard let file, stats.fileError == nil else { return }
        var packet = VTPacket()
        var sumSquares: Double = 0
        var measuredSamples: UInt64 = 0
        var peak: Double = 0
        if let latest = presentationAccess?.writerConfiguration() { cachedSettings = latest }
        let settings = cachedSettings
        let visualBudget = ContinuousClock.now + .milliseconds(2)
        let bufferBusy = settings?.seconds != nil &&
            vt_ring_metrics(buffer.pointer).queuedFrames > UInt64(format.rate * 0.15)
        let waveformRequested = settings?.seconds != nil && settings?.waveform == true
        let visible = waveformRequested && !bufferBusy ? presentation : nil
        if waveformRequested, stats.waveformFramesSkipped == nil { stats.waveformFramesSkipped = 0 }
        if presentationAccess != nil { meter.clear() }
        if let settings {
            if meterReset != settings.reset {
                clipping = 0
                meterReset = settings.reset
                unpublishedMeter.clear()
            }
            if meterRevision != settings.revision {
                meterRevision = settings.revision
                unpublishedMeter.clear()
            }
        }

        for _ in 0..<limit {
            guard vt_ring_read(buffer.pointer, scratch, &packet) else { break }
            stats.framesDequeued += UInt64(packet.frames)
            if packet.time.mFlags.contains(.hostTimeValid), packet.time.mHostTime != 0 {
                let now = AudioGetCurrentHostTime()
                if now >= packet.time.mHostTime {
                    let delay = Double(AudioConvertHostTimeToNanos(now - packet.time.mHostTime)) / 1e9
                    stats.maximumDrainDelaySeconds = max(stats.maximumDrainDelaySeconds ?? 0, delay)
                }
            }
            let endFrame = stats.framesWritten + UInt64(packet.frames)
            guard endFrame <= UInt64(Int64.max) / UInt64(format.frameBytes) else {
                stats.fileError = "The CAF packet offset exceeds the supported signed 64-bit file extent."
                break
            }
            var written = packet.frames
            let status = calls.write(file, packet.frames * UInt32(format.frameBytes),
                                     Int64(stats.framesWritten), &written, scratch)
            if written <= packet.frames, status == noErr {
                stats.framesWritten += UInt64(written)
                if written != 0 {
                    var visualized = false
                    if let visible, ContinuousClock.now < visualBudget {
                        visualized = visible.append(scratch, frames: written, position: stats.framesWritten - UInt64(written),
                                                    timestamp: packet.time)
                    }
                    if waveformRequested && !visualized { stats.waveformFramesSkipped? += UInt64(written) }
                    let signal = meter.channels.withUnsafeMutableBufferPointer { peaks in
                        vt_pcm_measure_channels(scratch, written, UInt32(format.channels), UInt32(format.sampleBytes),
                                                format.isFloat, format.isBigEndian,
                                                peaks.isEmpty ? nil : peaks.baseAddress)
                    }
                    peak = max(peak, signal.peak)
                    sumSquares += signal.sumSquares
                    measuredSamples += UInt64(written) * UInt64(format.channels) - signal.nonfiniteSamples
                    stats.silentFrames += UInt64(signal.silentFrames)
                    stats.nonfiniteSamples += signal.nonfiniteSamples
                }
            }
            if status != noErr || written != packet.frames {
                stats.fileError = CaptureError("CAF write failed or wrote a partial PCM packet",
                                               status: status == noErr ? nil : status).localizedDescription
                break
            }
        }
        if measuredSamples > 0 {
            stats.peak = peak
            stats.sessionPeak = max(stats.sessionPeak, peak)
            stats.rms = sqrt(sumSquares / Double(measuredSamples))
            stats.meterAvailable = true
        } else {
            stats.peak = 0
            stats.rms = 0
            stats.meterAvailable = false
        }
        if let settings, measuredSamples > 0 {
            for index in meter.channels.indices where meter.channels[index].clipped {
                clipping |= UInt32(1) << index
            }
            if settings.seconds != nil {
                meter.sumSquares = sumSquares
                meter.sampleCount = measuredSamples
                unpublishedMeter.merge(meter)
                meterTime = visualizationTime()
            }
        }
        if let presentationAccess, let settings, settings.seconds != nil, unpublishedMeter.sampleCount > 0,
           presentationAccess.publish(unpublishedMeter, at: meterTime, peak: stats.sessionPeak,
                                      clipping: clipping, reset: meterReset, revision: meterRevision) {
            unpublishedMeter.clear()
        }
        snapshotLock.withLock { published = stats }
    }

    func finish(drainPending: Bool = true, _ completion: @escaping @Sendable (WriterStats) -> Void) {
        queue.async {
            self.timer?.cancel()
            self.timer = nil
            // HAL is quiescent, so only packets accepted before Stop can be in this loop.
            while drainPending && vt_ring_metrics(self.buffer.pointer).queuedFrames > 0 && self.stats.fileError == nil {
                self.drain(limit: 256)
            }
            if let file = self.file {
                self.file = nil
                let status = self.calls.close(file)
                self.stats.closed = status == noErr
                if status != noErr {
                    let message = CaptureError("Close in-progress CAF", status: status).localizedDescription
                    self.stats.fileError = [self.stats.fileError, message].compactMap { $0 }.joined(separator: " · ")
                }
            }
            completion(self.stats)
        }
    }

    deinit {
        timer?.cancel()
        if let file { AudioFileClose(file) }
        free(scratch)
    }
}
