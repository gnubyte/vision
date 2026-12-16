import Foundation
import Darwin

// MARK: - Process hygiene (file descriptor limits, SIGPIPE, what a forked child keeps)
//
// A GUI app launched by launchd starts with a soft limit of 256 open files. With 10-20 chats each running
// commands, background processes and network streams, that ceiling is the cliff where forkpty, Process.run,
// URLSession sockets and log writes all fail at once, in every chat. And every forkpty child gets a copy of
// every descriptor the app has open at that moment that isn't close-on-exec — other chats' pty masters,
// Foundation Pipe ends, sockets — so a dev server that lives for hours keeps another chat's pipe from ever
// reaching end of file. This file holds the launch-time settings and the bound the child-side close loop uses.

public enum ProcessHygiene {
    /// The most descriptors asked for. OPEN_MAX is also where macOS's setrlimit stops accepting a soft limit
    /// when the hard limit is "unlimited", so asking for more fails outright instead of giving less.
    static let fileLimitCeiling: rlim_t = 10_240

    private static let configured = LockedFlag()

    /// Once, first thing at launch: raise the open-file soft limit and ignore SIGPIPE, so a write to a pipe or
    /// socket whose reader went away fails with EPIPE instead of killing the app. Safe to call again.
    public static func configureAtLaunch() {
        guard configured.setOnce() else { return }
        raiseFileLimit()
        signal(SIGPIPE, SIG_IGN)
    }

    /// Raises RLIMIT_NOFILE's soft limit as far as `fileLimitTarget` allows. Returns the soft limit in force
    /// afterwards. Never lowers it.
    @discardableResult
    static func raiseFileLimit() -> rlim_t {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return 0 }
        guard let target = fileLimitTarget(current: limit.rlim_cur, hard: limit.rlim_max,
                                           perProcess: maxFilesPerProcess()) else { return limit.rlim_cur }
        var raised = limit
        raised.rlim_cur = target
        if setrlimit(RLIMIT_NOFILE, &raised) == 0 { return target }
        return limit.rlim_cur
    }

    /// The soft limit to ask for: min(hard limit, kern.maxfilesperproc, OPEN_MAX), or nil when the current
    /// soft limit is already at least that (a launch from a shell with a big `ulimit -n` keeps its own).
    static func fileLimitTarget(current: rlim_t, hard: rlim_t, perProcess: rlim_t?) -> rlim_t? {
        var target = min(fileLimitCeiling, rlim_t(OPEN_MAX))
        target = min(target, hard)
        if let perProcess, perProcess > 0 { target = min(target, perProcess) }
        return current < target ? target : nil
    }

    static func maxFilesPerProcess() -> rlim_t? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.maxfilesperproc", &value, &size, nil, 0) == 0, value > 0 else { return nil }
        return rlim_t(value)
    }

    /// Where a forked child stops closing descriptors (exclusive): the soft limit, so no descriptor the
    /// parent could have open is missed, but never past the ceiling above — a process started from a shell
    /// with `ulimit -n unlimited` would otherwise make every fork loop tens of thousands of times.
    /// Computed in the parent: nothing that allocates may run between fork and exec.
    public static func childCloseBound() -> Int32 {
        let table = getdtablesize()
        guard table > 3 else { return 3 }
        return min(table, Int32(fileLimitCeiling))
    }

    /// Closes every descriptor from 3 up to `bound` (exclusive). Only for the child side of a fork, between
    /// fork and exec: close() is async-signal-safe and this allocates nothing. The child's 0, 1 and 2 are
    /// the pty slave, which is all it should keep.
    @inline(__always)
    public static func closeInheritedDescriptors(below bound: Int32) {
        var fd: Int32 = 3
        while fd < bound {
            _ = close(fd)
            fd += 1
        }
    }

    /// A flag set at most once, from any thread.
    private final class LockedFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var set = false

        /// True the first time only.
        func setOnce() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if set { return false }
            set = true
            return true
        }
    }
}
