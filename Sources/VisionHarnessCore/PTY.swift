import Foundation
import Darwin

/// A shell running on a pseudo-terminal.
///
/// `Process` cannot give a child a controlling terminal, and without one a
/// shell turns job control off and Ctrl-C reaches nothing. `forkpty` does the
/// session and TIOCSCTTY dance in the child before it returns, which is why
/// every terminal on this platform uses it — the child does nothing but
/// close the descriptors it inherited and `execve` between fork and exec.
public final class PTY: @unchecked Sendable {
    // The child, its pty and whether it is still ours are read and changed only on `queue`: the read and exit
    // sources run there, while terminate(), write() and the getters are called from the main thread and from
    // pool threads.
    private var childPID: pid_t = -1
    private var master: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var running = false
    private let queue = DispatchQueue(label: "vision.pty.read", qos: .userInitiated)
    /// Marks `queue`, so a call that is already on it (an exit handler that terminates) runs inline instead of
    /// deadlocking on queue.sync.
    private let queueKey = DispatchSpecificKey<UInt8>()

    /// Raw bytes from the shell, delivered on `queue`. Set before `start`.
    public var onOutput: (@Sendable (Data) -> Void)?
    /// The shell exited; carries its status. Set before `start`.
    public var onExit: (@Sendable (Int32) -> Void)?

    var pid: pid_t { onQueue { childPID } }
    var isRunning: Bool { onQueue { running } }

    public init() {
        queue.setSpecific(key: queueKey, value: 1)
    }

    deinit {
        // Nothing else holds this object now and the sources hold it only weakly, so no handler can be using
        // these fields: close up without the queue. The exit source keeps itself alive and still reaps the child.
        readSource?.cancel()
        if running && childPID > 0 {
            kill(-childPID, SIGHUP)
            kill(childPID, SIGHUP)
        }
    }

    private func onQueue<T>(_ body: () -> T) -> T {
        if DispatchQueue.getSpecific(key: queueKey) != nil { return body() }
        return queue.sync(execute: body)
    }

    /// Launch `shell` in `cwd` on a new pty sized `cols` x `rows`. `onOutput` and `onExit`, when given, are
    /// installed before anything can fire, so a command that fails at once still reports its output and status.
    @discardableResult
    public func start(shell: String, arguments: [String] = ["-l"], cwd: URL,
                      cols: UInt16, rows: UInt16, environment: [String: String] = [:],
                      onOutput: (@Sendable (Data) -> Void)? = nil,
                      onExit: (@Sendable (Int32) -> Void)? = nil) -> Bool {
        var size = winsize(ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0)
        var masterFD: Int32 = -1

        // Everything the child touches between fork and exec must already be
        // allocated: no Swift allocation is safe on the child side.
        let argv = Self.makeCArray([shell] + arguments)
        var env = ProcessInfo.processInfo.environment
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["LANG"] = env["LANG"] ?? "en_US.UTF-8"
        env["TERM_PROGRAM"] = AppIdentity.terminalProgram
        for (key, value) in environment { env[key] = value }
        let envp = Self.makeCArray(env.map { "\($0.key)=\($0.value)" })
        let shellPath = strdup(shell)
        let cwdPath = strdup(cwd.path)
        let closeBound = ProcessHygiene.childCloseBound()
        defer {
            Self.freeCArray(argv)
            Self.freeCArray(envp)
            free(shellPath)
            free(cwdPath)
        }

        let child = forkpty(&masterFD, nil, nil, &size)
        if child < 0 { return false }
        if child == 0 {
            // --- child ---
            // Clear the inherited signal mask: a launcher that blocks SIGINT/
            // SIGTERM (GUI harnesses, dispatch-heavy runtimes) would otherwise
            // leave those signals pending forever across exec — ctrl-C would
            // echo but never kill. sigprocmask here is async-signal-safe.
            var empty = sigset_t()
            sigemptyset(&empty)
            sigprocmask(SIG_SETMASK, &empty, nil)
            // Everything else the app had open (other chats' ptys, pipe ends, sockets) stays behind: a server that
            // lives for hours would otherwise keep those open, and a pipe it holds never reaches end of file.
            ProcessHygiene.closeInheritedDescriptors(below: closeBound)
            if let cwdPath { _ = chdir(cwdPath) }
            signal(SIGPIPE, SIG_DFL)
            signal(SIGINT, SIG_DFL)
            signal(SIGQUIT, SIG_DFL)
            execve(shellPath, argv, envp)
            _exit(127)
        }

        // --- parent ---
        // Set up on the queue, so neither source can fire before the handlers and the state are in place.
        onQueue {
            if let onOutput { self.onOutput = onOutput }
            if let onExit { self.onExit = onExit }
            childPID = child
            master = masterFD
            running = true

            // Non-blocking so a partial read never stalls the source; close-on-exec so nothing else this app
            // starts holds the pty open.
            let flags = fcntl(masterFD, F_GETFL, 0)
            _ = fcntl(masterFD, F_SETFL, flags | O_NONBLOCK)
            _ = fcntl(masterFD, F_SETFD, FD_CLOEXEC)

            let source = DispatchSource.makeReadSource(fileDescriptor: masterFD, queue: queue)
            source.setEventHandler { [weak self] in self?.drain() }
            source.setCancelHandler { close(masterFD) }
            source.resume()
            readSource = source

            // Reap the shell so it never lingers as a zombie. The source holds itself (through its handler) until
            // it fires, so the child is reaped even if this PTY is gone by then.
            let queue = queue
            let waiter = DispatchSource.makeProcessSource(identifier: child, eventMask: .exit, queue: queue)
            waiter.setEventHandler { [weak self] in
                waiter.cancel()
                Self.reap(child, on: queue) { [weak self] status in
                    guard let self else { return }
                    self.running = false
                    self.drain()               // flush whatever the shell printed last
                    self.onExit?(Self.exitCode(status))
                }
            }
            waiter.resume()
        }
        return true
    }

    /// Collects an exited child's status. The exit notice can come a moment before the kernel lets the child be
    /// reaped; then it looks again shortly (for up to about 5 s) rather than leaving a zombie behind.
    private static func reap(_ child: pid_t, on queue: DispatchQueue, attempt: Int = 0,
                             then done: @escaping @Sendable (Int32) -> Void) {
        var status: Int32 = 0
        let result = waitpid(child, &status, WNOHANG)
        if result == -1 && errno == EINTR {
            reap(child, on: queue, attempt: attempt, then: done)
            return
        }
        if result == 0 && attempt < 250 {
            queue.asyncAfter(deadline: .now() + .milliseconds(20)) {
                reap(child, on: queue, attempt: attempt + 1, then: done)
            }
            return
        }
        done(status)
    }

    static func exitCode(_ status: Int32) -> Int32 {
        // WIFEXITED / WEXITSTATUS are macros; unpack them by hand.
        if status & 0x7F == 0 { return (status >> 8) & 0xFF }
        return 128 + (status & 0x7F)
    }

    /// The most reads one readable event takes: a program that prints nonstop (`yes`) would otherwise hold the
    /// queue, and with it terminate(), for as long as it runs. The source fires again for the rest.
    private static let readsPerEvent = 64

    /// On `queue`.
    private func drain() {
        guard master >= 0 else { return }
        var buffer = [UInt8](repeating: 0, count: 16_384)
        var reads = 0
        while reads < Self.readsPerEvent {
            let count = buffer.withUnsafeMutableBytes { read(master, $0.baseAddress, 16_384) }
            if count > 0 {
                onOutput?(Data(buffer[0..<count]))
                if count < 16_384 { return }
                reads += 1
                continue
            }
            if count < 0 && errno == EINTR { continue }
            if count < 0 && errno == EAGAIN { return }
            // End of file (0), or EIO once the last slave descriptor is closed. A pty master stays readable from
            // then on, so the source would fire in a tight loop for the rest of the app's life: it goes now. This
            // is true end of file, so a program the shell left in the background keeps its output until it lets go.
            closeMaster()
            return
        }
    }

    /// On `queue`. Cancelling the read source closes the master (in its cancel handler).
    private func closeMaster() {
        readSource?.cancel()
        readSource = nil
        master = -1
    }

    /// Send keystrokes to the shell. Queued in order behind the reads, so the caller never waits.
    public func write(_ data: Data) {
        queue.async { [weak self] in
            guard let self, self.master >= 0, self.running else { return }
            let fd = self.master
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var offset = 0
                while offset < raw.count {
                    let written = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                    if written > 0 {
                        offset += written
                    } else if written < 0 && errno == EINTR {
                        continue
                    } else {
                        break
                    }
                }
            }
        }
    }

    public func write(_ text: String) { write(Data(text.utf8)) }

    /// Tell the shell the window changed, so `$COLUMNS` and redraws are right.
    public func resize(cols: UInt16, rows: UInt16) {
        queue.async { [weak self] in
            guard let self, self.master >= 0 else { return }
            var size = winsize(ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0)
            _ = ioctl(self.master, TIOCSWINSZ, &size)
            if self.running && self.childPID > 0 { kill(self.childPID, SIGWINCH) }
        }
    }

    /// Hang up: the shell's whole process group gets SIGHUP while the child is still ours, and the pty is
    /// closed either way — also after the shell exited by itself, when a program it left in the background may
    /// still hold the terminal open. Safe to call more than once.
    public func terminate() {
        onQueue {
            // Only while the child is unreaped: once its exit has been collected, its pid (and process group id)
            // may already belong to some other program.
            if running && childPID > 0 {
                kill(-childPID, SIGHUP)
                kill(childPID, SIGHUP)
            }
            running = false
            childPID = -1
            closeMaster()
        }
    }

    // MARK: - One-shot command capture

    /// Run a bash command on a pty and capture its output.
    ///
    /// The command gets a real controlling terminal (cooked mode, like a
    /// normal terminal), so programs that need one (`ssh`, `sudo`, `vim`,
    /// pagers, keychain helpers) behave instead of failing on a pipe. Nothing
    /// is ever written back to the pty, so a program that prompts for input
    /// prints the prompt and then blocks — the prompt lands in the captured
    /// output, and once it has been silent long enough the whole process
    /// group is killed and `timedOut` is set. A command that has never
    /// printed anything (a slow, quiet build) is left alone until the full
    /// `timeout` passes, and so is one that is quiet but still working (its
    /// processes using CPU) or whose last output doesn't look like a prompt.
    /// That turns "hangs with no visible reason" into "fails with the prompt
    /// in the output".
    ///
    /// Nothing waits on a thread while the command runs: the pty's read source, an exit source and a timer on
    /// the command's own queue do the work, and the exit source finishes the call.
    ///
    /// Output is kept as a tail, up to `maxCapture` bytes.
    @discardableResult
    public static func runCommand(_ command: String,
                                  cwd: URL,
                                  cols: UInt16 = 220, rows: UInt16 = 50,
                                  timeout: TimeInterval,
                                  idleLimit: TimeInterval? = nil,
                                  maxCapture: Int = 200_000,
                                  onOutput: (@Sendable (Data) -> Void)? = nil)
                                  async -> (output: Data, exitStatus: Int32, timedOut: Bool) {
        let report = await runCommandReport(command, cwd: cwd, cols: cols, rows: rows, timeout: timeout,
                                            idleLimit: idleLimit, maxCapture: maxCapture, onOutput: onOutput)
        return (report.output, report.exitStatus, report.timedOut)
    }

    /// How a one-shot command ended. `timedOut` covers both limits; `stoppedAtPrompt` says it was the idle one —
    /// silent at what looked like a prompt — rather than the full timeout running out on a command that was
    /// still at work, which must not be reported as waiting for input.
    public struct CommandReport: Sendable {
        public let output: Data
        public let exitStatus: Int32
        public let timedOut: Bool
        public let stoppedAtPrompt: Bool
    }

    /// `runCommand`, also saying which limit stopped it.
    public static func runCommandReport(_ command: String,
                                        cwd: URL,
                                        cols: UInt16 = 220, rows: UInt16 = 50,
                                        timeout: TimeInterval,
                                        idleLimit: TimeInterval? = nil,
                                        maxCapture: Int = 200_000,
                                        onOutput: (@Sendable (Data) -> Void)? = nil) async -> CommandReport {
        let job = CommandJob(timeout: timeout, idleLimit: idleLimit ?? Self.idleLimit(timeout),
                             maxCapture: maxCapture, onOutput: onOutput)
        // Cancelling the task (the user pressed Stop, or the engine's watchdog fired) kills the command: without
        // this the command ran on to its own timeout, still changing files, while the run looked stopped.
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                job.start(command, cwd: cwd, cols: cols, rows: rows) { result in
                    continuation.resume(returning: result)
                }
            }
        } onCancel: {
            job.cancel()
        }
    }

    /// What a one-shot command's environment adds to the app's own. Nothing ever types into its terminal, so
    /// anything that would wait for a keypress is told not to: pagers print straight through (`git log` and
    /// `git diff` otherwise stop at the first screen in `less` until the idle limit kills them), and git fails
    /// instead of asking for a username. A value the user already set is kept.
    static func commandEnvironment(base: [String: String]) -> [String: String] {
        var env = base
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["LANG"] = env["LANG"] ?? "en_US.UTF-8"
        for (key, value) in ["PAGER": "cat", "GIT_PAGER": "cat", "MANPAGER": "cat", "SYSTEMD_PAGER": "",
                             "GH_PAGER": "cat", "AWS_PAGER": "", "GIT_TERMINAL_PROMPT": "0"] where env[key] == nil {
            env[key] = value
        }
        return env
    }

    /// Idle limit: fail a command that goes silent this long at what looks like a prompt — it is almost
    /// certainly waiting for input nobody will type.
    public static func idleLimit(_ total: TimeInterval) -> TimeInterval {
        min(45, total * 0.9)
    }

    /// The idle limit when the model chose the timeout itself: asking for a long one says long quiet stretches
    /// are expected (a link step, one slow test), so the limit grows with it, to a quarter of the timeout.
    public static func idleLimit(_ total: TimeInterval, explicitTimeout: Bool) -> TimeInterval {
        guard explicitTimeout else { return idleLimit(total) }
        return min(total * 0.9, max(45, total * 0.25))
    }

    /// Whether a command's last output reads like a prompt waiting for an answer: the terminal's echo is off (a
    /// password prompt, a full-screen program), or the last thing printed doesn't end its line ("Continue?
    /// [y/N] "). A build step that printed a whole line and went quiet is working, not asking.
    static func looksLikePrompt(tail: Data, echoOff: Bool) -> Bool {
        if echoOff { return true }
        let visible = PTYText.clean(String(decoding: tail, as: UTF8.self))
        guard !visible.isEmpty else { return false }
        return !visible.hasSuffix("\n")
    }

    /// CPU time used so far by every process in a process group, in nanoseconds (their own and that of children
    /// they reaped, so a compiler that finished between two looks still counts). Nil when the group is gone.
    static func groupCPUTime(_ group: pid_t) -> UInt64? {
        guard group > 0 else { return nil }
        var pids = [pid_t](repeating: 0, count: 512)
        let bytes = pids.withUnsafeMutableBytes { raw in
            proc_listpids(UInt32(PROC_PGRP_ONLY), UInt32(group), raw.baseAddress, Int32(raw.count))
        }
        guard bytes > 0 else { return nil }
        let count = min(pids.count, Int(bytes) / MemoryLayout<pid_t>.size)
        var ticks: UInt64 = 0
        var found = false
        for pid in pids.prefix(count) where pid > 0 {
            var info = rusage_info_v2()
            let result = withUnsafeMutablePointer(to: &info) { pointer in
                pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(pid, RUSAGE_INFO_V2, $0)
                }
            }
            guard result == 0 else { continue }
            found = true
            ticks &+= info.ri_user_time &+ info.ri_system_time &+ info.ri_child_user_time &+ info.ri_child_system_time
        }
        guard found else { return nil }
        // These counters are in Mach time units (not nanoseconds on Apple silicon).
        return ticks / UInt64(machTimebase.denom) * UInt64(machTimebase.numer)
    }

    private static let machTimebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        if info.denom == 0 { info = mach_timebase_info_data_t(numer: 1, denom: 1) }
        return info
    }()

    /// Every process still in the session `session` leads: its own process group and any other group in it (a
    /// command that turned job control on, or GNU `timeout`, which moves itself into a group of its own and so
    /// was out of reach of a kill sent to the group). forkpty makes each child the leader of a new session, so the
    /// child's pid is the session's id, and no new process is given an id a session still uses: this finds that
    /// session's processes and no one else's. (A process that started a session of its own, a daemon, has left.)
    static func sessionMembers(_ session: pid_t) -> [pid_t] {
        guard session > 0 else { return [] }
        let needed = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard needed > 0 else { return [] }
        // Room for processes started between the two calls.
        var pids = [pid_t](repeating: 0, count: Int(needed) / MemoryLayout<pid_t>.size + 64)
        let bytes = pids.withUnsafeMutableBytes { raw in
            proc_listpids(UInt32(PROC_ALL_PIDS), 0, raw.baseAddress, Int32(raw.count))
        }
        guard bytes > 0 else { return [] }
        let count = min(pids.count, Int(bytes) / MemoryLayout<pid_t>.size)
        return pids.prefix(count).filter { $0 > 0 && getsid($0) == session }
    }

    /// `signal` to everything in the session `session` leads (see `sessionMembers`), its leader's group first.
    /// Safe while the session has anyone left in it, its leader reaped or not; when it has no one, nothing matches
    /// (an id coming round again would take the pids wrapping around, not the seconds a stop lasts).
    static func signalSession(_ session: pid_t, _ signal: Int32) {
        guard session > 0 else { return }
        kill(-session, signal)
        for member in sessionMembers(session) { kill(member, signal) }
    }

    /// One run_shell_command: the child, its pty and the limits, all on the job's own serial queue. Time is
    /// measured with the uptime clock, which stops while the Mac sleeps — a lid closed mid-build must not make
    /// every command look hours late on wake.
    private final class CommandJob: @unchecked Sendable {
        typealias Result = CommandReport

        private let queue = DispatchQueue(label: "vision.pty.runcommand", qos: .userInitiated)
        private let timeoutNanos: UInt64
        private let idleNanos: UInt64
        private let maxCapture: Int
        private let onOutput: (@Sendable (Data) -> Void)?

        private var completion: (@Sendable (Result) -> Void)?
        private var child: pid_t = -1
        private var master: Int32 = -1
        private var readSource: DispatchSourceRead?
        private var exitSource: DispatchSourceProcess?
        private var timer: DispatchSourceTimer?
        private var capture = Data()
        /// The last bytes printed, to judge whether the command stopped at a prompt.
        private var tail = Data()
        private var startedAt: UInt64 = 0
        private var lastOutputAt: UInt64 = 0
        private var lastBusyAt: UInt64 = 0
        private var lastCPU: UInt64?
        private var sawOutput = false
        private var timedOut = false
        /// The idle limit (silent at a prompt) stopped it, not the full timeout.
        private var stoppedAtPrompt = false
        private var cancelled = false
        private var killed = false
        private var exited = false
        private var reaped = false
        private var reapAttempts = 0
        /// The exit code, once the child has been collected.
        private var status: Int32?

        /// How often the limits are checked.
        private static var tick: DispatchTimeInterval { .milliseconds(250) }
        private static let tickNanos: UInt64 = 250_000_000

        init(timeout: TimeInterval, idleLimit: TimeInterval, maxCapture: Int,
             onOutput: (@Sendable (Data) -> Void)?) {
            timeoutNanos = Self.nanos(timeout)
            idleNanos = Self.nanos(idleLimit)
            self.maxCapture = max(1, maxCapture)
            self.onOutput = onOutput
        }

        private static func nanos(_ seconds: TimeInterval) -> UInt64 {
            guard seconds > 0 else { return 0 }
            return UInt64(min(seconds, 365 * 86_400) * 1_000_000_000)
        }

        private static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

        func cancel() {
            queue.async { [self] in
                cancelled = true
                killChild()
            }
        }

        func start(_ command: String, cwd: URL, cols: UInt16, rows: UInt16,
                   completion: @escaping @Sendable (Result) -> Void) {
            queue.async { [self] in
                self.completion = completion
                // Stopped before it started: nothing runs. 137 is what a killed command reports.
                if cancelled { complete(output: Data(), status: 128 + SIGKILL); return }
                launch(command, cwd: cwd, cols: cols, rows: rows)
            }
        }

        private func launch(_ command: String, cwd: URL, cols: UInt16, rows: UInt16) {
            // Everything the child touches between fork and exec must be allocated
            // beforehand: no Swift allocation is safe on the child side.
            let argv = PTY.makeCArray(["/bin/bash", "-c", command])
            let env = PTY.commandEnvironment(base: ProcessInfo.processInfo.environment)
            let envp = PTY.makeCArray(env.map { "\($0.key)=\($0.value)" })
            let cwdPath = strdup(cwd.path)
            let closeBound = ProcessHygiene.childCloseBound()

            var size = winsize(ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0)
            var masterFD: Int32 = -1
            let pid = forkpty(&masterFD, nil, nil, &size)
            if pid < 0 {
                PTY.freeCArray(argv); PTY.freeCArray(envp); free(cwdPath)
                complete(output: Data(), status: -1)
                return
            }
            if pid == 0 {
                // --- child: all it does is exec bash. The pty gives it a real
                // --- controlling terminal (cooked mode), so ssh/sudo/vim/pagers
                // --- behave as they would in Terminal.
                var empty = sigset_t()
                sigemptyset(&empty)
                sigprocmask(SIG_SETMASK, &empty, nil)   // see start(): don't inherit a blocked mask
                ProcessHygiene.closeInheritedDescriptors(below: closeBound)   // see start()
                _ = chdir(cwdPath)
                signal(SIGPIPE, SIG_DFL)
                signal(SIGINT, SIG_DFL)
                signal(SIGQUIT, SIG_DFL)
                execve(argv[0], argv, envp)
                _exit(127)
            }
            PTY.freeCArray(argv); PTY.freeCArray(envp); free(cwdPath)   // parent's copies

            child = pid
            master = masterFD
            startedAt = Self.now()
            lastOutputAt = startedAt
            lastBusyAt = startedAt

            // Non-blocking reads so the capture never stalls the pty.
            let flags = fcntl(masterFD, F_GETFL, 0)
            _ = fcntl(masterFD, F_SETFL, flags | O_NONBLOCK)
            _ = fcntl(masterFD, F_SETFD, FD_CLOEXEC)

            let reads = DispatchSource.makeReadSource(fileDescriptor: masterFD, queue: queue)
            reads.setEventHandler { [self] in readAvailable() }
            reads.setCancelHandler { close(masterFD) }
            readSource = reads

            let exits = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
            exits.setEventHandler { [self] in childExited() }
            exitSource = exits

            let limits = DispatchSource.makeTimerSource(queue: queue)
            limits.schedule(deadline: .now() + Self.tick, repeating: Self.tick, leeway: .milliseconds(50))
            limits.setEventHandler { [self] in checkLimits() }
            timer = limits

            reads.resume()
            exits.resume()
            limits.resume()
        }

        private func readAvailable() {
            guard master >= 0 else { return }
            var chunk = [UInt8](repeating: 0, count: 16_384)
            let chunkCount = chunk.count
            var reads = 0
            while reads < PTY.readsPerEvent {
                let count = chunk.withUnsafeMutableBytes { read(master, $0.baseAddress, chunkCount) }
                if count > 0 {
                    let data = Data(chunk[0..<count])
                    capture.append(data)
                    // Trimmed in steps, not on every read, so a full tail isn't copied for each chunk.
                    if capture.count > maxCapture + 65_536 { capture = Data(capture.suffix(maxCapture)) }
                    tail.append(data)
                    if tail.count > 512 { tail = Data(tail.suffix(256)) }
                    onOutput?(data)
                    lastOutputAt = Self.now()
                    sawOutput = true
                    if count < chunkCount { return }
                    reads += 1
                    continue
                }
                if count < 0 && errno == EINTR { continue }
                if count < 0 && errno == EAGAIN { return }
                // End of file, or EIO once every slave descriptor is closed: stop reading, or the source fires
                // in a tight loop until the call returns.
                closeMaster()
                if exited { finish() }
                return
            }
        }

        private func closeMaster() {
            readSource?.cancel()
            readSource = nil
            master = -1
        }

        private func childExited() {
            exitSource?.cancel()
            exitSource = nil
            exited = true
            // Killed, and bash has died of it: the session once more, for a child bash (or something under it) was
            // forking as the kill landed, which came into being after the first sweep and never got it. Before
            // bash is collected, so its id can't have passed to anyone else yet.
            if killed { PTY.signalSession(child, SIGKILL) }
            collectStatus()
            guard completion != nil else { return }   // finished already (a child that would not die)
            readAvailable()   // whatever it printed last
            if master < 0 {
                finish()
            } else {
                // Something the command left running in the background may hold the terminal open for good:
                // its output after this beat isn't waited for.
                queue.asyncAfter(deadline: .now() + .milliseconds(100)) { [self] in finish() }
            }
        }

        private func collectStatus() {
            guard !reaped, child > 0 else { return }
            var raw: Int32 = 0
            var result: pid_t
            repeat { result = waitpid(child, &raw, WNOHANG) } while result == -1 && errno == EINTR
            if result == child {
                reaped = true
                status = PTY.exitCode(raw)
            } else if result == -1 {
                reaped = true   // ECHILD: nothing left to collect
            }
        }

        private func checkLimits() {
            guard completion != nil, !exited, !killed else { return }
            let now = Self.now()
            if now &- startedAt > timeoutNanos {
                timedOut = true
                killChild()
                return
            }
            // The idle limit only counts once the command has printed something: a command that has never
            // printed anything is treated as slow, not stuck, and runs to the full timeout.
            guard sawOutput else { return }
            // Quiet but working — a link step, a long test — is not waiting for input: CPU used by the terminal's
            // foreground process group since the last look moves the idle clock on like output does.
            let group = master >= 0 ? tcgetpgrp(master) : -1
            if let cpu = PTY.groupCPUTime(group > 0 ? group : child) {
                if let last = lastCPU, cpu > last, cpu - last > Self.tickNanos / 20 { lastBusyAt = now }
                lastCPU = cpu
            }
            let quietSince = max(lastOutputAt, lastBusyAt)
            guard now &- quietSince > idleNanos else { return }
            guard PTY.looksLikePrompt(tail: tail, echoOff: echoIsOff()) else { return }
            timedOut = true
            stoppedAtPrompt = true
            killChild()
        }

        private func echoIsOff() -> Bool {
            guard master >= 0 else { return false }
            var settings = termios()
            guard tcgetattr(master, &settings) == 0 else { return false }
            return settings.c_lflag & tcflag_t(ECHO) == 0
        }

        /// SIGKILL to the command's whole session (its process group and any group it made), while the child is
        /// still ours (unreaped), and again when it exits (`childExited`). Its exit then finishes the call; one
        /// that doesn't die within a few seconds is given up on.
        private func killChild() {
            guard child > 0, !exited, !killed else { return }
            killed = true
            PTY.signalSession(child, SIGKILL)
            queue.asyncAfter(deadline: .now() + 5) { [self] in
                if completion != nil { finish() }
            }
        }

        private func finish() {
            guard completion != nil else { return }
            if exited && !reaped {
                collectStatus()
                if !reaped && reapAttempts < 250 {
                    // The exit was noticed a moment before the child could be collected: look again shortly.
                    reapAttempts += 1
                    queue.asyncAfter(deadline: .now() + .milliseconds(20)) { [self] in finish() }
                    return
                }
            }
            closeMaster()
            timer?.cancel()
            timer = nil
            // A child still not gone keeps its exit source, which collects it whenever it does exit.
            if exited {
                exitSource?.cancel()
                exitSource = nil
            }
            let output = capture.count > maxCapture ? Data(capture.suffix(maxCapture)) : capture
            // No status to collect (a child that would not die, or one reaped elsewhere): a killed command
            // reports what a kill gives, anything else a failure.
            complete(output: output, status: status ?? (killed || cancelled ? 128 + SIGKILL : -1))
        }

        private func complete(output: Data, status: Int32) {
            guard let completion else { return }
            self.completion = nil
            completion(CommandReport(output: output, exitStatus: status, timedOut: timedOut,
                                     stoppedAtPrompt: stoppedAtPrompt))
        }
    }

    // MARK: - C array helpers

    fileprivate static func makeCArray(_ values: [String]) -> UnsafeMutablePointer<UnsafeMutablePointer<CChar>?> {
        let array = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: values.count + 1)
        for (index, value) in values.enumerated() {
            array[index] = strdup(value)
        }
        array[values.count] = nil
        return array
    }

    fileprivate static func freeCArray(_ array: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) {
        var index = 0
        while let entry = array[index] {
            free(entry)
            index += 1
        }
        array.deallocate()
    }

    /// The user's login shell, or a sensible fallback.
    public static var defaultShell: String {
        if let shell = ProcessInfo.processInfo.environment["SHELL"],
           FileManager.default.isExecutableFile(atPath: shell) {
            return shell
        }
        for candidate in ["/bin/zsh", "/bin/bash", "/bin/sh"]
        where FileManager.default.isExecutableFile(atPath: candidate) {
            return candidate
        }
        return "/bin/sh"
    }
}
