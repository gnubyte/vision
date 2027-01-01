import XCTest
@testable import VisionMacApp
@testable import VisionHarnessCore

@MainActor
private final class FakeChatVoiceDictation: ChatVoiceDictating {
    var isActive = false
    var isConversationActive = false
    var isContinuousConversationActive = false
    var isMuted = false
    var audioSpeechDecision: WandaAudioSpeechDecision = .user
    var onContinuousEscape: (@MainActor () -> Void)?

    private(set) var starts = 0
    private(set) var stops = 0
    private(set) var muteChanges: [Bool] = []
    var continuousUpdate: (@MainActor (String, Bool) -> Void)?
    var continuousSubmit: (@MainActor (String) -> Void)?
    var conversationUpdate: (@MainActor (String, Bool) -> Void)?
    var conversationSubmit: (@MainActor () -> Void)?
    var stopRemainsActive = false

    func drain() {
        stopRemainsActive = false
        isActive = false
        isConversationActive = false
        isContinuousConversationActive = false
    }

    func start(target: DictationTarget) {
        starts += 1
        isActive = true
        isConversationActive = true
        switch target {
        case .continuousConversation(let update, let submit):
            isContinuousConversationActive = true
            continuousUpdate = update
            continuousSubmit = submit
        case .conversation(let update, let submit):
            isContinuousConversationActive = false
            conversationUpdate = update
            conversationSubmit = submit
        default:
            XCTFail("ChatVoiceController must start a conversation dictation target")
        }
    }

    func stop(send: Bool) {
        stops += 1
        guard !stopRemainsActive else { return }
        isActive = false
        isConversationActive = false
        isContinuousConversationActive = false
        isMuted = false
    }

    func setMuted(_ muted: Bool) {
        isMuted = muted
        muteChanges.append(muted)
    }
}

@MainActor
private final class FakeChatVoiceSpeech: ChatVoiceSpeechReading {
    var isSpeaking = false
    var isPlaybackAudible = false
    var spokenText: String?
    var recentSpeechForEchoTail: (text: String, endedAt: Date)?
    private(set) var spoken: [String] = []
    private(set) var stopCount = 0
    private(set) var hushedSessionIDs: [String?] = []

    func speak(_ markdown: String) {
        spoken.append(markdown)
        isSpeaking = true
        isPlaybackAudible = true
        spokenText = SpeechText.plain(fromMarkdown: markdown)
    }

    func stop() {
        stopCount += 1
        isSpeaking = false
        isPlaybackAudible = false
        spokenText = nil
        recentSpeechForEchoTail = nil
    }

    func stop(hushing sessionID: String?) {
        hushedSessionIDs.append(sessionID)
        stop()
    }
}

/// Chat-scoped voice uses the real AppTransport/FakeModelServer path, with only microphone and playback replaced.
@MainActor
final class ChatVoiceControllerTests: XCTestCase {
    private var dir: URL!
    private var defaultsSuite: String!
    private var config: AppConfig!
    private var transport: AppTransport!
    private var session: SessionVM!
    private var dictation: FakeChatVoiceDictation!
    private var speech: FakeChatVoiceSpeech!
    private var controller: ChatVoiceController!
    private var clock = Date()

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("vision-chat-voice-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        OpenAIClient.protocolClassesForTesting = [FakeModelServer.self]
        FakeModelServer.reset { _, _ in .text("Hello from the project chat.") }
        defaultsSuite = ThrowawayDefaults.suiteName("vision-chat-voice-tests")
        config = AppConfig(defaults: UserDefaults(suiteName: defaultsSuite)!, secrets: MemorySecretStore())
        config.activate(.init(kind: .openAICompat, name: "stub", baseURL: "http://stub.test/v1",
                              model: "stub-model", contextWindow: 8_192))
        config.preset = PermissionPreset.fullAccess.rawValue
        config.computerToolsEnabled = false
        config.chatNaming = .off
        transport = AppTransport(config: config,
                                 log: ConversationLog(dir: dir.appendingPathComponent("log", isDirectory: true)),
                                 queueFile: dir.appendingPathComponent("task-queue.json"),
                                 skillLocations: SkillLocations(home: dir, appSupport: dir.appendingPathComponent("support")),
                                 vault: CredentialVault(directory: dir.appendingPathComponent("vault"), store: MemoryBlobStore()))
        transport.retryPolicy = RetryPolicy(delay: { _ in 0.02 })
        session = transport.newSession(cwd: dir.path, preset: .fullAccess)
        dictation = FakeChatVoiceDictation()
        speech = FakeChatVoiceSpeech()
        clock = Date()
        controller = ChatVoiceController(dictation: dictation, speech: speech, fullDuplexOverride: true,
                                         now: { [unowned self] in self.clock })
        controller.configure(transport: transport)
    }

    override func tearDown() async throws {
        controller?.stop()
        transport?.stopAll()
        try? await Task.sleep(nanoseconds: 100_000_000)
        OpenAIClient.protocolClassesForTesting = nil
        if let defaultsSuite { ThrowawayDefaults.remove(defaultsSuite) }
        AppTransport.waitForDraftWrites()
        AppTransport.waitForQueueWrites()
        PromptHistoryStore.waitForWrites()
        try? FileManager.default.removeItem(at: dir)
        controller = nil
        transport = nil
        session = nil
        config = nil
        dictation = nil
        speech = nil
    }

    private func waitUntil(_ message: String, seconds: TimeInterval = 10,
                           _ condition: @escaping @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            if Date() > deadline { XCTFail(message); return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func userTexts(_ session: SessionVM) -> [String] {
        session.entries.compactMap { entry in
            guard entry.message?.role == .user else { return nil }
            return entry.message?.text
        }
    }

    func testIdleUtteranceSendsIntoTheSameProjectChatAndModel() async throws {
        controller.start(in: session)
        XCTAssertTrue(controller.isActive(for: session.id))
        XCTAssertNotNil(dictation.continuousSubmit, "tinyASR + local neural uses continuous conversation")
        XCTAssertNil(dictation.conversationSubmit)

        controller.receiveUtteranceForTesting("Hello from the call")
        try await waitUntil("the idle voice prompt did not finish") {
            self.session.entries.contains { $0.message?.role == .assistant && $0.message?.text == "Hello from the project chat." }
        }

        XCTAssertEqual(userTexts(session), ["Hello from the call"])
        XCTAssertEqual(FakeModelServer.seen.last?.lastUser, "Hello from the call")
        XCTAssertEqual(FakeModelServer.seen.last?.model, "stub-model")
        XCTAssertTrue(session.running == false)
        XCTAssertTrue(speech.stopCount >= 1, "user sends stop active playback first")
    }

    func testRunningUtteranceUsesSteerInsteadOfStartingAnotherRun() async throws {
        FakeModelServer.reset { _, _ in .slow(30, "This answer is intentionally still running.") }
        controller.start(in: session)
        controller.receiveUtteranceForTesting("Start the long job")
        try await waitUntil("the first prompt did not reach the model") {
            self.session.running && FakeModelServer.seen.count == 1
        }

        controller.receiveUtteranceForTesting("Also update the documentation")
        try await waitUntil("the utterance was not posted as a steering message") {
            self.session.entries.contains { $0.message?.steer == .waiting && $0.message?.text == "Also update the documentation" }
        }

        XCTAssertEqual(FakeModelServer.seen.count, 1, "steer must not start a second model run")
        XCTAssertTrue(session.running)
        XCTAssertEqual(userTexts(session), ["Start the long job", "Also update the documentation"])
    }

    func testStopRestoresEscapeAndInvalidatesAnAlreadyQueuedCheckpoint() async throws {
        var previousEscapeCalled = false
        dictation.onContinuousEscape = { previousEscapeCalled = true }
        controller.start(in: session)
        let staleCheckpoint = try XCTUnwrap(dictation.continuousSubmit)
        XCTAssertNotNil(dictation.onContinuousEscape)

        controller.stop()
        staleCheckpoint("This must not be sent")
        controller.receiveUtteranceForTesting("Nor this")
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertNil(controller.activeSessionID)
        XCTAssertFalse(controller.isActive(for: session.id))
        XCTAssertTrue(FakeModelServer.seen.isEmpty)
        XCTAssertTrue(userTexts(session).isEmpty)
        XCTAssertEqual(dictation.stops, 1, "only the dictation owned by this call is stopped")
        XCTAssertTrue(speech.stopCount >= 1)
        dictation.onContinuousEscape?()
        XCTAssertTrue(previousEscapeCalled, "Wanda's previous continuous-Escape handler must be restored")
    }

    func testSwitchingChatsCannotSendAnOldCheckpointIntoEitherChat() async throws {
        controller.start(in: session)
        let first = session!
        let staleCheckpoint = try XCTUnwrap(dictation.continuousSubmit)
        let second = transport.newSession(cwd: dir.path, preset: .fullAccess)

        controller.start(in: second)
        staleCheckpoint("Old chat checkpoint")
        controller.receiveUtteranceForTesting("New chat request")
        try await waitUntil("the new chat did not answer") {
            second.entries.contains { $0.message?.role == .assistant }
        }

        XCTAssertTrue(userTexts(first).isEmpty)
        XCTAssertEqual(userTexts(second), ["New chat request"])
        XCTAssertEqual(FakeModelServer.seen.last?.lastUser, "New chat request")
        XCTAssertTrue(controller.isActive(for: second.id))
        XCTAssertFalse(controller.isActive(for: first.id))
    }

    func testMuteLeavesRunningChatAndPlaybackAlone() async throws {
        FakeModelServer.reset { _, _ in .slow(30, "Still working") }
        controller.start(in: session)
        controller.receiveUtteranceForTesting("Keep this work running")
        try await waitUntil("the chat did not start") { self.session.running }
        speech.isSpeaking = true
        speech.isPlaybackAudible = true
        speech.spokenText = "Playback continues"
        let speechStops = speech.stopCount

        controller.toggleMute()
        controller.receiveUtteranceForTesting("This is muted and must not steer")
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertTrue(controller.isMuted)
        XCTAssertTrue(dictation.isMuted)
        XCTAssertEqual(dictation.muteChanges.last, true)
        XCTAssertTrue(session.running)
        XCTAssertFalse(session.stopping)
        XCTAssertEqual(speech.stopCount, speechStops, "mute must not stop playback")
        XCTAssertEqual(userTexts(session), ["Keep this work running"])

        controller.toggleMute()
        XCTAssertFalse(controller.isMuted)
        XCTAssertEqual(dictation.muteChanges.last, false)
        XCTAssertTrue(session.running)
    }

    func testOrdinaryPartialSpeechStopsOnlyPlaybackNotRunningTools() async throws {
        FakeModelServer.reset { _, _ in .slow(30, "Still working") }
        controller.start(in: session)
        controller.receiveUtteranceForTesting("Run the long job")
        try await waitUntil("the chat did not start") { self.session.running }
        speech.isSpeaking = true
        speech.isPlaybackAudible = true
        speech.spokenText = "A reply that is still playing"
        let update = try XCTUnwrap(dictation.continuousUpdate)

        update("please change the next step", false)

        XCTAssertTrue(speech.stopCount >= 1)
        XCTAssertTrue(session.running)
        XCTAssertFalse(session.stopping, "ordinary partial barge-in must steer later, not cancel running work")
        XCTAssertEqual(userTexts(session), ["Run the long job"])
        XCTAssertEqual(controller.heard, "please change the next step")
    }

    func testLocalStopUtteranceCancelsTheChatWithoutAddingAUserMessage() async throws {
        FakeModelServer.reset { _, _ in .slow(30, "This must be cancelled") }
        controller.start(in: session)
        controller.receiveUtteranceForTesting("Start work")
        try await waitUntil("the chat did not start") { self.session.running }

        controller.receiveUtteranceForTesting("stop")
        try await waitUntil("the local Stop did not cancel the chat") { !self.session.running }

        XCTAssertEqual(FakeModelServer.seen.first?.lastUser, "Start work")
        XCTAssertFalse(userTexts(session).contains("stop"), "the local control utterance is not a chat prompt")
        XCTAssertTrue(controller.isActive(for: session.id), "local Stop leaves the voice call available")
        XCTAssertTrue(controller.activeSessionID == session.id)
        XCTAssertEqual(speech.hushedSessionIDs.last, session.id,
                       "a cancelled partial reply must be hushed, not spoken when the turn ends")
    }

    func testIdleStopDoesNotHushTheNextTurn() {
        controller.start(in: session)
        controller.receiveUtteranceForTesting("stop")
        XCTAssertTrue(speech.hushedSessionIDs.isEmpty,
                      "stopping idle playback must not hush a future reply")
    }

    func testEchoDecisionDropsCheckpointBeforeItCanSend() async throws {
        controller.start(in: session)
        dictation.audioSpeechDecision = .echo
        controller.receiveUtteranceForTesting("An echoed assistant sentence")
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(FakeModelServer.seen.isEmpty)
        XCTAssertTrue(userTexts(session).isEmpty)

        dictation.audioSpeechDecision = .user
        controller.receiveUtteranceForTesting("A real user request")
        try await waitUntil("the non-echo request did not reach the model") { FakeModelServer.seen.count == 1 }
        XCTAssertEqual(FakeModelServer.seen.last?.lastUser, "A real user request")
    }

    func testMeaningfulToolProgressIsSpokenAndPacedWithoutReadingTheFinalReply() async throws {
        controller.start(in: session)
        session.startTool(id: "tests", name: "run_shell_command", preview: "swift test")
        try await waitUntil("the tool start was not spoken") { self.speech.spoken.count == 1 }
        XCTAssertTrue(speech.spoken[0].contains("running the tests"))

        clock = clock.addingTimeInterval(17)
        session.finishTool(id: "tests", ok: true, summary: "All checks passed.", output: nil)
        try await waitUntil("the finished milestone was not spoken") { self.speech.spoken.count == 2 }
        XCTAssertTrue(speech.spoken[1].contains("All checks passed"))

        session.appendMessage(.assistant, "This is the final reply, which ChatComposer already owns.")
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(speech.spoken.count, 2, "the voice controller must not duplicate final reply speech")
    }

    func testSynthesisOnlySpeechIsNotInterruptedBeforePlaybackStarts() throws {
        controller.start(in: session)
        speech.isSpeaking = true
        speech.isPlaybackAudible = false
        speech.spokenText = "Still being synthesized"
        let stops = speech.stopCount
        let update = try XCTUnwrap(dictation.continuousUpdate)

        update("a new user request", false)

        XCTAssertEqual(speech.stopCount, stops, "synthesis time is not audible playback to barge into")
        XCTAssertEqual(controller.heard, "a new user request")
    }

    func testRemovedChatCannotReceiveAPendingCheckpoint() async throws {
        controller.start(in: session)
        transport.deleteSession(session.id)

        controller.receiveUtteranceForTesting("This chat no longer exists")
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertTrue(FakeModelServer.seen.isEmpty)
        XCTAssertTrue(userTexts(session).isEmpty)
        try await waitUntil("session removal did not release the call and dictation") {
            self.controller.activeSessionID == nil && !self.dictation.isActive
        }
        XCTAssertEqual(dictation.stops, 1)
    }

    func testRestartWaitsForTheOwnedDictationToDrainBeforeStartingAgain() async throws {
        controller.start(in: session)
        XCTAssertEqual(dictation.starts, 1)
        dictation.stopRemainsActive = true

        controller.stop()
        controller.start(in: session)
        XCTAssertEqual(dictation.starts, 1, "a finishing dictation cannot be started twice")

        dictation.drain()
        try await waitUntil("full-duplex restart did not continue after the drain") { self.dictation.starts == 2 }
        XCTAssertTrue(controller.isActive(for: session.id))
    }

    func testHalfDuplexCallOptsOnlyItsOwnChatIntoConciseReplySpeech() {
        let reply = "The first sentence is useful. The second sentence is also useful."
        let audible = SpeechReader.audibleReply(reply, sessionID: "call-chat", readReplies: false) {
            $0 == "call-chat"
        }
        XCTAssertEqual(audible, reply)
        XCTAssertNil(SpeechReader.audibleReply(reply, sessionID: "other-chat", readReplies: false) {
            $0 == "call-chat"
        })
    }

    func testStoppingAnInactiveCallDoesNotTouchGlobalPlayback() {
        let stops = speech.stopCount
        controller.stop()
        XCTAssertEqual(speech.stopCount, stops)
    }

    func testHalfDuplexReopensListeningForASecondTurnAfterReplyPlayback() async throws {
        controller.stop()
        controller = ChatVoiceController(dictation: dictation, speech: speech, fullDuplexOverride: false)
        controller.configure(transport: transport)
        controller.start(in: session)
        XCTAssertEqual(dictation.starts, 1)

        controller.receiveUtteranceForTesting("The first request")
        dictation.drain()
        speech.isSpeaking = true
        speech.isPlaybackAudible = true
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(dictation.starts, 1, "reply playback must hold the next microphone start")

        speech.isSpeaking = false
        speech.isPlaybackAudible = false
        try await waitUntil("half-duplex did not reopen for the next turn") { self.dictation.starts == 2 }
        controller.receiveUtteranceForTesting("The second request")
        try await waitUntil("the second half-duplex turn did not reach the model") {
            self.session.entries.contains { $0.message?.role == .user && $0.message?.text == "The second request" }
        }
        XCTAssertEqual(userTexts(session), ["The first request", "The second request"])
    }

    func testHalfDuplexUsesConversationAndListensOnlyWhenSpeechIsIdle() async throws {
        controller.stop()
        controller = ChatVoiceController(dictation: dictation, speech: speech, fullDuplexOverride: false)
        controller.configure(transport: transport)
        speech.isSpeaking = true
        speech.isPlaybackAudible = true

        controller.start(in: session)
        XCTAssertEqual(dictation.starts, 0)
        XCTAssertNil(dictation.continuousSubmit)

        speech.isSpeaking = false
        speech.isPlaybackAudible = false
        try await waitUntil("half duplex did not start once playback was idle") { self.dictation.starts == 1 }
        XCTAssertNotNil(dictation.conversationSubmit)
        XCTAssertNil(dictation.continuousSubmit)
        controller.stop()
    }
}
