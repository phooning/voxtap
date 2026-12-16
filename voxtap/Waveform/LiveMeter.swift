import Foundation
import QuartzCore

func visualizationTime() -> Double { CACurrentMediaTime() }

struct MeterBatch {
    var channels: [VTChannelPeak]
    var sumSquares: Double = 0
    var sampleCount: UInt64 = 0

    init(channels: Int) { self.channels = Array(repeating: VTChannelPeak(), count: channels) }

    mutating func clear() {
        for channel in channels.indices { channels[channel] = VTChannelPeak() }
        sumSquares = 0
        sampleCount = 0
    }

    mutating func merge(_ other: Self) {
        for channel in channels.indices {
            channels[channel].peak = max(channels[channel].peak, other.channels[channel].peak)
            channels[channel].clipped = channels[channel].clipped || other.channels[channel].clipped
        }
        sumSquares += other.sumSquares
        sampleCount += other.sampleCount
    }

    var rms: Double? { sampleCount == 0 ? nil : sqrt(sumSquares / Double(sampleCount)) }
}

// One active meter (full recorder or compact recorder) consumes the merged batches. Locks
// protect only bounded value transfers. A missed publish is carried by the writer to its next drain.
final class PresentationAccess: @unchecked Sendable {
    struct Configuration {
        var seconds: Int?
        var reset = 0
        var waveform = true
        var revision = 0
    }

    private let lock = NSLock()
    private var settings = Configuration()
    private var pending = MeterBatch(channels: 0)
    private var timestamp = 0.0
    private var sessionPeak = 0.0
    private var clipping: UInt32 = 0

    func configure(seconds: Int?, waveform: Bool = true) {
        lock.withLock {
            if (settings.seconds == nil) != (seconds == nil) {
                settings.revision += 1
                pending.clear()
            }
            settings.seconds = seconds
            settings.waveform = waveform
        }
    }

    func resetHolds() {
        lock.withLock {
            settings.reset += 1
            pending.clear()
            clipping = 0
        }
    }

    func current() -> Configuration { lock.withLock { settings } }

    func writerConfiguration() -> Configuration? {
        guard lock.try() else { return nil }
        defer { lock.unlock() }
        return settings
    }

    func publish(_ batch: MeterBatch, at time: Double, peak: Double, clipping: UInt32,
                 reset: Int, revision: Int) -> Bool {
        guard lock.try() else { return false }
        defer { lock.unlock() }
        guard settings.reset == reset, settings.revision == revision, settings.seconds != nil else { return true }
        if pending.channels.count != batch.channels.count {
            pending = MeterBatch(channels: batch.channels.count)
        }
        pending.merge(batch)
        timestamp = time
        sessionPeak = peak
        self.clipping = clipping
        return true
    }

    func discardPending() { lock.withLock { pending.clear() } }

    func take(into batch: inout MeterBatch) -> (available: Bool, time: Double, peak: Double, clipping: UInt32, reset: Int) {
        lock.withLock {
            let available = pending.sampleCount > 0 && pending.channels.count == batch.channels.count
            if available {
                batch.clear()
                swap(&batch, &pending)
            }
            return (available, timestamp, sessionPeak, clipping, settings.reset)
        }
    }

}

struct MeterMotion {
    static let holdDuration = 0.9
    static let readoutInterval = 0.125
    static let freshness = 0.25
    static let attack = 0.010  // Exponential time constant.
    static let release = 0.350 // Time to traverse the full 60 dB scale.
    var level = 0.0
    private(set) var held = 0.0
    private var expires = 0.0
    private var latestPeak = 0.0
    private var latestTime = -Double.infinity

    mutating func observe(_ peak: Double, at time: Double) {
        latestPeak = peak
        latestTime = time
        if peak >= held || time >= expires {
            held = peak
            expires = time + Self.holdDuration
        }
    }

    mutating func expire(at time: Double) {
        if time >= expires {
            held = time - latestTime <= Self.freshness ? latestPeak : 0
            expires = held > 0 ? latestTime + Self.holdDuration : time
        }
    }

    mutating func advance(toward target: Double, elapsed: Double) {
        if target >= level {
            level += (target - level) * -expm1(-elapsed / Self.attack)
        } else {
            level = max(target, level - elapsed / Self.release)
        }
    }

    static func position(_ amplitude: Double) -> Double {
        amplitude > 0 ? max(0, min(1, (20 * log10(amplitude) + 60) / 60)) : 0
    }
}
