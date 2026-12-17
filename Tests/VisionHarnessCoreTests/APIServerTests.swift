import XCTest
import Darwin
@testable import VisionHarnessCore

final class APIServerTests: XCTestCase {
    private func request(_ method: String, _ path: String, body: Data = Data()) -> LocalAPIServer.HTTPRequest {
        var head = "\(method) \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: \(body.count)\r\n\r\n"
        _ = head
        let headData = Data("\(method) \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: \(body.count)\r\n\r\n".utf8)
        return LocalAPIServer.HTTPRequest(head: headData, body: body)
    }

    static let profile = ProviderProfile(kind: .openAICompat, name: "Test", baseURL: "http://127.0.0.1:1/v1", model: "test-model")

    func testHealth() async {
        let data = await LocalAPIServer.route(request: request("GET", "/health")) { Self.profile }
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains("200 OK"))
        XCTAssertTrue(text.contains("\"test-model\""))
    }

    func testHealthUnconfigured() async {
        let data = await LocalAPIServer.route(request: request("GET", "/health")) { nil }
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("200 OK"))
    }

    func testModelsList() async {
        let data = await LocalAPIServer.route(request: request("GET", "/v1/models")) { Self.profile }
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains("chat.completion") == false)
        XCTAssertTrue(text.contains("\"object\":\"list\""))
        XCTAssertTrue(text.contains("test-model"))
    }

    func testModelsUnconfiguredIs503() async {
        let data = await LocalAPIServer.route(request: request("GET", "/v1/models")) { nil }
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("503"))
    }

    func testUnknownPathAndWrongMethod() async {
        let notFound = await LocalAPIServer.route(request: request("GET", "/nope")) { Self.profile }
        XCTAssertTrue(String(decoding: notFound, as: UTF8.self).contains("404"))
        let wrongMethod = await LocalAPIServer.route(request: request("DELETE", "/v1/models")) { Self.profile }
        XCTAssertTrue(String(decoding: wrongMethod, as: UTF8.self).contains("405"))
    }

    func testCompletionUnconfiguredIs503() async {
        let body = Data(#"{"messages":[{"role":"user","content":"hi"}]}"#.utf8)
        let data = await LocalAPIServer.route(request: request("POST", "/v1/chat/completions", body: body)) { nil }
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("503"))
    }

    func testBadBodyIs400() async {
        let data = await LocalAPIServer.route(request: request("POST", "/v1/chat/completions", body: Data("not json".utf8))) { Self.profile }
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("400"))
    }

    /// A completion against an unreachable server must fail cleanly (502),
    /// not hang or crash — the profile points at port 1 on loopback.
    func testCompletionErrorIs502() async {
        let body = Data(#"{"messages":[{"role":"user","content":"hi"}]}"#.utf8)
        let data = await LocalAPIServer.route(request: request("POST", "/v1/chat/completions", body: body)) { Self.profile }
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("502"))
    }

    func testSplitHTTPBuffersUntilComplete() {
        let full = Data("POST /x HTTP/1.1\r\nContent-Length: 2\r\n\r\nhi".utf8)
        XCTAssertNil(LocalAPIServer.splitHTTP(full.prefix(20)))   // headers incomplete
        let split = LocalAPIServer.splitHTTP(full)
        XCTAssertNotNil(split)
    }

    // MARK: Live socket

    func testServerBindsLoopbackAndAnswers() async throws {
        let profile = Self.profile
        let server = LocalAPIServer(port: 0) { profile }
        try server.start()
        defer { server.stop() }
        let port = try XCTUnwrap(server.boundPort)
        // /health over a real socket.
        let url = URL(string: "http://127.0.0.1:\(port)/health")!
        let (data, response) = try await URLSession.shared.data(from: url)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(body["status"] as? String, "ok")
        XCTAssertEqual(body["model"] as? String, "test-model")
    }
}

// MARK: - The API server's sockets

final class APIServerSocketTests: XCTestCase {
    func testAcceptedSocketsIgnoreSIGPIPEAndTimeOut() throws {
        var pair: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
        defer { close(pair[0]); close(pair[1]) }
        LocalAPIServer.prepare(client: pair[0])
        var value: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        XCTAssertEqual(getsockopt(pair[0], SOL_SOCKET, SO_NOSIGPIPE, &value, &length), 0)
        XCTAssertNotEqual(value, 0)
        var limit = timeval()
        var limitLength = socklen_t(MemoryLayout<timeval>.size)
        XCTAssertEqual(getsockopt(pair[0], SOL_SOCKET, SO_RCVTIMEO, &limit, &limitLength), 0)
        XCTAssertEqual(limit.tv_sec, Int(LocalAPIServer.socketTimeout))
        XCTAssertEqual(getsockopt(pair[0], SOL_SOCKET, SO_SNDTIMEO, &limit, &limitLength), 0)
        XCTAssertEqual(limit.tv_sec, Int(LocalAPIServer.socketTimeout))
        // The peer is gone: writing fails with EPIPE instead of killing the test process.
        close(pair[1])
        pair[1] = -1
        let bytes: [UInt8] = [1, 2, 3]
        XCTAssertEqual(send(pair[0], bytes, bytes.count, 0), -1)
        XCTAssertEqual(errno, EPIPE)
    }

    func testIdleConnectionsDoNotBlockOtherRequests() async throws {
        let profile = APIServerTests.profile
        let server = LocalAPIServer(port: 0) { profile }
        try server.start()
        defer { server.stop() }
        let port = try XCTUnwrap(server.boundPort)
        // A few clients that connect and never send anything.
        var idle: [Int32] = []
        defer { idle.forEach { close($0) } }
        for _ in 0..<12 {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            let connected = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            XCTAssertEqual(connected, 0)
            idle.append(fd)
        }
        let (data, response) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/health")!)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("ok"))
    }

    func testManyIdleConnectionsDoNotStarveTheAppsGCDThreads() async throws {
        let profile = APIServerTests.profile
        let server = LocalAPIServer(port: 0) { profile }
        try server.start()
        defer { server.stop() }
        let port = try XCTUnwrap(server.boundPort)
        // More silent clients than GCD has shared worker threads (64). Each waits in recv for the socket timeout.
        var idle: [Int32] = []
        defer { idle.forEach { close($0) } }
        for _ in 0..<80 {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            let connected = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard connected == 0 else { close(fd); continue }
            idle.append(fd)
        }
        try await Task.sleep(nanoseconds: 500_000_000)
        // The rest of the app (helper deadlines, image reads) still gets a global-queue thread at once.
        let ran = expectation(description: "global queue work runs")
        DispatchQueue.global().async { ran.fulfill() }
        await fulfillment(of: [ran], timeout: 3)
        // And the server still answers.
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/health")!)
        request.timeoutInterval = 5
        let (_, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        // Clients that hang up give their place back.
        idle.forEach { close($0) }
        idle = []
        let deadline = Date().addingTimeInterval(5)
        while LocalAPIServer.connections.current > 0 && Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(LocalAPIServer.connections.current, 0)
    }
}
