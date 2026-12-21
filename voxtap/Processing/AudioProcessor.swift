import AudioToolbox
import CryptoKit
import Foundation

struct AudioProcessingRequest: Sendable {
    var source: URL
    var sourceSessionID: UUID? = nil
    var sourceIdentity: RecordingIdentity? = nil
    /// Half-open source frame range `[start, end)`; nil processes the whole recording.
    var frameRange: Range<UInt64>? = nil
    var format: AudioOutputFormat
    var destination: URL
    var flacCompressionLevel: Int? = nil
}

enum ProcessingStage: String, Sendable {
    case converting = "Converting"
    case verifying = "Verifying output"
}

struct AudioProcessingResult: Codable, Sendable, Equatable {
    let filename: String
    let format: AudioOutputFormat
    let sourceFrames: UInt64
    let sourceRange: Range<UInt64>
    let outputFrames: UInt64
    let sampleRate: Double
    let channels: Int
    let sourceRepresentation: String
    let outputRepresentation: String
    let policy: ConversionPolicy
    let counters: ConversionCounters
    let verification: ProcessingVerification
    let outputBytes: Int64
    let outputIdentity: RecordingIdentity
    let flacCompressionLevel: Int?
    let seconds: Double
    let verificationSeconds: Double

    var warning: String? {
        var parts: [String] = []
        let saturated = counters.saturatedSamples, nonfinite = counters.nonfiniteSamples
        if saturated > 0 {
            parts.append("\(saturated.formatted()) \(saturated == 1 ? "sample" : "samples") exceeded the selected integer PCM range and \(saturated == 1 ? "was" : "were") saturated.")
        }
        if nonfinite > 0 {
            parts.append("\(nonfinite.formatted()) nonfinite \(nonfinite == 1 ? "sample was" : "samples were") written as zero.")
        }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: " ") + " Use CAF or native WAV when exact floating-point preservation matters."
    }

    var summary: String {
        "Conversion completed. " + (warning ?? "\(policy.label). Every output sample was verified.")
    }
}

/// Fault points used by tests to exercise cleanup and preservation guarantees.
enum ProcessingFault: Sendable, Equatable {
    case encoderWrite(afterFrames: UInt64)
    case finalize
    case verificationMismatch
    case insufficientSpace
}

struct ProcessingOptions: Sendable {
    var fault: ProcessingFault? = nil
    var availableBytes: (@Sendable (URL) -> Int64?)? = nil
    /// Called with the staged output before publication. Used by the replacement transaction.
    var keepStaged = false
}

/// The single streamed engine for whole-file conversion, range extraction, trimming,
/// trim-and-convert, batch items and automatic post-recording delivery.
enum AudioProcessor {
    static let chunkFrames = 8_192
    static let maximumWAVBytes = UInt64(UInt32.max) - 65_536
    static let reserveBytes: Int64 = 64 * 1_048_576

    struct Plan {
        let reader: AudioReader
        let range: Range<UInt64>
        let conversion: SampleConversion
        let output: AudioStreamBasicDescription
        let estimate: UInt64
    }

    /// Validates the request and plans the work without writing anything.
    static func plan(_ request: AudioProcessingRequest, reader: AudioReader) throws -> Plan {
        let range = request.frameRange ?? (0..<reader.frames)
        guard range.lowerBound < range.upperBound else { throw CaptureError("The selected range is empty.") }
        guard range.upperBound <= reader.frames else { throw CaptureError("The selected range lies outside the recording.") }
        let count = range.upperBound - range.lowerBound
        let format = request.format
        let source = reader.format
        guard let estimate = format.estimatedBytes(frames: count, format: source) else {
            throw CaptureError("The selected output exceeds the supported file extent.")
        }
        if format.isCompressed && format.integerBits == nil { throw CaptureError("Compressed formats require an integer depth.") }
        switch format.container {
        case .wav:
            guard wavDataFits(frames: count, frameBytes: (format.integerBits.map { $0 / 8 } ?? source.sampleBytes) * source.channels) else {
                throw CaptureError("This output exceeds the standard WAV size limit of 4 GiB. Choose CAF or FLAC, or a shorter range.")
            }
            if format.integerBits == nil, !source.isFloat, source.sampleBytes == 1 {
                throw CaptureError("Standard WAV stores 8-bit PCM as unsigned. Select WAV 24-bit or CAF for this recording.")
            }
        case .flac:
            guard CodecSupport.flac.available(bits: format.integerBits ?? 0) else {
                throw CaptureError("The native FLAC encoder is not available for \(format.integerBits ?? 0)-bit output on this Mac.")
            }
            guard count >= FLACSupport.minimumFrames else {
                throw CaptureError("FLAC output needs at least \(FLACSupport.minimumFrames.formatted()) frames (about \(Int((Double(FLACSupport.minimumFrames) / source.rate * 1000).rounded())) ms). The macOS encoder cannot finalize shorter streams. Choose WAV or CAF for this range.")
            }
            guard source.channels <= FLACSupport.maximumChannels, source.rate <= FLACSupport.maximumSampleRate else {
                throw CaptureError("FLAC supports at most 8 channels and 655,350 Hz. Choose CAF or WAV.")
            }
        case .m4a:
            guard source.channels <= 8 else { throw CaptureError("ALAC supports at most 8 channels. Choose CAF or WAV.") }
        case .caf: break
        }
        if let level = request.flacCompressionLevel, format.container == .flac,
           !(CodecSupport.flac.compressionLevels?.contains(level) ?? false) {
            throw CaptureError("FLAC compression level \(level) is not supported by this encoder.")
        }
        let swap = format.container == .wav && format.integerBits == nil && source.isBigEndian
        let conversion = SampleConversion(source: source.shape, targetBits: format.integerBits, swapToLittleEndian: swap)
        var output = source.fileASBD
        if swap { output.mFormatFlags &= ~kAudioFormatFlagIsBigEndian }
        if let bits = format.integerBits {
            output = IntegerPCM.description(rate: source.rate, channels: source.channels, bits: bits)
        }
        return Plan(reader: reader, range: range, conversion: conversion, output: output, estimate: estimate)
    }

    @discardableResult
    static func process(_ request: AudioProcessingRequest, options: ProcessingOptions = ProcessingOptions(),
                        progress: @Sendable (ProcessingStage, Double) -> Void = { _, _ in }) throws -> AudioProcessingResult {
        try process(request, options: options, progress: progress, staged: nil)
    }

    /// Runs the operation. When `staged` is given the verified output is handed over unpublished:
    /// the caller then owns the staging directory and publication.
    static func process(_ request: AudioProcessingRequest, options: ProcessingOptions,
                        progress: @Sendable (ProcessingStage, Double) -> Void,
                        staged: ((URL, URL, AudioProcessingResult) throws -> Void)?) throws -> AudioProcessingResult {
        let started = ContinuousClock.now
        let source = request.sourceIdentity.map { RecordingFile(url: request.source, identity: $0) }
        try source?.check()
        let reader = try AudioReader(request.source)
        try source?.check()
        let plan = try plan(request, reader: reader)
        let count = plan.range.upperBound - plan.range.lowerBound
        let directory = request.destination.deletingLastPathComponent()
        guard request.destination.standardizedFileURL != request.source.standardizedFileURL else {
            throw CaptureError("Choose a destination other than the source recording.")
        }
        guard !FileManager.default.fileExists(atPath: request.destination.path) else {
            throw CaptureError("“\(request.destination.lastPathComponent)” already exists. VoxTap never overwrites an existing file.")
        }
        let available = options.fault == .insufficientSpace ? 0 :
            (options.availableBytes?(directory) ?? StorageForecast.read(directory, allowParent: false)?.availableBytes)
        if let available, available < Int64(clamping: plan.estimate) + reserveBytes {
            let needed = ByteCountFormatter.string(fromByteCount: Int64(clamping: plan.estimate), countStyle: .file)
            throw CaptureError("Not enough free space at the destination. About \(needed) is needed, plus a 64 MB reserve.")
        }
        try Task.checkCancellation()

        let staging = directory.appendingPathComponent(".voxtap-process-\(UUID().uuidString)", isDirectory: true)
        guard mkdir(staging.path, S_IRWXU) == 0 else {
            let code = errno
            throw CaptureError("Could not create a staging folder at the destination: \(String(cString: strerror(code))).")
        }
        ProcessingStaging.claim(staging)
        var handedOver = false
        defer {
            if !handedOver { try? FileManager.default.removeItem(at: staging) }
            ProcessingStaging.release(staging)
        }
        let temporary = staging.appendingPathComponent("output.\(request.format.suffix)")

        var hasher = SHA256()
        var counters = ConversionCounters()
        var level: Int?
        do {
            let writePCM: PCMFileWriter?
            let encoder: EncodedWriter?
            if request.format.isCompressed {
                encoder = try EncodedWriter(url: temporary, container: request.format.container, pcm: plan.output,
                                            compressionLevel: request.format.container == .flac ? request.flacCompressionLevel : nil)
                level = encoder?.compressionLevel
                writePCM = nil
            } else {
                writePCM = try PCMFileWriter(url: temporary, type: request.format.fileType, pcm: plan.output)
                encoder = nil
            }
            let sourceFrameBytes = reader.format.frameBytes
            let outputFrameBytes = Int(plan.output.mBytesPerFrame)
            let readBuffer = UnsafeMutableRawPointer.allocate(byteCount: chunkFrames * sourceFrameBytes, alignment: 16)
            let inPlace = plan.conversion.policy == .exactCopy
            let outBuffer = inPlace ? readBuffer : UnsafeMutableRawPointer.allocate(byteCount: chunkFrames * outputFrameBytes, alignment: 16)
            defer {
                if !inPlace { outBuffer.deallocate() }
                readBuffer.deallocate()
            }
            var position = plan.range.lowerBound
            var lastProgress = ContinuousClock.now
            while position < plan.range.upperBound {
                try Task.checkCancellation()
                let request = Int(min(UInt64(chunkFrames), plan.range.upperBound - position))
                let received = try reader.read(from: position, count: request, into: readBuffer)
                guard received == request else { throw CaptureError("The source ended before the selected range.") }
                plan.conversion.apply(readBuffer, samples: received * reader.format.channels, into: outBuffer, counters: &counters)
                if case .encoderWrite(let limit) = options.fault, position - plan.range.lowerBound + UInt64(received) > limit {
                    throw CaptureError("Simulated encoder failure.")
                }
                hasher.update(bufferPointer: UnsafeRawBufferPointer(start: outBuffer, count: received * outputFrameBytes))
                if let encoder { try encoder.write(outBuffer, frames: UInt32(received)) }
                else { try writePCM?.write(outBuffer, frames: UInt32(received)) }
                position += UInt64(received)
                if lastProgress.duration(to: .now) >= .milliseconds(100) {
                    progress(.converting, Double(position - plan.range.lowerBound) / Double(count))
                    lastProgress = .now
                }
            }
            if options.fault == .finalize { throw CaptureError("Simulated finalization failure.") }
            try encoder?.close()
            try writePCM?.close()
        }
        progress(.converting, 1)
        try Task.checkCancellation()

        guard let outputIdentity = RecordingIdentity.read(temporary) else {
            throw CaptureError("The staged recording could not be identified.")
        }
        let verificationStarted = ContinuousClock.now
        var expected = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        if options.fault == .verificationMismatch { expected = String(expected.reversed()) }
        let verification = try verify(temporary, format: request.format, pcm: plan.output, frames: count,
                                      digest: expected, progress: progress)
        let attributes = try FileManager.default.attributesOfItem(atPath: temporary.path)
        let bytes = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        try RecordingFile(url: temporary, identity: outputIdentity).check()
        try Task.checkCancellation()

        let finishedConverting = ContinuousClock.now
        let result = AudioProcessingResult(
            filename: request.destination.lastPathComponent, format: request.format,
            sourceFrames: reader.frames, sourceRange: plan.range, outputFrames: count,
            sampleRate: reader.format.rate, channels: reader.format.channels,
            sourceRepresentation: reader.summary,
            outputRepresentation: try NativePCM(plan.output).representation,
            policy: plan.conversion.policy, counters: counters, verification: verification,
            outputBytes: bytes, outputIdentity: outputIdentity, flacCompressionLevel: level,
            seconds: Self.seconds(started.duration(to: finishedConverting)),
            verificationSeconds: Self.seconds(verificationStarted.duration(to: finishedConverting)))
        if let staged {
            handedOver = true
            do { try staged(staging, temporary, result) } catch {
                try? FileManager.default.removeItem(at: staging)
                throw error
            }
            return result
        }
        try moveRecordingExclusively(from: temporary, to: request.destination)
        progress(.verifying, 1)
        return result
    }

    static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    /// Structural checks plus a streamed decode of every output frame compared by SHA-256
    /// against the exact PCM handed to the writer or encoder.
    static func verify(_ url: URL, format: AudioOutputFormat, pcm: AudioStreamBasicDescription, frames: UInt64,
                       digest: String, progress: @Sendable (ProcessingStage, Double) -> Void = { _, _ in }) throws -> ProcessingVerification {
        if format.container == .flac {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            guard try handle.read(upToCount: 4) == Data("fLaC".utf8) else {
                throw CaptureError("The encoder did not produce a standard FLAC stream header.")
            }
        }
        let reader = try AudioReader(url)
        guard reader.fileType == format.fileType || (format.container == .m4a && reader.container == .m4a) else {
            throw CaptureError("The output container does not match the requested format.")
        }
        let expectedCodec: AudioFormatID = switch format.container {
        case .flac: kAudioFormatFLAC
        case .m4a: kAudioFormatAppleLossless
        case .caf, .wav: kAudioFormatLinearPCM
        }
        let expectedPCM = try NativePCM(pcm)
        guard reader.codec == expectedCodec, reader.format.rate == pcm.mSampleRate,
              reader.format.channels == Int(pcm.mChannelsPerFrame) else {
            throw CaptureError("The output codec, sample rate or channel count does not match the request.")
        }
        guard expectedPCM.matches(reader.format.asbd) || (reader.isCompressed && reader.sourceBits == Int(pcm.mBitsPerChannel)
              && reader.format.shape == expectedPCM.shape) else {
            throw CaptureError("The output sample representation does not match the request.")
        }
        guard reader.frames == frames else {
            throw CaptureError("The output holds \(reader.frames.formatted()) frames; \(frames.formatted()) were expected.")
        }
        if !reader.isCompressed {
            // The data extent must lie within the file.
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            let (bytes, overflow) = frames.multipliedReportingOverflow(by: UInt64(reader.format.frameBytes))
            guard !overflow, bytes <= UInt64(size) else { throw CaptureError("The output file extent is implausible.") }
        }
        var hasher = SHA256()
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: chunkFrames * reader.format.frameBytes, alignment: 16)
        defer { buffer.deallocate() }
        var position: UInt64 = 0
        var lastProgress = ContinuousClock.now
        while position < frames {
            try Task.checkCancellation()
            let count = Int(min(UInt64(chunkFrames), frames - position))
            let received = try reader.read(from: position, count: count, into: buffer)
            guard received == count else { throw CaptureError("The output could not be fully decoded.") }
            hasher.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: received * reader.format.frameBytes))
            position += UInt64(received)
            if lastProgress.duration(to: .now) >= .milliseconds(100) {
                progress(.verifying, Double(position) / Double(frames))
                lastProgress = .now
            }
        }
        let decoded = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard decoded == digest else {
            throw CaptureError("Output verification failed: the decoded samples differ from the processed samples.")
        }
        return ProcessingVerification(level: "full", containerMatched: true, frames: frames, digest: decoded)
    }
}
