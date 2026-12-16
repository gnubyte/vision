import XCTest
@testable import VisionHarnessCore

final class GoalCheckpointTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("goal-cp-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    func testGoalResumeIsACommandAndListedInHelp() {
        XCTAssertEqual(SlashCommand.parse("/goal-resume"), .goalResume)
        XCTAssertEqual(SlashCommand.parse("  /resume-goal "), .goalResume)
        XCTAssertEqual(SlashCommand.parse("/goal"), .goal(""))
        XCTAssertTrue(SlashCommand.catalog.contains { $0.usage == "/goal-resume" })
        // Typing "/goal" offers both.
        XCTAssertEqual(SlashCommand.catalog.filter { $0.usage.hasPrefix("/goal") }.count, 2)
    }

    func testTheStoreSavesLoadsAndForgets() {
        let store = GoalCheckpointStore(directory: dir)
        XCTAssertNil(store.load("chat-1"))
        var checkpoint = GoalCheckpoint(chatID: "chat-1", goal: "ship the build", roundsDone: 3,
                                        steps: [.init(content: "build", done: true), .init(content: "test", done: false, inProgress: true)],
                                        lastSummary: "Built it; tests next.", status: .stopped)
        store.save(checkpoint)
        XCTAssertEqual(store.load("chat-1"), checkpoint)

        checkpoint.roundsDone = 4
        store.save(checkpoint)
        store.save(GoalCheckpoint(chatID: "chat-2", goal: "other"))
        let all = store.loadAll()
        XCTAssertEqual(all.count, 2)
        XCTAssertEqual(all["chat-1"]?.roundsDone, 4, "a later save replaces the earlier one")

        store.remove("chat-1")
        XCTAssertNil(store.load("chat-1"))
        XCTAssertNotNil(store.load("chat-2"))
    }

    func testASaveThatFailsSaysSo() throws {
        // A file where the folder should be: the directory can't be made, so nothing can be written.
        try Data("not a folder".utf8).write(to: dir)
        let store = GoalCheckpointStore(directory: dir)
        let told = expectation(description: "the failure is reported")
        store.onWriteError = { reason in
            XCTAssertFalse(reason.isEmpty)
            told.fulfill()
        }
        store.save(GoalCheckpoint(chatID: "chat-1", goal: "ship it"))
        store.flush()
        wait(for: [told], timeout: 5)
    }

    func testStepsRoundTripThroughTodos() {
        let todos = [TodoItem(id: "a", content: "one", status: .completed),
                     TodoItem(id: "b", content: "two", status: .inProgress),
                     TodoItem(id: "c", content: "three")]
        let checkpoint = GoalCheckpoint(chatID: "c", goal: "g", steps: GoalCheckpoint.steps(from: todos))
        XCTAssertEqual(checkpoint.stepsDone, 1)
        XCTAssertEqual(checkpoint.todos.map(\.status), [.completed, .inProgress, .pending])
        XCTAssertEqual(checkpoint.todos.map(\.content), ["one", "two", "three"])
    }

    func testTheResumePromptSaysWhatWasDone() {
        let checkpoint = GoalCheckpoint(chatID: "c", goal: "migrate the database", roundsDone: 5,
                                        steps: [.init(content: "write the migration", done: true),
                                                .init(content: "run it on staging", done: false)],
                                        lastSummary: "Migration written and reviewed.", status: .stopped)
        let prompt = GoalProtocol.resume(from: checkpoint)
        XCTAssertTrue(prompt.hasPrefix("[Resuming]"))
        XCTAssertTrue(prompt.contains("GOAL: migrate the database"))
        XCTAssertTrue(prompt.contains(GoalProtocol.completeMarker))
        XCTAssertTrue(prompt.contains("5 rounds done"))
        XCTAssertTrue(prompt.contains("the user stopped it"))
        XCTAssertTrue(prompt.contains("[x] write the migration"))
        XCTAssertTrue(prompt.contains("[ ] run it on staging"))
        XCTAssertTrue(prompt.contains("> Migration written and reviewed."))
    }

    func testARunningCheckpointReadsAsAQuitOrCrash() {
        let checkpoint = GoalCheckpoint(chatID: "c", goal: "g", roundsDone: 1, status: .running)
        XCTAssertTrue(GoalProtocol.progressNote(checkpoint).contains("quit or crashed"))
        XCTAssertEqual(checkpoint.progressLine, "Interrupted after 1 round")
        let blocked = GoalCheckpoint(chatID: "c", goal: "g", roundsDone: 2, steps: [.init(content: "x", done: true)],
                                     status: .blocked, reason: "need the API key")
        XCTAssertTrue(GoalProtocol.progressNote(blocked).contains("need the API key"))
        XCTAssertEqual(blocked.progressLine, "Paused after 2 rounds · 1 of 1 steps done")
    }

    func testTheSummaryKeepsTheEndOfALongReplyAndDropsThinking() {
        XCTAssertNil(GoalCheckpoint.summary(of: "   "))
        XCTAssertEqual(GoalCheckpoint.summary(of: "<think>hmm</think>Done the first half."), "Done the first half.")
        let long = String(repeating: "a", count: 2_000) + "THE END"
        let clipped = GoalCheckpoint.summary(of: long, limit: 100)!
        XCTAssertTrue(clipped.hasSuffix("THE END"))
        XCTAssertEqual(clipped.count, 101)
    }

    func testACheckpointThatCantBeWrittenSaysSo() throws {
        // A file where the folder should be: the write fails.
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let blocker = dir.appendingPathComponent("blocked")
        try Data().write(to: blocker)
        let store = GoalCheckpointStore(directory: blocker)
        let reported = expectation(description: "reported")
        store.onWriteError = { _ in reported.fulfill() }
        store.save(GoalCheckpoint(chatID: "c", goal: "g", roundsDone: 0, steps: [], lastSummary: "", status: .stopped))
        wait(for: [reported], timeout: 2)
        GoalCheckpointStore.waitForWrites()
    }
}
