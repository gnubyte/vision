import XCTest
@testable import VisionMacApp
@testable import VisionHarnessCore

/// The rule for when the model is asked about a chat's title, and how its answer is read.
final class ChatNamingRuleTests: XCTestCase {
    private let now = Date(timeIntervalSinceReferenceDate: 1_000_000)

    private func activity(turns: Int = 1, files: [String] = [], goal: Bool = false, plan: Bool = false) -> ChatNaming.Activity {
        var a = ChatNaming.Activity()
        a.turns = turns
        a.files = files
        a.goalCompleted = goal
        a.planCompleted = plan
        return a
    }

    private func decide(_ mode: ChatNamingMode = .keepUp, _ source: TitleSource = .auto, checked: TimeInterval?,
                        _ activity: ChatNaming.Activity) -> ChatNaming.Decision {
        ChatNaming.decide(mode: mode, source: source, lastChecked: checked.map { now.addingTimeInterval(-$0) },
                          activity: activity, now: now)
    }

    func testTheFirstReplyNamesTheChat() {
        XCTAssertEqual(decide(checked: nil, activity()), .name)
        XCTAssertEqual(decide(.firstReply, checked: nil, activity()), .name)
        XCTAssertEqual(decide(checked: nil, activity(turns: 0)), .none, "nothing to name it from yet")
    }

    func testOnlyAHarnessTitleIsEverTouched() {
        for source in [TitleSource.user, .fixed] {
            XCTAssertEqual(decide(.keepUp, source, checked: nil, activity()), .none)
            XCTAssertEqual(decide(.keepUp, source, checked: 3_600, activity(turns: 10, files: ["a.swift"], goal: true)), .none)
        }
    }

    func testOffNamesNothing() {
        XCTAssertEqual(decide(.off, checked: nil, activity()), .none)
        XCTAssertEqual(decide(.off, checked: 3_600, activity(turns: 9, files: ["a.swift"])), .none)
    }

    func testFromTheFirstReplyNamesOnce() {
        XCTAssertEqual(decide(.firstReply, checked: 3_600, activity(turns: 9, files: ["a.swift"], goal: true)), .none)
    }

    func testDriftNeedsThreeTurnsAndTenMinutes() {
        XCTAssertEqual(decide(checked: 3_600, activity(turns: 2)), .none, "two turns aren't enough")
        XCTAssertEqual(decide(checked: 9 * 60, activity(turns: 5)), .none, "nine minutes aren't enough")
        XCTAssertEqual(decide(checked: 10 * 60, activity(turns: 3)), .rename)
    }

    func testWorkThatChangesTheChatAsksAtOnce() {
        XCTAssertEqual(decide(checked: 5, activity(files: ["Parser.swift"])), .rename)
        XCTAssertEqual(decide(checked: 5, activity(goal: true)), .rename)
        XCTAssertEqual(decide(checked: 5, activity(plan: true)), .rename)
        XCTAssertEqual(decide(checked: 5, activity(turns: 0, files: ["Parser.swift"])), .none, "but only after a turn")
    }

    func testTheAnswerIsCleanedAndCheckedOrIgnored() {
        XCTAssertEqual(ChatNaming.read("\"Parser Refactor Plan\".", current: "x"), .title("Parser Refactor Plan"))
        XCTAssertEqual(ChatNaming.read("Title: **Login Bug Fix**", current: "x"), .title("Login Bug Fix"))
        XCTAssertEqual(ChatNaming.read("<think>hmm</think>Release Notes Draft", current: "x"), .title("Release Notes Draft"))
        XCTAssertEqual(ChatNaming.read("KEEP", current: "x"), .keep)
        XCTAssertEqual(ChatNaming.read(" keep. ", current: "x"), .keep)
        XCTAssertEqual(ChatNaming.read("parser refactor plan", current: "Parser Refactor Plan"), .keep, "the same title, any case")
        XCTAssertEqual(ChatNaming.read("Keep Docs Up To Date", current: "x"), .title("Keep Docs Up To Date"))
        XCTAssertEqual(ChatNaming.read("One\nTwo", current: "x"), .unusable)
        XCTAssertEqual(ChatNaming.read("ok", current: "x"), .unusable)
        XCTAssertEqual(ChatNaming.read(String(repeating: "word ", count: 14), current: "x"), .unusable)
        XCTAssertEqual(ChatNaming.read("Sorry, I can't help", current: "x"), .unusable)
        XCTAssertEqual(ChatNaming.read("", current: "x"), .unusable)
    }

    func testAnOldChatsTitleIsTheUsersUnlessItIsPlainlyTheHarnesss() {
        func source(_ title: String, _ first: String? = "fix the login bug in the auth module\nand its tests",
                    agent: Bool = false, person: Bool = false) -> TitleSource {
            ChatNaming.inferredSource(title: title, firstPrompt: first, isAgent: agent, hasPerson: person)
        }
        XCTAssertEqual(source("New chat"), .auto)
        XCTAssertEqual(source("fix the login bug in the auth module"), .auto, "the first-line working title")
        XCTAssertEqual(source("fix the login"), .auto)
        XCTAssertEqual(source("Agent", agent: true), .auto)
        XCTAssertEqual(source("🚀 Write parser tests"), .fixed)
        XCTAssertEqual(source("⏰ Morning digest"), .fixed)
        XCTAssertEqual(source("Ann", person: true), .fixed)
        XCTAssertEqual(source("Auth Module Login Fix"), .user, "may have been typed: never renamed")
        XCTAssertEqual(source("Q3 planning", nil), .user)
    }

    func testTheRequestCarriesWhatTheChatIsAboutAndIsTiny() {
        let context = ChatNaming.Context(currentTitle: "Login Bug Fix", prompts: ["one", "two", "three", "four"],
                                         reply: "Done.", files: ["Parser.swift"], goal: "ship it")
        let request = ChatNaming.request(context, canKeep: true, model: "m")
        XCTAssertEqual(request.maxTokens, 24)
        XCTAssertEqual(request.thinking, .off)
        XCTAssertTrue(request.tools.isEmpty)
        XCTAssertTrue(request.systemPrompt.contains("KEEP"))
        let text = request.messages.first?.content ?? ""
        for part in ["Current title: Login Bug Fix", "- two", "- four", "Done.", "Files changed: Parser.swift", "Goal: ship it"] {
            XCTAssertTrue(text.contains(part), part)
        }
        XCTAssertFalse(text.contains("- one"), "the last three prompts")
        XCTAssertFalse(ChatNaming.request(context, canKeep: false, model: "m").systemPrompt.contains("KEEP"))
    }
}

/// Chat names end to end, against the fake model server: named from the first reply, kept up with the chat, never
/// over a title the user typed (across a relaunch too), and the setting and the shield honoured.
@MainActor
final class ChatNamingHostTests: XCTestCase {
    private var dir: URL!
    private var defaultsSuite: String!
    private var config: AppConfig!
    private var transport: AppTransport!
    private var logDir: URL { dir.appendingPathComponent("log", isDirectory: true) }

    nonisolated private static let reply = "Here is a long enough reply about the parser and what changed in it."

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("vision-naming-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        OpenAIClient.protocolClassesForTesting = [FakeModelServer.self]
        FakeModelServer.reset { seen, _ in Self.isNaming(seen) ? .text("Parser Refactor Plan") : .text(Self.reply) }
        defaultsSuite = throwawaySuite("vision-naming-tests")
        config = AppConfig(defaults: ThrowawayDefaults.open(defaultsSuite), secrets: MemorySecretStore())
        config.activate(.init(kind: .openAICompat, name: "stub", baseURL: "http://stub.test/v1", model: "stub-model"))
        config.preset = PermissionPreset.fullAccess.rawValue
        config.computerToolsEnabled = false
        transport = makeTransport()
    }

    override func tearDown() async throws {
        transport?.stopAll()
        try? await Task.sleep(nanoseconds: 50_000_000)
        OpenAIClient.protocolClassesForTesting = nil
        ProviderClients.shield = nil
        PromptHistoryStore.waitForWrites()  // a prompt-history write still queued would put the folder back
        try? FileManager.default.removeItem(at: dir)
        transport = nil
        config = nil
    }

    private func makeTransport() -> AppTransport {
        let log = ConversationLog(dir: logDir)
        log.writeDelay = 0
        let t = AppTransport(config: config, log: log,
                             queueFile: dir.appendingPathComponent("task-queue.json"),
                             skillLocations: SkillLocations(home: dir, appSupport: dir.appendingPathComponent("support")),
                             vault: CredentialVault(directory: dir.appendingPathComponent("vault"), store: MemoryBlobStore()))
        t.retryPolicy = RetryPolicy(delay: { _ in 0.02 })
        t.namingIdleDelay = 0.02
        return t
    }

    nonisolated private static func isNaming(_ seen: SeenRequest) -> Bool {
        let system = seen.messages.first?["content"] ?? ""
        return system.contains("You name chat sessions") || system.contains("You keep chat session titles")
    }

    private var namingRequests: [SeenRequest] { FakeModelServer.seen.filter(Self.isNaming) }

    private func ask(_ text: String, in vm: SessionVM) async throws {
        let before = vm.entries.filter { $0.message?.role == .assistant }.count
        transport.send(text, sessionID: vm.id)
        try await waitUntil("a reply") { vm.entries.filter({ $0.message?.role == .assistant }).count > before && !vm.running }
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 10, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("timed out waiting for \(what)") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// Long enough for a naming request that was going to happen to have happened.
    private func settle() async throws { try await Task.sleep(nanoseconds: 300_000_000) }

    func testTheFirstReplyNamesTheChatAndTheNameIsKeptAsTheHarnesss() async throws {
        let vm = transport.newSession(cwd: nil)
        try await ask("can you look at the parser\nit is slow", in: vm)
        try await waitUntil("the model's name") { vm.title == "Parser Refactor Plan" }
        XCTAssertEqual(vm.titleSource, .auto)
        XCTAssertNotNil(vm.titleCheckedAt)
        let request = try XCTUnwrap(namingRequests.first)
        XCTAssertTrue(request.lastUser.contains("can you look at the parser"))
        XCTAssertTrue(request.lastUser.contains(Self.reply))
        transport.log.flush(wait: true)
        let stored = ConversationLog(dir: logDir).session(vm.id)
        XCTAssertEqual(stored?.title, "Parser Refactor Plan")
        XCTAssertEqual(stored?.titleSource, "auto")
        XCTAssertNotNil(stored?.titleCheckedAt)
    }

    func testKeepLeavesTheTitleAndANewFocusRenamesIt() async throws {
        transport.namingRule = .init(turnsBetween: 1, minimumInterval: 0)
        let vm = transport.newSession(cwd: nil)
        try await ask("look at the parser", in: vm)
        try await waitUntil("the first name") { vm.title == "Parser Refactor Plan" }
        let firstCheck = try XCTUnwrap(vm.titleCheckedAt)

        FakeModelServer.reset { seen, _ in Self.isNaming(seen) ? .text("KEEP") : .text(Self.reply) }
        try await ask("and its error messages", in: vm)
        try await waitUntil("the second look") { (vm.titleCheckedAt ?? firstCheck) > firstCheck }
        XCTAssertEqual(vm.title, "Parser Refactor Plan", "KEEP keeps it")
        let request = try XCTUnwrap(namingRequests.last)
        XCTAssertTrue(request.lastUser.contains("Current title: Parser Refactor Plan"))
        XCTAssertTrue(request.lastUser.contains("and its error messages"))

        FakeModelServer.reset { seen, _ in Self.isNaming(seen) ? .text("Release Notes Draft") : .text(Self.reply) }
        try await ask("now write the release notes", in: vm)
        try await waitUntil("the new name") { vm.title == "Release Notes Draft" }
        XCTAssertEqual(vm.titleSource, .auto)
    }

    func testABadAnswerLeavesTheTitle() async throws {
        FakeModelServer.reset { seen, _ in Self.isNaming(seen) ? .text("Sure!\nHere are some ideas") : .text(Self.reply) }
        let vm = transport.newSession(cwd: nil)
        try await ask("look at the parser", in: vm)
        try await waitUntil("the look") { vm.titleCheckedAt != nil }
        XCTAssertEqual(vm.title, "look at the parser", "the working title stands")
    }

    func testAManualRenameSurvivesARelaunchAndLaterTurns() async throws {
        let vm = transport.newSession(cwd: nil)
        transport.renameSession(vm.id, to: "My Own Name")
        try await ask("look at the parser", in: vm)
        try await settle()
        XCTAssertEqual(vm.title, "My Own Name")
        XCTAssertTrue(namingRequests.isEmpty)

        transport.stopAll()
        transport.log.flush(wait: true)
        transport = makeTransport()  // a relaunch: the same chat files, nothing in memory
        transport.namingRule = .init(turnsBetween: 1, minimumInterval: 0)
        let again = try XCTUnwrap(transport.sessions.first { $0.id == vm.id })
        XCTAssertEqual(again.titleSource, .user)
        try await ask("now the lexer", in: again)
        try await ask("and the tests", in: again)
        try await settle()
        XCTAssertEqual(again.title, "My Own Name")
        XCTAssertTrue(namingRequests.isEmpty, "a title the user typed is never asked about")
    }

    func testAnOldChatsTypedTitleIsLeftAloneAndItsWorkingTitleIsNamed() async throws {
        transport.stopAll()
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let rows = #"[{"seq":0,"kind":"user","text":"look at the parser","isError":false},{"seq":1,"kind":"assistant","text":"Sure.","isError":false}]"#
        try #"{"session":{"id":"typed","title":"Q3 Parser Work","updatedAt":1000},"items":\#(rows)}"#
            .write(to: logDir.appendingPathComponent("typed.json"), atomically: true, encoding: .utf8)
        try #"{"session":{"id":"prefix","title":"look at the parser","updatedAt":900},"items":\#(rows)}"#
            .write(to: logDir.appendingPathComponent("prefix.json"), atomically: true, encoding: .utf8)
        transport = makeTransport()
        let typed = try XCTUnwrap(transport.sessions.first { $0.id == "typed" })
        let prefix = try XCTUnwrap(transport.sessions.first { $0.id == "prefix" })
        XCTAssertNil(typed.titleSource, "an old file says nothing")
        XCTAssertEqual(transport.titleSource(of: typed), .user)
        XCTAssertEqual(transport.titleSource(of: prefix), .auto)

        try await ask("and the lexer", in: typed)
        try await ask("and the lexer", in: prefix)
        try await waitUntil("the working title named") { prefix.title == "Parser Refactor Plan" }
        try await settle()
        XCTAssertEqual(typed.title, "Q3 Parser Work")
        transport.log.flush(wait: true)
        XCTAssertEqual(ConversationLog(dir: logDir).session("typed")?.titleSource, "user", "worked out once, then kept")
    }

    func testOffNamesNothingButRenameWithAIStillDoes() async throws {
        config.chatNaming = .off
        let vm = transport.newSession(cwd: nil)
        try await ask("look at the parser", in: vm)
        try await settle()
        XCTAssertEqual(vm.title, "look at the parser")
        XCTAssertTrue(namingRequests.isEmpty)

        transport.renameSession(vm.id, to: "Typed")
        transport.renameWithAI(vm.id)
        try await waitUntil("the AI's name") { vm.title == "Parser Refactor Plan" }
        XCTAssertEqual(vm.titleSource, .auto, "Rename with AI hands the title back to the harness")
        XCTAssertEqual(ThrowawayDefaults.open(defaultsSuite).string(forKey: "chats.naming.v1"), "off")
        XCTAssertEqual(AppConfig(defaults: ThrowawayDefaults.open(defaultsSuite), secrets: MemorySecretStore()).chatNaming, .off)
    }

    func testNoNamingRequestWhileTheChatsTurnRuns() async throws {
        config.chatNaming = .off
        FakeModelServer.reset { seen, _ in Self.isNaming(seen) ? .text("Parser Refactor Plan") : .slow(0.5, Self.reply) }
        let vm = transport.newSession(cwd: nil)
        transport.send("look at the parser", sessionID: vm.id)
        try await waitUntil("the turn running") { vm.running }
        transport.renameWithAI(vm.id)
        while vm.running {
            XCTAssertTrue(namingRequests.isEmpty, "nothing beside the chat's own turn")
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try await waitUntil("the name after the turn") { vm.title == "Parser Refactor Plan" }
        XCTAssertEqual(namingRequests.count, 1, "one request per chat at a time")
    }

    func testAMaskedRouteSeesTheNamingRequestMaskedToo() async throws {
        ProviderClients.shield = ShieldPolicy()
        let vm = transport.newSession(cwd: nil)
        try await ask("Please email ann@example.com about the parser", in: vm)
        try await waitUntil("the name") { vm.title == "Parser Refactor Plan" }
        let request = try XCTUnwrap(namingRequests.first)
        XCTAssertFalse(request.messages.contains { ($0["content"] ?? "").contains("ann@example.com") },
                       "the naming request goes through the same shield as the chat's turns")
        XCTAssertTrue(request.lastUser.contains("⟦EMAIL_1⟧"))
    }

    func testARenameWhileRenameWithAIIsAskingStands() async throws {
        let vm = transport.newSession(cwd: nil)
        try await ask("look at the parser", in: vm)
        try await waitUntil("the first name") { vm.title == "Parser Refactor Plan" }
        FakeModelServer.reset { seen, _ in Self.isNaming(seen) ? .slow(0.4, "Lexer Cleanup Work") : .text(Self.reply) }
        transport.renameWithAI(vm.id)
        try await waitUntil("the request at the model") { !self.namingRequests.isEmpty }
        transport.renameSession(vm.id, to: "Mine Now")
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertEqual(vm.title, "Mine Now", "the title the user typed while the model thought stands")
        XCTAssertEqual(vm.titleSource, .user)
    }

    func testARouteMadeMaskedSinceTheLastTurnIsMaskedForNaming() async throws {
        config.chatNaming = .off
        var route = try XCTUnwrap(config.activeProvider)
        route.isPrivate = true
        config.activate(route)
        ProviderClients.shield = ShieldPolicy()
        let vm = transport.newSession(cwd: nil)
        try await ask("Please email ann@example.com about the parser", in: vm)
        // The route is no longer private: what goes to it is masked from now on, naming included.
        route.isPrivate = false
        config.activate(route)
        transport.renameWithAI(vm.id)
        try await waitUntil("the name") { vm.title == "Parser Refactor Plan" }
        let request = try XCTUnwrap(namingRequests.first)
        XCTAssertFalse(request.messages.contains { ($0["content"] ?? "").contains("ann@example.com") })
    }

    func testANamingRequestWaitsForTheChatToSettle() async throws {
        transport.namingIdleDelay = 0.6
        let vm = transport.newSession(cwd: nil)
        try await ask("look at the parser", in: vm)
        // The next message comes before the chat has been idle long enough: nothing is asked beside it.
        try await ask("and the lexer", in: vm)
        XCTAssertTrue(namingRequests.isEmpty, "a chat that carries on at once isn't asked about yet")
        try await waitUntil("the name once the chat settles") { vm.title == "Parser Refactor Plan" }
        XCTAssertEqual(namingRequests.count, 1)
    }

    func testARequestCutOffByTheNextTurnBacksOff() async throws {
        transport.namingRule = .init(turnsBetween: 1, minimumInterval: 0)
        transport.namingCancelBackoff = 2
        FakeModelServer.reset { seen, _ in Self.isNaming(seen) ? .slow(0.6, "Parser Refactor Plan") : .text(Self.reply) }
        let vm = transport.newSession(cwd: nil)
        try await ask("look at the parser", in: vm)
        try await waitUntil("the request at the model") { !self.namingRequests.isEmpty }
        // The user carries on while the model is still thinking about the name: the request is cut off...
        try await ask("and the lexer", in: vm)
        let cutOff = Date()
        try await ask("and the tests", in: vm)
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertLessThan(Date().timeIntervalSince(cutOff), 2, "still within the wait (the machine is very slow otherwise)")
        XCTAssertEqual(namingRequests.count, 1, "...and the chat isn't asked again on every turn for a while")
        XCTAssertEqual(vm.title, "look at the parser")

        // Once the wait is over, the next finished turn asks again (what the chat did meanwhile still counts).
        let rest = 2.1 - Date().timeIntervalSince(cutOff)
        if rest > 0 { try await Task.sleep(nanoseconds: UInt64(rest * 1_000_000_000)) }
        FakeModelServer.reset { seen, _ in Self.isNaming(seen) ? .text("Parser Refactor Plan") : .text(Self.reply) }
        try await ask("one more", in: vm)
        try await waitUntil("the name") { vm.title == "Parser Refactor Plan" }
    }

    func testFixedTitlesStay() async throws {
        transport.namingRule = .init(turnsBetween: 1, minimumInterval: 0)
        let vm = transport.newSession(cwd: nil)
        transport.renameSession(vm.id, to: "🚀 Write parser tests", source: .fixed)
        try await ask("look at the parser", in: vm)
        try await settle()
        XCTAssertEqual(vm.title, "🚀 Write parser tests")
        XCTAssertTrue(namingRequests.isEmpty)
    }
}
