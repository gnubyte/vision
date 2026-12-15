import Foundation
import VisionHarnessCore

extension AppConfig {
    /// Duplicate a route (Settings ▸ AI Models ▸ Duplicate): the copy goes right below the original, named
    /// "<name> copy", switched on and with no role, and gets its own Keychain item holding the original's API key —
    /// written before the route appears, so nothing that rebuilds on the change finds it without one. Nothing else
    /// changes: the original keeps its key, its roles and its place, and stays the primary if it was.
    ///
    /// Only the route's own key is copied. A Guardian route reads the shared sign-in's token instead (see
    /// `apiKey(for:)`), and the copy does too, so that token is never written under a route of its own.
    /// Returns the copy, or nil when the route isn't in the list.
    @discardableResult
    public func duplicateRoute(_ original: ProviderProfile) -> ProviderProfile? {
        guard let index = providers.firstIndex(where: { $0.routeID == original.routeID }) else { return nil }
        let source = providers[index]
        let copy = source.duplicate(among: providers)
        let key = secrets.read(service: AppIdentity.KeychainService.provider, account: source.routeID) ?? ""
        // Always written: with no key to copy, this clears anything a removed route of that name left behind.
        setAPIKey(key, for: copy)
        providers.insert(copy, at: index + 1)
        return copy
    }
}
