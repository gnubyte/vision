import Foundation

/// A secret store that remembers what it read for a few seconds.
///
/// The app asks for the main model's key every time it needs the route — the composer's model menu and context gauge
/// do on every redraw, a turn does several times as it starts — and each Keychain read is a round trip to `securityd`
/// on the calling thread, usually the main one. Here a read is remembered for `ttl` seconds, and a write through this
/// store forgets the remembered value at once, so the app always reads back what it just saved. A change made to the
/// Keychain some other way (another app, a backup being restored) shows once the remembered value runs out. A read
/// that failed (`.unavailable`: a locked Keychain, a refused prompt) is never remembered — the next read asks again.
public final class CachedSecretStore: SecretStore {
    private let base: any SecretStore
    private let cache: BoundedCache<String, SecretLookup>

    public init(base: any SecretStore, ttl: TimeInterval = 10, now: @escaping @Sendable () -> Date = { Date() }) {
        self.base = base
        self.cache = BoundedCache(capacity: 256, ttl: ttl, now: now)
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
        if let known = cache.value(for: key) { return known }
        let found = base.lookup(service: service, account: account)
        if found != .unavailable { cache.insert(found, for: key) }
        return found
    }

    public func write(_ value: String?, service: String, account: String) {
        base.write(value, service: service, account: account)
        cache.remove(Self.key(service, account))
    }

    /// Forget everything remembered (the Keychain was changed behind the store's back).
    public func forgetAll() {
        cache.removeAll()
    }
}
