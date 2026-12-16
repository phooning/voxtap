import Foundation

struct AppPreferences: Codable, Equatable {
    var order: String = SessionNaming.Order.dateFirst.rawValue
    var includeSource = false
    var waveformSeconds = 15
    var separateStereo = false
    var showRMS = true
    var warningMiB = 512
    var exportFormat = "wav"
    var playbackSpeed = 1.0
    var playbackVolume = 0.85
    var lastBundleID: String?
    var restoreSource: Bool?
    var reuseTitle: Bool?
    var showWaveform: Bool?
    var appearance: String?
    var favoriteSources: [String]?
    var recentSources: [String]?
    // Phase C.2 delivery preferences. Optional keys keep earlier stored preferences decodable.
    // nil also means false for preferences written by earlier versions.
    var appendRecordingDate: Bool?
    var outputFormat: String?
    var integerBits: Int?
    var autoConvert: Bool?
    var keepOriginal: Bool?
    var askBeforeReplacing: Bool?
    var exportDirectory: String?
    var flacLevel: Int?
    var openReviewAfterRecording: Bool?

    var deliveryFormat: AudioOutputFormat {
        get { outputFormat.flatMap(AudioOutputFormat.init(rawValue:)) ?? .caf }
        set { outputFormat = newValue.rawValue }
    }
    var preferredIntegerBits: Int { integerBits == 16 ? 16 : 24 }
    var convertsAfterRecording: Bool { deliveryFormat != .caf && autoConvert != false }
    var keepsOriginal: Bool { keepOriginal != false }
    var flacCompressionLevel: Int { min(8, max(0, flacLevel ?? 5)) }

    var naming: SessionNaming {
        let saved = SessionNaming.Order(rawValue: order) ?? .dateFirst
        let datedOrder: SessionNaming.Order = saved == .titleFirst ? .titleFirst : .dateFirst
        return SessionNaming(order: appendRecordingDate == true ? datedOrder : .titleOnly,
                             includeSource: includeSource)
    }
}

struct StorageForecast: Equatable, Sendable {
    let availableBytes: Int64
    let measuredAt: Date

    static let assumedRate = 384_000.0

    static func read(_ destination: URL, allowParent: Bool = true) -> Self? {
        var url = destination
        while true {
            if let bytes = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity,
               bytes >= 0 {
                return Self(availableBytes: Int64(bytes), measuredAt: Date())
            }
            let parent = url.deletingLastPathComponent()
            if !allowParent || parent.path == url.path { return nil }
            url = parent
        }
    }

    func isCritical(bytesPerSecond: Double) -> Bool {
        Double(availableBytes) <= max(32 * 1_048_576, bytesPerSecond * 30)
    }
}
