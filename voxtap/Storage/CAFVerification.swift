import AudioToolbox
import Foundation

struct CAFVerification: Codable, Sendable {
    let storedFrames: UInt64
    let audioBytes: UInt64
    let fileBytes: Int64
    let format: FormatDetails

    static func inspect(_ url: URL, expected: NativePCM) throws -> Self {
        var handle: AudioFileID?
        try HAL.check(AudioFileOpenURL(url as CFURL, .readPermission, kAudioFileCAFType, &handle),
                      "Reopen the finalized CAF")
        guard let handle else { throw CaptureError("AudioToolbox did not reopen the CAF.") }
        let outcome = Result {
            let fileType = try property(handle, kAudioFilePropertyFileFormat, AudioFileTypeID(0))
            guard fileType == kAudioFileCAFType else { throw CaptureError("The stored output is not a CAF.") }
            let asbd = try property(handle, kAudioFilePropertyDataFormat, AudioStreamBasicDescription())
            let filePCM = try NativePCM(asbd)
            guard expected.matches(asbd) else { throw CaptureError("The stored CAF format changed.") }
            let frames = try property(handle, kAudioFilePropertyAudioDataPacketCount, UInt64(0))
            let bytes = try property(handle, kAudioFilePropertyAudioDataByteCount, UInt64(0))
            let offset = try property(handle, kAudioFilePropertyDataOffset, Int64(0))
            let (expectedBytes, overflow) = frames.multipliedReportingOverflow(by: UInt64(filePCM.frameBytes))
            guard let fileBytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  !overflow, bytes == expectedBytes, offset >= 0, offset <= fileBytes,
                  bytes <= UInt64(Int64(fileBytes) - offset) else {
                throw CaptureError("The CAF header frame count, audio bytes and file extent disagree.")
            }
            if frames > 0 {
                // One packet at the end checks readability without streaming the entire CAF.
                var count = UInt32(filePCM.frameBytes)
                let position = Int64(bytes - UInt64(count))
                var tail = [UInt8](repeating: 0, count: Int(count))
                try tail.withUnsafeMutableBytes { buffer in
                    guard let pointer = buffer.baseAddress else { throw CaptureError("The CAF packet is empty.") }
                    try HAL.check(AudioFileReadBytes(handle, false, position, &count, pointer),
                                  "Read the last stored CAF packet")
                }
                guard count == filePCM.frameBytes else { throw CaptureError("The last CAF packet is truncated.") }
            }
            return Self(storedFrames: frames, audioBytes: bytes, fileBytes: Int64(fileBytes),
                        format: FormatDetails(filePCM))
        }
        let status = AudioFileClose(handle)
        switch outcome {
        case .success(let verified):
            try HAL.check(status, "Close the verified CAF")
            return verified
        case .failure(let error):
            guard status == noErr else {
                let close = CaptureError("Close the verification handle", status: status)
                throw CaptureError("\(error.localizedDescription) · \(close.localizedDescription)")
            }
            throw error
        }
    }

    static func property<T>(_ file: AudioFileID, _ id: AudioFilePropertyID, _ initial: T) throws -> T {
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        try withUnsafeMutablePointer(to: &value) {
            try HAL.check(AudioFileGetProperty(file, id, &size, $0), "Read CAF property \(id)")
        }
        guard size == MemoryLayout<T>.size else { throw CaptureError("Unexpected CAF property size.") }
        return value
    }
}

func moveRecordingExclusively(from source: URL, to destination: URL) throws {
    let status = renamex_np(source.path, destination.path, UInt32(RENAME_EXCL))
    if status != 0 {
        let code = errno
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(code),
                      userInfo: [NSLocalizedDescriptionKey: "Publish \(destination.lastPathComponent): \(String(cString: strerror(code)))"])
    }
}
