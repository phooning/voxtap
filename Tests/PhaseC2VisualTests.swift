import AppKit
import AudioToolbox
import SwiftUI
import XCTest
@testable import voxtap

/// Renders the Phase C.2 interfaces in native windows from disposable synthetic recordings, and
/// measures processing throughput. Both are opt in: set VOXTAP_SCREENSHOT_DIR or VOXTAP_C2_BENCH_DIR
/// (with the TEST_RUNNER_ prefix when running through xcodebuild).
final class ProcessingVisualTests: XCTestCase {
    @MainActor
    func testRenderProcessingScreenshots() async throws {
        guard let path = ProcessInfo.processInfo.environment["VOXTAP_SCREENSHOT_DIR"] else {
            throw XCTSkip("Run explicitly with VOXTAP_SCREENSHOT_DIR to render the native processing windows.")
        }
        let output = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let fixture = try c2Fixture()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let defaults = UserDefaults.standard
        let saved = defaults.data(forKey: "PhaseCPreferences")
        defer { if let saved { defaults.set(saved, forKey: "PhaseCPreferences") } else { defaults.removeObject(forKey: "PhaseCPreferences") } }

        // A 12-second synthetic stereo conversation-like signal with level changes and a loud passage.
        let rate = 48_000.0, frames = 576_000
        var values = [Float](repeating: 0, count: frames * 2)
        for frame in 0..<frames {
            let time = Double(frame) / rate
            let phrase = (frame / 24_000) % 5 == 4 ? 0.02 : abs(sin(1.3 * time)) * 0.7 + 0.05
            values[frame * 2] = Float(sin(time * 2 * .pi * 220) * phrase)
            values[frame * 2 + 1] = Float(sin(time * 2 * .pi * 330) * phrase * 0.8)
        }
        let id = UUID()
        let audio = SessionFiles.url(fixture, id, ".caf")
        try c2WritePCM(audio, format: c2Float(), bytes: c2FloatBytes(values))
        var item = SessionMetadata(sessionID: id, title: "Design review call", source: "Synthetic test source")
        item.notes = "Keep the decision summary between the two markers."
        item.tags = ["review"]
        item.addMarker(frame: 96_000)
        item.addMarker(frame: 432_000)
        item.audioIdentity = RecordingIdentity.read(audio)
        item.audioFilename = audio.lastPathComponent
        try SessionFiles.save(item, in: fixture)
        try Data("{\"id\":\"\(id)\",\"target\":{\"name\":\"Synthetic test source\"},\"format\":{\"sampleRate\":48000,\"channelCount\":2,\"bitsPerChannel\":32,\"sampleRepresentation\":\"Float32\"},\"status\":\"complete\",\"duration\":12}".utf8)
            .write(to: SessionFiles.url(fixture, id, ".json"))

        let controller = AppController(recordingDirectory: fixture)
        controller.sessionName = "Design review call"
        controller.preferences.deliveryFormat = .flac24
        await controller.refresh()
        try await render(ContentView(controller: controller), size: NSSize(width: 920, height: 720),
                         to: output.appendingPathComponent("C2-Recorder-Output-Format.png"))
        try await render(RecorderSettings(controller: controller, tab: "output"), size: NSSize(width: 570, height: 400),
                         to: output.appendingPathComponent("C2-Settings-Output.png"))

        // Workflow B: a finished recording with a delivery conversion completed by the real queue.
        let manifest = Self.manifest(id: id, frames: UInt64(frames), audio: audio)
        let result = SessionResult(manifest: manifest, audioURL: audio, manifestURL: nil, audioIdentity: RecordingIdentity.read(audio))
        controller.enqueueDelivery(audio, session: id, title: item.title)
        try await waitUntil { if case .complete = controller.deliveryState { true } else { false } }
        try await render(CompletionReview(controller: controller, result: result, review: {}).padding(16),
                         size: NSSize(width: 720, height: 330), to: output.appendingPathComponent("C2-Completion-Review.png"))

        let entries = try RecordingLibrary.scan(fixture)
        let source = try XCTUnwrap(entries.first { $0.metadata?.sessionID == id })
        let subject = try XCTUnwrap(ProcessingSubject(entry: source, controller: controller))
        try await render(TrimEditor(subject: subject, controller: controller, initialRange: 96_000..<432_000) { _ in },
                         size: NSSize(width: 900, height: 690), to: output.appendingPathComponent("C2-Trim-Editor.png"))
        try await render(ConvertSheet(subject: subject, controller: controller) { _ in },
                         size: NSSize(width: 560, height: 520), to: output.appendingPathComponent("C2-Convert-Format.png"))

        // Workflow C: a trimmed derivative saved as a new recording, then the library and its provenance.
        let (_, derived, _) = try Derivation.saveAsNew(source: audio, sourceMetadata: item, sourceStatus: "complete",
                                                       captureNotes: [], range: 96_000..<432_000, format: .flac24,
                                                       title: "Design review call — Trimmed", directory: fixture)
        let other = UUID()
        let otherAudio = SessionFiles.url(fixture, other, ".caf")
        try c2WritePCM(otherAudio, format: c2Float(), bytes: c2FloatBytes(Array(values.prefix(480_000))))
        var otherItem = SessionMetadata(sessionID: other, title: "Interview take 2", source: "Synthetic test source")
        otherItem.audioIdentity = RecordingIdentity.read(otherAudio)
        otherItem.audioFilename = otherAudio.lastPathComponent
        try SessionFiles.save(otherItem, in: fixture)

        let library = AppController(recordingDirectory: fixture)
        library.showLibrary = true
        library.setWindowVisible(true)
        try await render(RecordingLibraryView(controller: library, requested: derived.sessionID)
            .background(WindowVisibility { library.setWindowVisible($0) }), size: NSSize(width: 1_100, height: 780),
                         to: output.appendingPathComponent("C2-Library-Derivative.png"),
                         ensureVisible: { library.setWindowVisible(true) })
        try await render(RecordingLibraryView(controller: library, requested: id)
            .background(WindowVisibility { library.setWindowVisible($0) }), size: NSSize(width: 1_100, height: 780),
                         to: output.appendingPathComponent("C2-Library-Renditions.png"),
                         ensureVisible: { library.setWindowVisible(true) })
        let scanned = try RecordingLibrary.scan(fixture).filter { $0.metadata?.sessionID != derived.sessionID }
        try await render(BatchConvertSheet(entries: scanned, controller: library) {},
                         size: NSSize(width: 520, height: 400), to: output.appendingPathComponent("C2-Batch-Convert.png"))

        // Batch progress with real jobs: pause the queue so the screenshot shows the queued state honestly.
        let batch = UUID()
        library.processing.pause()
        for entry in scanned {
            guard let url = entry.audio else { continue }
            let request = AudioProcessingRequest(source: url, format: .flac16,
                                                 destination: fixture.appendingPathComponent("Batch \(entry.id).flac"))
            _ = library.processing.enqueue(request, title: entry.metadata?.titleForDisplay ?? "Recording", kind: .batch, batch: batch)
        }
        library.processing.resume()
        try await waitUntil { library.processing.jobs.allSatisfy { if case .complete = $0.state { true } else { false } } }
        try await render(BatchProgressView(controller: library, batch: batch).padding(16),
                         size: NSSize(width: 560, height: 200), to: output.appendingPathComponent("C2-Batch-Progress.png"))
        library.setWindowVisible(false)
        controller.setWindowVisible(false)
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<600 where !condition() { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertTrue(condition())
    }

    static func manifest(id: UUID, frames: UInt64, audio: URL) -> SessionManifest {
        let pcm = try! NativePCM(c2Float())
        let format = FormatDetails(pcm)
        var writer = WriterStats()
        writer.framesWritten = frames
        writer.framesDequeued = frames
        writer.closed = true
        writer.peak = 0.74
        writer.sessionPeak = 0.74
        let size = (try? FileManager.default.attributesOfItem(atPath: audio.path)[.size] as? Int64) ?? nil
        return SessionManifest(schemaVersion: 2, id: id,
                               target: CaptureTarget(name: "Synthetic test source", bundleID: nil, processes: []),
                               attemptedAt: Date(), startedAt: Date(), endedAt: Date(), format: format,
                               capture: CaptureStats(), writer: writer, duration: Double(frames) / 48_000,
                               unconfirmedFrames: 0, dequeuedUnconfirmedFrames: 0, effectiveBufferSeconds: nil,
                               sampleContinuityObserved: true, accountingStable: true, startLatencySeconds: nil,
                               wallCaptureSeconds: nil, finalizationSeconds: 0.02,
                               fileVerification: CAFVerification(storedFrames: frames, audioBytes: frames * 8,
                                                                 fileBytes: size ?? 0, format: format),
                               restartRequired: false, diagnosticsError: nil, formatChanges: 0,
                               outputFilename: audio.lastPathComponent, outputBytes: size, status: .complete,
                               errors: [], warnings: [])
    }

    @MainActor
    private func render<V: View>(_ content: V, size: NSSize, to url: URL, ensureVisible: () -> Void = {}) async throws {
        let view = NSHostingView(rootView: content.frame(width: size.width, height: size.height)
            .background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "VoxTap"
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = view
        window.setContentSize(size)
        window.center()
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.contentView = nil }
        try await Task.sleep(for: .milliseconds(250))
        ensureVisible()
        try await Task.sleep(for: .milliseconds(1_200))
        view.layoutSubtreeIfNeeded()
        let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        let data = try XCTUnwrap(image.representation(using: .png, properties: [:]))
        try data.write(to: url, options: .atomic)
    }
}

final class ProcessingBenchmarkTests: XCTestCase {
    private struct Measurement: Codable {
        let name: String
        let run: Int
        let sourceSeconds: Double
        let outputSeconds: Double
        let seconds: Double
        let verificationSeconds: Double
        let realtimeFactor: Double
        let inputMiBPerSecond: Double
        let outputBytes: Int64
        let sourceBytes: Int64
        let peakFootprintMiB: Double
        let footprintGrowthMiB: Double
        let saturated: UInt64
    }

    func testMeasureProcessingThroughput() throws {
        guard let path = ProcessInfo.processInfo.environment["VOXTAP_C2_BENCH_DIR"] else {
            throw XCTSkip("Run explicitly with VOXTAP_C2_BENCH_DIR to measure processing throughput.")
        }
        let output = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let minutes = Double(ProcessInfo.processInfo.environment["VOXTAP_C2_BENCH_MINUTES"] ?? "10") ?? 10
        let fixture = try c2Fixture()
        defer { try? FileManager.default.removeItem(at: fixture) }

        // Synthetic speech-band material: two partials with a slow envelope plus low-level noise, peaking near -3 dBFS.
        let rate = 48_000.0, frames = Int(minutes * 60 * rate)
        let source = fixture.appendingPathComponent("source.caf")
        do {
            var asbd = c2Float()
            var file: AudioFileID?
            try HAL.check(AudioFileCreateWithURL(source as CFURL, kAudioFileCAFType, &asbd, [], &file), "Create benchmark CAF")
            let handle = try XCTUnwrap(file)
            defer { AudioFileClose(handle) }
            var state: UInt64 = 0x5EED
            var chunk = [Float](repeating: 0, count: 65_536 * 2)
            var written = 0
            while written < frames {
                let count = min(65_536, frames - written)
                for index in 0..<count {
                    let time = Double(written + index) / rate
                    state = state &* 6364136223846793005 &+ 1442695040888963407
                    let noise = (Double(state >> 40) / Double(1 << 24) - 0.5) * 0.01
                    let envelope = 0.35 + 0.3 * sin(0.7 * time)
                    chunk[index * 2] = Float(envelope * sin(2 * .pi * 180 * time) + 0.2 * sin(2 * .pi * 1_260 * time) * envelope + noise)
                    chunk[index * 2 + 1] = Float(envelope * sin(2 * .pi * 240 * time) + noise)
                }
                var packets = UInt32(count)
                try chunk.withUnsafeBytes {
                    try HAL.check(AudioFileWritePackets(handle, false, UInt32(count * 8), nil, Int64(written), &packets,
                                                        $0.baseAddress!), "Write benchmark CAF")
                }
                written += count
            }
        }
        let sourceBytes = Self.size(source)
        let flacSource = fixture.appendingPathComponent("source24.flac")
        _ = try AudioProcessor.process(AudioProcessingRequest(source: source, format: .flac24, destination: flacSource))
        let wav24Source = fixture.appendingPathComponent("source24.wav")
        _ = try AudioProcessor.process(AudioProcessingRequest(source: source, format: .wav24, destination: wav24Source))

        let quarter = UInt64(frames / 4)
        let cases: [(String, URL, AudioOutputFormat, Range<UInt64>?)] = [
            ("CAF Float32 → WAV Float32 (exact)", source, .wav, nil),
            ("CAF Float32 → WAV 24-bit", source, .wav24, nil),
            ("CAF Float32 → FLAC 24-bit (level 5)", source, .flac24, nil),
            ("CAF Float32 → FLAC 16-bit (level 5)", source, .flac16, nil),
            ("CAF Float32 → ALAC 24-bit", source, .alac, nil),
            ("FLAC 24-bit → WAV 24-bit (decode)", flacSource, .wav24, nil),
            ("WAV 24-bit → FLAC 24-bit (exact)", wav24Source, .flac24, nil),
            ("Trim only, middle half, CAF → CAF", source, .caf, quarter..<(quarter * 3)),
            ("Trim + convert, middle half, CAF → FLAC 24-bit", source, .flac24, quarter..<(quarter * 3)),
        ]
        var results: [Measurement] = []
        for run in 1...2 {
            for (name, input, format, range) in cases {
                let destination = fixture.appendingPathComponent("out-\(run)-\(results.count).\(format.suffix)")
                let baseline = Self.footprint()
                let sampler = FootprintSampler()
                sampler.start()
                let result = try AudioProcessor.process(AudioProcessingRequest(source: input, frameRange: range, format: format,
                                                                               destination: destination))
                let peak = sampler.stop()
                XCTAssertEqual(result.verification.level, "full")
                let inputSeconds = Double(result.outputFrames) / rate
                let inputBytes = Double(result.outputFrames) * Double(Self.frameBytes(input))
                results.append(Measurement(name: name, run: run, sourceSeconds: Double(frames) / rate,
                                           outputSeconds: inputSeconds, seconds: result.seconds,
                                           verificationSeconds: result.verificationSeconds,
                                           realtimeFactor: inputSeconds / result.seconds,
                                           inputMiBPerSecond: inputBytes / result.seconds / 1_048_576,
                                           outputBytes: result.outputBytes, sourceBytes: Self.size(input),
                                           peakFootprintMiB: Double(peak) / 1_048_576,
                                           footprintGrowthMiB: Double(Int64(peak) - Int64(baseline)) / 1_048_576,
                                           saturated: result.counters.saturatedSamples))
                try? FileManager.default.removeItem(at: destination)
            }
        }
        // Waveform overview of the FLAC source exercises the decode path used by the library.
        let decodeStart = ContinuousClock.now
        let reader = try AudioReader(flacSource)
        var buffer = [UInt8](repeating: 0, count: 8_192 * Int(reader.format.asbd.mBytesPerFrame))
        var position: UInt64 = 0
        while position < reader.frames {
            let count = Int(min(8_192, reader.frames - position))
            try buffer.withUnsafeMutableBytes { _ = try reader.read(from: position, count: count, into: $0.baseAddress!) }
            position += UInt64(count)
        }
        let decodeSeconds = Self.seconds(decodeStart.duration(to: .now))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        struct Report: Codable {
            let minutes: Double
            let sourceBytes: Int64
            let flacSourceBytes: Int64
            let wav24SourceBytes: Int64
            let flacDecodeSeconds: Double
            let measurements: [Measurement]
        }
        try encoder.encode(Report(minutes: minutes, sourceBytes: sourceBytes, flacSourceBytes: Self.size(flacSource),
                                  wav24SourceBytes: Self.size(wav24Source), flacDecodeSeconds: decodeSeconds,
                                  measurements: results))
            .write(to: output.appendingPathComponent("c2-throughput.json"))
    }

    private static func frameBytes(_ url: URL) -> Int { (try? Int(AudioReader(url).format.asbd.mBytesPerFrame)) ?? 8 }
    private static func size(_ url: URL) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
    }
    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
    static func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return status == KERN_SUCCESS ? info.phys_footprint : 0
    }
}

private final class FootprintSampler: @unchecked Sendable {
    private let lock = NSLock()
    private var peak: UInt64 = 0
    private var running = true
    private var thread: Thread?

    func start() {
        peak = ProcessingBenchmarkTests.footprint()
        let thread = Thread { [self] in
            while lock.withLock({ running }) {
                let value = ProcessingBenchmarkTests.footprint()
                lock.withLock { peak = max(peak, value) }
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
        self.thread = thread
        thread.start()
    }

    func stop() -> UInt64 {
        lock.withLock { running = false }
        Thread.sleep(forTimeInterval: 0.02)
        return lock.withLock { max(peak, ProcessingBenchmarkTests.footprint()) }
    }
}
