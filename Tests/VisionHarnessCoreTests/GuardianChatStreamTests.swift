import XCTest
@testable import VisionHarnessCore

/// Answers a Guardian chat message with a scripted SSE body. Guardian's chat stream goes through `URLSession.shared`,
/// so this is registered for the test's duration only, and answers only its own host.
final class GuardianChatStub: URLProtocol, @unchecked Sendable {
    static let host = "guardian-stub.test"
    private static let lock = NSLock()
    nonisolated(unsafe) private static var body = ""

    static func reply(_ sse: String) { lock.withLock { body = sse } }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == host }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let body = Self.lock.withLock { Self.body }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "text/event-stream"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class GuardianChatStreamTests: XCTestCase {
    override func setUp() {
        URLProtocol.registerClass(GuardianChatStub.self)
    }

    override func tearDown() {
        URLProtocol.unregisterClass(GuardianChatStub.self)
    }

    private func client() -> GuardianChatClient {
        let route = ProviderProfile(kind: .guardian, name: "Guardian", baseURL: "https://\(GuardianChatStub.host)",
                                    apiKey: "token", model: ProviderProfile.guardianPersonModel("p1"))
        let client = GuardianChatClient(profile: route)
        client.bind(chatID: "chat-1", onChatCreated: { _ in })
        return client
    }

    private func run(_ sse: String) async -> (text: String, error: Error?) {
        GuardianChatStub.reply(sse)
        let request = LLMRequest(systemPrompt: "", messages: [LLMMessage(role: .user, content: "hi")], tools: [], model: "m")
        var text = ""
        do {
            for try await event in client().stream(request) {
                if case .text(let delta) = event { text += delta }
            }
            return (text, nil)
        } catch {
            return (text, error)
        }
    }

    func testAReplyThatEndsWithDoneIsComplete() async {
        let result = await run("event: delta\ndata: {\"text\":\"Hello there\"}\n\nevent: done\ndata: {\"tokensIn\":3,\"tokensOut\":2}\n\n")
        XCTAssertNil(result.error)
        XCTAssertEqual(result.text, "Hello there")
    }

    func testAReplyCutOffBeforeDoneIsAnErrorNotAnAnswer() async {
        let result = await run("event: delta\ndata: {\"text\":\"Half an ans\"}\n\n")
        guard let error = result.error as? LLMError else {
            return XCTFail("a stream that closed without done must not be kept as the whole reply: \(String(describing: result.error))")
        }
        XCTAssertTrue(error.errorDescription?.contains("cut off") ?? false, "\(error)")
    }

    func testAReplyCutOffAfterGuardianTookTheMessageIsNotSentAgain() async {
        // Guardian has the message (and may be running its tools on it): a retry would post it a second time, and
        // keep doing so for as long as something between here and Guardian cuts long replies off.
        let result = await run("event: accepted\ndata: {\"chatId\":\"chat-1\"}\n\nevent: delta\ndata: {\"text\":\"Half an ans\"}\n\n")
        let error = try? XCTUnwrap(result.error)
        XCTAssertNotNil(error)
        XCTAssertEqual(error.map { RequestRetry.disposition(for: $0) }, .fail, "not retried: that would re-post the message")
        XCTAssertTrue((error as? LLMError)?.errorDescription?.contains("cut off") ?? false)
        XCTAssertEqual(result.text, "Half an ans", "what arrived is still shown")
    }

    func testAStreamThatClosedBeforeAnythingArrivedIsRetried() async {
        let result = await run("")
        let error = try? XCTUnwrap(result.error)
        XCTAssertEqual(error.map { RequestRetry.disposition(for: $0) }, .untilAvailable)
    }
}
