import AudioToolbox
import Foundation

/// Reads any supported recording as packed interleaved PCM addressed by integer frames.
/// Linear PCM (CAF, WAV, AIFF) is read directly. FLAC and ALAC are decoded incrementally to
/// packed little-endian signed integers at the source bit depth, so no float intermediate is used.
/// Created and consumed on one worker.
final class AudioReader {
    let url: URL
    let container: AudioOutputFormat.Container?
    let fileType: AudioFileTypeID
    let codec: AudioFormatID
    /// The delivered client representation.
    let format: NativePCM
    let frames: UInt64
    /// Bits stored by the codec (FLAC/ALAC) or by the PCM file.
    let sourceBits: Int
    private let pcm: PCMSource?
    private let decoder: ExtAudioFileRef?
    private var position: UInt64 = 0

    init(_ url: URL) throws {
        self.url = url
        var file: AudioFileID?
        try HAL.check(AudioFileOpenURL(url as CFURL, .readPermission, 0, &file), "Open audio")
        guard let file else { throw CaptureError("The audio file could not be opened.") }
        let type: AudioFileTypeID
        let stored: AudioStreamBasicDescription
        do {
            type = try CAFVerification.property(file, kAudioFilePropertyFileFormat, AudioFileTypeID(0))
            stored = try CAFVerification.property(file, kAudioFilePropertyDataFormat, AudioStreamBasicDescription())
        } catch {
            AudioFileClose(file)
            throw error
        }
        AudioFileClose(file)
        fileType = type
        codec = stored.mFormatID
        container = switch type {
        case kAudioFileCAFType: .caf
        case kAudioFileWAVEType: .wav
        case kAudioFileFLACType: .flac
        case kAudioFileM4AType, kAudioFileMPEG4Type: .m4a
        default: nil
        }
        if stored.mFormatID == kAudioFormatLinearPCM {
            let source = try PCMSource(url)
            pcm = source
            decoder = nil
            format = source.format
            frames = source.frames
            sourceBits = source.format.sampleBytes * 8
            return
        }
        guard stored.mFormatID == kAudioFormatFLAC || stored.mFormatID == kAudioFormatAppleLossless else {
            throw CaptureError("This file uses an unsupported audio codec. VoxTap converts PCM, FLAC and ALAC recordings.")
        }
        let bits: Int = switch stored.mFormatFlags {
        case kAppleLosslessFormatFlag_16BitSourceData: 16
        case kAppleLosslessFormatFlag_20BitSourceData: 20
        case kAppleLosslessFormatFlag_24BitSourceData: 24
        case kAppleLosslessFormatFlag_32BitSourceData: 32
        default: 0
        }
        guard bits > 0, stored.mSampleRate.isFinite, stored.mSampleRate > 0, (1...64).contains(stored.mChannelsPerFrame) else {
            throw CaptureError("The compressed file does not declare a supported integer sample depth.")
        }
        sourceBits = bits
        // 20-bit sources are delivered as 24-bit integers; the decoder shifts each value exactly.
        let clientBits = bits == 20 ? 24 : bits
        var client = IntegerPCM.description(rate: stored.mSampleRate, channels: Int(stored.mChannelsPerFrame), bits: clientBits)
        var opened: ExtAudioFileRef?
        try HAL.check(ExtAudioFileOpenURL(url as CFURL, &opened), "Open compressed audio")
        guard let opened else { throw CaptureError("The compressed audio could not be opened.") }
        do {
            var length: Int64 = 0
            var size = UInt32(MemoryLayout<Int64>.size)
            try HAL.check(ExtAudioFileGetProperty(opened, kExtAudioFileProperty_FileLengthFrames, &size, &length), "Read decoded length")
            try HAL.check(ExtAudioFileSetProperty(opened, kExtAudioFileProperty_ClientDataFormat,
                                                  UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &client),
                          "Select integer decoding")
            guard length >= 0 else { throw CaptureError("The compressed file reports a negative length.") }
            format = try NativePCM(client)
            frames = UInt64(length)
        } catch {
            ExtAudioFileDispose(opened)
            throw error
        }
        decoder = opened
        pcm = nil
    }

    var isCompressed: Bool { decoder != nil }

    var containerName: String {
        switch container {
        case .caf: "CAF"
        case .wav: "WAV"
        case .flac: "FLAC"
        case .m4a: codec == kAudioFormatAppleLossless ? "ALAC" : "M4A"
        case nil: "Audio"
        }
    }

    var representationLabel: String { isCompressed || !format.isFloat ? "\(sourceBits)-bit" : format.representation }

    /// A short description such as "FLAC 24-bit · 48 kHz · 2 ch".
    var summary: String {
        "\(containerName) \(representationLabel) · \(AudioReader.rateLabel(format.rate)) · \(format.channels) ch"
    }

    static func rateLabel(_ rate: Double) -> String {
        (rate / 1000).formatted(.number.precision(.fractionLength(0...1))) + " kHz"
    }

    func read(from frame: UInt64, count: Int, into buffer: UnsafeMutableRawPointer) throws -> Int {
        if let pcm { return try pcm.read(from: frame, count: count, into: buffer) }
        guard let decoder, frame < frames, count > 0 else { return 0 }
        if frame != position {
            try HAL.check(ExtAudioFileSeek(decoder, Int64(frame)), "Seek compressed audio")
            position = frame
        }
        let wanted = Int(min(UInt64(count), frames - frame))
        var delivered = 0
        while delivered < wanted {
            var request = UInt32(wanted - delivered)
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: UInt32(format.channels),
                mDataByteSize: request * UInt32(format.frameBytes), mData: buffer + delivered * format.frameBytes))
            try HAL.check(ExtAudioFileRead(decoder, &request, &list), "Decode audio")
            guard request > 0 else { break }
            delivered += Int(request)
        }
        position += UInt64(delivered)
        guard delivered == wanted else { throw CaptureError("The compressed audio ended before its declared length.") }
        return delivered
    }

    deinit { if let decoder { ExtAudioFileDispose(decoder) } }
}

/// Uncompressed CAF or WAV output written by packet offset.
final class PCMFileWriter {
    let pcm: AudioStreamBasicDescription
    private var file: AudioFileID?
    private var written: UInt64 = 0

    init(url: URL, type: AudioFileTypeID, pcm: AudioStreamBasicDescription) throws {
        self.pcm = pcm
        var format = pcm
        try HAL.check(AudioFileCreateWithURL(url as CFURL, type, &format, [], &file), "Create PCM output")
        guard file != nil else { throw CaptureError("The PCM output could not be opened.") }
    }

    func write(_ bytes: UnsafeMutableRawPointer, frames: UInt32) throws {
        guard let file else { throw CaptureError("The output file is closed.") }
        var blocks = frames
        try HAL.check(AudioFileWritePackets(file, false, frames * pcm.mBytesPerFrame, nil, Int64(written), &blocks, bytes),
                      "Write PCM output")
        guard blocks == frames else { throw CaptureError("The output accepted only part of a PCM block.") }
        written += UInt64(frames)
    }

    func close() throws {
        guard let file else { return }
        self.file = nil
        try HAL.check(AudioFileClose(file), "Finalize PCM output")
    }

    deinit { if let file { AudioFileClose(file) } }
}

/// FLAC or ALAC output encoded incrementally from packed integer PCM.
final class EncodedWriter {
    let pcm: AudioStreamBasicDescription
    private(set) var compressionLevel: Int?
    private var file: ExtAudioFileRef?

    init(url: URL, container: AudioOutputFormat.Container, pcm: AudioStreamBasicDescription, compressionLevel: Int? = nil) throws {
        self.pcm = pcm
        var codec = AudioStreamBasicDescription()
        codec.mFormatID = container == .flac ? kAudioFormatFLAC : kAudioFormatAppleLossless
        codec.mSampleRate = pcm.mSampleRate
        codec.mChannelsPerFrame = pcm.mChannelsPerFrame
        codec.mFormatFlags = switch pcm.mBitsPerChannel {
        case 16: kAppleLosslessFormatFlag_16BitSourceData
        case 24: kAppleLosslessFormatFlag_24BitSourceData
        default: kAppleLosslessFormatFlag_32BitSourceData
        }
        var info = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try HAL.check(AudioFormatGetProperty(kAudioFormatProperty_FormatInfo, 0, nil, &info, &codec),
                      "Resolve the native \(container == .flac ? "FLAC" : "ALAC") encoder")
        try HAL.check(ExtAudioFileCreateWithURL(url as CFURL, container == .flac ? kAudioFileFLACType : kAudioFileM4AType,
                                                &codec, nil, 0, &file), "Create the encoded output")
        guard let file else { throw CaptureError("The encoder is unavailable.") }
        do {
            var input = pcm
            try HAL.check(ExtAudioFileSetProperty(file, kExtAudioFileProperty_ClientDataFormat, info, &input),
                          "Set the integer encoder input")
            if let compressionLevel, container == .flac {
                var converter: AudioConverterRef?
                var size = UInt32(MemoryLayout<AudioConverterRef?>.size)
                try HAL.check(ExtAudioFileGetProperty(file, kExtAudioFileProperty_AudioConverter, &size, &converter),
                              "Access the FLAC encoder")
                guard let converter else { throw CaptureError("The FLAC encoder is unavailable.") }
                var level = UInt32(compressionLevel)
                try HAL.check(AudioConverterSetProperty(converter, kAudioConverterCodecQuality, 4, &level), "Set FLAC compression")
                var applied: UInt32 = 0
                var appliedSize = UInt32(4)
                try HAL.check(AudioConverterGetProperty(converter, kAudioConverterCodecQuality, &appliedSize, &applied),
                              "Confirm FLAC compression")
                guard applied == level else { throw CaptureError("The FLAC encoder did not accept compression level \(compressionLevel).") }
                // A nil converter configuration tells ExtAudioFile to resynchronize with the converter property above.
                var config: UnsafeRawPointer? = nil
                try HAL.check(ExtAudioFileSetProperty(file, kExtAudioFileProperty_ConverterConfig,
                                                      UInt32(MemoryLayout<UnsafeRawPointer?>.size), &config), "Apply FLAC compression")
                self.compressionLevel = compressionLevel
            }
        } catch {
            ExtAudioFileDispose(file)
            self.file = nil
            throw error
        }
    }

    func write(_ bytes: UnsafeMutableRawPointer, frames: UInt32) throws {
        guard let file else { throw CaptureError("The encoder is closed.") }
        var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: pcm.mChannelsPerFrame,
            mDataByteSize: frames * pcm.mBytesPerFrame, mData: bytes))
        try HAL.check(ExtAudioFileWrite(file, frames, &list), "Encode frames")
    }

    func close() throws {
        guard let file else { return }
        self.file = nil
        try HAL.check(ExtAudioFileDispose(file), "Finalize the encoded output")
    }

    deinit { if let file { ExtAudioFileDispose(file) } }
}
