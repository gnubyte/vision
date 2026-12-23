import XCTest
@testable import VisionHarnessCore

/// Subagents side by side, with the harness keeping them out of each other's way: whose files are whose, who waits for
/// whom, what each is told about the others, and what the main agent hears at the end.
final class SubagentCoordinationTests: XCTestCase {
    private var root: FleetTestDirectory!
    private let main = Claimant(id: "chat:chat", name: "the main agent", chat: "chat", isSubagent: false)

    override func setUp() {
        super.setUp()
        root = FleetTestDirectory("vision-coordination")
    }

    override func tearDown() {
        root.remove()
        super.tearDown()
    }

    private func context(_ client: any LLMClient, claims: WorkspaceClaims?, fleet: AgentFleet? = nil, roster: AgentRoster? = nil,
                         background: BackgroundAgents? = nil, tools: [any ToolExecutor] = [WriteFileTool(), EditTool()]) -> ToolContext {
        ToolContext(workspace: root.url, policy: PermissionPolicy(preset: .fullAccess, workspaceRoot: root.url),
                    client: client, registry: ToolRegistry(tools: tools), model: "parent",
                    backgroundAgents: background, fleet: fleet, roster: roster, retry: fleetFastRetry,
                    processOwner: "chat", claims: claims, claimant: main)
    }

    private func write(_ file: String, _ content: String) -> ToolCall {
        ToolCall(id: UUID().uuidString, name: "write_file", arguments: "{\"file_path\":\"\(file)\",\"content\":\"\(content)\"}")
    }

    private func text(_ relative: String) -> String? {
        try? String(contentsOf: root.url.appendingPathComponent(relative), encoding: .utf8)
    }

    private func asked(_ client: FleetTaskClient, _ word: String) -> LLMRequest? { client.requests(word).first }

    private func prompt(_ request: LLMRequest?) -> String {
        request?.messages.first { $0.role == .user }?.content ?? ""
    }

    // MARK: - Files

    func testASecondTaskIsRefusedAFileTheFirstIsChangingAndTheMainAgentHearsOfIt() async throws {
        let claims = WorkspaceClaims(patience: 0.02)
        let firstMayEnd = FleetGate(), secondMayWrite = FleetGate()
        let client = FleetTaskClient([
            "ONE": [.init(calls: [write("shared.txt", "one")]), .init(text: "one is done", gate: firstMayEnd)],
            "TWO": [.init(calls: [write("shared.txt", "two"), write("own.txt", "two")], gate: secondMayWrite), .init(text: "two is done")],
        ])
        let ctx = context(client, claims: claims)
        let run = FleetPending {
            await DelegateTool().execute(args: #"{"tasks":[{"description":"first","prompt":"ONE"},{"description":"second","prompt":"TWO"}]}"#, in: ctx)
        }
        let taken = await fleetEventually { claims.atWork.contains { $0.claimant.name == "first" && $0.files == ["shared.txt"] } }
        XCTAssertTrue(taken)
        // The chat's own agent is told the same.
        let own = await WriteFileTool().execute(args: #"{"file_path":"shared.txt","content":"main"}"#, in: ctx)
        XCTAssertTrue(own.output.contains("being changed by your agent, “first”"), own.output)

        secondMayWrite.open()
        let secondIsOver = await fleetEventually { !claims.atWork.contains { $0.claimant.name == "second" } }
        XCTAssertTrue(secondIsOver)
        firstMayEnd.open()
        let result = try await run.value()

        XCTAssertEqual(text("shared.txt"), "one")
        XCTAssertEqual(text("own.txt"), "two")
        XCTAssertTrue(result.output.hasPrefix("Delegated 2 tasks: 2 finished, 0 failed."), result.output)
        XCTAssertTrue(result.output.contains("one is done\n\nFiles changed: shared.txt (new)"), result.output)
        XCTAssertTrue(result.output.contains("two is done\n\nFiles changed: own.txt (new)"), result.output)
        XCTAssertTrue(result.output.contains("## Left for you"), result.output)
        XCTAssertTrue(result.output.contains("- shared.txt: task 2 was to change it, but “first” had it"), result.output)
        XCTAssertEqual(claims.atWork, [])
        let told = client.requests("TWO").last?.messages.filter { $0.role == .tool }.compactMap(\.content) ?? []
        XCTAssertTrue(told.contains { $0.hasPrefix("Error: shared.txt is being changed by another agent, “first”") }, "\(told)")
    }

    func testAFileRefusedAtFirstAndChangedLaterIsntLeftOver() async throws {
        let claims = WorkspaceClaims(patience: 4)
        let client = FleetTaskClient(["ONE": [.init(calls: [write("a.txt", "x")]), .init(calls: [write("a.txt", "y")]), .init(text: "done")]])
        let other = Claimant(id: "other", name: "other", chat: "chat")
        claims.begin(other, in: root.url)
        claims.takeNow([ClaimPath(root.url.appendingPathComponent("a.txt"), workspace: root.url)], for: other)
        let ctx = context(client, claims: claims)
        let run = FleetPending { await AgentTool().execute(args: #"{"description":"one","prompt":"ONE"}"#, in: ctx) }
        // The second time it asks, it waits; then the other one is done.
        let waits = await fleetEventually { claims.waitingCount == 1 }
        XCTAssertTrue(waits)
        claims.end(other)
        let result = try await run.value()
        XCTAssertEqual(text("a.txt"), "y")
        XCTAssertTrue(result.output.hasSuffix("Files changed: a.txt (new)"), result.output)
    }

    func testTheFilesATaskNamesAreItsOwnFromTheStart() async throws {
        let claims = WorkspaceClaims(patience: 0.02)
        let gate = FleetGate()
        let client = FleetTaskClient(["ONE": [.init(text: "done", gate: gate)]])
        let ctx = context(client, claims: claims)
        let run = FleetPending { await AgentTool().execute(args: #"{"description":"styles","prompt":"ONE","files":"web/*.css, web/js/"}"#, in: ctx) }
        let started = await fleetEventually { client.requests("ONE").count == 1 }
        XCTAssertTrue(started)
        for file in ["web/main.css", "web/js/app.js"] {
            let result = await WriteFileTool().execute(args: JSONString("{\"file_path\":\"\(file)\",\"content\":\"x\"}"), in: ctx)
            XCTAssertTrue(result.output.contains("“styles”"), result.output)
        }
        let free = await WriteFileTool().execute(args: #"{"file_path":"web/index.html","content":"x"}"#, in: ctx)
        XCTAssertFalse(free.output.hasPrefix("Error"), free.output)
        XCTAssertTrue(asked(client, "ONE")?.systemPrompt.contains("Kept for you until you finish: web/*.css, web/js") ?? false)
        gate.open()
        _ = try await run.value()
        let later = await WriteFileTool().execute(args: #"{"file_path":"web/main.css","content":"x"}"#, in: ctx)
        XCTAssertFalse(later.output.hasPrefix("Error"), later.output)
    }

    func testATaskThatNamesTheWholeProjectLocksNobodyOutOfIt() async throws {
        let claims = WorkspaceClaims(patience: 0.02)
        let gate = FleetGate()
        let client = FleetTaskClient(["ONE": [.init(calls: [write("a.txt", "x")]), .init(text: "done", gate: gate)]])
        let ctx = context(client, claims: claims)
        let run = FleetPending { await AgentTool().execute(args: #"{"description":"tidy","prompt":"ONE","files":["**/*"]}"#, in: ctx) }
        let began = await fleetEventually { client.requests("ONE").count == 2 }
        XCTAssertTrue(began)
        XCTAssertEqual(claims.atWork.map(\.files), [["a.txt"]], "it has what it began to change")
        let free = await WriteFileTool().execute(args: #"{"file_path":"b.txt","content":"x"}"#, in: ctx)
        XCTAssertFalse(free.output.hasPrefix("Error"), free.output)
        let taken = await WriteFileTool().execute(args: #"{"file_path":"a.txt","content":"y"}"#, in: ctx)
        XCTAssertTrue(taken.output.contains("“tidy”"), taken.output)
        XCTAssertFalse(asked(client, "ONE")?.systemPrompt.contains("Kept for you") ?? true)
        gate.open()
        _ = try await run.value()

        // In a fan-out it still doesn't run next to one that changes files.
        let shared = FleetConcurrencyClient()
        _ = await DelegateTool().execute(args: #"{"tasks":[{"prompt":"a","files":["."]},{"prompt":"b","files":["src/b.ts"]}]}"#,
                                         in: context(shared, claims: WorkspaceClaims()))
        XCTAssertEqual(shared.peak, 1)
    }

    /// Tasks that share a file run one after the other, and the later one doesn't know what the first made of it.
    func testTheSecondTaskOnAFileLooksAtItBeforeItWritesItOver() async {
        let read = ToolCall(id: "read", name: "read_file", arguments: #"{"file_path":"shared.txt"}"#)
        let client = FleetTaskClient([
            "ONE": [.init(calls: [write("shared.txt", "one")]), .init(text: "done")],
            "TWO": [.init(calls: [write("shared.txt", "two")]), .init(calls: [read]), .init(calls: [write("shared.txt", "one and two")]),
                    .init(text: "done")],
        ])
        let result = await DelegateTool().execute(
            args: #"{"tasks":[{"description":"first","prompt":"ONE","files":["shared.txt"]},{"description":"second","prompt":"TWO","files":["shared.txt"]}]}"#,
            in: context(client, claims: WorkspaceClaims(), tools: [WriteFileTool(), ReadFileTool()]))
        XCTAssertTrue(result.output.hasPrefix("Delegated 2 tasks: 2 finished, 0 failed."), result.output)
        let told = client.requests("TWO").last?.messages.filter { $0.role == .tool }.compactMap(\.content) ?? []
        XCTAssertTrue(told.first?.hasPrefix("Error: another agent, “first”, worked on shared.txt") ?? false, "\(told)")
        XCTAssertEqual(text("shared.txt"), "one and two")
    }

    // MARK: - Files and servers

    func testNobodyWaitsForATaskThatHasNoServerYet() async throws {
        let claims = WorkspaceClaims(patience: 60)
        let client = FleetTaskClient(["ONE": [.init(text: "done")]])
        let fleet = AgentFleet()
        fleet.configure([fleetServer("main", client, primary: true, max: 1)])
        let busy = try await fleet.acquire()
        let ctx = context(ScriptedClient(turns: []), claims: claims, fleet: fleet)
        let run = FleetPending { await AgentTool().execute(args: #"{"description":"one","prompt":"ONE","files":["b.txt"]}"#, in: ctx) }
        let parked = await fleetEventually { fleet.waiting == 1 }
        XCTAssertTrue(parked)
        // Asked again it would wait for one at work.
        for _ in 0..<2 {
            let own = try await fleetBounded(4) { await WriteFileTool().execute(args: #"{"file_path":"b.txt","content":"x"}"#, in: ctx) }
            XCTAssertTrue(own.output.contains("“one” (it is waiting for a model server)"), own.output)
        }
        busy.release()
        let result = try await run.value()
        XCTAssertTrue(result.output.hasPrefix("Subagent 'one' finished."), result.output)
        XCTAssertEqual(claims.atWork, [])
    }

    func testATaskHasTheFilesThatGotFreeWhileItWaitedForAServer() async throws {
        let claims = WorkspaceClaims(patience: 0.02)
        let gate = FleetGate()
        let client = FleetTaskClient(["ONE": [.init(text: "done", gate: gate)]])
        let fleet = AgentFleet()
        fleet.configure([fleetServer("main", client, primary: true, max: 1)])
        let busy = try await fleet.acquire()
        let other = Claimant(id: "other", name: "other", chat: "chat")
        claims.begin(other, in: root.url)
        claims.takeNow([ClaimPath(root.url.appendingPathComponent("a.txt"), workspace: root.url)], for: other)
        let ctx = context(ScriptedClient(turns: []), claims: claims, fleet: fleet)
        let run = FleetPending { await AgentTool().execute(args: #"{"description":"one","prompt":"ONE","files":["a.txt"]}"#, in: ctx) }
        let parked = await fleetEventually { fleet.waiting == 1 }
        XCTAssertTrue(parked)
        claims.end(other)
        busy.release()
        let started = await fleetEventually { client.requests("ONE").count == 1 }
        XCTAssertTrue(started)
        XCTAssertEqual(claims.atWork.map(\.files), [["a.txt"]])
        let told = asked(client, "ONE")?.systemPrompt ?? ""
        XCTAssertTrue(told.contains("Kept for you until you finish: a.txt"), told)
        XCTAssertFalse(told.contains("Another agent is still changing files"), told)
        gate.open()
        _ = try await run.value()
    }

    func testATaskDoesntSitOutALongRestWhenAnotherServerMayTakeIt() async throws {
        let resting = FleetRefusingClient(LLMError.throttled(status: 429, retryAfter: 600, body: "slow down"))
        let next = FleetTaskClient(["ONE": [.init(text: "done elsewhere")]])
        let fleet = AgentFleet()
        fleet.configure([fleetServer("main", next, primary: true), fleetServer("hosted", resting)])
        let ctx = context(ScriptedClient(turns: []), claims: WorkspaceClaims(), fleet: fleet)
        let result = try await fleetBounded(4) { await AgentTool().execute(args: #"{"description":"one","prompt":"ONE"}"#, in: ctx) }
        XCTAssertTrue(result.output.contains("done elsewhere"), result.output)
        XCTAssertEqual(resting.asked, 1)
    }

    func testAnAgentThatOnlyReadsKeepsNoFiles() async throws {
        let claims = WorkspaceClaims()
        let gate = FleetGate()
        let client = FleetTaskClient(["ONE": [.init(text: "done", gate: gate)]])
        let ctx = context(client, claims: claims)
        let run = FleetPending { await AgentTool().execute(args: #"{"description":"look","prompt":"ONE","agent_type":"explore","files":["src/"]}"#, in: ctx) }
        let started = await fleetEventually { client.requests("ONE").count == 1 }
        XCTAssertTrue(started)
        XCTAssertEqual(claims.atWork.map(\.files), [[]])
        gate.open()
        _ = try await run.value()
    }

    // MARK: - However it ends

    func testNothingIsLeftBehindHoweverASubagentEnds() async throws {
        let claims = WorkspaceClaims()
        let done = FleetTaskClient(["ONE": [.init(calls: [write("a.txt", "x")]), .init(text: "done")]])
        _ = await AgentTool().execute(args: #"{"description":"done","prompt":"ONE","files":["b.txt"]}"#, in: context(done, claims: claims))
        XCTAssertEqual(claims.atWork, [])

        let failing = FleetTaskClient(["ONE": [.init(calls: [write("a.txt", "x")]), .init(error: LLMError.http(401, "no key"))]])
        let failed = await AgentTool().execute(args: #"{"description":"failed","prompt":"ONE"}"#, in: context(failing, claims: claims))
        XCTAssertTrue(failed.output.hasPrefix("Subagent 'failed' failed: "), failed.output)
        XCTAssertEqual(claims.atWork, [])

        let stuck = FleetTaskClient(["ONE": [.init(calls: [write("a.txt", "x")]), .init(gate: FleetGate())]])
        let ctx = context(stuck, claims: claims)
        let run = FleetPending {
            await DelegateTool().execute(args: #"{"max_parallel":1,"tasks":[{"description":"stopped","prompt":"ONE"},{"description":"never started","prompt":"ONE","files":["c.txt"]}]}"#, in: ctx)
        }
        let working = await fleetEventually { claims.atWork.first?.files == ["a.txt"] }
        XCTAssertTrue(working)
        run.cancel()
        let stopped = try await run.value()
        XCTAssertEqual(stopped.output, "Error: cancelled by user.")
        XCTAssertEqual(claims.atWork, [])
    }

    /// The claim is the task's: the attempt on the next server goes on with the file the first one began.
    func testATaskKeepsItsFilesWhenItMovesToAnotherServer() async throws {
        let claims = WorkspaceClaims()
        let gate = FleetGate()
        let dying = FleetTaskClient(["ONE": [.init(calls: [write("a.txt", "x")]), .init(error: LLMError.connection("gone")),
                                             .init(error: LLMError.connection("gone")), .init(error: LLMError.connection("gone"))]])
        let next = FleetTaskClient(["ONE": [.init(calls: [write("a.txt", "y")], gate: gate), .init(text: "done after all")]])
        let fleet = AgentFleet()
        fleet.configure([fleetServer("main", next, primary: true), fleetServer("spark-2", dying)])
        let ctx = context(ScriptedClient(turns: []), claims: claims, fleet: fleet)
        let run = FleetPending { await AgentTool().execute(args: #"{"description":"one","prompt":"ONE"}"#, in: ctx) }
        let moved = await fleetEventually { next.requests("ONE").count == 1 }
        XCTAssertTrue(moved)
        XCTAssertEqual(claims.atWork.map(\.files), [["a.txt"]], "between two attempts it is still its file")
        gate.open()
        let result = try await run.value()
        XCTAssertTrue(result.output.contains("done after all"), result.output)
        XCTAssertFalse(result.output.contains("Not changed"), result.output)
        XCTAssertEqual(text("a.txt"), "y")
        XCTAssertEqual(claims.atWork, [])
    }

    func testABackgroundAgentHasItsFilesAtOnceAndGivesThemBackWhenStopped() async throws {
        let claims = WorkspaceClaims(patience: 0.02)
        let pool = BackgroundAgents(maxConcurrent: 1)
        let client = FleetTaskClient(["ONE": [.init(gate: FleetGate())]])
        let ctx = context(client, claims: claims, background: pool)
        let arguments: JSONString = #"{"description":"styles","prompt":"ONE","files":["main.css"],"run_in_background":true}"#
        let launched = await AgentTool().execute(args: arguments, in: ctx)
        XCTAssertTrue(launched.output.hasPrefix("Started background agent bg-1"), launched.output)
        XCTAssertEqual(claims.atWork.map(\.files), [["main.css"]])
        XCTAssertEqual(claims.atWork.map(\.isBackground), [true])
        let own = await WriteFileTool().execute(args: #"{"file_path":"main.css","content":"x"}"#, in: ctx)
        XCTAssertTrue(own.output.contains("agent_stop"), own.output)

        let second = await AgentTool().execute(args: arguments, in: ctx)
        XCTAssertTrue(second.output.hasPrefix("Error: 1 background agents are already running"), second.output)
        XCTAssertEqual(claims.atWork.count, 1, "one that wasn't started has nothing")

        pool.stop("bg-1")
        let free = await fleetEventually { claims.atWork.isEmpty }
        XCTAssertTrue(free)
    }

    func testOnceABackgroundAgentHasBeenStoppedItsFilesAreFree() async throws {
        let claims = WorkspaceClaims(patience: 0.02)
        let client = FleetTaskClient(["ONE": [.init(calls: [write("main.css", "half")]), .init(gate: FleetGate())]])
        let ctx = context(client, claims: claims, background: BackgroundAgents(maxConcurrent: 1))
        _ = await AgentTool().execute(args: #"{"description":"styles","prompt":"ONE","run_in_background":true}"#, in: ctx)
        let began = await fleetEventually { client.requests("ONE").count == 2 }
        XCTAssertTrue(began)
        let stopped = await AgentStopTool().execute(args: #"{"id":"bg-1"}"#, in: ctx)
        XCTAssertEqual(stopped.output, "Stopped bg-1.\n\nFiles changed: main.css (new)")
        XCTAssertEqual(claims.atWork, [], "its work is over by then, not just told to stop")
        let own = await WriteFileTool().execute(args: #"{"file_path":"main.css","content":"x"}"#, in: ctx)
        XCTAssertFalse(own.output.hasPrefix("Error"), own.output)
    }

    // MARK: - Who runs when

    func testTasksThatShareAFileNeverRunSideBySide() async {
        let shared = FleetConcurrencyClient()
        let result = await DelegateTool().execute(
            args: #"{"tasks":[{"prompt":"a","files":["src/a.ts"]},{"prompt":"b","files":"src/"},{"prompt":"c","files":["src/*.ts"]}]}"#,
            in: context(shared, claims: WorkspaceClaims()))
        XCTAssertTrue(result.output.hasPrefix("Delegated 3 tasks: 3 finished, 0 failed."), result.output)
        XCTAssertEqual(shared.peak, 1)

        let apart = FleetConcurrencyClient()
        _ = await DelegateTool().execute(args: #"{"tasks":[{"prompt":"a","files":["src/a.ts"]},{"prompt":"b","files":["src/b.ts"]}]}"#,
                                         in: context(apart, claims: WorkspaceClaims()))
        XCTAssertEqual(apart.peak, 2)
    }

    func testATaskThatNeedsAnothersResultIsGivenIt() async {
        let long = String(repeating: "x", count: 9_000)
        let client = FleetTaskClient([
            "BUILD": [.init(calls: [write("api.ts", "api")]), .init(text: "The endpoint is /v2/items. " + long)],
            "DOCUMENT": [.init(text: "documented")],
        ])
        let result = await DelegateTool().execute(
            args: #"{"tasks":[{"description":"docs","prompt":"DOCUMENT it","after":"2"},{"description":"api","prompt":"BUILD it"}]}"#,
            in: context(client, claims: WorkspaceClaims()))
        let given = prompt(asked(client, "DOCUMENT"))
        XCTAssertTrue(given.hasPrefix("DOCUMENT it\n\n["), String(given.prefix(200)))
        XCTAssertTrue(given.contains("## api — finished\nThe endpoint is /v2/items."), String(given.prefix(400)))
        XCTAssertTrue(given.contains("Files changed: api.ts (new)"), String(given.suffix(200)))
        XCTAssertLessThan(given.count, 5_000, "a long report is cut")
        XCTAssertEqual(prompt(asked(client, "BUILD")), "BUILD it")
        XCTAssertTrue(result.output.contains("## 1. docs — finished"), "in the order they were given: \(result.output.prefix(200))")
    }

    func testWhatHappensWhenATaskItNeedsFails() async {
        let client = FleetTaskClient([
            "BREAK": [.init(error: LLMError.http(401, "no key"))],
            "WORK": [.init(text: "worked")],
            "BOTH": [.init(text: "did what it could")],
            "ONLY": [.init(text: "never asked")],
            "LAST": [.init(text: "never asked")],
        ])
        let result = await DelegateTool().execute(
            args: #"{"tasks":[{"description":"bad","prompt":"BREAK"},{"description":"good","prompt":"WORK"},{"description":"both","prompt":"BOTH","after":[1,2]},{"description":"only","prompt":"ONLY","after":[1]},{"description":"last","prompt":"LAST","after":[4]}]}"#,
            in: context(client, claims: WorkspaceClaims()))
        XCTAssertTrue(result.output.hasPrefix("Delegated 5 tasks: 2 finished, 1 failed, 2 skipped."), result.output)
        let given = prompt(asked(client, "BOTH"))
        XCTAssertTrue(given.contains("## bad — failed\n"), given)
        XCTAssertTrue(given.contains("no key"), given)
        XCTAssertTrue(given.contains("## good — finished\nworked"), given)
        XCTAssertNil(asked(client, "ONLY"))
        XCTAssertNil(asked(client, "LAST"))
        XCTAssertTrue(result.output.contains("## 4. only — skipped\nNot started: the task it had to wait for didn't get done (1. bad)."), result.output)
        XCTAssertTrue(result.output.contains("## 5. last — skipped\n"), result.output)
    }

    func testAnOrderThatCantWorkIsRefusedBeforeAnythingStarts() async {
        let client = FleetTaskClient([:])
        let ctx = context(client, claims: WorkspaceClaims())
        let circle = await DelegateTool().execute(args: #"{"tasks":[{"prompt":"a","after":[2]},{"prompt":"b","after":[1]}]}"#, in: ctx)
        XCTAssertTrue(circle.output.hasPrefix("Error: tasks wait for each other in a circle (1 → 2 → 1"), circle.output)
        let bad = await DelegateTool().execute(args: #"{"tasks":[{"prompt":"a"},{"prompt":"b","after":[7]}]}"#, in: ctx)
        XCTAssertTrue(bad.output.hasPrefix("Error: task 2 comes after task 7, but there is no task 7"), bad.output)
        XCTAssertTrue(client.isUnused)
    }

    /// Its report goes into the next one's prompt, which must not take it to a server that isn't private.
    func testATaskAfterASensitiveOneStaysPrivateToo() async {
        let hosted = FleetTaskClient(["ONE": [.init(text: "one")], "TWO": [.init(text: "two")], "THREE": [.init(text: "three")]])
        let own = FleetTaskClient(["ONE": [.init(text: "one")], "TWO": [.init(text: "two")], "THREE": [.init(text: "three")]])
        let fleet = AgentFleet()
        fleet.configure([fleetServer("home", own, primary: true, max: 1),
                         FleetServer(id: "hosted", label: "hosted", maxParallel: 4, isPrivate: false) {
                             FleetTarget(client: hosted, model: "m", contextWindow: 8_000)
                         }])
        _ = await DelegateTool().execute(
            args: #"{"tasks":[{"prompt":"ONE","sensitive":true},{"prompt":"TWO","after":[1]},{"prompt":"THREE"}]}"#,
            in: context(ScriptedClient(turns: []), claims: WorkspaceClaims(), fleet: fleet))
        XCTAssertEqual(own.requests("ONE").count, 1)
        XCTAssertEqual(own.requests("TWO").count, 1)
        XCTAssertEqual(hosted.requests("TWO").count, 0)
        XCTAssertEqual(hosted.requests("THREE").count, 1)
    }

    // MARK: - What each is told

    func testEachSubagentIsToldWhoElseIsAtWork() async throws {
        let claims = WorkspaceClaims()
        let gate = FleetGate()
        let client = FleetTaskClient(["Restyle": [.init(text: "a", gate: gate)], "Rewrite": [.init(text: "b", gate: gate)]])
        let ctx = context(client, claims: claims)
        let run = FleetPending {
            await DelegateTool().execute(args: #"{"tasks":[{"description":"styles","prompt":"Restyle\n  the page","files":["main.css"]},{"description":"server","prompt":"Rewrite the server"}]}"#, in: ctx)
        }
        let both = await fleetEventually { client.requests("Restyle").count == 1 && client.requests("Rewrite").count == 1 }
        XCTAssertTrue(both)
        let server = asked(client, "Rewrite")?.systemPrompt ?? "", styles = asked(client, "Restyle")?.systemPrompt ?? ""
        XCTAssertTrue(server.contains("- “styles”: Restyle the page (files: main.css)"), server)
        XCTAssertFalse(server.contains("“server”"), server)
        XCTAssertTrue(styles.contains("- “server”: Rewrite the server"), styles)
        gate.open()
        _ = try await run.value()

        // One that is alone isn't told anything.
        let alone = FleetTaskClient(["ONE": [.init(text: "a")]])
        _ = await AgentTool().execute(args: #"{"description":"d","prompt":"ONE"}"#, in: context(alone, claims: claims))
        XCTAssertFalse(asked(alone, "ONE")?.systemPrompt.contains("Other agents") ?? true)
    }

    func testWhatASensitiveTaskIsAboutIsntToldToOthers() {
        let claims = WorkspaceClaims()
        let ctx = context(ScriptedClient(turns: []), claims: claims)
        let secret = AgentTool.claimant(for: "Salaries of the team", sensitive: true, in: ctx)
        AgentTool.enter(secret, prompt: "Sum up what everyone earns", files: [], background: false, sensitive: true, in: ctx)
        let other = AgentTool.claimant(for: "docs", sensitive: false, in: ctx)
        let told = AgentTool.company(of: other, files: [], held: [], in: ctx) ?? ""
        XCTAssertTrue(told.contains("“a sensitive task”"), told)
        XCTAssertFalse(told.contains("Salaries"), told)
        XCTAssertFalse(told.contains("earns"), told)
    }

    // MARK: - The engine

    func testAChatIsAtWorkWhileItRunsAndItsSubagentsAreTheirOwn() async throws {
        let claims = WorkspaceClaims()
        let capture = FleetCapturingTool()
        let capturing = ToolCall(id: "1", name: "capture", arguments: "{}")
        let client = ScriptedClient(turns: [.init(calls: [capturing]),
                                            .init(calls: [ToolCall(id: "2", name: "agent", arguments: #"{"description":"scan","prompt":"p"}"#)]),
                                            .init(calls: [capturing]), .init(text: "report"), .init(text: "done")])
        var config = EngineConfig(model: "m")
        config.processOwner = "chat"
        let engine = Engine(client: client, registry: ToolRegistry(tools: [capture, AgentTool()]), systemPrompt: "system", config: config,
                            workspace: root.url, policy: PermissionPolicy(preset: .fullAccess, workspaceRoot: root.url),
                            permissionGate: { _, _, _ in true }, claims: claims)
        _ = try await engine.run(messages: [], userText: "go", sink: { _ in })
        let seen = capture.contexts.compactMap(\.claimant)
        XCTAssertEqual(seen.map(\.isSubagent), [false, true])
        XCTAssertEqual(seen.map(\.chat), ["chat", "chat"])
        XCTAssertEqual(seen.last?.name, "scan")
        XCTAssertTrue(capture.contexts.allSatisfy { $0.claims === claims })
        XCTAssertEqual(claims.atWork, [])
    }

    /// A tool that runs until it is let go.
    private final class HeldTool: ToolExecutor, @unchecked Sendable {
        static let name = "hold"
        static let spec = ToolSpec(name: name, description: "holds", parameters: #"{"type":"object","properties":{}}"#)
        private let lock = NSLock()
        private var held = true
        func letGo() { lock.withLock { held = false } }
        func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
            _ = await fleetEventually(20) { self.lock.withLock { !self.held } }
            return ToolResult(output: "let go")
        }
    }

    /// Force Stop lets go of a run that hangs, and the chat's next one begins. When the old one ends at last, the new one is
    /// still at work.
    func testARunThatEndsLateLeavesTheNextOneAtWork() async throws {
        let claims = WorkspaceClaims(), folder = root.url
        func start(_ tool: HeldTool) -> Task<RunResult, Error> {
            let client = ScriptedClient(turns: [.init(calls: [ToolCall(id: "1", name: "hold", arguments: "{}")]), .init(text: "done")])
            var config = EngineConfig(model: "m")
            config.processOwner = "chat"
            let engine = Engine(client: client, registry: ToolRegistry(tools: [tool]), systemPrompt: "system", config: config,
                                workspace: folder, policy: PermissionPolicy(preset: .fullAccess, workspaceRoot: folder),
                                permissionGate: { _, _, _ in true }, claims: claims)
            return Task { try await engine.run(messages: [], userText: "go", sink: { _ in }) }
        }
        let old = HeldTool(), new = HeldTool()
        let first = start(old), second = start(new)
        let both = await fleetEventually { claims.atWork.count == 2 }
        XCTAssertTrue(both)
        old.letGo()
        _ = try await first.value
        XCTAssertEqual(claims.atWork.map(\.claimant.chat), ["chat"])
        new.letGo()
        _ = try await second.value
        XCTAssertEqual(claims.atWork, [])
    }

    /// So that the chat the user is talking to goes first on a server with few slots (see `ModelRequestGate`).
    func testASubagentsRequestsAreMarkedAsSuch() async {
        let client = FleetTaskClient(["ONE": [.init(text: "done")]])
        _ = await AgentTool().execute(args: #"{"description":"d","prompt":"ONE"}"#, in: context(client, claims: nil))
        XCTAssertEqual(client.asSubagent, [true])
        XCTAssertFalse(ModelRequestGate.isSubagent)
    }

    // MARK: - Reports

    func testTheReportNamesTheFilesChangedAndTheOnesLeft() {
        let files = [FileChange(root.url.appendingPathComponent("src/a.ts"), .modified),
                     FileChange(root.url.appendingPathComponent("b.ts"), .created),
                     FileChange(root.url.appendingPathComponent("c.ts"), .deleted)]
        let left = RefusedFile(path: "d.ts", holder: "UI", key: "/d.ts")
        let outcome = SubagentOutcome(ok: true, report: "the report", agentType: "general", files: files, refused: [left])
        let notes = "Files changed: src/a.ts, b.ts (new), c.ts (deleted)\nNot changed, because another agent had them at the time: d.ts (“UI” had it). See to those yourself."
        XCTAssertEqual(AgentTool.present(description: "scan", outcome: outcome, workspace: root.url),
                       "Subagent 'scan' finished.\n\nthe report\n\n" + notes)

        var job = BackgroundAgents.Job(id: "bg-1", description: "scan", startedAt: Date(), status: .done)
        job.report = "the report"
        job.files = files
        job.refused = [left]
        XCTAssertTrue(BackgroundAgents.notice(for: [job], workspace: root.url).hasSuffix("the report\n" + notes))
    }

    func testTheToolsSayHowToUseThem() {
        let specs = [AgentTool.spec, DelegateTool.spec]
        for spec in specs {
            XCTAssertTrue(spec.description.contains("`files`"), spec.description)
            XCTAssertTrue(spec.description.contains("complete"), spec.description)
            XCTAssertTrue(spec.description.contains("run the checks"), spec.description)
            let schema = try? JSONSerialization.jsonObject(with: Data(spec.parameters.utf8)) as? [String: Any]
            XCTAssertNotNil(schema, "the parameters must be valid JSON: \(spec.parameters)")
        }
        XCTAssertTrue(DelegateTool.spec.description.contains("`after`"))
        XCTAssertTrue(DelegateTool.spec.parameters.contains(#""after""#))
    }
}

/// Closed until the test opens it.
final class FleetGate: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false

    var isOpen: Bool { lock.withLock { opened } }

    func open() { lock.withLock { opened = true } }
}

/// Plays a script for each task, found by a word in the task's prompt. A step can wait for a gate, or fail.
final class FleetTaskClient: LLMClient, @unchecked Sendable {
    struct Step: Sendable {
        var text = ""
        var calls: [ToolCall] = []
        var gate: FleetGate? = nil
        var error: (any Error)? = nil
    }

    private let lock = NSLock()
    private var scripts: [String: [Step]]
    private var seen: [(word: String, request: LLMRequest)] = []
    private var marks: [Bool] = []

    init(_ scripts: [String: [Step]]) { self.scripts = scripts }

    var isUnused: Bool { lock.withLock { seen.isEmpty } }

    /// For each request, whether it was made as a subagent's.
    var asSubagent: [Bool] { lock.withLock { marks } }

    func requests(_ word: String) -> [LLMRequest] {
        lock.withLock { seen.filter { $0.word == word }.map(\.request) }
    }

    func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        let isSubagent = ModelRequestGate.isSubagent
        let task = request.messages.first { $0.role == .user }?.content ?? ""
        let step: Step = lock.withLock {
            marks.append(isSubagent)
            // By how the prompt begins: the reports of other tasks may follow in it.
            let word = scripts.keys.first { task.hasPrefix($0) } ?? scripts.keys.first { task.contains($0) } ?? ""
            seen.append((word, request))
            guard var script = scripts[word], !script.isEmpty else { return Step(text: "nothing left to say") }
            let step = script.removeFirst()
            scripts[word] = script
            return step
        }
        return AsyncThrowingStream { continuation in
            let work = Task {
                if let gate = step.gate {
                    while !gate.isOpen {
                        if Task.isCancelled { return continuation.finish(throwing: CancellationError()) }
                        try? await Task.sleep(nanoseconds: 5_000_000)
                    }
                }
                if let error = step.error { return continuation.finish(throwing: error) }
                if !step.text.isEmpty { continuation.yield(.text(step.text)) }
                continuation.yield(.done(calls: step.calls, finish: "stop", usage: nil))
                continuation.finish()
            }
            continuation.onTermination = { _ in work.cancel() }
        }
    }

    func listModels() async throws -> [String] { [] }
}
