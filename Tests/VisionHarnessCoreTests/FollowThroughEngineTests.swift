import XCTest
@testable import VisionHarnessCore

/// The engine asking a reply that stopped short to follow through, instead of ending the run there.
final class FollowThroughEngineTests: XCTestCase {
    /// Replies in order, each with its own finish reason; "done" once the script runs out.
    private final class Script: LLMClient, @unchecked Sendable {
        struct Turn {
            var text = ""
            var calls: [ToolCall] = []
            var finish = "stop"
        }
        private let lock = NSLock()
        private var turns: [Turn]
        private(set) var requests: [LLMRequest] = []
        init(_ turns: [Turn]) { self.turns = turns }

        func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMStreamEvent, Error> {
            let turn: Turn = lock.withLock {
                requests.append(request)
                return turns.isEmpty ? Turn(text: "done") : turns.removeFirst()
            }
            return AsyncThrowingStream { continuation in
                if !turn.text.isEmpty { continuation.yield(.text(turn.text)) }
                continuation.yield(.done(calls: turn.calls, finish: turn.finish, usage: nil))
                continuation.finish()
            }
        }
        func listModels() async throws -> [String] { ["m"] }
    }

    private func run(_ script: Script, iterations: Int? = 12) async throws -> RunResult {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
        let engine = Engine.autoApproving(client: script, registry: ToolRegistry(tools: [EchoTool()]),
                                          systemPrompt: "system",
                                          config: .init(maxIterations: iterations, toolTimeout: 5, model: "m"),
                                          workspace: root, policy: PermissionPolicy(preset: .workspaceWrite, workspaceRoot: root))
        return try await engine.run(messages: [], userText: "go") { _ in }
    }

    private let echo = ToolCall(id: "1", name: "echo", arguments: #"{"text":"hi"}"#)

    private func followUps(_ result: RunResult) -> [LLMMessage] {
        result.messages.filter { $0.role == .user && $0.imageSource == FollowThrough.source }
    }

    func testAnAnnouncedStepAfterToolWorkIsFollowedThrough() async throws {
        let script = Script([.init(calls: [echo]), .init(text: "Now let me echo it again."),
                             .init(calls: [ToolCall(id: "2", name: "echo", arguments: #"{"text":"again"}"#)]),
                             .init(text: "Echoed twice.")])
        let result = try await run(script)
        XCTAssertEqual(result.finalText, "Echoed twice.")
        XCTAssertEqual(followUps(result).count, 1)
        XCTAssertTrue(followUps(result)[0].content?.contains("Now let me echo it again.") == true)
        XCTAssertEqual(result.messages.filter { $0.role == .tool }.count, 2, "the announced call did run")
    }

    func testTheModelIsAskedAtMostTwiceInARow() async throws {
        let script = Script([.init(calls: [echo])] + Array(repeating: .init(text: "Let me check."), count: 6))
        let result = try await run(script)
        XCTAssertEqual(followUps(result).count, FollowThrough.maxInARow)
        XCTAssertEqual(result.finalText, "Let me check.")
        XCTAssertFalse(result.hitIterationLimit)
    }

    /// `count` steps that each call the tool with something different.
    private func work(_ count: Int, from start: Int = 0) -> [Script.Turn] {
        (start..<start + count).map { .init(calls: [ToolCall(id: "w\($0)", name: "echo", arguments: #"{"text":"step \#($0)"}"#)]) }
    }

    func testWithoutAStepCapARunGoesOnUntilTheModelIsDone() async throws {
        let result = try await run(Script(work(260) + [.init(text: "All 260 done.")]), iterations: nil)
        XCTAssertEqual(result.finalText, "All 260 done.")
        XCTAssertFalse(result.hitIterationLimit)
        XCTAssertEqual(result.messages.filter { $0.role == .tool }.count, 260)
    }

    func testAStepCapStillPausesTheRun() async throws {
        let result = try await run(Script(work(20)), iterations: 5)
        XCTAssertTrue(result.hitIterationLimit)
        XCTAssertEqual(result.messages.filter { $0.role == .tool }.count, 5)
    }

    func testARunThatOnlyRepeatsItsFailuresIsStopped() async throws {
        // The same call that can't work, with the same look at the file in between, for ever.
        let stuck = (0..<200).map { step in
            Script.Turn(calls: [step % 2 == 0 ? ToolCall(id: "s\(step)", name: "no_such_tool", arguments: "{}")
                                              : ToolCall(id: "s\(step)", name: "echo", arguments: #"{"text":"hi"}"#)])
        }
        let result = try await run(Script(stuck), iterations: nil)
        XCTAssertTrue(result.stalled)
        XCTAssertFalse(result.hitIterationLimit)
        XCTAssertEqual(result.messages.filter { $0.role == .tool && $0.name == "no_such_tool" }.count, CircleWatch.limit + 1)
    }

    func testWaitingAndTryingNewThingsAreNotGoingInCircles() {
        var watch = CircleWatch()
        let poll = ToolCall(id: "1", name: "process_read", arguments: "{}")
        for _ in 0..<500 { watch.note(poll, output: "still building", failed: false) }
        XCTAssertFalse(watch.isStuck, "a call that works the same way each time is how a build is waited for")
        for attempt in 0..<500 {
            watch.note(ToolCall(id: "2", name: "edit", arguments: #"{"try":\#(attempt)}"#), output: "Error: no match", failed: true)
        }
        XCTAssertFalse(watch.isStuck, "each of those was something new")
        XCTAssertEqual(watch.sameFailureInARow, 1)
        for _ in 0...CircleWatch.limit { watch.note(poll, output: "Error: gone", failed: true) }
        XCTAssertTrue(watch.isStuck)
        XCTAssertEqual(watch.sameFailureInARow, CircleWatch.limit + 1)
        watch.startOver()
        XCTAssertFalse(watch.isStuck, "the user said something: worth another try")
    }

    /// Stops short now and then over a long run: each one led to more work, so none of them may end it.
    func testALongRunIsFollowedThroughAsOftenAsItNeeds() async throws {
        XCTAssertEqual(FollowThrough.allowance(6, step: 99), 6)
        XCTAssertEqual(FollowThrough.allowance(6, step: 100), 12)
        var turns: [Script.Turn] = []
        for block in 0..<8 {
            turns += work(30, from: block * 100)
            turns.append(.init(text: "Now let me echo the next batch."))
        }
        turns += work(1, from: 9_000) + [.init(text: "Every batch is done.")]
        let result = try await run(Script(turns), iterations: nil)
        XCTAssertEqual(result.finalText, "Every batch is done.")
        XCTAssertEqual(followUps(result).count, 8, "more than the six a hundred steps allow")
    }

    func testAConversationalPromiseBeforeAnyToolWorkEndsTheRun() async throws {
        let result = try await run(Script([.init(text: "I'll write to ann@example.com.")]))
        XCTAssertTrue(followUps(result).isEmpty)
        XCTAssertEqual(result.messages.count, 2)
    }

    func testWaitingOnBackgroundWorkEndsTheRun() async throws {
        let script = Script([.init(calls: [echo]), .init(text: "Started it; I'll pick up the results when it's done.")])
        let result = try await run(script)
        XCTAssertTrue(followUps(result).isEmpty)
        XCTAssertEqual(result.finalText, "Started it; I'll pick up the results when it's done.")
    }

    func testABlankReplyAfterAnAnnouncementIsAskedAgain() async throws {
        let script = Script([.init(text: "Let me echo it.", calls: [echo]), .init(text: ""), .init(text: "Echoed.")])
        let result = try await run(script)
        XCTAssertEqual(result.finalText, "Echoed.")
        XCTAssertEqual(result.messages.filter { $0.imageSource == "empty reply" }.count, 1)
    }

    func testAReplyCutOffByTheOutputLimitIsContinued() async throws {
        let script = Script([.init(text: "The answer is", finish: "length"), .init(text: " 42.")])
        let result = try await run(script)
        XCTAssertEqual(result.finalText, " 42.")
        XCTAssertEqual(followUps(result).count, 1)
        XCTAssertEqual(result.messages.map(\.role), [.user, .assistant, .user, .assistant])
    }

    func testABlankCutOffTurnIsLeftOutAndTheNoteJoinsTheTrailingUserMessage() async throws {
        let script = Script([.init(text: "", finish: "length"), .init(text: "Short answer.")])
        let result = try await run(script)
        XCTAssertEqual(result.messages.map(\.role), [.user, .assistant], "no blank turn, no second user message in a row")
        XCTAssertTrue(result.messages[0].content?.hasPrefix("go\n\n[Automatic message") == true)
        XCTAssertEqual(result.finalText, "Short answer.")
    }

    func testAToolCallThatDidNotParseIsAskedForAgain() async throws {
        let lt = String(UnicodeScalar(60)), gt = String(UnicodeScalar(62))
        let broken = "\(lt)tool_call\(gt)\n{\"name\": \"echo\", \"arguments\": {\"text\": \n\(lt)/tool_call\(gt)"
        let script = Script([.init(text: broken), .init(calls: [echo]), .init(text: "Echoed.")])
        let result = try await run(script)
        XCTAssertEqual(followUps(result).count, 1)
        XCTAssertTrue(followUps(result)[0].content?.contains("could not be read") == true)
        XCTAssertEqual(result.finalText, "Echoed.")
    }
}
