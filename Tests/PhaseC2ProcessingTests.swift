import AudioToolbox
import Foundation
import XCTest
@testable import voxtap

func c2Fixture() throws -> URL {
    // VOXTAP_TEST_DIR places fixtures on another volume, for example a case-sensitive or Trash-less one.
    let root = ProcessInfo.processInfo.environment["VOXTAP_TEST_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        ?? FileManager.default.temporaryDirectory
    let url = root.appendingPathComponent("VoxTap-C2-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    return url
}

func c2Float(_ rate: Double = 48_000, channels: Int = 2, bits: Int = 32, bigEndian: Bool = false) -> AudioStreamBasicDescription {
    let bytes = UInt32(bits / 8 * channels)
    var flags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked
    if bigEndian { flags |= kAudioFormatFlagIsBigEndian }
    return AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: flags,
        mBytesPerPacket: bytes, mFramesPerPacket: 1, mBytesPerFrame: bytes, mChannelsPerFrame: UInt32(channels),
        mBitsPerChannel: UInt32(bits), mReserved: 0)
}

/// Writes raw packed PCM bytes into a CAF or WAV fixture.
func c2WritePCM(_ url: URL, type: AudioFileTypeID = kAudioFileCAFType, format: AudioStreamBasicDescription, bytes: [UInt8]) throws {
    var pcm = format
    var file: AudioFileID?
    try HAL.check(AudioFileCreateWithURL(url as CFURL, type, &pcm, [], &file), "Create fixture")
    let handle = try XCTUnwrap(file)
    defer { AudioFileClose(handle) }
    var frames = UInt32(bytes.count / Int(format.mBytesPerFrame))
    let expected = frames
    try bytes.withUnsafeBytes {
        try HAL.check(AudioFileWritePackets(handle, false, UInt32($0.count), nil, 0, &frames, $0.baseAddress!), "Write fixture")
    }
    XCTAssertEqual(frames, expected)
}

func c2FloatBytes(_ values: [Float]) -> [UInt8] { values.withUnsafeBytes { Array($0) } }

func c2IntBytes(_ values: [Int64], bits: Int) -> [UInt8] {
    var bytes: [UInt8] = []
    bytes.reserveCapacity(values.count * bits / 8)
    for value in values { for index in 0..<(bits / 8) { bytes.append(UInt8(truncatingIfNeeded: value >> (8 * index))) } }
    return bytes
}

func c2Decode(_ url: URL, range: Range<UInt64>? = nil) throws -> (AudioReader, [UInt8]) {
    let reader = try AudioReader(url)
    let span = range ?? (0..<reader.frames)
    var bytes = [UInt8](repeating: 0, count: Int(span.upperBound - span.lowerBound) * reader.format.frameBytes)
    let count = try bytes.withUnsafeMutableBytes {
        try reader.read(from: span.lowerBound, count: Int(span.upperBound - span.lowerBound), into: $0.baseAddress!)
    }
    XCTAssertEqual(UInt64(count), span.upperBound - span.lowerBound)
    return (reader, bytes)
}

/// Independent reference quantizer used to check the engine (round half away, saturate, NaN→0).
func c2Reference(_ value: Double, bits: Int) -> (Int64, saturated: Bool, nonfinite: Bool) {
    guard value.isFinite else { return (0, false, true) }
    let maximum = Double((Int64(1) << (bits - 1)) - 1), minimum = -Double(Int64(1) << (bits - 1))
    let scaled = value * Double(Int64(1) << (bits - 1))
    let rounded = scaled < 0 ? -(-scaled + 0.5).rounded(.down) : (scaled + 0.5).rounded(.down)
    if rounded > maximum { return (Int64(maximum), true, false) }
    if rounded < minimum { return (Int64(minimum), true, false) }
    return (Int64(rounded), false, false)
}

/// Deterministic stereo-or-multichannel test signal: silence, sines, impulses, opposite phase,
/// pseudorandom noise and the special float values, laid out frame by frame.
func c2Signal(frames: Int, channels: Int, seed: UInt64 = 0xC2) -> [Float] {
    var state = seed
    var values = [Float](repeating: 0, count: frames * channels)
    for frame in 0..<frames {
        for channel in 0..<channels {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let noise = Float(Int32(truncatingIfNeeded: state >> 32)) / Float(Int32.max)
            let segment = (frame / 1_000) % 5
            var value: Float
            switch segment {
            case 0: value = 0
            case 1: value = 0.6 * sinf(Float(frame) * 0.031 * Float(channel + 1))
            case 2: value = frame % 250 == 0 ? (channel.isMultiple(of: 2) ? 1 : -1) : 0
            case 3: value = noise * 0.9
            default: value = 0.45 * sinf(Float(frame) * 0.017)
            }
            if channel == 1 && segment == 4 { value = -0.45 * sinf(Float(frame) * 0.017) }
            values[frame * channels + channel] = value
        }
    }
    let specials: [Float] = [-0.0, 1.0, -1.0, 1.25, -1.25, .nan, .infinity, -.infinity, 0.5 / 8_388_608, -0.5 / 8_388_608,
                             0.5 / 32_768, -0.5 / 32_768, Float.leastNonzeroMagnitude, 8_388_607 / 8_388_608, -Float.greatestFiniteMagnitude]
    for (index, special) in specials.enumerated() where index < values.count { values[7 + index * 3] = special }
    return values
}

final class AudioProcessingTests: XCTestCase {
    func testFLACCapabilityProbeEncodesAndDecodesRealStreams() {
        let flac = CodecSupport.flac
        XCTAssertTrue(flac.encoder)
        XCTAssertTrue(flac.writableContainer)
        XCTAssertEqual(flac.verifiedBits, [16, 24])
        XCTAssertEqual(flac.rejectedBits, [32])
        XCTAssertEqual(flac.compressionLevels, 0...8)
        XCTAssertTrue(AudioOutputFormat.available.contains(.flac24))
    }

    func testNativeFloatWAVIsBitExactIncludingSpecialValuesAndBigEndianSources() throws {
        let directory = try c2Fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let values = c2Signal(frames: 9_000, channels: 2)
        let source = directory.appendingPathComponent("source.caf")
        try c2WritePCM(source, format: c2Float(), bytes: c2FloatBytes(values))
        let before = try Data(contentsOf: source)
        let wav = directory.appendingPathComponent("native.wav")
        let result = try AudioProcessor.process(AudioProcessingRequest(source: source, format: .wav, destination: wav))
        XCTAssertEqual(result.policy, .exactCopy)
        XCTAssertEqual(result.counters, ConversionCounters())
        XCTAssertNil(result.warning)
        XCTAssertEqual(result.verification.level, "full")
        let decoded = try c2Decode(wav)
        XCTAssertEqual(decoded.0.container, .wav)
        XCTAssertEqual(decoded.1, c2FloatBytes(values))
        XCTAssertEqual(try Data(contentsOf: source), before)

        // Big-endian Float32 CAF: native CAF keeps the bytes, native WAV swaps to little-endian values.
        let swapped = c2FloatBytes(values).withUnsafeBytes { raw -> [UInt8] in
            (0..<values.count).flatMap { index -> [UInt8] in
                let word = raw.loadUnaligned(fromByteOffset: index * 4, as: UInt32.self).byteSwapped
                return withUnsafeBytes(of: word) { Array($0) }
            }
        }
        let bigSource = directory.appendingPathComponent("big.caf")
        try c2WritePCM(bigSource, format: c2Float(bigEndian: true), bytes: swapped)
        let bigWAV = directory.appendingPathComponent("from-big.wav")
        XCTAssertEqual(try AudioProcessor.process(AudioProcessingRequest(source: bigSource, format: .wav, destination: bigWAV)).policy,
                       .exactByteOrder)
        XCTAssertEqual(try c2Decode(bigWAV).1, c2FloatBytes(values))
        let bigCAF = directory.appendingPathComponent("from-big.caf")
        try AudioProcessor.process(AudioProcessingRequest(source: bigSource, format: .caf, destination: bigCAF))
        XCTAssertEqual(try c2Decode(bigCAF).1, swapped)
    }

    func testFloatQuantizationToWAVAndFLACMatchesReferenceAndCountsWarnings() throws {
        let directory = try c2Fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        for (rate, channels) in [(48_000.0, 2), (44_100.0, 1), (96_000.0, 2), (48_000.0, 6)] {
            let frames = 10_007
            let values = c2Signal(frames: frames, channels: channels, seed: UInt64(rate) + UInt64(channels))
            let source = directory.appendingPathComponent("float-\(Int(rate))-\(channels).caf")
            try c2WritePCM(source, format: c2Float(rate, channels: channels), bytes: c2FloatBytes(values))
            for format: AudioOutputFormat in [.wav24, .wav16, .flac24, .flac16, .alac] {
                let bits = format.integerBits!
                var expected: [Int64] = []
                var saturated: UInt64 = 0, nonfinite: UInt64 = 0
                for value in values {
                    let reference = c2Reference(Double(value), bits: bits)
                    expected.append(reference.0)
                    if reference.saturated { saturated += 1 }
                    if reference.nonfinite { nonfinite += 1 }
                }
                let output = directory.appendingPathComponent("out-\(Int(rate))-\(channels)-\(format.rawValue).\(format.suffix)")
                let result = try AudioProcessor.process(AudioProcessingRequest(source: source, format: format, destination: output))
                XCTAssertEqual(result.policy, .floatQuantization)
                XCTAssertEqual(result.counters.saturatedSamples, saturated, "\(format)")
                XCTAssertEqual(result.counters.nonfiniteSamples, nonfinite, "\(format)")
                XCTAssertGreaterThan(saturated, 0)
                XCTAssertTrue(result.warning?.contains("exceeded the selected integer PCM range and were saturated") == true)
                let decoded = try c2Decode(output)
                XCTAssertEqual(decoded.0.frames, UInt64(frames))
                XCTAssertEqual(decoded.0.format.rate, rate)
                XCTAssertEqual(decoded.0.format.channels, channels)
                XCTAssertEqual(decoded.0.sourceBits, bits)
                XCTAssertEqual(decoded.1, c2IntBytes(expected, bits: bits), "\(format) \(rate) \(channels)")
            }
        }
    }

    func testIntegerSourcesPreserveValuesAcrossFLACWAVAndALAC() throws {
        let directory = try c2Fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let frames = 12_000
        var state: UInt64 = 24
        var values: [Int64] = []
        for index in 0..<(frames * 2) {
            state = state &* 6_364_136_223_846_793_005 &+ 1
            var value = Int64(bitPattern: state) >> 40
            if index % 1_009 == 0 { value = -8_388_608 } else if index % 1_013 == 0 { value = 8_388_607 }
            if index % 2 == 1, index % 7 == 0 { value = -values[index - 1] == 8_388_608 ? 8_388_607 : -values[index - 1] }
            values.append(value)
        }
        let wav24 = directory.appendingPathComponent("source24.wav")
        try c2WritePCM(wav24, type: kAudioFileWAVEType, format: IntegerPCM.description(rate: 48_000, channels: 2, bits: 24),
                       bytes: c2IntBytes(values, bits: 24))
        let flac = directory.appendingPathComponent("a.flac")
        XCTAssertEqual(try AudioProcessor.process(AudioProcessingRequest(source: wav24, format: .flac24, destination: flac)).policy,
                       .exactIntegerWidening)
        let back = directory.appendingPathComponent("b.wav")
        let result = try AudioProcessor.process(AudioProcessingRequest(source: flac, format: .wav24, destination: back))
        XCTAssertEqual(result.policy, .exactIntegerWidening)
        XCTAssertFalse(AudioOutputFormat.wav24.quantizes(try AudioReader(flac).format))
        XCTAssertEqual(try c2Decode(back).1, c2IntBytes(values, bits: 24))
        let again = directory.appendingPathComponent("c.flac")
        try AudioProcessor.process(AudioProcessingRequest(source: flac, format: .flac24, destination: again))
        XCTAssertEqual(try c2Decode(again).1, c2IntBytes(values, bits: 24))
        let alac = directory.appendingPathComponent("d.m4a")
        try AudioProcessor.process(AudioProcessingRequest(source: flac, format: .alac, destination: alac))
        let fromALAC = directory.appendingPathComponent("e.flac")
        try AudioProcessor.process(AudioProcessingRequest(source: alac, format: .flac24, destination: fromALAC))
        XCTAssertEqual(try c2Decode(fromALAC).1, c2IntBytes(values, bits: 24))
        XCTAssertEqual(try AudioReader(alac).summary, "ALAC 24-bit · 48 kHz · 2 ch")

        // 16-bit values widen exactly to 24-bit and survive a return to 16-bit.
        let sixteen = values.map { $0 >> 8 }
        let wav16 = directory.appendingPathComponent("source16.wav")
        try c2WritePCM(wav16, type: kAudioFileWAVEType, format: IntegerPCM.description(rate: 48_000, channels: 2, bits: 16),
                       bytes: c2IntBytes(sixteen, bits: 16))
        let widened = directory.appendingPathComponent("w.flac")
        try AudioProcessor.process(AudioProcessingRequest(source: wav16, format: .flac24, destination: widened))
        XCTAssertEqual(try c2Decode(widened).1, c2IntBytes(sixteen.map { $0 << 8 }, bits: 24))
        let narrowed = directory.appendingPathComponent("n.flac")
        try AudioProcessor.process(AudioProcessingRequest(source: widened, format: .flac16, destination: narrowed))
        XCTAssertEqual(try c2Decode(narrowed).1, c2IntBytes(sixteen, bits: 16))

        // 24 → 16 bits rounds half away from zero and saturates positive overflow.
        let narrow = directory.appendingPathComponent("r.wav")
        let requantized = try AudioProcessor.process(AudioProcessingRequest(source: wav24, format: .wav16, destination: narrow))
        XCTAssertEqual(requantized.policy, .integerRequantization)
        var saturated: UInt64 = 0
        let expected = values.map { value -> Int64 in
            let rounded = value >= 0 ? (value + 128) >> 8 : -((-value + 128) >> 8)
            if rounded > 32_767 { saturated += 1; return 32_767 }
            return max(-32_768, rounded)
        }
        XCTAssertEqual(try c2Decode(narrow).1, c2IntBytes(expected, bits: 16))
        XCTAssertEqual(requantized.counters.saturatedSamples, saturated)
    }

    func testTrimRangesAreFrameExactForEveryBoundaryAndChannelOrder() throws {
        let directory = try c2Fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let frames = 20_000, channels = 6
        let values = c2Signal(frames: frames, channels: channels, seed: 6)
        let bytes = c2FloatBytes(values)
        let source = directory.appendingPathComponent("six.caf")
        try c2WritePCM(source, format: c2Float(channels: channels), bytes: bytes)
        let frameBytes = channels * 4
        let ranges: [Range<UInt64>] = [0..<20_000, 3_333..<20_000, 0..<17_001, 8_191..<8_193, 12_345..<12_346, 19_999..<20_000, 1..<19_999]
        for (index, range) in ranges.enumerated() {
            for format: AudioOutputFormat in [.caf, .wav] {
                let output = directory.appendingPathComponent("trim-\(index).\(format.suffix)")
                let result = try AudioProcessor.process(AudioProcessingRequest(source: source, frameRange: range, format: format, destination: output))
                XCTAssertEqual(result.outputFrames, range.upperBound - range.lowerBound)
                XCTAssertEqual(result.sourceRange, range)
                XCTAssertEqual(try c2Decode(output).1, Array(bytes[Int(range.lowerBound) * frameBytes..<Int(range.upperBound) * frameBytes]))
            }
        }
        // FLAC trims decode to exactly the quantized slice, and a FLAC source seeks frame-accurately.
        let flac = directory.appendingPathComponent("trim.flac")
        try AudioProcessor.process(AudioProcessingRequest(source: source, frameRange: 5_001..<15_002, format: .flac24, destination: flac))
        let whole = directory.appendingPathComponent("whole.flac")
        try AudioProcessor.process(AudioProcessingRequest(source: source, format: .flac24, destination: whole))
        let wholeBytes = try c2Decode(whole).1
        XCTAssertEqual(try c2Decode(flac).1, Array(wholeBytes[5_001 * 18..<15_002 * 18]))
        let fromFLAC = directory.appendingPathComponent("from-flac.wav")
        try AudioProcessor.process(AudioProcessingRequest(source: whole, frameRange: 7_777..<13_000, format: .wav24, destination: fromFLAC))
        XCTAssertEqual(try c2Decode(fromFLAC).1, Array(wholeBytes[7_777 * 18..<13_000 * 18]))
        XCTAssertEqual(try c2Decode(whole, range: 4_607..<4_700).1, Array(wholeBytes[4_607 * 18..<4_700 * 18]))

        for invalid: Range<UInt64> in [5..<5, 0..<20_001, 20_000..<20_000] {
            XCTAssertThrowsError(try AudioProcessor.process(AudioProcessingRequest(source: source, frameRange: invalid, format: .wav,
                destination: directory.appendingPathComponent("invalid.wav"))))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("invalid.wav").path))
    }

    func testTimestampFrameConversionIsStableAtLongPositions() throws {
        let rate = 48_000.0
        let eightHours: UInt64 = 8 * 3_600 * 48_000
        for frame in [0, 1, 47_999, 48_000, eightHours - 1, eightHours, 123_456_789_012] as [UInt64] {
            let text = TrimRange.timestamp(frame, rate: rate)
            XCTAssertEqual(TrimRange.frame(from: text, rate: rate, limit: UInt64.max), TrimRange.roundedToMillisecond(frame, rate: rate))
        }
        XCTAssertEqual(TrimRange.frame(from: "00:00:01.000", rate: rate, limit: 100_000), 48_000)
        XCTAssertEqual(TrimRange.frame(from: "1:02:03.004", rate: rate, limit: .max), (3_723 * 48_000) + 192)
        XCTAssertEqual(TrimRange.frame(from: "59.9999", rate: 44_100, limit: .max), 2_645_996)
        XCTAssertNil(TrimRange.frame(from: "00:61:00", rate: rate, limit: .max))
        XCTAssertNil(TrimRange.frame(from: "-1", rate: rate, limit: .max))
        XCTAssertEqual(TrimRange.frame(from: "10", rate: rate, limit: 1_000), 1_000)
        var trim = TrimRange(total: eightHours)
        XCTAssertEqual(trim.retained, 0..<eightHours)
        trim.setStart(eightHours - 1)
        XCTAssertEqual(trim.retained, (eightHours - 1)..<eightHours)
        trim.setStart(eightHours)
        XCTAssertEqual(trim.retained.count, 1)
        trim.setEnd(0)
        XCTAssertEqual(trim.retained.count, 1)
        trim.reset()
        XCTAssertTrue(trim.isWhole)
        XCTAssertEqual(AudioProcessor.wavDataFits(frames: (UInt64(UInt32.max) - 65_536 - 65_536) / 8, frameBytes: 8), true)
        XCTAssertEqual(AudioProcessor.wavDataFits(frames: eightHours, frameBytes: 8), false)
        XCTAssertEqual(AudioProcessor.wavDataFits(frames: UInt64.max / 2, frameBytes: 8), false)
    }

    func testFLACShortStreamsCompressionLevelsAndRejectedOptions() throws {
        let directory = try c2Fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("short.caf")
        try c2WritePCM(source, format: c2Float(), bytes: c2FloatBytes(c2Signal(frames: 6_000, channels: 2)))
        XCTAssertThrowsError(try AudioProcessor.process(AudioProcessingRequest(source: source, frameRange: 0..<4_607, format: .flac24,
            destination: directory.appendingPathComponent("short.flac")))) {
            XCTAssertTrue($0.localizedDescription.contains("at least 4,608 frames"))
        }
        try AudioProcessor.process(AudioProcessingRequest(source: source, frameRange: 1..<4_609, format: .flac16,
                                                          destination: directory.appendingPathComponent("minimum.flac")))
        var sizes: [Int64] = []
        for level in [0, 5, 8] {
            let output = directory.appendingPathComponent("level-\(level).flac")
            let result = try AudioProcessor.process(AudioProcessingRequest(source: source, format: .flac24, destination: output,
                                                                           flacCompressionLevel: level))
            XCTAssertEqual(result.flacCompressionLevel, level)
            sizes.append(result.outputBytes)
        }
        XCTAssertGreaterThanOrEqual(sizes[0], sizes[2])
        XCTAssertThrowsError(try AudioProcessor.process(AudioProcessingRequest(source: source, format: .flac24,
            destination: directory.appendingPathComponent("level-9.flac"), flacCompressionLevel: 9)))
        XCTAssertThrowsError(try AudioProcessor.process(AudioProcessingRequest(source: source, format: .wav,
            destination: source)))
        let int8 = directory.appendingPathComponent("int8.caf")
        try c2WritePCM(int8, format: IntegerPCM.description(rate: 48_000, channels: 1, bits: 8), bytes: [0x80, 0x7f, 0, 1])
        XCTAssertThrowsError(try AudioProcessor.process(AudioProcessingRequest(source: int8, format: .wav,
            destination: directory.appendingPathComponent("int8.wav"))))
        try AudioProcessor.process(AudioProcessingRequest(source: int8, format: .wav16, destination: directory.appendingPathComponent("int16.wav")))
        XCTAssertEqual(try c2Decode(directory.appendingPathComponent("int16.wav")).1, c2IntBytes([-32_768, 32_512, 0, 256], bits: 16))
    }

    func testFailuresCancellationAndCollisionsPreserveSourceAndLeaveNoPartialOutput() async throws {
        let directory = try c2Fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("Ünïcode — source 🎙.caf")
        try c2WritePCM(source, format: c2Float(), bytes: c2FloatBytes(c2Signal(frames: 30_000, channels: 2)))
        let before = try Data(contentsOf: source)
        let faults: [ProcessingFault] = [.encoderWrite(afterFrames: 9_000), .finalize, .verificationMismatch, .insufficientSpace]
        for fault in faults {
            for format: AudioOutputFormat in [.flac24, .wav] {
                let output = directory.appendingPathComponent("Fault — 試験.\(format.suffix)")
                XCTAssertThrowsError(try AudioProcessor.process(AudioProcessingRequest(source: source, format: format, destination: output),
                                                                options: ProcessingOptions(fault: fault)), "\(fault)")
                XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
            }
        }
        XCTAssertThrowsError(try AudioProcessor.process(AudioProcessingRequest(source: source, format: .wav,
            destination: directory.appendingPathComponent("tight.wav")), options: ProcessingOptions(availableBytes: { _ in 1_000_000 }))) {
            XCTAssertTrue($0.localizedDescription.contains("Not enough free space"))
        }
        let existing = directory.appendingPathComponent("Clip.wav")
        try Data("keep".utf8).write(to: existing)
        for name in ["Clip.wav", "clip.wav", "CLIP.WAV"] {
            let candidate = directory.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: candidate.path) {
                XCTAssertThrowsError(try AudioProcessor.process(AudioProcessingRequest(source: source, format: .wav, destination: candidate)))
            } else {
                // On a case-sensitive volume this is a distinct, valid filename, not a collision.
                try AudioProcessor.process(AudioProcessingRequest(source: source, format: .wav, destination: candidate))
                try FileManager.default.removeItem(at: candidate)
            }
        }
        XCTAssertEqual(try Data(contentsOf: existing), Data("keep".utf8))
        let output = directory.appendingPathComponent("cancelled.flac")
        let task = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            try AudioProcessor.process(AudioProcessingRequest(source: source, format: .flac24, destination: output))
        }
        do { _ = try await task.value; XCTFail("Expected cancellation") } catch is CancellationError {}
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: directory.path)),
                       [source.lastPathComponent, "Clip.wav"])
        XCTAssertEqual(try Data(contentsOf: source), before)
    }

    func testIndependentReferenceDecoderAcceptsNativeFLAC() throws {
        let tool = ["/opt/homebrew/bin/flac", "/usr/local/bin/flac"].first { FileManager.default.isExecutableFile(atPath: $0) }
        guard let tool else { throw XCTSkip("The reference flac tool is not installed. The app never requires it.") }
        let directory = try c2Fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let values = c2Signal(frames: 50_000, channels: 2)
        let source = directory.appendingPathComponent("ref.caf")
        try c2WritePCM(source, format: c2Float(), bytes: c2FloatBytes(values))
        for format: AudioOutputFormat in [.flac24, .flac16] {
            let output = directory.appendingPathComponent("ref-\(format.rawValue).flac")
            try AudioProcessor.process(AudioProcessingRequest(source: source, format: format, destination: output))
            let raw = directory.appendingPathComponent("ref-\(format.rawValue).raw")
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = ["-d", "-s", "-f", "--force-raw-format", "--endian=little", "--sign=signed", "-o", raw.path, output.path]
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
            XCTAssertEqual(try [UInt8](Data(contentsOf: raw)), try c2Decode(output).1)
        }
    }
}
