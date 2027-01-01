import XCTest
@testable import VisionHarnessCore

final class WandaConversationTests: XCTestCase {
    func testWakePhrasesAndLocalStopCommands() {
        XCTAssertEqual(WandaConversation.utterance("Hey Wanda, open Notes"), .submit("open Notes"))
        XCTAssertEqual(WandaConversation.utterance("wanda: focus Safari"), .submit("focus Safari"))
        XCTAssertEqual(WandaConversation.utterance("hey wanda"), .ignore)
        XCTAssertEqual(WandaConversation.utterance("Hey Wanda stop"), .stop)
        XCTAssertEqual(WandaConversation.utterance("please stop"), .submit("please stop"))
        XCTAssertEqual(WandaConversation.utterance("  "), .ignore)
    }

    func testResidualSpeechIsEchoButANewRequestIsNot() {
        let spoken = "I have opened Notes and can add another line for you."
        XCTAssertTrue(WandaConversation.isEcho("opened Notes and can add", spoken: spoken))
        XCTAssertTrue(WandaConversation.isEcho("I have opened Notes", spoken: spoken))
        XCTAssertFalse(WandaConversation.isEcho("no open Safari instead", spoken: spoken))
        XCTAssertFalse(WandaConversation.isEcho("stop", spoken: nil))
        XCTAssertTrue(WandaConversation.isEcho("Hello, Pocket TTX", spoken: "Hello. Pocket TTS is running locally."))
        XCTAssertFalse(WandaConversation.isEcho("Pocket notes instead", spoken: "Hello. Pocket TTS is running locally."))
        XCTAssertFalse(WandaConversation.isEcho("show the card totals", spoken: "show the cart total"))
    }

    func testFinalCheckpointEchoIsIgnoredInsteadOfSubmitted() {
        let spoken = "The window is open. You can stop now."
        XCTAssertEqual(WandaConversation.utterance("The window is open", spoken: spoken), .ignore)
        XCTAssertEqual(WandaConversation.utterance("stop", spoken: "stop"), .ignore)
        XCTAssertEqual(WandaConversation.utterance("Open Safari instead", spoken: spoken), .submit("Open Safari instead"))
    }

    func testPlaybackEndingBeforeCheckpointKeepsRecentEchoReference() {
        let ended = Date()
        XCTAssertEqual(WandaConversation.echoReference(current: nil, recent: "Open Notes now", endedAt: ended,
                                                       now: ended.addingTimeInterval(3.2)), "Open Notes now")
        XCTAssertTrue(WandaConversation.isEcho("Open Notes", spoken: "Open Notes now"))
        XCTAssertNil(WandaConversation.echoReference(current: nil, recent: "Open Notes now", endedAt: ended,
                                                     now: ended.addingTimeInterval(13)))
        XCTAssertEqual(WandaConversation.echoReference(current: "Current reply", recent: "Old reply", endedAt: ended),
                       "Current reply")
    }

    func testNeuralEndOfTurnAfterTinyPauseDoesNotSubmit() {
        XCTAssertFalse(WandaConversation.shouldCheckpoint(hasText: true, endOfTurnReady: true,
                                                          audioQuiet: 0.4, transcriptQuiet: 0.4))
        XCTAssertFalse(WandaConversation.shouldCheckpoint(hasText: true, endOfTurnReady: true,
                                                          audioQuiet: 0.89, transcriptQuiet: 2))
        XCTAssertFalse(WandaConversation.shouldCheckpoint(hasText: true, endOfTurnReady: false,
                                                          audioQuiet: 0.9, transcriptQuiet: 2))
    }

    func testNeuralEndOfTurnSubmitsAfterSustainedAudioQuiet() {
        XCTAssertTrue(WandaConversation.shouldCheckpoint(hasText: true, endOfTurnReady: true,
                                                         audioQuiet: 0.9, transcriptQuiet: 0.1))
        XCTAssertTrue(WandaConversation.shouldCheckpoint(hasText: true, endOfTurnReady: true,
                                                         audioQuiet: 1.2, transcriptQuiet: 0.1))
    }

    func testAudioAndTranscriptQuietFallbacksSubmitIndependently() {
        XCTAssertFalse(WandaConversation.shouldCheckpoint(hasText: true, endOfTurnReady: false,
                                                          audioQuiet: 2.19, transcriptQuiet: 9.99))
        XCTAssertTrue(WandaConversation.shouldCheckpoint(hasText: true, endOfTurnReady: false,
                                                         audioQuiet: 2.2, transcriptQuiet: 0.1))
        XCTAssertTrue(WandaConversation.shouldCheckpoint(hasText: true, endOfTurnReady: false,
                                                         audioQuiet: 0.1, transcriptQuiet: 10))
    }

    func testNoTextNeverSubmitsEvenWhenEveryQuietGateIsReady() {
        XCTAssertFalse(WandaConversation.shouldCheckpoint(hasText: false, endOfTurnReady: true,
                                                          audioQuiet: 20, transcriptQuiet: 20))
        XCTAssertFalse(WandaConversation.shouldCheckpoint(hasText: false, endOfTurnReady: false,
                                                          audioQuiet: 20, transcriptQuiet: 20))
    }

    func testPartialSpeechInterruptsBusyWorkOnlyWhenUseful() {
        XCTAssertFalse(WandaConversation.shouldInterrupt(partial: "I", spoken: nil, busy: true))
        XCTAssertFalse(WandaConversation.shouldInterrupt(partial: "um", spoken: nil, busy: true))
        XCTAssertTrue(WandaConversation.shouldInterrupt(partial: "open Safari", spoken: nil, busy: true))
        XCTAssertFalse(WandaConversation.shouldInterrupt(partial: "open Safari", spoken: nil, busy: false))
        XCTAssertFalse(WandaConversation.shouldInterrupt(partial: "opened Notes", spoken: "I opened Notes for you", busy: true))
    }

    func testSingleWordStopCommandsAlwaysBypassBargeInWordStability() {
        for command in ["stop", "pause", "cancel", "wait"] {
            XCTAssertTrue(WandaConversation.shouldInterrupt(partial: command, spoken: nil, busy: true))
        }
    }

    func testSpeechChunksStartEarlyAndPreserveTheirText() {
        let text = "The first answer is ready. The second sentence is synthesized while the first one plays; then we continue."
        let chunks = WandaConversation.speechChunks(text, maxCharacters: 48)
        XCTAssertGreaterThan(chunks.count, 1)
        XCTAssertTrue(chunks.allSatisfy { !$0.isEmpty && $0.count <= 48 })
        XCTAssertEqual(chunks.joined(separator: " ").split(whereSeparator: \.isWhitespace),
                       text.split(whereSeparator: \.isWhitespace))
        XCTAssertEqual(WandaConversation.speechChunks(""), [])
    }
}
