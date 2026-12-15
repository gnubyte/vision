import Foundation

/// How many files and folders a project holds, up to a limit: a rough measure of its size for a turn's time estimate
/// (see `TurnPhaseState.scope`).
///
/// Dependency and build folders (`node_modules`, `.git`, `.build`…) are neither counted nor walked into. The count
/// that came before this one only left their contents out of the total — it still visited every file under them, so
/// a JavaScript project with a large `node_modules` was walked in full, on the main thread, at the start of every
/// turn. The answer is also kept for a minute per folder, and `countCached` does the walking off the caller's thread.
public enum ProjectFileCount {
    /// Folders that are never counted or walked into.
    public static let skipped: Set<String> = ["node_modules", ".git", ".build", "dist", ".venv", "__pycache__"]
    /// The count stops once it passes this (the estimate stops growing long before).
    public static let limit = 2_000

    private static let cache = BoundedCache<String, Int>(capacity: 32, ttl: 60)

    /// Count `root`'s entries, stopping at `limit + 1`.
    public static func count(_ root: URL, limit: Int = limit) -> Int {
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey])
        else { return 0 }
        var count = 0
        for case let url as URL in enumerator {
            if skipped.contains(url.lastPathComponent) {
                enumerator.skipDescendants()
                continue
            }
            count += 1
            if count > limit { break }
        }
        return count
    }

    /// The count from the last minute, if there is one.
    public static func recentCount(_ root: URL) -> Int? {
        cache.value(for: key(root))
    }

    /// The count from the last minute, or a fresh one made on a background thread.
    public static func countCached(_ root: URL) async -> Int {
        if let known = recentCount(root) { return known }
        let counted = await Task.detached(priority: .utility) { count(root) }.value
        cache.insert(counted, for: key(root))
        return counted
    }

    /// Forget what was counted (tests).
    public static func forgetCounts() { cache.removeAll() }

    private static func key(_ root: URL) -> String { root.standardizedFileURL.path }
}
