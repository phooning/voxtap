import Foundation

/// A retained half-open frame range `[start, end)` within a recording of `total` frames.
/// Boundaries are integer frames; time is only a presentation of those frames.
struct TrimRange: Equatable, Sendable {
    let total: UInt64
    private(set) var start: UInt64
    private(set) var end: UInt64

    init(total: UInt64, retained: Range<UInt64>? = nil) {
        self.total = total
        start = 0
        end = total
        if let retained, retained.lowerBound < retained.upperBound, retained.upperBound <= total {
            start = retained.lowerBound
            end = retained.upperBound
        }
    }

    var retained: Range<UInt64> { start..<end }
    var count: UInt64 { end - start }
    var isWhole: Bool { start == 0 && end == total }
    var isValid: Bool { total > 0 && start < end && end <= total }

    /// Keeps at least one frame: `0 <= start < end <= total`.
    mutating func setStart(_ frame: UInt64) {
        guard total > 0 else { return }
        start = min(frame, end - 1)
    }

    mutating func setEnd(_ frame: UInt64) {
        guard total > 0 else { return }
        end = min(max(frame, start + 1), total)
    }

    mutating func nudge(start delta: Int64) { setStart(Self.offset(start, by: delta)) }
    mutating func nudge(end delta: Int64) { setEnd(Self.offset(end, by: delta)) }

    mutating func reset() {
        start = 0
        end = total
    }

    private static func offset(_ value: UInt64, by delta: Int64) -> UInt64 {
        delta < 0 ? value - min(value, delta.magnitude) : value.addingReportingOverflow(UInt64(delta)).partialValue
    }

    // MARK: Time presentation

    /// Rounds a frame position to the nearest millisecond (half up) using integer arithmetic.
    static func milliseconds(_ frame: UInt64, rate: Double) -> UInt64 {
        guard rate > 0, rate.isFinite else { return 0 }
        if rate == rate.rounded(), rate <= Double(UInt32.max) {
            let hz = UInt64(rate)
            let product = frame.multipliedFullWidth(by: 1_000)
            let (quotient, remainder) = hz.dividingFullWidth((product.high, product.low))
            return remainder * 2 >= hz ? quotient + 1 : quotient
        }
        return UInt64((Double(frame) * 1_000 / rate).rounded())
    }

    /// `HH:MM:SS.mmm` for the nearest millisecond.
    static func timestamp(_ frame: UInt64, rate: Double) -> String {
        let total = milliseconds(frame, rate: rate)
        let seconds = total / 1_000
        return String(format: "%02llu:%02llu:%02llu.%03llu", seconds / 3_600, seconds % 3_600 / 60, seconds % 60, total % 1_000)
    }

    /// The frame nearest a whole millisecond position, matching what `frame(from:)` returns for `timestamp(_:)`.
    static func roundedToMillisecond(_ frame: UInt64, rate: Double) -> UInt64 {
        frameAt(units: milliseconds(frame, rate: rate), digits: 3, rate: rate)
    }

    /// Parses `S`, `M:SS`, or `H:MM:SS` with an optional fraction of up to nine digits and returns
    /// the nearest frame (half up), clamped to `limit`. Returns nil for malformed input.
    static func frame(from text: String, rate: Double, limit: UInt64) -> UInt64? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, rate > 0, rate.isFinite else { return nil }
        let pieces = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        guard (1...3).contains(pieces.count) else { return nil }
        let last = pieces[pieces.count - 1].split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(last.count), let secondsWhole = UInt64(last[0]), !last[0].isEmpty else { return nil }
        let fraction = last.count == 2 ? String(last[1]) : ""
        guard fraction.count <= 9, fraction.allSatisfy(\.isASCII), fraction.isEmpty || UInt64(fraction) != nil else { return nil }
        var units: [UInt64] = []
        for piece in pieces.dropLast() {
            guard let value = UInt64(piece), !piece.isEmpty, piece.allSatisfy(\.isASCII) else { return nil }
            units.append(value)
        }
        if !units.isEmpty, secondsWhole >= 60 { return nil }
        if units.count == 2, units[1] >= 60 { return nil }
        var seconds = secondsWhole
        for (index, value) in units.reversed().enumerated() {
            let (scaled, overflow) = value.multipliedReportingOverflow(by: index == 0 ? 60 : 3_600)
            guard !overflow else { return min(limit, .max) }
            let (sum, carry) = seconds.addingReportingOverflow(scaled)
            guard !carry else { return limit }
            seconds = sum
        }
        let digits = fraction.count
        var scale: UInt64 = 1
        for _ in 0..<digits { scale *= 10 }
        let (whole, overflow) = seconds.multipliedReportingOverflow(by: scale)
        guard !overflow else { return limit }
        let (units64, carry) = whole.addingReportingOverflow(UInt64(fraction) ?? 0)
        guard !carry else { return limit }
        return min(limit, frameAt(units: units64, digits: digits, rate: rate))
    }

    /// Converts `value / 10^digits` seconds to the nearest frame (half up).
    private static func frameAt(units value: UInt64, digits: Int, rate: Double) -> UInt64 {
        var scale: UInt64 = 1
        for _ in 0..<digits { scale *= 10 }
        if rate == rate.rounded(), rate <= Double(UInt32.max) {
            let product = value.multipliedFullWidth(by: UInt64(rate))
            guard product.high < scale else { return .max }
            let (quotient, remainder) = scale.dividingFullWidth(product)
            return remainder * 2 >= scale ? quotient + 1 : quotient
        }
        let estimate = (Double(value) / Double(scale) * rate).rounded()
        return estimate >= Double(UInt64.max) ? .max : UInt64(estimate)
    }
}

extension AudioProcessor {
    /// Whether a standard RIFF/WAVE data chunk of this size, plus a header and metadata allowance,
    /// fits the 32-bit chunk sizes. Uses 64-bit arithmetic throughout.
    static func wavDataFits(frames: UInt64, frameBytes: Int) -> Bool {
        let (bytes, overflow) = frames.multipliedReportingOverflow(by: UInt64(frameBytes))
        guard !overflow else { return false }
        let (total, carry) = bytes.addingReportingOverflow(65_536)
        return !carry && total <= maximumWAVBytes
    }
}
