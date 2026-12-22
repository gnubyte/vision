import XCTest
@testable import VisionMacApp
@testable import VisionHarnessCore

/// A plan whose terms allow only interactive use (the Qwen Coding Plan) never works unattended.
@MainActor
final class InteractiveOnlyTests: XCTestCase {
    private var dir: URL!
    private var defaultsSuite: String!
    private var transport: AppTransport!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("vision-interactive-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        OpenAIClient.protocolClassesForTesting = [FakeModelServer.self]
        FakeModelServer.reset { _, _ in .text("Done.\nGOAL_COMPLETE") }
        defaultsSuite = ThrowawayDefaults.suiteName("vision-interactive-tests")
        let config = AppConfig(defaults: UserDefaults(suiteName: defaultsSuite)!, secrets: MemorySecretStore())
        config.providers = [
            ProviderProfile(kind: .openAICompat, name: "Qwen Coding Plan", baseURL: "http://plan.test/v1", model: "stub-model",
                            interactiveOnly: true),
            ProviderProfile(kind: .openAICompat, name: "Spark", baseURL: "http://spark.test/v1", model: "stub-model"),
        ]
        config.activeRoute = config.providers[0].routeID
        config.preset = PermissionPreset.fullAccess.rawValue
        config.computerToolsEnabled = false
        transport = AppTransport(config: config, log: ConversationLog(dir: dir.appendingPathComponent("log", isDirectory: true)),
                                 queueFile: dir.appendingPathComponent("task-queue.json"),
                                 skillLocations: SkillLocations(home: dir, appSupport: dir.appendingPathComponent("support")),
                                 vault: CredentialVault(directory: dir.appendingPathComponent("vault"), store: MemoryBlobStore()))
        transport.retryPolicy = RetryPolicy(delay: { _ in 0.05 })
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

    private let refusal = "Qwen Coding Plan is for interactive use only under its plan's terms, so the queue won't run on it. Make another model primary for unattended work."

    func testTheQueueWontStartOnIt() {
        transport.queueAdd("Task A")
        transport.startQueue()
        XCTAssertFalse(transport.queueRunning)
        XCTAssertEqual(transport.banner, refusal)
        XCTAssertTrue(FakeModelServer.seen.isEmpty, "nothing was sent")
    }

    func testAGoalWontStartOnItButAnInteractiveChatDoes() async throws {
        let vm = transport.newSession(cwd: dir.path)
        transport.send("/goal build the thing", sessionID: vm.id)
        XCTAssertTrue(vm.entries.contains { $0.message?.text.hasPrefix("Qwen Coding Plan is for interactive use only") == true })
        XCTAssertTrue(FakeModelServer.seen.isEmpty)

        transport.send("hello", sessionID: vm.id)
        let deadline = Date().addingTimeInterval(10)
        while !vm.entries.contains(where: { $0.message?.role == .assistant }) {
            if Date() > deadline { return XCTFail("the chat never answered") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(FakeModelServer.seen.count, 1, "a chat with you is interactive")
    }

    func testWithAnotherPrimaryTheQueueRuns() async throws {
        transport.config.makeMain(transport.config.providers[1].routeID)
        let task = transport.queueAdd("Task A")
        transport.startQueue()
        XCTAssertTrue(transport.queueRunning)
        let deadline = Date().addingTimeInterval(15)
        while transport.queueRunning {
            if Date() > deadline { return XCTFail("the queue never finished") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(transport.queue.task(task.id)?.status, .complete)
    }

    func testUnattendedWorkUsesNoInteractiveOnlyBackupOrSubagentServer() async throws {
        let config = transport.config
        let plan = config.providers[0], spark = config.providers[1]
        config.makeMain(spark.routeID)
        config.setBackup(plan.routeID, true)
        config.setSubagentWorker(plan.routeID, true)
        transport.refreshFleet()

        XCTAssertEqual(transport.backupProfiles().map(\.name), ["Qwen Coding Plan"], "a chat with you may fall back to it")
        XCTAssertTrue(transport.backupProfiles(unattended: true).isEmpty, "unattended work may not")

        let ordinary = try await transport.fleet.acquire()
        XCTAssertEqual(ordinary.label, "Qwen Coding Plan", "a subagent from a chat with you runs on the worker")
        ordinary.release()
        transport.fleet.usePrimaryWhenWorkersBusy = false
        let unattended = try await transport.fleet.acquire(unattended: true)
        XCTAssertEqual(unattended.label, "Spark", "an unattended one keeps off it")
        unattended.release()
    }

    func testUnattendedWorkIsNotOfferedSubagentsItCouldNotUse() async throws {
        // The primary takes no subagents, and the only model that does is for interactive use: a chat with you has
        // them, a goal doesn't, so its model isn't sent after tools that can only refuse.
        let config = transport.config
        let plan = config.providers[0], spark = config.providers[1]
        config.makeMain(spark.routeID)
        config.setSubagentWorker(spark.routeID, false)
        config.setSubagentWorker(plan.routeID, true)
        transport.refreshFleet()
        let vm = transport.newSession(cwd: dir.path)

        transport.send("hello", sessionID: vm.id)
        let chat = try await requestOfTheTurn(in: vm, asking: "hello")
        XCTAssertTrue(chat.tools.contains("agent") && chat.tools.contains("delegate"), "\(chat.tools)")

        transport.send("/goal build the thing", sessionID: vm.id)
        let goal = try await requestOfTheTurn(in: vm, asking: "build the thing")
        for tool in AppTransport.subagentTools { XCTAssertFalse(goal.tools.contains(tool), "\(tool) is not offered") }
        XCTAssertTrue(goal.tools.contains("process_start"), "\(goal.tools)")
        let prompt = try XCTUnwrap(goal.messages.first { $0["role"] == "system" }?["content"])
        XCTAssertFalse(prompt.contains("`delegate`"), "and the prompt doesn't speak of them")
        XCTAssertFalse(prompt.contains("--- Subagent servers ---"))
    }

    /// The chat's first request that asks `text`, once the turn it belongs to is over.
    private func requestOfTheTurn(in vm: SessionVM, asking text: String) async throws -> SeenRequest {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if !vm.running, let request = FakeModelServer.seen.first(where: { $0.lastUser.contains(text) }) { return request }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        return try XCTUnwrap(nil as SeenRequest?, "no turn asked \(text), or it never ended")
    }

    func testAGoalStopsWhenThePrimaryBecomesInteractiveOnly() async throws {
        let config = transport.config
        config.makeMain(config.providers[1].routeID)
        let gate = DispatchSemaphore(value: 0)
        FakeModelServer.reset { _, _ in
            gate.wait()
            return .text("Working on it.")
        }
        let vm = transport.newSession(cwd: dir.path)
        transport.send("/goal build the thing", sessionID: vm.id)
        var deadline = Date().addingTimeInterval(10)
        while FakeModelServer.seen.isEmpty {
            if Date() > deadline { return XCTFail("the goal never started") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        // While round 1 runs, the user makes the Qwen Coding Plan the primary.
        config.makeMain(config.providers[0].routeID)
        gate.signal()
        deadline = Date().addingTimeInterval(10)
        while vm.running {
            if Date() > deadline { gate.signal(); return XCTFail("the goal kept going") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(FakeModelServer.seen.count, 1, "no second round on it")
        XCTAssertTrue(vm.entries.contains { $0.message?.text.hasPrefix("Qwen Coding Plan is for interactive use only") == true })
    }
}

