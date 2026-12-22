import AudioToolbox
import XCTest
@testable import voxtap

private func format(planar: Bool = false, sampleRate: Double = 48_000) throws -> NativePCM {
    let flags = kAudioFormatFlagsNativeFloatPacked | (planar ? kAudioFormatFlagIsNonInterleaved : 0)
    let bytes: UInt32 = planar ? 4 : 8
    return try NativePCM(AudioStreamBasicDescription(mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: flags, mBytesPerPacket: bytes, mFramesPerPacket: 1, mBytesPerFrame: bytes,
        mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0))
}

private func push(_ ring: OpaquePointer, interleaved samples: [Float], sampleTime: Double = 0,
                  validTime: Bool = true) {
    var time = AudioTimeStamp()
    time.mSampleTime = sampleTime
    time.mHostTime = 42
    time.mFlags = validTime ? [.sampleTimeValid, .hostTimeValid] : [.hostTimeValid]
    let now = time
    var output = AudioBufferList()
    var copy = samples
    copy.withUnsafeMutableBytes { bytes in
        let buffer = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress)
        let input = AudioBufferList(mNumberBuffers: 1, mBuffers: buffer)
        _ = vt_capture_io(0, [now], [input], [time], &output, [now], UnsafeMutableRawPointer(ring))
    }
}

private func push(_ ring: OpaquePointer, left: [Float], right: [Float], sampleTime: Double = 0) {
    var lhs = left
    var rhs = right
    let input = AudioBufferList.allocate(maximumBuffers: 2)
    defer { free(input.unsafeMutablePointer) }
    lhs.withUnsafeMutableBytes { l in
        rhs.withUnsafeMutableBytes { r in
            input[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(l.count), mData: l.baseAddress)
            input[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(r.count), mData: r.baseAddress)
            var time = AudioTimeStamp()
            time.mSampleTime = sampleTime
            time.mFlags = [.sampleTimeValid]
            var output = AudioBufferList()
            _ = vt_capture_io(0, [time], input.unsafePointer, [time], &output, [time], UnsafeMutableRawPointer(ring))
        }
    }
}

private func pop(_ ring: OpaquePointer, capacity: Int = 16) -> ([Float], VTPacket)? {
    var samples = [Float](repeating: 0, count: capacity)
    var packet = VTPacket()
    let read = samples.withUnsafeMutableBytes { vt_ring_read(ring, $0.baseAddress!, &packet) }
    return read ? (Array(samples.prefix(Int(packet.frames) * 2)), packet) : nil
}

private func withDirectory(_ body: (URL) async throws -> Void) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    try await body(directory)
}

final class CaptureTests: XCTestCase {
    func testVariablePacketsWrapAndPreserveSampleBits() throws {
        let ring = try XCTUnwrap(vt_ring_create(8, 8, 2, 4, false))
        defer { vt_ring_destroy(ring) }
        let first: [Float] = [0, -0.0, 0.5, -0.5, .leastNonzeroMagnitude, -.leastNonzeroMagnitude, 1, -1, 2, -2]
        let second: [Float] = [3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14]
        push(ring, interleaved: first, sampleTime: 10)
        let initial = try XCTUnwrap(pop(ring))
        XCTAssertEqual(initial.0.map(\.bitPattern), first.map(\.bitPattern))
        XCTAssertEqual(initial.1.time.mSampleTime, 10)
        XCTAssertEqual(initial.1.time.mHostTime, 42)
        push(ring, interleaved: second, sampleTime: 15)
        XCTAssertEqual(pop(ring)?.0, second)
        XCTAssertNil(pop(ring))
        let stats = CaptureStats(vt_ring_metrics(ring))
        XCTAssertEqual(stats.framesReceived, 11)
        XCTAssertEqual(stats.highWaterFrames, 6)
        XCTAssertEqual(stats.timestampDiscontinuities, 0)
    }

    func testOverflowAndGateClosePreserveQueuedData() throws {
        let ring = try XCTUnwrap(vt_ring_create(4, 4, 2, 4, false))
        defer { vt_ring_destroy(ring) }
        push(ring, interleaved: [1, 2, 3, 4, 5, 6])
        push(ring, interleaved: [7, 8, 9, 10], sampleTime: 3)
        vt_ring_close(ring)
        XCTAssertTrue(vt_ring_quiescent(ring))
        push(ring, interleaved: [11, 12], sampleTime: 5)
        XCTAssertEqual(pop(ring)?.0, [1, 2, 3, 4, 5, 6])
        XCTAssertNil(pop(ring))
        let stats = CaptureStats(vt_ring_metrics(ring))
        XCTAssertEqual(stats.framesDropped, 2)
        XCTAssertEqual(stats.framesReceived, 5)
        XCTAssertEqual(stats.overflowCallbacks, 1)
        XCTAssertEqual(stats.callbackCount, 2)
        XCTAssertEqual(stats.queuedFrames, 0)
        XCTAssertTrue(stats.degraded)
    }

    func testPlanarWrapPreservesChannelOrderAndRejectsUnexpectedLayout() throws {
        let ring = try XCTUnwrap(vt_ring_create(4, 4, 2, 4, true))
        defer { vt_ring_destroy(ring) }
        push(ring, left: [1, 2, 3], right: [-1, -2, -3])
        XCTAssertEqual(pop(ring)?.0, [1, -1, 2, -2, 3, -3])
        push(ring, left: [4, 5, 6], right: [-4, -5, -6], sampleTime: 3)
        push(ring, interleaved: [7, -7], sampleTime: 6)
        XCTAssertEqual(pop(ring)?.0, [4, -4, 5, -5, 6, -6])
        XCTAssertNil(pop(ring))
        let stats = CaptureStats(vt_ring_metrics(ring))
        XCTAssertEqual(stats.invalidLayouts, 1)
        XCTAssertEqual(stats.framesReceived, 6)
        XCTAssertTrue(stats.degraded)
    }

    func testTimestampGapAndMissingTimestampAreDistinct() throws {
        let ring = try XCTUnwrap(vt_ring_create(16, 4, 2, 4, false))
        defer { vt_ring_destroy(ring) }
        push(ring, interleaved: [1, 2], sampleTime: 10)
        push(ring, interleaved: [1, 2], sampleTime: 12)
        push(ring, interleaved: [0, 0], sampleTime: 99, validTime: false)
        push(ring, interleaved: [0, 0], sampleTime: 50)
        let stats = CaptureStats(vt_ring_metrics(ring))
        XCTAssertEqual(stats.timestampDiscontinuities, 1)
        XCTAssertEqual(stats.callbacksWithoutSampleTime, 1)
        XCTAssertEqual(stats.framesDropped, 0)
    }

    func testFractionalTimestampsResetsAndMissingHostFlags() throws {
        let ring = try XCTUnwrap(vt_ring_create(24, 4, 2, 4, false))
        defer { vt_ring_destroy(ring) }
        let origin = 44_100.0 * 24 * 3600 + 0.25
        func pushTimestamp(_ sample: Double, host: UInt64, flags: AudioTimeStampFlags) {
            let timestamp = AudioTimeStamp(mSampleTime: sample, mHostTime: host,
                                          mRateScalar: 0, mWordClockTime: 0, mSMPTETime: SMPTETime(),
                                          mFlags: flags, mReserved: 0)
            var output = AudioBufferList()
            var values: [Float] = [0.5, -0.5]
            values.withUnsafeMutableBytes { data in
                let input = AudioBufferList(mNumberBuffers: 1,
                    mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: 8, mData: data.baseAddress))
                _ = vt_capture_io(0, [timestamp], [input], [timestamp], &output, [timestamp], UnsafeMutableRawPointer(ring))
            }
        }
        let both: AudioTimeStampFlags = [.sampleTimeValid, .hostTimeValid]
        pushTimestamp(origin, host: 1000, flags: both)
        pushTimestamp(origin + 1, host: 1200, flags: both)
        pushTimestamp(origin + 1, host: 1200, flags: both)
        pushTimestamp(0.25, host: 500, flags: both)
        pushTimestamp(2.25, host: 0, flags: [.sampleTimeValid])
        pushTimestamp(.infinity, host: 1000, flags: both)
        pushTimestamp(100, host: 1200, flags: both)
        let stats = CaptureStats(vt_ring_metrics(ring), sampleRate: 44_100)
        XCTAssertEqual(stats.backwardSampleJumps, 2)
        XCTAssertEqual(stats.forwardSampleGaps, 1)
        XCTAssertEqual(stats.timestampDiscontinuities, 3)
        XCTAssertEqual(stats.callbacksWithoutHostTime, 1)
        XCTAssertEqual(stats.hostTimeRegressions, 2)
        XCTAssertEqual(stats.callbacksWithoutSampleTime, 1)
        XCTAssertFalse(stats.sampleContinuityObserved)
        XCTAssertNil(stats.observedClockDifferencePPM)
        XCTAssertEqual(stats.framesAccepted, 7)
    }

    func testBackpressureCountersSeparateSampleMetadataAndOversizedPackets() throws {
        let ring = try XCTUnwrap(vt_ring_create(16, 8, 2, 4, false))
        defer { vt_ring_destroy(ring) }
        for slice in 0..<4 { push(ring, interleaved: Array(repeating: Float(slice), count: 8), sampleTime: Double(slice * 4)) }
        push(ring, interleaved: Array(repeating: 1, count: 8), sampleTime: 16)
        push(ring, interleaved: Array(repeating: 1, count: 18), sampleTime: 20)
        for slice in 0..<4 {
            XCTAssertEqual(pop(ring)?.0, Array(repeating: Float(slice), count: 8))
        }
        let stats = CaptureStats(vt_ring_metrics(ring), sampleRate: 48_000)
        XCTAssertEqual(stats.framesReceived, 29)
        XCTAssertEqual(stats.framesAccepted, 16)
        XCTAssertEqual(stats.framesDropped, 13)
        XCTAssertEqual(stats.sampleFullCallbacks, 1)
        XCTAssertEqual(stats.oversizedCallbacks, 1)
        XCTAssertEqual(stats.metadataFullCallbacks, 0)
        XCTAssertEqual(stats.sampleCapacityFrames, 16)
        XCTAssertEqual(stats.highWaterFrames, 16)
        XCTAssertEqual(stats.metadataHighWater, 4)
        XCTAssertEqual(stats.effectiveBufferSeconds(sampleRate: 48_000), 16 / 48_000)
    }

    func testSlotOverflowIsObservable() throws {
        let ring = try XCTUnwrap(vt_ring_create(128, 4, 2, 4, false))
        defer { vt_ring_destroy(ring) }
        for i in 0..<48 { push(ring, interleaved: [0, 0], sampleTime: Double(i)) }
        let stats = CaptureStats(vt_ring_metrics(ring))
        XCTAssertEqual(stats.queuedFrames, 36)
        XCTAssertEqual(stats.overflowCallbacks, 12)
        XCTAssertEqual(stats.metadataFullCallbacks, 12)
        XCTAssertEqual(stats.metadataHighWater, 36)
        XCTAssertEqual(stats.framesDropped, 12)
    }

    func testStateGuardsRepeatedRequests() {
        var state = RecordingState()
        XCTAssertFalse(state.apply(.stop))
        XCTAssertTrue(state.apply(.start))
        XCTAssertFalse(state.apply(.start))
        XCTAssertTrue(state.apply(.stop))
        XCTAssertFalse(state.apply(.stop))
        XCTAssertFalse(state.apply(.started))
        XCTAssertTrue(state.apply(.complete))
        XCTAssertTrue(state.apply(.clear))
        XCTAssertEqual(state.phase, .idle)
    }

    func testFloatMeterAndSilenceAccounting() {
        let signal = ([0, -0.0, 0.5, -1, .nan, 0] as [Float]).withUnsafeBytes {
            vt_pcm_measure($0.baseAddress!, 3, 2, 4, true, false)
        }
        XCTAssertEqual(signal.silentFrames, 1)
        XCTAssertEqual(signal.nonfiniteSamples, 1)
        XCTAssertEqual(signal.peak, 1)
        XCTAssertEqual(signal.sumSquares, 1.25)
    }

    func testPackedInt24MeterUsesSignedSamples() {
        let signal = ([0x80, 0x00, 0x00, 0x40, 0x00, 0x00] as [UInt8]).withUnsafeBytes {
            vt_pcm_measure($0.baseAddress!, 1, 2, 3, false, true)
        }
        XCTAssertEqual(signal.peak, 1)
        XCTAssertEqual(signal.sumSquares, 1.25)
    }

    func testDeterministicCapturePreservesBitsWithAndWithoutVisualization() async throws {
        try await withDirectory { directory in
            let pcm = try format()
            let samples: [Float] = [0, -0.0, 0.3125, -0.125, 1.25, -1, Float.leastNonzeroMagnitude, 0.5]
            let packet = (0..<64).flatMap { _ in samples }
            let expected = (0..<160).flatMap { _ in packet.map(\.bitPattern) }

            for visible in [false, true] {
                let buffer = try CaptureBuffer(format: pcm, deviceFrames: 256)
                let access = PresentationAccess()
                access.configure(seconds: visible ? 15 : nil)
                let url = directory.appendingPathComponent(visible ? "visible.caf" : "hidden.caf")
                let writer = try PCMWriter(url: url, format: pcm, buffer: buffer, presentationAccess: access)
                writer.start()
                for batch in 0..<160 {
                    push(buffer.pointer, interleaved: packet, sampleTime: Double(batch * 256))
                    if batch.isMultiple(of: 8) { try await Task.sleep(for: .milliseconds(43)) }

                }
                for _ in 0..<200 where writer.snapshot().framesWritten < UInt64(expected.count / 2) {
                    try await Task.sleep(for: .milliseconds(5))
                }
                // Let multiple empty writer drains run before reading the original impulse.
                try await Task.sleep(for: .milliseconds(100))
                let snapshot = writer.snapshot()
                if visible {
                    let meter = access.takeForTest()
                    XCTAssertEqual(meter.batch?.channels.map(\.peak), [1.25, 1])
                    XCTAssertEqual(meter.clipping, 3)
                    let waveform = try XCTUnwrap(writer.visuals(writer: snapshot)?.waveform)
                    XCTAssertEqual(waveform.observedEnd, UInt64(expected.count / 2))
                    XCTAssertFalse(waveform.bins.isEmpty)
                    // The writer may skip display work past its 2 ms budget on a busy Mac; it must then report it.
                    let contiguous = zip(waveform.bins, waveform.bins.dropFirst()).allSatisfy { $0.end == $1.start }
                    XCTAssertTrue(contiguous || (snapshot.waveformFramesSkipped ?? 0) > 0)
                } else {
                    XCTAssertNil(writer.visuals(writer: snapshot))
                    XCTAssertNil(access.takeForTest().batch)
                }

                vt_ring_close(buffer.pointer)
                let stats = await withCheckedContinuation { continuation in
                    writer.finish { continuation.resume(returning: $0) }
                }
                XCTAssertNil(stats.fileError)
                XCTAssertEqual(stats.framesWritten, UInt64(expected.count / 2))
                XCTAssertEqual(vt_ring_metrics(buffer.pointer).framesDropped, 0)
                let source = try AudioReader(url)
                var actual = [UInt32](repeating: 0, count: expected.count)
                let decoded = try actual.withUnsafeMutableBytes {
                    try source.read(from: 0, count: expected.count / 2, into: $0.baseAddress!)
                }
                XCTAssertEqual(decoded * 2, actual.count)
                XCTAssertEqual(actual, expected)

                if visible {
                    let selected: Range<UInt64> = 511..<2_049
                    let selection = Int(selected.lowerBound) * 2..<Int(selected.upperBound) * 2
                    let wav = directory.appendingPathComponent("trim-and-export.wav")
                    let result = try AudioProcessor.process(AudioProcessingRequest(
                        source: url, frameRange: selected, format: .wav, destination: wav
                    ))
                    XCTAssertEqual(result.sourceRange, selected)
                    XCTAssertEqual(result.outputFrames, UInt64(selected.count))
                    let exported = try AudioReader(wav)
                    var exportedBits = [UInt32](repeating: 0, count: selection.count)
                    let frames = try exportedBits.withUnsafeMutableBytes {
                        try exported.read(from: 0, count: selected.count, into: $0.baseAddress!)
                    }
                    XCTAssertEqual(frames, selected.count)
                    XCTAssertEqual(exportedBits, Array(expected[selection]))
                }
            }
        }
    }

    func testNativePCMRejectsPaddedSamples() throws {
        var padded = try format().asbd
        padded.mBitsPerChannel = 24
        padded.mFormatFlags = kAudioFormatFlagIsSignedInteger
        XCTAssertThrowsError(try NativePCM(padded))
    }

    func testCAFPreservesPlanarFloatSamplesAndChannelOrder() async throws {
        try await withDirectory { directory in
            let pcm = try format(planar: true, sampleRate: 44_100)
            let buffer = try CaptureBuffer(format: pcm, deviceFrames: 512)
            let url = directory.appendingPathComponent("capture.caf")
            let writer = try PCMWriter(url: url, format: pcm, buffer: buffer)
            push(buffer.pointer, left: [0, 0.5, -0.25, 1.5], right: [-0.0, -0.5, 0.25, -1.5])
            vt_ring_close(buffer.pointer)
            let stats = await withCheckedContinuation { continuation in
                writer.finish { continuation.resume(returning: $0) }
            }
            XCTAssertNil(stats.fileError)
            XCTAssertEqual(stats.framesWritten, 4)
            XCTAssertEqual(stats.silentFrames, 1)
            XCTAssertEqual(stats.peak, 1.5)

            var file: AudioFileID?
            try HAL.check(AudioFileOpenURL(url as CFURL, .readPermission, 0, &file), "Open test CAF")
            let opened = try XCTUnwrap(file)
            defer { AudioFileClose(opened) }
            var received = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try HAL.check(AudioFileGetProperty(opened, kAudioFilePropertyDataFormat, &size, &received), "Read CAF format")
            XCTAssertEqual(received.mSampleRate, 44_100)
            XCTAssertEqual(received.mChannelsPerFrame, 2)
            XCTAssertEqual(received.mBitsPerChannel, 32)
            XCTAssertEqual(received.mFormatFlags & kAudioFormatFlagIsNonInterleaved, 0)
            var bytes = UInt32(32)
            var data = [Float](repeating: 0, count: 8)
            try data.withUnsafeMutableBytes {
                try HAL.check(AudioFileReadBytes(opened, false, 0, &bytes, $0.baseAddress!), "Read CAF bytes")
            }
            XCTAssertEqual(bytes, 32)
            let expected: [Float] = [0, -0.0, 0.5, -0.5, -0.25, 0.25, 1.5, -1.5]
            XCTAssertEqual(data.map(\.bitPattern), expected.map(\.bitPattern))
        }
    }

    func testStalledWriterAbsorbsShortBacklogAndCountsLongBacklog() async throws {
        try await withDirectory { directory in
            let pcm = try format(sampleRate: 8)
            for backlog in [12, 80] {
                let buffer = try CaptureBuffer(format: pcm, deviceFrames: 8)
                let entered = DispatchSemaphore(value: 0)
                let resume = DispatchSemaphore(value: 0)
                let calls = PCMWriter.FileCalls(write: { file, bytes, offset, count, data in
                    if offset == 0 {
                        entered.signal()
                        guard resume.wait(timeout: .now() + .seconds(3)) == .success else { return -36 }
                    }
                    return AudioFileWritePackets(file, false, bytes, nil, offset, &count, data)
                })
                let url = directory.appendingPathComponent("stall-\(backlog).caf")
                let writer = try PCMWriter(url: url, format: pcm, buffer: buffer, calls: calls)
                push(buffer.pointer, interleaved: [1, -1])
                writer.start()
                XCTAssertEqual(entered.wait(timeout: .now() + .seconds(2)), .success)
                push(buffer.pointer, interleaved: Array(repeating: 0.5, count: backlog * 2), sampleTime: 1)
                push(buffer.pointer, interleaved: [1, -1], sampleTime: Double(backlog + 1))
                vt_ring_close(buffer.pointer)
                resume.signal()
                let stats = await withCheckedContinuation { continuation in
                    writer.finish { continuation.resume(returning: $0) }
                }
                let capture = CaptureStats(vt_ring_metrics(buffer.pointer))
                XCTAssertEqual(capture.framesReceived, UInt64(backlog + 2))
                XCTAssertEqual(capture.framesDropped, backlog == 80 ? 1 : 0)
                XCTAssertEqual(capture.framesAccepted, stats.framesWritten)
                XCTAssertEqual(try CAFVerification.inspect(url, expected: pcm).storedFrames, stats.framesWritten)
            }
        }
    }

    func testCAFVerificationUses64BitOffsetsOnSparseUnicodePath() async throws {
        try await withDirectory { directory in
            let pcm = try format()
            let buffer = try CaptureBuffer(format: pcm, deviceFrames: 512)
            let url = directory.appendingPathComponent("音声 🧪.caf")
            let writer = try PCMWriter(url: url, format: pcm, buffer: buffer)
            push(buffer.pointer, interleaved: [0.5, -0.5])
            vt_ring_close(buffer.pointer)
            let written = await withCheckedContinuation { continuation in
                writer.finish { continuation.resume(returning: $0) }
            }
            XCTAssertTrue(written.closed)
            var file: AudioFileID?
            try HAL.check(AudioFileOpenURL(url as CFURL, .readPermission, kAudioFileCAFType, &file), "Open CAF")
            let opened = try XCTUnwrap(file)
            let payloadOffset = try CAFVerification.property(opened, kAudioFilePropertyDataOffset, Int64(0))
            try HAL.check(AudioFileClose(opened), "Close initial CAF inspection")
            // CAF data starts after its 12-byte chunk header and 4-byte edit count.
            // Extend the logical payload using a sparse hole instead of writing 4 GiB.
            let payload: UInt64 = (1 << 32) + 80
            let handle = try FileHandle(forUpdating: url)
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(payloadOffset - 16))
            XCTAssertEqual(try handle.read(upToCount: 4), Data("data".utf8))
            try handle.write(contentsOf: withUnsafeBytes(of: (payload + 4).bigEndian) { Data($0) })
            try handle.truncate(atOffset: UInt64(payloadOffset) + payload)
            let verified = try CAFVerification.inspect(url, expected: pcm)
            XCTAssertEqual(verified.audioBytes, payload)
            XCTAssertEqual(verified.storedFrames, payload / 8)
            if let allocated = try url.resourceValues(forKeys: [.fileAllocatedSizeKey]).fileAllocatedSize {
                XCTAssertLessThan(allocated, 1_048_576)
            }
            try handle.truncate(atOffset: UInt64(payloadOffset) + payload - 4)
            XCTAssertThrowsError(try CAFVerification.inspect(url, expected: pcm))
        }
    }

    func testExclusiveOutputPublicationAndInProgressCreationPreserveExistingContents() async throws {
        try await withDirectory { directory in
            let source = directory.appendingPathComponent("partial.caf")
            let existing = directory.appendingPathComponent("existing.caf")
            let original = Data("existing user data".utf8)
            try original.write(to: existing)
            try Data("new data".utf8).write(to: source)
            XCTAssertThrowsError(try moveRecordingExclusively(from: source, to: existing))
            let pcm = try format()
            let buffer = try CaptureBuffer(format: pcm, deviceFrames: 512)
            XCTAssertThrowsError(try PCMWriter(url: existing, format: pcm, buffer: buffer))
            XCTAssertEqual(try Data(contentsOf: existing), original)
            XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        }
    }

}

private final class TestHardware: CaptureHardware, @unchecked Sendable {
    private let pcm: NativePCM
    enum Stage: String, CaseIterable { case resolution, tap, tapFormat, aggregate, aggregateFormat, registration }
    enum Cleanup: String, CaseIterable, Hashable { case stop, unregister, aggregate, tap }
    private let failStart: Bool
    private let stage: Stage?
    private let failures: Set<Cleanup>
    private let stuck: Bool
    private let invalidate: Bool
    private let routeFailure: Bool
    private let gap: Bool
    private let silent: Bool
    private var listener: (DispatchQueue, @Sendable () -> Void)?
    private var ownsTap = false
    private var ownsAggregate = false
    private(set) var released: [Cleanup] = []
    private var pointer: OpaquePointer?
    private let lock = NSLock()
    private var calls: [String] = []

    init(pcm: NativePCM, failStart: Bool = false, stage: Stage? = nil,
         failures: Set<Cleanup> = [], stuck: Bool = false, invalidate: Bool = false, routeFailure: Bool = false,
         gap: Bool = false, silent: Bool = false) {
        self.gap = gap
        self.silent = silent
        self.pcm = pcm
        self.failStart = failStart
        self.stage = stage
        self.failures = failures
        self.stuck = stuck
        self.invalidate = invalidate
        self.routeFailure = routeFailure
    }

    private func record(_ operation: String) { lock.withLock { calls.append(operation) } }
    var operations: [String] { lock.withLock { calls } }
    var hasRegisteredIOProc: Bool { pointer != nil }
    var isAlive: Bool { !invalidate }
    var formatWarning: String? { nil }
    func verifyRoute() throws { if routeFailure { throw CaptureError("Injected route transition") } }
    private func check(_ point: Stage) throws {
        if stage == point { throw CaptureError("Injected \(point.rawValue) failure", status: -50) }
    }
    func create(for target: CaptureTarget) throws -> NativePCM {
        record("create")
        try check(.resolution)
        try check(.tap)
        ownsTap = true
        try check(.tapFormat)
        try check(.aggregate)
        ownsAggregate = true
        return pcm
    }
    func currentFormat() throws -> AudioStreamBasicDescription { pcm.asbd }
    func deviceFormat() throws -> AudioStreamBasicDescription {
        try check(.aggregateFormat)
        return pcm.asbd
    }
    func bufferFrameSize() throws -> UInt32 { 512 }
    func register(_ buffer: CaptureBuffer) throws {
        record("register")
        pointer = buffer.pointer
        try check(.registration)
    }
    func detachCallback() -> Bool { !stuck }
    func watchFormat(on queue: DispatchQueue, handler: @escaping @Sendable () -> Void) -> String? {
        lock.withLock { listener = (queue, handler) }
        return nil
    }

    func notifyFormatChange() {
        if let (queue, handler) = lock.withLock({ listener }) { queue.async(execute: handler) }
    }

    func start() throws {
        record("start")
        if failStart { throw CaptureError("Injected start failure") }
        if let pointer {
            push(pointer, interleaved: silent ? [0, 0, 0, 0] : [0.5, -0.5, 0, 0])
            if gap { push(pointer, interleaved: [1, 1], sampleTime: 900) }
        }
    }

    func stop() -> [String] {
        record("stop")
        if let pointer { push(pointer, interleaved: silent ? [0, 0] : [1, 1], sampleTime: 2) }
        return failures.contains(.stop) ? ["Injected stop failure"] : []
    }

    func destroy() -> [String] {
        record("destroy")
        if pointer != nil {
            released.append(.unregister)
            if !failures.contains(.unregister) { pointer = nil }
        }
        if ownsAggregate { released.append(.aggregate); ownsAggregate = false }
        if ownsTap { released.append(.tap); ownsTap = false }
        return released.filter { failures.contains($0) }.map { "Injected \($0.rawValue) failure" }
    }
}

private final class HardwareSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [TestHardware]

    init(_ items: [TestHardware]) { self.items = items }
    func next() -> TestHardware { lock.withLock { items.removeFirst() } }
}

final class LifecycleTests: XCTestCase {
    func testStartFailureReleasesResourcesAndWritesManifest() async throws {
        try await withDirectory { directory in
            let result = try await runSession(in: directory, failStart: true)
            XCTAssertEqual(result.manifest.status, .failed)
            XCTAssertNil(result.audioURL)
            XCTAssertTrue(result.manifest.errors.contains("Injected start failure"))
            XCTAssertNotNil(result.manifestURL)
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).allSatisfy { $0.hasSuffix(".json") })
        }
    }

    func testRepeatedRequestsDrainOnceAndUseFrameDuration() async throws {
        try await withDirectory { directory in
            let result = try await runSession(in: directory, failStart: false)
            XCTAssertEqual(result.manifest.status, .complete)
            XCTAssertEqual(result.manifest.capture.framesReceived, 2)
            XCTAssertEqual(result.manifest.writer.framesWritten, 2)
            XCTAssertEqual(result.manifest.duration, 2.0 / 48_000.0)
            XCTAssertEqual(result.audioURL?.pathExtension, "caf")
            XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: directory.path).contains { $0.contains("inprogress") })
        }
    }

    func testOneThousandSyntheticSessionsOnOneEngine() async throws {
        try await withDirectory { directory in
            let pcm = try format()
            let engine = CaptureEngine(makeHardware: { TestHardware(pcm: pcm, failStart: false) })
            var completed = 0
            for _ in 0..<1_000 {
                let result = try await record(on: engine, in: directory)
                guard result.manifest.status == .complete, result.manifest.writer.framesWritten == 2,
                      let audio = result.audioURL, let diagnostics = result.manifestURL else {
                    return XCTFail("Session \(completed + 1) failed: \(result.manifest.errors)")
                }
                try FileManager.default.removeItem(at: audio)
                try FileManager.default.removeItem(at: diagnostics)
                completed += 1
            }
            XCTAssertEqual(completed, 1_000)
        }
    }

    func testFailuresAtHALAcquisitionBoundariesReleaseOnlyAcquiredResources() async throws {
        try await withDirectory { directory in
            for stage in TestHardware.Stage.allCases {
                let hardware = TestHardware(pcm: try format(), stage: stage)
                let engine = CaptureEngine(makeHardware: { hardware })
                let result = try await record(on: engine, in: directory)
                XCTAssertEqual(result.manifest.status, .failed)
                XCTAssertFalse(result.manifest.restartRequired)
                XCTAssertTrue(result.manifest.errors.contains { $0.contains(stage.rawValue) && $0.contains("-50") })
                XCTAssertEqual(hardware.operations.filter { $0 == "destroy" }.count, 1)
                switch stage {
                case .resolution, .tap: XCTAssertEqual(hardware.released, [])
                case .tapFormat, .aggregate: XCTAssertEqual(hardware.released, [.tap])
                case .aggregateFormat: XCTAssertEqual(hardware.released, [.aggregate, .tap])
                case .registration: XCTAssertEqual(hardware.released, [.unregister, .aggregate, .tap])
                }
            }
        }
    }

    func testCleanupFailuresRetainCAFAndUnresolvedResourcesRequireRestart() async throws {
        try await withDirectory { directory in
            for failure in TestHardware.Cleanup.allCases {
                let hardware = TestHardware(pcm: try format(), failures: [failure])
                let engine = CaptureEngine(makeHardware: { hardware })
                let result = try await record(on: engine, in: directory)
                XCTAssertEqual(result.manifest.status, .incomplete)
                XCTAssertEqual(result.manifest.fileVerification?.storedFrames, 2)
                XCTAssertTrue(result.manifest.errors.contains("Injected \(failure.rawValue) failure"))
                XCTAssertEqual(hardware.released, [.unregister, .aggregate, .tap])
                XCTAssertEqual(result.manifest.restartRequired, failure != .stop)
                if failure != .stop {
                    XCTAssertFalse(engine.start(target: target, directory: directory) { _ in })
                }
            }
        }
    }

    func testQuiescenceTimeoutQuarantinesAndBlocksRestart() async throws {
        try await withDirectory { directory in
            let hardware = TestHardware(pcm: try format(), stuck: true)
            let engine = CaptureEngine(quiescenceTimeout: .milliseconds(10), makeHardware: { hardware })
            let result = try await record(on: engine, in: directory)
            XCTAssertTrue(result.manifest.restartRequired)
            XCTAssertFalse(result.manifest.accountingStable)
            XCTAssertNotEqual(result.manifest.status, .complete)
            XCTAssertTrue(result.manifest.errors.contains { $0.contains("quiescence timed out") })
            XCTAssertFalse(hardware.operations.contains("destroy"))
            XCTAssertFalse(engine.start(target: target, directory: directory) { _ in })
        }
    }

    func testAllocationFileCreationRenameAndManifestFaults() async throws {
        try await withDirectory { directory in
            let pcm = try format()
            for point: CaptureEngine.FaultPoint in [.ringAllocation, .fileCreation, .finalRename, .manifest] {
                let engine = CaptureEngine(checkpoint: { stage in
                    if point == stage { throw CaptureError("Injected \(point) failure") }
                }, makeHardware: { TestHardware(pcm: pcm) })
                let result = try await record(on: engine, in: directory)
                switch point {
                case .ringAllocation, .fileCreation:
                    XCTAssertEqual(result.manifest.status, .failed)
                    XCTAssertNil(result.audioURL)
                case .finalRename:
                    XCTAssertEqual(result.manifest.status, .incomplete)
                    XCTAssertTrue(result.audioURL?.lastPathComponent.hasSuffix(".inprogress.caf") == true)
                    XCTAssertEqual(result.manifest.fileVerification?.storedFrames, 2)
                case .manifest:
                    XCTAssertEqual(result.manifest.status, .complete)
                    XCTAssertNil(result.manifestURL)
                    XCTAssertNotNil(result.manifest.diagnosticsError)
                    let recovered = directory.appendingPathComponent("export.json")
                    try result.manifest.write(to: recovered)
                    XCTAssertTrue(FileManager.default.fileExists(atPath: recovered.path))
                }
                XCTAssertFalse(result.manifest.restartRequired)
                _ = try await record(on: engine, in: directory)
            }
        }
    }

    func testPartialWriteWithAndWithoutErrorIsReconciledAgainstCAF() async throws {
        try await withDirectory { directory in
            let pcm = try format()
            for reportedStatus: OSStatus in [noErr, kAudioFilePermissionsError, -34] {
                let calls = PCMWriter.FileCalls(write: { file, _, offset, count, data in
                    count = 1
                    let status = AudioFileWritePackets(file, false, 8, nil, offset, &count, data)
                    return status == noErr ? reportedStatus : status
                })
                let engine = CaptureEngine(fileCalls: calls, makeHardware: { TestHardware(pcm: pcm) })
                let result = try await record(on: engine, in: directory)
                let manifest = result.manifest
                XCTAssertEqual(manifest.status, .incomplete)
                XCTAssertEqual(manifest.capture.framesAccepted, 2)
                XCTAssertEqual(manifest.capture.framesDropped, 0)
                XCTAssertEqual(manifest.writer.framesDequeued, 2)
                XCTAssertEqual(manifest.writer.framesWritten, reportedStatus == noErr ? 1 : 0)
                XCTAssertEqual(manifest.fileVerification?.storedFrames, 1)
                XCTAssertEqual(manifest.unconfirmedFrames, manifest.dequeuedUnconfirmedFrames)
                XCTAssertEqual(manifest.unconfirmedFrames, reportedStatus == noErr ? 1 : 2)
                XCTAssertTrue(result.audioURL?.lastPathComponent.hasSuffix(".inprogress.caf") == true)
            }
        }
    }

    func testCloseFailureLeavesInProgressFile() async throws {
        try await withDirectory { directory in
            let pcm = try format()
            let calls = PCMWriter.FileCalls(close: { file in
                let status = AudioFileClose(file)
                return status == noErr ? -36 : status
            })
            let engine = CaptureEngine(fileCalls: calls, makeHardware: { TestHardware(pcm: pcm) })
            let result = try await record(on: engine, in: directory)
            XCTAssertEqual(result.manifest.status, .incomplete)
            XCTAssertFalse(result.manifest.writer.closed)
            XCTAssertNil(result.manifest.fileVerification)
            XCTAssertTrue(result.audioURL?.lastPathComponent.hasSuffix(".inprogress.caf") == true)
        }
    }

    func testSleepAndDeviceInvalidationPreserveCapturedFrames() async throws {
        try await withDirectory { directory in
            let pcm = try format()
            let sleepEngine = CaptureEngine(makeHardware: { TestHardware(pcm: pcm) })
            let sleeping = try await record(on: sleepEngine, in: directory) {
                sleepEngine.stop(reason: "Injected sleep notification")
            }
            XCTAssertEqual(sleeping.manifest.status, .incomplete)
            XCTAssertEqual(sleeping.manifest.errors, ["Injected sleep notification"])
            XCTAssertEqual(sleeping.manifest.fileVerification?.storedFrames, 2)
            let deviceEngine = CaptureEngine(makeHardware: { TestHardware(pcm: pcm, invalidate: true) })
            let unplugged = try await record(on: deviceEngine, in: directory) {}
            XCTAssertEqual(unplugged.manifest.status, .incomplete)
            XCTAssertEqual(unplugged.manifest.fileVerification?.storedFrames, 2)
            XCTAssertTrue(unplugged.manifest.errors.contains { $0.contains("device became unavailable") })
        }
    }

    func testFormatNotificationsAreSessionScopedAndRouteChangesStopCapture() async throws {
        try await withDirectory { directory in
            let pcm = try format()
            let hardware = TestHardware(pcm: pcm)
            let sequence = HardwareSequence([hardware, TestHardware(pcm: pcm)])
            let engine = CaptureEngine(makeHardware: { sequence.next() })
            let changed = try await record(on: engine, in: directory) { hardware.notifyFormatChange() }
            XCTAssertEqual(changed.manifest.status, .incomplete)
            XCTAssertEqual(changed.manifest.formatChanges, 1)
            XCTAssertEqual(changed.manifest.fileVerification?.storedFrames, 2)
            let stale = try await record(on: engine, in: directory) {
                hardware.notifyFormatChange()
                engine.stop()
            }
            XCTAssertEqual(stale.manifest.status, .complete)
            XCTAssertEqual(stale.manifest.formatChanges, 0)

            let routed = CaptureEngine(makeHardware: { TestHardware(pcm: pcm, routeFailure: true) })
            let moved = try await record(on: routed, in: directory) {}
            XCTAssertEqual(moved.manifest.status, .incomplete)
            XCTAssertTrue(moved.manifest.errors.contains("Injected route transition"))
        }
    }

    func testUnavailableDestinationDoesNotOverwriteAndReportsDiagnosticsFailure() async throws {
        try await withDirectory { directory in
            let blocked = directory.appendingPathComponent("file-not-folder")
            let marker = Data("untouched".utf8)
            try marker.write(to: blocked)
            let hardware = TestHardware(pcm: try format())
            let engine = CaptureEngine(makeHardware: { hardware })
            let result = try await record(on: engine, in: blocked)
            XCTAssertEqual(result.manifest.status, .failed)
            XCTAssertNotNil(result.manifest.diagnosticsError)
            XCTAssertNil(result.audioURL)
            XCTAssertEqual(try Data(contentsOf: blocked), marker)
            XCTAssertEqual(hardware.operations, ["stop", "destroy"])
        }
    }

    func testDestinationRemovalWhileRecordingDoesNotPublishSuccess() async throws {
        try await withDirectory { directory in
            let pcm = try format()
            let working = directory.appendingPathComponent("disposable", isDirectory: true)
            let engine = CaptureEngine(makeHardware: { TestHardware(pcm: pcm) })
            let result = try await record(on: engine, in: working) {
                do { try FileManager.default.removeItem(at: working) }
                catch { XCTFail("Remove test destination: \(error)") }
                engine.stop()
            }
            XCTAssertEqual(result.manifest.status, .failed)
            XCTAssertNil(result.audioURL)
            XCTAssertNotNil(result.manifest.diagnosticsError)
            XCTAssertFalse(result.manifest.errors.isEmpty)
        }
    }

    private var target: CaptureTarget { CaptureTarget(name: "Test process", bundleID: nil, processes: []) }

    private func runSession(in directory: URL, failStart: Bool) async throws -> SessionResult {
        let hardware = TestHardware(pcm: try format(), failStart: failStart)
        let engine = CaptureEngine(makeHardware: { hardware })
        let result = try await record(on: engine, in: directory)
        XCTAssertEqual(hardware.operations, ["create", "register", "start", "stop", "destroy"])
        return result
    }

    func testC21LifecycleIsReportedSeparatelyFromCaptureIntegrity() async throws {
        try await withDirectory { directory in
            let pcm = try format()
            func draft(_ title: String) -> RecordingDraft {
                RecordingDraft(title: title, source: "Synthetic", directory: directory, naming: AppPreferences().naming)
            }
            // A normal stop with a real timestamp discontinuity: finished, but never reported as intact.
            let gapped = CaptureEngine(makeHardware: { TestHardware(pcm: pcm, gap: true) })
            let warned = try await record(on: gapped, in: directory, draft: draft("Gap"))
            XCTAssertEqual(warned.audioURL?.lastPathComponent, "Gap.caf")
            XCTAssertEqual(warned.manifest.status, .incomplete)
            XCTAssertEqual(warned.manifest.termination, .user)
            XCTAssertTrue(warned.manifest.containerFinalized && warned.manifest.finishedNormally)
            XCTAssertEqual(warned.manifest.outcomeLabel, "Complete with warnings")
            XCTAssertEqual(warned.manifest.capture.timestampDiscontinuities, 1)
            XCTAssertTrue(warned.manifest.errors.contains { $0.contains("timestamp discontinuities") })
            XCTAssertFalse(warned.manifest.sampleContinuityObserved)

            let silence = CaptureEngine(makeHardware: { TestHardware(pcm: pcm, silent: true) })
            let quiet = try await record(on: silence, in: directory, draft: draft("Silence"))
            XCTAssertEqual(quiet.manifest.status, .complete)
            XCTAssertEqual(quiet.manifest.outcomeLabel, "Complete with warnings")
            XCTAssertEqual(quiet.audioURL?.lastPathComponent, "Silence.caf")

            // A stop the app requested for its own reason is an interruption, whatever the file holds.
            let sleeping = CaptureEngine(makeHardware: { TestHardware(pcm: pcm) })
            let slept = try await record(on: sleeping, in: directory, draft: draft("Sleep")) {
                sleeping.stop(reason: "Recording stopped because the Mac was preparing to sleep.")
            }
            XCTAssertEqual(slept.audioURL?.lastPathComponent, "Sleep.incomplete.caf")
            XCTAssertEqual(slept.manifest.termination, .interrupted)
            XCTAssertEqual(slept.manifest.outcomeLabel, "Incomplete")

            // The device disappears and the user clicks Stop before the app reports it.
            let lost = CaptureEngine(makeHardware: { TestHardware(pcm: pcm, invalidate: true) })
            let invalid = try await record(on: lost, in: directory, draft: draft("Lost"), whenStarted: {}, onFinalizing: { lost.stop() })
            XCTAssertEqual(invalid.manifest.termination, .interrupted)
            XCTAssertEqual(invalid.audioURL?.lastPathComponent, "Lost.incomplete.caf")

            let entries = try RecordingLibrary.scan(directory)
            func status(_ title: String) -> LibraryRecording.Status? { entries.first { $0.title == title }?.status }
            XCTAssertEqual(status("Gap"), .warnings)
            XCTAssertEqual(status("Silence"), .complete)
            XCTAssertEqual(status("Sleep"), .incomplete)
            XCTAssertEqual(status("Lost"), .incomplete)
            XCTAssertTrue(entries.first { $0.title == "Gap" }?.capture?.errors?.isEmpty == false)
        }
    }

    private func record(on engine: CaptureEngine, in directory: URL, draft: RecordingDraft? = nil,
                        whenStarted: (@MainActor @Sendable () -> Void)? = nil,
                        onFinalizing: (@MainActor @Sendable () -> Void)? = nil) async throws -> SessionResult {
        let events = AsyncStream.makeStream(of: SessionResult.self)
        let timeout = Task {
            try await Task.sleep(for: .seconds(5))
            events.continuation.finish()
        }
        defer { timeout.cancel() }
        let accepted = engine.start(target: target, directory: directory, draft: draft) { event in
            switch event {
            case .started:
                XCTAssertFalse(engine.start(target: CaptureTarget(name: "Conflicting request", bundleID: nil, processes: []),
                                            directory: directory) { _ in })
                if let whenStarted { whenStarted() }
                else {
                    engine.stop()
                    engine.stop()
                }
            case .finished(let result):
                events.continuation.yield(result)
                events.continuation.finish()
            case .finalizing: onFinalizing?()
            default: break
            }
        }
        XCTAssertTrue(accepted)
        var results = events.stream.makeAsyncIterator()
        let result = await results.next()
        return try XCTUnwrap(result)
    }
}
