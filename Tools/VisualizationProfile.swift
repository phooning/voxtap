import AudioToolbox
import Darwin
import Foundation

// Realtime-paced synthetic IOProc input. No HAL device, GUI or compositor is involved.
@main
struct VisualizationProfile {
    static func main() throws {
        let arguments = CommandLine.arguments
        guard arguments.count == 3, let seconds = Int(arguments[2]), (1...1800).contains(seconds),
              ["snapshots", "hidden"].contains(arguments[1]) else {
            throw CaptureError("Usage: visualization-profile snapshots|hidden seconds")
        }
        let visible = arguments[1] == "snapshots"
        let rate = 48_000
        let chunk = 256
        let format = try NativePCM(AudioStreamBasicDescription(
            mSampleRate: Double(rate), mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagsNativeFloatPacked,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0
        ))
        let directory = URL.temporaryDirectory.appendingPathComponent("VoxTap-Profile-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let buffer = try CaptureBuffer(format: format, deviceFrames: UInt32(chunk))
        let access = PresentationAccess()
        access.configure(seconds: visible ? 15 : nil)
        let writer = try PCMWriter(url: directory.appendingPathComponent("profile.caf"),
                                   format: format, buffer: buffer, presentationAccess: access)
        let iterations = rate * seconds / chunk
        var callbackTimes = Array(repeating: UInt64.zero, count: iterations)
        let samples = (0..<(chunk * 2)).map { sample in Float(sample % 64 - 32) / 128 }
        let initialRSS = residentBytes()
        var steadyRSS: UInt64 = 0
        var highestRSS = initialRSS
        var longestDrainDelay = 0.0
        var lateWakes = 0
        var callbackOverruns = 0
        var snapshots = 0
        var maximumBins = 0
        let period = UInt64(chunk) * 1_000_000_000 / UInt64(rate)
        let wallStart = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let cpuStart = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
        let producerStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        writer.start()
        samples.withUnsafeBytes { bytes in
            var input = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2,
                                        mDataByteSize: UInt32(bytes.count), mData: UnsafeMutableRawPointer(mutating: bytes.baseAddress)))
            var output = AudioBufferList()
            var timestamp = AudioTimeStamp()
            timestamp.mFlags = [.sampleTimeValid, .hostTimeValid]
            var nextSnapshot = wallStart + 100_000_000
            var nextMeter = wallStart + 16_666_667
            #if REVISED_VISUALS
            var incoming = MeterBatch(channels: 2)
            #endif
            var nextMemory = wallStart + 1_000_000_000
            for tick in 0..<iterations {
                let deadline = wallStart + UInt64(tick * chunk) * 1_000_000_000 / UInt64(rate)
                let remaining = Int64(deadline) - Int64(clock_gettime_nsec_np(CLOCK_UPTIME_RAW))
                if remaining > 0 {
                    var delay = timespec(tv_sec: 0, tv_nsec: Int(remaining))
                    nanosleep(&delay, nil)
                }
                timestamp.mSampleTime = Double(tick * chunk)
                timestamp.mHostTime = AudioGetCurrentHostTime()
                let before = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                if before > deadline + period { lateWakes += 1 }
                _ = vt_capture_io(0, &timestamp, &input, &timestamp, &output, &timestamp, UnsafeMutableRawPointer(buffer.pointer))
                let cost = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - before
                callbackTimes[tick] = cost
                if cost >= period { callbackOverruns += 1 }
                if before >= nextSnapshot {
                    let status = writer.snapshot()
                    if let visuals = writer.visuals(writer: status) {
                        snapshots += 1
                        maximumBins = max(maximumBins, visuals.waveform.bins.count)
                    }
                    longestDrainDelay = max(longestDrainDelay, status.maximumDrainDelaySeconds ?? 0)
                    nextSnapshot += 100_000_000
                }
                if visible, before >= nextMeter {
                    #if REVISED_VISUALS
                    _ = access.take(into: &incoming)
                    #endif
                    nextMeter += 16_666_667
                }
                if before >= nextMemory {
                    let rss = residentBytes()
                    if steadyRSS == 0, tick * chunk >= min(10, seconds / 2) * rate { steadyRSS = rss }
                    highestRSS = max(highestRSS, rss)
                    nextMemory += 1_000_000_000
                }
            }
        }
        let producerCPU = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - producerStart
        let cpu = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - cpuStart
        let wall = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - wallStart
        let endRSS = residentBytes()
        vt_ring_close(buffer.pointer)
        let done = DispatchSemaphore(value: 0)
        writer.finish { stats in
            print("stored=\(stats.framesWritten) expected=\(iterations * chunk) error=\(stats.fileError ?? "none") skipped_wave_frames=\(stats.waveformFramesSkipped ?? 0)")
            done.signal()
        }
        done.wait()
        let metrics = vt_ring_metrics(buffer.pointer)
        callbackTimes.sort()
        func percentile(_ p: Double) -> Double {
            Double(callbackTimes[Int((Double(iterations) * p).rounded(.up)) - 1]) / 1_000
        }
        func mib(_ bytes: UInt64) -> Double { Double(bytes) / 1_048_576 }
        print("mode=\(arguments[1]) callbacks=\(iterations) cpu_percent=\(Double(cpu) / Double(wall) * 100) producer_thread_percent=\(Double(producerCPU) / Double(wall) * 100)")
        print("callback_us median=\(percentile(0.5)) p95=\(percentile(0.95)) p99=\(percentile(0.99))")
        print("callback_overruns=\(callbackOverruns) producer_late_wakes=\(lateWakes) dropped=\(metrics.framesDropped) timestamp_gaps=\(metrics.timestampDiscontinuities) max_drain_ms=\(longestDrainDelay * 1_000)")
        print("rss_mib initial=\(mib(initialRSS)) steady=\(mib(steadyRSS)) end=\(mib(endRSS)) peak=\(mib(max(highestRSS, endRSS))) snapshots=\(snapshots) max_bins=\(maximumBins)")
        guard metrics.framesDropped == 0, metrics.timestampDiscontinuities == 0,
              writer.snapshot().framesWritten == UInt64(iterations * chunk) else { throw CaptureError("Synthetic capture accounting failed.") }
    }

    private static func residentBytes() -> UInt64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? UInt64(info.resident_size) : 0
    }
}
