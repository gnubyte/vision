import XCTest
@testable import VisionHarnessCore

/// A clock a test moves by hand.
private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_000_000)
    var now: Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}

/// The caches and the event batching that keep the main thread free while a chat starts and streams.
final class BoundedCacheTests: XCTestCase {
    func testStoresAndReturnsValues() {
        let cache = BoundedCache<String, Int>(capacity: 4)
        XCTAssertNil(cache.value(for: "a"))
        cache.insert(1, for: "a")
        XCTAssertEqual(cache.value(for: "a"), 1)
        cache.insert(2, for: "a")
        XCTAssertEqual(cache.value(for: "a"), 2)
        cache.remove("a")
        XCTAssertNil(cache.value(for: "a"))
    }

    func testFullCacheDropsTheLeastRecentlyUsed() {
        let cache = BoundedCache<Int, Int>(capacity: 4)
        for i in 0..<4 { cache.insert(i, for: i) }
        // 0 is used again, so 1 is now the oldest.
        _ = cache.value(for: 0)
        cache.insert(4, for: 4)
        XCTAssertLessThanOrEqual(cache.count, 4)
        XCTAssertEqual(cache.value(for: 0), 0, "a value used recently stays")
        XCTAssertEqual(cache.value(for: 4), 4, "the new value is kept")
        XCTAssertNil(cache.value(for: 1), "the value used longest ago goes first")
    }

    func testEntriesExpireAfterTheirTimeToLive() {
        let clock = TestClock()
        let cache = BoundedCache<String, String>(capacity: 8, ttl: 10, now: { clock.now })
        cache.insert("v", for: "k")
        clock.advance(9)
        XCTAssertEqual(cache.value(for: "k"), "v")
        clock.advance(2)
        XCTAssertNil(cache.value(for: "k"))
    }

    func testOrMakeRunsOnceForTheSameKey() {
        let cache = BoundedCache<String, Int>(capacity: 8)
        var made = 0
        for _ in 0..<5 {
            XCTAssertEqual(cache.value(for: "k") { made += 1; return 42 }, 42)
        }
        XCTAssertEqual(made, 1)
    }
}

final class EventCoalescerTests: XCTestCase {
    private func texts(_ events: [EngineEvent]) -> [String] {
        events.map { event in
            switch event {
            case .textDelta(let t): "text:\(t)"
            case .reasoningDelta(let t): "reasoning:\(t)"
            case .toolStarted(let id, _, _): "tool:\(id)"
            default: "other"
            }
        }
    }

    func testAdjacentChunksOfTheSameKindAreGluedAndOrderIsKept() {
        let events = EventCoalescer<EngineEvent>()
        _ = events.push(.reasoningDelta("thinking "))
        _ = events.push(.reasoningDelta("hard"))
        _ = events.push(.textDelta("Hel"))
        _ = events.push(.textDelta("lo"))
        _ = events.push(.toolStarted(id: "t1", name: "read_file", preview: "a.swift"))
        _ = events.push(.textDelta("after"))
        XCTAssertEqual(texts(events.drain()), ["reasoning:thinking hard", "text:Hello", "tool:t1", "text:after"])
        XCTAssertTrue(events.isEmpty)
    }

    func testOnlyOneDeliveryIsScheduledAtATime() {
        let events = EventCoalescer<EngineEvent>()
        XCTAssertNotNil(events.push(.textDelta("a")))
        XCTAssertNil(events.push(.textDelta("b")))
        XCTAssertNil(events.push(.toolStarted(id: "t", name: "n", preview: "")))
        _ = events.drain()
        XCTAssertNotNil(events.push(.textDelta("c")), "after a delivery the next event schedules one again")
    }

    func testStreamedChunksWaitOutTheIntervalAndOtherEventsDoNot() {
        let clock = TestClock()
        let events = EventCoalescer<EngineEvent>(interval: 0.1, isStreamed: { $0.isStreamedChunk },
                                                 merge: { EngineEvent.merged($0, $1) }, now: { clock.now })
        // Nothing delivered yet: the first chunk goes out at once.
        XCTAssertEqual(events.push(.textDelta("a")), 0)
        _ = events.drain()
        clock.advance(0.03)
        let wait = events.push(.textDelta("b"))
        XCTAssertNotNil(wait)
        XCTAssertEqual(wait ?? 0, 0.07, accuracy: 0.0001, "a chunk right after a delivery waits out the interval")
        _ = events.drain()
        clock.advance(0.01)
        XCTAssertEqual(events.push(.toolStarted(id: "t", name: "n", preview: "")), 0,
                       "a tool starting is shown without waiting")
    }

    func testOnlyChunksMerge() {
        XCTAssertNil(EngineEvent.merged(.textDelta("a"), .reasoningDelta("b")))
        XCTAssertNil(EngineEvent.merged(.finished(usage: nil), .textDelta("b")))
        XCTAssertTrue(EngineEvent.textDelta("x").isStreamedChunk)
        XCTAssertFalse(EngineEvent.finished(usage: nil).isStreamedChunk)
    }
}

final class MarkdownCacheTests: XCTestCase {
    func testCachedParseMatchesAFreshParse() {
        let source = "# Title\n\nSome **bold** text.\n\n- one\n- two\n\n```swift\nlet x = 1\n```\n\n---\n\n---"
        let fresh = Markdown.parse(source).map(\.id)
        XCTAssertEqual(Markdown.parseCached(source).map(\.id), fresh)
        XCTAssertEqual(Markdown.parseCached(source).map(\.id), fresh, "a second ask gives the same blocks")
        XCTAssertEqual(Markdown.inlineCached("a **b** `c`"), Markdown.inline("a **b** `c`"))
    }
}

/// A secret store that counts how often it is asked.
private final class CountingSecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]
    private var reads = 0
    var unavailable = false
    var readCount: Int { lock.withLock { reads } }

    func read(service: String, account: String) -> String? {
        if case .found(let value) = lookup(service: service, account: account) { return value }
        return nil
    }

    func lookup(service: String, account: String) -> SecretLookup {
        lock.withLock {
            reads += 1
            if unavailable { return .unavailable }
            return values["\(service)/\(account)"].map(SecretLookup.found) ?? .missing
        }
    }

    func write(_ value: String?, service: String, account: String) {
        lock.withLock { values["\(service)/\(account)"] = (value?.isEmpty ?? true) ? nil : value }
    }
}

final class CachedSecretStoreTests: XCTestCase {
    func testReadsAreRememberedUntilTheyExpire() {
        let clock = TestClock()
        let base = CountingSecretStore()
        base.write("sk-1", service: "s", account: "a")
        let store = CachedSecretStore(base: base, ttl: 10, now: { clock.now })
        for _ in 0..<20 { XCTAssertEqual(store.read(service: "s", account: "a"), "sk-1") }
        XCTAssertEqual(base.readCount, 1)
        // "There is none" is remembered too.
        XCTAssertNil(store.read(service: "s", account: "none"))
        XCTAssertNil(store.read(service: "s", account: "none"))
        XCTAssertEqual(base.readCount, 2)
        clock.advance(11)
        _ = store.read(service: "s", account: "a")
        XCTAssertEqual(base.readCount, 3)
    }

    func testAWriteIsReadBackAtOnce() {
        let base = CountingSecretStore()
        let store = CachedSecretStore(base: base, ttl: 60)
        XCTAssertNil(store.read(service: "s", account: "a"))
        store.write("sk-new", service: "s", account: "a")
        XCTAssertEqual(store.read(service: "s", account: "a"), "sk-new")
        store.write(nil, service: "s", account: "a")
        XCTAssertNil(store.read(service: "s", account: "a"))
    }

    func testAFailedReadIsRememberedBrieflyThenAskedAgain() {
        let clock = TestClock()
        let base = CountingSecretStore()
        base.unavailable = true
        let store = CachedSecretStore(base: base, ttl: 60, unavailableTTL: 30, now: { clock.now })
        for _ in 0..<10 { XCTAssertEqual(store.lookup(service: "s", account: "a"), .unavailable) }
        XCTAssertEqual(base.readCount, 1, "a Keychain that said no isn't asked again on every redraw")
        base.unavailable = false
        base.write("sk", service: "s", account: "a")
        XCTAssertEqual(store.lookup(service: "s", account: "a"), .unavailable, "still within the short wait")
        clock.advance(31)
        XCTAssertEqual(store.read(service: "s", account: "a"), "sk", "asked again once the wait runs out")
        XCTAssertEqual(base.readCount, 2)
    }

    func testAWriteOrAWakeAsksAFailedReadAgainAtOnce() {
        let base = CountingSecretStore()
        base.unavailable = true
        let store = CachedSecretStore(base: base, ttl: 60, unavailableTTL: 30)
        XCTAssertEqual(store.lookup(service: "s", account: "a"), .unavailable)
        base.unavailable = false
        store.forgetFailures()
        XCTAssertNil(store.read(service: "s", account: "a"), "forgetting failures lets the next read ask")
        XCTAssertEqual(base.readCount, 2)

        base.unavailable = true
        XCTAssertEqual(store.lookup(service: "s", account: "b"), .unavailable)
        base.unavailable = false
        store.write("sk-b", service: "s", account: "b")
        XCTAssertEqual(store.read(service: "s", account: "b"), "sk-b", "a write is read back at once")
    }
}

final class ProjectFileCountTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("vision-count-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        ProjectFileCount.forgetCounts()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        ProjectFileCount.forgetCounts()
    }

    private func touch(_ path: String) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: url)
    }

    func testDependencyFoldersAreNeitherCountedNorWalked() throws {
        try touch("Sources/a.swift")
        try touch("Sources/b.swift")
        for i in 0..<50 { try touch("node_modules/pkg\(i)/index.js") }
        try touch(".git/HEAD")
        try touch(".build/debug/thing.o")
        // A file whose name merely contains a skipped word still counts.
        try touch("distance.swift")
        // Sources, a.swift, b.swift, distance.swift
        XCTAssertEqual(ProjectFileCount.count(root), 4)
    }

    func testCountingStopsPastTheLimit() throws {
        for i in 0..<30 { try touch("f\(i).txt") }
        XCTAssertEqual(ProjectFileCount.count(root, limit: 10), 11)
    }

    func testCountIsKeptForAWhile() async throws {
        try touch("a.txt")
        let first = await ProjectFileCount.countCached(root)
        XCTAssertEqual(first, 1)
        XCTAssertEqual(ProjectFileCount.recentCount(root), 1)
        try touch("b.txt")
        let second = await ProjectFileCount.countCached(root)
        XCTAssertEqual(second, 1, "the minute-old count is used")
        ProjectFileCount.forgetCounts()
        let third = await ProjectFileCount.countCached(root)
        XCTAssertEqual(third, 2)
    }
}

final class PromptHistoryWriteTests: XCTestCase {
    func testWritesLandInOrderOffTheCallersThread() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vision-ph-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        // The folder doesn't exist yet: the writer makes it.
        let file = dir.appendingPathComponent("nested/prompt-history.json")
        let store = PromptHistoryStore(fileURL: file)
        for i in 0..<50 {
            store.add(.init(chatID: "c", chatTitle: "T", mode: .chat, text: "prompt \(i)", turnID: "turn-\(i)"))
        }
        store.finish(turnID: "turn-49", outcome: .completed(evidence: 1), duration: 3)
        PromptHistoryStore.waitForWrites()
        let reloaded = PromptHistoryStore(fileURL: file)
        XCTAssertEqual(reloaded.count, 50)
        XCTAssertEqual(reloaded.all.last?.duration, 3, "the newest snapshot is the one on disk")
    }
}
