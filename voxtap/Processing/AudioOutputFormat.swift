import AudioToolbox
import Foundation

extension AudioOutputFormat {
    /// Formats this runtime can encode and verify. FLAC appears only after a real round-trip probe.
    static var available: [AudioOutputFormat] {
        allCases.filter { $0.container != .flac || CodecSupport.flac.available(bits: $0.integerBits ?? 0) }
    }
}

typealias ExportFormat = AudioOutputFormat

/// Results of an actual encode/decode probe of the native FLAC encoder on this runtime.
struct FLACSupport: Sendable, Codable {
    var encoder: Bool
    var writableContainer: Bool
    var verifiedBits: [Int]
    var rejectedBits: [Int]
    var compressionLevels: ClosedRange<Int>?
    var failure: String?

    /// Apple’s encoder writes an unreadable header when the whole stream is shorter than one 4,608-frame block.
    static let minimumFrames: UInt64 = 4_608
    static let maximumChannels = 8
    static let maximumSampleRate = 655_350.0

    func available(bits: Int) -> Bool { encoder && writableContainer && verifiedBits.contains(bits) }
}

enum CodecSupport {
    static let flac: FLACSupport = probeFLAC()

    private static func probeFLAC() -> FLACSupport {
        var result = FLACSupport(encoder: false, writableContainer: false, verifiedBits: [], rejectedBits: [],
                                 compressionLevels: nil)
        result.encoder = propertyIDs(kAudioFormatProperty_EncodeFormatIDs).contains(kAudioFormatFLAC)
        var size: UInt32 = 0
        if AudioFileGetGlobalInfoSize(kAudioFileGlobalInfo_WritableTypes, 0, nil, &size) == noErr {
            var types = [AudioFileTypeID](repeating: 0, count: Int(size) / 4)
            if AudioFileGetGlobalInfo(kAudioFileGlobalInfo_WritableTypes, 0, nil, &size, &types) == noErr {
                result.writableContainer = types.contains(kAudioFileFLACType)
            }
        }
        guard result.encoder, result.writableContainer else {
            result.failure = "The native FLAC encoder or container writer is unavailable."
            return result
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("VoxTap-FLAC-probe-\(UUID())")
        guard (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)) != nil else {
            result.failure = "Could not create a probe directory."
            return result
        }
        defer { try? FileManager.default.removeItem(at: directory) }
        for bits in [16, 24, 32] {
            do {
                try probe(bits: bits, level: bits == 16 ? 8 : nil, directory: directory)
                result.verifiedBits.append(bits)
            } catch {
                result.rejectedBits.append(bits)
            }
        }
        if result.verifiedBits.contains(16) { result.compressionLevels = 0...8 }
        return result
    }

    private static func propertyIDs(_ property: AudioFormatPropertyID) -> [UInt32] {
        var size: UInt32 = 0
        guard AudioFormatGetPropertyInfo(property, 0, nil, &size) == noErr else { return [] }
        var ids = [UInt32](repeating: 0, count: Int(size) / 4)
        guard AudioFormatGetProperty(property, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    private static func probe(bits: Int, level: Int?, directory: URL) throws {
        let url = directory.appendingPathComponent("probe-\(bits).flac")
        let pcm = IntegerPCM.description(rate: 48_000, channels: 2, bits: bits)
        let width = bits / 8
        let frames = Int(FLACSupport.minimumFrames) + 3
        var bytes = [UInt8](repeating: 0, count: frames * 2 * width)
        var seed: UInt64 = 0x5eed
        for index in 0..<(frames * 2) {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1
            var value = Int64(bitPattern: seed) >> (64 - bits)
            if index == 7 { value = -(Int64(1) << (bits - 1)) } else if index == 8 { value = (Int64(1) << (bits - 1)) - 1 }
            for byte in 0..<width { bytes[index * width + byte] = UInt8(truncatingIfNeeded: value >> (8 * byte)) }
        }
        let encoder = try EncodedWriter(url: url, container: .flac, pcm: pcm, compressionLevel: level)
        try bytes.withUnsafeMutableBytes { try encoder.write($0.baseAddress!, frames: UInt32(frames)) }
        try encoder.close()
        let reader = try AudioReader(url)
        guard reader.frames == UInt64(frames), reader.container == .flac, reader.format.sampleBytes == width,
              reader.format.channels == 2 else { throw CaptureError("The FLAC probe did not match.") }
        var decoded = [UInt8](repeating: 0, count: bytes.count)
        let count = try decoded.withUnsafeMutableBytes { try reader.read(from: 0, count: frames, into: $0.baseAddress!) }
        guard count == frames, decoded == bytes else { throw CaptureError("The FLAC probe decoded different samples.") }
    }
}

enum IntegerPCM {
    static func description(rate: Double, channels: Int, bits: Int) -> AudioStreamBasicDescription {
        let bytes = UInt32(bits / 8 * channels)
        return AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: bytes, mFramesPerPacket: 1, mBytesPerFrame: bytes,
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: UInt32(bits), mReserved: 0)
    }
}
