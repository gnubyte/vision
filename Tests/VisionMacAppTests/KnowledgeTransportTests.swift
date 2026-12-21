import XCTest
@testable import VisionMacApp
@testable import VisionHarnessCore

/// Teaching from a chat: an answer goes into the default pack with the question it answered; chats get the facts
/// that match each message.
@MainActor
final class KnowledgeTransportTests: XCTestCase {
    private var dir: URL!
    private var defaultsSuite: String!
    private var transport: AppTransport!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("vision-knowledge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defaultsSuite = ThrowawayDefaults.suiteName("vision-knowledge-tests")
        let config = AppConfig(defaults: UserDefaults(suiteName: defaultsSuite)!, secrets: MemorySecretStore())
        config.activate(.init(kind: .openAICompat, name: "stub", baseURL: "http://stub.test/v1", model: "stub-model"))
        config.knowledgeFolder = dir.appendingPathComponent("packs").path
        transport = AppTransport(config: config, log: ConversationLog(dir: dir.appendingPathComponent("log", isDirectory: true)),
                                 queueFile: dir.appendingPathComponent("task-queue.json"),
                                 skillLocations: SkillLocations(home: dir, appSupport: dir.appendingPathComponent("support")),
                                 vault: CredentialVault(directory: dir.appendingPathComponent("vault"), store: MemoryBlobStore()))
    }

    override func tearDown() async throws {
        if let defaultsSuite { ThrowawayDefaults.remove(defaultsSuite) }
        PromptHistoryStore.waitForWrites()
        try? FileManager.default.removeItem(at: dir)
        transport = nil
    }

    func testTurnsBeforeAnAnswer() {
        let transcript: [LLMMessage] = [
            .user("make the player jump"),
            LLMMessage(role: .assistant, content: "", toolCalls: [ToolCall(id: "1", name: "read_file", arguments: "{}")]),
            LLMMessage(role: .tool, content: "extends CharacterBody2D", toolCallID: "1", name: "read_file"),
            .assistant("Use velocity.y = JUMP_VELOCITY."),
            .user("thanks"),
        ]
        let turns = AppTransport.turnsBefore(answer: " Use velocity.y = JUMP_VELOCITY. ", in: transcript)
        XCTAssertEqual(turns, [["user", "make the player jump"]], "tool steps are left out; the question is kept")
        XCTAssertNil(AppTransport.turnsBefore(answer: "something never said", in: transcript))
    }

    func testTeachAnswerAddsABehaviourToTheDefaultPack() throws {
        let vm = transport.newSession(cwd: nil, select: false)
        vm.entries = [ChatEntry(kind: .message(MessageBody(role: .user, text: "how do I jump?"))),
                      ChatEntry(kind: .message(MessageBody(role: .assistant, text: "Set velocity.y, then move_and_slide().")))]
        let note = transport.teachAnswer("Set velocity.y, then move_and_slide().", sessionID: vm.id)
        XCTAssertTrue(note.hasPrefix("Taught"), note)
        let pack = try XCTUnwrap(KnowledgePacks.find("My Knowledge", roots: transport.config.knowledgeRoots))
        let b = try XCTUnwrap(pack.behaviours().first)
        XCTAssertEqual(b["accepted"] as? String, "Set velocity.y, then move_and_slide().")
        XCTAssertEqual(b["turns"] as? [[String]], [["user", "how do I jump?"]])
        XCTAssertEqual((b["source"] as? [String: Any])?["ref"] as? String, vm.id)
        // Twice is once.
        XCTAssertTrue(transport.teachAnswer("Set velocity.y, then move_and_slide().", sessionID: vm.id).contains("already"))
    }

    func testTeachCommandAddsAConfirmedFact() throws {
        let vm = transport.newSession(cwd: nil, select: false)
        transport.teachCommand("The game is called Moss.", vm: vm)
        let pack = try XCTUnwrap(KnowledgePacks.find("My Knowledge", roots: transport.config.knowledgeRoots))
        XCTAssertEqual(pack.facts().map { $0["statement"] as? String }, ["The game is called Moss."])
    }

    func testChatsGetMatchingFacts() throws {
        let pack = try KnowledgePacks.create(name: "Game", roots: transport.config.knowledgeRoots)
        try pack.addFacts([["statement": "The game is called Moss.", "subject": "game"]], by: "user")
        try pack.addFacts([["statement": "Proposed only: the studio is Fern.", "subject": "studio"]], by: "teacher")
        let vm = transport.newSession(cwd: nil, select: false)
        let block = transport.knowledgeContext(for: vm, text: "what is the game called?")
        XCTAssertTrue(block.contains("Known facts (pack Game):\n- The game is called Moss."), block)
        XCTAssertFalse(transport.knowledgeContext(for: vm, text: "who is the studio?").contains("Fern"), "proposed facts aren't served")
        XCTAssertEqual(transport.knowledgeContext(for: vm, text: "(Automatic — not from the user.) game"), "")
        transport.config.knowledgeInChats = false
        XCTAssertEqual(transport.knowledgeContext(for: vm, text: "what is the game called?"), "")
    }
}
