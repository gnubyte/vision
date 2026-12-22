import XCTest
@testable import VisionMacApp
@testable import VisionHarnessCore

/// The arguments that start a background agent.
private let inBackground = #"{"description":"look","prompt":"Look around","run_in_background":true}"#

private extension SeenRequest {
    /// It came from a subagent, not from the chat itself.
    var fromSubagent: Bool { messages.first?["content"]?.hasPrefix("You are a focused subagent") == true }
    /// How many tool calls the conversation holds so far.
    var toolResults: Int { messages.filter { $0["role"] == "tool" }.count }
}

/// How a turn ends, against the fake model server: what the chat and its plan card say when the work stopped before it
/// was done, and when background agents that finished start the chat again.
@MainActor
final class TurnEndHostTests: XCTestCase {
    private var dir: URL!
    private var defaultsSuite: String!
    private var config: AppConfig!
    private var transport: AppTransport!
    private var project: URL { dir.appendingPathComponent("site", isDirectory: true) }

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("vision-ends-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        OpenAIClient.protocolClassesForTesting = [FakeModelServer.self]
        FakeModelServer.reset { _, _ in .text("Hello.") }
        defaultsSuite = ThrowawayDefaults.suiteName("vision-ends-tests")
        config = AppConfig(defaults: UserDefaults(suiteName: defaultsSuite)!, secrets: MemorySecretStore())
        config.activate(.init(kind: .openAICompat, name: "stub", baseURL: "http://stub.test/v1", model: "stub-model"))
        config.preset = PermissionPreset.fullAccess.rawValue
        config.computerToolsEnabled = false
        config.chatNaming = .off
        config.gitAutoSync = false
        transport = AppTransport(config: config, log: ConversationLog(dir: dir.appendingPathComponent("log", isDirectory: true)),
                                 queueFile: dir.appendingPathComponent("task-queue.json"),
                                 skillLocations: SkillLocations(home: dir, appSupport: dir.appendingPathComponent("support", isDirectory: true)),
                                 vault: CredentialVault(directory: dir.appendingPathComponent("vault"), store: MemoryBlobStore()))
        transport.retryPolicy = RetryPolicy(delay: { _ in 0.02 })
        transport.goalErrorBackoff = { _ in 0.02 }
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

    private func notes(_ vm: SessionVM) -> String {
        vm.entries.compactMap { $0.message.flatMap { $0.role == .notice || $0.role == .error ? $0.text : nil } }.joined(separator: "\n")
    }

    /// Idle, with `text` among the agent's replies.
    private func replied(_ text: String, in vm: SessionVM) -> Bool {
        !vm.running && vm.entries.contains { $0.message?.role == .assistant && $0.message?.text == text }
    }

    /// How often the chat has carried on by itself after its background agents.
    private func automaticTurns(_ vm: SessionVM) -> Int {
        vm.entries.filter { $0.message?.role == .user && $0.message?.text.hasPrefix("🤖 Background agents finished") == true }.count
    }

    /// How often the chat has said that background agents finished and the user should reply.
    private func askedToReply(_ vm: SessionVM) -> Int {
        notes(vm).components(separatedBy: "Background agents finished — reply to continue.").count - 1
    }

    /// The chat starts one background agent, which finds it after `seconds`, and then says `last`, however often it is
    /// asked.
    private func lookInBackground(for seconds: TimeInterval = 1, then last: String) {
        FakeModelServer.reset { seen, _ in
            if seen.fromSubagent { return .slow(seconds, "Found it.") }
            return seen.toolResults == 0 ? .toolCall("agent", inBackground) : .text(last)
        }
    }

    /// Its background agents finish, and the chat asks the user to reply, once, instead of carrying on.
    private func waitsForTheUser(_ vm: SessionVM, file: StaticString = #filePath, line: UInt = #line) async throws {
        try await waitUntil("the question") { !vm.running && askedToReply(vm) > 0 }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertFalse(vm.running, file: file, line: line)
        XCTAssertEqual(automaticTurns(vm), 0, file: file, line: line)
        XCTAssertEqual(askedToReply(vm), 1, file: file, line: line)
    }

    /// What the plan card says last, for a turn that didn't get to its results; and how the prompt's row ended.
    private func endedEarly(_ vm: SessionVM) -> String? {
        guard let state = vm.turnPhase, state.phase != .results else { return nil }
        XCTAssertEqual(transport.promptHistory.records(inChat: vm.id).last?.outcome, .stopped)
        return state.steps.last?.text
    }

    // MARK: Work that stopped before it was done

    func testATurnThatStopsAtTheCapIsNotCalledFinished() async throws {
        config.turnStepCap = 2
        FakeModelServer.reset { seen, _ in .toolCall("glob", #"{"pattern":"step-\#(seen.toolResults).*"}"#) }
        let vm = transport.newSession(cwd: project.path)
        transport.send("look around", sessionID: vm.id)
        try await waitUntil("the pause") { !vm.running && notes(vm).contains("Paused after 2 steps") }
        XCTAssertEqual(endedEarly(vm), "Paused at the turn cap.")
    }

    func testATurnThatOnlyRepeatsItselfIsNotCalledFinished() async throws {
        // The same look at the same folder works every time, and never says anything new.
        FakeModelServer.reset { _, _ in .toolCall("list_directory", #"{"path":"."}"#) }
        let vm = transport.newSession(cwd: project.path)
        transport.send("look around", sessionID: vm.id)
        try await waitUntil("the stop", timeout: 60) {
            !vm.running && notes(vm).contains("the same calls kept giving the same result")
        }
        XCTAssertEqual(endedEarly(vm), "Stopped: the same calls kept giving the same result.")
    }

    func testAReplyThatKeepsHittingTheOutputLimitSaysSo() async throws {
        FakeModelServer.reset { _, _ in .cutOff("And then there is one more thing") }
        let vm = transport.newSession(cwd: project.path)
        transport.send("tell me everything", sessionID: vm.id)
        try await waitUntil("the note") { !vm.running && notes(vm).contains("output limit several times in a row") }
        XCTAssertTrue(notes(vm).contains("Say “continue” to carry on."))
        XCTAssertEqual(FakeModelServer.seen.count, FollowThrough.maxCutOffInARow + 1)
        XCTAssertEqual(endedEarly(vm), "Stopped short: the reply hit the model's output limit.")
    }

    func testAnAgentThatOnlyAnnouncesItsNextStepSaysSo() async throws {
        FakeModelServer.reset { _, _ in .text("Let me look at the project first:") }
        let vm = transport.newSession(cwd: project.path)
        transport.send("tidy the notes", sessionID: vm.id)
        try await waitUntil("the note") {
            !vm.running && notes(vm).contains("The agent said what it would do next but didn't do it. Say “continue” to carry on.")
        }
        XCTAssertEqual(FakeModelServer.seen.count, FollowThrough.maxInARow + 1)
        XCTAssertEqual(endedEarly(vm), "Stopped short: the agent said what it would do next but didn't do it.")

        // A turn that does finish is called that, as before.
        FakeModelServer.reset { _, _ in .text("The notes are tidy.") }
        transport.send("continue", sessionID: vm.id)
        try await waitUntil("the reply") { replied("The notes are tidy.", in: vm) }
        XCTAssertEqual(vm.turnPhase?.phase, .results)
    }

    func testAModelThatStopsAnsweringInTheMiddleOfTheWorkSaysSo() async throws {
        FakeModelServer.reset { seen, _ in seen.toolResults == 0 ? .toolCall("glob", #"{"pattern":"*.txt"}"#) : .text("") }
        let vm = transport.newSession(cwd: project.path)
        transport.send("tidy the notes", sessionID: vm.id)
        try await waitUntil("the note") {
            !vm.running && notes(vm).contains("The model stopped answering in the middle of the work. Say “continue” to carry on.")
        }
        XCTAssertEqual(FakeModelServer.seen.count, 1 + FollowThrough.maxInARow + 1, "asked again before it gave up")
        XCTAssertEqual(endedEarly(vm), "Stopped short: the model stopped answering in the middle of the work.")
    }

    func testInAGoalTheNextRoundFollowsWithoutANote() async throws {
        FakeModelServer.reset { _, request in
            request <= FollowThrough.maxInARow + 1 ? .text("Let me look at the project first:") : .text("All tidy.\nGOAL_COMPLETE")
        }
        let vm = transport.newSession(cwd: project.path)
        transport.send("/goal tidy the notes", sessionID: vm.id)
        try await waitUntil("the goal") { !vm.running && notes(vm).contains("✅ Goal complete after 2 rounds") }
        XCTAssertFalse(notes(vm).contains("Say “continue”"))
        XCTAssertEqual(vm.turnPhase?.phase, .results)
    }

    func testAGoalThatNeedsTheUserIsNotCalledFinished() async throws {
        FakeModelServer.reset { _, _ in .text("GOAL_BLOCKED: which colour?") }
        let vm = transport.newSession(cwd: project.path)
        transport.send("/goal paint the door", sessionID: vm.id)
        try await waitUntil("the question") { !vm.running && notes(vm).contains("⏸ Goal paused") }
        XCTAssertEqual(endedEarly(vm), "Paused — the agent needs you: which colour?")
    }

    // MARK: Background agents that finished

    /// The chat hands out one background agent after another until `waves` have been started, then says it is done. Each
    /// brings something new (another number alone wouldn't be), unless `agents` says how they end: it gets the number
    /// of the request. An agent takes a second longer than the chat's last reply, so that the chat is idle by then.
    private func handOut(_ waves: Int, lastReplyTakes seconds: TimeInterval = 0,
                         agents: (@Sendable (Int) -> FakeReply)? = nil) {
        FakeModelServer.reset { seen, request in
            if seen.fromSubagent {
                if let agents { return agents(request) }
                return .slow(seconds + 1, "Nothing in room " + String(repeating: "I", count: request) + ".")
            }
            // (Not fresh: it answers the call that has just started one.)
            guard seen.fresh else { return .slow(seconds, "Started one.") }
            return seen.toolResults < waves ? .toolCall("agent", inBackground) : .text("All in.")
        }
    }

    func testWithoutACapAChatCarriesOnUntilItIsDone() async throws {
        handOut(6)
        let vm = transport.newSession(cwd: project.path)
        transport.send("look everywhere", sessionID: vm.id)
        try await waitUntil("the last report", timeout: 60) { replied("All in.", in: vm) }
        XCTAssertGreaterThan(automaticTurns(vm), AppTransport.maxAutoContinuations)
        XCTAssertEqual(askedToReply(vm), 0)
    }

    func testWithACapItCarriesOnAFewTimesAndThenAsks() async throws {
        config.turnStepCap = 50
        handOut(20)
        let vm = transport.newSession(cwd: project.path)
        transport.send("look everywhere", sessionID: vm.id)
        try await waitUntil("the question", timeout: 60) { !vm.running && askedToReply(vm) > 0 }
        XCTAssertEqual(automaticTurns(vm), AppTransport.maxAutoContinuations)
        XCTAssertEqual(askedToReply(vm), 1)
    }

    func testAgentsThatKeepFailingAreFollowedAFewTimesOnly() async throws {
        XCTAssertNil(config.turnStepCap)
        handOut(20, agents: { _ in .slowHTTP(1, 400, #"{"error":{"message":"bad request","code":400}}"#) })
        let vm = transport.newSession(cwd: project.path)
        transport.send("look everywhere", sessionID: vm.id)
        try await waitUntil("the question", timeout: 60) { !vm.running && askedToReply(vm) > 0 }
        XCTAssertTrue(vm.backgroundJobs.allSatisfy { $0.status == .failed })
        XCTAssertEqual(automaticTurns(vm), AppTransport.maxAutoContinuations)
        XCTAssertEqual(askedToReply(vm), 1)
    }

    func testAgentsThatSayTheSameAreFollowedAFewTimesOnly() async throws {
        handOut(20, agents: { .slow(1, "Nothing there after \($0) s.") })
        let vm = transport.newSession(cwd: project.path)
        transport.send("look everywhere", sessionID: vm.id)
        try await waitUntil("the question", timeout: 60) { !vm.running && askedToReply(vm) > 0 }
        XCTAssertEqual(automaticTurns(vm), 1 + AppTransport.maxAutoContinuations, "the first report was news")
        XCTAssertEqual(askedToReply(vm), 1)
    }

    func testAMessageSentWhileItWorksCountsAsTheUserBeingThere() async throws {
        config.turnStepCap = 50
        handOut(6, lastReplyTakes: 1)
        let vm = transport.newSession(cwd: project.path)
        transport.send("look everywhere", sessionID: vm.id)
        try await waitUntil("the last turn it may take by itself", timeout: 60) {
            vm.running && automaticTurns(vm) == AppTransport.maxAutoContinuations
        }
        XCTAssertTrue(transport.steer("keep going", sessionID: vm.id))
        try await waitUntil("the last report", timeout: 60) { replied("All in.", in: vm) }
        XCTAssertEqual(askedToReply(vm), 0)
    }

    func testAnAgentThatFinishesDuringTheLastReplyStartsTheChatAgain() async throws {
        // On the last step a turn may take, a report can't be handed over any more: no reply would follow it.
        config.turnStepCap = 2
        FakeModelServer.reset { seen, _ in
            if seen.fromSubagent { return .slow(0.5, "Found it.") }
            if seen.lastUser.contains("Your background agents finished") { return .text("It was found.") }
            return seen.fresh ? .toolCall("agent", inBackground) : .slow(1.5, "Started one.")
        }
        let vm = transport.newSession(cwd: project.path)
        transport.send("look for it", sessionID: vm.id)
        try await waitUntil("the chat to carry on") { replied("It was found.", in: vm) }
        XCTAssertEqual(automaticTurns(vm), 1)
        XCTAssertTrue(FakeModelServer.seen.contains { !$0.fromSubagent && $0.lastUser.contains("Found it.") })
    }

    func testAPausedChatWaitsForTheUserWhenItsAgentsFinish() async throws {
        config.turnStepCap = 2
        FakeModelServer.reset { seen, _ in
            if seen.fromSubagent { return .slow(1, "The leak is in the parser.") }
            switch seen.toolResults {
            case 0: return .toolCall("agent", inBackground)
            case 1: return .toolCall("glob", #"{"pattern":"*.leak"}"#)
            default: return .text("Fixed the leak.")
            }
        }
        let vm = transport.newSession(cwd: project.path)
        transport.send("find the leak", sessionID: vm.id)
        try await waitUntil("the note") { askedToReply(vm) > 0 }
        XCTAssertTrue(notes(vm).contains("Paused after 2 steps"))
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertFalse(vm.running, "how to go on is the user's to say")
        XCTAssertEqual(automaticTurns(vm), 0)
        XCTAssertEqual(askedToReply(vm), 1)

        // The report goes with the user's next message.
        transport.send("continue", sessionID: vm.id)
        try await waitUntil("the rest") { replied("Fixed the leak.", in: vm) }
        XCTAssertTrue(FakeModelServer.seen.last?.allUserText.contains("The leak is in the parser.") == true)
    }

    func testAGoalThatNeedsTheUserWaitsWhenItsAgentsFinish() async throws {
        lookInBackground(then: "GOAL_BLOCKED: which colour?")
        let vm = transport.newSession(cwd: project.path)
        transport.send("/goal paint the door", sessionID: vm.id)
        try await waitUntil("the pause") { !vm.running && notes(vm).contains("⏸ Goal paused") }
        try await waitsForTheUser(vm)
        XCTAssertEqual(FakeModelServer.seen.filter { !$0.fromSubagent }.count, 2, "nor is the report put to the model")
    }

    func testATurnThatOnlyAnnouncedItsNextStepWaitsWhenItsAgentsFinish() async throws {
        lookInBackground(for: 2, then: "Let me look at the project first:")
        let vm = transport.newSession(cwd: project.path)
        transport.send("tidy the notes", sessionID: vm.id)
        try await waitsForTheUser(vm)
        XCTAssertTrue(notes(vm).contains("The agent said what it would do next but didn't do it."))
    }

    func testCompactingLeavesAPausedChatPaused() async throws {
        lookInBackground(for: 3, then: "Let me look at the project first:")
        let vm = transport.newSession(cwd: project.path)
        transport.send("tidy the notes", sessionID: vm.id)
        try await waitUntil("the pause") { !vm.running && notes(vm).contains("but didn't do it") }
        FakeModelServer.reset { _, _ in .text("The notes are still to be tidied.") }
        XCTAssertTrue(transport.send("/compact", sessionID: vm.id))
        try await waitUntil("the summary") { !vm.running && notes(vm).contains("Compacted ") }
        try await waitsForTheUser(vm)
    }

    func testCompactingAfterAStopDoesNotStartTheWorkAgain() async throws {
        // The agent finishes while the chat is writing, which the user then stops: its report is still waiting.
        FakeModelServer.reset { seen, _ in
            if seen.fromSubagent { return .text("Found it.") }
            return seen.toolResults == 0 ? .toolCall("agent", inBackground) : .slow(30, "Started one.")
        }
        let vm = transport.newSession(cwd: project.path)
        transport.send("look for it", sessionID: vm.id)
        try await waitUntil("the agent") {
            vm.backgroundJobs.first?.status == .done && FakeModelServer.seen.contains { $0.toolResults == 1 }
        }
        transport.stopSession(vm.id)
        try await waitUntil("the stop") { !vm.running && notes(vm).contains("Stopped.") }
        FakeModelServer.reset { _, _ in .text("Still to be found.") }
        transport.send("/compact", sessionID: vm.id)
        // (There may be too little to fold yet, which it says.)
        try await waitUntil("the end of it") { !vm.running && notes(vm).lowercased().contains("compact") }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(vm.running, "compacting isn't an answer")
        XCTAssertEqual(automaticTurns(vm), 0)
    }

    func testAnAgentThatFinishesWhileTheChatIsCompactedStartsItAgain() async throws {
        lookInBackground(for: 3, then: "Started one.")
        let vm = transport.newSession(cwd: project.path)
        transport.send("look for it", sessionID: vm.id)
        try await waitUntil("the first reply") { replied("Started one.", in: vm) }
        FakeModelServer.reset { seen, _ in
            seen.lastUser.contains("Your background agents finished") ? .text("It was found.") : .slow(6, "Looking for it.")
        }
        transport.send("/compact", sessionID: vm.id)
        try await waitUntil("the agent") { vm.runningBackgroundJobs.isEmpty }
        XCTAssertTrue(vm.running, "still being compacted")
        try await waitUntil("the chat to carry on", timeout: 30) { replied("It was found.", in: vm) }
        XCTAssertEqual(automaticTurns(vm), 1)
        XCTAssertEqual(askedToReply(vm), 0)
    }

    func testAnInteractiveOnlyPlanDoesNotCarryOnWithoutTheUser() async throws {
        config.activate(.init(kind: .openAICompat, name: "stub", baseURL: "http://stub.test/v1", model: "stub-model",
                              interactiveOnly: true))
        XCTAssertNotNil(config.interactiveOnlyMain)
        lookInBackground(for: 2, then: "Started one.")
        let vm = transport.newSession(cwd: project.path)
        transport.send("look for it", sessionID: vm.id)
        try await waitsForTheUser(vm)
    }

    func testAReportTheTurnReadItselfNeedsNothingMore() async throws {
        FakeModelServer.reset { seen, _ in
            if seen.fromSubagent { return .slow(1, "Found it.") }
            switch seen.toolResults {
            case 0: return .toolCall("agent", inBackground)
            case 1: return .toolCall("agent_status", #"{"id":"bg-1","wait_seconds":60}"#)
            default: return .text("It was found.")
            }
        }
        let vm = transport.newSession(cwd: project.path)
        transport.send("look for it", sessionID: vm.id)
        try await waitUntil("the reply") { replied("It was found.", in: vm) && vm.runningBackgroundJobs.isEmpty }
        XCTAssertTrue(FakeModelServer.seen.last?.messages.last?["content"]?.contains("Found it.") == true)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(automaticTurns(vm), 0)
        XCTAssertEqual(askedToReply(vm), 0)
    }

    func testAReportWhoseTurnFailsGoesWithTheNextMessage() async throws {
        FakeModelServer.reset { seen, _ in
            if seen.fromSubagent { return .slow(2, "Found it.") }
            if seen.lastUser.contains("Your background agents finished") {
                return .http(400, #"{"error":{"message":"bad request","code":400}}"#)
            }
            if seen.lastUser.contains("Found it.") { return .text("It was found.") }
            return seen.fresh ? .toolCall("agent", inBackground) : .text("Started one.")
        }
        let vm = transport.newSession(cwd: project.path)
        transport.send("look for it", sessionID: vm.id)
        try await waitUntil("the failed turn") {
            !vm.running && notes(vm).contains("Not delivered to the model: 🤖 Background agents finished")
        }
        transport.send("what did it say?", sessionID: vm.id)
        try await waitUntil("the reply") { replied("It was found.", in: vm) }
        XCTAssertTrue(FakeModelServer.seen.last?.lastUser.hasPrefix("what did it say?") == true)
    }

    func testWhatABackgroundAgentChangedIsAmongTheChatsChangedFiles() async throws {
        FakeModelServer.reset { seen, _ in
            if seen.fromSubagent {
                return seen.fresh ? .toolCall("write_file", #"{"file_path":"found.txt","content":"here"}"#) : .text("Wrote it down.")
            }
            if seen.allUserText.contains("Wrote it down.") { return .text("Thanks.") }
            return seen.fresh ? .toolCall("agent", inBackground) : .text("Started one.")
        }
        var reported: [String] = []
        transport.onFilesChanged = { reported += $0.map { $0.url.lastPathComponent } }
        let vm = transport.newSession(cwd: project.path)
        transport.send("write down where it is", sessionID: vm.id)
        try await waitUntil("the report") { replied("Thanks.", in: vm) && vm.runningBackgroundJobs.isEmpty }
        func names(_ paths: [String]) -> [String] { paths.map { ($0 as NSString).lastPathComponent } }
        XCTAssertEqual(names(vm.fileEdits.map(\.edit.path)), ["found.txt"])
        XCTAssertEqual(vm.fileEdits.first?.edit.operation, .created)
        XCTAssertEqual(names(ChangedFilesPanel.rows(for: vm, scope: .whole).map(\.path)), ["found.txt"])
        XCTAssertEqual(vm.changedFiles.map { $0.url.lastPathComponent }, ["found.txt"])
        XCTAssertEqual(reported, ["found.txt"], "an open editor hears of it")
    }
}
