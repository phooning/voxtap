import CoreAudio
import Foundation

struct WaveformRange: Codable, Sendable, Equatable {
    let minimum: Float
    let maximum: Float
    var peak: Float { max(abs(minimum), abs(maximum)) }
}

struct WaveformBin: Codable, Sendable, Equatable {
    let start: UInt64
    let end: UInt64
    let combined: WaveformRange?
    let left: WaveformRange?
    let right: WaveformRange?
    var timingGap = false
}

struct WaveformData: Codable, Sendable, Equatable {
    let bins: [WaveformBin]
    let timeline: Range<UInt64>
    let rate: Double
    let channels: Int
    var sampleBytes: Int? = nil
    var observedEnd: UInt64? = nil
}

struct CaptureVisuals: Sendable {
    let waveform: WaveformData
    let timestamp: Double
    let pendingStart: UInt64?
}

struct WaveformReducer {
    private let format: NativePCM
    let window: UInt64
    private(set) var start: UInt64 = 0
    private(set) var count: UInt64 = 0
    private var extrema: [VTExtrema]
    private var gap = false

    init(format: NativePCM, window: UInt64) {
        self.format = format
        self.window = max(1, window)
        extrema = Array(repeating: VTExtrema(), count: format.channels)
    }

    mutating func reset(at frame: UInt64) {
        start = frame
        count = 0
        gap = false
        for index in extrema.indices { extrema[index] = VTExtrema() }
    }

    mutating func append(_ bytes: UnsafeRawPointer, frames: Int, at position: UInt64, timingGap: Bool = false,
                         emit: (WaveformBin) -> Void) {
        if start + count != position {
            if let partial { emit(partial) }
            reset(at: position)
        }
        gap = gap || timingGap
        var offset = 0
        while offset < frames {
            let take = min(frames - offset, Int(window - count))
            let pointer = bytes + offset * format.frameBytes
            extrema.withUnsafeMutableBufferPointer { buffer in
                if let entries = buffer.baseAddress {
                    vt_pcm_extrema(pointer, UInt32(take), UInt32(format.channels), UInt32(format.sampleBytes),
                                   format.isFloat, format.isBigEndian, entries)
                }
            }
            count += UInt64(take)
            offset += take
            if count == window, let bin = partial {
                emit(bin)
                reset(at: start + window)
            }
        }
    }

    var partial: WaveformBin? {
        guard count > 0 else { return nil }
        var low = Float.infinity
        var high = -Float.infinity
        for channel in extrema where channel.valid {
            low = min(low, channel.minimum)
            high = max(high, channel.maximum)
        }
        func channel(_ index: Int) -> WaveformRange? {
            let value = extrema[index]
            return value.valid ? WaveformRange(minimum: value.minimum, maximum: value.maximum) : nil
        }
        return WaveformBin(start: start, end: start + count,
                           combined: low.isFinite ? WaveformRange(minimum: low, maximum: high) : nil,
                           left: format.channels == 2 ? channel(0) : nil,
                           right: format.channels == 2 ? channel(1) : nil, timingGap: gap)
    }
}

struct WaveformHistory {
    private var entries: [WaveformBin?]
    private var cursor = 0
    private var count = 0

    init(capacity: Int) { entries = Array(repeating: nil, count: max(1, capacity)) }

    mutating func append(_ bin: WaveformBin) {
        entries[cursor] = bin
        cursor = (cursor + 1) % entries.count
        count = min(entries.count, count + 1)
    }

    func values(after frame: UInt64, through end: UInt64 = .max) -> [WaveformBin] {
        let first = (cursor + entries.count - count) % entries.count
        return (0..<count).compactMap { offset in
            guard let bin = entries[(first + offset) % entries.count], bin.end > frame, bin.end <= end else { return nil }
            return bin
        }
    }
}

final class CapturePresentation: @unchecked Sendable {
    private let lock = NSLock()
    private let format: NativePCM
    private var reducer: WaveformReducer
    private var history = WaveformHistory(capacity: 3_105)
    private var lastSampleTime: Double?
    private var previousEnd: UInt64?

    init(_ format: NativePCM) {
        self.format = format
        reducer = WaveformReducer(format: format, window: UInt64(max(1, (format.rate / 100).rounded())))
    }

    @discardableResult
    func append(_ bytes: UnsafeRawPointer, frames: UInt32, position: UInt64, timestamp: AudioTimeStamp) -> Bool {
        guard lock.try() else { return false }
        defer { lock.unlock() }
        let sample = timestamp.mFlags.contains(.sampleTimeValid) && timestamp.mSampleTime.isFinite ? timestamp.mSampleTime : nil
        let gap = previousEnd == position && (sample.flatMap { now in
            lastSampleTime.map { abs(now - $0) > 0.5 }
        } ?? false)
        previousEnd = position + UInt64(frames)
        lastSampleTime = sample.map { $0 + Double(frames) }
        reducer.append(bytes, frames: Int(frames), at: position, timingGap: gap) { history.append($0) }
        return true
    }

    func snapshot(seconds: Int, end: UInt64) -> CaptureVisuals {
        lock.withLock {
            let width = UInt64(format.rate * Double(seconds))
            let begin = end - min(end, width)
            let margin = UInt64(format.rate)
            let timeline = begin..<max(width, end)
            // Keep one second left of the latest viewport for the delayed display clock.
            let bins = history.values(after: begin - min(begin, margin), through: end)
            return CaptureVisuals(waveform: WaveformData(bins: bins, timeline: timeline, rate: format.rate,
                                                        channels: format.channels, observedEnd: end),
                                  timestamp: visualizationTime(),
                                  pendingStart: reducer.partial.map { min(end, $0.start) })
        }
    }
}

struct WaveformViewport: Equatable {
    let total: UInt64
    private(set) var visible: Range<UInt64>

    init(total: UInt64) {
        self.total = total
        visible = 0..<total
    }

    mutating func fit(_ range: Range<UInt64>) {
        let start = min(range.lowerBound, total)
        let end = min(range.upperBound, total)
        if start < end { visible = start..<end }
    }

    mutating func zoom(inward: Bool, around anchor: UInt64, minimumSpan: UInt64) {
        let span = visible.upperBound - visible.lowerBound
        let next = inward ? min(span, max(max(1, minimumSpan), span / 2)) : span + min(span, total - span)
        center(at: anchor, span: next)
    }

    mutating func pan(direction: Int) {
        let span = visible.upperBound - visible.lowerBound
        let stride = max(1, span / 4)
        let start = visible.lowerBound
        let next = direction < 0 ? start - min(start, stride) : start + min(stride, total - visible.upperBound)
        visible = next..<(next + span)
    }

    mutating func center(at frame: UInt64, span: UInt64? = nil) {
        let width = min(total, span ?? (visible.upperBound - visible.lowerBound))
        let start = min(frame - min(frame, width / 2), total - width)
        visible = start..<(start + width)
    }

    static func fraction(of frame: UInt64, in range: Range<UInt64>) -> Double {
        guard !range.isEmpty else { return 0 }
        let clamped = min(range.upperBound, max(range.lowerBound, frame))
        return Double(clamped - range.lowerBound) / Double(range.upperBound - range.lowerBound)
    }

    static func frame(at fraction: Double, in range: Range<UInt64>) -> UInt64 {
        guard fraction.isFinite, fraction > 0 else { return range.lowerBound }
        guard fraction < 1 else { return range.upperBound }
        let span = range.upperBound - range.lowerBound
        let offset = (fraction * Double(span)).rounded()
        if offset >= Double(span) { return range.upperBound }
        return range.lowerBound + UInt64(offset)
    }

    struct Column {
        var start: UInt64
        var end: UInt64
        var first: WaveformRange?
        var second: WaveformRange?
        var timingGap: Bool
    }

    static func columns(_ data: WaveformData, count: Int, stereo: Bool) -> [Column?] {
        guard count > 0 else { return [] }
        var output = Array<Column?>(repeating: nil, count: count)
        for bin in data.bins where bin.start < data.timeline.upperBound && bin.end > data.timeline.lowerBound {
            let start = max(data.timeline.lowerBound, bin.start), end = min(data.timeline.upperBound, bin.end)
            let middle = start + (end - start) / 2
            let index = min(count - 1, Int(fraction(of: middle, in: data.timeline) * Double(count)))
            let first = stereo ? bin.left : bin.combined
            if var entry = output[index] {
                entry.end = max(entry.end, end)
                entry.first = merge(entry.first, first)
                entry.second = merge(entry.second, stereo ? bin.right : nil)
                entry.timingGap = entry.timingGap || bin.timingGap
                output[index] = entry
            } else {
                output[index] = Column(start: start, end: end, first: first, second: stereo ? bin.right : nil,
                                       timingGap: bin.timingGap)
            }
        }
        return output
    }

    private static func merge(_ lhs: WaveformRange?, _ rhs: WaveformRange?) -> WaveformRange? {
        guard let lhs, let rhs else { return lhs ?? rhs }
        return WaveformRange(minimum: min(lhs.minimum, rhs.minimum), maximum: max(lhs.maximum, rhs.maximum))
    }
}
