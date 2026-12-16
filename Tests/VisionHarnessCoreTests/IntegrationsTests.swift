import XCTest
@testable import VisionHarnessCore

/// Answers ElevenLabs and Meshy from a table (a queue of answers per path, the last one repeating) and keeps what each
/// request carried. Only sessions made with it in front see it; nothing reaches the network.
final class IntegrationStub: URLProtocol, @unchecked Sendable {
    struct Answer: Sendable {
        var status: Int
        var body: Data
        var headers: [String: String]

        static func json(_ status: Int, _ text: String, headers: [String: String] = [:]) -> Answer {
            Answer(status: status, body: Data(text.utf8), headers: ["Content-Type": "application/json"].merging(headers) { $1 })
        }

        static func bytes(_ data: Data, type: String) -> Answer {
            Answer(status: 200, body: data, headers: ["Content-Type": type])
        }
    }

    struct Seen: Sendable {
        var method: String
        var url: URL
        var headers: [String: String]
        var body: String

        var json: [String: Any] {
            (try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any]) ?? [:]
        }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var answers: [String: [Answer]] = [:]
    nonisolated(unsafe) private static var seen: [Seen] = []

    /// Answers by "host/path" (e.g. "api.meshy.ai/openapi/v2/balance").
    static func answer(_ table: [String: [Answer]]) {
        lock.withLock {
            answers = table
            seen = []
        }
    }

    static var requests: [Seen] { lock.withLock { seen } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let key = (url.host ?? "") + url.path
        let headers = request.allHTTPHeaderFields ?? [:]
        let body = LudworksStub.body(of: request)
        let answer = Self.lock.withLock { () -> Answer in
            Self.seen.append(Seen(method: request.httpMethod ?? "GET", url: url, headers: headers, body: body))
            guard var queue = Self.answers[key], let first = queue.first else {
                return .json(404, #"{"message":"no such route in the stub"}"#)
            }
            if queue.count > 1 {
                queue.removeFirst()
                Self.answers[key] = queue
            }
            return first
        }
        let response = HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: answer.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: answer.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// The ElevenLabs and Meshy clients and tools: what each request carries (and that the key goes only where it
/// belongs), how answers and failures read, the polling, where files land, and the permission questions.
final class IntegrationsTests: XCTestCase {
    private let elevenKey = "sk_el_0123456789abcdef0123"
    private let meshyKey = "msy_live_abcdef0123456789"
    private var roots: [URL] = []

    override func tearDown() {
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots = []
        IntegrationStub.answer([:])
        super.tearDown()
    }

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vision-integrations-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        roots.append(root)
        return root
    }

    private func keys(eleven: Bool = true, meshy: Bool = true) -> IntegrationKeys {
        let keys = IntegrationKeys(store: MemorySecretStore())
        if eleven { keys.setKey(elevenKey, for: .elevenLabs) }
        if meshy { keys.setKey(meshyKey, for: .meshy) }
        return keys
    }

    /// A context whose permission questions are recorded and answered with `allow`.
    private func context(_ root: URL, preset: PermissionPreset, allow: Bool = true,
                         asked: AskLog = AskLog()) -> ToolContext {
        ToolContext(workspace: root, policy: PermissionPolicy(preset: preset, workspaceRoot: root),
                    client: ScriptedClient(turns: []), registry: ToolRegistry(tools: []),
                    requestPermission: { _, name, detail in
                        asked.add(name, detail)
                        return allow
                    })
    }

    final class AskLog: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [(String, String)] = []
        func add(_ name: String, _ detail: String) { lock.withLock { entries.append((name, detail)) } }
        var all: [(name: String, detail: String)] { lock.withLock { entries.map { (name: $0.0, detail: $0.1) } } }
    }

    private func args(_ object: [String: Any]) -> JSONString {
        JSONString(String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self))
    }

    private func noKeyAnywhere(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(text.contains(elevenKey), "the ElevenLabs key never shows", file: file, line: line)
        XCTAssertFalse(text.contains(meshyKey), "the Meshy key never shows", file: file, line: line)
    }

    // MARK: Keys

    func testKeysLiveInTheIntegrationsServiceAndCanBeRemoved() {
        let store = MemorySecretStore()
        let keys = IntegrationKeys(store: store)
        XCTAssertEqual(keys.configured, [])
        keys.setKey("  \(meshyKey)\n", for: .meshy)
        XCTAssertEqual(store.read(service: "Vision.integrations", account: "meshy"), meshyKey, "trimmed, under its own service")
        XCTAssertEqual(keys.configured, [.meshy])
        keys.setKey("   ", for: .meshy)
        XCTAssertNil(keys.key(for: .meshy), "a blank key removes it")
        XCTAssertEqual(keys.configured, [])
    }

    func testMaskShowsOnlyTheLastFourCharacters() {
        XCTAssertEqual(Integration.mask(meshyKey), "••••6789")
        XCTAssertEqual(Integration.mask("short"), "••••")
        XCTAssertEqual(Integration.mask(""), "")
    }

    func testKeyProblemsAreCaughtBeforeAskingTheService() {
        XCTAssertNil(Integration.keyProblem(meshyKey, for: .meshy))
        XCTAssertNotNil(Integration.keyProblem("sk-abc123456789", for: .meshy), "Meshy keys start with msy_")
        XCTAssertNotNil(Integration.keyProblem(MeshyClient.retiredTestKey, for: .meshy), "the retired shared test key")
        XCTAssertNotNil(Integration.keyProblem(meshyKey, for: .elevenLabs), "a Meshy key pasted under ElevenLabs")
        XCTAssertNil(Integration.keyProblem(elevenKey, for: .elevenLabs), "no prefix is enforced for ElevenLabs")
        XCTAssertNotNil(Integration.keyProblem("two words", for: .elevenLabs))
        XCTAssertNotNil(Integration.keyProblem("", for: .elevenLabs))
    }

    // MARK: Registering

    func testToolsAreOfferedOnlyForIntegrationsWithAKey() {
        XCTAssertTrue(ToolRegistry.integrationTools(keys: keys(eleven: false, meshy: false)).isEmpty)
        XCTAssertEqual(ToolRegistry.integrationTools(keys: keys(eleven: true, meshy: false)).map(\.name), ["elevenlabs_speech"])
        XCTAssertEqual(ToolRegistry.integrationTools(keys: keys()).map(\.name), ["elevenlabs_speech", "meshy_generate_3d"])
        XCTAssertEqual(ToolRegistry.integrationTools(keys: keys(), only: [.meshy]).map(\.name), ["meshy_generate_3d"])
        XCTAssertNil(IntegrationRules.block(for: []))
        let block = IntegrationRules.block(for: [.meshy]) ?? ""
        XCTAssertTrue(block.contains("meshy_generate_3d"))
        XCTAssertFalse(block.contains("elevenlabs_speech"))
        for tool in ToolRegistry.integrationTools(keys: keys()) {
            noKeyAnywhere(tool.spec.description + tool.spec.parameters)
        }
        XCTAssertTrue(MeshyGenerate3DTool.spec.description.contains("CREDITS"), "the description says it costs credits")
    }

    // MARK: ElevenLabs requests

    func testElevenLabsRequestsCarryTheKeyInItsOwnHeader() throws {
        let client = ElevenLabsClient(key: elevenKey)
        let subscription = client.subscriptionRequest()
        XCTAssertEqual(subscription.url?.absoluteString, "https://api.elevenlabs.io/v1/user/subscription")
        XCTAssertEqual(subscription.value(forHTTPHeaderField: "xi-api-key"), elevenKey)
        XCTAssertNil(subscription.value(forHTTPHeaderField: "Authorization"), "no Bearer header")

        let speech = client.speechRequest(text: "Hello there.", voiceID: "6WwXjDDEMyNmFG95zycZ", model: "eleven_v4")
        XCTAssertEqual(speech.httpMethod, "POST")
        XCTAssertEqual(speech.url?.absoluteString,
                       "https://api.elevenlabs.io/v1/text-to-speech/6WwXjDDEMyNmFG95zycZ?output_format=mp3_44100_128")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: speech.httpBody ?? Data()) as? [String: Any])
        XCTAssertEqual(body["text"] as? String, "Hello there.")
        XCTAssertEqual(body["model_id"] as? String, "eleven_v4")

        let voices = client.voicesRequest(nextPageToken: "abc")
        XCTAssertEqual(voices.url?.path, "/v2/voices")
        XCTAssertTrue(voices.url?.query?.contains("next_page_token=abc") ?? false)
        XCTAssertFalse(ElevenLabsClient.models.contains { $0.id.contains("turbo_v2") }, "the deprecated turbo ids aren't offered")
    }

    func testElevenLabsCheckShowsThePlanAndCharacters() async {
        IntegrationStub.answer(["api.elevenlabs.io/v1/user/subscription": [.json(200, """
            {"tier":"creator","character_count":12000,"character_limit":275000,"next_character_count_reset_unix":1798761600,"status":"active"}
            """)]])
        let check = await IntegrationCheck.run(.elevenLabs, key: elevenKey, protocolClasses: [IntegrationStub.self])
        XCTAssertTrue(check.ok)
        XCTAssertTrue(check.message.contains("Creator plan"), check.message)
        XCTAssertTrue(check.message.contains("12,000 of 275,000 characters used"), check.message)
        noKeyAnywhere(check.message)
    }

    func testAnElevenLabsKeyLimitedToSomeEndpointsStillChecksOut() async throws {
        IntegrationStub.answer([
            "api.elevenlabs.io/v1/user/subscription": [.json(403, #"{"detail":{"message":"missing_permissions"}}"#)],
            "api.elevenlabs.io/v1/models": [.json(200, "[]")],
        ])
        let account = try await ElevenLabsClient(key: elevenKey, protocolClasses: [IntegrationStub.self]).check()
        XCTAssertTrue(account.limitedKey)
        XCTAssertEqual(IntegrationStub.requests.map(\.url.path), ["/v1/user/subscription", "/v1/models"])
    }

    func testABadElevenLabsKeySaysSoWithoutEchoingIt() async {
        IntegrationStub.answer(["api.elevenlabs.io/v1/user/subscription": [.json(401, #"{"detail":{"message":"Invalid API key"}}"#)]])
        let check = await IntegrationCheck.run(.elevenLabs, key: elevenKey, protocolClasses: [IntegrationStub.self])
        XCTAssertFalse(check.ok)
        XCTAssertTrue(check.message.contains("didn't accept the API key"), check.message)
        XCTAssertTrue(check.message.contains("Invalid API key"))
        noKeyAnywhere(check.message)
    }

    func testVoicesAreReadPageByPageAndSortedByName() async throws {
        IntegrationStub.answer(["api.elevenlabs.io/v2/voices": [
            .json(200, #"{"voices":[{"voice_id":"b1","name":"Talia","category":"premade"}],"has_more":true,"next_page_token":"p2"}"#),
            .json(200, #"{"voices":[{"voice_id":"a1","name":"eldrin"},{"voice_id":"b1","name":"Talia"}],"has_more":false}"#),
        ]])
        let voices = try await ElevenLabsClient(key: elevenKey, protocolClasses: [IntegrationStub.self]).voices()
        XCTAssertEqual(voices.map(\.id), ["a1", "b1"], "sorted, duplicates dropped")
        XCTAssertEqual(IntegrationStub.requests.count, 2)
        XCTAssertTrue(IntegrationStub.requests[1].url.query?.contains("next_page_token=p2") ?? false)
    }

    func testLongTextIsCutAtASentenceThatFits() {
        let text = String(repeating: "One sentence here. ", count: 10)
        let cut = ElevenLabsClient.fit(text, limit: 50)
        XCTAssertLessThanOrEqual(cut.count, 50)
        XCTAssertTrue(cut.hasSuffix("."))
        XCTAssertEqual(ElevenLabsClient.fit("  short  ", limit: 50), "short")
    }

    // MARK: The speech tool

    func testSpeechToolSavesAnMP3InTheProjectWithoutAsking() async throws {
        let root = try makeRoot()
        let audio = Data([0x49, 0x44, 0x33, 0x04, 0x00, 0x01, 0x02])
        IntegrationStub.answer(["api.elevenlabs.io/v1/text-to-speech/OZ0L6eISlOejga3XjDFt": [.bytes(audio, type: "audio/mpeg")]])
        let tool = ElevenLabsSpeechTool(keys: keys(), defaults: { SpeechDefaults(voiceID: "OZ0L6eISlOejga3XjDFt", voiceName: "Talia", model: "eleven_v4") },
                                        protocolClasses: [IntegrationStub.self])
        let asked = AskLog()
        let result = await tool.execute(args: args(["text": "Welcome to the game!"]),
                                        in: context(root, preset: .workspaceWrite, asked: asked))
        let file = root.appendingPathComponent("generated/audio/welcome-to-the-game.mp3")
        XCTAssertEqual(try Data(contentsOf: file), audio, result.output)
        XCTAssertTrue(result.output.contains("generated/audio/welcome-to-the-game.mp3"), result.output)
        XCTAssertTrue(result.output.contains("Talia"))
        XCTAssertEqual(result.files.map(\.url.lastPathComponent), ["welcome-to-the-game.mp3"])
        XCTAssertTrue(asked.all.isEmpty, "a write inside the project doesn't ask")
        let request = try XCTUnwrap(IntegrationStub.requests.first)
        XCTAssertEqual(request.headers["xi-api-key"], elevenKey)
        XCTAssertEqual(request.json["model_id"] as? String, "eleven_v4")
        noKeyAnywhere(result.output)

        // Again: the first file is kept, the second gets a number.
        IntegrationStub.answer(["api.elevenlabs.io/v1/text-to-speech/OZ0L6eISlOejga3XjDFt": [.bytes(audio, type: "audio/mpeg")]])
        let again = await tool.execute(args: args(["text": "Welcome to the game!"]), in: context(root, preset: .workspaceWrite))
        XCTAssertTrue(again.output.contains("welcome-to-the-game-2.mp3"), again.output)
    }

    func testSpeechToolAsksInPlanModeAndOutsideTheProject() async throws {
        let root = try makeRoot()
        IntegrationStub.answer([:])
        let tool = ElevenLabsSpeechTool(keys: keys(), protocolClasses: [IntegrationStub.self])
        let asked = AskLog()
        let result = await tool.execute(args: args(["text": "Hi", "path": "/tmp/elsewhere/hi.mp3"]),
                                        in: context(root, preset: .workspaceWrite, allow: false, asked: asked))
        XCTAssertTrue(result.output.hasPrefix("Error: the user declined"), result.output)
        XCTAssertEqual(asked.all.first?.name, "elevenlabs_speech")
        XCTAssertTrue(asked.all.first?.detail.contains("ElevenLabs quota") ?? false)
        XCTAssertTrue(IntegrationStub.requests.isEmpty, "nothing is sent when the user says no")

        let planAsked = AskLog()
        _ = await tool.execute(args: args(["text": "Hi"]), in: context(root, preset: .plan, allow: false, asked: planAsked))
        XCTAssertEqual(planAsked.all.count, 1, "plan mode asks before writing anything")
    }

    func testSpeechToolWithoutAKeySaysWhereToAddOne() async throws {
        let root = try makeRoot()
        let result = await ElevenLabsSpeechTool(keys: keys(eleven: false)).execute(args: args(["text": "Hi"]),
                                                                                  in: context(root, preset: .fullAccess))
        XCTAssertTrue(result.output.contains("Settings ▸ Integrations"), result.output)
    }

    func testSpeechToolLooksAVoiceUpByName() async throws {
        let root = try makeRoot()
        IntegrationStub.answer([
            "api.elevenlabs.io/v2/voices": [.json(200, #"{"voices":[{"voice_id":"g7LVvkPWALzPxOQbF6OE","name":"Jade"}],"has_more":false}"#)],
            "api.elevenlabs.io/v1/text-to-speech/g7LVvkPWALzPxOQbF6OE": [.bytes(Data([1, 2, 3]), type: "audio/mpeg")],
        ])
        let tool = ElevenLabsSpeechTool(keys: keys(), protocolClasses: [IntegrationStub.self])
        let result = await tool.execute(args: args(["text": "Hello", "voice": "jade"]), in: context(root, preset: .fullAccess))
        XCTAssertTrue(result.output.contains("voice Jade"), result.output)
        XCTAssertTrue(ElevenLabsSpeechTool.looksLikeVoiceID("6WwXjDDEMyNmFG95zycZ"))
        XCTAssertFalse(ElevenLabsSpeechTool.looksLikeVoiceID("Jade"))
    }

    // MARK: Meshy requests

    func testMeshyRequestsUseAPIv2AndOneCallTextTo3D() throws {
        let client = MeshyClient(key: meshyKey)
        XCTAssertEqual(client.balanceRequest().url?.absoluteString, "https://api.meshy.ai/openapi/v2/balance")
        XCTAssertEqual(client.balanceRequest().value(forHTTPHeaderField: "Authorization"), "Bearer \(meshyKey)")

        let text = client.createRequest(MeshyJob(source: .text("a red fox"), texturePrompt: "autumn fur", format: .fbx))
        XCTAssertEqual(text.url?.absoluteString, "https://api.meshy.ai/openapi/v2/text-to-3d")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: text.httpBody ?? Data()) as? [String: Any])
        XCTAssertNil(body["mode"], "no deprecated preview/refine mode")
        XCTAssertNil(body["art_style"], "art_style is ignored by Meshy, so it isn't sent")
        XCTAssertEqual(body["prompt"] as? String, "a red fox")
        XCTAssertEqual(body["ai_model"] as? String, "latest")
        XCTAssertEqual(body["should_texture"] as? Bool, true)
        XCTAssertEqual(body["texture_model"] as? String, "meshy-7")
        XCTAssertEqual(body["texture_prompt"] as? String, "autumn fur")
        XCTAssertEqual(body["target_formats"] as? [String], ["fbx"])

        let bare = MeshyJob(source: .image("https://example.com/fox.png"), texture: false)
        let image = client.createRequest(bare)
        XCTAssertEqual(image.url?.path, "/openapi/v2/image-to-3d")
        let imageBody = try XCTUnwrap(JSONSerialization.jsonObject(with: image.httpBody ?? Data()) as? [String: Any])
        XCTAssertEqual(imageBody["image_url"] as? String, "https://example.com/fox.png")
        XCTAssertNil(imageBody["texture_model"], "no texture model for a bare mesh")
        XCTAssertNil(imageBody["model_type"], "v2 refuses model_type")
        XCTAssertEqual(bare.estimatedCredits, 20)
        XCTAssertEqual(MeshyJob(source: .text("x")).estimatedCredits, 30)

        let download = client.downloadRequest(URL(string: "https://assets.meshy.ai/fox.glb?Expires=1")!)
        XCTAssertNil(download.value(forHTTPHeaderField: "Authorization"), "the key never goes to the asset host")
    }

    func testMeshyBalanceReadsTheCredits() async {
        IntegrationStub.answer(["api.meshy.ai/openapi/v2/balance": [
            .json(200, #"{"balance":1200,"monthly_credits":1000,"permanent_credits":200,"monthly_resets_at":1798761600000}"#),
        ]])
        let check = await IntegrationCheck.run(.meshy, key: meshyKey, protocolClasses: [IntegrationStub.self])
        XCTAssertTrue(check.ok)
        XCTAssertTrue(check.message.hasPrefix("1,200 credits (1,000 monthly, 200 kept)"), check.message)
        XCTAssertEqual(IntegrationStub.requests.first?.headers["Authorization"], "Bearer \(meshyKey)")
    }

    func testWaitingFollowsTheTaskToTheEndAndReportsProgress() async throws {
        IntegrationStub.answer(["api.meshy.ai/openapi/v2/tasks/t-1": [
            .json(200, #"{"id":"t-1","status":"PENDING","progress":0}"#, headers: ["Retry-After": "2"]),
            .json(200, #"{"id":"t-1","status":"IN_PROGRESS","progress":45}"#),
            .json(200, #"{"id":"t-1","status":"SUCCEEDED","progress":100,"consumed_credits":30,"output":{"model_urls":{"glb":"https://assets.meshy.ai/t-1.glb"}}}"#),
        ]])
        let waits = ValueLog<TimeInterval>()
        let client = MeshyClient(key: meshyKey, protocolClasses: [IntegrationStub.self], sleep: { waits.add($0) })
        let seen = ValueLog<Int>()
        let task = try await client.wait(for: "t-1", firstWait: 3, timeout: 60, onProgress: { seen.add($0) })
        XCTAssertEqual(task.status, .succeeded)
        XCTAssertEqual(task.modelURLs["glb"]?.absoluteString, "https://assets.meshy.ai/t-1.glb")
        XCTAssertEqual(task.consumedCredits, 30)
        XCTAssertEqual(seen.all, [0, 45, 100])
        XCTAssertEqual(waits.all, [3, 2, 5], "Meshy's Retry-After sets the pace, 5 s when it doesn't say")
    }

    func testAFailedTaskReadsItsError() {
        let task = MeshyClient.task(Data(#"{"id":"t","status":"FAILED","progress":10,"task_error":{"message":"prompt rejected"}}"#.utf8))
        XCTAssertEqual(task?.status, .failed)
        XCTAssertEqual(task?.error, "prompt rejected")
        // The legacy shape, with the results at the top.
        let legacy = MeshyClient.task(Data(#"{"id":"t","status":"SUCCEEDED","model_urls":{"obj":"https://a/x.obj","mtl":"https://a/x.mtl"}}"#.utf8))
        XCTAssertEqual(Set(legacy?.modelURLs.keys.map { $0 } ?? []), ["obj", "mtl"])
    }

    // MARK: The 3D tool

    func testMeshyToolMakesAModelAndSavesItInTheProject() async throws {
        let root = try makeRoot()
        let glb = Data("glTF-binary".utf8)
        IntegrationStub.answer([
            "api.meshy.ai/openapi/v2/text-to-3d": [.json(202, #"{"id":"task-9","status":"PENDING","output":null}"#)],
            "api.meshy.ai/openapi/v2/tasks/task-9": [
                .json(200, #"{"id":"task-9","status":"IN_PROGRESS","progress":50}"#),
                .json(200, #"{"id":"task-9","status":"SUCCEEDED","progress":100,"consumed_credits":30,"output":{"model_urls":{"glb":"https://assets.meshy.ai/task-9/model.glb?sig=1"}}}"#),
            ],
            "assets.meshy.ai/task-9/model.glb": [.bytes(glb, type: "model/gltf-binary")],
        ])
        let tool = MeshyGenerate3DTool(keys: keys(), protocolClasses: [IntegrationStub.self], sleep: { _ in })
        let asked = AskLog()
        let result = await tool.execute(args: args(["prompt": "A low-poly treasure chest"]),
                                        in: context(root, preset: .workspaceWrite, asked: asked))
        let file = root.appendingPathComponent("generated/3d/a-low-poly-treasure-chest.glb")
        XCTAssertEqual(try Data(contentsOf: file), glb, result.output)
        XCTAssertTrue(result.output.contains("Started Meshy task task-9"), result.output)
        XCTAssertTrue(result.output.contains("Progress: 50% → 100%"), result.output)
        XCTAssertTrue(result.output.contains("Meshy credits used: 30"), result.output)
        XCTAssertEqual(result.files.map(\.url.lastPathComponent), ["a-low-poly-treasure-chest.glb"])
        // Spending credits asks first, and says what it costs.
        XCTAssertEqual(asked.all.count, 1)
        XCTAssertTrue(asked.all[0].detail.contains("30 Meshy credits"), asked.all[0].detail)
        // The key went to Meshy's API, not to the asset host.
        let asset = try XCTUnwrap(IntegrationStub.requests.first { $0.url.host == "assets.meshy.ai" })
        XCTAssertNil(asset.headers["Authorization"])
        XCTAssertTrue(IntegrationStub.requests.filter { $0.url.host == "api.meshy.ai" }.allSatisfy { $0.headers["Authorization"] == "Bearer \(meshyKey)" })
        noKeyAnywhere(result.output)
    }

    func testMeshyToolStartsNothingWhenTheUserSaysNoOrInPlanMode() async throws {
        let root = try makeRoot()
        IntegrationStub.answer([:])
        let tool = MeshyGenerate3DTool(keys: keys(), protocolClasses: [IntegrationStub.self], sleep: { _ in })
        let declined = await tool.execute(args: args(["prompt": "a chair"]), in: context(root, preset: .workspaceWrite, allow: false))
        XCTAssertTrue(declined.output.hasPrefix("Error: the user declined"), declined.output)
        let plan = await tool.execute(args: args(["prompt": "a chair"]), in: context(root, preset: .plan))
        XCTAssertTrue(plan.output.contains("plan mode"), plan.output)
        XCTAssertTrue(IntegrationStub.requests.isEmpty, "no task was started, no credits spent")
    }

    func testMeshyToolSendsAProjectPictureAsADataURI() async throws {
        let root = try makeRoot()
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: root.appendingPathComponent("sketch.png"))
        IntegrationStub.answer([
            "api.meshy.ai/openapi/v2/image-to-3d": [.json(202, #"{"id":"img-1"}"#)],
            "api.meshy.ai/openapi/v2/tasks/img-1": [.json(200, #"{"id":"img-1","status":"FAILED","progress":0,"task_error":{"message":"no object found"}}"#)],
        ])
        let tool = MeshyGenerate3DTool(keys: keys(), protocolClasses: [IntegrationStub.self], sleep: { _ in })
        let result = await tool.execute(args: args(["image": "sketch.png"]), in: context(root, preset: .fullAccess))
        let create = try XCTUnwrap(IntegrationStub.requests.first { $0.url.path.hasSuffix("image-to-3d") })
        XCTAssertEqual(create.json["image_url"] as? String, "data:image/png;base64,iVBORw==")
        XCTAssertTrue(result.output.contains("no object found"), result.output)
        XCTAssertTrue(result.output.contains("refunds"), result.output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("generated").path))
    }

    func testMeshyToolRejectsWhatMeshyWouldRefuse() async throws {
        let root = try makeRoot()
        let tool = MeshyGenerate3DTool(keys: keys(), protocolClasses: [IntegrationStub.self], sleep: { _ in })
        let full = context(root, preset: .fullAccess)
        let missing = await tool.execute(args: args(["mode": "text-to-3d"]), in: full)
        XCTAssertTrue(missing.output.contains("needs a prompt"), missing.output)
        let http = await tool.execute(args: args(["image": "http://example.com/a.png"]), in: full)
        XCTAssertTrue(http.output.contains("https"), http.output)
        let gif = await tool.execute(args: args(["image": "a.gif"]), in: full)
        XCTAssertTrue(gif.output.contains("jpg, png or webp"), gif.output)
        XCTAssertEqual(MeshyGenerate3DTool.timeout(args(["timeout_seconds": 99_999])), MeshyGenerate3DTool.maxTimeout)
        XCTAssertEqual(MeshyGenerate3DTool.timeout(args([:])), 600)
    }

    func testPickingATaskUpAgainDoesNotStartANewOne() async throws {
        let root = try makeRoot()
        IntegrationStub.answer([
            "api.meshy.ai/openapi/v2/tasks/old-1": [.json(200, #"{"id":"old-1","status":"SUCCEEDED","progress":100,"output":{"model_urls":{"usdz":"https://assets.meshy.ai/old.usdz"}}}"#)],
            "assets.meshy.ai/old.usdz": [.bytes(Data([7]), type: "model/vnd.usdz+zip")],
        ])
        let tool = MeshyGenerate3DTool(keys: keys(), protocolClasses: [IntegrationStub.self], sleep: { _ in })
        let asked = AskLog()
        let result = await tool.execute(args: args(["task_id": "old-1", "format": "usdz", "path": "assets/ship.usdz"]),
                                        in: context(root, preset: .workspaceWrite, asked: asked))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("assets/ship.usdz").path), result.output)
        XCTAssertFalse(IntegrationStub.requests.contains { $0.method == "POST" }, "no new task")
        XCTAssertTrue(asked.all.isEmpty, "picking up costs nothing, and the file goes inside the project")
    }

    // MARK: Files

    func testSlugsAndDestinations() throws {
        XCTAssertEqual(IntegrationFiles.slug("  A Red Fox!  (v2) "), "a-red-fox-v2")
        XCTAssertEqual(IntegrationFiles.slug("???"), "untitled")
        let root = try makeRoot()
        let policy = PermissionPolicy(preset: .workspaceWrite, workspaceRoot: root)
        let folder = root.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertEqual(IntegrationFiles.destination("out", folder: "x", name: "fox", ext: "glb", policy: policy).lastPathComponent, "fox.glb")
        XCTAssertEqual(IntegrationFiles.destination("out/fox", folder: "x", name: "n", ext: "glb", policy: policy).lastPathComponent, "fox.glb")
        XCTAssertEqual(IntegrationFiles.shown(root.appendingPathComponent("out/fox.glb"), policy: policy), "out/fox.glb")
    }
}

/// Collects values from a `@Sendable` callback.
private final class ValueLog<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Value] = []
    func add(_ value: Value) { lock.withLock { values.append(value) } }
    var all: [Value] { lock.withLock { values } }
}
