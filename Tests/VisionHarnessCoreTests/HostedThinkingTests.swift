import XCTest
@testable import VisionHarnessCore

/// How Kimi, Moonshot, DeepSeek, Fireworks and Z.ai are asked to think, and how their reasoning goes back to them on
/// the turns that follow.
final class HostedThinkingTests: XCTestCase {
    override func setUp() {
        super.setUp()
        OpenAIClient.protocolClassesForTesting = [StubServer.self]
        ReasoningEffortCache.shared.reset()
    }

    override func tearDown() {
        OpenAIClient.protocolClassesForTesting = nil
        StubServer.handler = nil
        ReasoningEffortCache.shared.reset()
        super.tearDown()
    }

    private func route(_ baseURL: String, model: String, temperature: Double? = nil) -> ProviderProfile {
        var profile = ProviderProfile(kind: .openAICompat, name: "r", baseURL: baseURL, model: model)
        profile.temperature = temperature
        return profile
    }

    private let deepseek = "https://api.deepseek.com"
    private let moonshot = "https://api.moonshot.ai/v1"
    private let kimiCode = "https://api.kimi.ai/coding/v1"
    private let fireworks = "https://api.fireworks.ai/inference/v1"

    private let tool = ToolSpec(name: "read_file", description: "Read a file",
                                parameters: #"{"type":"object","properties":{"path":{"type":"string"}}}"#)

    private func body(_ route: ProviderProfile, _ level: ThinkingLevel?, messages: [LLMMessage] = [.user("hi")],
                      tools: [ToolSpec] = []) throws -> [String: Any] {
        let data = try OpenAIClient(profile: route).makeBody(
            LLMRequest(systemPrompt: "", messages: messages, tools: tools, model: route.model, thinking: level))
        return try JSONSerialization.jsonObject(with: data) as! [String: Any]
    }

    // MARK: Asking

    func testDeepSeekSwitchesThinkingWithItsOwnObjectAndWords() throws {
        let r = route(deepseek, model: "deepseek-v4-pro")
        let expected: [ThinkingLevel: String] = [.low: "low", .medium: "high", .high: "high", .max: "max"]
        for (level, word) in expected {
            let b = try body(r, level)
            XCTAssertEqual((b["thinking"] as? [String: Any])?["type"] as? String, "enabled", "\(level)")
            XCTAssertEqual(b["reasoning_effort"] as? String, word, "\(level)")
            XCTAssertNil(b["chat_template_kwargs"])
        }
        let off = try body(r, .off)
        XCTAssertEqual((off["thinking"] as? [String: Any])?["type"] as? String, "disabled")
        XCTAssertNil(off["reasoning_effort"])
        XCTAssertNil(try body(r, nil)["thinking"], "no level: left to DeepSeek")
    }

    func testKimiK31ProAlwaysThinksAndKeepsItsOwnTemperature() throws {
        for r in [route(moonshot, model: "kimi-k3.1-pro", temperature: 0.3), route(kimiCode, model: "k3.1-pro", temperature: 0.3)] {
            let expected: [ThinkingLevel: String] = [.off: "low", .low: "low", .medium: "high", .high: "high", .max: "max"]
            for (level, word) in expected {
                let b = try body(r, level)
                XCTAssertEqual(b["reasoning_effort"] as? String, word, "\(r.baseURL) \(level)")
                XCTAssertNil(b["temperature"], "K3.1 Pro fixes its temperature")
                XCTAssertNil(b["thinking"])
            }
        }
        // Another Kimi model may stop thinking, and keeps the temperature the user set.
        let k2 = route(kimiCode, model: "kimi-for-coding", temperature: 0.3)
        XCTAssertNil(try body(k2, .off)["reasoning_effort"])
        XCTAssertEqual(try body(k2, .medium)["reasoning_effort"] as? String, "high")
        XCTAssertEqual(try body(k2, .high)["temperature"] as? Double, 0.3)
    }

    func testFireworksTopsOutAtHigh() throws {
        let r = route(fireworks, model: "accounts/fireworks/models/kimi-k3p1-pro")
        let expected: [ThinkingLevel: String] = [.low: "low", .medium: "medium", .high: "high", .max: "high"]
        for (level, word) in expected {
            XCTAssertEqual(try body(r, level)["reasoning_effort"] as? String, word, "\(level)")
        }
        XCTAssertNil(try body(r, .off)["reasoning_effort"])
        XCTAssertNil(try body(r, .max)["thinking"], "never both thinking and reasoning_effort: Fireworks refuses that")
    }

    func testOtherHostedAPIsAreUnchanged() throws {
        let openai = route("https://api.openai.com/v1", model: "gpt-5.2")
        XCTAssertEqual(try body(openai, .max)["reasoning_effort"] as? String, "xhigh")
        XCTAssertNil(try body(openai, .max)["thinking"])
        XCTAssertNil(HostedThinking.family(of: openai, model: "gpt-5.2"))
        XCTAssertFalse(HostedThinking.replaysReasoning(openai))
        XCTAssertFalse(HostedThinking.replaysReasoning(route("http://spark.local:8002/v1", model: "deepseek-v4-flash")))
    }

    // MARK: Giving it back

    func testTheStateRoundTripsAndIgnoresBedrocks() {
        let state = HostedThinking.state(reasoning: "Let me look at main.swift.")
        XCTAssertEqual(HostedThinking.reasoning(fromState: state), "Let me look at main.swift.")
        XCTAssertNil(HostedThinking.state(reasoning: ""))
        XCTAssertNil(HostedThinking.reasoning(fromState: nil))
        XCTAssertNil(HostedThinking.reasoning(fromState: #"[{"reasoningContent":{"reasoningText":{"text":"x","signature":"s"}}}]"#),
                     "Bedrock's signed state is not ours")
        XCTAssertNil(BedrockConverse.replayBlocks(LLMMessage(role: .assistant, content: "", providerState: state)),
                     "and ours is not Bedrock's")
    }

    func testReasoningGoesBackOnEveryAssistantTurn() throws {
        var first = LLMMessage.assistant("", calls: [ToolCall(id: "c1", name: "read_file", arguments: #"{"path":"a"}"#)])
        first.providerState = HostedThinking.state(reasoning: "Read a first.")
        var second = LLMMessage.assistant("Done.")
        second.providerState = HostedThinking.state(reasoning: "That answers it.")
        let messages: [LLMMessage] = [.user("go"), first, .toolResult(id: "c1", name: "read_file", output: "x"), second, .user("again")]
        for r in [route(deepseek, model: "deepseek-v4-pro"), route(moonshot, model: "kimi-k3.1-pro"),
                  route(fireworks, model: "accounts/fireworks/models/glm-5p3"),
                  route("https://api.z.ai/api/coding/paas/v4", model: "glm-5.4")] {
            let wire = try body(r, .high, messages: messages, tools: [tool])["messages"] as! [[String: Any]]
            let assistants = wire.filter { $0["role"] as? String == "assistant" }
            XCTAssertEqual(assistants.map { $0["reasoning_content"] as? String }, ["Read a first.", "That answers it."], r.baseURL)
        }
        // A server that never asked for it doesn't get it.
        let wire = try body(route("https://api.openai.com/v1", model: "gpt-5.2"), .high, messages: messages, tools: [tool])["messages"] as! [[String: Any]]
        XCTAssertTrue(wire.allSatisfy { $0["reasoning_content"] == nil })
    }

    func testDeepSeekGetsAnEmptyReasoningWhereItsWasLost() throws {
        // A turn rebuilt by compaction (or answered by another route) has no reasoning: DeepSeek refuses a request
        // with tools whose assistant turns lack the field.
        let lost = LLMMessage.assistant("", calls: [ToolCall(id: "c1", name: "read_file", arguments: "{}")])
        let messages: [LLMMessage] = [.user("go"), lost, .toolResult(id: "c1", name: "read_file", output: "x")]
        let r = route(deepseek, model: "deepseek-flash")
        let withTools = try body(r, .high, messages: messages, tools: [tool])["messages"] as! [[String: Any]]
        XCTAssertEqual(withTools.first { $0["role"] as? String == "assistant" }?["reasoning_content"] as? String, "")
        let withoutTools = try body(r, .high, messages: messages)["messages"] as! [[String: Any]]
        XCTAssertNil(withoutTools.first { $0["role"] as? String == "assistant" }?["reasoning_content"], "without tools it's ignored: none sent")
        let kimi = try body(route(moonshot, model: "kimi-k3.1-pro"), .high, messages: messages, tools: [tool])["messages"] as! [[String: Any]]
        XCTAssertNil(kimi.first { $0["role"] as? String == "assistant" }?["reasoning_content"], "only DeepSeek needs the empty one")
    }

    /// The whole loop through a stubbed DeepSeek: the reasoning streams as thinking, comes back on `.done`, rides on
    /// the assistant turn, and is on the wire of the next request.
    func testAToolTurnsReasoningStreamsAndGoesBackToDeepSeek() async throws {
        let bodies = BodyLog()
        StubServer.reset { request in
            bodies.append(Self.bodyData(request))
            var out = ""
            for piece in ["I should ", "read a."] {
                out += #"data: {"choices":[{"delta":{"reasoning_content":"\#(piece)"}}]}"# + "\n\n"
            }
            out += #"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"read_file","arguments":"{\"path\":\"a\"}"}}]}}]}"# + "\n\n"
            out += #"data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}]}"# + "\n\n"
            out += "data: [DONE]\n\n"
            return .init(body: out)
        }
        let client = OpenAIClient(profile: route(deepseek, model: "deepseek-v4-pro"))
        let request = LLMRequest(systemPrompt: "", messages: [.user("go")], tools: [tool], model: "deepseek-v4-pro", thinking: .high)
        var thinking = ""
        var state: String?
        var calls: [ToolCall] = []
        for try await event in client.stream(request) {
            switch event {
            case .reasoning(let r): thinking += r
            case .done(let c, _, _, let s): calls = c; state = s
            case .text: break
            }
        }
        XCTAssertEqual(thinking, "I should read a.", "shown under Thinking…")
        XCTAssertEqual(calls.map(\.name), ["read_file"])
        XCTAssertEqual(HostedThinking.reasoning(fromState: state), "I should read a.")

        var assistant = LLMMessage.assistant("", calls: calls)
        assistant.providerState = state
        let next = LLMRequest(systemPrompt: "", messages: [.user("go"), assistant, .toolResult(id: "c1", name: "read_file", output: "x")],
                              tools: [tool], model: "deepseek-v4-pro", thinking: .high)
        for try await _ in client.stream(next) {}
        let sent = try XCTUnwrap(bodies.all.last.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        let wire = sent["messages"] as! [[String: Any]]
        XCTAssertEqual(wire.first { $0["role"] as? String == "assistant" }?["reasoning_content"] as? String, "I should read a.")
        XCTAssertEqual((sent["thinking"] as? [String: Any])?["type"] as? String, "enabled")
        XCTAssertEqual(StubServer.paths.last, "/chat/completions", "DeepSeek's address has no /v1")
    }

    func testAPlainJSONReplyKeepsItsReasoningToo() async throws {
        let body = #"{"choices":[{"message":{"role":"assistant","reasoning_content":"Hmm.","content":"Hi"},"finish_reason":"stop"}]}"#
        StubServer.reset { _ in .init(body: body, contentType: "application/json") }
        let client = OpenAIClient(profile: route(moonshot, model: "kimi-k3.1-pro"))
        var state: String?
        for try await event in client.stream(LLMRequest(systemPrompt: "", messages: [.user("hi")], tools: [], model: "kimi-k3.1-pro")) {
            if case .done(_, _, _, let s) = event { state = s }
        }
        XCTAssertEqual(HostedThinking.reasoning(fromState: state), "Hmm.")
    }

    func testAServiceThatDoesntWantItBackKeepsNoState() async throws {
        StubServer.reset { _ in
            .init(body: #"data: {"choices":[{"delta":{"reasoning_content":"thinking"}}]}"# + "\n\n" + StubServer.sse("Hi"))
        }
        let client = OpenAIClient(profile: route("http://spark.local:8002/v1", model: "qwen3.8"))
        var state: String? = "unset"
        for try await event in client.stream(LLMRequest(systemPrompt: "", messages: [.user("hi")], tools: [], model: "qwen3.8")) {
            if case .done(_, _, _, let s) = event { state = s }
        }
        XCTAssertNil(state)
    }

    // MARK: Helpers

    private static func bodyData(_ request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let n = stream.read(&buffer, maxLength: buffer.count)
            if n <= 0 { break }
            data.append(buffer, count: n)
        }
        return data
    }
}

/// Request bodies a stub saw, in order.
private final class BodyLog: @unchecked Sendable {
    private let lock = NSLock()
    private var bodies: [Data] = []
    func append(_ data: Data) { lock.lock(); bodies.append(data); lock.unlock() }
    var all: [Data] { lock.lock(); defer { lock.unlock() }; return bodies }
}
