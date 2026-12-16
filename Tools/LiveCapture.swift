import Darwin
import Foundation

private struct ProcessSample {
    let time = ContinuousClock.now
    let cpu: Double
    let rss: UInt64
    let footprint: UInt64
    let threads: Int32
    let contextSwitches: Int32

    init() {
        var resource = rusage()
        getrusage(RUSAGE_SELF, &resource)
        cpu = Double(resource.ru_utime.tv_sec + resource.ru_stime.tv_sec) +
            Double(resource.ru_utime.tv_usec + resource.ru_stime.tv_usec) / 1e6
        var task = proc_taskinfo()
        _ = proc_pidinfo(getpid(), PROC_PIDTASKINFO, 0, &task, Int32(MemoryLayout<proc_taskinfo>.size))
        rss = task.pti_resident_size
        threads = task.pti_threadnum
        contextSwitches = task.pti_csw
        var vm = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        footprint = status == KERN_SUCCESS ? vm.phys_footprint : 0
    }
}

private extension Duration {
    var decimalSeconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}

@MainActor
private final class Profile {
    private let clock = ContinuousClock()
    private var samples: [ProcessSample] = []
    private var task: Task<Void, Never>?

    func start() {
        samples.append(ProcessSample())
        task = Task {
            while !Task.isCancelled {
                do { try await clock.sleep(for: .seconds(1)) } catch { return }
                samples.append(ProcessSample())
            }
        }
    }

    func stop() {
        task?.cancel()
        samples.append(ProcessSample())
        guard let first = samples.first, let last = samples.last else { return }
        let elapsed = first.time.duration(to: last.time).decimalSeconds
        let instant = zip(samples, samples.dropFirst()).compactMap { previous, next -> Double? in
            let duration = previous.time.duration(to: next.time).decimalSeconds
            return duration >= 0.5 ? (next.cpu - previous.cpu) / duration * 100 : nil
        }.sorted()
        let mean = elapsed > 0 ? (last.cpu - first.cpu) / elapsed * 100 : 0
        let p95 = instant.isEmpty ? 0 : instant[Int(Double(instant.count - 1) * 0.95)]
        let mib = 1_048_576.0
        print("profile_wall_seconds=\(elapsed) mean_one_core_percent=\(mean) p95_one_core_percent=\(p95) peak_interval_percent=\(instant.last ?? 0)")
        print("rss_start_mib=\(Double(first.rss) / mib) rss_end_mib=\(Double(last.rss) / mib) rss_peak_sample_mib=\(Double(samples.map(\.rss).max() ?? 0) / mib)")
        print("footprint_start_mib=\(Double(first.footprint) / mib) footprint_end_mib=\(Double(last.footprint) / mib) footprint_peak_sample_mib=\(Double(samples.map(\.footprint).max() ?? 0) / mib)")
        print("peak_sample_threads=\(samples.map(\.threads).max() ?? 0) context_switch_delta=\(last.contextSwitches - first.contextSwitches)")
    }
}

@main
struct LiveCaptureTool {
    @MainActor
    static func main() async {
        do { try await run() }
        catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }

    @MainActor
    private static func run() async throws {
        let args = CommandLine.arguments
        if args.count == 3, args[1] == "idle", let seconds = Int(args[2]), (1...28_800).contains(seconds) {
            let profile = Profile()
            profile.start()
            try await Task.sleep(for: .seconds(seconds))
            profile.stop()
            return
        }
        guard args.count == 4, let pid = pid_t(args[1]), let seconds = Int(args[2]), (1...28_800).contains(seconds) else {
            throw CaptureError("Usage: voxtap-live <synthetic-player-pid> <seconds> <disposable-output-directory>")
        }
        let selfPath = URL(fileURLWithPath: args[0]).resolvingSymlinksInPath()
        let expectedPath = selfPath.deletingLastPathComponent().appendingPathComponent("voxtap-signal").path
        guard let path = AudioProcess.executablePath(pid),
              URL(fileURLWithPath: path).resolvingSymlinksInPath().path == expectedPath,
              let process = try AudioProcess.discover().first(where: { $0.pid == pid && $0.isCurrent() }) else {
            throw CaptureError("Only the sibling synthetic signal generator can be recorded by this tool.")
        }

        let profile = Profile()
        let engine = CaptureEngine()
        let directory = URL(fileURLWithPath: args[3], isDirectory: true)
        let presentation = PresentationAccess()
        let waveformEnabled = ProcessInfo.processInfo.environment["VOXTAP_MEASURE_WAVEFORM"] == "1"
        presentation.configure(seconds: waveformEnabled ? 15 : nil)
        let draft = RecordingDraft(title: "Synthetic profile", source: "Synthetic player",
                                   directory: directory, naming: SessionNaming())
        print("waveform_analysis=\(waveformEnabled)")
        let events = AsyncStream<CaptureEngine.Event>.makeStream(bufferingPolicy: .bufferingNewest(16))
        var watchdog = Task { try await timedStop(engine, after: 20, notice: "Core Audio start timed out.") }
        var stop: Task<Void, any Error>?
        defer { watchdog.cancel(); stop?.cancel(); events.continuation.finish() }
        guard engine.start(target: CaptureTarget(name: "Synthetic player", bundleID: nil, processes: [process]),
                           directory: directory, draft: draft, presentation: presentation, report: { events.continuation.yield($0) }) else {
            throw CaptureError("The capture engine refused the test request.")
        }
        var peakBins = 0
        for await event in events.stream {
            switch event {
            case .started:
                watchdog.cancel()
                watchdog = Task { try await timedStop(engine, after: seconds + 20, notice: "Finalization timed out.") }
                profile.start()
                print("started pid=\(pid)")
                stop = Task {
                    try await Task.sleep(for: .seconds(seconds))
                    engine.stop()
                }
            case .finalizing:
                profile.stop()
            case .finished(let result):
                let manifest = result.manifest
                print("status=\(manifest.status.rawValue) recorded_seconds=\(manifest.duration) finalization_seconds=\(manifest.finalizationSeconds)")
                print("received=\(manifest.capture.framesReceived) accepted=\(manifest.capture.framesAccepted) dropped=\(manifest.capture.framesDropped) stored=\(manifest.fileVerification?.storedFrames ?? 0) silent_frames=\(manifest.writer.silentFrames)")
                print("sample_high_water=\(manifest.capture.highWaterFrames) metadata_high_water=\(manifest.capture.metadataHighWater) timestamp_gaps=\(manifest.capture.timestampDiscontinuities)")
                print("maximum_waveform_bins=\(peakBins)")
                print("max_drain_delay_seconds=\(manifest.writer.maximumDrainDelaySeconds ?? 0) errors=\(manifest.errors) warnings=\(manifest.warnings)")
                if let url = result.audioURL { print("OUTPUT=\(url.path)") }
                if let url = result.manifestURL { print("MANIFEST=\(url.path)") }
                guard manifest.status == .complete, result.manifestURL != nil else {
                    throw CaptureError("The production engine did not finalize a complete synthetic recording with diagnostics.")
                }
                return
            case .live(let current):
                peakBins = max(peakBins, current.visuals?.waveform.bins.count ?? 0)
            }
        }
    }

    private static func timedStop(_ engine: CaptureEngine, after seconds: Int, notice: String) async throws {
        try await Task.sleep(for: .seconds(seconds))
        engine.stop(reason: notice)
        try await Task.sleep(for: .seconds(5))
        FileHandle.standardError.write(Data((notice + "\n").utf8))
        exit(2)
    }

}
