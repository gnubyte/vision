import XCTest
@testable import VisionHarnessCore

/// Asking a busy run how it is going: the sentence a run of tool calls folds into, the status reply's request and
/// how its answer is read, and taking a message back from the inbox once it has been answered.
final class StatusReplyTests: XCTestCase {

    // MARK: The one-line tool summary

    func testCallsAreSaidInTheOrderTheyFirstHappened() {
        let calls = [("run_shell_command", "swift build", true), ("edit", "a.swift", true), ("edit", "b.swift", true),
                     ("run_shell_command", "swift test", true)]
        XCTAssertEqual(ToolRunSummary.sentence(calls.map { ($0.0, $0.1, $0.2) }), "Ran 2 commands, edited 2 files")
    }

    func testFileWorkCountsFilesAndFailuresAreCounted() {
        let calls = [("read_file", "a.swift", true), ("read_file", "a.swift", true), ("grep", "TODO", false)]
        XCTAssertEqual(ToolRunSummary.sentence(calls.map { ($0.0, $0.1, $0.2) }), "Read a file, searched the code, 1 failed")
    }

    func testManyKindsEndInAndMore() {
        let calls = ["read_file", "edit", "run_shell_command", "web_fetch", "browser_click"].map { ($0, "x", true) }
        XCTAssertEqual(ToolRunSummary.sentence(calls), "Read a file, edited a file, ran a command, 2 more")
        XCTAssertEqual(ToolRunSummary.sentence([]), "")
    }

    // MARK: The status reply

    func testTheRequestCarriesTheRunAndTheMessageWithNoTools() {
        let context = StatusReply.Context(task: "Add a totals row", elapsed: 200, todos: ["[done] Read report.py"],
                                          steps: ["Run pytest — 3 failed"], running: ("Run swift test", 95),
                                          message: "how is it going?")
        let request = StatusReply.request(context, model: "qwen4-35b-a3b")
        XCTAssertTrue(request.tools.isEmpty)
        XCTAssertEqual(request.model, "qwen4-35b-a3b")
        XCTAssertEqual(request.messages.count, 1)
        let text = String(describing: request.messages)
        for piece in ["Add a totals row", "3 min", "[done] Read report.py", "Run pytest — 3 failed",
                      "Run swift test (for 1 min)", "how is it going?"] {
            XCTAssertTrue(text.contains(piece), "missing \(piece)")
        }
        XCTAssertTrue(request.systemPrompt.contains("ANSWERED"))
    }

    func testTheVerdictLineDecidesWhetherTheAgentStillGetsTheMessage() {
        XCTAssertEqual(StatusReply.read("ANSWERED\nI'm running the tests — 2 min in."),
                       .init(relay: false, text: "I'm running the tests — 2 min in."))
        XCTAssertEqual(StatusReply.read("RELAY: Got it — I'll switch to the other table at my next step."),
                       .init(relay: true, text: "Got it — I'll switch to the other table at my next step."))
        XCTAssertEqual(StatusReply.read("<think>hmm</think>\nANSWERED — Build is done."),
                       .init(relay: false, text: "Build is done."))
        // No verdict: the safe way, the agent still gets it.
        XCTAssertEqual(StatusReply.read("Tests are running."), .init(relay: true, text: "Tests are running."))
        XCTAssertNil(StatusReply.read("ANSWERED\n  "))
    }

    func testAnAnsweredMessageIsTakenBackAndARelayedOneCarriesANote() {
        let inbox = SteeringInbox()
        let asked = inbox.post("how's it going?")
        let change = inbox.post("use the other table")
        XCTAssertTrue(inbox.isWaiting(asked.id))
        XCTAssertTrue(inbox.withdraw(asked.id))
        XCTAssertFalse(inbox.withdraw(asked.id), "gone once")
        XCTAssertTrue(inbox.annotate(change.id, with: StatusReply.relayNote("Got it.")))
        let delivered = inbox.deliver()
        XCTAssertEqual(delivered.map(\.id), [change.id])
        XCTAssertTrue(delivered[0].text.hasPrefix("use the other table\n\n(While you were busy"))
        XCTAssertFalse(inbox.annotate(change.id, with: "late"), "already read by the agent")
    }
}
