import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Process-level measurements for the soak test: memory, file descriptors, threads, child processes, disk writes.
enum ProcessProbe {
    /// The process's physical footprint (what Activity Monitor's "Memory" column shows), in MB.
    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
    }

    /// Open file descriptors (sockets, pipes, ptys, files).
    static func openFDs() -> Int {
        let pid = getpid()
        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else { return -1 }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var buffer = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed) / stride + 64)
        let got = buffer.withUnsafeMutableBytes { raw in
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, raw.baseAddress, Int32(raw.count))
        }
        return got > 0 ? Int(got) / stride : -1
    }

    /// Open descriptors on a pseudo-terminal: pty masters (`/dev/ptmx`) and any slave (`/dev/ttys…`) this process
    /// holds. Each live background process should account for one master; a program that exited should hold none.
    static func ptyFDs() -> Int {
        let pid = getpid()
        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else { return -1 }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var buffer = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed) / stride + 64)
        let got = buffer.withUnsafeMutableBytes { raw in
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, raw.baseAddress, Int32(raw.count))
        }
        guard got > 0 else { return -1 }
        var count = 0
        for fd in buffer.prefix(Int(got) / stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var info = vnode_fdinfowithpath()
            let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size else { continue }
            let path = withUnsafeBytes(of: &info.pvip.vip_path) { raw in
                String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
            }
            if path == "/dev/ptmx" || path.hasPrefix("/dev/ttys") { count += 1 }
        }
        return count
    }

    static func threads() -> Int {
        var info = proc_taskinfo()
        let r = proc_pidinfo(getpid(), PROC_PIDTASKINFO, 0, &info, Int32(MemoryLayout<proc_taskinfo>.size))
        return r > 0 ? Int(info.pti_threadnum) : -1
    }

    /// Direct child processes, and how many of them are zombies (exited, never reaped).
    static func children() -> (total: Int, zombies: Int) {
        var pids = [pid_t](repeating: 0, count: 2048)
        let n = pids.withUnsafeMutableBytes { raw in
            proc_listchildpids(getpid(), raw.baseAddress, Int32(raw.count))
        }
        guard n > 0 else { return (0, 0) }
        var zombies = 0
        for pid in pids.prefix(Int(n)) where pid > 0 {
            var info = proc_bsdshortinfo()
            let r = proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdshortinfo>.size))
            if r <= 0 || info.pbsi_status == UInt32(SZOMB) { zombies += 1 }
        }
        return (Int(n), zombies)
    }

    /// Bytes this process has written to disk so far (all files).
    static func diskBytesWritten() -> UInt64 {
        var info = rusage_info_v4()
        let r = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        return r == 0 ? info.ri_diskio_byteswritten : 0
    }

    /// User + system CPU seconds so far.
    static func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func secs(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        return secs(usage.ru_utime) + secs(usage.ru_stime)
    }

    /// Bytes under a folder (the chat logs).
    static func folderBytes(_ url: URL) -> Int {
        guard let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total = 0
        for case let file as URL in e {
            total += (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        }
        return total
    }
}

/// Measures how long the main thread takes to run a block posted to it, from a thread of its own, ten times a
/// second. A long delay is exactly what a user sees as a frozen window (beachball after ~2 s).
final class MainLagMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var lags: [Double] = []
    private var windowMax: Double = 0
    private var overallMax: Double = 0
    private var outstandingSince: Date?
    private var stopped = false

    func start() {
        let thread = Thread { [weak self] in
            while let self, !self.lock.withLock({ self.stopped }) {
                let posted = DispatchTime.now().uptimeNanoseconds
                self.lock.withLock { self.outstandingSince = Date() }
                let done = DispatchSemaphore(value: 0)
                DispatchQueue.main.async { done.signal() }
                done.wait()
                let lag = Double(DispatchTime.now().uptimeNanoseconds - posted) / 1e6
                self.lock.withLock {
                    self.outstandingSince = nil
                    self.lags.append(lag)
                    self.windowMax = max(self.windowMax, lag)
                    self.overallMax = max(self.overallMax, lag)
                }
                usleep(100_000)
            }
        }
        thread.name = "soak-main-lag"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func stop() { lock.withLock { stopped = true } }

    /// Max lag (ms) since the last call, counting a ping still waiting.
    func takeWindowMax() -> Double {
        lock.withLock {
            var m = windowMax
            if let since = outstandingSince { m = max(m, Date().timeIntervalSince(since) * 1000) }
            windowMax = 0
            return m
        }
    }

    struct Summary: Sendable {
        var count: Int
        var p50: Double
        var p99: Double
        var p999: Double
        var max: Double
        var over100: Int
        var over250: Int
        var over1000: Int
        var over2000: Int
    }

    func summary() -> Summary {
        lock.withLock {
            let sorted = lags.sorted()
            func pct(_ p: Double) -> Double { sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))] }
            return Summary(count: sorted.count, p50: pct(0.5), p99: pct(0.99), p999: pct(0.999), max: overallMax,
                           over100: sorted.filter { $0 > 100 }.count, over250: sorted.filter { $0 > 250 }.count,
                           over1000: sorted.filter { $0 > 1000 }.count, over2000: sorted.filter { $0 > 2000 }.count)
        }
    }
}

/// Least-squares slope of y over x.
func slope(_ points: [(x: Double, y: Double)]) -> Double {
    guard points.count >= 2 else { return 0 }
    let n = Double(points.count)
    let mx = points.map(\.x).reduce(0, +) / n
    let my = points.map(\.y).reduce(0, +) / n
    let num = points.map { ($0.x - mx) * ($0.y - my) }.reduce(0, +)
    let den = points.map { ($0.x - mx) * ($0.x - mx) }.reduce(0, +)
    return den == 0 ? 0 : num / den
}
