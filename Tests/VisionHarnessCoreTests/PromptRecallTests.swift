import XCTest
@testable import VisionHarnessCore

/// ⌃↑ / ⌃↓ (and ⌥⌘↑ / ⌥⌘↓) in the composer: earlier prompts, newest first, this chat's before other chats'.
final class PromptRecallTests: XCTestCase {
    func testThisChatComesFirstThenOthersEachTextOnce() {
        let items = PromptRecall.candidates(chat: ["fix the test", "  ", "add a README"],
                                            others: ["add a README", "deploy staging", "fix the test "])
        XCTAssertEqual(items, ["fix the test", "add a README", "deploy staging"])
        XCTAssertEqual(PromptRecall.candidates(chat: ["a", "b", "c"], others: ["d"], limit: 2), ["a", "b"])
    }

    func testUpWalksBackAndDownBringsTheDraftBack() {
        var recall = PromptRecall(items: ["newest", "middle", "oldest"])
        XCTAssertFalse(recall.isBrowsing)
        XCTAssertNil(recall.newer(), "down does nothing before a walk")

        XCTAssertEqual(recall.older(current: "half-typed"), "newest")
        XCTAssertEqual(recall.older(current: "newest"), "middle")
        XCTAssertEqual(recall.older(current: "middle"), "oldest")
        XCTAssertNil(recall.older(current: "oldest"), "nothing older: the box stays")
        XCTAssertEqual(recall.shown, "oldest")

        XCTAssertEqual(recall.newer(), "middle")
        XCTAssertEqual(recall.newer(), "newest")
        XCTAssertEqual(recall.newer(), "half-typed", "past the newest the draft returns")
        XCTAssertFalse(recall.isBrowsing)
    }

    func testEditingEndsTheWalk() {
        var recall = PromptRecall(items: ["newest", "older"])
        _ = recall.older(current: "")
        recall.end()
        XCTAssertFalse(recall.isBrowsing)
        // The next walk starts from the top again, with what is in the box as its draft.
        XCTAssertEqual(recall.older(current: "newest, edited"), "newest")
        XCTAssertEqual(recall.newer(), "newest, edited")
    }

    func testTheNewestAlreadyInTheBoxIsSkipped() {
        var recall = PromptRecall(items: ["run the tests", "lint"])
        XCTAssertEqual(recall.older(current: "run the tests"), "lint")
    }

    func testNoHistoryNoWalk() {
        var recall = PromptRecall()
        XCTAssertNil(recall.older(current: "draft"))
        XCTAssertFalse(recall.isBrowsing)
    }
}
