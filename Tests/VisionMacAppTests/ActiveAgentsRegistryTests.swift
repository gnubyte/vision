import XCTest
@testable import VisionMacApp
@testable import VisionHarnessCore

/// The sidebar's Active Agents registry reads what the chats already track, follows their changes without a
/// timer, and never refreshes faster than its interval.
@MainActor
final class ActiveAgentsRegistryTests: XCTestCase {
    private var dir: URL!
    private var defaultsSuite: String!
    private var transport: AppTransport!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("vision-active-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defaultsSuite = ThrowawayDefaults.suiteName("vision-active-tests")
        let config = AppConfig(defaults: UserDefaults(suiteName: defaultsSuite)!, secrets: MemorySecretStore())
        config.activate(.init(kind: .openAICompat, name: "stub", baseURL: "http://stub.test/v1", model: "stub-model"))
        transport = AppTransport(config: config, log: ConversationLog(dir: dir.appendingPathComponent("log", isDirectory: true)),
                                 queueFile: dir.appendingPathComponent("task-queue.json"),
                                 skillLocations: SkillLocations(home: dir, appSupport: dir.appendingPathComponent("support")),
                                 vault: CredentialVault(directory: dir.appendingPathComponent("vault"), store: MemoryBlobStore()))
    }

    override func tearDown() async throws {
        if let defaultsSuite { ThrowawayDefaults.remove(defaultsSuite) }
        PromptHistoryStore.waitForWrites()  // a prompt-history write still queued would put the folder back
        try? FileManager.default.removeItem(at: dir)
        transport = nil
    }

    private func sources(_ sessions: [SessionVM], queueTask: QueueTask? = nil) -> [ActiveAgentSource] {
        ActiveAgentsRegistry.sources(sessions: sessions, queueTask: { queueTask }, model: { _ in "m" },
                                     runningSince: { _, running in running ? Date(timeIntervalSince1970: 5) : nil })
    }

    func testIdleChatsAreSkippedAndRunningOnesDescribed() {
        let idle = SessionVM(id: "idle", title: "Idle", cwd: nil)
        let code = SessionVM(id: "code", title: "Code", cwd: "/tmp/p")
        code.historyBucket = .code
        code.running = true
        code.pendingGates = [GateVM(id: "g", name: "bash", detail: "rm")]
        let thread = SessionVM(id: "thread", title: "Agent", cwd: nil)
        thread.isAgent = true
        thread.running = true
        thread.goal = .init(text: "ship it", round: 2, started: Date(timeIntervalSince1970: 1))

        let result = sources([idle, code, thread])
        XCTAssertEqual(result.map(\.id), ["code", "thread"])
        XCTAssertEqual(result[0].place, .code)
        XCTAssertEqual(result[0].model, "m")
        XCTAssertTrue(result[0].waitingForPermission)
        XCTAssertEqual(result[0].phase, "Waiting for your permission")
        XCTAssertEqual(result[0].startedAt, Date(timeIntervalSince1970: 5), "no goal or phase: when it was first seen")
        XCTAssertEqual(result[1].place, .agentThread)
        XCTAssertEqual(result[1].startedAt, Date(timeIntervalSince1970: 1), "a goal's clock starts with the goal")
        XCTAssertEqual(result[1].phase, "Goal round 2")
    }

    /// A stopped turn keeps its phases; a later run that begins none (`/compact`) must not take its clock.
    func testAStaleTurnPhaseDoesNotSetTheClock() {
        let vm = SessionVM(id: "c", title: "Chat", cwd: nil)
        vm.running = true
        vm.turnPlanned = true
        let seen = Date(timeIntervalSince1970: 10_000)
        let watching = Date(timeIntervalSince1970: 1_000)
        func run(phaseStart: Date) -> ActiveAgentSource {
            var state = TurnPhaseState()
            state.beginPlanning(prompt: "p", kind: .openEnded, scope: 1, at: phaseStart)
            vm.turnPhase = state
            return ActiveAgentsRegistry.sources(sessions: [vm], queueTask: { nil }, model: { _ in nil },
                                                runningSince: { _, _ in seen }, watchingSince: watching)[0]
        }
        let stale = run(phaseStart: Date(timeIntervalSince1970: 100))
        XCTAssertEqual(stale.startedAt, seen, "the last turn's phase start is not this run's")
        XCTAssertEqual(stale.phase, "Working", "nor is its phase")
        let fresh = run(phaseStart: seen.addingTimeInterval(-1))
        XCTAssertEqual(fresh.startedAt, seen.addingTimeInterval(-1), "this turn's phases give its real start")
        XCTAssertEqual(fresh.phase, "Planning")
        // Already running when the registry began watching: any earlier start may be this turn's.
        let early = ActiveAgentsRegistry.sources(sessions: [vm], queueTask: { nil }, model: { _ in nil },
                                                 runningSince: { _, _ in watching }, watchingSince: watching)[0]
        XCTAssertEqual(early.startedAt, seen.addingTimeInterval(-1))
    }

    func testQueueTaskAndAutomationRunsAreRecognised() {
        let queued = SessionVM(id: "q", title: "Task", cwd: nil)
        queued.running = true
        let automation = SessionVM(id: "a", title: "⏰ Nightly", cwd: nil)
        automation.running = true
        var task = QueueTask(title: "Fix the build", details: "")
        task.sessionID = "q"

        let result = sources([queued, automation], queueTask: task)
        XCTAssertEqual(result[0].queueTaskTitle, "Fix the build")
        XCTAssertFalse(result[0].isAutomation)
        XCTAssertNil(result[1].queueTaskTitle)
        XCTAssertTrue(result[1].isAutomation)
    }

    func testAChatWhoseTurnEndedStillShowsItsRunningSubagents() {
        let vm = SessionVM(id: "c", title: "Chat", cwd: nil)
        vm.upsertAgent(AgentRun(id: "a1", description: "explore", agentType: "explore", isBackground: false, startedAt: .now))
        vm.upsertAgent(AgentRun(id: "a2", description: "done", agentType: "explore", isBackground: false,
                                startedAt: .now, status: .done))
        let result = sources([vm])
        XCTAssertEqual(result.count, 1)
        XCTAssertFalse(result[0].running)
        XCTAssertEqual(result[0].runs.map(\.id), ["a1"], "only running runs are carried")
    }

    /// Start and stop show up by themselves (observation, not a timer), no sooner than the interval allows.
    func testFollowsChangesAndThrottlesRefreshes() async throws {
        let vm = transport.newSession(cwd: nil, select: false)
        let registry = ActiveAgentsRegistry()
        registry.minimumInterval = 0.4
        registry.start(transport)
        XCTAssertEqual(registry.count, 0)

        vm.running = true
        // Within the interval of the first refresh: not yet.
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(registry.count, 0)
        try await waitUntil { registry.count == 1 }
        XCTAssertEqual(registry.agents.first?.sessionID, vm.id)
        XCTAssertEqual(registry.agents.first?.model, "stub-model")

        vm.running = false
        try await waitUntil { registry.count == 0 }

        registry.stop()
        vm.running = true
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(registry.count, 0, "a stopped registry no longer follows the chats")
    }

    private func waitUntil(_ condition: @escaping () -> Bool, timeout: TimeInterval = 3) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("timed out") }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    // MARK: A running chat keeps its own model when the main model changes

    /// Picking a model for another chat makes it the app-wide main route and forgets every chat's engine
    /// (`makeMain` + `resetRouteCache`, what `ModelPicker` does). A chat already running a turn must still be
    /// listed with the model its turn is on, not the new main model it isn't running on.
    func testARunningChatKeepsItsOwnModelWhenTheMainModelChanges() async throws {
        OpenAIClient.protocolClassesForTesting = [FakeModelServer.self]
        defer { OpenAIClient.protocolClassesForTesting = nil }
        // The first chat's turn stays in flight (a slow reply), so it is still listed when the main model changes.
        FakeModelServer.reset { _, _ in .slow(30, "Done.\nGOAL_COMPLETE") }
        let config = transport.config
        config.store(.init(kind: .openAICompat, name: "second", baseURL: "http://second.test/v1",
                           model: "second-model"))

        // A code-mode chat, mid-turn on the stub model (its engine built with it while it was the main route).
        let vm = transport.newSession(cwd: nil, select: false)
        vm.historyBucket = .code
        XCTAssertTrue(transport.send("hello", sessionID: vm.id))
        let registry = ActiveAgentsRegistry()
        registry.minimumInterval = 0.05
        registry.start(transport)
        defer { registry.stop() }
        // The turn's route is resolved (and remembered for the run) shortly after it starts; wait for it to show.
        try await waitUntil { self.transport.runningModel(for: vm.id) != nil }
        try await waitUntil { registry.count == 1 }
        XCTAssertEqual(registry.agents.first?.model, "stub-model")

        // Now the main model changes to the other chat's pick (the way the picker does it). The running chat's
        // engine is forgotten with every other chat's, but its turn's route is remembered: it keeps its own model.
        config.makeMain("second")
        transport.resetRouteCache()
        XCTAssertEqual(transport.runningModel(for: vm.id), "stub-model",
                       "the ongoing turn keeps the model it is running on")
        XCTAssertEqual(transport.modelInUse(for: vm.id), "stub-model")
        try await waitUntil { registry.agents.first?.model == "stub-model" }
        transport.stopAll()
    }

    /// The same answer through `modelInUse(for:)`: a running chat's own model wins over the active route's; with
    /// no turn in flight it falls back to the active route, as before. (The fake server answers every host's
    /// `/models` with the one stub id, so what a *new* turn on the other route resolves to isn't checked here —
    /// that the active route is what an idle chat is answered with is.)
    func testModelInUsePrefersTheRunningModelsOwnModel() async throws {
        OpenAIClient.protocolClassesForTesting = [FakeModelServer.self]
        defer { OpenAIClient.protocolClassesForTesting = nil }
        FakeModelServer.reset { _, _ in .slow(30, "Done.\nGOAL_COMPLETE") }
        let config = transport.config
        config.store(.init(kind: .openAICompat, name: "second", baseURL: "http://second.test/v1",
                           model: "second-model"))
        let vm = transport.newSession(cwd: nil, select: false)
        XCTAssertTrue(transport.send("hello", sessionID: vm.id))
        try await waitUntil { self.transport.runningModel(for: vm.id) != nil }
        config.makeMain("second")
        transport.resetRouteCache()
        XCTAssertEqual(transport.modelInUse(for: vm.id), "stub-model")
        transport.stopAll()
        // Nothing of this chat's is running now: the active route is the answer again — the route it is, which
        // the fake server serves as its one stub id.
        try await waitUntil { !vm.running }
        XCTAssertEqual(transport.modelInUse(for: vm.id), transport.activeModelID)
        XCTAssertEqual(transport.activeModelID, "stub-model")
    }
}
