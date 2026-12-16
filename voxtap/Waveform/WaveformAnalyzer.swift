import Foundation

enum WaveformAnalyzer {
    struct Fingerprint: Codable, Equatable {
        let identity: RecordingIdentity
        let modified: Date
        let bytes: Int

        init?(_ url: URL) {
            guard let identity = RecordingIdentity.read(url),
                  let attributes = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                  let bytes = attributes.fileSize, let modified = attributes.contentModificationDate else { return nil }
            self.identity = identity
            self.modified = modified
            self.bytes = bytes
        }
    }

    private struct Cache: Codable {
        let version: Int
        let fingerprint: Fingerprint
        let waveform: WaveformData
    }

    static func load(_ url: URL, sessionID: UUID?, cacheDirectory: URL? = nil) throws -> WaveformData {
        guard let fingerprint = Fingerprint(url) else { throw CaptureError("The recording is unavailable.") }
        let directory = cacheDirectory ?? URL.cachesDirectory.appendingPathComponent("VoxTap/Waveforms", isDirectory: true)
        let cache = sessionID.map { directory.appendingPathComponent("\($0.uuidString).json") }
        if let cache, let size = try? cache.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 2_000_000,
           let saved = try? JSONDecoder().decode(Cache.self, from: Data(contentsOf: cache)),
           saved.version == 2, saved.fingerprint == fingerprint, valid(saved.waveform) {
            return saved.waveform
        }
        let source = try AudioReader(url)
        let waveform = try reduce(source, range: 0..<source.frames)
        try Task.checkCancellation()
        if let cache, Fingerprint(url) == fingerprint {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? JSONEncoder().encode(Cache(version: 2, fingerprint: fingerprint, waveform: waveform))
                .write(to: cache, options: .atomic)
        }
        return waveform
    }

    static func detail(_ url: URL, range: Range<UInt64>) throws -> WaveformData? {
        try Task.checkCancellation()
        let source = try AudioReader(url)
        let span = range.upperBound - range.lowerBound
        // Bound fine reads by bytes as well as time for unusual PCM formats.
        guard !range.isEmpty, range.upperBound <= source.frames,
              Double(span) <= source.format.rate * 120,
              span <= 64 * 1_048_576 / UInt64(source.format.frameBytes) else { return nil }
        return try reduce(source, range: range)
    }

    private static func reduce(_ source: AudioReader, range: Range<UInt64>) throws -> WaveformData {
        let bytes = 8_192 * source.format.frameBytes
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: 16)
        defer { buffer.deallocate() }
        let span = range.upperBound - range.lowerBound
        let window = span / 2_048 + (span.isMultiple(of: 2_048) ? 0 : 1)
        var reducer = WaveformReducer(format: source.format, window: window)
        var bins: [WaveformBin] = []
        bins.reserveCapacity(Int(min(span, 2_048)))
        var position = range.lowerBound
        while position < range.upperBound {
            try Task.checkCancellation()
            let count = Int(min(8_192, range.upperBound - position))
            let frames = try source.read(from: position, count: count, into: buffer)
            reducer.append(buffer, frames: frames, at: position) { bins.append($0) }
            position += UInt64(frames)
        }
        if let tail = reducer.partial { bins.append(tail) }
        return WaveformData(bins: bins, timeline: range, rate: source.format.rate,
                            channels: source.format.channels, sampleBytes: source.format.sampleBytes)
    }

    private static func valid(_ data: WaveformData) -> Bool {
        guard data.timeline.lowerBound == 0, data.rate.isFinite, data.rate > 0, (1...32).contains(data.channels),
              data.bins.count <= 2_048 else { return false }
        var end: UInt64 = 0
        for bin in data.bins {
            guard bin.start == end, bin.end > end, bin.end <= data.timeline.upperBound else { return false }
            for range in [bin.combined, bin.left, bin.right].compactMap({ $0 }) {
                guard range.minimum.isFinite, range.maximum.isFinite, range.minimum <= range.maximum else { return false }
            }
            end = bin.end
        }
        return end == data.timeline.upperBound
    }

}
