import Foundation

// MARK: - Model requests in flight, shared by every chat
//
// Ten or twenty chats, each with subagents, send their model requests through a handful of shared URLSessions (one
// per pinned certificate for OpenAI-compatible servers, one for Bedrock). Three things here are shared between them
// on purpose:
//
//   - `ModelRequests`: every model session, so the app can drop all in-flight requests at once after a long sleep
//     (a socket the server gave up on long ago otherwise waits out the whole idle timer before anything retries).
//   - `ModelRequestGate`: a per-host queue for servers that run only a few requests at a time (Ollama, llama.cpp),
//     so the waiting happens in the app, where Stop ends it and no URLSession timer counts it. A chat's own requests
//     go before its subagents'.
//   - `RouteCooldown`: when one chat hears "slow down" (a 429 with Retry-After, a used-up quota), every chat on the
//     same route waits too, instead of each finding the limit on its own.

public enum ModelRequests {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var sessions: [ObjectIdentifier: URLSession] = [:]

    /// Remember a session that carries model requests, so `cancelAllInFlight` reaches it. Sessions are long-lived
    /// and shared (a handful per app run), so they are kept, not weakly held.
    static func register(_ session: URLSession) {
        lock.withLock { sessions[ObjectIdentifier(session)] = session }
    }

    /// How many model sessions are known, for tests.
    static var registeredCount: Int { lock.withLock { sessions.count } }

    /// Cancel every model request in flight on the OpenAI-compatible sessions and Bedrock's. Safe to call from any
    /// thread. Each request is cancelled after a random delay in `jitter` (seconds), so twenty chats don't all
    /// retry in the same instant.
    ///
    /// Meant for the app to call after the Mac wakes from a long sleep: a stream whose server gave up during the
    /// sleep never gets a reset, and would otherwise wait out the idle timer. The clients already turn a
    /// cancellation that isn't the chat's own Stop into a retryable connection error, so each chat simply retries.
    /// Requests that are only waiting for a model slot (`ModelRequestGate`) aren't touched: nothing was sent yet.
    public static func cancelAllInFlight(jitter: ClosedRange<TimeInterval> = 0...3) {
        let all = lock.withLock { Array(sessions.values) }
        for session in all {
            session.getAllTasks { tasks in
                for task in tasks where task.state == .running || task.state == .suspended {
                    let delay = jitter.upperBound > jitter.lowerBound
                        ? TimeInterval.random(in: jitter) : max(0, jitter.lowerBound)
                    if delay <= 0 {
                        task.cancel()
                    } else {
                        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) { task.cancel() }
                    }
                }
            }
        }
    }
}

// MARK: - A queue per model server

/// A cancellable queue per host, for servers that can only run a few requests at a time: first come, first served, with
/// subagents' requests (`isSubagent`) behind the others (but never for ever, see `mostAheadOfASubagent`).
///
/// A route with `maxParallelRequests` set takes a slot here before its request goes out, and gives it back when the
/// reply ends (or fails, or is stopped). A route without it (the default — hosted services, and vLLM/SGLang, which
/// batch) never waits. Waiting here costs nothing on the network: no URLSession timer is running, so a long queue
/// can't time out and turn into retries or failovers, and Stop ends the wait at once.
public final class ModelRequestGate: @unchecked Sendable {
    public static let shared = ModelRequestGate()

    /// Who hears about a request waiting for a slot: the number of requests ahead of it (0 = next) while it waits,
    /// then nil once it has its slot. Set as a task-local by the engine around `client.stream`, so it reaches the
    /// client's own request task (and the backups' through `FailoverClient`) without changing the stream's events.
    @TaskLocal public static var waitObserver: (@Sendable (Int?) -> Void)? = nil

    /// Whether the requests made here are a subagent's. They queue behind every request that isn't, so on a server
    /// with few slots the chat the user is talking to is answered before its subagents. Set as a task-local around a
    /// subagent's whole run; the client's own request task (and a backup's through `FailoverClient`) inherits it.
    @TaskLocal public static var isSubagent: Bool = false

    private struct Waiter {
        let id: UInt64
        let isSubagent: Bool
        let continuation: CheckedContinuation<Void, Error>
        let reporter: WaitReporter?
    }

    /// One waiter's place in line, told to its observer in order. Positions are announced by whichever chat gave
    /// a slot back, after the gate's lock is dropped, so an older position can arrive after a newer one — or after
    /// the waiter already has its slot, which would leave "waiting for a slot" on screen for the whole reply. Each
    /// position carries a stamp taken under the gate's lock; older ones, and any after `finish`, are dropped.
    final class WaitReporter: @unchecked Sendable {
        private let lock = NSLock()
        private let observer: @Sendable (Int?) -> Void
        private var lastStamp: UInt64 = 0
        private var reported = false
        private var finished = false

        init(_ observer: @escaping @Sendable (Int?) -> Void) { self.observer = observer }

        func report(_ ahead: Int, stamp: UInt64) {
            lock.withLock {
                guard !finished, stamp > lastStamp else { return }
                lastStamp = stamp
                reported = true
                observer(ahead)
            }
        }

        /// The wait is over (a slot, or Stop): nil, once, if a position was ever told.
        func finish() {
            lock.withLock {
                guard !finished else { return }
                finished = true
                if reported { observer(nil) }
            }
        }
    }

    /// How many requests in a row may go ahead of a waiting subagent's. With one chat it never comes to that: between
    /// two of its requests the slot is free for its subagents. Several chats that keep a server busy could hold a
    /// subagent off for ever, though, and with it the chat that waits for its report.
    static let mostAheadOfASubagent = 4

    private struct Lane {
        var limit: Int
        var running = 0
        var queue: [Waiter] = []
        /// How many got a slot since a subagent's request, waiting all the while, last did.
        var ahead = 0

        /// Whose turn it is: the first in line, or the first subagent's once enough others have gone ahead of it.
        mutating func next() -> Waiter? {
            guard let first = queue.first else { return nil }
            guard !first.isSubagent, let subagent = queue.firstIndex(where: \.isSubagent) else {
                ahead = 0
                return queue.removeFirst()
            }
            if ahead >= ModelRequestGate.mostAheadOfASubagent {
                ahead = 0
                return queue.remove(at: subagent)
            }
            ahead += 1
            return queue.removeFirst()
        }
    }

    private let lock = NSLock()
    private var lanes: [String: Lane] = [:]
    private var nextID: UInt64 = 0
    /// Orders position announcements (see `WaitReporter`).
    private var nextStamp: UInt64 = 0

    public init() {}

    /// A held slot. `release()` gives it back (once; later calls do nothing), and so does dropping the last
    /// reference, so a slot can't leak on a path that forgot to release it.
    public final class Slot: @unchecked Sendable {
        private let lock = NSLock()
        private var giveBack: (@Sendable () -> Void)?

        init(_ giveBack: (@Sendable () -> Void)?) { self.giveBack = giveBack }

        public func release() {
            let action = lock.withLock { () -> (@Sendable () -> Void)? in
                let action = giveBack
                giveBack = nil
                return action
            }
            action?()
        }

        deinit { giveBack?() }
    }

    /// The queue a route's requests share: its server (host and port), whatever the model or key.
    public static func key(for profile: ProviderProfile) -> String {
        guard let url = URL(string: profile.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = url.host?.lowercased() else { return profile.baseURL.lowercased() }
        let port = url.port ?? (url.scheme?.lowercased() == "http" ? 80 : 443)
        return "\(host):\(port)"
    }

    /// A slot for one of `profile`'s requests (no wait when it sets no limit).
    public func acquire(for profile: ProviderProfile) async throws -> Slot {
        try await acquire(key: Self.key(for: profile), limit: profile.maxParallelRequests)
    }

    /// A slot on `key`'s queue, which lets `limit` requests run at once; nil or 0 = no limit, no wait. Throws
    /// `CancellationError` when the task is cancelled while it waits.
    public func acquire(key: String, limit: Int?) async throws -> Slot {
        guard let limit, limit > 0 else { return Slot(nil) }
        try Task.checkCancellation()
        let reporter = Self.waitObserver.map { WaitReporter($0) }
        let isSubagent = Self.isSubagent
        // However the wait ends, the chat hears it is over (when it heard it was waiting).
        defer { reporter?.finish() }
        let id: UInt64 = lock.withLock {
            nextID &+= 1
            return nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                enum Outcome { case run, cancelled, queued(ahead: Int, stamp: UInt64, last: Bool) }
                // Cancellation is checked under the lock: a cancel that lands before the waiter is queued is seen
                // here, and one that lands after finds it in the queue (`onCancel` below takes the same lock).
                let outcome: Outcome = lock.withLock {
                    if Task.isCancelled { return .cancelled }
                    var lane = lanes[key] ?? Lane(limit: limit)
                    lane.limit = limit
                    if lane.running < lane.limit, lane.queue.isEmpty {
                        lane.running += 1
                        lanes[key] = lane
                        return .run
                    }
                    // A subagent's request goes to the end; any other one before the first subagent's.
                    let place = isSubagent ? lane.queue.count
                        : lane.queue.firstIndex(where: \.isSubagent) ?? lane.queue.count
                    lane.queue.insert(Waiter(id: id, isSubagent: isSubagent, continuation: continuation, reporter: reporter),
                                      at: place)
                    lanes[key] = lane
                    nextStamp &+= 1
                    return .queued(ahead: place, stamp: nextStamp, last: place == lane.queue.count - 1)
                }
                switch outcome {
                case .run: continuation.resume()
                case .cancelled: continuation.resume(throwing: CancellationError())
                case .queued(let ahead, let stamp, let last):
                    reporter?.report(ahead, stamp: stamp)
                    // The ones it went ahead of moved back.
                    if !last { announcePositions(key) }
                }
            }
        } onCancel: {
            let removed: Waiter? = lock.withLock {
                guard var lane = lanes[key], let index = lane.queue.firstIndex(where: { $0.id == id }) else { return nil }
                let waiter = lane.queue.remove(at: index)
                lanes[key] = lane
                return waiter
            }
            removed?.continuation.resume(throwing: CancellationError())
            // The ones behind it moved up.
            if removed != nil { announcePositions(key) }
        }
        return Slot { [self] in release(key: key) }
    }

    /// How many requests hold a slot on `key`, and how many wait, for tests and diagnostics.
    public func load(key: String) -> (running: Int, waiting: Int) {
        lock.withLock { (lanes[key]?.running ?? 0, lanes[key]?.queue.count ?? 0) }
    }

    private func release(key: String) {
        var admitted: [Waiter] = []
        lock.withLock {
            guard var lane = lanes[key] else { return }
            lane.running = max(0, lane.running - 1)
            while lane.running < lane.limit, let waiter = lane.next() {
                admitted.append(waiter)
                lane.running += 1
            }
            lanes[key] = lane.running == 0 && lane.queue.isEmpty ? nil : lane
        }
        for waiter in admitted { waiter.continuation.resume() }
        if !admitted.isEmpty { announcePositions(key) }
    }

    /// Tell everyone still waiting on `key` where they stand now.
    private func announcePositions(_ key: String) {
        let (waiting, stamp) = lock.withLock { () -> ([WaitReporter?], UInt64) in
            nextStamp &+= 1
            return (lanes[key]?.queue.map(\.reporter) ?? [], nextStamp)
        }
        for (ahead, reporter) in waiting.enumerated() { reporter?.report(ahead, stamp: stamp) }
    }
}

// MARK: - Cooling down a route together

/// A per-route "don't send before" time, shared by every chat. Set when a server says to slow down (a 429 or 503
/// with Retry-After, a used-up quota, a plain 429 for a few seconds); checked before each request goes out, which
/// then fails at once with the time left instead of adding another refused request.
public final class RouteCooldown: @unchecked Sendable {
    public static let shared = RouteCooldown()

    /// Until when a route rests, and the refusal that started it (repeated to the chats that wait on it).
    public struct Hold: Sendable, Equatable {
        public let until: Date
        public let status: Int
        public let body: String
    }

    private let lock = NSLock()
    private var holds: [String: Hold] = [:]
    private var observers: [UInt64: @Sendable (String) -> Void] = [:]
    private var lastObserver: UInt64 = 0

    public init() {}

    /// Have `handler` told the key of every route that starts to rest, or rests longer than it was going to: on the
    /// thread that heard the server say so, and never with the lock held (it may ask `active`). The fleet uses it to
    /// give such a server fewer subagents (see `AgentFleet`). Returns the ticket `stopObserving` takes.
    func observe(_ handler: @escaping @Sendable (String) -> Void) -> UInt64 {
        lock.withLock {
            lastObserver &+= 1
            observers[lastObserver] = handler
            return lastObserver
        }
    }

    func stopObserving(_ ticket: UInt64) {
        // Taken out under the lock, let go of after it: what a handler holds may be freed with it.
        let handler = lock.withLock { observers.removeValue(forKey: ticket) }
        _ = handler
    }

    /// The route a cool-down covers: the server and the key used on it (a rate limit belongs to the key), never
    /// the key itself.
    public static func key(for profile: ProviderProfile) -> String {
        var base = profile.baseURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while base.hasSuffix("/") { base.removeLast() }
        let key = profile.apiKey ?? ""
        return key.isEmpty ? base : "\(base)|\(key.hashValue)"
    }

    /// Rest `key` for `seconds` from `now` — unless it already rests longer.
    public func hold(_ key: String, for seconds: TimeInterval, status: Int, body: String, now: Date = Date()) {
        guard seconds > 0 else { return }
        let until = now.addingTimeInterval(seconds)
        let tell: [@Sendable (String) -> Void] = lock.withLock {
            // Expired holds go as new ones come, so the table stays the size of the routes in trouble.
            holds = holds.filter { $0.value.until > now }
            if let current = holds[key], current.until >= until { return [] }
            holds[key] = Hold(until: until, status: status, body: body)
            return Array(observers.values)
        }
        for handler in tell { handler(key) }
    }

    /// The hold on `key` now, if it still runs.
    public func active(_ key: String, now: Date = Date()) -> Hold? {
        lock.withLock {
            guard let hold = holds[key] else { return nil }
            if hold.until <= now {
                holds[key] = nil
                return nil
            }
            return hold
        }
    }

    /// Forget every hold (tests).
    public func reset() { lock.withLock { holds.removeAll() } }
}

// MARK: - Watching a stream go quiet

/// When the last byte of a streamed reply arrived, by the wall clock (which keeps counting while the Mac sleeps: a
/// stream that was silent through a long sleep is very likely dead).
///
/// Disarmed until the reply has started (`arm`): a server prefilling a long prompt legitimately sends nothing for
/// minutes, and URLSession's long idle timer covers that part. Once output is flowing, a reply that stops for
/// `limit` seconds is given up on and retried.
final class StreamIdleWatch: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: TimeInterval
    private var last: Date?
    private var fired = false

    init(limit: TimeInterval) { self.limit = limit }

    /// Output has started: from now on, silence counts.
    func arm() { lock.withLock { if last == nil { last = Date() } } }

    /// Bytes arrived.
    func touch() { lock.withLock { if last != nil { last = Date() } } }

    /// Whether the watchdog gave up on the stream.
    var didFire: Bool { lock.withLock { fired } }

    /// Seconds left before the stream counts as dead; nil while disarmed. Marks it fired once it runs out.
    func remaining(now: Date = Date()) -> TimeInterval? {
        lock.withLock {
            guard let last else { return nil }
            let left = limit - now.timeIntervalSince(last)
            if left <= 0 { fired = true }
            return left
        }
    }

    /// A task that calls `onIdle` once the armed stream has been silent for the limit, and then stops. Cancel it
    /// when the stream ends. It looks at least every few seconds, so a stream that went silent across a sleep is
    /// caught soon after wake rather than when the (sleep-paused) task timer would fire.
    func watch(_ onIdle: @escaping @Sendable () -> Void) -> Task<Void, Never> {
        Task { [self] in
            while !Task.isCancelled {
                let left = remaining()
                if let left, left <= 0 {
                    onIdle()
                    return
                }
                // Disarmed, it looks often enough that arming is noticed within a fraction of the limit.
                let wait = left.map { min(max($0, 0.05), 5) } ?? min(1, max(limit / 4, 0.05))
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            }
        }
    }
}

/// How long a started reply may go quiet on each server: `OpenAIClient.streamIdleLimit`, doubled each time the
/// watchdog cuts a reply there. Some servers (Ollama, LM Studio) send nothing while the model writes a tool call and
/// send the call only once it is complete, so a big file write is minutes of silence in the middle of a reply. Cut
/// at the same limit every time, its retry would be cut too, forever; lengthened, a later try gets through. Never
/// longer than `cap` (the prefill timer, which bounded every silence before the watchdog existed), so the worst case
/// is how it always was. Kept for the app's run: a server that pauses like this keeps doing it.
final class StreamIdleLimits: @unchecked Sendable {
    private let lock = NSLock()
    private let cap: TimeInterval
    private var limits: [String: TimeInterval] = [:]

    init(cap: TimeInterval) { self.cap = cap }

    /// The limit for a reply on `key`'s server now.
    func limit(for key: String, base: TimeInterval) -> TimeInterval {
        lock.withLock { min(cap, max(base, limits[key] ?? base)) }
    }

    /// The watchdog cut a reply on `key`'s server after `limit` seconds of silence: allow twice that next time.
    func lengthen(_ key: String, after limit: TimeInterval) {
        lock.withLock { limits[key] = min(cap, max(limits[key] ?? 0, limit * 2)) }
    }

    /// Forget what was learned (tests).
    func reset() { lock.withLock { limits.removeAll() } }
}

/// A URLSession task carried into the watchdog's task. URLSessionTask is thread-safe, but not marked Sendable in
/// every SDK this is built with.
final class SessionTaskHandle: @unchecked Sendable {
    private let task: URLSessionTask
    init(_ task: URLSessionTask) { self.task = task }
    func cancel() { task.cancel() }
}
