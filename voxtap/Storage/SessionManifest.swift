import CoreAudio
import Foundation

struct WriterStats: Codable, Sendable {
    var framesWritten: UInt64 = 0
    var framesDequeued: UInt64 = 0
    var closed = false
    var maximumDrainDelaySeconds: Double?
    var waveformFramesSkipped: UInt64?
    var silentFrames: UInt64 = 0
    var nonfiniteSamples: UInt64 = 0
    var peak: Double = 0
    var sessionPeak: Double = 0
    var meterAvailable = false
    var rms: Double = 0
    var fileError: String?

    var peakDBFS: Double? { peak > 0 ? 20 * log10(peak) : nil }
}

struct CaptureStats: Codable, Sendable {
    let callbackCount: UInt64
    let emptyCallbacks: UInt64
    let invalidLayouts: UInt64
    let framesReceived: UInt64
    let framesDropped: UInt64
    let overflowCallbacks: UInt64
    let highWaterFrames: UInt64
    let maxCallbackFrames: UInt64
    let timestampDiscontinuities: UInt64
    let callbacksWithoutSampleTime: UInt64
    let firstHostTime: UInt64?
    let lastHostTime: UInt64?
    let queuedFrames: UInt64
    let framesAccepted: UInt64
    let packetsAccepted: UInt64
    let queuedPackets: UInt64
    let sampleCapacityFrames: UInt64
    let metadataCapacityPackets: UInt64
    let metadataHighWater: UInt64
    let sampleFullCallbacks: UInt64
    let metadataFullCallbacks: UInt64
    let oversizedCallbacks: UInt64
    let overlappingCallbackEvidence: UInt64
    let forwardSampleGaps: UInt64
    let backwardSampleJumps: UInt64
    let callbacksWithoutHostTime: UInt64
    let hostTimeRegressions: UInt64
    let observedClockDifferencePPM: Double?

    init(_ stats: VTMetrics = VTMetrics(), sampleRate: Double? = nil) {
        callbackCount = stats.callbacks
        emptyCallbacks = stats.emptyCallbacks
        invalidLayouts = stats.invalidLayouts
        framesReceived = stats.framesReceived
        framesDropped = stats.framesDropped
        overflowCallbacks = stats.overflowCallbacks
        highWaterFrames = stats.highWaterFrames
        maxCallbackFrames = stats.maxCallbackFrames
        timestampDiscontinuities = stats.timestampDiscontinuities
        callbacksWithoutSampleTime = stats.callbacksWithoutSampleTime
        firstHostTime = stats.firstHostTime == 0 ? nil : stats.firstHostTime
        lastHostTime = stats.lastHostTime == 0 ? nil : stats.lastHostTime
        queuedFrames = stats.queuedFrames
        framesAccepted = stats.framesAccepted
        packetsAccepted = stats.packetsAccepted
        queuedPackets = stats.queuedPackets
        sampleCapacityFrames = stats.sampleCapacityFrames
        metadataCapacityPackets = stats.metadataCapacityPackets
        metadataHighWater = stats.metadataHighWater
        sampleFullCallbacks = stats.sampleFullCallbacks
        metadataFullCallbacks = stats.metadataFullCallbacks
        oversizedCallbacks = stats.oversizedCallbacks
        overlappingCallbackEvidence = stats.overlappingCallbacks
        forwardSampleGaps = stats.forwardSampleGaps
        backwardSampleJumps = stats.backwardSampleJumps
        callbacksWithoutHostTime = stats.callbacksWithoutHostTime
        hostTimeRegressions = stats.hostTimeRegressions
        observedClockDifferencePPM = Self.clockDifference(stats, sampleRate: sampleRate)
    }

    var degraded: Bool {
        framesDropped > 0 || invalidLayouts > 0 || timestampDiscontinuities > 0 ||
            hostTimeRegressions > 0 || overlappingCallbackEvidence > 0
    }

    var sampleContinuityObserved: Bool {
        callbackCount >= 2 && framesReceived > 0 && framesDropped == 0 && callbacksWithoutSampleTime == 0 && timestampDiscontinuities == 0 &&
            invalidLayouts == 0 && emptyCallbacks == 0 && overlappingCallbackEvidence == 0
    }

    func effectiveBufferSeconds(sampleRate: Double) -> Double? {
        guard packetsAccepted > 0 else { return nil }
        let meanFrames = Double(framesAccepted) / Double(packetsAccepted)
        return min(Double(sampleCapacityFrames), Double(metadataCapacityPackets) * meanFrames) / sampleRate
    }

    private static func clockDifference(_ stats: VTMetrics, sampleRate: Double?) -> Double? {
        guard let sampleRate, stats.firstPairedHostTime > 0, stats.lastPairedHostTime > stats.firstPairedHostTime,
              stats.callbacksWithoutHostTime == 0, stats.callbacksWithoutSampleTime == 0,
              stats.invalidLayouts == 0, stats.emptyCallbacks == 0, stats.overlappingCallbacks == 0,
              stats.timestampDiscontinuities == 0, stats.hostTimeRegressions == 0 else { return nil }
        let hostSeconds = Double(AudioConvertHostTimeToNanos(stats.lastPairedHostTime - stats.firstPairedHostTime)) / 1e9
        guard hostSeconds >= 10 else { return nil }
        let sampleSeconds = (stats.lastPairedSampleTime - stats.firstPairedSampleTime) / sampleRate
        return (sampleSeconds / hostSeconds - 1) * 1e6
    }
}

struct FormatDetails: Codable, Sendable {
    let sampleRate: Double
    let channelCount: Int
    let sampleRepresentation: String
    let interleaved: Bool
    let bigEndian: Bool
    let bitsPerChannel: UInt32
    let bytesPerFrame: UInt32
    let formatID: UInt32
    let formatFlags: UInt32
    let bufferCount: Int
    let channelsPerBuffer: Int

    init(_ format: NativePCM) {
        sampleRate = format.rate
        channelCount = format.channels
        sampleRepresentation = format.representation
        interleaved = !format.isPlanar
        bigEndian = format.isBigEndian
        bitsPerChannel = format.asbd.mBitsPerChannel
        bytesPerFrame = format.asbd.mBytesPerFrame
        formatID = format.asbd.mFormatID
        formatFlags = format.asbd.mFormatFlags
        bufferCount = format.isPlanar ? format.channels : 1
        channelsPerBuffer = format.isPlanar ? 1 : format.channels
    }

    var summary: String { "\(sampleRate.formatted()) Hz · \(channelCount) ch · \(sampleRepresentation)" }
}

struct SessionManifest: Codable, Sendable {
    enum Status: String, Codable, Sendable {
        case complete, incomplete, failed

        var label: String {
            switch self {
            case .complete: "Complete"
            case .incomplete: "Incomplete"
            case .failed: "Failed"
            }
        }
    }

    /// How the capture ended, independently of whether its audio is intact.
    enum Termination: String, Codable, Sendable { case user, interrupted }

    let schemaVersion: Int
    let id: UUID
    let target: CaptureTarget
    let attemptedAt: Date
    let startedAt: Date?
    let endedAt: Date
    let format: FormatDetails?
    let capture: CaptureStats
    let writer: WriterStats
    let duration: Double
    let unconfirmedFrames: UInt64
    let dequeuedUnconfirmedFrames: UInt64
    let effectiveBufferSeconds: Double?
    let sampleContinuityObserved: Bool
    let accountingStable: Bool
    let startLatencySeconds: Double?
    let wallCaptureSeconds: Double?
    let finalizationSeconds: Double
    let fileVerification: CAFVerification?
    let restartRequired: Bool
    var diagnosticsError: String?
    let formatChanges: Int
    var outputFilename: String?
    let outputBytes: Int64?
    var status: Status
    var errors: [String]
    let warnings: [String]
    /// Absent in manifests written before Phase C.2.1.
    var termination: Termination? = nil

    /// The container closed and its stored frames match the writer's confirmed count.
    var containerFinalized: Bool {
        writer.closed && writer.fileError == nil && accountingStable && writer.framesWritten > 0 &&
            fileVerification?.storedFrames == writer.framesWritten
    }

    /// The user stopped the recording and its file is finalized. Capture errors, if any, stay in `errors`
    /// and keep `status` incomplete: this describes the lifecycle, not the integrity of the audio.
    var finishedNormally: Bool {
        status == .complete || (termination == .user && containerFinalized && outputFilename?.hasSuffix(".incomplete.caf") == false
            && outputFilename?.hasSuffix(".inprogress.caf") == false)
    }

    var outcomeLabel: String {
        guard finishedNormally else { return status.label }
        return status == .complete && warnings.isEmpty ? "Complete" : "Complete with warnings"
    }

    func write(to url: URL, exclusive: Bool = false) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "Infinity",
                                                                        negativeInfinity: "-Infinity", nan: "NaN")
        let data = try encoder.encode(self)
        guard exclusive else { try data.write(to: url, options: .atomic); return }
        let staging = url.deletingLastPathComponent().appendingPathComponent(".voxtap-\(UUID()).json")
        try data.write(to: staging, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: staging) }
        try moveRecordingExclusively(from: staging, to: url)
    }
}

struct SessionResult: Sendable {
    let manifest: SessionManifest
    let audioURL: URL?
    let manifestURL: URL?
    let audioIdentity: RecordingIdentity?
    let annotationsError: String?

    init(manifest: SessionManifest, audioURL: URL?, manifestURL: URL?,
         audioIdentity: RecordingIdentity? = nil, annotationsError: String? = nil) {
        self.manifest = manifest
        self.audioURL = audioURL
        self.manifestURL = manifestURL
        self.audioIdentity = audioIdentity
        self.annotationsError = annotationsError
    }

    func storedMetadata(in directory: URL) -> SessionMetadata? {
        try? SessionFiles.load(manifest.id, in: directory)
    }

    /// Once a canonical file has been committed, that association is authoritative.
    func canonicalFile(in directory: URL, metadata: SessionMetadata?) -> RecordingFile? {
        if let identity = metadata?.audioIdentity {
            guard let url = SessionFiles.child(metadata?.audioFilename, of: directory) else { return nil }
            return RecordingFile(url: url, identity: identity).available
        }
        guard let audioURL, let audioIdentity else { return nil }
        return RecordingFile(url: audioURL, identity: audioIdentity).available
    }
}

struct LiveCapture: Sendable {
    let format: FormatDetails
    let capture: CaptureStats
    let writer: WriterStats
    let targetOutputRunning: Bool
    let formatWarning: String?
    var startedAt: Date? = nil
    var visuals: CaptureVisuals? = nil

    var duration: Double { Double(writer.framesWritten) / format.sampleRate }
    var approximateBytes: Int64 { Int64(writer.framesWritten) * Int64(format.channelCount) * Int64(format.bitsPerChannel / 8) }
}
