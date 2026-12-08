import XCTest
@testable import VisionHarnessCore

/// Answers Ludworks Browser's agent API on 127.0.0.1 from a table, and keeps what each request carried.
final class LudworksStub: URLProtocol, @unchecked Sendable {
    struct Seen: Sendable {
        var method: String
        var path: String
        var authorization: String
        var session: String
        var label: String
        var client: String
        var body: String
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var answers: [String: (Int, String)] = [:]
    nonisolated(unsafe) private static var seen: [Seen] = []

    static func answer(_ answers: [String: (Int, String)]) {
        lock.withLock {
            self.answers = answers
            seen = []
        }
    }

    static var requests: [Seen] { lock.withLock { seen } }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "127.0.0.1" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let path = url.path
        let seen = Seen(method: request.httpMethod ?? "", path: path,
                        authorization: request.value(forHTTPHeaderField: "Authorization") ?? "",
                        session: request.value(forHTTPHeaderField: "X-Lwb-Session") ?? "",
                        label: request.value(forHTTPHeaderField: "X-Lwb-Label") ?? "",
                        client: request.value(forHTTPHeaderField: "X-Lwb-Client") ?? "",
                        body: Self.body(of: request))
        let answer = Self.lock.withLock { () -> (Int, String) in
            Self.seen.append(seen)
            return Self.answers[path] ?? (404, #"{"error":"no such route"}"#)
        }
        let response = HTTPURLResponse(url: url, statusCode: answer.0, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(answer.1.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    /// The request's body: URLSession hands it to a protocol as a stream.
    static func body(of request: URLRequest) -> String {
        if let data = request.httpBody { return String(decoding: data, as: UTF8.self) }
        guard let stream = request.httpBodyStream else { return "" }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return String(decoding: data, as: UTF8.self)
    }
}

/// Vision's client for the user's own Ludworks Browser: where it finds the browser, what each call sends, how answers
/// and failures read — and that the access token never shows in any of them.
final class LudworksBrowserTests: XCTestCase {
    private var profile: URL!
    private let token = "lwb-7f3a-secret-token"

    override func setUp() {
        super.setUp()
        profile = FileManager.default.temporaryDirectory.appendingPathComponent("lwb-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: profile)
        super.tearDown()
    }

    private func writeEndpoint(_ text: String) throws {
        try Data(text.utf8).write(to: profile.appendingPathComponent(LudworksBrowser.endpointFile))
    }

    private func browser(alive: Bool = true) -> LudworksBrowser {
        LudworksBrowser(profile: profile, protocolClasses: [LudworksStub.self], pidAlive: { _ in alive })
    }

    private func navigate(_ chat: BrowserChat) throws -> BrowserCall {
        BrowserCall(tool: BrowserCatalog.navigate, args: try BrowserCatalog.coerce(BrowserCatalog.navigate, ["url": "example.com"]),
                    chat: chat)
    }

    func testACallCarriesTheTokenAndTheChatAndReadsTheResult() async throws {
        try writeEndpoint(#"{"port":4242,"token":"\#(token)","pid":0}"#)
        LudworksStub.answer(["/v1/call": (200, #"{"content":[{"type":"text","text":"Tab 3 — https://example.com/"},{"type":"image","data":"AQID","mimeType":"image/jpeg"}],"isError":false}"#)])
        let chat = BrowserChat(id: "chat-7", title: "Fix the\nlogin page")
        let result = await browser().call(try navigate(chat))

        XCTAssertFalse(result.isError)
        XCTAssertEqual(result.text, "Tab 3 — https://example.com/")
        XCTAssertEqual(result.content.last?.image, Data([1, 2, 3]))
        XCTAssertEqual(result.content.last?.mimeType, "image/jpeg")
        let request = try XCTUnwrap(LudworksStub.requests.first)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.path, "/v1/call")
        XCTAssertEqual(request.authorization, "Bearer \(token)")
        XCTAssertEqual(request.session, "chat-7")
        XCTAssertEqual(request.label, "Fix thelogin page", "a header is one line")
        XCTAssertEqual(request.client, "Vision")
        XCTAssertEqual(request.body, #"{"args":{"url":"example.com"},"tool":"browser_navigate"}"#)
    }

    func testRefusalsSayWhatHappenedAndNeverShowTheToken() async throws {
        try writeEndpoint(#"{"port":4242,"token":"\#(token)","pid":0}"#)
        let chat = BrowserChat(id: "chat-1")
        let cases: [(Int, String, String)] = [
            (401, #"{"error":"unknown token"}"#, "Ludworks Browser did not accept Vision's access token: unknown token"),
            (403, #"{"error":"the user said no"}"#, "Ludworks Browser refused the request: the user said no"),
            (500, "oops", "Ludworks Browser: oops (HTTP 500)"),
        ]
        for (code, body, message) in cases {
            LudworksStub.answer(["/v1/call": (code, body)])
            let result = await browser().call(try navigate(chat))
            XCTAssertTrue(result.isError)
            XCTAssertEqual(result.text, message)
            XCTAssertFalse(result.text.contains(token))
        }
        LudworksStub.answer(["/v1/call": (200, "<html>")])
        let odd = await browser().call(try navigate(chat))
        XCTAssertEqual(odd.text, "Ludworks Browser gave an answer that isn't a tool result.")
    }

    func testWithoutItsEndpointFileTheBrowserIsNotRunning() async throws {
        let result = await browser().call(try navigate(BrowserChat(id: "c")))
        XCTAssertTrue(result.isError)
        XCTAssertEqual(result.text, "Ludworks Browser is not reachable: it is not running, or AI agent access is off. "
                       + "Start Ludworks Browser and turn on AI agent access: Ludworks Browser → Settings → AI agents.")
        let described = await browser().describe()
        XCTAssertFalse(described.ready)
        XCTAssertTrue(described.text.hasPrefix("Ludworks Browser is not reachable"))
    }

    func testADamagedOrLeftOverEndpointFileIsNotUsed() throws {
        try writeEndpoint(#"{"port":0,"token":"\#(token)"}"#)
        XCTAssertNil(browser().readEndpoint().endpoint)
        XCTAssertEqual(browser().readEndpoint().why, "its agent-endpoint.json is incomplete or damaged")
        try writeEndpoint(#"{"port":4242,"token":"has a space","pid":0}"#)
        XCTAssertNil(browser().readEndpoint().endpoint)
        try writeEndpoint(#"{"port":4242,"token":"\#(token)","pid":99}"#)
        XCTAssertEqual(browser(alive: false).readEndpoint().why, "it is not running (its agent-endpoint.json is left over)")
        XCTAssertEqual(browser(alive: true).readEndpoint().endpoint?.port, 4242)
    }

    func testSettingsAsksTheBrowserHowItIs() async throws {
        try writeEndpoint(#"{"port":4242,"token":"\#(token)","pid":0}"#)
        LudworksStub.answer(["/v1/status": (200, #"{"ok":true,"access":false}"#)])
        let off = await browser().describe()
        XCTAssertFalse(off.ready)
        XCTAssertEqual(off.text, "Ludworks Browser is running, but AI agent access is off. Turn it on in Ludworks Browser → Settings → AI agents.")
        LudworksStub.answer(["/v1/status": (200, #"{"ok":true,"access":true}"#)])
        let on = await browser().describe()
        XCTAssertTrue(on.ready)
        XCTAssertEqual(LudworksStub.requests.first?.method, "GET")
    }

    func testThePageACallWouldUseComesFromTheTabList() async throws {
        let list = "Your tabs (* = current):\n* 3  Docs — https://docs.example.com/x (shown in the pane)\n  4  New tab — about:blank"
        XCTAssertEqual(LudworksBrowser.tabURL(list, tab: nil), "https://docs.example.com/x")
        XCTAssertEqual(LudworksBrowser.tabURL(list, tab: 4), "about:blank")
        XCTAssertNil(LudworksBrowser.tabURL(list, tab: 9))
        XCTAssertEqual(LudworksBrowser.tabURL("You have no tabs. Open one with browser_navigate.", tab: nil), "about:blank")

        try writeEndpoint(#"{"port":4242,"token":"\#(token)","pid":0}"#)
        let answer = JSONValue.object(["content": .array([.object(["type": "text", "text": .string(list)])])]).serialized()
        LudworksStub.answer(["/v1/call": (200, answer)])
        let url = try await browser().pageURL(chat: BrowserChat(id: "c"), tab: nil)
        XCTAssertEqual(url, "https://docs.example.com/x")
        XCTAssertTrue(LudworksStub.requests.first?.body.contains(#""tool":"browser_tabs""#) == true)
    }

    func testHeadersAreOneShortLine() {
        XCTAssertEqual(LudworksBrowser.header("  Plan\tthe\u{7} trip  ", max: 100), "Planthe trip")
        XCTAssertEqual(LudworksBrowser.header("abcdef", max: 3), "abc")
    }
}
