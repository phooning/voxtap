import AudioToolbox
import Foundation

// Created and consumed on the same worker. Integer frame positions address packed file PCM.
final class PCMSource {
    let handle: AudioFileID
    let format: NativePCM
    let frames: UInt64

    init(_ url: URL) throws {
        var file: AudioFileID?
        try HAL.check(AudioFileOpenURL(url as CFURL, .readPermission, 0, &file), "Open recording")
        guard let file else { throw CaptureError("The selected audio could not be opened.") }
        do {
            format = try NativePCM(CAFVerification.property(file, kAudioFilePropertyDataFormat, AudioStreamBasicDescription()))
            guard !format.isPlanar else { throw CaptureError("The recording contains an unsupported planar file layout.") }
            frames = try CAFVerification.property(file, kAudioFilePropertyAudioDataPacketCount, UInt64(0))
            guard frames <= UInt64(Int64.max) / UInt64(format.frameBytes) else { throw CaptureError("The recording extent exceeds the readable range.") }
            handle = file
        } catch {
            AudioFileClose(file)
            throw error
        }
    }

    func read(from frame: UInt64, count: Int, into buffer: UnsafeMutableRawPointer) throws -> Int {
        guard frame < frames, count > 0 else { return 0 }
        let expected = Int(min(UInt64(count), frames - frame)) * format.frameBytes
        var bytes = UInt32(expected)
        try HAL.check(AudioFileReadBytes(handle, false, Int64(frame) * Int64(format.frameBytes), &bytes, buffer),
                      "Read recording samples")
        guard bytes == expected else { throw CaptureError("The recording ended before its declared PCM extent.") }
        return Int(bytes) / format.frameBytes
    }

    deinit { AudioFileClose(handle) }
}
