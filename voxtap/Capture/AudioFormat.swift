import CoreAudio
import Foundation

struct NativePCM: Sendable {
    let asbd: AudioStreamBasicDescription
    let sampleBytes: Int
    let isPlanar: Bool
    let isFloat: Bool
    let isBigEndian: Bool

    init(_ asbd: AudioStreamBasicDescription) throws {
        let flags = asbd.mFormatFlags
        isPlanar = flags & kAudioFormatFlagIsNonInterleaved != 0
        isFloat = flags & kAudioFormatFlagIsFloat != 0
        isBigEndian = flags & kAudioFormatFlagIsBigEndian != 0
        sampleBytes = Int(asbd.mBitsPerChannel / 8)
        let isSigned = flags & kAudioFormatFlagIsSignedInteger != 0
        let widths: [UInt32] = isFloat ? [32, 64] : [8, 16, 24, 32]
        guard asbd.mFormatID == kAudioFormatLinearPCM, asbd.mSampleRate.isFinite,
              (1...768_000).contains(asbd.mSampleRate), (1...64).contains(asbd.mChannelsPerFrame),
              widths.contains(asbd.mBitsPerChannel), isFloat != isSigned,
              flags & kAudioFormatFlagIsPacked != 0, flags & kLinearPCMFormatFlagsSampleFractionMask == 0,
              asbd.mFramesPerPacket == 1, asbd.mBytesPerPacket == asbd.mBytesPerFrame,
              asbd.mBytesPerFrame == sampleBytes * (isPlanar ? 1 : Int(asbd.mChannelsPerFrame)) else {
            throw CaptureError("The tap returned an unsupported PCM format (\(asbd.mFormatID), \(flags), \(asbd.mBitsPerChannel) bits, \(asbd.mBytesPerFrame) bytes per frame).")
        }
        self.asbd = asbd
    }

    var channels: Int { Int(asbd.mChannelsPerFrame) }
    var rate: Double { asbd.mSampleRate }
    var frameBytes: Int { sampleBytes * channels }
    var representation: String { isFloat ? "Float\(asbd.mBitsPerChannel)" : "Int\(asbd.mBitsPerChannel)" }
    var summary: String { "\(rate.formatted()) Hz · \(channels) ch · \(representation)" }

    var fileASBD: AudioStreamBasicDescription {
        var result = asbd
        result.mFormatFlags &= ~kAudioFormatFlagIsNonInterleaved
        result.mBytesPerFrame = UInt32(frameBytes)
        result.mBytesPerPacket = result.mBytesPerFrame
        return result
    }

    func matches(_ other: AudioStreamBasicDescription) -> Bool {
        let flags = ~kAudioFormatFlagIsNonMixable
        return asbd.mFormatID == other.mFormatID && asbd.mSampleRate == other.mSampleRate
            && asbd.mFormatFlags & flags == other.mFormatFlags & flags
            && asbd.mFramesPerPacket == other.mFramesPerPacket && asbd.mBytesPerPacket == other.mBytesPerPacket
            && asbd.mBytesPerFrame == other.mBytesPerFrame && asbd.mChannelsPerFrame == other.mChannelsPerFrame
            && asbd.mBitsPerChannel == other.mBitsPerChannel
    }
}
