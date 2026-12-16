import AVFoundation
import CoreAudio
import Darwin
import Foundation

private struct Sample {
    let time = ContinuousClock.now
    let used: Double
    let rss: Double
    let footprint: Double

    init() {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        used = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) +
            Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
        var vm = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let error = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        rss = error == KERN_SUCCESS ? Double(vm.resident_size) / 1_048_576 : 0
        footprint = error == KERN_SUCCESS ? Double(vm.phys_footprint) / 1_048_576 : 0
    }

    func report(_ name: String) {
        let end = Self()
        let clock = time.duration(to: end.time).components
        let wall = Double(clock.seconds) + Double(clock.attoseconds) / 1e18
        print("\(name) wall_seconds=\(wall) cpu_seconds=\(end.used - used) rss_start_mib=\(rss) rss_end_mib=\(end.rss) footprint_start_mib=\(footprint) footprint_end_mib=\(end.footprint)")
    }
}

@main
struct ProductProfile {
    static func main() throws {
        let args = CommandLine.arguments
        guard args.count >= 2 else { throw CaptureError("Usage: voxtap-product-profile library | review <CAF> [play]") }
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("voxtap-product-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: temporary) }
        if args[1] == "library" {
            for count in [1_000, 10_000] {
                let directory = temporary.appendingPathComponent("\(count)", isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                for index in 0..<count {
                    try autoreleasepool {
                        let id = UUID()
                        var metadata = SessionMetadata(sessionID: id, title: "Vietnamese practice \(index)", source: "Synthetic")
                        metadata.notes = index.isMultiple(of: 2) ? "Needle" : ""
                        try SessionFiles.save(metadata, in: directory)
                        try Data().write(to: SessionFiles.url(directory, id, ".caf"), options: .withoutOverwriting)
                    }
                }
                let start = Sample()
                let entries = try RecordingLibrary.scan(directory)
                start.report("library entries=\(entries.count)")
                let search = Sample()
                let matches = RecordingLibrary.sorted(entries.filter { $0.matches("needle Vietnamese") }, by: .title)
                search.report("search_and_sort matches=\(matches.count)")
                guard entries.count == count, matches.count == count / 2 else { throw CaptureError("Library results disagree with the fixture.") }
            }
        } else if args[1] == "review", args.count >= 3 {
            let source = URL(fileURLWithPath: args[2])
            let analysis = Sample()
            let waveform = try WaveformAnalyzer.load(source, sessionID: nil)
            analysis.report("waveform frames=\(waveform.timeline.upperBound) bins=\(waveform.bins.count)")
            let conversion = Sample()
            try AudioExporter.export(source, to: temporary.appendingPathComponent("lossless.wav"), format: .wav)
            conversion.report("native_WAV_export")
            if args.count == 4, args[3] == "play" {
                let destination = try HAL.read(HAL.system, kAudioHardwarePropertyDefaultOutputDevice, HAL.unknown)
                guard destination != HAL.unknown else { throw CaptureError("No Core Audio output is available for playback profiling.") }
                let boot = Sample()
                let player = try AVAudioPlayer(contentsOf: source)
                player.volume = 0
                player.currentTime = player.duration / 2
                let before = player.currentTime
                guard player.play() else { throw CaptureError("Could not start the review player.") }
                Thread.sleep(forTimeInterval: 2)
                let advanced = player.currentTime - before
                player.stop()
                guard advanced >= 1 else { throw CaptureError("Playback did not advance from the seek position.") }
                boot.report("long_CAF_playback_and_seek duration=\(player.duration) advanced_seconds=\(advanced)")
            }
        } else { throw CaptureError("Usage: voxtap-product-profile library | review <CAF> [play]") }
    }
}
