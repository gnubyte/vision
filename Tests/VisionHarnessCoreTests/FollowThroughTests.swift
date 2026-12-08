import XCTest
@testable import VisionHarnessCore

/// Reading whether a reply without tool calls stopped short of what it said it would do.
final class FollowThroughTests: XCTestCase {
    private let lt = String(UnicodeScalar(60)), gt = String(UnicodeScalar(62))

    private func announced(_ reply: String, tools: Bool = true) -> Bool {
        if case .announced = FollowThrough.gap(in: reply, finishReason: "stop", workedWithTools: tools) { return true }
        return false
    }

    func testAnAnnouncedNextStepWithNoCallIsAGap() {
        XCTAssertTrue(announced("Now let me take a screenshot to check the result."))
        XCTAssertTrue(announced("I'll click the Save button next."))
        XCTAssertTrue(announced("The window is open. Next, I'll type the address."))
        XCTAssertTrue(announced("Great, now let's verify it with a screenshot."))
        XCTAssertTrue(announced("I\u{2019}m going to run the tests now."), "a typographic apostrophe reads the same")
        XCTAssertTrue(announced("- Next step: open the settings panel."))
        XCTAssertTrue(announced("Let me click it once more."), "\u{201C}once more\u{201D} is not a condition")
        XCTAssertTrue(announced("Time to run the build."))
        XCTAssertTrue(announced("\(lt)think\(gt)I should stop.\(lt)/think\(gt)\nLet me open the file."),
                      "thinking is not part of the reply")
    }

    func testTheAnnouncementCanComeJustBeforeAClosingRemark() {
        let reply = "Now let me take a screenshot. That will show whether the dialog closed."
        XCTAssertEqual(FollowThrough.announcement(in: reply), reply)
        guard case .announced(let sentence) = FollowThrough.gap(in: reply, finishReason: nil, workedWithTools: true) else {
            return XCTFail("not read as an announcement")
        }
        XCTAssertTrue(sentence.hasPrefix("Now let me take a screenshot."))
    }

    func testRepliesThatFinishOrHandTheTurnBackAreLeftAlone() {
        for reply in [
            "Done — the file is saved and the tests pass.",
            "Let me know if you want anything else.",
            "Should I also update the README?",
            "I fixed the import. Want me to add a test as well?",
            "If you'd like, I'll add tests too.",
            "Started it; I'll pick up the results when it's done.",
            "Once you confirm, I'll deploy it.",
            "I'll leave the rest to you.",
            "I'll wait for your reply before deleting anything.",
            "I'll remember that you prefer tabs.",
            "Here is the command:\n```sh\nmake\n```",
            "",
        ] {
            XCTAssertNil(FollowThrough.gap(in: reply, finishReason: "stop", workedWithTools: true), reply)
        }
    }

    func testBeforeAnyToolHasRunOnlyAClosingColonCounts() {
        // A plain chat's "I'll write that up" is a conversational answer, not a dropped tool call.
        XCTAssertFalse(announced("I'll write to ann@example.com.", tools: false))
        XCTAssertTrue(announced("I'll write to ann@example.com.", tools: true))
        // A colon at the very end is a call that never came.
        XCTAssertTrue(announced("Let me look at the project first:", tools: false))
    }

    func testToolCallMarkupThatDidNotParseIsAGap() {
        let broken = "\(lt)tool_call\(gt)\n{\"name\": \"screenshot\", \"arguments\": {\n\(lt)/tool_call\(gt)"
        XCTAssertEqual(FollowThrough.gap(in: broken, finishReason: "stop", workedWithTools: false), .unreadableToolCall)
        XCTAssertEqual(FollowThrough.gap(in: "\(lt)function=mouse\(gt)\(lt)parameter=x\(gt)12",
                                         finishReason: "stop", workedWithTools: true), .unreadableToolCall)
        XCTAssertEqual(FollowThrough.gap(in: "{\"name\": \"screenshot\", \"arguments\": {}}",
                                         finishReason: "stop", workedWithTools: false), .unreadableToolCall)
        // Talking about the format, in code, is not a call.
        XCTAssertNil(FollowThrough.gap(in: "Qwen wraps calls in `\(lt)tool_call\(gt)` tags.",
                                       finishReason: "stop", workedWithTools: true))
        XCTAssertNil(FollowThrough.gap(in: "Like this:\n```\n\(lt)tool_call\(gt){}\(lt)/tool_call\(gt)\n```\nThat's the format.",
                                       finishReason: "stop", workedWithTools: true))
    }

    func testAReplyCutOffByTheOutputLimitIsAGap() {
        XCTAssertEqual(FollowThrough.gap(in: "The three causes are: first, the", finishReason: "length",
                                         workedWithTools: false), .cutOff)
        XCTAssertEqual(FollowThrough.gap(in: "", finishReason: "max_tokens", workedWithTools: false), .cutOff)
        XCTAssertNil(FollowThrough.gap(in: "The three causes are listed above.", finishReason: "stop", workedWithTools: false))
    }

    func testTheNudgeQuotesTheAnnouncementAndAsksForTheCallOrTheResult() {
        let note = FollowThrough.nudge(for: .announced("Let me check the logs."))
        XCTAssertTrue(note.hasPrefix("[Automatic message, not from the user:"))
        XCTAssertTrue(note.contains("\u{201C}Let me check the logs.\u{201D}"))
        XCTAssertTrue(note.contains("make the call now"))
        XCTAssertTrue(note.contains("If the task is already finished"))
    }

    func testSentencesAndTheClosingLine() {
        XCTAssertEqual(FollowThrough.sentences(in: "One. Two! Three? Four"), ["One.", "Two!", "Three?", "Four"])
        XCTAssertEqual(FollowThrough.sentences(in: "Open main.swift and v1.2 now."), ["Open main.swift and v1.2 now."])
        XCTAssertEqual(FollowThrough.closingLine(of: "Intro\n\n**Next:** I'll run it.\n\n"), "Next: I'll run it.")
        XCTAssertEqual(FollowThrough.closingLine(of: "## Let me check"), "Let me check")
        XCTAssertNil(FollowThrough.closingLine(of: "Code:\n```\nx\n```"))
    }
}
