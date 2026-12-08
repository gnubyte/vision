import XCTest
@testable import VisionHarnessCore

/// Messages sent while a run works ("steering"): they reach the model at its next step, and a run whose answer was
/// streaming when one arrived goes on to answer it instead of ending.
final class SteeringTests: XCTestCase {

    private func makeEngine(client: LLMClient, inbox: SteeringInbox, maxIterations: Int = 8) -> Engine {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
        return Engine(client: client,
                      registry: ToolRegistry(tools: [EchoTool()]),
                      systemPrompt: "system",
                      config: .init(maxIterations: maxIterations, toolTimeout: 5, model: "test"),
                      workspace: root,
                      policy: PermissionPolicy(preset: .workspaceWrite, workspaceRoot: root),
                      permissionGate: { _, _, _ in true },
                      steering: inbox)
    }

    /// Collects events off the engine's sink, which is called from the run's task.
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [EngineEvent] = []
        var events: [EngineEvent] {
            lock.lock(); defer { lock.unlock() }
            return storage
        }
        func record(_ event: EngineEvent) {
            lock.lock(); storage.append(event); lock.unlock()
        }
        var steered: [[SteerMessage]] {
            events.compactMap { if case .steered(let messages) = $0 { return messages } else { return nil } }
        }
    }

    func testAMessageSentDuringAToolCallReachesTheNextRequest() async throws {
        let inbox = SteeringInbox()
        let call = ToolCall(id: "c1", name: "echo", arguments: #"{"text":"ping"}"#)
        let client = ScriptedClient(turns: [.init(calls: [call]), .init(text: "switched to the other table")])
        let recorder = Recorder()

        // Posted when the tool starts: the model is between steps.
        let result = try await makeEngine(client: client, inbox: inbox)
            .run(messages: [], userText: "count the rows") { event in
                recorder.record(event)
                if case .toolStarted = event { inbox.post("actually use the orders table") }
            }

        XCTAssertEqual(result.finalText, "switched to the other table")
        // The second request carries: user, assistant+call, tool result, then the steering message — after the
        // result, so every call still has its answer.
        let second = try XCTUnwrap(client.requests.dropFirst().first).messages
        XCTAssertEqual(second.count, 4)
        XCTAssertEqual(second[second.count - 2].role, .tool)
        let steering = try XCTUnwrap(second.last)
        XCTAssertEqual(steering.role, .user)
        XCTAssertTrue(steering.content?.hasPrefix(SteeringInbox.header) ?? false)
        XCTAssertTrue(steering.content?.contains("actually use the orders table") ?? false)
        XCTAssertNil(steering.imageSource, "a message the user wrote, not an automatic one")
        XCTAssertEqual(SteeringInbox.unwrap(steering.content), "actually use the orders table")
        XCTAssertEqual(recorder.steered.count, 1)
        XCTAssertEqual(recorder.steered.first?.map(\.text), ["actually use the orders table"])
        XCTAssertFalse(inbox.hasWaiting)
    }

    func testAMessageSentWhileTheAnswerStreamsKeepsTheRunGoing() async throws {
        let inbox = SteeringInbox()
        let client = ScriptedClient(turns: [.init(text: "here is the summary"),
                                            .init(text: "and in French: voici le résumé")])
        let posted = Recorder()

        let result = try await makeEngine(client: client, inbox: inbox)
            .run(messages: [], userText: "summarise") { event in
                if case .textDelta = event, posted.events.isEmpty {
                    posted.record(event)
                    inbox.post("also in French please")
                }
            }

        XCTAssertEqual(client.requests.count, 2)
        XCTAssertEqual(result.finalText, "and in French: voici le résumé")
        // user, assistant, steering user, assistant
        XCTAssertEqual(result.messages.map(\.role), [.user, .assistant, .user, .assistant])
        XCTAssertEqual(SteeringInbox.unwrap(result.messages[2].content), "also in French please")
    }

    func testSeveralMessagesWaitingGoAsOneWithTheirAttachments() async throws {
        let inbox = SteeringInbox()
        let picture = MessageAttachment(kind: .image, name: "shot.png", data: Data([1, 2, 3]))
        inbox.post("first thought")
        inbox.post("second thought", attachments: [picture])
        let client = ScriptedClient(turns: [.init(text: "noted both")])
        let recorder = Recorder()

        let result = try await makeEngine(client: client, inbox: inbox)
            .run(messages: [], userText: "start") { event in recorder.record(event) }

        let request = try XCTUnwrap(client.requests.first).messages
        XCTAssertEqual(request.count, 2, "the prompt, then one steering message")
        XCTAssertTrue(request[1].content?.contains("first thought") ?? false)
        XCTAssertTrue(request[1].content?.contains("second thought") ?? false)
        XCTAssertEqual(request[1].attachments, [picture])
        XCTAssertEqual(SteeringInbox.unwrap(request[1].content), "first thought\n\nsecond thought")
        XCTAssertEqual(result.finalText, "noted both")
        XCTAssertEqual(recorder.steered.first?.map(\.text), ["first thought", "second thought"])
    }

    func testTheDeliveredCallbackNamesEachMessage() async throws {
        let inbox = SteeringInbox()
        let delivered = Recorder()
        inbox.onDelivered { message in delivered.record(.steered([message])) }
        let first = inbox.post("one")
        let second = inbox.post("two")
        let client = ScriptedClient(turns: [.init(text: "ok")])

        _ = try await makeEngine(client: client, inbox: inbox).run(messages: [], userText: "go") { _ in }

        XCTAssertEqual(delivered.steered.flatMap { $0.map(\.id) }, [first.id, second.id])
    }

    func testOnTheLastStepTheMessageWaitsForTheCaller() async throws {
        let inbox = SteeringInbox()
        let client = ScriptedClient(turns: [.init(text: "done"), .init(text: "never asked")])

        let result = try await makeEngine(client: client, inbox: inbox, maxIterations: 1)
            .run(messages: [], userText: "go") { event in
                if case .textDelta = event, !inbox.hasWaiting { inbox.post("late") }
            }

        XCTAssertEqual(client.requests.count, 1)
        XCTAssertEqual(result.finalText, "done")
        XCTAssertFalse(result.hitIterationLimit, "the model finished; the message is the next turn")
        XCTAssertEqual(inbox.takeRemaining().map(\.text), ["late"])
    }

    func testUnwrapLeavesOtherMessagesAlone() {
        XCTAssertNil(SteeringInbox.unwrap("an ordinary prompt"))
        XCTAssertNil(SteeringInbox.unwrap(nil))
        // A note the engine added to the message afterwards is not the user's.
        let wrapped = SteeringInbox.wrap(["use the other table"]) + "\n\n[Automatic message: two background agents finished.]"
        XCTAssertEqual(SteeringInbox.unwrap(wrapped), "use the other table")
    }

    func testWhatNeverReachedTheModelIsTheCallersToSend() {
        let inbox = SteeringInbox()
        inbox.post("  late  ")
        XCTAssertEqual(inbox.count, 1)
        let left = inbox.takeRemaining()
        XCTAssertEqual(left.map(\.text), ["late"])
        XCTAssertFalse(inbox.hasWaiting)
        XCTAssertTrue(inbox.takeRemaining().isEmpty)
    }
}
