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

    private func run(_ script: Script, iterations: Int? = 12, tools: [any ToolExecutor] = [EchoTool()],
                     circles: CircleWatch? = nil) async throws -> RunResult {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
        let engine = Engine.autoApproving(client: script, registry: ToolRegistry(tools: tools),
                                          systemPrompt: "system",
                                          config: .init(maxIterations: iterations, toolTimeout: 5, model: "m"),
                                          workspace: root, policy: PermissionPolicy(preset: .workspaceWrite, workspaceRoot: root))
        return try await engine.run(messages: [], userText: "go", circles: circles) { _ in }
    }

    private let echo = ToolCall(id: "1", name: "echo", arguments: #"{"text":"hi"}"#)

    private func followUps(_ result: RunResult) -> [LLMMessage] {
        result.messages.filter { $0.role == .user && $0.imageSource == FollowThrough.source }
    }

    private func blankNotes(_ result: RunResult) -> Int {
        result.messages.filter { $0.imageSource == "empty reply" }.count
    }

    private func toolOutputs(_ result: RunResult) -> [String] {
        result.messages.filter { $0.role == .tool }.compactMap(\.content)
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
        XCTAssertNil(result.unfinished)
    }

    func testTheModelIsAskedAtMostTwiceInARow() async throws {
        let script = Script([.init(calls: [echo])] + Array(repeating: .init(text: "Let me check."), count: 6))
        let result = try await run(script)
        XCTAssertEqual(followUps(result).count, FollowThrough.maxInARow)
        XCTAssertEqual(result.finalText, "Let me check.")
        XCTAssertFalse(result.hitIterationLimit)
        XCTAssertEqual(result.unfinished, .announced("Let me check."), "the caller can say it stopped short")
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
        XCTAssertNil(result.unfinished)
        XCTAssertNotNil(result.circles, "the run that carries on is told what this one had repeated")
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
        XCTAssertNil(result.circles, "a circle that was stopped isn't handed on, or the next run would stop at once")
    }

    /// A command that exits with an error every time, saying each time how long it took.
    private final class FailingCommand: ToolExecutor, @unchecked Sendable {
        static let name = RunShellCommandTool.name
        static let spec = ToolSpec(name: name, description: "run", parameters: "{}")
        private let lock = NSLock()
        private var runs = 0
        func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
            let run = lock.withLock { () -> Int in runs += 1; return runs }
            return ToolResult(output: "Command exited with code 1.\nbuild failed in \(run).\(run)s", failed: true)
        }
    }

    func testACommandThatKeepsFailingIsToldSoAndThenStopped() async throws {
        let make = ToolCall(id: "b", name: RunShellCommandTool.name, arguments: #"{"command":"make"}"#)
        let result = try await run(Script(Array(repeating: Script.Turn(calls: [make]), count: 2 * CircleWatch.movingLimit)),
                                   iterations: nil, tools: [FailingCommand()])
        XCTAssertTrue(result.stalled, "an exit code is a failure, though the output doesn't start with Error:")
        let outputs = toolOutputs(result)
        XCTAssertEqual(outputs.count, CircleWatch.movingLimit + 1, "its numbers change, so it gets longer")
        XCTAssertFalse(outputs[1].contains("times in a row"))
        XCTAssertTrue(outputs[2].contains("has now failed 3 times in a row"), outputs[2])
        XCTAssertTrue(outputs[2].contains("one command that loops until it's ready"), outputs[2])
    }

    /// A file that never changes.
    private struct SameFile: ToolExecutor {
        static let name = "read_file"
        static let spec = ToolSpec(name: name, description: "read", parameters: "{}")
        func execute(args: JSONString, in context: ToolContext) async -> ToolResult { ToolResult(output: "1 | hello") }
    }

    func testARunThatOnlyReadsTheSameFileAgainIsToldSoAndThenStopped() async throws {
        let look = Script.Turn(calls: [ToolCall(id: "r", name: "read_file", arguments: #"{"file_path":"a.txt"}"#)])
        let result = try await run(Script(Array(repeating: look, count: 100)), iterations: nil, tools: [SameFile()])
        XCTAssertTrue(result.stalled)
        let outputs = toolOutputs(result)
        XCTAssertEqual(outputs.count, CircleWatch.limit + 1)
        XCTAssertEqual(outputs[1], "1 | hello")
        XCTAssertTrue(outputs[2].contains("has returned the same result 3 times"), outputs[2])
    }

    func testACircleLongerThanOneRunIsStillNoticed() async throws {
        let stuck = Script.Turn(calls: [ToolCall(id: "s", name: "no_such_tool", arguments: "{}")])
        let first = try await run(Script(Array(repeating: stuck, count: 50)), iterations: 20)
        XCTAssertTrue(first.hitIterationLimit)
        XCTAssertFalse(first.stalled)
        let second = try await run(Script(Array(repeating: stuck, count: 50)), iterations: 20, circles: first.circles)
        XCTAssertTrue(second.stalled)
        XCTAssertEqual(toolOutputs(second).count, CircleWatch.limit + 1 - 20)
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

    private func read(_ file: String) -> ToolCall {
        ToolCall(id: "r", name: "read_file", arguments: #"{"file_path":"\#(file)"}"#)
    }

    func testAFailuresTimingsDontMakeItANewOneButItsArgumentsDo() {
        var watch = CircleWatch()
        let test = ToolCall(id: "1", name: "run_shell_command", arguments: #"{"command":"make test"}"#)
        for run in 0...CircleWatch.limit { watch.note(test, output: "failed in \(run).21s", failed: true) }
        XCTAssertEqual(watch.sameFailureInARow, CircleWatch.limit + 1, "told that it is the same failure")
        XCTAssertFalse(watch.isStuck, "but it may be a wait that is getting somewhere")
        for run in CircleWatch.limit + 1...CircleWatch.movingLimit {
            XCTAssertFalse(watch.isStuck, "\(run)")
            watch.note(test, output: "failed in \(run).21s", failed: true)
        }
        XCTAssertTrue(watch.isStuck, "not for ever, though")
        // The same to the letter is no wait.
        watch.startOver()
        for _ in 0...CircleWatch.limit { watch.note(test, output: "failed in 3.21s", failed: true) }
        XCTAssertTrue(watch.isStuck)
        watch.startOver()
        for line in 0...CircleWatch.limit {
            let edit = ToolCall(id: "2", name: "edit", arguments: #"{"line":\#(line)}"#)
            watch.note(edit, output: "Error: no match", failed: true)
        }
        XCTAssertFalse(watch.isStuck, "another line is another try")
    }

    func testTheSameLookOverAndOverIsACircleUnlessSomethingElseHappens() {
        var watch = CircleWatch()
        for _ in 0..<CircleWatch.limit { watch.note(read("a"), output: "hello", failed: false) }
        XCTAssertEqual(watch.sameResultTimes, CircleWatch.limit)
        XCTAssertFalse(watch.isStuck)
        watch.note(read("a"), output: "hello", failed: false)
        XCTAssertTrue(watch.isStuck)
        // The file changed: that is news, and the count starts again.
        watch.note(read("a"), output: "hello, world", failed: false)
        XCTAssertFalse(watch.isStuck)
        XCTAssertEqual(watch.sameResultTimes, 1)
        for _ in 0..<CircleWatch.limit { watch.note(read("a"), output: "hello, world", failed: false) }
        XCTAssertTrue(watch.isStuck)
        watch.startOver()
        XCTAssertFalse(watch.isStuck)
        XCTAssertEqual(watch.sameResultTimes, 0)

        // Waiting for a file: the same glob after each sleep.
        let sleep = ToolCall(id: "s", name: "run_shell_command", arguments: #"{"command":"sleep 60"}"#)
        let glob = ToolCall(id: "g", name: "glob", arguments: #"{"pattern":"dist/*"}"#)
        for _ in 0..<200 {
            watch.note(sleep, output: "(no output)", failed: false)
            watch.note(glob, output: "No files match.", failed: false)
            XCTAssertEqual(watch.sameResultTimes, 1)
        }
        XCTAssertFalse(watch.isStuck)
    }

    func testReadingManyFilesOnceMoreIsNotACircle() {
        var watch = CircleWatch()
        func readAll() { for file in 0..<35 { watch.note(read("f\(file)"), output: "text \(file)", failed: false) } }
        readAll()
        readAll()
        XCTAssertFalse(watch.isStuck, "35 repeats, but each file only once: what a compaction makes necessary")
        readAll()
        XCTAssertFalse(watch.isStuck)
        readAll()
        XCTAssertTrue(watch.isStuck, "three times each, with nothing new")
    }

    /// Stops short now and then over a run: each one led to more work, so none of them may end it.
    func testARunIsFollowedThroughAsOftenAsItNeeds() async throws {
        var turns: [Script.Turn] = []
        for block in 0..<8 {
            turns += work(3, from: block * 100)
            turns.append(.init(text: "Now let me echo the next batch."))
        }
        turns += work(1, from: 9_000) + [.init(text: "Every batch is done.")]
        let result = try await run(Script(turns), iterations: nil)
        XCTAssertEqual(result.finalText, "Every batch is done.")
        XCTAssertEqual(followUps(result).count, 8, "there is no total: only stops in a row count")
        XCTAssertNil(result.unfinished)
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
        XCTAssertEqual(blankNotes(result), 1)
    }

    func testABlankReplyMidWorkIsAskedAgainWhateverWasSaidEarlier() async throws {
        // It said something once, then worked in silence: that sentence is no answer.
        let opening = "Found it \u{2014} the cache key ignores the locale. Fixing that now."
        var turns: [Script.Turn] = [.init(text: opening, calls: [echo])]
        turns += work(3)
        turns += [.init(text: ""), .init(text: "Fixed and checked.")]
        let result = try await run(Script(turns))
        XCTAssertEqual(result.finalText, "Fixed and checked.")
        XCTAssertEqual(blankNotes(result), 1)
    }

    func testBlankRepliesAreCountedInARowOnly() async throws {
        var turns: [Script.Turn] = []
        for step in 0..<3 {
            turns += work(1, from: step)
            turns.append(.init(text: ""))
        }
        turns.append(.init(text: "Done with all three."))
        let result = try await run(Script(turns))
        XCTAssertEqual(result.finalText, "Done with all three.")
        XCTAssertEqual(blankNotes(result), 3)
    }

    func testAModelThatStaysBlankInTheMiddleOfTheWorkStoppedShort() async throws {
        let blanks: [Script.Turn] = Array(repeating: .init(text: ""), count: FollowThrough.maxInARow + 1)
        // After a step it said nothing about, and after one that announced the next.
        for opening in ["", "Let me echo it."] {
            let result = try await run(Script([.init(text: opening, calls: [echo])] + blanks))
            XCTAssertEqual(blankNotes(result), FollowThrough.maxInARow)
            XCTAssertEqual(result.unfinished, .silent, "the caller can say it stopped short")
            XCTAssertFalse(result.hitIterationLimit)
            XCTAssertEqual(result.messages.last, .assistant("(No reply.)"), "some servers refuse an empty turn, or two user ones")
        }
        // What it wrote beside its last call was the answer.
        let concluded = try await run(Script([.init(text: "The echo works.", calls: [echo])] + blanks))
        XCTAssertEqual(blankNotes(concluded), 0)
        XCTAssertEqual(concluded.lastReplyText, "The echo works.")
        XCTAssertNil(concluded.unfinished)
    }

    func testABlankReplyAfterAGoalsVerdictEndsTheRun() async throws {
        var turns: [Script.Turn] = [.init(text: "All done.\nGOAL_COMPLETE", calls: [echo])]
        turns += work(1)
        turns.append(.init(text: ""))
        let result = try await run(Script(turns))
        XCTAssertEqual(blankNotes(result), 0, "asking again would put another reply over the verdict")
        XCTAssertNil(result.unfinished)
        XCTAssertEqual(GoalProtocol.status(of: result.lastReplyText), .complete)
    }

    func testAReplyCutOffByTheOutputLimitIsContinued() async throws {
        let script = Script([.init(text: "The answer is", finish: "length"), .init(text: " 42.")])
        let result = try await run(script)
        XCTAssertEqual(result.finalText, " 42.")
        XCTAssertEqual(followUps(result).count, 1)
        XCTAssertEqual(result.messages.map(\.role), [.user, .assistant, .user, .assistant])
        XCTAssertNil(result.unfinished)
    }

    func testALongAnswerIsLetThroughInManyParts() async throws {
        let parts = (1...FollowThrough.maxCutOffInARow).map { Script.Turn(text: "Part \($0) of the", finish: "length") }
        let whole = try await run(Script(parts + [.init(text: " whole answer.")]), iterations: nil)
        XCTAssertEqual(whole.finalText, " whole answer.")
        XCTAssertEqual(followUps(whole).count, FollowThrough.maxCutOffInARow)
        XCTAssertNil(whole.unfinished)
        // One that never ends is let go, and the caller is told how it ended.
        let endless = try await run(Script(parts + parts), iterations: nil)
        XCTAssertEqual(followUps(endless).count, FollowThrough.maxCutOffInARow)
        XCTAssertEqual(endless.unfinished, .cutOff)
        XCTAssertFalse(endless.hitIterationLimit)
    }

    func testRepliesCutOffBeforeAWordGetTwoMoreTries() async throws {
        let cutOff: [Script.Turn] = Array(repeating: .init(text: "", finish: "length"), count: 6)
        let script = Script(cutOff)
        let result = try await run(script)
        XCTAssertEqual(script.requests.count, 1 + FollowThrough.maxInARow)
        XCTAssertEqual(result.unfinished, .cutOff)
        // In the middle of the work it is the same, and the model is told about the limit rather than of a blank.
        let working = try await run(Script(work(1) + cutOff))
        XCTAssertEqual(blankNotes(working), 0)
        XCTAssertEqual(working.unfinished, .cutOff)
    }

    // MARK: A background agent that finishes while the last reply is written

    /// True once.
    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var used = false
        func first() -> Bool { lock.withLock { () -> Bool in defer { used = true }; return !used } }
    }

    /// Runs `script` with a background agent whose report comes in just as the model's first reply is complete.
    private func runWithAReport(_ script: Script, iterations: Int?) async throws
        -> (result: RunResult, pool: BackgroundAgents, taken: [String]) {
        let pool = BackgroundAgents()
        let launched = try pool.launch(description: "audit", work: { (true, "Found 3 flaky tests.") }).get()
        let finished = await pool.wait(launched.id, timeout: 5)
        let job = try XCTUnwrap(finished)
        XCTAssertEqual(pool.takeUnreported().map(\.id), [job.id])
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
        let engine = Engine(client: script, registry: ToolRegistry(tools: [EchoTool()]), systemPrompt: "system",
                            config: .init(maxIterations: iterations, toolTimeout: 5, model: "m"), workspace: root,
                            policy: PermissionPolicy(preset: .workspaceWrite, workspaceRoot: root),
                            permissionGate: { _, _, _ in true }, backgroundAgents: pool)
        let progress = RunProgress()
        let once = Once()
        let result = try await engine.run(messages: [], userText: "go", progress: progress) { event in
            if case .assistantMessage = event, once.first() { pool.requeue([job]) }
        }
        return (result, pool, progress.takenReports.map(\.id))
    }

    func testAReportThatComesInWithTheLastReplyKeepsTheRunGoing() async throws {
        let script = Script([.init(text: "The audit is running."), .init(text: "It found 3 flaky tests.")])
        let (result, pool, taken) = try await runWithAReport(script, iterations: nil)
        XCTAssertEqual(result.finalText, "It found 3 flaky tests.")
        XCTAssertEqual(result.messages.map(\.role), [.user, .assistant, .user, .assistant])
        XCTAssertTrue(script.requests.last?.messages.last?.content?.contains("Found 3 flaky tests.") == true)
        XCTAssertEqual(taken, ["bg-1"], "noted, so a run that fails gives it back")
        XCTAssertFalse(pool.hasUnreported)
    }

    func testAnAgentThatFailsEachTimeItIsStartedIsACircle() async throws {
        // It can't run at all (its data may only go to a private server, and there is none), and each start and each
        // report has another number.
        let start = ToolCall(id: "a", name: AgentTool.name,
                             arguments: #"{"description":"audit","prompt":"p","run_in_background":true,"sensitive":true}"#)
        let inFront = ToolCall(id: "f", name: AgentTool.name, arguments: #"{"description":"audit","prompt":"p","sensitive":true}"#)
        func askAfter(_ number: Int) -> ToolCall {
            ToolCall(id: "s", name: AgentStatusTool.name, arguments: #"{"id":"bg-\#(number)","wait_seconds":5}"#)
        }
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
        let ways: [[ToolCall]] = [
            Array(repeating: start, count: 1_000), Array(repeating: inFront, count: 1_000),
            // Waiting for its report, as the tool suggests.
            (1...500).flatMap { [start, askAfter($0)] },
        ]
        for calls in ways {
            let script = Script(calls.map { Script.Turn(calls: [$0]) })
            let engine = Engine(client: script, registry: ToolRegistry(tools: [AgentTool(), AgentStatusTool()]), systemPrompt: "system",
                                config: .init(maxIterations: nil, toolTimeout: 5, model: "m"), workspace: root,
                                policy: PermissionPolicy(preset: .workspaceWrite, workspaceRoot: root),
                                permissionGate: { _, _, _ in true }, backgroundAgents: BackgroundAgents())
            let result = try await engine.run(messages: [], userText: "go") { _ in }
            XCTAssertTrue(result.stalled)
            XCTAssertLessThan(script.requests.count, 1_000)
        }
    }

    func testASubagentWithoutAReportForTheOutputLimitIsNotFinished() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
        let cut = Script.Turn(text: "", finish: "length")
        for (last, ending) in [(cut, "failed: It ran into the output-token limit before it was done."),
                               (Script.Turn(text: "Found one.", finish: "length"), "finished.")] {
            let script = Script([.init(text: "Let me echo it.", calls: [echo])] + Array(repeating: cut, count: 2)
                                + Array(repeating: last, count: 20))
            let context = ToolContext(workspace: root, policy: PermissionPolicy(preset: .workspaceWrite, workspaceRoot: root),
                                      client: script, registry: ToolRegistry(tools: [EchoTool()]), model: "m")
            let result = await AgentTool().execute(args: #"{"description":"scan","prompt":"p"}"#, in: context)
            XCTAssertTrue(result.output.hasPrefix("Subagent 'scan' " + ending), result.output)
            XCTAssertEqual(result.failed, ending != "finished.")
        }
    }

    func testAReportNeverStacksOnABlankReply() async throws {
        let (result, _, _) = try await runWithAReport(Script([.init(text: ""), .init(text: "Noted.")]), iterations: nil)
        XCTAssertEqual(result.messages.map(\.role), [.user, .assistant])
        XCTAssertTrue(result.messages[0].content?.contains("Found 3 flaky tests.") == true)
    }

    func testAReportIsLeftForTheNextRunOnTheLastStep() async throws {
        let script = Script([.init(text: "The audit is running.")])
        let (result, pool, taken) = try await runWithAReport(script, iterations: 1)
        XCTAssertEqual(script.requests.count, 1)
        XCTAssertEqual(result.finalText, "The audit is running.")
        XCTAssertEqual(taken, [])
        XCTAssertTrue(pool.hasUnreported, "taking it would have lost it: no reply was left to read it")
    }

    func testAReportThatComesInWithAGoalsVerdictWaitsInThePool() async throws {
        let verdicts: [(reply: String, status: GoalProtocol.Status)] = [
            ("All done.\nGOAL_COMPLETE", .complete), ("GOAL_BLOCKED: the password", .blocked("the password")),
        ]
        for verdict in verdicts {
            let script = Script([.init(text: verdict.reply), .init(text: "Noted the 3 flaky tests.")])
            let (result, pool, taken) = try await runWithAReport(script, iterations: nil)
            XCTAssertEqual(script.requests.count, 1)
            XCTAssertEqual(GoalProtocol.status(of: result.lastReplyText), verdict.status, "no other reply took its place")
            XCTAssertEqual(taken, [])
            XCTAssertEqual(pool.waitingToReport.map(\.id), ["bg-1"], "for whatever comes after the goal")
        }
    }

    // MARK: Cut off, and calls that couldn't be read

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
