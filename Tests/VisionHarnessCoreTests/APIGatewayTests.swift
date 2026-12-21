import XCTest
@testable import VisionHarnessCore

/// The local API server serves every route set up in Vision by name, so another program (Periscope's teacher)
/// can use a big hosted model while the app chats with a small private one.
final class APIGatewayTests: XCTestCase {
    static let main = ProviderProfile(kind: .openAICompat, name: "Spark", baseURL: "http://192.168.1.20:8443/v1", model: "qwen4-35b-a3b")
    static let big = ProviderProfile(kind: .openAICompat, name: "Frontier", baseURL: "http://127.0.0.1:1/v1", model: "big-model-1")
    static let kimi = ProviderProfile(kind: .openAICompat, name: "Kimi Code", baseURL: "https://api.kimi.ai/coding/v1", model: "kimi-for-coding")

    private func request(_ method: String, _ path: String, body: Data = Data()) -> LocalAPIServer.HTTPRequest {
        let head = Data("\(method) \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: \(body.count)\r\n\r\n".utf8)
        return LocalAPIServer.HTTPRequest(head: head, body: body)
    }

    func testARequestNamingARouteGoesToThatRoute() {
        let routes = [Self.main, Self.big, Self.kimi]
        XCTAssertEqual(LocalAPIServer.resolve(model: "big-model-1", main: Self.main, routes: routes)?.name, "Frontier", "by model id")
        XCTAssertEqual(LocalAPIServer.resolve(model: "kimi code", main: Self.main, routes: routes)?.name, "Kimi Code", "by route name, any case")
        XCTAssertEqual(LocalAPIServer.resolve(model: Self.big.routeID, main: Self.main, routes: routes)?.name, "Frontier", "by route id")
        // No model, "default", or a name Vision doesn't know: the main model, as before.
        XCTAssertEqual(LocalAPIServer.resolve(model: nil, main: Self.main, routes: routes)?.name, "Spark")
        XCTAssertEqual(LocalAPIServer.resolve(model: "default", main: Self.main, routes: routes)?.name, "Spark")
        XCTAssertEqual(LocalAPIServer.resolve(model: "gpt-4", main: Self.main, routes: routes)?.name, "Spark")
        XCTAssertNil(LocalAPIServer.resolve(model: nil, main: nil, routes: []))
        // With no main model a named route still works.
        XCTAssertEqual(LocalAPIServer.resolve(model: "big-model-1", main: nil, routes: routes)?.name, "Frontier")
    }

    func testModelsListsEveryRouteMainFirst() async throws {
        let data = await LocalAPIServer.route(request: request("GET", "/v1/models"),
                                              provider: { Self.main }, routes: { [Self.big, Self.main, Self.kimi] })
        let text = String(decoding: data, as: UTF8.self)
        let body = try XCTUnwrap(text.components(separatedBy: "\r\n\r\n").last)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any])
        let list = try XCTUnwrap(json["data"] as? [[String: Any]])
        XCTAssertEqual(list.map { $0["id"] as? String }, ["qwen4-35b-a3b", "big-model-1", "kimi-for-coding"], "main first, each once")
        XCTAssertEqual(list.first?["main"] as? Bool, true)
        XCTAssertEqual(list[1]["name"] as? String, "Frontier")
        XCTAssertEqual(list.first?["private"] as? Bool, true, "a LAN server is private")
    }

    func testImagesInDataURLsBecomeAttachments() {
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let image = LocalAPIServer.image(fromDataURL: "data:image/png;base64," + png.base64EncodedString(), index: 1)
        XCTAssertEqual(image?.kind, .image)
        XCTAssertEqual(image?.data, png)
        XCTAssertEqual(image?.name, "image-1.png")
        XCTAssertNil(LocalAPIServer.image(fromDataURL: "https://example.com/cat.png", index: 2), "the server fetches nothing")
        XCTAssertNil(LocalAPIServer.image(fromDataURL: "data:image/png,notbase64", index: 3))
    }

    func testCompletionForAnUnreachableNamedRouteSaysSo() async {
        // The named route is served (and fails to connect), rather than silently answering from the main model.
        let body = Data(#"{"model":"big-model-1","messages":[{"role":"user","content":[{"type":"text","text":"hi"}]}]}"#.utf8)
        let data = await LocalAPIServer.route(request: request("POST", "/v1/chat/completions", body: body),
                                              provider: { Self.main }, routes: { [Self.big] })
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains("502"), text)
    }
}
