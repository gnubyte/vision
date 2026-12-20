import XCTest
@testable import VisionHarnessCore

/// Periscope capture: open-model turns are recorded with how the person took them, in the `periscope.trace/1`
/// format Periscope's Strands screen reads.
final class PeriscopeCaptureTests: XCTestCase {
    private var folder: URL!

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("periscope-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    private func transcript(_ question: String, answer: String, prior: [LLMMessage] = []) -> [LLMMessage] {
        prior + [
            LLMMessage(role: .user, content: question),
            LLMMessage(role: .assistant, content: "", toolCalls: [ToolCall(id: "c1", name: "read_file", arguments: #"{"file_path":"a.swift"}"#)]),
            LLMMessage(role: .tool, content: "let x = 1", toolCallID: "c1", name: "read_file"),
            LLMMessage(role: .assistant, content: answer),
        ]
    }

    func testOnlyOpenModelsAreRecorded() {
        XCTAssertTrue(PeriscopeCapture.isOpenModel(model: "qwen3.5-27b", privateRoute: false))
        XCTAssertTrue(PeriscopeCapture.isOpenModel(model: "kimi-for-coding", privateRoute: false))
        XCTAssertTrue(PeriscopeCapture.isOpenModel(model: "gpt-oss-120b", privateRoute: false))
        XCTAssertTrue(PeriscopeCapture.isOpenModel(model: "anything-on-my-box", privateRoute: true), "a private server's model")
        XCTAssertFalse(PeriscopeCapture.isOpenModel(model: "claude-opus-5-5", privateRoute: false))
        XCTAssertFalse(PeriscopeCapture.isOpenModel(model: "gpt-5.2", privateRoute: false))
        XCTAssertFalse(PeriscopeCapture.isOpenModel(model: "gemini-3-pro", privateRoute: true), "never a closed model, even through a proxy")
    }

    func testTheNextMessageJudgesTheAnswer() {
        XCTAssertEqual(PeriscopeCapture.classify("thanks!").0, .accepted)
        XCTAssertEqual(PeriscopeCapture.classify("Perfect, now add tests").1, .followup)
        XCTAssertEqual(PeriscopeCapture.classify("lgtm").0, .accepted)
        XCTAssertEqual(PeriscopeCapture.classify("👍").0, .accepted)
        XCTAssertEqual(PeriscopeCapture.classify("no, use the other API").0, .corrected)
        XCTAssertEqual(PeriscopeCapture.classify("That's not what I asked").0, .corrected)
        XCTAssertEqual(PeriscopeCapture.classify("still broken: same error").0, .corrected)
        // Whole words only.
        XCTAssertEqual(PeriscopeCapture.classify("now add a README").1, .movedOn, "\"now\" is not \"no\"")
        XCTAssertEqual(PeriscopeCapture.classify("yesterday's build failed").1, .movedOn)
        XCTAssertEqual(PeriscopeCapture.classify("Add caching to the loader").0, .accepted)
        XCTAssertEqual(PeriscopeCapture.classify("Add caching to the loader").1, .movedOn, "moving on is a weak accept")
    }

    func testATurnIsRecordedThenJudgedAndACorrectionIsLinked() throws {
        let capture = PeriscopeChatCapture(chatID: "chat-1", folder: folder)
        capture.record(title: "Parser", model: "qwen3.5-27b", route: "Spark",
                       transcript: transcript("make it faster", answer: "Use a lookup table."), response: "Use a lookup table.")
        capture.heard("no, keep the switch and cache instead")
        capture.record(title: "Parser", model: "qwen3.5-27b", route: "Spark",
                       transcript: transcript("no, keep the switch and cache instead", answer: "Cached the switch result."),
                       response: "Cached the switch result.")
        capture.heard("perfect, thanks")

        let episodes = capture.episodes
        XCTAssertEqual(episodes.count, 2)
        XCTAssertEqual(episodes[0].verdict, .corrected)
        XCTAssertEqual(episodes[0].feedback, "no, keep the switch and cache instead")
        XCTAssertEqual(episodes[1].verdict, .accepted)
        XCTAssertEqual(episodes[1].signal, .followup)
        XCTAssertEqual(episodes[1].correctionOf, 1, "the accepted answer is linked to the one it fixed: a preference pair")
        XCTAssertNotNil(episodes[1].acceptedAt)
        // What the model saw ends with the question; the tool work is kept as steps; the answer is the response.
        XCTAssertEqual(episodes[0].messages.last?.role, "user")
        XCTAssertEqual(episodes[0].steps.map(\.role), ["assistant", "tool"])
        XCTAssertEqual(episodes[0].steps[0].toolCalls?.first?.name, "read_file")
        XCTAssertEqual(episodes[0].response, "Use a lookup table.")

        // On disk, one JSON object per line, in the shape Periscope reads.
        let text = try String(contentsOf: capture.file, encoding: .utf8)
        let lines = text.split(separator: "\n")
        XCTAssertEqual(lines.count, 2)
        let first = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[1].utf8)) as? [String: Any])
        XCTAssertEqual(first["format"] as? String, "periscope.trace/1")
        XCTAssertEqual(first["verdict"] as? String, "accepted")
        XCTAssertEqual(first["correction_of"] as? Int, 1)
        XCTAssertEqual(first["response"] as? String, "Cached the switch result.")
        XCTAssertNotNil(first["accepted_at"] as? String)
        let message = try XCTUnwrap((first["messages"] as? [[String: Any]])?.last)
        XCTAssertEqual(message["role"] as? String, "user")

        // A later run picks the file back up and keeps numbering turns.
        let again = PeriscopeChatCapture(chatID: "chat-1", folder: folder)
        XCTAssertEqual(again.episodes.count, 2)
        again.record(title: "Parser", model: "qwen3.5-27b", route: "Spark",
                     transcript: transcript("now docs", answer: "Added docs."), response: "Added docs.")
        XCTAssertEqual(again.episodes.last?.turn, 3)
        XCTAssertNil(again.episodes.last?.correctionOf)
    }

    func testExplicitMarksAndGoals() {
        let capture = PeriscopeChatCapture(chatID: "chat-2", folder: folder)
        XCTAssertFalse(capture.mark(.accepted), "nothing to mark yet")
        capture.record(title: "T", model: "glm-5", route: "Z.ai", transcript: transcript("q1", answer: "a1"), response: "a1")
        capture.record(title: "T", model: "glm-5", route: "Z.ai", transcript: transcript("q2", answer: "a2"), response: "a2")
        // The reply's menu marks the answer it was opened on, not only the last.
        XCTAssertTrue(capture.mark(.accepted, note: "great answer", response: "a1"))
        XCTAssertEqual(capture.episodes[0].verdict, .accepted)
        XCTAssertEqual(capture.episodes[0].signal, .explicit)
        XCTAssertEqual(capture.episodes[0].feedback, "great answer")
        // A goal that ends complete accepts its last answer, unless the person already judged it.
        capture.goalCompleted()
        XCTAssertEqual(capture.episodes[1].verdict, .accepted)
        XCTAssertEqual(capture.episodes[1].signal, .goalComplete)
        capture.mark(.corrected, note: "actually no")
        capture.goalCompleted()
        XCTAssertEqual(capture.episodes[1].verdict, .corrected)
        // An empty answer isn't recorded.
        XCTAssertNil(capture.record(title: "T", model: "glm-5", route: "Z.ai", transcript: [], response: "  "))
    }

    func testAutomaticMessagesAndLongContextAreLeftOut() {
        var prior: [LLMMessage] = []
        for i in 0..<60 {
            prior.append(LLMMessage(role: .user, content: "question \(i) " + String(repeating: "x", count: 2_000)))
            prior.append(LLMMessage(role: .assistant, content: "answer \(i)"))
        }
        prior.append(LLMMessage(role: .user, content: "[Automatic message: you have used your whole step budget.]", imageSource: "step limit"))
        let (context, _) = PeriscopeCapture.split(transcript("final question", answer: "done", prior: prior))
        XCTAssertLessThanOrEqual(context.count, PeriscopeCapture.maxContextMessages)
        XCTAssertLessThanOrEqual(context.reduce(0) { $0 + $1.content.count }, PeriscopeCapture.maxContextLength + 10_000)
        XCTAssertEqual(context.last?.content, "final question")
        XCTAssertFalse(context.contains { $0.content.contains("Automatic message") })
        // A huge tool result is cut.
        let big = PeriscopeCapture.messages(from: [LLMMessage(role: .tool, content: String(repeating: "y", count: 50_000), name: "grep")])
        XCTAssertLessThan(big[0].content.count, 7_000)
    }
}
