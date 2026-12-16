import Foundation
import XCTest

// MARK: - Settings a test can throw away
//
// A suite with a plain name ("tests-<UUID>") lives in ~/Library/Preferences/<name>.plist, and nothing a test can do
// in tearDown takes that file away for good: `removePersistentDomain(forName:)` (on any instance) only empties it,
// and when the test wrote more than once, cfprefsd writes the emptied file again up to ~10 s later — after any
// `removeItem`. Every run used to leave one file per test behind.
//
// So a throwaway suite is named by an absolute path instead (as `IsolatedRun` does): its plist sits in a folder under
// the temporary directory, the test process writes it itself (no cfprefsd, nothing written later), and removing the
// file removes it. Reopening `UserDefaults(suiteName: suite)` by the same name sees the same settings.
//
// One thing a path suite doesn't do like a real domain: `persistentDomain(forName:)` reads the file, which may not
// have caught up with what was just written. Tests of code that reads a whole domain that way (the settings
// migration) take a plain-named suite from `domainName(_:)`; `remove(_:)` empties it, and the file cfprefsd writes
// back later is deleted when the test process exits (waiting, if it must, until that write has landed).
//
// Each test target has its own copy of this file (test targets can't share sources).

enum ThrowawayDefaults {
    /// Where every throwaway path suite's plist goes.
    static let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("vision-test-defaults", isDirectory: true)

    /// A fresh, unused suite name ("<folder>/<prefix>-<UUID>.plist"). The caller removes it with `remove(_:)`
    /// (or uses `XCTestCase.throwawayDefaults(_:)`, which does).
    static func suiteName(_ prefix: String) -> String {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("\(prefix)-\(UUID().uuidString).plist").path
    }

    /// A fresh, unused plain domain name ("<prefix>-<UUID>"), for a test that needs a real settings domain (see the
    /// top of the file). Remove it with `remove(_:)` like any other.
    static func domainName(_ prefix: String) -> String { "\(prefix)-\(UUID().uuidString)" }

    /// Opens a suite by the name `suiteName(_:)` or `domainName(_:)` gave.
    static func open(_ suite: String) -> UserDefaults {
        guard let defaults = UserDefaults(suiteName: suite) else { preconditionFailure("could not open \(suite)") }
        return defaults
    }

    /// Forgets a suite and deletes its file. Safe to call more than once, and for a suite never written.
    static func remove(_ suite: String) {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        guard !suite.hasPrefix("/") else {
            try? FileManager.default.removeItem(atPath: suite)
            return
        }
        let plist = preferencesFile(suite)
        try? FileManager.default.removeItem(atPath: plist)
        LateWrites.shared.expect(plist)
    }

    private static func preferencesFile(_ domain: String) -> String {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Preferences/\(domain).plist").path
    }
}

/// The plain domains removed during this run, whose emptied file cfprefsd may still write back: deleted at exit.
private final class LateWrites: @unchecked Sendable {
    static let shared = LateWrites()

    /// How long after a removal cfprefsd may still write the emptied file (seen: up to ~8 s).
    private static let window: TimeInterval = 12

    private let lock = NSLock()
    private var files: [String: Date] = [:]
    private var armed = false

    func expect(_ plist: String) {
        lock.lock()
        defer { lock.unlock() }
        files[plist] = Date()
        if !armed {
            armed = true
            atexit { LateWrites.shared.sweep() }
        }
    }

    /// Deletes each file once cfprefsd's emptied copy has landed, waiting no longer than `window` after its removal.
    private func sweep() {
        lock.lock()
        var waiting = files
        files = [:]
        lock.unlock()
        let fm = FileManager.default
        while !waiting.isEmpty {
            for (plist, removedAt) in waiting {
                let landed = fm.contents(atPath: plist).flatMap {
                    try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any]
                }?.isEmpty == true
                if landed || Date().timeIntervalSince(removedAt) > Self.window {
                    try? fm.removeItem(atPath: plist)
                    waiting[plist] = nil
                }
            }
            if !waiting.isEmpty { usleep(100_000) }
        }
    }
}

extension XCTestCase {
    /// A fresh suite that is removed when the current test ends (a teardown block: it runs after the test method,
    /// before `tearDown()`). Reopen it by `suite` to read what the code under test wrote.
    func throwawayDefaults(_ prefix: String) -> (defaults: UserDefaults, suite: String) {
        let suite = throwawaySuite(prefix)
        return (ThrowawayDefaults.open(suite), suite)
    }

    /// Just the name of a fresh suite that is removed when the current test ends.
    func throwawaySuite(_ prefix: String) -> String {
        let suite = ThrowawayDefaults.suiteName(prefix)
        addTeardownBlock { ThrowawayDefaults.remove(suite) }
        return suite
    }
}
