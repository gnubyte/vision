import XCTest
@testable import VisionMacApp
@testable import VisionHarnessCore

private final class LoopTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date()
    var now: Date {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
    func advance(to date: Date) { now = date }
}

/// `/loopuntil` through the real AppTransport and Engine with a fake streaming model. These tests distinguish the
/// timed loop from /goal: a completion marker cannot end it, the deadline cancels an in-flight turn, and Stop wins.
@MainActor
final class LoopUntilHostTests: XCTestCase {
    private var dir: URL!
    private var defaultsSuite: String!
    private var config: AppConfig!
    private var transport: AppTransport!
    private var clock: LoopTestClock!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("vision-loop-until-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        OpenAIClient.protocolClassesForTesting = [FakeModelServer.self]
        FakeModelServer.reset { _, _ in .text("Improving.") }
        defaultsSuite = ThrowawayDefaults.suiteName("vision-loop-until")
        config = AppConfig(defaults: UserDefaults(suiteName: defaultsSuite)!, secrets: MemorySecretStore())
        config.activate(.init(kind: .openAICompat, name: "stub", baseURL: "http://stub.test/v1", model: "stub-model"))
        config.computerToolsEnabled = false
        transport = AppTransport(config: config,
                                 log: ConversationLog(dir: dir.appendingPathComponent("log")),
                                 queueFile: dir.appendingPathComponent("queue.json"),
                                 skillLocations: SkillLocations(home: dir, appSupport: dir.appendingPathComponent("support")),
                                 vault: CredentialVault(directory: dir.appendingPathComponent("vault"), store: MemoryBlobStore()))
        transport.retryPolicy = RetryPolicy(delay: { _ in 0.01 })
        transport.goalErrorBackoff = { _ in 0.01 }
        clock = LoopTestClock()
        transport.loopNow = { [clock] in clock!.now }
    }

    override func tearDown() async throws {
        transport?.stopAll()
        try? await Task.sleep(nanoseconds: 60_000_000)
        OpenAIClient.protocolClassesForTesting = nil
        if let defaultsSuite { ThrowawayDefaults.remove(defaultsSuite) }
        PromptHistoryStore.waitForWrites()
        try? FileManager.default.removeItem(at: dir)
        transport = nil
        config = nil
        clock = nil
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 8,
                           _ condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { XCTFail("timed out waiting for \(what)"); return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func testCompletionMarkerDoesNotEndLoopAndDeadlineDoes() async throws {
        let replies = ["Looks finished.\nGOAL_COMPLETE", "Audited it again and improved the tests."]
        FakeModelServer.reset { _, index in .text(replies[min(index - 1, replies.count - 1)]) }
        let vm = transport.newSession(cwd: nil)
        transport.send("/loopuntil 30m improve the tests", sessionID: vm.id)
        try await waitUntil("the first model verdict") { FakeModelServer.seen.contains { $0.lastUser.contains("TIMED IMPROVEMENT LOOP") } }
        try await waitUntil("a round after the completion marker") {
            FakeModelServer.seen.contains { $0.lastUser.contains("[Loop until 30m") }
        }
        XCTAssertTrue(vm.running)
        XCTAssertEqual(vm.goal?.text, "improve the tests")
        XCTAssertNotNil(vm.goal?.deadline)
        XCTAssertNil(vm.goalCheckpoint, "a timed loop is not a resumable model-ended goal")

        clock.advance(to: vm.goal!.deadline!.addingTimeInterval(1))
        try await waitUntil("the deadline") { !vm.running }
        XCTAssertGreaterThanOrEqual(FakeModelServer.seen.count, 2)
        XCTAssertTrue(FakeModelServer.seen[0].lastUser.contains("Do not end the loop yourself"))
        XCTAssertTrue(FakeModelServer.seen[1].lastUser.contains("TASK (unchanged): improve the tests"))
        XCTAssertTrue(vm.entries.contains { $0.message?.text.contains("Time is up after") == true })
        XCTAssertFalse(vm.entries.contains { $0.message?.text.contains("Goal complete") == true })
        // The original command remains in prompt history, rather than a /goal fabricated for the loop.
        XCTAssertTrue(vm.promptHistory.contains { $0.text == "/loopuntil 30m improve the tests" })
    }

    func testDeadlineCancelsAnInFlightModelTurn() async throws {
        // Use the real wall clock for the timer itself; loopNow is restored so both parser and timer agree.
        transport.loopNow = Date.init
        FakeModelServer.reset { _, _ in .slow(30, "This answer is far beyond the deadline.") }
        let vm = transport.newSession(cwd: nil)
        let started = Date()
        transport.send("/loopuntil 1s audit the app", sessionID: vm.id)
        try await waitUntil("the slow request") { !FakeModelServer.seen.isEmpty }
        try await waitUntil("the deadline to stop the request", timeout: 6) { !vm.running }
        XCTAssertLessThan(Date().timeIntervalSince(started), 8)
        XCTAssertEqual(FakeModelServer.seen.count, 1, "no next round may start after the deadline")
        XCTAssertTrue(vm.entries.contains { $0.message?.text.contains("Time is up") == true })
        XCTAssertNil(vm.goal)
    }

    func testStopCancelsLoopInsteadOfReportingDeadline() async throws {
        FakeModelServer.reset { _, _ in .slow(30, "too late") }
        let vm = transport.newSession(cwd: nil)
        transport.send("/loopuntil 30m keep auditing", sessionID: vm.id)
        try await waitUntil("the request") { !FakeModelServer.seen.isEmpty }
        transport.stopSession(vm.id)
        try await waitUntil("Stop") { !vm.running }
        XCTAssertTrue(vm.entries.contains { $0.message?.text == "Stopped." })
        XCTAssertFalse(vm.entries.contains { $0.message?.text.contains("Time is up") == true })
        XCTAssertEqual(FakeModelServer.seen.count, 1)
    }

    func testInvalidLoopCommandNeverCallsTheModel() {
        let vm = transport.newSession(cwd: nil)
        transport.send("/loopuntil someday improve things", sessionID: vm.id)
        XCTAssertFalse(vm.running)
        XCTAssertTrue(vm.entries.last?.message?.text.contains("Usage: `/loopuntil") == true)
        XCTAssertTrue(FakeModelServer.seen.isEmpty)
    }
}
