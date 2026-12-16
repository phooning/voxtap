import Foundation

/// A per-sample transform planned once per operation. Quantization is deterministic:
/// round to nearest with ties away from zero, saturate at the integer limits, map NaN and
/// infinities to zero, and never apply gain, normalization, dither, resampling or downmixing.
struct SampleConversion: Sendable, Equatable {
    let source: NativePCM.Shape
    let targetBits: Int?
    let swapToLittleEndian: Bool

    var policy: ConversionPolicy {
        guard let targetBits else { return swapToLittleEndian ? .exactByteOrder : .exactCopy }
        if source.isFloat { return .floatQuantization }
        return source.sampleBytes * 8 > targetBits ? .integerRequantization : .exactIntegerWidening
    }

    var targetSampleBytes: Int { targetBits.map { $0 / 8 } ?? source.sampleBytes }

    /// Converts `samples` interleaved values. `output` may equal `input` only for the copy policy.
    func apply(_ input: UnsafeRawPointer, samples: Int, into output: UnsafeMutableRawPointer,
               counters: inout ConversionCounters) {
        let width = source.sampleBytes
        guard let bits = targetBits else {
            if swapToLittleEndian {
                let from = input.assumingMemoryBound(to: UInt8.self)
                let to = output.assumingMemoryBound(to: UInt8.self)
                for sample in 0..<samples {
                    let base = sample * width
                    for byte in 0..<width { to[base + byte] = from[base + width - 1 - byte] }
                }
            } else if input != UnsafeRawPointer(output) {
                output.copyMemory(from: input, byteCount: samples * width)
            }
            return
        }
        let outWidth = bits / 8
        let maximum = (Int64(1) << (bits - 1)) - 1
        let minimum = -(Int64(1) << (bits - 1))
        var saturated: UInt64 = 0
        var nonfinite: UInt64 = 0
        if source.isFloat {
            let scale = Double(Int64(1) << (bits - 1))
            let high = Double(maximum), low = Double(minimum)
            for sample in 0..<samples {
                let value: Double
                if width == 4 {
                    var word = input.loadUnaligned(fromByteOffset: sample * 4, as: UInt32.self)
                    if source.isBigEndian { word = word.byteSwapped }
                    value = Double(Float(bitPattern: word))
                } else {
                    var word = input.loadUnaligned(fromByteOffset: sample * 8, as: UInt64.self)
                    if source.isBigEndian { word = word.byteSwapped }
                    value = Double(bitPattern: word)
                }
                var result: Int64 = 0
                if !value.isFinite {
                    nonfinite += 1
                } else {
                    let rounded = (value * scale).rounded(.toNearestOrAwayFromZero)
                    if rounded > high { result = maximum; saturated += 1 }
                    else if rounded < low { result = minimum; saturated += 1 }
                    else { result = Int64(rounded) }
                }
                Self.store(result, width: outWidth, at: output + sample * outWidth)
            }
        } else {
            let sourceBits = width * 8
            let shift = sourceBits - bits
            for sample in 0..<samples {
                let value = Self.loadInteger(input + sample * width, width: width, bigEndian: source.isBigEndian)
                var result: Int64
                if shift <= 0 {
                    result = value << Int64(-shift)
                } else {
                    let half = Int64(1) << Int64(shift - 1)
                    result = value >= 0 ? (value + half) >> Int64(shift) : -((-value + half) >> Int64(shift))
                    if result > maximum { result = maximum; saturated += 1 }
                    else if result < minimum { result = minimum; saturated += 1 }
                }
                Self.store(result, width: outWidth, at: output + sample * outWidth)
            }
        }
        counters.saturatedSamples += saturated
        counters.nonfiniteSamples += nonfinite
    }

    static func loadInteger(_ pointer: UnsafeRawPointer, width: Int, bigEndian: Bool) -> Int64 {
        let bytes = pointer.assumingMemoryBound(to: UInt8.self)
        var bits: UInt64 = 0
        for index in 0..<width {
            let byte = UInt64(bigEndian ? bytes[index] : bytes[width - 1 - index])
            bits = (bits << 8) | byte
        }
        let shift = UInt64(64 - width * 8)
        return Int64(bitPattern: bits << shift) >> Int64(shift)
    }

    @inline(__always)
    static func store(_ value: Int64, width: Int, at pointer: UnsafeMutableRawPointer) {
        let word = UInt64(bitPattern: value)
        let bytes = pointer.assumingMemoryBound(to: UInt8.self)
        for index in 0..<width { bytes[index] = UInt8(truncatingIfNeeded: word >> UInt64(8 * index)) }
    }
}

extension NativePCM {
    /// The equatable sample layout of a PCM description.
    struct Shape: Sendable, Equatable, Codable {
        let sampleBytes: Int
        let isFloat: Bool
        let isBigEndian: Bool
    }

    var shape: Shape { Shape(sampleBytes: sampleBytes, isFloat: isFloat, isBigEndian: isBigEndian) }
}
