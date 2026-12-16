import AVFoundation
import CoreAudio
import Darwin
import Foundation

enum HarnessError: LocalizedError {
    case usage
    case invalid(String)

    var errorDescription: String? {
        switch self {
        case .usage:
            """
            Usage
              voxtap-signal play [seconds]
              voxtap-signal play-progress <seconds> <seed>
              voxtap-signal play-silent <seconds>
              voxtap-signal verify-progress <capture.caf> <playback-sample-rate> <seed>
              voxtap-signal reference <new.caf> [sample-rate]
              voxtap-signal verify <capture.caf> <playback-sample-rate>

            Capture at least 12 seconds of playback at the printed sample rate.
            """
        case .invalid(let message): message
        }
    }
}

struct SequencePCM {
    let rate: Int

    var frames: AVAudioFrameCount { AVAudioFrameCount(rate * 5) }

    func buffer() throws -> AVAudioPCMBuffer {
        guard (8_000...192_000).contains(rate),
              let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 2),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let channels = buffer.floatChannelData else {
            throw HarnessError.invalid("Could not allocate a stereo Float32 generator buffer.")
        }
        buffer.frameLength = frames
        var random: UInt32 = 0x42_5A_19_37

        func noise() -> Float {
            random ^= random << 13
            random ^= random >> 17
            random ^= random << 5
            return (Float(Int32(bitPattern: random)) / 2_147_483_648) * 0.15
        }

        for frame in 0..<Int(frames) {
            let offset = frame % rate
            let seconds = Double(offset) / Double(rate)
            let (left, right): (Float, Float)
            switch frame / rate {
            case 0:
                // A unique sync marker, followed by unequal impulses and quiet.
                if offset == rate / 8 { (left, right) = (0.75, -0.625) }
                else if offset == rate / 4 { (left, right) = (0.5, 0) }
                else if offset == rate / 2 { (left, right) = (0, -0.375) }
                else { (left, right) = (0, 0) }
            case 1:
                (left, right) = (0.25 * Float(sin(2 * .pi * 997 * seconds)),
                                 0.125 * Float(sin(2 * .pi * 1601 * seconds)))
            case 2: (left, right) = (0, 0)
            case 3: (left, right) = (noise(), noise())
            default:
                (left, right) = (0.125 * Float(sin(2 * .pi * 503 * seconds)), 0)
            }
            channels[0][frame] = left
            channels[1][frame] = right
        }
        return buffer
    }
}

func play(seconds: Int, progressiveSeed: UInt64? = nil, silent: Bool = false) throws {
    guard seconds <= 36_000 else { throw HarnessError.invalid("Playback is limited to ten hours per invocation.") }
    var property = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var output = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &property, 0, nil, &size, &output)
    guard status == noErr, output != kAudioObjectUnknown else {
        throw HarnessError.invalid("No Core Audio output is available in this session (OSStatus \(status)).")
    }

    let engine = AVAudioEngine()
    let player = AVAudioPlayerNode()
    let rate = Int(engine.outputNode.outputFormat(forBus: 0).sampleRate.rounded())
    guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 2) else {
        throw HarnessError.invalid("Could not negotiate Float32 stereo playback.")
    }
    engine.attach(player)
    engine.connect(player, to: engine.mainMixerNode, format: format)
    try engine.start()
    defer { engine.stop() }
    let progressive: ProgressPlayback?
    if let seed = progressiveSeed {
        progressive = try ProgressPlayback(player: player, format: format, seconds: seconds, seed: seed, silent: silent)
        progressive?.start()
    } else {
        progressive = nil
        let source = try SequencePCM(rate: rate).buffer()
        player.scheduleBuffer(source, at: nil, options: [.loops])
        player.play()
    }
    print("PID \(getpid()) · \(rate) Hz · \(seconds) seconds · stereo Float32")
    fflush(nil)
    Thread.sleep(forTimeInterval: Double(seconds))
    progressive?.stop()

}

func writeReference(to url: URL, rate: Int) throws {
    guard !FileManager.default.fileExists(atPath: url.path) else {
        throw HarnessError.invalid("Choose a new path for the reference CAF.")
    }
    let source = try SequencePCM(rate: rate).buffer()
    guard let storage = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(rate),
                                      channels: 2, interleaved: true) else {
        throw HarnessError.invalid("Could not configure the reference CAF format.")
    }
    let file = try AVAudioFile(forWriting: url, settings: storage.settings,
                               commonFormat: .pcmFormatFloat32, interleaved: false)
    for _ in 0..<3 { try file.write(from: source) }
}

func verify(_ url: URL, rate: Int) throws {
    let reference = try SequencePCM(rate: rate).buffer()
    guard let expected = reference.floatChannelData else { throw HarnessError.invalid("Missing reference channels.") }
    let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
    guard file.fileFormat.channelCount == 2, file.fileFormat.sampleRate == Double(rate),
          let block = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8192),
          let actual = block.floatChannelData else {
        throw HarnessError.invalid("Expected two channels at \(rate) Hz. File format: \(file.fileFormat).")
    }

    let cycle = Int(reference.frameLength)
    let markerOffset = rate / 8
    var absolute = 0
    var previousMarker: Int?
    var markerCount = 0
    var timingErrors = 0
    var frameCount = 0
    var meterPeak: [Float] = [0, 0]
    var maxError: [Float] = [0, 0]
    var squareError = 0.0
    var identicalBits = 0
    var nonfinite = 0
    var clipping = 0
    var positiveCrossings = [0, 0]
    var sineFrameCount = 0
    var previous: [Float] = [0, 0]

    while file.framePosition < file.length {
        try file.read(into: block)
        guard block.frameLength > 0 else { break }
        for frame in 0..<Int(block.frameLength) {
            let left = actual[0][frame], right = actual[1][frame]
            if abs(left - 0.75) < 0.025 && abs(right + 0.625) < 0.025 {
                if let previousMarker, absolute - previousMarker != cycle { timingErrors += 1 }
                previousMarker = absolute
                markerCount += 1
            }
            if let previousMarker {
                let offset = (absolute - previousMarker + markerOffset) % cycle
                frameCount += 1
                if offset >= rate && offset < 2 * rate { sineFrameCount += 1 }
                for channel in 0..<2 {
                    let value = actual[channel][frame]
                    guard value.isFinite else { nonfinite += 1; continue }
                    let baseline = expected[channel][offset]
                    if value.bitPattern == baseline.bitPattern { identicalBits += 1 }
                    let error = abs(value - baseline)
                    maxError[channel] = max(maxError[channel], error)
                    meterPeak[channel] = max(meterPeak[channel], abs(value))
                    squareError += Double(error) * Double(error)
                    if abs(value) >= 1 { clipping += 1 }
                    if offset > rate && offset < 2 * rate, previous[channel] <= 0 && value > 0 {
                        positiveCrossings[channel] += 1
                    }
                    previous[channel] = value
                }
            }
            absolute += 1
        }
    }

    guard markerCount >= 2, frameCount >= cycle, sineFrameCount >= rate else {
        throw HarnessError.invalid("Could not align two stereo sync markers. Check routing, permission, channel order and recording length.")
    }
    let rmsError = sqrt(squareError / Double(2 * frameCount))
    let tolerance: Float = 0.001
    print("File format: \(file.fileFormat)")
    print("Aligned frames: \(frameCount) · markers: \(markerCount) · marker spacing errors: \(timingErrors)")
    print("Peaks L/R: \(meterPeak) · maximum absolute error L/R: \(maxError) · RMS error: \(rmsError)")
    print("Sine frequencies L/R (zero crossing estimate): \(positiveCrossings.map { Double($0) * Double(rate) / Double(sineFrameCount) }) Hz")
    print("Clipped samples: \(clipping) · nonfinite samples: \(nonfinite)")
    print("Identical Float32 bits after decoding: \(identicalBits) / \(2 * frameCount)")
    guard timingErrors == 0, clipping == 0, nonfinite == 0, maxError.allSatisfy({ $0 <= tolerance }) else {
        throw HarnessError.invalid("Captured PCM differs from the aligned reference outside tolerance.")
    }
}

@main
enum SignalHarness {
    static func main() {
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            switch arguments.first {
            case "play" where arguments.count <= 2:
                let seconds = try arguments.count == 2 ? parseInteger(arguments[1]) : 120
                try play(seconds: seconds)
            case "play-progress" where arguments.count == 3:
                guard let seed = UInt64(arguments[2]) else { throw HarnessError.usage }
                try play(seconds: parseInteger(arguments[1]), progressiveSeed: seed)
            case "play-silent" where arguments.count == 2:
                try play(seconds: parseInteger(arguments[1]), progressiveSeed: 0, silent: true)
            case "verify-progress" where arguments.count == 4:
                guard let seed = UInt64(arguments[3]) else { throw HarnessError.usage }
                try verifyProgress(URL(fileURLWithPath: arguments[1]), rate: parseInteger(arguments[2]), seed: seed)
            case "reference" where (2...3).contains(arguments.count):
                let rate = try arguments.count == 3 ? parseInteger(arguments[2]) : 48_000
                try writeReference(to: URL(fileURLWithPath: arguments[1]), rate: rate)
            case "verify" where arguments.count == 3:
                try verify(URL(fileURLWithPath: arguments[1]), rate: parseInteger(arguments[2]))
            default:
                throw HarnessError.usage
            }
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }
}

func parseInteger(_ text: String) throws -> Int {
    guard let result = Int(text), result > 0 else { throw HarnessError.usage }
    return result
}
