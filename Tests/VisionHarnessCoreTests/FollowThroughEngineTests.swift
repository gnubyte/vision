import XCTest
@testable import VisionHarnessCore

/// The engine asking a reply that stopped short to follow through, instead of ending the run there.
final class FollowThroughEngineTests: XCTestCase {
    /// Replies in order, each with its own finish reason; "done" once the script runs out.
    private final class Script: LLMClient, @unchecked Sendable {
        struct Turn {
            var text = ""
            var calls: [ToolCall] = []
            var finish = "stop"
        }
        private let lock = NSLock()
        private var turns: [Turn]
        private(set) var requests: [LLMRequest] = []
        init(_ turns: [Turn]) { self.turns = turns }

        func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMStreamEvent, Error> {
            let turn: Turn = lock.withLock {
                requests.append(request)
                return turns.isEmpty ? Turn(text: "done") : turns.removeFirst()
            }
            return AsyncThrowingStream { continuation in
                if !turn.text.isEmpty { continuation.yield(.text(turn.text)) }
                continuation.yield(.done(calls: turn.calls, finish: turn.finish, usage: nil))
                continuation.finish()
            }
        }
        func listModels() async throws -> [String] { ["m"] }
    }

    private func run(_ script: Script, iterations: Int = 12) async throws -> RunResult {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
        let engine = Engine.autoApproving(client: script, registry: ToolRegistry(tools: [EchoTool()]),
                                          systemPrompt: "system",
                                          config: .init(maxIterations: iterations, toolTimeout: 5, model: "m"),
                                          workspace: root, policy: PermissionPolicy(preset: .workspaceWrite, workspaceRoot: root))
        return try await engine.run(messages: [], userText: "go") { _ in }
    }

    private let echo = ToolCall(id: "1", name: "echo", arguments: #"{"text":"hi"}"#)

    private func followUps(_ result: RunResult) -> [LLMMessage] {
        result.messages.filter { $0.role == .user && $0.imageSource == FollowThrough.source }
    }

    func testAnAnnouncedStepAfterToolWorkIsFollowedThrough() async throws {
        let script = Script([.init(calls: [echo]), .init(text: "Now let me echo it again."),
                             .init(calls: [ToolCall(id: "2", name: "echo", arguments: #"{"text":"again"}"#)]),
                             .init(text: "Echoed twice.")])
        let result = try await run(script)
        XCTAssertEqual(result.finalText, "Echoed twice.")
        XCTAssertEqual(followUps(result).count, 1)
        XCTAssertTrue(followUps(result)[0].content?.contains("Now let me echo it again.") == true)
        XCTAssertEqual(result.messages.filter { $0.role == .tool }.count, 2, "the announced call did run")
    }

    func testTheModelIsAskedAtMostTwiceInARow() async throws {
        let script = Script([.init(calls: [echo])] + Array(repeating: .init(text: "Let me check."), count: 6))
        let result = try await run(script)
        XCTAssertEqual(followUps(result).count, FollowThrough.maxInARow)
        XCTAssertEqual(result.finalText, "Let me check.")
        XCTAssertFalse(result.hitIterationLimit)
    }

    func testAConversationalPromiseBeforeAnyToolWorkEndsTheRun() async throws {
        let result = try await run(Script([.init(text: "I'll write to ann@example.com.")]))
        XCTAssertTrue(followUps(result).isEmpty)
        XCTAssertEqual(result.messages.count, 2)
    }

    func testWaitingOnBackgroundWorkEndsTheRun() async throws {
        let script = Script([.init(calls: [echo]), .init(text: "Started it; I'll pick up the results when it's done.")])
        let result = try await run(script)
        XCTAssertTrue(followUps(result).isEmpty)
        XCTAssertEqual(result.finalText, "Started it; I'll pick up the results when it's done.")
    }

    func testABlankReplyAfterAnAnnouncementIsAskedAgain() async throws {
        let script = Script([.init(text: "Let me echo it.", calls: [echo]), .init(text: ""), .init(text: "Echoed.")])
        let result = try await run(script)
        XCTAssertEqual(result.finalText, "Echoed.")
        XCTAssertEqual(result.messages.filter { $0.imageSource == "empty reply" }.count, 1)
    }

    func testAReplyCutOffByTheOutputLimitIsContinued() async throws {
        let script = Script([.init(text: "The answer is", finish: "length"), .init(text: " 42.")])
        let result = try await run(script)
        XCTAssertEqual(result.finalText, " 42.")
        XCTAssertEqual(followUps(result).count, 1)
        XCTAssertEqual(result.messages.map(\.role), [.user, .assistant, .user, .assistant])
    }

    func testABlankCutOffTurnIsLeftOutAndTheNoteJoinsTheTrailingUserMessage() async throws {
        let script = Script([.init(text: "", finish: "length"), .init(text: "Short answer.")])
        let result = try await run(script)
        XCTAssertEqual(result.messages.map(\.role), [.user, .assistant], "no blank turn, no second user message in a row")
        XCTAssertTrue(result.messages[0].content?.hasPrefix("go\n\n[Automatic message") == true)
        XCTAssertEqual(result.finalText, "Short answer.")
    }

    func testAToolCallThatDidNotParseIsAskedForAgain() async throws {
        let lt = String(UnicodeScalar(60)), gt = String(UnicodeScalar(62))
        let broken = "\(lt)tool_call\(gt)\n{\"name\": \"echo\", \"arguments\": {\"text\": \n\(lt)/tool_call\(gt)"
        let script = Script([.init(text: broken), .init(calls: [echo]), .init(text: "Echoed.")])
        let result = try await run(script)
        XCTAssertEqual(followUps(result).count, 1)
        XCTAssertTrue(followUps(result)[0].content?.contains("could not be read") == true)
        XCTAssertEqual(result.finalText, "Echoed.")
    }
}
