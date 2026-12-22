import Foundation

// MARK: - Duplicating a route
//
// Settings ▸ AI Models can duplicate a route: the same server, headers, model, context window, thinking, privacy,
// certificate and plan terms under a new name ("Fireworks AI copy"), so trying another model on the same account
// is a change of one field instead of a second trip through a guide. A route is identified by its name and model
// (`routeID`), so the new name alone gives the copy an identity of its own; its API key is a separate Keychain
// item, copied from the original's (see `AppConfig.duplicateRoute`), so removing either one never takes the other's
// key with it.

extension ProviderProfile {
    /// A copy of this route to sit beside it in `routes`: every setting carried over, under a name no route there
    /// has. It starts out like a route that was just added — switched on, with no role (not a subagent server, not
    /// a backup; never the primary, which isn't stored on the route) — and without the key, which lives in the
    /// Keychain, not on the route.
    ///
    /// Two things about subagents need a choice. A "no" to them is kept: like the plan's terms it says what may be done
    /// with this account, and a copy that quietly allowed it again (as a primary with nothing chosen does) would undo
    /// it. The separate model for subagents is not: a copy is made to try another model, and its subagents should use
    /// that one until the user picks something else.
    public func duplicate(among routes: [ProviderProfile]) -> ProviderProfile {
        var copy = self
        copy.name = Self.copyName(for: name, among: routes)
        copy.apiKey = nil
        copy.enabled = nil
        copy.subagentWorker = subagentWorker == false ? false : nil
        copy.subagentModel = nil
        copy.backup = nil
        return copy
    }

    /// "Spark copy", then "Spark copy 2", "Spark copy 3" … — the first that no route in `routes` is called. A copy of
    /// a copy counts on from the same base ("Spark copy 2", not "Spark copy copy").
    public static func copyName(for name: String, among routes: [ProviderProfile]) -> String {
        let base = baseName(name.trimmingCharacters(in: .whitespaces))
        let taken = Set(routes.map { $0.name.trimmingCharacters(in: .whitespaces).lowercased() })
        let first = base.isEmpty ? "Copy" : "\(base) copy"
        if !taken.contains(first.lowercased()) { return first }
        var n = 2
        while taken.contains("\(first) \(n)".lowercased()) { n += 1 }
        return "\(first) \(n)"
    }

    /// The name without a trailing " copy" or " copy N".
    private static func baseName(_ name: String) -> String {
        guard let range = name.range(of: #"\s+copy(\s+\d+)?$"#, options: [.regularExpression, .caseInsensitive]) else {
            return name
        }
        return String(name[..<range.lowerBound])
    }
}
