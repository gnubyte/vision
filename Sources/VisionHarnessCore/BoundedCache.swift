import Foundation

/// A small thread-safe cache with a size limit and, optionally, a time limit.
///
/// Used where the same answer is asked for far more often than it changes: a message's parsed markdown (asked for on
/// every redraw of the transcript), a Keychain secret (asked for on every redraw of the composer), the size of a
/// project (asked for at the start of every turn). When the cache is full the entries used longest ago go first —
/// a quarter of them at once, so a full cache doesn't sort itself on every insert. With a `ttl`, an entry older than
/// that is treated as absent and asked for again.
public final class BoundedCache<Key: Hashable & Sendable, Value: Sendable>: @unchecked Sendable {
    private struct Slot {
        var value: Value
        var stored: Date
        var used: UInt64
    }

    private let lock = NSLock()
    private var slots: [Key: Slot] = [:]
    private var tick: UInt64 = 0
    /// How many entries it holds at most.
    public let capacity: Int
    /// How long an entry stays good, in seconds; nil keeps it until it is pushed out or removed.
    public let ttl: TimeInterval?
    private let now: @Sendable () -> Date

    public init(capacity: Int, ttl: TimeInterval? = nil, now: @escaping @Sendable () -> Date = { Date() }) {
        self.capacity = max(1, capacity)
        self.ttl = ttl
        self.now = now
    }

    /// The cached value, or nil when there is none (or it has expired).
    public func value(for key: Key) -> Value? {
        lock.withLock {
            guard var slot = slots[key] else { return nil }
            if let ttl, now().timeIntervalSince(slot.stored) >= ttl {
                slots[key] = nil
                return nil
            }
            tick &+= 1
            slot.used = tick
            slots[key] = slot
            return slot.value
        }
    }

    /// Store `value` under `key`, replacing what was there.
    public func insert(_ value: Value, for key: Key) {
        lock.withLock {
            tick &+= 1
            slots[key] = Slot(value: value, stored: now(), used: tick)
            if slots.count > capacity { evictLocked() }
        }
    }

    /// The cached value, or `make()`'s — which is then cached. `make` runs outside the lock, so two callers asking
    /// for the same missing key at once may both make it; the later one is kept.
    public func value(for key: Key, orMake make: () throws -> Value) rethrows -> Value {
        if let hit = value(for: key) { return hit }
        let made = try make()
        insert(made, for: key)
        return made
    }

    public func remove(_ key: Key) {
        _ = lock.withLock { slots.removeValue(forKey: key) }
    }

    public func removeAll() {
        lock.withLock { slots.removeAll() }
    }

    /// How many entries it holds now (expired ones included until they are next asked for).
    public var count: Int {
        lock.withLock { slots.count }
    }

    private func evictLocked() {
        let keep = max(1, capacity * 3 / 4)
        let oldest = slots.sorted { $0.value.used < $1.value.used }.prefix(slots.count - keep)
        for (key, _) in oldest { slots[key] = nil }
    }
}
