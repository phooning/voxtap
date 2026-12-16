import AVFoundation
import Darwin
import Foundation

struct ProgressSignal {
    let rate: Int
    let seed: UInt64
    static let marker: Float = 0.625

    func values(at frame: Int64) -> (Float, Float) {
        if frame % Int64(rate) == 0 {
            return (Self.marker, -0.5 - Float(frame / Int64(rate)) / 131_072)
        }
        let left = Self.noise(UInt64(frame) &+ seed)
        let right = Self.noise(UInt64(frame) &+ seed &+ 0x17a23b9ca32589df)
        return (left, right)
    }

    private static func noise(_ input: UInt64) -> Float {
        var z = input &+ 0x9e3779b97f4a7c15
        z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9
        z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
        return Float(Int((z ^ (z >> 31)) & 0xffff) + 1 - 32_768) / 1_048_576
    }

    func fill(_ buffer: AVAudioPCMBuffer, second: Int, silent: Bool = false) {
        guard let channels = buffer.floatChannelData else { return }
        buffer.frameLength = AVAudioFrameCount(rate)
        let start = Int64(second) * Int64(rate)
        for frame in 0..<rate {
            let (left, right) = silent ? (0, 0) : values(at: start + Int64(frame))
            channels[0][frame] = left
            channels[1][frame] = right
        }
    }

    func markerFrame(left: Float, right: Float) -> Int64? {
        guard left == Self.marker, right.isFinite, (-0.8 ... -0.5).contains(right) else { return nil }
        let second = (-0.5 - right) * 131_072
        guard second == second.rounded(.towardZero) else { return nil }
        return Int64(second) * Int64(rate)
    }
}

final class ProgressPlayback: @unchecked Sendable {
    private let queue = DispatchQueue(label: "VoxTap synthetic playback")
    private let signal: ProgressSignal
    private let player: AVAudioPlayerNode
    private let buffers: [AVAudioPCMBuffer]
    private let limit: Int
    private let silent: Bool
    private var nextSecond = 0

    init(player: AVAudioPlayerNode, format: AVAudioFormat, seconds: Int, seed: UInt64, silent: Bool) throws {
        self.player = player
        signal = ProgressSignal(rate: Int(format.sampleRate), seed: seed)
        limit = seconds + 1
        self.silent = silent
        buffers = try (0..<4).map { _ in
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(format.sampleRate)) else {
                throw HarnessError.invalid("Could not allocate the streaming test buffers.")
            }
            return buffer
        }
    }

    func start() {
        queue.sync {
            for slot in buffers.indices { schedule(slot) }
            player.play()
        }
    }

    private func schedule(_ slot: Int) {
        guard nextSecond < limit else { return }
        let buffer = buffers[slot]
        signal.fill(buffer, second: nextSecond, silent: silent)
        nextSecond += 1
        player.scheduleBuffer(buffer, completionCallbackType: .dataConsumed) { [weak self] _ in
            self?.queue.async { [weak self] in self?.schedule(slot) }
        }
    }

    func stop() {
        queue.sync {
            nextSecond = limit
            player.stop()
        }
    }
}

func verifyProgress(_ url: URL, rate: Int, seed: UInt64) throws {
    guard (8_000...192_000).contains(rate) else { throw HarnessError.invalid("Unsupported test rate.") }
    let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
    guard file.fileFormat.channelCount == 2, file.fileFormat.sampleRate == Double(rate),
          file.fileFormat.commonFormat == .pcmFormatFloat32,
          let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 32_768),
          let channels = buffer.floatChannelData else {
        throw HarnessError.invalid("Progress verification requires native stereo Float32 at \(rate) Hz.")
    }
    let signal = ProgressSignal(rate: rate, seed: seed)
    var offset: Int64?
    var position: Int64 = 0
    var aligned: Int64 = 0
    var markers = 0
    var markerErrors = 0
    var mismatchSamples: Int64 = 0
    var maximumError: Float = 0
    var nonfinite = 0
    var previousMarkerPosition: Int64?

    while file.framePosition < file.length {
        try file.read(into: buffer)
        guard buffer.frameLength > 0 else { break }
        for i in 0..<Int(buffer.frameLength) {
            let left = channels[0][i], right = channels[1][i]
            if let source = signal.markerFrame(left: left, right: right) {
                if let offset {
                    if source != position + offset || position - (previousMarkerPosition ?? position) != rate {
                        markerErrors += 1
                    }
                } else {
                    offset = source - position
                }
                markers += 1
                previousMarkerPosition = position
            }
            if let offset {
                let frame = position + offset
                let expected = signal.values(at: frame)
                if left.bitPattern != expected.0.bitPattern { mismatchSamples += 1 }
                if right.bitPattern != expected.1.bitPattern { mismatchSamples += 1 }
                if !left.isFinite || !right.isFinite { nonfinite += 1 }
                maximumError = max(maximumError, abs(left - expected.0), abs(right - expected.1))
                if frame % Int64(rate) == 0, signal.markerFrame(left: left, right: right) == nil { markerErrors += 1 }
                aligned += 1
            }
            position += 1
        }
    }
    let coverage = position > 0 ? Double(aligned) / Double(position) * 100 : 0
    print("recorded_frames=\(file.length) aligned_frames=\(aligned) coverage_percent=\(coverage)")
    print("unverified_leading_frames=\(position - aligned) unverified_trailing_frames=\(file.length - position)")
    print("markers=\(markers) marker_spacing_errors=\(markerErrors) mismatch_samples=\(mismatchSamples) max_sample_error=\(maximumError) nonfinite_frames=\(nonfinite)")
    guard markers >= 2 else { throw HarnessError.invalid("Alignment is ambiguous: fewer than two numbered markers.") }
    guard mismatchSamples == 0, markerErrors == 0, nonfinite == 0, position == file.length else {
        throw HarnessError.invalid("The aligned recording differs from the continuous reference.")
    }
}
