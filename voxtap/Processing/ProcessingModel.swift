import AudioToolbox
import Foundation

// Value types shared by the processing subsystem and session metadata. This file has no dependency on
// the encoder, decoder or queue, so capture-only tools that read SessionMetadata can compile it alone.

/// A delivery or export representation. Raw values extend the Phase C export preference strings.
enum AudioOutputFormat: String, CaseIterable, Identifiable, Codable, Sendable {
    case caf, wav, wav24, wav16, flac24, flac16, alac
    var id: Self { self }

    enum Container: String, Codable, Sendable { case caf, wav, flac, m4a }

    var container: Container {
        switch self {
        case .caf: .caf
        case .wav, .wav24, .wav16: .wav
        case .flac24, .flac16: .flac
        case .alac: .m4a
        }
    }

    /// nil keeps the source sample representation.
    var integerBits: Int? {
        switch self {
        case .caf, .wav: nil
        case .wav24, .flac24, .alac: 24
        case .wav16, .flac16: 16
        }
    }

    var suffix: String { container == .m4a ? "m4a" : container.rawValue }
    var isCompressed: Bool { container == .flac || container == .m4a }
    var fileType: AudioFileTypeID {
        switch container {
        case .caf: kAudioFileCAFType
        case .wav: kAudioFileWAVEType
        case .flac: kAudioFileFLACType
        case .m4a: kAudioFileM4AType
        }
    }

    var title: String {
        switch self {
        case .caf: "CAF — Native PCM"
        case .wav: "WAV — Native PCM"
        case .wav24: "WAV — 24-bit PCM"
        case .wav16: "WAV — 16-bit PCM"
        case .flac24: "FLAC — 24-bit"
        case .flac16: "FLAC — 16-bit"
        case .alac: "ALAC — 24-bit"
        }
    }

    var shortLabel: String {
        switch self {
        case .caf: "CAF"
        case .wav: "WAV"
        case .wav24: "WAV 24-bit"
        case .wav16: "WAV 16-bit"
        case .flac24: "FLAC 24-bit"
        case .flac16: "FLAC 16-bit"
        case .alac: "ALAC 24-bit"
        }
    }

    var detail: String {
        switch self {
        case .caf: "Copies native PCM sample bytes without changing the archive."
        case .wav: "Preserves PCM sample values when WAV supports the native representation."
        case .wav24, .wav16:
            "Integer PCM. Float samples are rounded to the nearest value (ties away from zero) and saturated. No dither, gain or normalization."
        case .flac24, .flac16:
            "Lossless compression of integer PCM. Float samples are quantized first, so FLAC does not preserve arbitrary Float32 values."
        case .alac: "Lossless compression of 24-bit integer PCM in M4A. Float samples are quantized first."
        }
    }

    var compression: String {
        switch container {
        case .caf, .wav: "Uncompressed"
        case .flac, .m4a: "Lossless compression"
        }
    }

    /// PCM bytes per frame before compression, including a conservative container allowance.
    func estimatedBytes(frames: UInt64, format: NativePCM) -> UInt64? {
        let width = integerBits.map { $0 / 8 } ?? format.sampleBytes
        let (count, overflow) = frames.multipliedReportingOverflow(by: UInt64(width * format.channels))
        return overflow || count > UInt64.max - 65_536 ? nil : count + 65_536
    }

    /// Whether producing this format from the given source representation needs integer quantization.
    func quantizes(_ source: NativePCM) -> Bool {
        guard let bits = integerBits else { return false }
        return source.isFloat || source.sampleBytes * 8 > bits
    }
}

/// How a processed sample relates to the source sample.
enum ConversionPolicy: String, Codable, Sendable {
    /// Bytes are identical to the source PCM.
    case exactCopy
    /// Values are identical; only byte order changed for the container.
    case exactByteOrder
    /// Integer values move to a wider integer exactly (for example 16-bit to 24-bit).
    case exactIntegerWidening
    /// Integer values are rounded to fewer bits (for example 24-bit to 16-bit).
    case integerRequantization
    /// Float values are rounded to integers. Not a preservation of arbitrary float samples.
    case floatQuantization

    var isExact: Bool { self == .exactCopy || self == .exactByteOrder || self == .exactIntegerWidening }

    var label: String {
        switch self {
        case .exactCopy: "Exact native samples"
        case .exactByteOrder: "Exact native samples (byte order adjusted)"
        case .exactIntegerWidening: "Exact integer samples"
        case .integerRequantization: "Integer requantization (round half away from zero, saturate, no dither)"
        case .floatQuantization: "Float to integer quantization (round half away from zero, saturate, no dither)"
        }
    }
}

struct ConversionCounters: Codable, Sendable, Equatable {
    var saturatedSamples: UInt64 = 0
    var nonfiniteSamples: UInt64 = 0
}

struct ProcessingVerification: Codable, Sendable, Equatable {
    /// "full" decodes every output sample and compares a SHA-256 digest of the canonical PCM.
    let level: String
    let containerMatched: Bool
    let frames: UInt64
    let digest: String
}

/// Provenance of a recording produced by trimming or converting another recording.
/// A derivative has its own session UUID and never rewrites the source capture manifest.
struct AudioDerivation: Codable, Sendable, Equatable {
    enum Operation: String, Codable, Sendable {
        case trim, convert, trimAndConvert

        var label: String {
            switch self {
            case .trim: "Trimmed"
            case .convert: "Converted"
            case .trimAndConvert: "Trimmed and converted"
            }
        }
    }

    let sourceSessionID: UUID
    let sourceTitle: String
    let sourceFilename: String?
    let sourceFrameRange: Range<UInt64>
    let sourceFrameCount: UInt64
    let sourceSampleRate: Double
    /// The source's capture integrity at derivation time, for example "Complete" or "Incomplete".
    let sourceCaptureStatus: String
    /// Capture warnings and discontinuity evidence carried from the source.
    let sourceCaptureNotes: [String]
    let operation: Operation
    let outputFormat: AudioOutputFormat
    let outputFrameCount: UInt64
    let createdAt: Date
    let policy: ConversionPolicy
    let quantizationApplied: Bool
    let counters: ConversionCounters
    let verification: ProcessingVerification
    let flacCompressionLevel: Int?
    let processingComplete: Bool
}

/// Another verified file holding the same audio range as its session (for example a FLAC delivery).
struct AudioRendition: Codable, Sendable, Equatable, Identifiable {
    enum Role: String, Codable, Sendable {
        case delivery = "Delivery", alternative = "Alternative"
    }

    let id: UUID
    let role: Role
    var filename: String
    var identity: RecordingIdentity?
    let format: AudioOutputFormat
    let createdAt: Date
    let frames: UInt64
    let sampleRate: Double
    let policy: ConversionPolicy
    let counters: ConversionCounters
    let verification: ProcessingVerification

}
