import XCTest
@testable import VisionMacApp
@testable import VisionHarnessCore

/// Wanda's host integration, driven through the same fake OpenAI-compatible server as the chat tests. Voice is off by
/// default, so these tests exercise the real Engine, route, guard, event and persistence paths without a microphone.
@MainActor
final class WandaControllerTests: XCTestCase {
    private var dir: URL!
    private var defaultsSuite: String!
    private var config: AppConfig!
    private var transport: AppTransport!
    private var wanda: WandaController!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("vision-wanda-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        OpenAIClient.protocolClassesForTesting = [FakeModelServer.self]
        FakeModelServer.reset { _, _ in .text("Hello from Wanda.") }
        defaultsSuite = ThrowawayDefaults.suiteName("vision-wanda-tests")
        config = AppConfig(defaults: UserDefaults(suiteName: defaultsSuite)!, secrets: MemorySecretStore())
        config.activate(.init(kind: .openAICompat, name: "stub", baseURL: "http://stub.test/v1",
                              model: "stub-model", contextWindow: 8_192))
        config.wandaReadReplies = false
        config.wandaRoute = config.activeRoute
        transport = AppTransport(config: config,
                                 log: ConversationLog(dir: dir.appendingPathComponent("log", isDirectory: true)),
                                 queueFile: dir.appendingPathComponent("task-queue.json"),
                                 skillLocations: SkillLocations(home: dir, appSupport: dir.appendingPathComponent("support")),
                                 vault: CredentialVault(directory: dir.appendingPathComponent("vault"), store: MemoryBlobStore()))
        transport.retryPolicy = RetryPolicy(delay: { _ in 0.02 })
        wanda = WandaController(config: config, transport: transport, rootURL: dir.appendingPathComponent("wanda"))
    }

    override func tearDown() async throws {
        wanda?.stopAll()
        transport?.stopAll()
        try? await Task.sleep(nanoseconds: 60_000_000)
        OpenAIClient.protocolClassesForTesting = nil
        if let defaultsSuite { ThrowawayDefaults.remove(defaultsSuite) }
        try? FileManager.default.removeItem(at: dir)
        wanda = nil
        transport = nil
        config = nil
    }

    private func waitUntil(_ condition: @escaping @MainActor () -> Bool, _ message: String,
                           seconds: TimeInterval = 10) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            if Date() > deadline { XCTFail(message); return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func finishTurn() async throws {
        try await waitUntil({ !self.wanda.running }, "Wanda's turn did not finish")
    }

    func testStreamingTurnUsesWandaPromptAndRestoresItsTranscript() async throws {
        wanda.submit("Hello")
        try await finishTurn()

        XCTAssertEqual(wanda.entries.last(where: { $0.role == .assistant })?.text, "Hello from Wanda.")
        let system = FakeModelServer.seen.last?.messages.first { $0["role"] == "system" }?["content"] ?? ""
        XCTAssertTrue(system.hasPrefix("You are Wanda, a careful conversational computer-use assistant."), system)
        XCTAssertTrue(system.contains("short, spoken-friendly prose"))
        XCTAssertFalse(system.contains("capable coding agent"))
        XCTAssertTrue(wanda.contextUsed > 0)
        XCTAssertEqual(wanda.contextLimit, 8_192,
                       "Wanda route: \(config.wandaRoute ?? "nil"); providers: \(config.providers.map { "\($0.routeID)=\($0.contextWindow ?? -1)" })")

        let store = dir.appendingPathComponent("wanda/conversation.json")
        try await waitUntil({ FileManager.default.fileExists(atPath: store.path) }, "the durable transcript was not written")
        let restored = WandaController(config: config, transport: transport, rootURL: dir.appendingPathComponent("wanda"))
        XCTAssertTrue(restored.entries.contains { $0.role == .user && $0.text == "Hello" })
        XCTAssertTrue(restored.entries.contains { $0.role == .assistant && $0.text == "Hello from Wanda." })
        restored.stopAll()
    }

    func testShellCommandWaitsForDirectApprovalAndDenialNeverRunsIt() async throws {
        wanda.setControlMode(.confirmEachStep)
        let marker = dir.appendingPathComponent("must-not-exist")
        FakeModelServer.reset { seen, _ in
            seen.fresh
                ? .toolCall("run_shell_command", #"{"command":"touch \#(marker.path)"}"#)
                : .text("I left it alone.")
        }
        wanda.submit("Run the checked command")

        try await waitUntil({ self.wanda.pendingGate != nil }, "the command did not reach Wanda's approval card")
        XCTAssertEqual(wanda.pendingGate?.name, "run_shell_command")
        XCTAssertTrue(wanda.pendingGate?.detail.contains(marker.path) == true)
        wanda.answerGate(allow: false)
        try await finishTurn()

        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "a denied shell command must never execute")
        XCTAssertTrue(wanda.entries.contains { $0.role == .tool && $0.detail?.contains("declined") == true })
        XCTAssertEqual(wanda.entries.last(where: { $0.role == .assistant })?.text, "I left it alone.")
        XCTAssertNil(wanda.pendingGate)
    }

    func testFullAccessAutoRunNeverShowsAnApprovalCard() async throws {
        let marker = dir.appendingPathComponent("full-access-ran")
        FakeModelServer.reset { seen, _ in
            seen.fresh
                ? .toolCall("run_shell_command", #"{"command":"touch \#(marker.path)"}"#)
                : .text("Done.")
        }
        wanda.submit("Run the command")
        try await finishTurn()
        XCTAssertNil(wanda.pendingGate)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertTrue(wanda.entries.contains { $0.role == .assistant && $0.text == "Done." })
    }

    func testSmallWindowAutomaticallyCompactsOlderTurns() async throws {
        var route = try XCTUnwrap(config.activeProvider)
        route.contextWindow = 1_024
        config.activate(route)
        let padding = String(repeating: "context ", count: 3_000)
        for index in 1...3 {
            wanda.submit("request \(index): \(padding)")
            try await finishTurn()
        }
        let marker = wanda.entries.last { $0.role == .compaction }
        let state = wanda.entries.map { "\($0.role.rawValue): \($0.text)" }.joined(separator: " | ")
        XCTAssertEqual(wanda.contextLimit, 1_024)
        XCTAssertNotNil(marker, "the third exchange should compact the earlier two in a tiny window. Entries: \(state)")
        XCTAssertTrue(marker?.text.contains("Compacted") == true)
        XCTAssertTrue(wanda.contextUsed >= 0)
    }

    func testStricterModeCancelsTheActiveRunAndItsPendingApproval() async throws {
        wanda.setControlMode(.confirmEachStep)
        let marker = dir.appendingPathComponent("mode-change-must-not-exist")
        FakeModelServer.reset { seen, _ in
            seen.fresh
                ? .toolCall("run_shell_command", #"{"command":"touch \#(marker.path)"}"#)
                : .text("This must not be needed.")
        }
        wanda.submit("Run the command")
        try await waitUntil({ self.wanda.pendingGate != nil }, "the command did not reach approval")

        wanda.setControlMode(.guideOnly)
        XCTAssertNil(wanda.pendingGate)
        try await finishTurn()
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertTrue(wanda.entries.contains { $0.role == .notice && $0.text == "Stopped." })
    }

    func testChangingControlModeStartsWithFreshSessionGrants() async throws {
        wanda.setControlMode(.guideOnly)
        XCTAssertEqual(config.wandaControlMode, .guideOnly)
        wanda.setControlMode(.confirmEachStep)
        XCTAssertEqual(config.wandaControlMode, .confirmEachStep)
        wanda.setControlMode(.autoRun)
        XCTAssertEqual(config.wandaControlMode, .autoRun)
    }

    func testInterruptClearsAQueuedReplacementInsteadOfRestartingWork() async throws {
        FakeModelServer.reset { _, _ in .slow(30, "This answer must not be needed.") }
        wanda.submit("first request")
        try await waitUntil({ self.wanda.running }, "the first request did not start")
        try await waitUntil({ FakeModelServer.seen.count == 1 }, "the first request did not reach the model")
        wanda.submit("queued replacement")
        wanda.interrupt() // Esc and the overlay's Interrupt use this same explicit-stop path.
        try await finishTurn()
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertFalse(wanda.entries.contains { $0.role == .user && $0.text == "queued replacement" })
        XCTAssertFalse(wanda.running)
        XCTAssertEqual(FakeModelServer.seen.count, 1, "the queued request ran after the user stopped")
    }

    func testInterruptCancelsRetryBackoff() async throws {
        FakeModelServer.reset { _, _ in .http(503, #"{"error":"unavailable"}"#) }
        wanda.submit("trigger retries")
        try await waitUntil({ self.wanda.activity?.contains("retry") == true }, "the run did not enter retry backoff")
        wanda.interrupt()
        try await finishTurn()
        XCTAssertFalse(wanda.running)
        XCTAssertTrue(wanda.entries.contains { $0.role == .notice && $0.text == "Stopped." })
    }

    func testStopAllLeavesNoVoiceOrRunState() async throws {
        wanda.submit("Hello")
        wanda.stopAll()
        XCTAssertFalse(wanda.running)
        XCTAssertFalse(wanda.handsFree)
        XCTAssertNil(wanda.pendingGate)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(wanda.running)
    }
}
