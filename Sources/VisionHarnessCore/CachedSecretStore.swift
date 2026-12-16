import Foundation

/// A secret store that remembers what it read for a few seconds.
///
/// The app asks for the main model's key every time it needs the route — the composer's model menu and context gauge
/// do on every redraw, a turn does several times as it starts — and each Keychain read is a round trip to `securityd`
/// on the calling thread, usually the main one. Here a read is remembered for `ttl` seconds, and a write through this
/// store forgets the remembered value at once, so the app always reads back what it just saved. A change made to the
/// Keychain some other way (another app, a backup being restored) shows once the remembered value runs out. A read
/// that failed (`.unavailable`: a locked Keychain, a refused prompt) is remembered for a little longer than that
/// (`unavailableTTL`): the composer reads the main model's key several times per redraw, and asking a Keychain that
/// just said no again on every keystroke kept the main thread waiting on `securityd` (or on a prompt) over and over.
/// A write, `forgetFailures()` (the app calls it when the Mac wakes) or the time running out lets the next read ask.
public final class CachedSecretStore: SecretStore, @unchecked Sendable {
    private let base: any SecretStore
    private let cache: BoundedCache<String, SecretLookup>
    /// Reads that came back `.unavailable`, remembered for `unavailableTTL`.
    private let failures: BoundedCache<String, SecretLookup>
    /// Writes so far, by key (guarded by `writesLock`): a read that a write overlapped doesn't remember what it read,
    /// which may be the value from before the write.
    private let writesLock = NSLock()
    private var writes: [String: Int] = [:]

    public init(base: any SecretStore, ttl: TimeInterval = 10, unavailableTTL: TimeInterval = 30,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.base = base
        self.cache = BoundedCache(capacity: 256, ttl: ttl, now: now)
        self.failures = BoundedCache(capacity: 256, ttl: unavailableTTL, now: now)
    }

    /// The store it reads through.
    public var wrapped: any SecretStore { base }

    private static func key(_ service: String, _ account: String) -> String { service + "\u{1F}" + account }

    public func read(service: String, account: String) -> String? {
        if case .found(let value) = lookup(service: service, account: account) { return value }
        return nil
    }

    public func lookup(service: String, account: String) -> SecretLookup {
        let key = Self.key(service, account)
        if let known = cache.value(for: key) ?? failures.value(for: key) { return known }
        let before = writesLock.withLock { writes[key] ?? 0 }
        let found = base.lookup(service: service, account: account)
        writesLock.withLock {
            guard (writes[key] ?? 0) == before else { return }
            if found == .unavailable { failures.insert(found, for: key) } else { cache.insert(found, for: key) }
        }
        return found
    }

    public func write(_ value: String?, service: String, account: String) {
        let key = Self.key(service, account)
        // Counted before and after: a read that began before the write, or while it ran, sees a different count.
        writesLock.withLock { writes[key, default: 0] += 1 }
        base.write(value, service: service, account: account)
        writesLock.withLock {
            writes[key, default: 0] += 1
            cache.remove(key)
            failures.remove(key)
        }
    }

    /// Forget everything remembered (the Keychain was changed behind the store's back).
    public func forgetAll() {
        cache.removeAll()
        failures.removeAll()
    }

    /// Forget only the reads that failed, so the next read asks the Keychain again (it may have been unlocked).
    public func forgetFailures() {
        failures.removeAll()
    }
}
