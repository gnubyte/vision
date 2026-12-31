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

    func testAudioSilenceCheckpointsEvenIfTranscriptKeepsRevising() {
        XCTAssertTrue(WandaConversation.shouldCheckpoint(hasText: true, endOfTurnReady: false,
                                                         audioQuiet: 1.7, transcriptQuiet: 0.1))
        XCTAssertFalse(WandaConversation.shouldCheckpoint(hasText: true, endOfTurnReady: false,
                                                          audioQuiet: 0.4, transcriptQuiet: 2))
        XCTAssertTrue(WandaConversation.shouldCheckpoint(hasText: true, endOfTurnReady: false,
                                                         audioQuiet: 20, transcriptQuiet: 8.1))
        XCTAssertFalse(WandaConversation.shouldCheckpoint(hasText: false, endOfTurnReady: true,
                                                          audioQuiet: 20, transcriptQuiet: 20))
    }

    func testPartialSpeechInterruptsBusyWorkOnlyWhenUseful() {
        XCTAssertFalse(WandaConversation.shouldInterrupt(partial: "I", spoken: nil, busy: true))
        XCTAssertTrue(WandaConversation.shouldInterrupt(partial: "stop", spoken: nil, busy: true))
        XCTAssertTrue(WandaConversation.shouldInterrupt(partial: "open Safari", spoken: nil, busy: true))
        XCTAssertFalse(WandaConversation.shouldInterrupt(partial: "open Safari", spoken: nil, busy: false))
        XCTAssertFalse(WandaConversation.shouldInterrupt(partial: "opened Notes", spoken: "I opened Notes for you", busy: true))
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
