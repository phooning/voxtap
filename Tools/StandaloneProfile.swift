import Darwin
import Foundation

struct Sample {
    let time: UInt64
    let cpu: Double
    let rss: UInt64
    let footprint: UInt64?
    let threads: Int32
    let switches: Int32

    init?(pid: pid_t) {
        var task = proc_taskinfo()
        let size = Int32(MemoryLayout.size(ofValue: task))
        guard proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &task, size) == size else { return nil }
        var usage = rusage_info_v2()
        let result = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V2, $0)
            }
        }
        time = DispatchTime.now().uptimeNanoseconds
        var timebase = mach_timebase_info_data_t()
        guard mach_timebase_info(&timebase) == KERN_SUCCESS, timebase.denom != 0 else { return nil }
        let ticks = result == 0 ? Double(usage.ri_user_time) + Double(usage.ri_system_time) :
            Double(task.pti_total_user) + Double(task.pti_total_system)
        cpu = ticks * Double(timebase.numer) / Double(timebase.denom)
        rss = task.pti_resident_size
        footprint = result == 0 ? usage.ri_phys_footprint : nil
        threads = task.pti_threadnum
        switches = task.pti_csw
    }
}

func cpuPercent(_ first: Sample, _ last: Sample) -> Double {
    (last.cpu - first.cpu) / Double(last.time - first.time) * 100
}

let args = CommandLine.arguments
let pids = args.dropFirst(2).compactMap { pid_t($0) }
guard args.count > 2, let seconds = Int(args[1]), (1...3_600).contains(seconds),
      pids.count == args.count - 2, pids.allSatisfy({ $0 > 0 }) else {
    print("Usage: standalone-profile <seconds> <app-pid> [window-server-pid ...]")
    exit(2)
}
var samples = pids.map { _ in [Sample]() }
for index in 0...seconds {
    if index > 0 { Thread.sleep(forTimeInterval: 1) }
    for (offset, pid) in pids.enumerated() {
        if let sample = Sample(pid: pid) { samples[offset].append(sample) }
    }
}
let mib = 1_048_576.0
func format(_ value: Double) -> String { String(format: "%.3f", value) }
var successful = true
for (pid, series) in zip(pids, samples) {
    guard series.count == seconds + 1, let first = series.first, let last = series.last else {
        print("pid=\(pid) unavailable_samples=\(seconds + 1 - series.count)")
        successful = false
        continue
    }
    let intervals = zip(series, series.dropFirst()).map(cpuPercent).sorted()
    let p95 = intervals[Int(ceil(0.95 * Double(intervals.count))) - 1]
    let footprint = series.compactMap(\.footprint).max().map { format(Double($0) / mib) } ?? "unavailable"
    let rss = format(Double(series.map(\.rss).max() ?? 0) / mib)
    print("pid=\(pid) wall_seconds=\(format(Double(last.time - first.time) / 1e9)) " +
          "mean_one_core_percent=\(format(cpuPercent(first, last))) p95_one_core_percent=\(format(p95)) " +
          "peak_rss_mib=\(rss) peak_footprint_mib=\(footprint) " +
          "peak_threads=\(series.map(\.threads).max() ?? 0) context_switches=\(last.switches &- first.switches)")
}
exit(successful ? 0 : 1)
