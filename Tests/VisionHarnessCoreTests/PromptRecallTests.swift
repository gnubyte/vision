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

    func testARecalledPromptBringsItsPicturesAsLines() {
        let shot = AttachmentReference(name: "shot.png", kind: .image, bytes: 9, path: "/kept/0123456789abcdef-shot.png")
        let notes = AttachmentReference(name: "notes.md", kind: .file, bytes: 4, path: "/kept/fedcba9876543210-notes.md")
        let items = PromptRecall.candidates(
            chat: [.init(text: "Fix the header", attachments: [shot]),
                   .init(text: "Fix the header\n\nAttached image: /kept/0123456789abcdef-shot.png"),
                   .init(text: "plain")],
            others: [.init(text: "Summarise", attachments: [notes, shot])])
        XCTAssertEqual(items, [
            "Fix the header\n\nAttached image: /kept/0123456789abcdef-shot.png",
            "plain",
            "Summarise\n\nAttached file: /kept/fedcba9876543210-notes.md\nAttached image: /kept/0123456789abcdef-shot.png",
        ], "the same prompt shown and on record is one candidate, its picture once")
        // Every line names a path the composer can show and send.
        XCTAssertEqual(ComposerLinks.referenced(in: items[2]), [.file("/kept/fedcba9876543210-notes.md"),
                                                                .image("/kept/0123456789abcdef-shot.png")])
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

    /// What is saved while an earlier prompt is shown: a prompt sent long ago must not replace the half-typed one.
    func testWhatWasTypedIsTheDraftUntilAnEarlierPromptIsEdited() {
        var recall = PromptRecall(items: ["newest", "older"])
        XCTAssertEqual(recall.typed("half-typed"), "half-typed")
        _ = recall.older(current: "half-typed")
        XCTAssertEqual(recall.typed("newest"), "half-typed")
        _ = recall.older(current: "newest")
        XCTAssertEqual(recall.typed("older"), "half-typed")
        XCTAssertEqual(recall.typed("older, edited"), "older, edited")
        recall.end()
        XCTAssertEqual(recall.typed("older"), "older")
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
