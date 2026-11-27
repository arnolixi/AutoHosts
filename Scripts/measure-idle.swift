import Foundation
import Darwin

// Sample the installed Release process. CPU time is divided by monotonic wall time (one core = 100%).
let args = CommandLine.arguments
guard args.count >= 2, let pid = Int32(args[1]), pid > 0 else {
    print("用法：measure-idle.swift PID [秒数，默认 300]"); exit(2)
}
let duration = args.count > 2 ? Double(args[2]) ?? 300 : 300
func sample() -> rusage_info_v2 {
    var info = rusage_info_v2()
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) }
    }
    guard result == 0 else { perror("proc_pid_rusage"); exit(1) }
    return info
}
let first = sample(), start = DispatchTime.now().uptimeNanoseconds
Thread.sleep(forTimeInterval: duration)
let last = sample(), end = DispatchTime.now().uptimeNanoseconds
var timebase = mach_timebase_info_data_t()
mach_timebase_info(&timebase)
let ticks = last.ri_user_time + last.ri_system_time - first.ri_user_time - first.ri_system_time
let cpu = 100 * Double(ticks) * Double(timebase.numer) / Double(timebase.denom) / Double(end - start)
print(String(format: "pid %d · %.0f s · CPU %.4f%% · footprint %.2f MiB", pid, duration, cpu, Double(last.ri_phys_footprint) / 1048576))
