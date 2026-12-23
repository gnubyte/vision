import XCTest
import Observation
@testable import VisionMacApp
@testable import VisionHarnessCore

/// The host's side of keeping the window responsive while a chat starts and streams: batched delivery of a run's
/// events, fewer writes to what the views watch, and disk work kept off the main thread.
@MainActor
final class StreamingHostTests: XCTestCase {
    private var dir: URL!
    private var defaultsSuite: String!
    private var transport: AppTransport!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("vision-stream-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        OpenAIClient.protocolClassesForTesting = [FakeModelServer.self]
        FakeModelServer.reset { _, _ in .text("Hello there — a streamed reply.") }
        defaultsSuite = ThrowawayDefaults.suiteName("vision-stream-tests")
        let config = AppConfig(defaults: UserDefaults(suiteName: defaultsSuite)!, secrets: MemorySecretStore())
        config.activate(.init(kind: .openAICompat, name: "stub", baseURL: "http://stub.test/v1", model: "stub-model"))
        config.preset = PermissionPreset.workspaceWrite.rawValue
        config.computerToolsEnabled = false
        transport = AppTransport(config: config, log: ConversationLog(dir: dir.appendingPathComponent("log", isDirectory: true)),
                                 queueFile: dir.appendingPathComponent("task-queue.json"),
                                 skillLocations: SkillLocations(home: dir, appSupport: dir.appendingPathComponent("support")),
                                 vault: CredentialVault(directory: dir.appendingPathComponent("vault"), store: MemoryBlobStore()))
        transport.retryPolicy = RetryPolicy(delay: { _ in 0.02 })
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

    private func waitUntilIdle(_ vm: SessionVM, timeout: TimeInterval = 10) async {
        let deadline = Date().addingTimeInterval(timeout)
        try? await Task.sleep(nanoseconds: 20_000_000)
        while vm.running, Date() < deadline { try? await Task.sleep(nanoseconds: 20_000_000) }
    }

    func testTheWholeReplyIsOnScreenWhenTheTurnEnds() async throws {
        let vm = transport.newSession(cwd: nil)
        XCTAssertTrue(transport.send("hi", sessionID: vm.id))
        // Watch for the moment the turn ends: the reply must already be complete then.
        var textWhenDone: String?
        let deadline = Date().addingTimeInterval(10)
        try? await Task.sleep(nanoseconds: 20_000_000)
        while Date() < deadline {
            if !vm.running {
                textWhenDone = vm.entries.last(where: { $0.message?.role == .assistant })?.message?.text
                break
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(textWhenDone, "Hello there — a streamed reply.")
        XCTAssertEqual(vm.entries.filter { $0.message?.role == .assistant }.count, 1, "one bubble for one reply")
        XCTAssertNil(vm.streamingID)
    }

    func testStreamingTouchesUpdatedAtOnlyNowAndThen() {
        let vm = SessionVM(id: "s", title: "T", cwd: nil)
        vm.appendDelta("Hel")              // opens the bubble
        let opened = vm.updatedAt
        vm.updatedAt = opened.addingTimeInterval(-2)
        let recent = vm.updatedAt
        vm.appendDelta("lo")
        XCTAssertEqual(vm.updatedAt, recent, "a chunk a moment later leaves the sidebar alone")
        vm.updatedAt = opened.addingTimeInterval(-60)
        vm.appendDelta("!")
        XCTAssertGreaterThan(vm.updatedAt, opened.addingTimeInterval(-1), "a stale date is brought up to date")
        XCTAssertEqual(vm.entries.last?.message?.text, "Hello!")
    }

    func testClearingReasoningThatIsAlreadyClearChangesNothing() {
        let vm = SessionVM(id: "s", title: "T", cwd: nil)
        final class Flag: @unchecked Sendable { var raised = false }
        let notified = Flag()
        withObservationTracking {
            _ = vm.reasoningStarted
            _ = vm.reasoning
        } onChange: {
            notified.raised = true
        }
        vm.clearReasoning()
        XCTAssertFalse(notified.raised, "every streamed chunk clears the reasoning; with none, no view should hear of it")
        vm.appendReasoning("x")
        XCTAssertTrue(notified.raised)
    }

    func testReplayedTimelineMatchesTheRows() {
        let at = Date(timeIntervalSince1970: 1_700_000_000)
        func row(_ seq: Int, _ kind: String, _ text: String?, tool: String? = nil, arg: String? = nil,
                 error: Bool = false) -> LogItemRow {
            LogItemRow(sessionID: "s", seq: seq, kind: kind, text: text, toolName: tool, argSummary: arg,
                       output: tool == nil ? nil : "out", isError: error, at: at)
        }
        let entries = AppTransport.replayEntries([
            row(0, "user", "hi"),
            row(1, "tool", "read 3 lines", tool: "read_file", arg: "a.swift"),
            row(2, "assistant", "hello"),
            row(3, "compaction", "summary", arg: "4"),
            row(4, "notice", "note"),
            row(5, "error", "boom", error: true),
            row(6, "something-new", "ignored"),
        ])
        XCTAssertEqual(entries.count, 6)
        XCTAssertEqual(entries[0].message?.role, .user)
        XCTAssertEqual(entries[1].id, "log-1")
        XCTAssertEqual(entries[1].tool?.name, "read_file")
        XCTAssertEqual(entries[1].tool?.preview, "a.swift")
        XCTAssertEqual(entries[1].tool?.isOk, true)
        XCTAssertEqual(entries[2].message?.text, "hello")
        XCTAssertEqual(entries[3].compaction?.removed, 4)
        XCTAssertEqual(entries[4].message?.role, .notice)
        XCTAssertEqual(entries[5].message?.role, .error)
        XCTAssertTrue(entries.allSatisfy { $0.at == at })
    }

    func testTheLogIsWrittenOffTheMainThreadAndReadsBack() {
        let logDir = dir.appendingPathComponent("log2", isDirectory: true)
        let log = ConversationLog(dir: logDir)
        log.upsert(id: "chat", cwd: nil, title: "Chat", preset: nil)
        for i in 0..<200 {
            log.recordItem("chat", kind: "assistant", text: String(repeating: "word ", count: 200) + "\(i)",
                           toolName: nil, argSummary: nil, output: nil, isError: false)
        }
        log.flush(wait: true)
        let again = ConversationLog(dir: logDir)
        let items = again.loadItems("chat")
        XCTAssertEqual(items.count, 200)
        XCTAssertTrue(items.last?.text?.hasSuffix("199") ?? false)
    }

    func testADraftReadsBackBeforeItsFileIsWritten() async throws {
        transport.saveDraft("chat", "half a thought")
        XCTAssertEqual(transport.savedDraft("chat"), "half a thought")
        transport.saveDraft("chat", "")
        XCTAssertEqual(transport.savedDraft("chat"), "")
        transport.saveDraft("chat", "the final thought")
        // Once the writer has caught up, the file holds the newest draft.
        let deadline = Date().addingTimeInterval(5)
        let file = dir.appendingPathComponent("support/drafts/chat.txt")
        while Date() < deadline, (try? String(contentsOf: file, encoding: .utf8)) != "the final thought" {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(try? String(contentsOf: file, encoding: .utf8), "the final thought")
        XCTAssertEqual(transport.savedDraft("chat"), "the final thought")
    }

    func testADraftThatCannotBeWrittenIsNotLost() async throws {
        let support = dir.appendingPathComponent("support", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: support.appendingPathComponent("drafts"))
        try Data("in the way".utf8).write(to: support.appendingPathComponent("drafts"))
        transport.saveDraft("chat", "half a thought")
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, transport.banner == nil { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertNotNil(transport.banner, "the user is told")
        XCTAssertEqual(transport.savedDraft("chat"), "half a thought", "and this is the only copy")
        transport.saveDraft("chat", "")
        XCTAssertEqual(transport.savedDraft("chat"), "")
    }
}
