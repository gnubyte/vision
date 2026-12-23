import XCTest
@testable import VisionHarnessCore

/// A run that changed something to see and is asked, once, to show it before it ends. The picture may not cost the user
/// anything: no question, no lost reply or verdict, no run that never ends.
final class ShowWorkTests: XCTestCase {
    /// Replies in order, the last one again once the script runs out.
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
                return turns.count > 1 ? turns.removeFirst() : turns.first ?? Turn(text: "done")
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

    /// A tool by any name, which only says that it ran.
    private struct NamedTool: ToolExecutor {
        static let name = "named"
        static let spec = ToolSpec(name: name, description: "a tool", parameters: #"{"type":"object","properties":{}}"#)
        let called: String
        /// Something that happens while it runs.
        var meanwhile: (@Sendable () async -> Void)?
        var name: String { called }
        var spec: ToolSpec { ToolSpec(name: called, description: "a tool", parameters: Self.spec.parameters) }
        func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
            await meanwhile?()
            return ToolResult(output: "\(called) ran with \(args.raw)")
        }
    }

    /// A subagent, as far as its questions go: it wants to look at the screen, and to run a command.
    private struct AskingAgent: ToolExecutor {
        static let name = AgentTool.name
        static let spec = ToolSpec(name: name, description: "a subagent", parameters: #"{"type":"object","properties":{}}"#)
        var name: String { Self.name }
        var spec: ToolSpec { Self.spec }
        func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
            let looks = await context.requestPermission("s1", "screenshot", "look at Safari")
            let runs = await context.requestPermission("s2", "run_shell_command", "git push")
            return ToolResult(output: "looks: \(looks), runs: \(runs)")
        }
    }

    /// The user's Stop, pressed while a tool runs.
    private final class Stop: @unchecked Sendable {
        private let lock = NSLock()
        private var run: Task<RunResult, Error>?
        private var isPressed = false

        func take(_ task: Task<RunResult, Error>) {
            let late = lock.withLock { () -> Bool in
                run = task
                return isPressed
            }
            if late { task.cancel() }
        }

        func press() {
            let task = lock.withLock { () -> Task<RunResult, Error>? in
                isPressed = true
                return run
            }
            task?.cancel()
        }
    }

    /// What was shown, what was asked of the user, and how often the app was asked what is owed.
    private final class Notes: @unchecked Sendable {
        private let lock = NSLock()
        private var _streamed = ""
        private var _replies: [String] = []
        private var _tools: [String] = []
        private var _outputs: [String] = []
        private var _questions: [String] = []
        private var _checks = 0
        var streamed: String { lock.withLock { _streamed } }
        var replies: [String] { lock.withLock { _replies } }
        var tools: [String] { lock.withLock { _tools } }
        var outputs: [String] { lock.withLock { _outputs } }
        var questions: [String] { lock.withLock { _questions } }
        var checks: Int { lock.withLock { _checks } }

        func note(_ event: EngineEvent) {
            lock.withLock {
                switch event {
                case .textDelta(let text): _streamed += text
                case .assistantMessage(_, let text, _): if !text.isEmpty { _replies.append(text) }
                case .toolStarted(_, let name, _): _tools.append(name)
                case .toolFinished(_, _, _, _, let output): _outputs.append(output)
                default: break
                }
            }
        }
        func question(_ detail: String) { lock.withLock { _questions.append(detail) } }
        func check() { lock.withLock { _checks += 1 } }
    }

    private struct Ran {
        var result: RunResult
        var notes: Notes
        /// What the model was asked before the run ended.
        var asked: [String]
        var requests: Int
    }

    private static let page = ShowWork(what: "index.html", means: .init(screen: false, browser: true, device: false))
    private static let answer = "The page is built and its tests pass."
    private static let shows = "The start page with its blue header and three cards."

    /// `agrees`: the user's answer to a question. `meanwhile` happens while `browser_navigate` runs.
    private func run(_ turns: [Script.Turn], owes work: ShowWork? = ShowWorkTests.page, preset: PermissionPreset = .workspaceWrite,
                     iterations: Int? = 60, depth: Int = 0, sees: Bool = true, agrees: Bool = true, inbox: SteeringInbox? = nil,
                     stop: Stop? = nil, meanwhile: (@Sendable () async -> Void)? = nil) async throws -> Ran {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
        var config = EngineConfig(maxIterations: iterations, toolTimeout: 5, model: "m", visionEnabled: sees)
        config.depth = depth
        let script = Script(turns)
        let notes = Notes()
        let plain = ["browser_screenshot", "screenshot", "run_shell_command"].map { NamedTool(called: $0) }
        let tools: [any ToolExecutor] = plain + [NamedTool(called: "browser_navigate", meanwhile: meanwhile)]
        let engine = Engine(client: script, registry: ToolRegistry(tools: tools + [EchoTool(), TodoWriteTool(), AskingAgent()]),
                            systemPrompt: "system", config: config, workspace: root,
                            policy: PermissionPolicy(preset: preset, workspaceRoot: root),
                            permissionGate: { _, _, detail in
                                notes.question(detail)
                                return agrees
                            }, steering: inbox)
        let check = ShowWork.Check {
            notes.check()
            return work
        }
        let going = Task {
            try await engine.run(messages: [], userText: "go", toShow: check) { event in notes.note(event) }
        }
        stop?.take(going)
        let result = try await going.value
        let asked = script.requests.compactMap { request -> String? in
            guard let last = request.messages.last, last.imageSource == ClosingAsk.source else { return nil }
            return last.content
        }
        return Ran(result: result, notes: notes, asked: asked, requests: script.requests.count)
    }

    private func say(_ text: String) -> Script.Turn { Script.Turn(text: text) }

    private func call(_ tool: String, _ arguments: String = "{}", saying text: String = "") -> Script.Turn {
        Script.Turn(text: text, calls: [ToolCall(id: "\(tool)-\(arguments.count)", name: tool, arguments: arguments)])
    }

    // MARK: Asked once, before it ends

    func testARunIsAskedOnceAndItsReplyStaysTheLastWord() async throws {
        let ran = try await run([call("echo"), say(Self.answer), call("browser_navigate", #"{"url":"http://localhost"}"#),
                                 call("browser_screenshot"), say(Self.shows)])
        XCTAssertEqual(ran.asked.count, 1)
        XCTAssertEqual(ran.notes.checks, 1)
        let question = try XCTUnwrap(ran.asked.first)
        XCTAssertTrue(question.contains("You changed index.html, and the user hasn't seen how it looks now."), question)
        XCTAssertTrue(question.contains("`browser_screenshot`"), question)
        XCTAssertFalse(question.contains("`screenshot`"), "only what the chat may use: \(question)")

        XCTAssertEqual(ran.notes.tools, ["echo", "browser_navigate", "browser_screenshot"], "what it does is seen")
        XCTAssertEqual(ran.notes.replies, [Self.answer, Self.shows])
        XCTAssertEqual(ran.notes.streamed, Self.answer + Self.shows)
        XCTAssertEqual(ran.result.finalText, Self.answer, "a picture's caption doesn't take the reply's place")
        XCTAssertEqual(ran.result.lastReplyText, Self.answer)
    }

    func testAReplyThatOnlySaysTheSameAgainIsNotShownTwice() async throws {
        let ran = try await run([say(Self.answer), call("browser_screenshot", saying: Self.answer), say(Self.answer)])
        XCTAssertEqual(ran.notes.replies, [Self.answer])
        XCTAssertEqual(ran.notes.streamed, Self.answer)
        XCTAssertEqual(ran.result.messages.last, .assistant(Self.answer), "the next turn finds the reply last")
        XCTAssertFalse(ran.result.messages.contains { $0.imageSource == ClosingAsk.source })
    }

    func testAGoalsVerdictSurvivesThePicture() async throws {
        let verdict = Self.answer + "\n" + GoalProtocol.completeMarker
        for last in [say(Self.shows), say(verdict), say("I have no way to open it here.")] {
            let ran = try await run([say(verdict), call("browser_screenshot"), last])
            XCTAssertEqual(ran.asked.count, 1)
            XCTAssertEqual(GoalProtocol.status(of: ran.result.lastReplyText), .complete)
        }
    }

    /// A picture that couldn't be taken says nothing about the goal, whatever the model makes of it.
    func testAPictureThatFailsBlocksNoGoal() async throws {
        let blocked = GoalProtocol.blockedMarker + ": I can't open a browser here."
        for before in [Self.answer + "\n" + GoalProtocol.completeMarker, Self.answer] {
            let ran = try await run([say(before), call("browser_navigate"), say(blocked)])
            let question = try XCTUnwrap(ran.asked.first)
            XCTAssertTrue(question.contains("neither unfinished nor blocked because of it"), question)
            XCTAssertEqual(ran.result.lastReplyText, before)
        }
        // With a plan open beside it, the one it says is blocked may well be a step.
        let plan = [TodoItem(id: "1", content: "Upload it", status: .pending)]
        let ask = ClosingAsk(reasons: [.openPlan(plan), .showWork(Self.page)], reply: .assistant(Self.answer),
                             finalText: Self.answer, lastReplyText: Self.answer)
        XCTAssertEqual(ask.ending(finalText: blocked, lastReplyText: blocked, stepsOpen: true).lastReplyText, blocked)
        XCTAssertEqual(ask.ending(finalText: blocked, lastReplyText: blocked, stepsOpen: false).lastReplyText, Self.answer)
    }

    /// The user writes while the picture is being taken. What they get is the answer to that, also after a verdict.
    func testTheUsersWordsMeanwhileGetTheLastReply() async throws {
        let verdict = Self.answer + "\n" + GoalProtocol.completeMarker
        let inbox = SteeringInbox()
        let ran = try await run([say(verdict), call("browser_navigate"), say("The header is red now.")], inbox: inbox) {
            inbox.post("Make the header red instead.")
        }
        XCTAssertEqual(ran.asked.count, 1, "asked once in a run")
        XCTAssertEqual(ran.notes.replies, [verdict, "The header is red now."])
        XCTAssertEqual(ran.result.finalText, "The header is red now.")
        XCTAssertEqual(ran.result.lastReplyText, "The header is red now.", "the goal isn't done: they want something else")
    }

    func testNothingIsAskedWhenNothingIsOwedOrSomebodyElseHasTheNextWord() async throws {
        let nothing = try await run([say(Self.answer)], owes: nil)
        XCTAssertEqual(nothing.asked, [])
        XCTAssertEqual(nothing.notes.checks, 1)
        let question = try await run([say("The page is built. Which colour do you want for the header?")])
        XCTAssertEqual(question.asked, [])
        let blocked = try await run([say(GoalProtocol.blockedMarker + ": the API key")])
        XCTAssertEqual(blocked.asked, [])
        let subagent = try await run([say(Self.answer)], depth: 1)
        XCTAssertEqual(subagent.asked, [], "nobody sees a subagent's pictures")
        let capped = try await run([say(Self.answer)], iterations: 1)
        XCTAssertEqual(capped.asked, [], "there is no step left to answer in")
        for ran in [question, blocked, subagent, capped] { XCTAssertEqual(ran.notes.checks, 0) }
    }

    // MARK: No question to the user

    func testWhatNeedsAYesIsRefusedWithoutOne() async throws {
        let ran = try await run([say(Self.answer), call("screenshot", #"{"window":"Safari"}"#), say("I can't show it here.")])
        XCTAssertEqual(ran.notes.questions, [], "nobody asked for the picture")
        XCTAssertEqual(ran.result.deniedCount, 0, "and so nobody turned anything down")
        XCTAssertTrue(ran.notes.outputs.last?.hasPrefix("Not done:") == true, ran.notes.outputs.last ?? "")
        // Before that, the same tool asks as ever.
        let before = try await run([call("screenshot", #"{"window":"Safari"}"#), say(Self.answer)], owes: nil)
        XCTAssertEqual(before.notes.questions.count, 1)
        // And in full access nothing is a question.
        let free = try await run([say(Self.answer), call("screenshot", #"{"window":"Safari"}"#), say(Self.shows)], preset: .fullAccess)
        XCTAssertTrue(free.notes.outputs.last?.hasPrefix("screenshot ran") == true, free.notes.outputs.last ?? "")
    }

    /// Handing the picture to a subagent is no way around that. What else a subagent needs, it may ask for.
    func testASubagentDoesNotAskForThePictureEither() async throws {
        let ran = try await run([say(Self.answer), call(AgentTool.name), say(Self.shows)])
        XCTAssertEqual(ran.asked.count, 1)
        XCTAssertEqual(ran.notes.questions, ["git push"])
        XCTAssertEqual(ran.notes.outputs.last, "looks: false, runs: true")
        // Before the run was asked for a picture, it asks as ever.
        let before = try await run([call(AgentTool.name), say(Self.answer)], owes: nil)
        XCTAssertEqual(before.notes.questions, ["look at Safari", "git push"])
    }

    func testWorkItGoesBackToMayAskButNotForLookingAtIt() {
        var ask = ClosingAsk(reasons: [.showWork(Self.page)], reply: .assistant(Self.answer), finalText: Self.answer,
                             lastReplyText: Self.answer)
        XCTAssertFalse(ask.mayAsk(for: "run_shell_command"))
        ask.called(["browser_navigate"])
        XCTAssertTrue(ask.showing)
        ask.called(["edit"])
        XCTAssertFalse(ask.showing, "it went back to work")
        XCTAssertTrue(ask.mayAsk(for: "run_shell_command"))
        XCTAssertFalse(ask.mayAsk(for: "screenshot"))
        // The user wrote meanwhile: what it does next may be for that.
        ask.interrupted(byUser: true)
        XCTAssertTrue(ask.mayAsk(for: "screenshot"))
    }

    /// A command may be for the plan or for the picture. Until something else is done, what holds for a picture holds.
    func testACommandAndATickAreNotWorkOfTheirOwn() {
        let plan = [TodoItem(id: "1", content: "Test it", status: .inProgress)]
        var ask = ClosingAsk(reasons: [.openPlan(plan), .showWork(Self.page)], reply: .assistant(Self.answer), finalText: Self.answer,
                             lastReplyText: Self.answer)
        ask.called(["run_shell_command"])
        ask.called([TodoWriteTool.name])
        XCTAssertTrue(ask.showing)
        XCTAssertFalse(ask.mayAsk(for: "run_shell_command"), "nobody is asked for a picture")
        XCTAssertTrue(ask.notAsked(saidNo: false).contains("leave that step open"))
        // About its plan alone, a command is the step that was left.
        var settle = ClosingAsk(reasons: [.openPlan(plan)], reply: .assistant(Self.answer), finalText: Self.answer,
                                lastReplyText: Self.answer)
        settle.called(["run_shell_command"])
        XCTAssertTrue(settle.worked)
        XCTAssertTrue(settle.mayAsk(for: "run_shell_command"))
    }

    /// The user said no to the push. The question at the end is no way around that.
    func testWhatTheUserSaidNoToIsNotTriedAgain() async throws {
        let plan = #"{"todos":[{"content":"Build the page","status":"completed"},{"content":"Push it","status":"in_progress"}]}"#
        let push = #"{"command":"git push origin main"}"#
        let said = "The page is built. It is not pushed."
        let ran = try await run([call(TodoWriteTool.name, plan), call("echo"), call("run_shell_command", push), say(said),
                                 call("run_shell_command", push), say("Step 2 stays open, as you didn't want it pushed.")],
                                owes: nil, agrees: false)
        XCTAssertEqual(ran.notes.questions.count, 1, "asked once: \(ran.notes.questions)")
        XCTAssertEqual(ran.result.deniedCount, 1)
        XCTAssertEqual(ran.asked.count, 1)
        let question = try XCTUnwrap(ran.asked.first)
        XCTAssertTrue(question.contains("The user said no to part of this, so do no more of it now"), question)
        XCTAssertFalse(question.contains("do it now"), question)
        XCTAssertTrue(ran.notes.outputs.last?.contains("they have already said no") == true, ran.notes.outputs.last ?? "")
    }

    // MARK: It always ends

    func testShowingItIsGivenUpAfterAFewTries() async throws {
        let tries = (1...40).map { call("browser_navigate", "{\"url\":\"http://localhost/\($0)\"}") }
        let ran = try await run([say(Self.answer)] + tries)
        XCTAssertEqual(ran.requests, 1 + ClosingAsk.maxShowingReplies)
        XCTAssertEqual(ran.result.lastReplyText, Self.answer)
        XCTAssertEqual(ran.result.messages.last, .assistant(Self.answer))
        XCTAssertFalse(ran.result.hitIterationLimit)
        XCTAssertFalse(ran.result.stalled)

        // Also on the last step the user's cap allows, and when it goes in circles.
        let capped = try await run([say(Self.answer)] + tries, iterations: 4)
        XCTAssertFalse(capped.result.hitIterationLimit, "the work itself was done")
        let circles = try await run([say(Self.answer), call("browser_navigate")])
        XCTAssertFalse(circles.result.stalled)
        XCTAssertEqual(circles.result.lastReplyText, Self.answer)
    }

    /// A few replies can each wait for minutes for something that never comes up.
    func testShowingItIsGivenUpAfterAWhile() {
        let start = Date()
        var ask = ClosingAsk(reasons: [.showWork(Self.page)], reply: .assistant(Self.answer), finalText: Self.answer,
                             lastReplyText: Self.answer, began: start)
        let late = start.addingTimeInterval(ClosingAsk.maxShowingSeconds)
        XCTAssertFalse(ask.takesTooLong(now: late), "it hasn't tried anything")
        ask.called(["browser_navigate"])
        XCTAssertFalse(ask.takesTooLong(now: late.addingTimeInterval(-1)))
        XCTAssertTrue(ask.takesTooLong(now: late))
        ask.called(["edit"])
        XCTAssertFalse(ask.takesTooLong(now: late), "work takes the time it takes")
    }

    /// Stop while only the picture is missing: the work was done, and its reply and verdict stand.
    func testStopWhileItShowsItsWorkKeepsTheReplyAndTheVerdict() async throws {
        let verdict = Self.answer + "\n" + GoalProtocol.completeMarker
        let stop = Stop()
        let ran = try await run([say(verdict), call("browser_navigate"), say(Self.shows)], stop: stop) {
            stop.press()
            try? await Task.sleep(nanoseconds: 4_000_000_000)
        }
        XCTAssertEqual(ran.requests, 2)
        XCTAssertEqual(ran.result.lastReplyText, verdict)
        XCTAssertEqual(ran.result.messages.last, .assistant(verdict))
        XCTAssertFalse(ran.result.messages.contains { $0.imageSource == ClosingAsk.source })
        // Before there is a reply, Stop ends the run as it always did.
        let early = Stop()
        do {
            _ = try await run([call("browser_navigate"), say(Self.answer)], stop: early) {
                early.press()
                try? await Task.sleep(nanoseconds: 4_000_000_000)
            }
            XCTFail("a run that was cut off has no result")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }

    func testAServerThatFailsMeanwhileEndsItWithTheReply() async throws {
        let ran = try await run([say(Self.answer), call("browser_navigate"), Script.Turn(error: .http(503, "busy"))])
        XCTAssertEqual(ran.requests, 3, "no waiting for a picture")
        XCTAssertEqual(ran.result.lastReplyText, Self.answer)
    }

    // MARK: Together with an open plan

    func testAnOpenPlanAndThePictureAreAskedAboutTogether() async throws {
        let plan = #"{"todos":[{"content":"Build the page","status":"in_progress"},{"content":"Test it","status":"pending"}]}"#
        let ran = try await run([call(TodoWriteTool.name, plan), call("echo"), say(Self.answer),
                                 call(TodoWriteTool.name, #"{"done":[1,2]}"#), call("browser_screenshot"), say(Self.shows)])
        XCTAssertEqual(ran.asked.count, 1, "one question")
        let question = try XCTUnwrap(ran.asked.first)
        let first = try XCTUnwrap(question.range(of: "\n1. Your plan still has open steps"))
        let second = try XCTUnwrap(question.range(of: "\n2. You changed index.html"))
        XCTAssertLessThan(first.lowerBound, second.lowerBound, "what is left to do comes before the picture of it")
        XCTAssertEqual(ran.notes.tools, [TodoWriteTool.name, "echo", "browser_screenshot"], "the ticking isn't shown as a call")
        XCTAssertEqual(ran.notes.replies, [Self.answer, Self.shows])
        XCTAssertEqual(ran.result.finalText, Self.answer)
    }

    // MARK: What it is told

    func testTheQuestionNamesAVideoWhereItMoves() {
        func question(_ means: GoalScreenshot.Means, moves: Bool, acts: Bool = false) -> String {
            ClosingAsk.message(for: [.showWork(ShowWork(what: "player.gd", means: means, moves: moves, acts: acts))])
        }
        let all = GoalScreenshot.Means(screen: true, browser: true, device: true)
        XCTAssertFalse(question(all, moves: false).contains("What moves"))
        let video = question(all, moves: true)
        XCTAssertTrue(video.contains("record a few seconds of it with `record_video`"), video)
        XCTAssertTrue(video.contains("Leave out `actions`"), "they are the keyboard and the mouse: \(video)")
        XCTAssertTrue(question(all, moves: true, acts: true).contains("Play it with `actions`"))
        // A page in the browser can't be recorded without the screen.
        XCTAssertFalse(question(.init(screen: false, browser: true, device: false), moves: true).contains("record a few seconds"))
    }

    /// A server started with `run_shell_command` blocks it until it ends.
    func testWhatKeepsRunningHasItsOwnTool() {
        let question = ClosingAsk.message(for: [.showWork(Self.page)])
        XCTAssertTrue(question.contains("start it with `process_start` and end it with `process_stop`"), question)
        XCTAssertTrue(ClosingReason.showWork(Self.page).tools.isSuperset(of: ["process_start", "process_stop"]))
    }

    /// Many local models are given no pictures. The user is, so they can still take one, but not say how it looks.
    func testAModelThatIsGivenNoPicturesIsNotAskedToJudgeOne() async throws {
        let blind = try await run([say(Self.answer), call("browser_screenshot"), say("I captured the start page.")], sees: false)
        let question = try XCTUnwrap(blind.asked.first)
        XCTAssertTrue(question.contains("You aren't given the picture, only the user is."), question)
        XCTAssertTrue(question.contains("`browser_snapshot` for a page"), question)
        XCTAssertFalse(question.contains("Look at the capture"), question)
        XCTAssertFalse(question.contains("say in one sentence what it shows"), question)
        let seeing = try await run([say(Self.answer), call("browser_screenshot"), say(Self.shows)])
        XCTAssertTrue(try XCTUnwrap(seeing.asked.first).contains("Look at the capture"))
    }

    func testEveryToolItMayUseExists() {
        var known: Set<String> = [RecordVideoTool.name]
        known.formUnion(ToolRegistry(tools: ToolRegistry.machineTools()).names)
        known.formUnion(ToolRegistry(tools: ToolRegistry.processes()).names)
        known.formUnion(ToolRegistry.standard().names)
        known.formUnion(BrowserCatalog.names)
        known.formUnion(DeviceTools.names)
        for tool in ClosingReason.showWork(Self.page).tools { XCTAssertTrue(known.contains(tool), tool) }
    }
}
