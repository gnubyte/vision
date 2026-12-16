import Foundation

// MARK: - The tool watchdog
//
// A tool call has a time limit, and the user can press Stop at any moment. Both have to end the call even when the
// tool ignores cancellation (a blocking read, a helper that never answers, a plugin that never checks): a chat whose
// tool never returns stays "Stopping…" until the app quits, refuses new messages, and holds up a queue behind it.
// A task group can't do that, because it always waits for every child before it returns. So the tool runs in a task
// of its own, and the call answers with whichever comes first: the tool's result, the deadline, or cancellation.
// A tool that loses the race is cancelled and left to finish on its own; `abandonedCount` says how many are still
// out there, so a leak shows.

enum ToolWatchdog {
    private static let abandoned = AbandonedCounter()

    /// Tool calls that were answered by the deadline or by Stop and haven't finished yet.
    static var abandonedCount: Int { abandoned.value }

    static func timedOutMessage(_ timeout: TimeInterval) -> String {
        "Error: tool timed out after \(Int(timeout))s. It may still be running in the background; check what it did before running it again."
    }

    static let cancelledMessage = "Error: cancelled by user."

    /// Runs `work` and returns its result, or a timed-out result after `timeout` seconds, or a cancelled result as
    /// soon as the calling task is cancelled, whichever is first. Never waits for `work` once the deadline or the
    /// cancellation has answered. A call that is already cancelled doesn't start `work` at all.
    static func run(timeout: TimeInterval, _ work: @escaping @Sendable () async -> ToolResult) async -> ToolResult {
        if Task.isCancelled { return ToolResult(output: cancelledMessage) }
        let race = Race()
        // Unstructured, so nothing here has to wait for it. (It inherits priority and task-locals, not cancellation:
        // the race below passes cancellation on.)
        let worker = Task {
            let result = await work()
            race.workFinished(result)
        }
        let timer = Task {
            do {
                // Capped at a year: a huge (or infinite) limit must not trap converting to nanoseconds.
                try await Task.sleep(nanoseconds: UInt64(min(max(0, timeout), 31_536_000) * 1_000_000_000))
            } catch {
                return  // the work finished, or the call was cancelled: nothing to time out
            }
            if race.giveUp(ToolResult(output: timedOutMessage(timeout))) { worker.cancel() }
        }
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                race.wait(continuation)
            }
        } onCancel: {
            if race.giveUp(ToolResult(output: cancelledMessage)) { worker.cancel() }
        }
        timer.cancel()
        return result
    }

    /// Who answered first. Resumes the waiting call exactly once, and keeps the abandoned count straight: one up
    /// when the call gives up on a running tool, one down when such a tool finally finishes.
    private final class Race: @unchecked Sendable {
        private enum State { case running, finished, abandoned }
        private let lock = NSLock()
        private var state = State.running
        private var answer: ToolResult?
        private var continuation: CheckedContinuation<ToolResult, Never>?

        func wait(_ continuation: CheckedContinuation<ToolResult, Never>) {
            lock.lock()
            if let answer {
                lock.unlock()
                continuation.resume(returning: answer)
                return
            }
            self.continuation = continuation
            lock.unlock()
        }

        func workFinished(_ result: ToolResult) {
            lock.lock()
            switch state {
            case .running:
                state = .finished
                deliver(result)
            case .abandoned:
                state = .finished
                lock.unlock()
                ToolWatchdog.abandoned.add(-1)
            case .finished:
                lock.unlock()
            }
        }

        /// The deadline or cancellation: answers with `result` if the tool hasn't. True when it did (the caller then
        /// cancels the tool).
        func giveUp(_ result: ToolResult) -> Bool {
            lock.lock()
            guard state == .running else {
                lock.unlock()
                return false
            }
            state = .abandoned
            ToolWatchdog.abandoned.add(1)
            deliver(result)
            return true
        }

        /// Called with the lock held; releases it.
        private func deliver(_ result: ToolResult) {
            if let continuation {
                self.continuation = nil
                lock.unlock()
                continuation.resume(returning: result)
            } else {
                answer = result
                lock.unlock()
            }
        }
    }

    private final class AbandonedCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        func add(_ delta: Int) { lock.withLock { count += delta } }
    }
}
