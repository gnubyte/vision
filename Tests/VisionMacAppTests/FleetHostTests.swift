import XCTest
@testable import VisionMacApp
@testable import VisionHarnessCore

/// The whole path, with two fake model servers: routes → fleet → engine → `agent` tool → the right server.
/// The fake serves every host; the requests it saw say which server each one went to.
@MainActor
final class FleetHostTests: XCTestCase {
    private var dir: URL!
    private var defaultsSuite: String!
    private var transport: AppTransport!

    override func setUp() async throws {
        let base = ProcessInfo.processInfo.environment["TMPDIR"].map(URL.init(fileURLWithPath:)) ?? FileManager.default.temporaryDirectory
        dir = base.appendingPathComponent("vision-fleet-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        OpenAIClient.protocolClassesForTesting = [FakeModelServer.self]
    }

    override func tearDown() async throws {
        transport?.stopAll()
        try? await Task.sleep(nanoseconds: 50_000_000)
        OpenAIClient.protocolClassesForTesting = nil
        if let defaultsSuite { ThrowawayDefaults.remove(defaultsSuite) }
        PromptHistoryStore.waitForWrites()  // a prompt-history write still queued would put the folder back
        try? FileManager.default.removeItem(at: dir)
        transport = nil
    }

    private func route(_ name: String, host: String, worker: Bool = false, parallel: Int? = nil) -> ProviderProfile {
        ProviderProfile(kind: .openAICompat, name: name, baseURL: "http://\(host)/v1", model: "stub-model",
                        subagentWorker: worker ? true : nil, subagentParallel: parallel)
    }

    private func makeTransport(_ routes: [ProviderProfile]) -> AppTransport {
        defaultsSuite = throwawaySuite("vision-fleet-tests")
        let config = AppConfig(defaults: UserDefaults(suiteName: defaultsSuite)!, secrets: MemorySecretStore())
        config.providers = routes
        config.activeRoute = routes.first?.routeID
        config.preset = PermissionPreset.fullAccess.rawValue
        config.computerToolsEnabled = false
        let t = AppTransport(config: config, log: ConversationLog(dir: dir.appendingPathComponent("log", isDirectory: true)),
                             queueFile: dir.appendingPathComponent("task-queue.json"),
                             skillLocations: SkillLocations(home: dir, appSupport: dir.appendingPathComponent("support")),
                             vault: CredentialVault(directory: dir.appendingPathComponent("vault"), store: MemoryBlobStore()))
        t.retryPolicy = RetryPolicy(delay: { _ in 0.02 })
        transport = t
        return t
    }

    private func project() -> URL {
        let url = dir.appendingPathComponent("project", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 20, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { XCTFail("timed out waiting for: \(what)"); return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// Sends one chat message and waits for the main model's closing words; returns the tool results it saw.
    /// (`send` starts the run asynchronously, so "not running" is true before it begins — wait for the reply.)
    private func ask(_ text: String, until reply: String = "All done.") async throws -> (vm: SessionVM, toolResults: [String]) {
        transport.adoptProject(project())
        let vm = transport.newSession(cwd: project().path)
        transport.send(text, sessionID: vm.id)
        try await waitUntil("the chat to finish") {
            !vm.running && vm.entries.contains { entry in
                if case .message(let block) = entry.kind { return block.role == .assistant && block.text.contains(reply) }
                return false
            }
        }
        let results = FakeModelServer.seen.flatMap { $0.messages }.filter { $0["role"] == "tool" }.compactMap { $0["content"] }
        return (vm, results)
    }

    private func hosts() -> [String] { FakeModelServer.seen.map(\.host) }

    /// The main model asks for one subagent; every other request just answers.
    private nonisolated static func delegating(mainHost: String, task: String = "count the files",
                                   subagentAnswer: String = "There are 3 files.") -> @Sendable (SeenRequest, Int) -> FakeReply {
        { seen, _ in
            if seen.host == mainHost, seen.lastUser == "please scan", seen.fresh {
                return .toolCall("agent", #"{"description":"scan","prompt":"\#(task)"}"#)
            }
            if seen.lastUser == task { return .text(subagentAnswer) }
            return .text("All done.")
        }
    }

    // MARK: Tests

    func testASubagentRunsOnTheWorkerAndTheReportNamesTheServer() async throws {
        _ = makeTransport([route("Main", host: "main.test"), route("Worker", host: "worker.test", worker: true)])
        FakeModelServer.reset(Self.delegating(mainHost: "main.test"))
        let (_, results) = try await ask("please scan")

        let subagentRequests = FakeModelServer.seen.filter { $0.lastUser == "count the files" }
        XCTAssertEqual(subagentRequests.map(\.host), ["worker.test"], "the side task went to the other machine")
        XCTAssertFalse(hosts().filter { $0 == "main.test" }.isEmpty, "and the chat stayed on the main one")
        XCTAssertTrue(results.contains { $0.contains("Subagent 'scan' finished") && $0.contains("on Worker") }, "\(results)")
    }

    func testWithoutAWorkerTheSubagentSharesTheMainServerAndTheReportDoesNotNameOne() async throws {
        _ = makeTransport([route("Main", host: "main.test")])
        FakeModelServer.reset(Self.delegating(mainHost: "main.test"))
        let (_, results) = try await ask("please scan")

        XCTAssertEqual(Set(hosts()), ["main.test"])
        XCTAssertTrue(results.contains { $0.contains("Subagent 'scan' finished") && !$0.contains(" on Main") }, "\(results)")
    }

    func testAWorkerThatIsDownHandsItsTaskToTheMainServer() async throws {
        _ = makeTransport([route("Main", host: "main.test"), route("Worker", host: "worker.test", worker: true)])
        FakeModelServer.reset { seen, _ in
            if seen.host == "worker.test", seen.lastUser == "count the files" { return .http(503, "overloaded") }
            return Self.delegating(mainHost: "main.test")(seen, 0)
        }
        let (_, results) = try await ask("please scan")

        XCTAssertTrue(hosts().contains("worker.test"), "it tried the worker first")
        XCTAssertTrue(FakeModelServer.seen.contains { $0.host == "main.test" && $0.lastUser == "count the files" },
                      "and then did the work on the main server")
        XCTAssertTrue(results.contains { $0.contains("Subagent 'scan' finished") && $0.contains("on Main") && $0.contains("1 server failure") },
                      "the report says where it ran and that a server failed on the way: \(results)")
        let fleet = transport.fleet.snapshot()
        XCTAssertEqual(fleet.first { $0.label == "Worker" }?.healthy, false, "the dead worker is skipped for a while")
    }

    func testMakingAnotherRouteMainSendsTheChatThere() async throws {
        let t = makeTransport([route("Alpha", host: "alpha.test"), route("Beta", host: "beta.test", worker: true)])
        FakeModelServer.reset { _, _ in .text("hello") }
        t.config.makeMain(route("Beta", host: "beta.test").routeID)
        t.resetRouteCache()
        _ = try await ask("hi", until: "hello")
        XCTAssertEqual(Set(hosts().filter { $0 != "" }), ["beta.test"], "the conductor is Beta now: \(hosts())")
        XCTAssertEqual(t.workerRoutes.map(\.name), ["Alpha"], "Alpha kept helping")
        let snapshot = t.fleet.snapshot()
        XCTAssertEqual(snapshot.first { $0.isPrimary }?.label, "Beta")
        XCTAssertEqual(snapshot.filter { !$0.isPrimary }.map(\.label), ["Alpha"])
    }

    func testTheMainAgentIsToldWhichSubagentServersArePrivate() async throws {
        var spark = route("Spark 2", host: "spark2.local", worker: true)
        spark.baseURL = "http://192.168.1.43:8002/v1"
        _ = makeTransport([route("Main", host: "main.test"), spark, route("Kimi Code", host: "kimi.test", worker: true)])
        FakeModelServer.reset { _, _ in .text("All done.") }
        _ = try await ask("hi")
        let system = try XCTUnwrap(FakeModelServer.seen.first?.messages.first { $0["role"] == "system" }?["content"])
        // (The primary is listed too since it may take tasks when the others are busy: "all of them are private" must
        // hold for every place a task can end up.)
        XCTAssertTrue(system.contains("Subagent servers: Spark 2 (private), Kimi Code (not private), Main (not private)."), system)
        XCTAssertTrue(system.contains("Servers that aren't private must not receive sensitive data."))
        XCTAssertEqual(transport.fleet.servers.map(\.isPrivate), [false, true, false], "Main and Kimi Code are online services")
    }

    func testWithoutSubagentServersThereIsNoServerNote() async throws {
        _ = makeTransport([route("Main", host: "main.test")])
        FakeModelServer.reset { _, _ in .text("All done.") }
        _ = try await ask("hi")
        let system = try XCTUnwrap(FakeModelServer.seen.first?.messages.first { $0["role"] == "system" }?["content"])
        XCTAssertFalse(system.contains("Subagent servers:"))
    }

    // MARK: Subagents on the primary's own provider, or nowhere

    func testWithSubagentsOffTheirToolsAndTheirPartOfThePromptAreGoneAndComeBackWithTheSwitch() async throws {
        let tools = ["agent", "delegate", "agent_status", "agent_stop"]
        let t = makeTransport([route("Main", host: "main.test")])
        t.config.setSubagentWorker(route("Main", host: "main.test").routeID, false)
        FakeModelServer.reset { seen, _ in .text(seen.lastUser == "again" ? "Once more." : "All done.") }
        let (vm, _) = try await ask("hi")

        let first = try XCTUnwrap(FakeModelServer.seen.first { $0.lastUser == "hi" && !$0.tools.isEmpty })
        for tool in tools { XCTAssertFalse(first.tools.contains(tool), "\(tool) is not offered") }
        XCTAssertTrue(first.tools.contains("process_start") && first.tools.contains("queue_task"), "\(first.tools)")
        let off = try XCTUnwrap(first.messages.first { $0["role"] == "system" }?["content"])
        XCTAssertFalse(off.contains("`delegate`"), "and the prompt doesn't speak of what isn't there")
        XCTAssertFalse(off.contains("agent_type"))
        XCTAssertTrue(off.contains("`process_start`") && off.contains("`queue_task`"), "background work stays")

        // The same chat, with subagents allowed again: its next turn has them.
        t.config.setSubagentWorker(route("Main", host: "main.test").routeID, true)
        t.send("again", sessionID: vm.id)
        try await waitUntil("the second answer") {
            !vm.running && vm.entries.contains { entry in
                if case .message(let block) = entry.kind { return block.role == .assistant && block.text.contains("Once more.") }
                return false
            }
        }
        let second = try XCTUnwrap(FakeModelServer.seen.first { $0.lastUser == "again" && !$0.tools.isEmpty })
        for tool in tools { XCTAssertTrue(second.tools.contains(tool), "\(tool) is back") }
        XCTAssertTrue(second.messages.first { $0["role"] == "system" }?["content"]?.contains(AppTransport.parallelWork) ?? false)
    }

    func testTheChatIsToldWhenOnlyOneSubagentWorksAtATime() async throws {
        // A local server with one place: the prompt mustn't have its model hand out work to be faster.
        let t = makeTransport([route("Main", host: "main.test", parallel: 1)])
        FakeModelServer.reset { seen, _ in .text(seen.lastUser == "again" ? "Once more." : "All done.") }
        let (vm, _) = try await ask("hi")
        func prompt(_ asked: String) -> String? {
            FakeModelServer.seen.first { $0.lastUser == asked && $0.tools.contains("agent") }?
                .messages.first { $0["role"] == "system" }?["content"]
        }
        XCTAssertTrue(try XCTUnwrap(prompt("hi")).contains(AppTransport.oneSubagentAtATime))

        // Two at a time from now on: the same chat's next turn doesn't say so any more.
        t.config.setSubagentParallel(route("Main", host: "main.test").routeID, 2)
        t.send("again", sessionID: vm.id)
        try await waitUntil("the second answer") {
            !vm.running && vm.entries.contains { entry in
                if case .message(let block) = entry.kind { return block.role == .assistant && block.text.contains("Once more.") }
                return false
            }
        }
        XCTAssertFalse(try XCTUnwrap(prompt("again")).contains(AppTransport.oneSubagentAtATime))
    }

    func testThePrimarysOwnProviderTakesSubagentsAsItsSwitchSays() async throws {
        let main = route("Main", host: "main.test")
        let t = makeTransport([main])
        XCTAssertTrue(t.fleet.takesSubagents, "never chosen: a lone model runs its own subagents, as always")
        XCTAssertEqual(t.fleet.snapshot().map(\.maxParallel), [4])
        t.config.setSubagentParallel(main.routeID, 2)
        XCTAssertEqual(t.fleet.capacity, 2)

        t.config.setSubagentWorker(main.routeID, false)
        XCTAssertFalse(t.fleet.takesSubagents)
        XCTAssertEqual(t.fleet.snapshot().map(\.takesSubagents), [false], "still listed, never used")
        do {
            _ = try await t.fleet.acquire()
            XCTFail("a fleet that takes no subagents gave one a place")
        } catch {
            XCTAssertEqual(error.localizedDescription, AgentFleet.subagentsOff)
        }

        // Another provider that allows them is enough, and is the only one then.
        t.config.store(route("Other", host: "other.test", worker: true))
        XCTAssertTrue(t.fleet.takesSubagents)
        XCTAssertEqual(t.fleet.capacity, 2)
        XCTAssertEqual(t.subagentServerEntries.map(\.name), ["Other"], "the primary isn't among them")
    }

    func testSubagentsUseTheirOwnModelOnTheSameProviderAndTheChatKeepsItsOwn() async throws {
        var main = route("Main", host: "main.test")
        main.contextWindow = 100_000
        main.maxOutputTokens = 6_000
        main.reasoningEffort = "high"
        main.subagentModel = "small-model"
        let t = makeTransport([main])
        FakeModelServer.reset(Self.delegating(mainHost: "main.test"))
        FakeModelServer.models = #"{"data":[{"id":"stub-model","max_model_len":200000},{"id":"small-model","max_model_len":64000,"max_tokens":4000}]}"#
        let (_, results) = try await ask("please scan")

        XCTAssertTrue(results.contains { $0.contains("Subagent 'scan' finished") }, "\(results)")
        let side = FakeModelServer.seen.filter { $0.lastUser == "count the files" }
        XCTAssertEqual(side.map(\.model), ["small-model"])
        XCTAssertEqual(side.map(\.maxTokens), [4_000], "no more than that model writes, whatever the chat's may")
        XCTAssertEqual(Set(FakeModelServer.seen.filter { $0.lastUser == "please scan" }.map(\.model)), ["stub-model"])
        XCTAssertEqual(t.contextLimit(), 100_000, "the chat's window is its own")

        let lease = try await t.fleet.acquire()
        defer { lease.release() }
        XCTAssertEqual(lease.target.model, "small-model")
        XCTAssertEqual(lease.target.contextWindow, 64_000, "the server's figure for that model, not the window set for the chat's")
        let profile = try XCTUnwrap((lease.target.client as? any ProviderClient)?.profile)
        XCTAssertNil(profile.contextWindow)
        XCTAssertNil(profile.maxOutputTokens)
        XCTAssertNil(profile.reasoningEffort, "how the chat's model thinks is not how this one does")
        XCTAssertEqual(profile.baseURL, main.baseURL)
    }

    func testAWorkerCanUseAnotherModelForSubagentsToo() async throws {
        var worker = route("Worker", host: "worker.test", worker: true)
        worker.subagentModel = "small-model"
        let t = makeTransport([route("Main", host: "main.test"), worker])
        FakeModelServer.reset { _, _ in .text("All done.") }
        FakeModelServer.models = #"{"data":[{"id":"stub-model","max_model_len":200000},{"id":"vendor/small-model","max_model_len":32000}]}"#
        let lease = try await t.fleet.acquire()
        defer { lease.release() }
        XCTAssertEqual(lease.label, "Worker")
        XCTAssertEqual(lease.target.model, "vendor/small-model", "as the server lists it")
        XCTAssertEqual(lease.target.contextWindow, 32_000)
    }

    func testAServerThatServesOneModelIsFollowedWhateverModelSubagentsWereGiven() async throws {
        var main = route("Main", host: "main.test")
        main.subagentModel = "small-model"
        var worker = route("Worker", host: "worker.test", worker: true)
        worker.subagentModel = "small-model"
        let t = makeTransport([main, worker])
        FakeModelServer.reset { _, _ in .text("All done.") }
        let first = try await t.fleet.acquire(preferred: "Worker")
        defer { first.release() }
        XCTAssertEqual(first.label, "Worker")
        XCTAssertEqual(first.target.model, "stub-model")
        let second = try await t.fleet.acquire(preferred: "Main")
        defer { second.release() }
        XCTAssertEqual(second.target.model, "stub-model")
        XCTAssertEqual(second.target.contextWindow, 200_000)
    }

    func testTheAgentsCommandSaysWhereSubagentsRunOrHowToTurnThemOn() {
        let t = makeTransport([route("Main", host: "main.test"), route("Spare", host: "spare.test")])
        var text = t.agentServerLines().joined(separator: "\n")
        XCTAssertTrue(text.contains("Subagents run on Main, next to the chat, up to 4 at a time"), text)
        XCTAssertTrue(text.contains("0/4 busy"), text)
        XCTAssertTrue(text.contains("Not used for subagents: Spare."), text)

        t.config.setSubagentWorker(route("Main", host: "main.test").routeID, false)
        text = t.agentServerLines().joined(separator: "\n")
        XCTAssertTrue(text.contains("Subagents are off"), text)
        XCTAssertTrue(text.contains("Settings ▸ AI Models"), text)
        XCTAssertFalse(text.contains("0/4 busy"), text)
    }

    func testAServersLineSaysWhatHoldsItBack() {
        let main = route("Main", host: "main.test")
        let calm = FleetStatus(id: main.routeID, label: "Main", isPrimary: true, inFlight: 1, maxParallel: 4,
                               healthy: true, completed: 3, failed: 0)
        XCTAssertEqual(AppTransport.serverLine(calm, route: nil), "- 🖥 primary **Main** — 1/4 busy, 3 done")

        let until = Date().addingTimeInterval(90)
        let slowed = FleetStatus(id: main.routeID, label: "Main", isPrimary: true, inFlight: 1, maxParallel: 4,
                                 healthy: true, completed: 3, failed: 1, currentLimit: 2, restingUntil: until)
        let line = AppTransport.serverLine(slowed, route: main)
        XCTAssertTrue(line.contains("1 failed"), line)
        XCTAssertTrue(line.contains("2 at a time for now"), line)
        XCTAssertTrue(line.contains("no new subagents until \(until.formatted(date: .omitted, time: .shortened))"), line)

        let off = FleetStatus(id: main.routeID, label: "Main", isPrimary: true, inFlight: 0, maxParallel: 4,
                              healthy: true, completed: 0, failed: 0, takesSubagents: false)
        XCTAssertTrue(AppTransport.serverLine(off, route: main).contains("takes no subagents"))
        XCTAssertFalse(AppTransport.serverLine(off, route: main).contains("busy"))

        var plan = main
        plan.interactiveOnly = true
        XCTAssertTrue(AppTransport.serverLine(calm, route: plan).contains("not for the queue or a goal"))
        XCTAssertFalse(AppTransport.serverLine(calm, route: main).contains("not for the queue or a goal"))
    }

    func testTheFleetFollowsTheRoutesAsTheyChange() {
        let t = makeTransport([route("Main", host: "main.test"), route("Other", host: "other.test")])
        XCTAssertEqual(t.fleet.snapshot().map(\.label), ["Main"], "a spare is not in the fleet")
        t.config.setSubagentWorker(route("Other", host: "other.test").routeID, true)
        t.config.setSubagentParallel(route("Other", host: "other.test").routeID, 5)
        XCTAssertEqual(t.fleet.snapshot().map(\.label), ["Main", "Other"])
        XCTAssertEqual(t.fleet.snapshot().last?.maxParallel, 5)
        t.config.subagentsUsePrimary = false
        XCTAssertFalse(t.fleet.usePrimaryWhenWorkersBusy)
    }
}
