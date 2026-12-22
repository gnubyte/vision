import XCTest
@testable import VisionHarnessCore

/// The engine's part in keeping a plan up to date: a reminder when the work has got ahead of it, and one question when
/// a run is about to end with steps open. Neither may get in the way of the reply.
final class PlanUpkeepTests: XCTestCase {
    /// Replies in order, "done" once the script runs out.
    private final class Script: LLMClient, @unchecked Sendable {
        struct Turn {
            var text = ""
            var calls: [ToolCall] = []
            var error: LLMError?
        }
        private let lock = NSLock()
        private var turns: [Turn]
        private var sent: [LLMRequest] = []
        var requests: [LLMRequest] { lock.withLock { sent } }
        init(_ turns: [Turn]) { self.turns = turns }

        func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMStreamEvent, Error> {
            let turn: Turn = lock.withLock {
                sent.append(request)
                return turns.isEmpty ? Turn(text: "done") : turns.removeFirst()
            }
            return AsyncThrowingStream { continuation in
                if let error = turn.error { return continuation.finish(throwing: error) }
                if !turn.text.isEmpty { continuation.yield(.text(turn.text)) }
                continuation.yield(.done(calls: turn.calls, finish: "stop", usage: nil))
                continuation.finish()
            }
        }
        func listModels() async throws -> [String] { ["m"] }
    }

    /// Only looks at something: `ls`, `git log`.
    private struct LookTool: ToolExecutor {
        static let name = "look"
        static let spec = ToolSpec(name: name, description: "looks", parameters: #"{"type":"object","properties":{}}"#)
        func execute(args: JSONString, in context: ToolContext) async -> ToolResult { ToolResult(output: "main.swift") }
    }

    /// What the chat was shown of a run.
    private final class Shown: @unchecked Sendable {
        private let lock = NSLock()
        private var _streamed = ""
        private var _replies: [String] = []
        private var _tools: [String] = []
        private var _outputs: [String] = []
        private var _plans: [[TodoItem]] = []
        var streamed: String { lock.withLock { _streamed } }
        var replies: [String] { lock.withLock { _replies } }
        var tools: [String] { lock.withLock { _tools } }
        var outputs: [String] { lock.withLock { _outputs } }
        var plans: [[TodoItem]] { lock.withLock { _plans } }

        func note(_ event: EngineEvent) {
            lock.withLock {
                switch event {
                case .textDelta(let text): _streamed += text
                case .assistantMessage(_, let text, _): if !text.isEmpty { _replies.append(text) }
                case .toolStarted(_, let name, _): _tools.append(name)
                case .toolFinished(_, _, _, _, let output): _outputs.append(output)
                case .todos(let items): _plans.append(items)
                default: break
                }
            }
        }
    }

    private struct Ran {
        var result: RunResult
        var shown: Shown
        /// What the model was asked before the run ended.
        var asked: [String]
        var requests: Int
    }

    private func run(_ turns: [Script.Turn], plan: [TodoItem] = [], carriesOn: Bool = false, mayCarryOn: Bool = false,
                     iterations: Int? = 60, depth: Int = 0, pool: BackgroundAgents? = nil) async throws -> Ran {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
        var config = EngineConfig(maxIterations: iterations, toolTimeout: 5, model: "m")
        config.depth = depth
        let script = Script(turns)
        let engine = Engine(client: script, registry: ToolRegistry(tools: [EchoTool(), LookTool(), TodoWriteTool()]),
                            systemPrompt: "system", config: config, workspace: root,
                            policy: PermissionPolicy(preset: .workspaceWrite, workspaceRoot: root),
                            permissionGate: { _, _, _ in true }, backgroundAgents: pool)
        let shown = Shown()
        let result = try await engine.run(messages: [], userText: "go", plan: plan, carriesOnPlan: carriesOn,
                                          mayCarryOnPlan: mayCarryOn) { event in
            shown.note(event)
        }
        let asked = script.requests.compactMap { request -> String? in
            guard let last = request.messages.last, last.imageSource == ClosingAsk.source else { return nil }
            return last.content
        }
        return Ran(result: result, shown: shown, asked: asked, requests: script.requests.count)
    }

    private func todo(_ arguments: String, saying text: String = "") -> Script.Turn {
        Script.Turn(text: text, calls: [ToolCall(id: "t\(arguments.count)", name: TodoWriteTool.name, arguments: arguments)])
    }

    private func say(_ text: String) -> Script.Turn { Script.Turn(text: text) }

    private func step(_ number: Int, saying text: String = "") -> Script.Turn {
        Script.Turn(text: text, calls: [ToolCall(id: "w\(number)", name: "echo", arguments: "{\"text\":\"step \(number)\"}")])
    }

    private var look: Script.Turn {
        Script.Turn(calls: [ToolCall(id: "look", name: LookTool.name, arguments: "{}")])
    }

    /// `count` steps that each do something new.
    private func work(_ count: Int, from start: Int = 0) -> [Script.Turn] {
        (start..<start + count).map { step($0) }
    }

    /// A run that writes its plan, does one thing, and goes on with `rest`.
    private func begun(_ rest: Script.Turn...) -> [Script.Turn] {
        [todo(Self.twoSteps), step(0)] + rest
    }

    private static let twoSteps = #"{"todos":[{"content":"Build the page","status":"in_progress"},{"content":"Test it","status":"pending"}]}"#
    private static let answer = "The page is built and its tests pass."

    private func items(_ first: TodoItem.Status, _ second: TodoItem.Status) -> [TodoItem] {
        [TodoItem(id: "1", content: "Build the page", status: first), TodoItem(id: "2", content: "Test it", status: second)]
    }

    private func toolOutputs(_ ran: Ran) -> [String] {
        ran.result.messages.filter { $0.role == .tool }.compactMap(\.content)
    }

    // MARK: Asked once, at the end

    func testARunThatEndsWithStepsOpenIsAskedToSettleThemAndItsReplyStaysTheLastWord() async throws {
        let ran = try await run(begun(say(Self.answer), todo(#"{"done":[1,2]}"#, saying: "Ticking them off.")))
        XCTAssertEqual(ran.asked.count, 1)
        let question = try XCTUnwrap(ran.asked.first)
        XCTAssertTrue(question.contains("1. Build the page; 2. Test it"), question)
        XCTAssertTrue(question.contains("{\"done\":[1,2]}"), question)
        XCTAssertEqual(ran.requests, 4, "once every step is settled the run ends, without another reply")

        XCTAssertEqual(ran.result.finalText, Self.answer)
        XCTAssertEqual(ran.result.lastReplyText, Self.answer)
        XCTAssertEqual(ran.result.messages.last, .assistant(Self.answer), "the next turn finds the reply last")
        XCTAssertFalse(ran.result.messages.contains { $0.imageSource == ClosingAsk.source }, "and the question is gone")
        XCTAssertEqual(ran.result.messages.filter { $0.content == Self.answer }.count, 1)

        XCTAssertEqual(ran.shown.replies, [Self.answer], "the settling isn't shown")
        XCTAssertEqual(ran.shown.streamed, Self.answer)
        XCTAssertEqual(ran.shown.tools, ["todo_write", "echo"])
        XCTAssertEqual(ran.shown.plans.last?.map(\.status), [.completed, .completed], "but the plan's ticks are")
    }

    func testAnswersToTheQuestionDoNotReplaceTheReply() async throws {
        // It says the same again: nothing new to show.
        let repeated = try await run(begun(say(Self.answer), say(Self.answer)))
        XCTAssertEqual(repeated.shown.replies, [Self.answer])
        XCTAssertEqual(repeated.result.messages.filter { $0.content == Self.answer }.count, 1)
        // It says why a step stays open: worth showing, under the reply that still counts.
        let why = "Step 2 stays open: the browser is missing on this Mac."
        let explained = try await run(begun(say(Self.answer), say(why)))
        XCTAssertEqual(explained.asked.count, 1)
        XCTAssertEqual(explained.shown.replies, [Self.answer, why])
        XCTAssertEqual(explained.result.lastReplyText, Self.answer)
        XCTAssertEqual(explained.result.messages.last, .assistant(why))
        XCTAssertEqual(explained.shown.plans.last?.map(\.status), [.inProgress, .pending], "nobody ticks for the agent")
    }

    func testAGoalsVerdictSurvivesTheQuestion() async throws {
        let verdict = Self.answer + "\n" + GoalProtocol.completeMarker
        for last in [todo(#"{"done":[1,2]}"#), say("The plan is up to date.")] {
            let ran = try await run(begun(say(verdict), last))
            XCTAssertEqual(ran.asked.count, 1)
            XCTAssertEqual(GoalProtocol.status(of: ran.result.lastReplyText), .complete)
        }
        // Also over more work, unless that ends in a verdict of its own.
        let kept = try await run(begun(say(verdict), step(5), say("Checked it once more.")))
        XCTAssertEqual(GoalProtocol.status(of: kept.result.lastReplyText), .complete)
        let blocked = GoalProtocol.blockedMarker + ": the API key"
        let changed = try await run(begun(say(verdict), step(5), say(blocked)))
        XCTAssertEqual(GoalProtocol.status(of: changed.result.lastReplyText), .blocked("the API key"))
    }

    func testWorkThatWasStillToDoIsShownAndAnswersAnew() async throws {
        let ran = try await run(begun(say(Self.answer), step(7, saying: "The test was still missing."),
                                      say("Now the test is in as well.")))
        XCTAssertEqual(ran.asked.count, 1, "asked once, though the plan is still open")
        XCTAssertEqual(ran.shown.replies, [Self.answer, "The test was still missing.", "Now the test is in as well."])
        XCTAssertEqual(ran.shown.streamed, ran.shown.replies.joined(), "what was held back is shown, once")
        XCTAssertEqual(ran.shown.tools, ["todo_write", "echo", "echo"])
        XCTAssertEqual(ran.result.finalText, "Now the test is in as well.")
        XCTAssertNil(ran.result.unfinished)
    }

    func testTheSettlingIsBounded() async throws {
        let stubborn = Array(repeating: todo(#"{"current":2}"#), count: 20)
        let ran = try await run(begun(say(Self.answer)) + stubborn)
        XCTAssertEqual(ran.requests, 3 + ClosingAsk.maxReplies)
        XCTAssertEqual(ran.result.finalText, Self.answer)
        XCTAssertEqual(ran.result.messages.last, .assistant(Self.answer))
        XCTAssertEqual(ran.shown.tools, ["todo_write", "echo"])
    }

    func testAServerThatFailsMeanwhileDoesNotCostTheReply() async throws {
        let ran = try await run(begun(say(Self.answer), Script.Turn(error: LLMError.http(503, "loading"))))
        XCTAssertEqual(ran.requests, 4, "not tried again")
        XCTAssertEqual(ran.result.finalText, Self.answer)
        XCTAssertEqual(ran.result.messages.last, .assistant(Self.answer))
        XCTAssertFalse(ran.result.messages.contains { $0.imageSource == ClosingAsk.source })
    }

    // MARK: Not asked

    func testNobodyIsAskedWhenTheUserHasTheNextWord() async throws {
        let replies = ["The page is built. Which colour should the header be?",
                       "I need your API key before I can go on.",
                       GoalProtocol.blockedMarker + ": the API key"]
        for reply in replies {
            let ran = try await run(begun(say(reply)))
            XCTAssertEqual(ran.asked, [], reply)
            XCTAssertEqual(ran.result.finalText, reply)
        }
    }

    func testNobodyIsAskedAboutAPlanTheRunDidNoWorkFor() async throws {
        let written = try await run([todo(Self.twoSteps), say("That is how I would go about it.")])
        XCTAssertEqual(written.asked, [], "a plan was all that was asked for")
        // One from an earlier request is none of this run's business, and goes on being there.
        let old = try await run(work(8) + [say("Renamed.")], plan: items(.inProgress, .pending))
        XCTAssertEqual(old.asked, [])
        XCTAssertFalse(toolOutputs(old).contains { $0.contains("Automatic note") })
        // The same list, carried on with, is.
        let carried = try await run([step(0), say(Self.answer)], plan: items(.inProgress, .pending), carriesOn: true)
        XCTAssertEqual(carried.asked.count, 1)
        // Nothing is open: nothing to ask.
        let done = try await run(begun(todo(#"{"done":[1,2]}"#), say(Self.answer)))
        XCTAssertEqual(done.asked, [])
    }

    /// "How would you go about it?" is answered with a plan, for which it may well have looked around.
    func testLookingAroundForAPlanIsNoWorkOnIt() async throws {
        let plan = #"{"todos":[{"content":"Build the page","status":"pending"},{"content":"Test it","status":"pending"}]}"#
        let ran = try await run([todo(plan), look, say("That is how I would go about it.")])
        XCTAssertEqual(ran.asked, [])
        let built = try await run([todo(plan), look, step(0), say(Self.answer), todo(#"{"done":[1,2]}"#)])
        XCTAssertEqual(built.asked.count, 1, "it built it")
    }

    // MARK: A plan that may be meant

    /// "Looks good, build it" after a turn that only wrote a plan, to a model that never thinks of the plan again.
    func testAPlanThatMayBeMeantIsAskedAboutWithoutInsisting() async throws {
        let waiting = items(.pending, .pending)
        let built = try await run([step(0), say(Self.answer), todo(#"{"done":[1,2]}"#)], plan: waiting, mayCarryOn: true)
        XCTAssertEqual(built.asked.count, 1)
        let question = try XCTUnwrap(built.asked.first)
        XCTAssertTrue(question.contains("The plan the user sees still has open steps: 1. Build the page; 2. Test it."), question)
        XCTAssertTrue(question.contains("If it was something else, leave the plan as it is and reply only: OK."), question)
        XCTAssertEqual(built.shown.plans.last?.map(\.status), [.completed, .completed])
        XCTAssertEqual(built.result.finalText, Self.answer)
        // It was something else: the user sees nothing of the question.
        let other = try await run([step(0), say("The typo is gone."), say("OK.")], plan: waiting, mayCarryOn: true)
        XCTAssertEqual(other.asked.count, 1)
        XCTAssertEqual(other.shown.replies, ["The typo is gone."])
        XCTAssertEqual(other.result.lastReplyText, "The typo is gone.")
        XCTAssertEqual(other.result.messages.last, .assistant("The typo is gone."))
        XCTAssertTrue(other.shown.plans.isEmpty, "and the plan is left alone")
    }

    func testAQuestionBesideAPlanThatWaitsIsOnlyAnswered() async throws {
        let waiting = items(.pending, .pending)
        for turns in [[say("That error means the port is taken.")], [look, look, say("That error means the port is taken.")]] {
            let ran = try await run(turns, plan: waiting, mayCarryOn: true)
            XCTAssertEqual(ran.asked, [])
        }
        // Once it ticks a step, the plan is its own.
        let taken = try await run([todo(#"{"current":1}"#), step(0), say(Self.answer), todo(#"{"done":[1,2]}"#)],
                                  plan: waiting, mayCarryOn: true)
        XCTAssertTrue(try XCTUnwrap(taken.asked.first).contains("Your plan still has open steps"))
    }

    func testASubagentIsNotAskedNorReminded() async throws {
        let ran = try await run([todo(Self.twoSteps)] + work(8) + [say(Self.answer)], depth: 1)
        XCTAssertEqual(ran.asked, [])
        XCTAssertFalse(toolOutputs(ran).contains { $0.contains("Automatic note") })
    }

    func testARunAtItsStepLimitIsNotAsked() async throws {
        let ran = try await run(begun(say(Self.answer)), iterations: 3)
        XCTAssertEqual(ran.asked, [])
        XCTAssertEqual(ran.result.finalText, Self.answer)
    }

    func testBackgroundAgentsThatStillWorkKeepThePlanOpen() async throws {
        let pool = BackgroundAgents()
        guard case .success(let job) = pool.launch(description: "tests", work: {
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            return (true, "late")
        }) else { return XCTFail("could not launch") }
        defer { _ = pool.stop(job.id) }
        let ran = try await run(begun(say("The page is built; the tests are still running.")), pool: pool)
        XCTAssertEqual(ran.asked, [], "the chat goes on when they report")
    }

    // MARK: Reminded on the way

    func testWorkThatGetsAheadOfThePlanIsRemindedUnderAToolsResult() async throws {
        let turns = [todo(Self.twoSteps)] + work(20)
        let ran = try await run(turns + [say(Self.answer), todo(#"{"done":[1,2]}"#)])
        let outputs = toolOutputs(ran)
        let reminded = outputs.indices.filter { outputs[$0].contains("[Automatic note on your plan:") }
        // (The first result is the plan's.) After six steps, then after twelve more.
        XCTAssertEqual(reminded, [6, 18])
        let note = outputs[6]
        XCTAssertTrue(note.hasPrefix("echoed: step 5\n\n["), note)
        XCTAssertTrue(note.contains("step 1 of 2 is still marked as in progress: Build the page"), note)
        XCTAssertTrue(note.contains("todo_write {\"done\":[1],\"current\":2}"), note)
        XCTAssertFalse(ran.shown.outputs.contains { $0.contains("Automatic note") }, "it is for the model, not for the card")
    }

    func testATickStartsTheCountAgain() async throws {
        var turns: [Script.Turn] = [todo(Self.twoSteps)] + work(5)
        turns.append(todo(#"{"done":[1],"current":2}"#))
        turns += work(5, from: 50)
        turns += [todo(#"{"done":[2]}"#), say(Self.answer)]
        let ran = try await run(turns)
        XCTAssertFalse(toolOutputs(ran).contains { $0.contains("Automatic note") })
        XCTAssertEqual(ran.asked, [])
    }

    func testAKeeperKnowsWhoseThePlanIs() {
        var keeper = PlanKeeper(plan: items(.inProgress, .pending))
        XCTAssertFalse(keeper.isOurs)
        XCTAssertFalse(keeper.hasOpenSteps)
        keeper.note(TodoWriteTool.name, todos: items(.completed, .inProgress))
        XCTAssertTrue(keeper.isOurs, "it was taken up again")
        XCTAssertTrue(keeper.hasOpenSteps)
        XCTAssertFalse(keeper.hasBegun, "one look at the list is no work")
        keeper.note("read_file", todos: nil)
        XCTAssertTrue(keeper.hasBegun, "a step is started, and it looked around for it")
        keeper.note(TodoWriteTool.name, todos: [])
        XCTAssertFalse(keeper.isOurs, "cleared")
        // Every step still to do: reading around for a plan is not working on it, changing something is.
        var fresh = PlanKeeper()
        fresh.note(TodoWriteTool.name, todos: items(.pending, .pending))
        fresh.note("read_file", todos: nil)
        XCTAssertFalse(fresh.hasBegun)
        fresh.note("run_shell_command", todos: nil)
        XCTAssertFalse(fresh.hasBegun, "`git log` is a command as well")
        fresh.note("edit", todos: nil, changedFiles: true)
        XCTAssertTrue(fresh.hasBegun)
    }

    func testAKeeperTakesAGuessForWhatItIs() {
        var keeper = PlanKeeper(plan: items(.pending, .pending), maybeCarriedOn: true)
        XCTAssertTrue(keeper.isAGuess)
        // Reminded only once files changed, and then without insisting.
        for _ in 0..<20 {
            keeper.note("read_file", todos: nil)
            XCTAssertNil(keeper.stepEnded())
        }
        XCTAssertFalse(keeper.hasBegun)
        keeper.note("edit", todos: nil, changedFiles: true)
        XCTAssertTrue(keeper.hasBegun)
        XCTAssertTrue(keeper.stepEnded()?.contains("If this is about something else, leave it as it is.") == true)
        keeper.note(TodoWriteTool.name, todos: items(.completed, .inProgress))
        XCTAssertFalse(keeper.isAGuess, "now it has said so")
        // Carried on with for certain, it never was one.
        XCTAssertFalse(PlanKeeper(plan: items(.pending, .pending), carriedOn: true, maybeCarriedOn: true).isAGuess)
        XCTAssertFalse(PlanKeeper(maybeCarriedOn: true).isOurs, "there is no plan")
    }

    func testWaitingIsNoWork() {
        var keeper = PlanKeeper(plan: items(.inProgress, .pending), carriedOn: true)
        for _ in 0..<50 {
            keeper.note(AgentStatusTool.name, todos: nil)
            XCTAssertNil(keeper.stepEnded())
        }
    }

    // MARK: The question itself

    func testEveryReasonGoesInOneMessage() {
        let one = ClosingAsk.message(for: [.openPlan(items(.completed, .pending))])
        XCTAssertTrue(one.hasPrefix("[Automatic message, not from the user: before this ends: Your plan still has open steps: 2. Test it."), one)
        XCTAssertTrue(one.contains("{\"done\":[2]}"), one)
        let two = ClosingAsk.message(for: [.openPlan(items(.completed, .pending)), .openPlan(items(.pending, .pending))])
        XCTAssertTrue(two.contains("\n1. Your plan"), two)
        XCTAssertTrue(two.contains("\n2. Your plan"), two)
        XCTAssertEqual(two.components(separatedBy: "Automatic message").count, 2, "in one message")
    }

    func testWhoHasTheNextWord() {
        for reply in ["The page works. Which colour do you want for the header?",
                      "Two ways to go on. Which one?\n1. A new column\n2. A new table",
                      "Let me know which of the two you prefer.", "I need your approval for the migration.",
                      "**Should I also change the tests?**"] {
            XCTAssertTrue(FollowThrough.handsTurnBack(reply), reply)
        }
        for reply in [Self.answer, "All done. Let me know if you'd like any changes!", "Done. Is there anything else?",
                      "The check looks like this:\n```\nready?\n```", "It asks `are you sure?` before it deletes.",
                      "All done.\nGOAL_COMPLETE", ""] {
            XCTAssertFalse(FollowThrough.handsTurnBack(reply), reply)
        }
    }

    func testGoingOnIsNoNewRequest() {
        for text in ["continue", "Yes please.", "go ahead!"] { XCTAssertTrue(Compaction.isGoAhead(text), text) }
        for text in ["continue with the header instead", "Add a dark mode"] { XCTAssertFalse(Compaction.isGoAhead(text), text) }
    }
}
