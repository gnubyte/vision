import Foundation

/// Batches a fast stream of events — a model streaming its reply — into a few deliveries a second, in order.
///
/// The engine calls back from its own task for every chunk the model sends, easily a hundred times a second. Handing
/// each chunk to the main actor as a task of its own re-rendered the transcript once per token, and nothing promised
/// that those tasks would run in the order they were made. A coalescer keeps one ordered buffer instead: `push` adds
/// an event (gluing a chunk onto the one before it when the two are the same kind) and says whether, and after how
/// long, the caller should schedule a delivery; `drain` hands over everything pending. At most one delivery is
/// scheduled at a time, and two deliveries of streamed chunks are at least `interval` apart. Anything that isn't a
/// streamed chunk (a tool starting, a permission question) is delivered without waiting.
public final class EventCoalescer<Event: Sendable>: @unchecked Sendable {
    /// Two adjacent events as one, or nil when they must stay apart.
    public typealias Merge = @Sendable (_ earlier: Event, _ later: Event) -> Event?

    private let lock = NSLock()
    private var pending: [Event] = []
    private var scheduled = false
    private var lastDrain = Date.distantPast
    /// The shortest time between two deliveries of streamed chunks, in seconds.
    public let interval: TimeInterval
    private let isStreamed: @Sendable (Event) -> Bool
    private let merge: Merge
    private let now: @Sendable () -> Date

    public init(interval: TimeInterval, isStreamed: @escaping @Sendable (Event) -> Bool,
                merge: @escaping Merge, now: @escaping @Sendable () -> Date = { Date() }) {
        self.interval = max(0, interval)
        self.isStreamed = isStreamed
        self.merge = merge
        self.now = now
    }

    /// Add an event. Returns how long to wait before calling `drain`, or nil when a delivery is already scheduled
    /// (the event goes out with it).
    public func push(_ event: Event) -> TimeInterval? {
        lock.withLock {
            if let last = pending.last, let merged = merge(last, event) {
                pending[pending.count - 1] = merged
            } else {
                pending.append(event)
            }
            guard !scheduled else { return nil }
            scheduled = true
            guard isStreamed(event) else { return 0 }
            return max(0, interval - now().timeIntervalSince(lastDrain))
        }
    }

    /// Everything pending, oldest first. The next `push` schedules a delivery again.
    public func drain() -> [Event] {
        lock.withLock {
            let out = pending
            pending = []
            scheduled = false
            lastDrain = now()
            return out
        }
    }

    /// Nothing is waiting to be delivered.
    public var isEmpty: Bool {
        lock.withLock { pending.isEmpty }
    }
}

extension EngineEvent {
    /// A piece of a reply still streaming in — the events worth batching.
    public var isStreamedChunk: Bool {
        switch self {
        case .textDelta, .reasoningDelta: true
        default: false
        }
    }

    /// Two adjacent chunks of the same kind as one; nil for anything else (which keeps its place in the order).
    public static func merged(_ earlier: EngineEvent, _ later: EngineEvent) -> EngineEvent? {
        switch (earlier, later) {
        case (.textDelta(let a), .textDelta(let b)): .textDelta(a + b)
        case (.reasoningDelta(let a), .reasoningDelta(let b)): .reasoningDelta(a + b)
        default: nil
        }
    }
}

extension EventCoalescer where Event == EngineEvent {
    /// How often a streaming reply reaches the screen: about 30 times a second, smooth to the eye and a fraction of
    /// the token rate.
    public static var streamInterval: TimeInterval { 1.0 / 30 }

    /// A coalescer for an engine run's events.
    public convenience init(interval: TimeInterval = EventCoalescer.streamInterval) {
        self.init(interval: interval, isStreamed: { $0.isStreamedChunk }, merge: { EngineEvent.merged($0, $1) })
    }
}
