import XCTest
@testable import VisionMacApp
@testable import VisionHarnessCore

private extension SeenRequest {
    /// How many tool calls the conversation holds so far.
    var toolResults: Int { messages.filter { $0["role"] == "tool" }.count }
    /// The run was about to end and is asked to settle its plan.
    var asksAboutThePlan: Bool { fresh && lastUser.contains("Your plan still has open steps") }
    /// The same about a plan nobody has said yes to in so many words.
    var asksWhetherThePlanIsMeant: Bool { fresh && lastUser.contains("The plan the user sees still has open steps") }
}

private let threeSteps = #"{"todos":[{"content":"Read the code","status":"in_progress"},{"content":"Build the page","status":"pending"},{"content":"Write it up","status":"pending"}]}"#
private let page = #"{"file_path":"page.html","content":"<h1>Hello</h1>"}"#
/// A plan that waits for the user's yes.
private let proposal = #"{"todos":[{"content":"Read the code","status":"pending"},{"content":"Build the page","status":"pending"}]}"#

/// A plan in the chat, against the fake model server: its steps are acknowledged as they are ticked, what it says at
/// the end of a run is true, and it is still there after a relaunch.
@MainActor
final class PlanUpkeepHostTests: XCTestCase {
    private var dir: URL!
    private var defaultsSuite: String!
    private var config: AppConfig!
    private var transport: AppTransport!
    private var project: URL { dir.appendingPathComponent("site", isDirectory: true) }

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("vision-plans-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        OpenAIClient.protocolClassesForTesting = [FakeModelServer.self]
        FakeModelServer.reset { _, _ in .text("Hello.") }
        defaultsSuite = ThrowawayDefaults.suiteName("vision-plans-tests")
        config = AppConfig(defaults: UserDefaults(suiteName: defaultsSuite)!, secrets: MemorySecretStore())
        config.activate(.init(kind: .openAICompat, name: "stub", baseURL: "http://stub.test/v1", model: "stub-model"))
        config.preset = PermissionPreset.workspaceWrite.rawValue
        config.computerToolsEnabled = false
        config.chatNaming = .off
        config.gitAutoSync = false
        transport = makeTransport()
    }

    private func makeTransport() -> AppTransport {
        let made = AppTransport(config: config, log: ConversationLog(dir: dir.appendingPathComponent("log", isDirectory: true)),
                                queueFile: dir.appendingPathComponent("task-queue.json"),
                                skillLocations: SkillLocations(home: dir, appSupport: dir.appendingPathComponent("support", isDirectory: true)),
                                vault: CredentialVault(directory: dir.appendingPathComponent("vault"), store: MemoryBlobStore()))
        made.retryPolicy = RetryPolicy(delay: { _ in 0.02 })
        made.goalErrorBackoff = { _ in 0.02 }
        return made
    }

    override func tearDown() async throws {
        transport?.stopAll()
        try? await Task.sleep(nanoseconds: 50_000_000)
        OpenAIClient.protocolClassesForTesting = nil
        if let defaultsSuite { ThrowawayDefaults.remove(defaultsSuite) }
        PromptHistoryStore.waitForWrites()  // a prompt-history write still queued would put the folder back
        try? FileManager.default.removeItem(at: dir)
        transport = nil
        config = nil
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 20, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("timed out waiting for \(what)") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func replies(_ vm: SessionVM) -> [String] {
        vm.entries.compactMap { $0.message }.filter { $0.role == .assistant }.map(\.text)
    }

    private func ticks(_ vm: SessionVM) -> [String] { vm.entries.compactMap { $0.ticks?.line } }

    /// Send `text`; idle again with `reply` in the chat.
    private func ask(_ text: String, until reply: String, in vm: SessionVM) async throws {
        transport.send(text, sessionID: vm.id)
        try await waitUntil("“\(reply)”") { !vm.running && replies(vm).contains(reply) }
        // Events hop to the main actor one by one; let the last of them land.
        try await Task.sleep(nanoseconds: 60_000_000)
    }

    /// Writes its plan, makes the page, ticks the first step and says it is done; `settling` is what it does when asked
    /// about the two steps left.
    private func buildAPage(settling: FakeReply) {
        FakeModelServer.reset { seen, _ in
            if seen.asksAboutThePlan { return settling }
            switch seen.toolResults {
            case 0: return .toolCall("todo_write", threeSteps)
            case 1: return .toolCall("write_file", page)
            case 2: return .toolCall("todo_write", #"{"done":[1],"current":2}"#)
            default: return .text("The page is built.")
            }
        }
    }

    private func reopen(_ id: String) throws -> SessionVM {
        transport.log.flush(wait: true)
        transport = makeTransport()
        let reopened = try XCTUnwrap(transport.sessions.first { $0.id == id })
        transport.hydrate(reopened)
        return reopened
    }

    // MARK: Ticked as it goes

    func testStepsAreAcknowledgedInTheChatAndThePlanIsSettledAtTheEnd() async throws {
        buildAPage(settling: .toolCall("todo_write", #"{"done":[2],"drop":[3]}"#))
        let vm = transport.newSession(cwd: project.path)
        try await ask("build a page", until: "The page is built.", in: vm)

        XCTAssertEqual(FakeModelServer.seen.filter(\.asksAboutThePlan).count, 1)
        XCTAssertEqual(ticks(vm), ["Step 1 of 3: Read the code", "Step 2 of 2: Build the page"])
        XCTAssertEqual(vm.todos.map(\.content), ["Read the code", "Build the page"])
        XCTAssertTrue(WorkPlan.isDone(vm.todos))
        XCTAssertEqual(vm.entries.filter { $0.todos != nil }.count, 1, "one card")
        XCTAssertEqual(replies(vm), ["The page is built."], "nothing about the plan takes the reply's place")

        let state = try XCTUnwrap(vm.turnPhase)
        XCTAssertEqual(state.phase, .results)
        XCTAssertNil(state.stepsOpen)
        XCTAssertEqual(state.steps.last?.text, "Validated against the plan: All 2 steps done.")
        XCTAssertEqual(PhaseCard.resultsTitle(state), "Completed with results")

        let markdown = transport.transcriptMarkdown(of: vm)
        XCTAssertTrue(markdown.contains("*✓ Step 1 of 3: Read the code*"), markdown)
        XCTAssertTrue(markdown.contains("- [x] Read the code\n- [x] Build the page"), markdown)
        XCTAssertEqual(markdown.components(separatedBy: "- [x] Read the code").count, 2, "the plan as it was left, once")
    }

    func testThePlanAndItsTicksAreStillThereAfterARelaunch() async throws {
        buildAPage(settling: .text("Step 2 stays open: there is no browser on this Mac to look at the page."))
        let vm = transport.newSession(cwd: project.path)
        try await ask("build a page", until: "The page is built.", in: vm)
        let before = vm.todos.map(\.status)
        XCTAssertEqual(before, [.completed, .inProgress, .pending])

        let reopened = try reopen(vm.id)
        XCTAssertEqual(reopened.todos.map(\.content), ["Read the code", "Build the page", "Write it up"])
        XCTAssertEqual(reopened.todos.map(\.status), before)
        XCTAssertEqual(ticks(reopened), ["Step 1 of 3: Read the code"])
        XCTAssertEqual(reopened.entries.filter { $0.todos != nil }.count, 1)
        XCTAssertTrue(reopened.planIsCurrent, "nothing was asked since")
        XCTAssertFalse(reopened.planIsLive, "and nobody works on it")

        // "continue" goes on with it: the model is told how it stands, and ticks by its numbers.
        FakeModelServer.reset { seen, _ in
            seen.toolResults == 0 ? .toolCall("todo_write", #"{"done":[2,3]}"#) : .text("Looked at it, all is well.")
        }
        try await ask("continue", until: "Looked at it, all is well.", in: reopened)
        let told = FakeModelServer.seen.first?.messages.compactMap { $0["content"] }.joined(separator: "\n") ?? ""
        XCTAssertTrue(told.contains("2. ◐ Build the page"), told)
        XCTAssertEqual(ticks(reopened), ["Step 1 of 3: Read the code", "Steps 2 and 3 of 3: Build the page · Write it up"])
        XCTAssertTrue(WorkPlan.isDone(reopened.todos))
    }

    // MARK: Ended with steps open

    func testARunThatEndsWithStepsOpenSaysSo() async throws {
        let why = "Step 2 stays open: there is no browser on this Mac to look at the page."
        buildAPage(settling: .text(why))
        let vm = transport.newSession(cwd: project.path)
        try await ask("build a page", until: why, in: vm)

        XCTAssertEqual(replies(vm), ["The page is built.", why])
        XCTAssertEqual(vm.todos.map(\.status), [.completed, .inProgress, .pending], "never ticked by the app")
        XCTAssertFalse(vm.planIsLive, "so nothing spins")
        XCTAssertNil(PlanStrip.line(for: vm))
        XCTAssertEqual(WorkPlan.headline(vm.todos, live: vm.planIsLive), "Ended with 2 of 3 steps open")

        let state = try XCTUnwrap(vm.turnPhase)
        XCTAssertEqual(state.phase, .results)
        XCTAssertEqual(state.stepsOpen, 2)
        XCTAssertEqual(state.steps.last?.text, "Ended with 2 of 3 steps open.")
        XCTAssertEqual(PhaseCard.resultsTitle(state), "Ended with 2 steps open")
        XCTAssertEqual(state.evidence.last { $0.title == "Open in the plan" }?.detail, "2. Build the page\n3. Write it up")

        // The next request is something else: that turn isn't measured by the old list.
        FakeModelServer.reset { _, _ in .text("Blue.") }
        try await ask("what is the header's colour?", until: "Blue.", in: vm)
        XCTAssertEqual(FakeModelServer.seen.count, 1, "and isn't asked about it")
        XCTAssertFalse(vm.planIsCurrent)
        XCTAssertEqual(vm.todos.count, 3, "the list itself stays")
        XCTAssertNil(vm.turnPhase?.stepsOpen)
    }

    /// The steps it left are in its background agents' hands: the turn didn't end short of its plan.
    func testAPlanItsBackgroundAgentsWorkOnIsNotCalledUnfinished() async throws {
        buildAPage(settling: .text("The agents are on the rest."))
        let vm = transport.newSession(cwd: project.path)
        vm.backgroundJobs = [BackgroundAgents.Job(id: "bg-1", description: "write it up", startedAt: .now, status: .running)]
        try await ask("build a page", until: "The page is built.", in: vm)
        let state = try XCTUnwrap(vm.turnPhase)
        XCTAssertEqual(state.phase, .results)
        XCTAssertNil(state.stepsOpen)
        XCTAssertEqual(state.steps.last?.text, "1 of 3 steps done when the turn ended, with background agents still working.")
        XCTAssertFalse(state.evidence.contains { $0.title == "Open in the plan" })
        XCTAssertTrue(vm.planIsLive)
        vm.backgroundJobs = []
        XCTAssertFalse(vm.planIsLive)
    }

    // MARK: Whose plan it is

    /// A plan, then "looks good, build it": nobody said "continue", and the model never thinks of the plan again.
    func testAPlanTheUserSaysYesToIsTickedOff() async throws {
        FakeModelServer.reset { seen, _ in
            seen.fresh ? .toolCall("todo_write", proposal) : .text("That is how I would do it.")
        }
        let vm = transport.newSession(cwd: project.path)
        try await ask("how would you build a page?", until: "That is how I would do it.", in: vm)
        XCTAssertEqual(FakeModelServer.seen.count, 2, "a plan was all that was asked for")

        FakeModelServer.reset { seen, _ in
            if seen.asksWhetherThePlanIsMeant { return .toolCall("todo_write", #"{"done":[1,2]}"#) }
            return seen.fresh ? .toolCall("write_file", page) : .text("The page is built.")
        }
        try await ask("looks good, build it", until: "The page is built.", in: vm)
        XCTAssertEqual(FakeModelServer.seen.filter(\.asksWhetherThePlanIsMeant).count, 1)
        XCTAssertTrue(WorkPlan.isDone(vm.todos))
        XCTAssertTrue(vm.planIsCurrent)
        XCTAssertEqual(ticks(vm), ["Steps 1 and 2 of 2: Read the code · Build the page"])
        XCTAssertEqual(replies(vm), ["That is how I would do it.", "The page is built."])
    }

    func testAQuestionInBetweenLeavesThePlanToGoOnWith() async throws {
        let why = "Step 2 stays open: there is no browser on this Mac to look at the page."
        buildAPage(settling: .text(why))
        let vm = transport.newSession(cwd: project.path)
        try await ask("build a page", until: why, in: vm)
        FakeModelServer.reset { _, _ in .text("Blue.") }
        try await ask("what is the header's colour?", until: "Blue.", in: vm)
        XCTAssertFalse(vm.planIsCurrent)

        FakeModelServer.reset { seen, _ in
            if seen.asksAboutThePlan { return .toolCall("todo_write", #"{"done":[2,3]}"#) }
            return seen.fresh ? .toolCall("write_file", page) : .text("It is written up as well.")
        }
        try await ask("continue", until: "It is written up as well.", in: vm)
        XCTAssertEqual(FakeModelServer.seen.filter(\.asksAboutThePlan).count, 1, "it is this run's plan again")
        XCTAssertTrue(WorkPlan.isDone(vm.todos))
    }

    /// Looking at the work changes nothing about its plan.
    func testAPictureLeavesThePlanAsItIs() async throws {
        config.computerToolsEnabled = true
        transport.mayRecordScreen = { false }
        let vm = transport.newSession(cwd: project.path)
        vm.setTodos(steps(1))
        vm.screenshotOffer = .init(goal: "build a page", reason: .files(["page.html"]))
        FakeModelServer.reset { _, _ in .text("There is no browser on this Mac.") }
        XCTAssertTrue(transport.takeGoalScreenshot(vm))
        try await waitUntil("the offer again") { !vm.running && vm.screenshotOffer != nil }
        XCTAssertEqual(FakeModelServer.seen.count, 1, "and it isn't asked about it")
        XCTAssertTrue(vm.planIsCurrent)
    }

    func testAPlanTheUserWritesPast() {
        func chat(_ plan: [TodoItem]) -> SessionVM {
            let vm = SessionVM(id: "s", title: "Chat", cwd: nil)
            vm.setTodos(plan)
            vm.beginPlan(.setsAside)
            XCTAssertFalse(vm.planIsCurrent)
            return vm
        }
        // Half done: something else is something else, and "continue" takes it up again, unless work was done meanwhile.
        let begun = chat(steps(1))
        XCTAssertFalse(begun.planMayBeMeant)
        begun.beginPlan(.takesUp)
        XCTAssertTrue(begun.planIsCurrent)
        begun.beginPlan(.setsAside)
        begun.workedBesidePlan(finished: true)
        begun.beginPlan(.takesUp)
        XCTAssertFalse(begun.planIsCurrent)

        // Nothing of it begun: what the user wrote may have been their yes.
        let waiting = steps(0).map { TodoItem(id: $0.id, content: $0.content, status: .pending) }
        let proposed = chat(waiting)
        XCTAssertTrue(proposed.planMayBeMeant)
        proposed.workedBesidePlan(finished: false)
        proposed.beginPlan(.takesUp)
        XCTAssertTrue(proposed.planIsCurrent, "the turn was cut short, and goes on")
        let passed = chat(waiting)
        passed.workedBesidePlan(finished: true)
        passed.beginPlan(.takesUp)
        XCTAssertFalse(passed.planIsCurrent, "the work went by without a word about it")
        XCTAssertTrue(passed.planMayBeMeant)
        passed.beginPlan(.setsAside)
        XCTAssertFalse(passed.planMayBeMeant, "and twice over it is out")

        let done = chat(steps(3))
        done.beginPlan(.takesUp)
        XCTAssertFalse(done.planIsCurrent)
    }

    func testAPlanReadBackKnowsWhetherItWasPassed() {
        func reopened(_ plan: [TodoItem], asked: Bool, worked: Bool) -> SessionVM {
            let vm = SessionVM(id: "s", title: "Chat", cwd: nil)
            vm.restorePlan(plan, askedSince: asked, workedSince: worked)
            return vm
        }
        XCTAssertTrue(reopened(steps(1), asked: false, worked: false).planIsCurrent)
        for (worked, takenUp) in [(false, true), (true, false)] {
            let vm = reopened(steps(1), asked: true, worked: worked)
            XCTAssertFalse(vm.planIsCurrent)
            vm.beginPlan(.takesUp)
            XCTAssertEqual(vm.planIsCurrent, takenUp)
        }
    }

    func testAGoalKeepsItsVerdictWhenItsPlanIsSettledLast() async throws {
        FakeModelServer.reset { seen, _ in
            if seen.asksAboutThePlan { return .toolCall("todo_write", #"{"done":[1,2,3]}"#) }
            switch seen.toolResults {
            case 0: return .toolCall("todo_write", threeSteps)
            case 1: return .toolCall("write_file", page)
            default: return .text("The page is built.\nGOAL_COMPLETE")
            }
        }
        let vm = transport.newSession(cwd: project.path)
        transport.send("/goal build a page", sessionID: vm.id)
        try await waitUntil("the goal's end") {
            !vm.running && vm.entries.contains { $0.message?.text.hasPrefix("✅ Goal complete after 1 round") == true }
        }
        XCTAssertEqual(FakeModelServer.seen.filter(\.asksAboutThePlan).count, 1)
        XCTAssertTrue(WorkPlan.isDone(vm.todos))
        XCTAssertEqual(ticks(vm), ["Steps 1–3 of 3: Read the code · Build the page · Write it up"])
    }

    func testTheAgentIsToldHowToKeepAPlan() async throws {
        let vm = transport.newSession(cwd: project.path)
        try await ask("hi", until: "Hello.", in: vm)
        XCTAssertTrue(FakeModelServer.seen.first?.messages.first?["content"]?.contains(WorkingRules.plan) == true)
    }

    // MARK: On screen

    private func steps(_ done: Int, of count: Int = 3) -> [TodoItem] {
        (0..<count).map { index in
            let status: TodoItem.Status = index < done ? .completed : (index == done ? .inProgress : .pending)
            return TodoItem(id: "\(index + 1)", content: "Part \(index + 1)", status: status)
        }
    }

    func testTheLineAboveTheComposerFollowsTheRunningTurnsPlan() {
        let vm = SessionVM(id: "s", title: "Chat", cwd: nil)
        vm.setTodos(steps(1))
        XCTAssertNil(PlanStrip.line(for: vm), "nothing runs")
        vm.running = true
        XCTAssertEqual(PlanStrip.line(for: vm), "Step 2 of 3: Part 2")
        XCTAssertTrue(vm.planIsLive)
        vm.setTodos(steps(3))
        XCTAssertNil(PlanStrip.line(for: vm), "every step is done")
        vm.setTodos(steps(0, of: 1))
        XCTAssertNil(PlanStrip.line(for: vm), "one item is a note, not a plan")
        vm.setTodos(steps(1))
        vm.planIsCurrent = false
        XCTAssertNil(PlanStrip.line(for: vm), "left over from an earlier request")
        XCTAssertFalse(vm.planIsLive)
        vm.running = false
    }

    func testATickHasARowOfItsOwnAboveTheList() {
        let vm = SessionVM(id: "s", title: "Chat", cwd: nil)
        XCTAssertNil(vm.setTodos(steps(0)))
        XCTAssertEqual(vm.setTodos(steps(2))?.line, "Steps 1 and 2 of 3: Part 1 · Part 2", "ticked together, said together")
        vm.appendMessage(.assistant, "On to the last one.")
        XCTAssertNotNil(vm.setTodos(steps(3)))
        XCTAssertEqual(ticks(vm), ["Steps 1 and 2 of 3: Part 1 · Part 2", "Step 3 of 3: Part 3"])
        XCTAssertNotNil(vm.entries[0].ticks, "the first stays where it was")
        XCTAssertNotNil(vm.entries.last?.todos, "the list is where it last changed")
        XCTAssertNil(vm.setTodos([]))
        XCTAssertFalse(vm.planIsCurrent)
        XCTAssertEqual(ticks(vm).count, 2, "clearing the list takes no tick back")
        XCTAssertFalse(vm.entries.contains { $0.todos != nil })
    }

    func testAChatStoredBeforeListsWereKeptStillOpens() {
        func row(_ seq: Int, _ kind: String, _ text: String?, output: String? = nil) -> LogItemRow {
            LogItemRow(sessionID: "s", seq: seq, kind: kind, text: text, toolName: nil, argSummary: nil, output: output,
                       isError: false, at: .now)
        }
        let old = AppTransport.replayEntries([row(1, "user", "go"), row(2, "todos", nil), row(3, "assistant", "Done.")])
        XCTAssertEqual(old.count, 2)
        // Of the lists only the last is shown, and none when it was cleared.
        let first = WorkPlan.stored(steps(0)), last = WorkPlan.stored(steps(1))
        let kept = AppTransport.replayEntries([row(1, "user", "go"), row(2, "todos", nil, output: first),
                                               row(3, "todos", nil, output: last)])
        XCTAssertEqual(kept.compactMap(\.todos).map { WorkPlan.headline($0, live: true) }, ["1 of 3 steps done"])
        let cleared = AppTransport.replayEntries([row(1, "todos", nil, output: last),
                                                  row(2, "todos", nil, output: WorkPlan.stored([]))])
        XCTAssertTrue(cleared.isEmpty)
    }

    func testWhatIsANewRequest() {
        func user(_ text: String) -> MessageBody { MessageBody(role: .user, text: text) }
        XCTAssertTrue(AppTransport.asksSomethingNew(user("add a dark mode")))
        XCTAssertFalse(AppTransport.asksSomethingNew(user("continue")))
        XCTAssertFalse(AppTransport.asksSomethingNew(user("↻ round 3")))
        XCTAssertFalse(AppTransport.asksSomethingNew(user(GoalScreenshot.prompt)))
        XCTAssertFalse(AppTransport.asksSomethingNew(user(GoalScreenshot.videoPrompt)))
        XCTAssertFalse(AppTransport.asksSomethingNew(MessageBody(role: .assistant, text: "Done.")))
    }
}
