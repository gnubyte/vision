import Foundation
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Running a short helper program without wedging the caller
//
// Helpers like screencapture, osascript and git are run with a deadline, and the caller may be cancelled (the user
// pressed Stop) at any moment. Reading a pipe with a blocking call while the program writes to the other one is how a
// tool call hangs for good: the program fills the pipe nobody is reading and waits, and the reader waits for an end
// that never comes. So everything here is driven by events: both pipes are read as data arrives (into capped
// buffers), the end of the program is a termination handler, the deadline is a timer that sends SIGTERM and then
// SIGKILL, and cancellation stops the program and answers at once. Whichever comes first answers the caller, once.

/// What one run of a helper program gave back.
public struct ChildProcessResult: Sendable {
    /// The exit status (128 + the signal when a signal ended it); -1 when it didn't start, ran out of time or was
    /// cancelled.
    public var status: Int32
    public var output: Data
    public var error: Data
    public var timedOut: Bool
    public var cancelled: Bool
    /// Why the program couldn't be started (nil once it ran).
    public var launchError: String?

    public var ok: Bool { status == 0 && !timedOut && !cancelled && launchError == nil }
}

public enum ChildProcess {
    /// The most standard output kept by default; the program can keep writing, the rest is read and dropped.
    public static let defaultOutputCap = 8 << 20
    /// The most standard error kept.
    static let errorCap = 1 << 20
    /// How long to wait for the pipes to close once the program has exited: a daemon it started can hold them open
    /// for good.
    static let drainGrace: TimeInterval = 2
    /// Between SIGTERM and SIGKILL.
    static let killGrace: TimeInterval = 2

    /// Runs `path` with `arguments`, waits at most `timeout` seconds, and returns what it printed. Never blocks a
    /// thread while waiting. Cancelling the calling task stops the program (and the process group it leads) and
    /// returns at once with `cancelled` set. `mergeError` sends standard error into `output`, as a shell's `2>&1`.
    public static func run(_ path: String, _ arguments: [String], timeout: TimeInterval,
                           currentDirectory: URL? = nil, environment: [String: String]? = nil,
                           mergeError: Bool = false, outputCap: Int = defaultOutputCap) async -> ChildProcessResult {
        let run = Run(path: path, arguments: arguments, timeout: timeout, currentDirectory: currentDirectory,
                      environment: environment, mergeError: mergeError, outputCap: outputCap)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                run.start(continuation)
            }
        } onCancel: {
            run.cancel()
        }
    }

    /// One run. All state is behind `lock`; handlers and timers keep the run alive until it has answered.
    private final class Run: @unchecked Sendable {
        private let lock = NSLock()
        private let process = Process()
        private let outPipe = Pipe()
        private let errPipe: Pipe?
        private let timeout: TimeInterval
        private let outputCap: Int
        private let name: String

        private var out = Data()
        private var err = Data()
        private var outOpen = true
        private var errOpen: Bool
        private var launched = false
        /// The process group the program leads (its pid; 0 until it has started). See `stop()`.
        private var group: pid_t = 0
        /// A stop (cancellation or deadline) has begun.
        private var stopping = false
        private var exited = false
        private var answered = false
        private var cancelled = false
        private var timedOut = false
        private var continuation: CheckedContinuation<ChildProcessResult, Never>?

        init(path: String, arguments: [String], timeout: TimeInterval, currentDirectory: URL?,
             environment: [String: String]?, mergeError: Bool, outputCap: Int) {
            self.timeout = max(0.1, timeout)
            self.outputCap = outputCap
            self.name = URL(fileURLWithPath: path).lastPathComponent
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = arguments
            if let currentDirectory { process.currentDirectoryURL = currentDirectory }
            if let environment { process.environment = environment }
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = outPipe
            if mergeError {
                errPipe = nil
                errOpen = false
                process.standardError = outPipe
            } else {
                let pipe = Pipe()
                errPipe = pipe
                errOpen = true
                process.standardError = pipe
            }
        }

        func start(_ continuation: CheckedContinuation<ChildProcessResult, Never>) {
            lock.lock()
            if cancelled {
                // Cancelled before it started: don't start it at all.
                answered = true
                lock.unlock()
                continuation.resume(returning: ChildProcessResult(status: -1, output: Data(), error: Data(),
                                                                  timedOut: false, cancelled: true, launchError: nil))
                return
            }
            self.continuation = continuation
            lock.unlock()

            outPipe.fileHandleForReading.readabilityHandler = { [self] handle in
                let chunk = handle.availableData
                received(chunk, error: false)
            }
            errPipe?.fileHandleForReading.readabilityHandler = { [self] handle in
                let chunk = handle.availableData
                received(chunk, error: true)
            }
            process.terminationHandler = { [self] finished in
                // Break the process → handler → run cycle once it has fired.
                finished.terminationHandler = nil
                didExit()
            }
            do {
                try process.run()
            } catch {
                // A spawn that fails (too many open files or processes after hours of work) is an answer, not a
                // crash: nothing ever reads the status of a process that never ran.
                clearReaders()
                process.terminationHandler = nil
                let why = "\(name) couldn't be started: \(error.localizedDescription)"
                answer(launchError: why)
                return
            }
            lock.lock()
            launched = true
            group = process.processIdentifier
            // Cancelled while it was being started: it answered already, so only the stopping is left.
            let stopNow = answered && cancelled
            lock.unlock()
            if stopNow { stop() }

            // Weak: a run that has answered must not live on until its deadline. It holds the pipes' read ends, and
            // git's 120 s limit times dozens of quick calls would run the app out of file descriptors (and then out
            // of spawns), the very failure this file is here to prevent.
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self else { return }
                lock.lock()
                let late = !answered && !exited
                if late { timedOut = true }
                lock.unlock()
                guard late else { return }
                stop()
                // However it goes (a program stuck in the kernel ignores even SIGKILL), answer soon after.
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + ChildProcess.killGrace + ChildProcess.drainGrace) { [self] in
                    answer()
                }
            }
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let running = launched && !exited
            lock.unlock()
            if running { stop() }
            answer()
        }

        private func received(_ chunk: Data, error: Bool) {
            if chunk.isEmpty {
                // End of this pipe.
                let handle = error ? errPipe?.fileHandleForReading : outPipe.fileHandleForReading
                handle?.readabilityHandler = nil
                lock.lock()
                if error { errOpen = false } else { outOpen = false }
                let done = exited && !outOpen && !errOpen
                lock.unlock()
                if done { answer() }
                return
            }
            lock.lock()
            if error {
                if err.count < ChildProcess.errorCap { err.append(chunk.prefix(ChildProcess.errorCap - err.count)) }
            } else if out.count < outputCap {
                out.append(chunk.prefix(outputCap - out.count))
            }
            lock.unlock()
        }

        private func didExit() {
            lock.lock()
            exited = true
            let drained = !outOpen && !errOpen
            let lateGroup = stopping ? group : 0
            lock.unlock()
            // Stopped, and the program has gone: SIGTERM its group once more for a child it was starting as the
            // first one landed (see `stop()`), so that child too gets to end cleanly before the SIGKILL.
            if lateGroup > 0 { _ = killpg(lateGroup, SIGTERM) }
            if drained {
                answer()
            } else {
                // The output normally ends right after the exit; a child that kept the pipe can't hold the caller.
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + ChildProcess.drainGrace) { [self] in
                    answer()
                }
            }
        }

        /// SIGTERM to the program and the process group it leads (Foundation starts each child as the leader of a
        /// group of its own, and what the program starts stays in it, so hooks, ssh and the like go too), then
        /// SIGKILL to whatever of the group is still there.
        ///
        /// The group, not the program, is what decides that a stop is done. The program can be gone while what it
        /// started is not: git, for one, blocks signals while it forks a child (a hook, ssh, an alias's shell), so a
        /// SIGTERM that lands then reaches git just after the fork, and git dies at once, before it has noted the
        /// child as one to stop. The child came into being after the group was signalled, so it never got the
        /// signal, and it runs on as an orphan, still in the group. Hence the second SIGTERM when the program exits
        /// (`didExit`) and the SIGKILL to the group even when the program has gone by then.
        private func stop() {
            lock.lock()
            stopping = true
            lock.unlock()
            send(SIGTERM)
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + ChildProcess.killGrace) { [self] in
                send(SIGKILL)
            }
        }

        private func send(_ sig: Int32) {
            lock.lock()
            let group = self.group
            // Once it has exited and been reaped its pid may belong to someone else. Not so the group's id: no new
            // process is given an id a group still uses, so the group can be signalled after its leader has gone for
            // as long as anything is left in it (and when nothing is, killpg finds no group; a new process leading a
            // group under that id would take the pids wrapping around, not the two seconds a stop lasts).
            let pid = launched && !exited ? process.processIdentifier : 0
            lock.unlock()
            if group > 0 { _ = killpg(group, sig) }
            if pid > 0 { _ = kill(pid, sig) }
        }

        private func clearReaders() {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe?.fileHandleForReading.readabilityHandler = nil
        }

        /// Answers the caller, once: whichever of exit, deadline and cancellation gets here first.
        private func answer(launchError: String? = nil) {
            lock.lock()
            guard !answered, let continuation else {
                lock.unlock()
                return
            }
            answered = true
            self.continuation = nil
            var status: Int32 = -1
            if exited && !timedOut && !cancelled && launchError == nil {
                status = process.terminationReason == .uncaughtSignal
                    ? 128 + process.terminationStatus : process.terminationStatus
            }
            let result = ChildProcessResult(status: status, output: out, error: err, timedOut: timedOut,
                                            cancelled: cancelled, launchError: launchError)
            lock.unlock()
            clearReaders()
            continuation.resume(returning: result)
        }
    }
}
