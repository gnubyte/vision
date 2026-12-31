import XCTest
@testable import VisionHarnessCore

final class WandaSpeechTests: XCTestCase {
    // MARK: Spoken replies

    func testShortReplyIsUnchanged() {
        let reply = "The first step is complete. Everything still reads naturally."
        XCTAssertEqual(WandaSpeech.spokenSummary(reply), reply)
    }

    func testWhitespaceIsNormalizedWithoutRewritingWords() {
        let reply = "  First line\tstays. \n\n Second   line stays.  "
        XCTAssertEqual(WandaSpeech.spokenSummary(reply), "First line stays. Second line stays.")
    }

    func testMarkdownDecorationIsRemovedButProseIsRetained() {
        let reply = "## Result\n**All tests pass.** Read [the report](https://example.com/report)."
        XCTAssertEqual(WandaSpeech.spokenSummary(reply), "Result All tests pass. Read the report.")
    }

    func testBulletMarkersAreNotReadAloud() {
        let reply = "- First item is ready.\n- Second item is ready."
        XCTAssertEqual(WandaSpeech.spokenSummary(reply), "First item is ready. Second item is ready.")
    }

    func testLongReplyStopsAtCompleteSentencesWithinCharacterLimit() {
        let reply = (1...8).map {
            "Sentence \($0) explains an important step in the work and keeps the wording intact."
        }.joined(separator: " ")
        let summary = WandaSpeech.spokenSummary(reply, maxCharacters: 180, maxSentences: 4)
        XCTAssertLessThanOrEqual(summary.count, 180)
        XCTAssertTrue(summary.hasPrefix("Sentence 1 explains"))
        XCTAssertTrue(summary.hasSuffix("."))
        XCTAssertFalse(summary.contains("…"))
        XCTAssertTrue(reply.hasPrefix(summary))
    }

    func testSentenceLimitAppliesEvenWhenCharacterLimitIsLarge() {
        let reply = "One. Two. Three. Four. Five. Six."
        XCTAssertEqual(WandaSpeech.spokenSummary(reply, maxCharacters: 1_000, maxSentences: 3),
                       "One. Two. Three.")
        XCTAssertEqual(WandaSpeech.spokenSummary(reply, maxCharacters: 1_000, maxSentences: 6), reply)
    }

    func testDefaultLimitsBoundAVeryLongReply() {
        let reply = (1...30).map {
            "This is complete sentence number \($0), with enough explanation to make the full reply quite long."
        }.joined(separator: " ")
        let summary = WandaSpeech.spokenSummary(reply)
        XCTAssertLessThanOrEqual(summary.count, 700)
        XCTAssertTrue(summary.hasSuffix("."))
        XCTAssertTrue(reply.hasPrefix(summary))
    }

    func testLaterOversizedSentenceDoesNotDiscardCompleteOpening() {
        let reply = "Done. " + String(repeating: "A very long follow-up clause ", count: 12)
        let summary = WandaSpeech.spokenSummary(reply, maxCharacters: 60)
        XCTAssertEqual(summary, "Done.")
    }

    func testOversizedSentenceUsesGracefulWordBoundaryContinuation() {
        let reply = "This opening sentence has no terminating punctuation and instead keeps moving with enough words " +
            "to require a graceful bounded continuation for speech"
        let summary = WandaSpeech.spokenSummary(reply, maxCharacters: 60)
        XCTAssertLessThanOrEqual(summary.count, 60)
        XCTAssertTrue(summary.hasSuffix("…"))
        let body = String(summary.dropLast())
        XCTAssertTrue(reply.hasPrefix(body))
        XCTAssertEqual(reply[body.endIndex], " ")
        XCTAssertFalse(body.hasSuffix(" "))
    }

    func testUnbrokenTextAndTinyLimitsRemainBounded() {
        let reply = String(repeating: "a", count: 200)
        let summary = WandaSpeech.spokenSummary(reply, maxCharacters: 40)
        XCTAssertEqual(summary, String(repeating: "a", count: 39) + "…")
        XCTAssertEqual(WandaSpeech.spokenSummary("hello", maxCharacters: 1), "…")
        XCTAssertEqual(WandaSpeech.spokenSummary("hello", maxCharacters: 0), "")
    }

    func testContinuationDoesNotSplitUnicodeGraphemes() {
        let reply = String(repeating: "👩‍💻", count: 50)
        let summary = WandaSpeech.spokenSummary(reply, maxCharacters: 20)
        XCTAssertEqual(summary, String(repeating: "👩‍💻", count: 19) + "…")
    }

    func testFencedCodeIsOmittedAndSurroundingAnswerIsKept() {
        let reply = """
        Implemented the fix.

        ```swift
        let value = 42
        print(value)
        ```

        All 12 tests pass.
        """
        let summary = WandaSpeech.spokenSummary(reply)
        XCTAssertEqual(summary, "Implemented the fix. All 12 tests pass.")
        XCTAssertFalse(summary.contains("let value"))
        XCTAssertFalse(summary.contains("```"))
    }

    func testCodeOnlyAndJSONOnlyRepliesProduceNoSpeech() {
        XCTAssertEqual(WandaSpeech.spokenSummary("```json\n{\"answer\": 42}\n```"), "")
        XCTAssertEqual(WandaSpeech.spokenSummary("{\"answer\": 42}"), "")
        XCTAssertEqual(WandaSpeech.spokenSummary(" \n\t "), "")
    }

    // MARK: Tool progress

    func testWindowAndFocusMilestonesSoundNatural() {
        XCTAssertEqual(WandaSpeech.progressSummary(toolName: "list_windows"),
                       "I’m checking the open windows.")
        XCTAssertEqual(WandaSpeech.progressSummary(toolName: "focus_app", success: true),
                       "The window is in focus. Moving to the next step.")
    }

    func testToolNamesAreNormalized() {
        XCTAssertEqual(WandaSpeech.progressSummary(toolName: "  SCREENSHOT\n"),
                       "I’m looking at the screen.")
    }

    func testTestBuildAndCommandMilestonesAreDistinct() {
        XCTAssertEqual(WandaSpeech.progressSummary(toolName: "run_shell_command", toolPreview: "swift test"),
                       "I’m running the tests.")
        XCTAssertEqual(WandaSpeech.progressSummary(toolName: "run_shell_command", toolPreview: "swift build",
                                                   success: true),
                       "The build succeeded. Moving to the next step.")
        XCTAssertEqual(WandaSpeech.progressSummary(toolName: "run_shell_command", toolPreview: "swift package dump-package"),
                       "I’m running the next check.")
    }

    func testSuccessfulOutcomeCanReplaceGenericSuccessWording() {
        let summary = WandaSpeech.progressSummary(toolName: "run_shell_command", toolPreview: "swift test",
                                                  success: true, outcomeSummary: "24 tests passed")
        XCTAssertEqual(summary, "24 tests passed. Moving to the next step.")
    }

    func testFailureWordingDoesNotClaimSuccessOrReadRawError() {
        let summary = WandaSpeech.progressSummary(toolName: "run_shell_command", toolPreview: "swift test",
                                                  success: false,
                                                  outcomeSummary: #"{"stderr":"password=hunter2"}"#)
        XCTAssertEqual(summary, "The tests didn’t pass. I’m checking what went wrong.")
        XCTAssertFalse(summary?.contains("hunter2") == true)
        XCTAssertFalse(summary?.contains("stderr") == true)
    }

    func testJSONPreviewAndOutcomeAreNeverSpoken() {
        let json = #"{"password":"hunter2","api_key":"sk-abcdefghijklmnop"}"#
        let summary = WandaSpeech.progressSummary(toolName: "focus_app", toolPreview: json,
                                                  success: true, outcomeSummary: json)
        XCTAssertEqual(summary, "The window is in focus. Moving to the next step.")
        XCTAssertFalse(summary?.contains("hunter2") == true)
        XCTAssertFalse(summary?.contains("api_key") == true)
        XCTAssertFalse(summary?.contains("{") == true)
    }

    func testSensitiveOutcomeFallsBackToGenericProgress() {
        let secrets = [
            "password is hunter2",
            "Authorization: Bearer abcdefghijklmnop",
            "AKIAIOSFODNN7EXAMPLE",
            "token=abcdefghijklmnop",
            "contact user@example.com",
        ]
        for secret in secrets {
            let summary = WandaSpeech.progressSummary(toolName: "list_windows", success: true,
                                                      outcomeSummary: secret)
            XCTAssertEqual(summary, "I’ve checked the open windows. Moving to the next step.", secret)
            XCTAssertFalse(summary?.contains(secret) == true)
        }
    }

    func testTechnicalOutcomeFallsBackToGenericProgress() {
        for outcome in ["exit code 0", #"{"result":"ready"}"#, "See https://example.com/output"] {
            XCTAssertEqual(WandaSpeech.progressSummary(toolName: "browser_navigate", success: true,
                                                       outcomeSummary: outcome),
                           "The page is open. Moving to the next step.")
        }
    }

    func testOutcomeIsBounded() {
        let outcome = String(repeating: "A useful result with more detail ", count: 30)
        let summary = WandaSpeech.progressSummary(toolName: "web_fetch", success: true, outcomeSummary: outcome)
        XCTAssertNotNil(summary)
        XCTAssertLessThanOrEqual(summary?.count ?? .max, 140)
        XCTAssertTrue(summary?.hasSuffix("Moving to the next step.") == true)
    }

    func testRoutineAndUnknownToolsStaySilent() {
        for name in ["read_file", "grep", "glob", "mouse", "keyboard", "todo_write", "mystery_tool"] {
            XCTAssertNil(WandaSpeech.progressSummary(toolName: name, success: true), name)
        }
    }

    // MARK: Progress pacing

    private let start = Date(timeIntervalSince1970: 1_000)

    func testFirstProgressIsAllowedAndRecordingReturnsANewValue() {
        let budget = WandaSpeech.ProgressBudget()
        XCTAssertTrue(budget.shouldSpeak(milestone: "Checking windows", at: start))
        let recorded = budget.recording(milestone: "Checking windows", at: start)
        XCTAssertNil(budget.lastUpdateAt)
        XCTAssertEqual(recorded.lastUpdateAt, start)
        XCTAssertEqual(recorded.lastMilestone, "checking windows")
    }

    func testOrdinaryUpdatesWaitForTheDefaultInterval() {
        let budget = WandaSpeech.ProgressBudget().recording(milestone: "First", at: start)
        XCTAssertFalse(budget.shouldSpeak(milestone: "Second", at: start.addingTimeInterval(15.9)))
        XCTAssertTrue(budget.shouldSpeak(milestone: "Second", at: start.addingTimeInterval(16)))
    }

    func testDuplicateMilestoneIsSuppressedEvenAfterInterval() {
        let budget = WandaSpeech.ProgressBudget().recording(milestone: "  Checking   Windows ", at: start)
        XCTAssertFalse(budget.shouldSpeak(milestone: "checking windows", at: start.addingTimeInterval(60)))
        XCTAssertFalse(budget.shouldSpeak(milestone: "CHECKING WINDOWS", at: start.addingTimeInterval(60),
                                          significantChange: true))
    }

    func testSignificantChangeCanSpeakEarlyButNotImmediately() {
        let budget = WandaSpeech.ProgressBudget().recording(milestone: "First", at: start)
        XCTAssertFalse(budget.shouldSpeak(milestone: "Tests failed", at: start.addingTimeInterval(3.9),
                                          significantChange: true))
        XCTAssertTrue(budget.shouldSpeak(milestone: "Tests failed", at: start.addingTimeInterval(4),
                                         significantChange: true))
    }

    func testRequestedIntervalIsClampedToTwelveThroughTwentySeconds() {
        let budget = WandaSpeech.ProgressBudget().recording(milestone: "First", at: start)
        XCTAssertFalse(budget.shouldSpeak(milestone: "Second", at: start.addingTimeInterval(11.9),
                                          minimumInterval: 1))
        XCTAssertTrue(budget.shouldSpeak(milestone: "Second", at: start.addingTimeInterval(12),
                                         minimumInterval: 1))
        XCTAssertFalse(budget.shouldSpeak(milestone: "Second", at: start.addingTimeInterval(19.9),
                                          minimumInterval: 120))
        XCTAssertTrue(budget.shouldSpeak(milestone: "Second", at: start.addingTimeInterval(20),
                                         minimumInterval: 120))
    }

    func testInvalidClockAndEmptyMilestonesAreSilent() {
        let budget = WandaSpeech.ProgressBudget().recording(milestone: "First", at: start)
        XCTAssertFalse(budget.shouldSpeak(milestone: "Second", at: start.addingTimeInterval(-1)))
        XCTAssertFalse(budget.shouldSpeak(milestone: "  \n ", at: start.addingTimeInterval(60)))
        XCTAssertEqual(budget.recording(milestone: " ", at: start.addingTimeInterval(60)), budget)
    }
}
