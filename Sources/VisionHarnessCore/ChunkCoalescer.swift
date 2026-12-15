import Foundation

/// Gathers bytes arriving on one queue (a pty read loop) so another (the main actor) takes them in a few large
/// batches rather than one hop per read. `append` says when a drain has to be scheduled — only when none is
/// pending already — and `drain` hands over at most `limit` bytes, saying whether more are waiting, so one burst of
/// output cannot hold the main thread for long.
public final class ChunkCoalescer: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = Data()
    private var scheduled = false

    public init() {}

    /// Add `data`. True when the caller must schedule a drain.
    public func append(_ data: Data) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        pending.append(data)
        if scheduled { return false }
        scheduled = true
        return true
    }

    /// Take up to `limit` bytes. When `more` is true a drain is still owed: the caller schedules another.
    public func drain(limit: Int = .max) -> (data: Data, more: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if pending.count <= limit {
            let all = pending
            pending = Data()
            scheduled = false
            return (all, false)
        }
        let head = Data(pending.prefix(limit))
        pending = Data(pending.dropFirst(limit))
        return (head, true)
    }

    public var pendingCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return pending.count
    }
}
