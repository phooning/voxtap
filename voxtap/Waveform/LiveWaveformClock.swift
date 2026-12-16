import Foundation

struct LiveWaveformClock {
    static let delay = 0.150
    private var observations: [(time: Double, frame: UInt64)] = []

    mutating func observe(end: UInt64, at time: Double) {
        if let last = observations.last {
            if end < last.frame { observations.removeAll(keepingCapacity: true) }
            else if time <= last.time { return }
        }
        if observations.count == 8 { observations.removeFirst() }
        observations.append((time, end))
    }

    func frame(at displayTime: Double) -> Double {
        guard let first = observations.first else { return 0 }
        let time = displayTime - Self.delay
        var previous = first
        for next in observations.dropFirst() {
            if time <= next.time {
                let fraction = max(0, (time - previous.time) / (next.time - previous.time))
                return Double(previous.frame) + Double(next.frame - previous.frame) * fraction
            }
            previous = next
        }
        return Double(previous.frame)
    }
}
