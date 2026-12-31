import XCTest
@testable import VisionMacApp

@MainActor
final class PocketVoiceTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("vision-pocket-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
        directory = nil
    }

    func testCommandsArePrivateOfflineAndExactlyPinned() throws {
        let root = directory.appendingPathComponent("LocalVoice")
        let setup = try PocketVoiceCommands.setup(root: root)
        let service = try PocketVoiceCommands.service(root: root, voice: .butler)
        XCTAssertEqual(service.executable, root.appendingPathComponent("engines/pocket/venv/bin/python").path)
        XCTAssertEqual(service.environment["HF_HUB_OFFLINE"], "1")
        XCTAssertEqual(service.environment["TRANSFORMERS_OFFLINE"], "1")
        XCTAssertNil(service.environment["HF_TOKEN"])
        XCTAssertNil(service.environment["HUGGING_FACE_HUB_TOKEN"])
        XCTAssertNil(setup.environment["HF_TOKEN"])
        XCTAssertNil(setup.environment["HF_HUB_OFFLINE"])
        XCTAssertEqual(service.arguments[1], "tts-service")
        XCTAssertTrue(service.arguments.contains("butler"))
        XCTAssertFalse(service.arguments.contains { $0.contains("private words") })
        XCTAssertEqual(PocketVoiceCommands.packageVersion, "4.0.1")
        XCTAssertEqual(PocketVoiceCommands.modelRevision, "a7056f505a4a8ca72d8b5fb1440071d6f1a35739")
        XCTAssertEqual(PocketVoiceOption.default, .butler)
        XCTAssertEqual(PocketVoiceOption.butler.sourceVoice, "charles")
        XCTAssertTrue(PocketVoiceOption.all.contains(.george))
        XCTAssertTrue(PocketVoiceOption.all.contains(.michael))
        XCTAssertTrue(PocketVoiceOption.all.contains(.marius))
        XCTAssertFalse(PocketVoiceOption.butler.summary.contains("Paul Bettany's voice"))
    }

    func testRequestValidationAndStatusParsing() throws {
        XCTAssertNil(PocketVoiceCommands.validate(text: "Hello, Wanda.", voice: .butler))
        XCTAssertNotNil(PocketVoiceCommands.validate(text: " \n", voice: .butler))
        XCTAssertNotNil(PocketVoiceCommands.validate(text: String(repeating: "x", count: 4_001), voice: .butler))
        XCTAssertNotNil(PocketVoiceCommands.validate(text: String(repeating: "👨‍👩‍👧‍👦", count: 1_000), voice: .butler))
        XCTAssertNotNil(PocketVoiceCommands.validate(text: "hello", voice: .butler,
                                                      output: URL(string: "https://example.com/out.wav")))
        XCTAssertNil(PocketVoiceCommands.validateRequestID("abc-DEF_123.part"))
        XCTAssertNotNil(PocketVoiceCommands.validateRequestID("../escape"))
        XCTAssertNotNil(PocketVoiceCommands.validateRequestID("has space"))
        XCTAssertNotNil(PocketVoiceCommands.validateRequestID(String(repeating: "x", count: 81)))

        let line = #"{"type":"status","engine":"pocket","ready":true,"missing":[],"detail":"ready","packageVersion":"4.0.1","sourceRevision":"source","model":"english_2026-10","modelRepository":"kyutai/public","modelRevision":"model","voiceCloning":false,"voices":[],"root":"/tmp/pocket"}"#
        let status = try PocketVoiceCommands.status(from: "log\n" + line)
        XCTAssertEqual(status, PocketVoiceStatus(engine: "pocket", ready: true, missing: [], detail: "ready",
                                                 packageVersion: "4.0.1", sourceRevision: "source",
                                                 model: "english_2026-10", modelRepository: "kyutai/public",
                                                 modelRevision: "model", voiceCloning: false, root: "/tmp/pocket"))
        XCTAssertThrowsError(try PocketVoiceCommands.status(from: "not status"))
    }

    func testProtocolParsingIncludesStreamingAndErrors() throws {
        let ready = #"{"type":"ready","packageVersion":"4.0.1","model":"english_2026-10","modelRevision":"revision","voice":"butler","sampleRate":24000,"voiceCloning":false,"modelLoadMs":1200.5,"voiceLoadMs":2.5}"#
        guard case .ready(let info) = try PocketVoiceEvent.parse(ready) else { return XCTFail("expected ready") }
        XCTAssertEqual(info.sampleRate, 24_000)
        XCTAssertFalse(info.voiceCloning)

        let pcm = Data([0, 0, 255, 127])
        let audio = "{\"type\":\"audio\",\"id\":\"request-1\",\"sequence\":0,\"sampleRate\":24000,\"frames\":2,\"pcm16\":\"\(pcm.base64EncodedString())\",\"elapsedMs\":200.5}"
        guard case .audio(let chunk) = try PocketVoiceEvent.parse(audio) else { return XCTFail("expected audio") }
        XCTAssertEqual(chunk, PocketVoiceAudioChunk(requestID: "request-1", sequence: 0, sampleRate: 24_000,
                                                    frames: 2, pcm16: pcm, elapsedMs: 200.5))

        let done = #"{"type":"done","id":"request-1","output":"/tmp/request.wav","bytes":48,"frames":2,"sampleRate":24000,"voice":"butler","firstAudioMs":200.5,"generationMs":300,"audioMs":83.3,"realtimeFactor":0.278}"#
        guard case .done(let result) = try PocketVoiceEvent.parse(done) else { return XCTFail("expected done") }
        XCTAssertEqual(result.output.path, "/tmp/request.wav")
        XCTAssertEqual(result.frames, 2)
        XCTAssertEqual(result.firstAudioMs, 200.5)
        guard case .error(let id, let code, let message) = try PocketVoiceEvent.parse(
            #"{"type":"error","id":"request-1","code":"invalid_request","message":"bad request"}"#) else {
            return XCTFail("expected error")
        }
        XCTAssertEqual(id, "request-1"); XCTAssertEqual(code, "invalid_request"); XCTAssertEqual(message, "bad request")
        XCTAssertEqual(try PocketVoiceEvent.parse(#"{"type":"cancelled","id":"request-1"}"#), .cancelled("request-1"))
        XCTAssertThrowsError(try PocketVoiceEvent.parse("not json"))
        XCTAssertThrowsError(try PocketVoiceEvent.parse(#"{"type":"audio","id":"request-1","sequence":0,"sampleRate":24000,"frames":2,"pcm16":"","elapsedMs":1}"#))
        XCTAssertThrowsError(try PocketVoiceEvent.parse(ready.replacingOccurrences(of: "\"voiceCloning\":false", with: "\"voiceCloning\":true")))
    }

    func testChunkerPreservesWordsAndRespectsBounds() throws {
        let text = "One sentence. Two sentences! The value 3.14 remains numeric.\nA long unbrokenABCDEFGHIJKLMNOPQ follows here."
        let chunks = try PocketVoiceChunker.chunks(for: text, maximumCharacters: 32)
        XCTAssertGreaterThan(chunks.count, 3)
        XCTAssertTrue(chunks.allSatisfy { !$0.isEmpty && $0.count <= 32 })
        XCTAssertEqual(chunks.joined(separator: " ").split(whereSeparator: \.isWhitespace),
                       text.split(whereSeparator: \.isWhitespace))
        let decimal = try PocketVoiceChunker.chunks(for: "The value 3.14 remains numeric.", maximumCharacters: 64)
        XCTAssertEqual(decimal, ["The value 3.14 remains numeric."])

        let long = String(repeating: "🙂abc", count: 30)
        let wrapped = try PocketVoiceChunker.chunks(for: long, maximumCharacters: 16)
        XCTAssertTrue(wrapped.allSatisfy { $0.count <= 16 })
        XCTAssertEqual(wrapped.joined(), long)
        XCTAssertThrowsError(try PocketVoiceChunker.chunks(for: ""))
        XCTAssertThrowsError(try PocketVoiceChunker.chunks(for: "hello", maximumCharacters: 2))
        XCTAssertThrowsError(try PocketVoiceChunker.chunks(for: String(repeating: "x", count: 200_001)))
    }

    func testChunkSchedulingKeepsOneRequestActiveAndReusesProcess() async throws {
        let fake = PocketFakeProcess()
        let client = PocketVoiceClient(command: Self.command, processFactory: { _ in fake })
        defer { client.close() }
        let work = Task { try await client.speakChunks("First sentence. Second sentence! Third sentence?",
                                                        maximumCharacters: 16) }
        try await eventually { fake.speakMessages.count == 1 }
        XCTAssertEqual(fake.startCount, 1)
        XCTAssertEqual(fake.speakMessages[0]["text"] as? String, "First sentence.")
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(fake.speakMessages.count, 1, "the second chunk must wait for the first result")
        fake.succeed(fake.speakMessages[0])
        try await eventually { fake.speakMessages.count == 2 }
        XCTAssertEqual(fake.speakMessages[1]["text"] as? String, "Second sentence!")
        fake.succeed(fake.speakMessages[1])
        try await eventually { fake.speakMessages.count == 3 }
        XCTAssertEqual(fake.speakMessages[2]["text"] as? String, "Third sentence?")
        fake.succeed(fake.speakMessages[2])
        let results = try await value(of: work)
        XCTAssertEqual(results.map(\.requestID), fake.speakMessages.map { $0["id"] as! String })
        XCTAssertEqual(fake.startCount, 1, "the model service must remain persistent")
    }

    func testCancellationIsPromptAndServiceCanBeReused() async throws {
        let fake = PocketFakeProcess()
        let client = PocketVoiceClient(command: Self.command, processFactory: { _ in fake })
        defer { client.close() }
        let first = Task { try await client.speak("A private request that will be interrupted.") }
        try await eventually { fake.speakMessages.count == 1 }
        let id = fake.speakMessages[0]["id"] as! String
        first.cancel()
        do {
            _ = try await value(of: first)
            XCTFail("expected cancellation")
        } catch is CancellationError {
            // Expected.
        }
        try await eventually { fake.messages.last?["op"] as? String == "cancel" }
        XCTAssertEqual(fake.messages.last?["op"] as? String, "cancel")
        XCTAssertEqual(fake.messages.last?["id"] as? String, id)

        fake.emit(["type": "cancelled", "id": id]) // A late acknowledgement must not affect the next request.
        let second = Task { try await client.speak("The next request.", voice: .george) }
        try await eventually { fake.speakMessages.count == 2 }
        XCTAssertEqual(fake.speakMessages[1]["voice"] as? String, "george")
        fake.succeed(fake.speakMessages[1])
        let result = try await value(of: second)
        XCTAssertEqual(result.voice, "george")
        XCTAssertEqual(fake.startCount, 1)
    }

    func testCancellationWhileModelIsLoadingDoesNotSubmitText() async throws {
        let fake = PocketFakeProcess(autoReady: false)
        let client = PocketVoiceClient(command: Self.command, processFactory: { _ in fake })
        defer { client.close() }
        let work = Task { try await client.speak("cancel during startup") }
        try await eventually { fake.startCount == 1 }
        work.cancel()
        do {
            _ = try await value(of: work)
            XCTFail("expected cancellation")
        } catch is CancellationError {}
        fake.emitReady()
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertTrue(fake.speakMessages.isEmpty)
    }

    func testCancellationNeverWaitsForAStalledProcessWrite() async throws {
        let fake = PocketFakeProcess()
        fake.blockNextWrite()
        let client = PocketVoiceClient(command: Self.command, processFactory: { _ in fake })
        defer { fake.releaseBlockedWrite(); client.close() }
        let first = Task { try await client.speak("A reply whose helper pipe is stuck.") }
        // Let the MainActor-inheriting task start before the test waits on a semaphore.
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(fake.waitForBlockedWrite(), .success)

        let returned = expectation(description: "cancel returns without waiting for the pipe")
        DispatchQueue.global().async {
            client.cancel()
            returned.fulfill()
        }
        await fulfillment(of: [returned], timeout: 0.5)

        fake.releaseBlockedWrite()
        do { _ = try await value(of: first); XCTFail("expected cancellation") } catch is CancellationError {}

        // Once the original write resumes, cancellation must reach the helper before the replacement utterance.
        let second = Task { try await client.speak("A replacement reply.") }
        try await eventually { fake.speakMessages.count == 2 }
        let operations = fake.messages.compactMap { $0["op"] as? String }
        XCTAssertEqual(Array(operations.suffix(2)), ["cancel", "speak"])
        fake.succeed(fake.speakMessages[1])
        _ = try await value(of: second)
    }

    func testCancellationAndReplacementCannotOvertakePausedSubmission() async throws {
        let fake = PocketFakeProcess()
        let gate = PocketSubmissionGate()
        let client = PocketVoiceClient(command: Self.command, processFactory: { _ in fake },
                                       beforePumpSubmission: gate.pauseOnce)
        defer { client.close() }
        let first = Task.detached { try await client.speak("First utterance.") }
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 2), .success)

        let returned = expectation(description: "cancellation finishes after the paused submission")
        DispatchQueue.global().async { client.cancel(); returned.fulfill() }
        try await Task.sleep(nanoseconds: 50_000_000)
        gate.release.signal()
        await fulfillment(of: [returned], timeout: 1)
        do { _ = try await value(of: first); XCTFail("expected cancellation") } catch is CancellationError {}

        let second = Task { try await client.speak("Replacement utterance.") }
        try await eventually { fake.speakMessages.count == 2 }
        XCTAssertEqual(Array(fake.messages.compactMap { $0["op"] as? String }.prefix(3)), ["speak", "cancel", "speak"])
        fake.succeed(fake.speakMessages[1])
        _ = try await value(of: second)
    }

    func testAStalledCancellationTerminatesTheHelperWithoutBlocking() async throws {
        let fake = PocketFakeProcess()
        fake.blockNextWrite()
        let client = PocketVoiceClient(command: Self.command, processFactory: { _ in fake })
        defer { fake.releaseBlockedWrite(); client.close() }
        let first = Task { try await client.speak("A reply whose helper never reads another byte.") }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(fake.waitForBlockedWrite(), .success)
        client.cancel()
        try await eventually(timeout: 4) { fake.cancelCount == 1 }
        XCTAssertEqual(fake.cancelCount, 1)
        do { _ = try await value(of: first); XCTFail("expected cancellation") } catch is CancellationError {}
    }

    func testOutOfOrderAudioFailsInsteadOfHanging() async throws {
        let fake = PocketFakeProcess()
        let client = PocketVoiceClient(command: Self.command, processFactory: { _ in fake })
        defer { client.close() }
        let work = Task { try await client.speak("test ordering") }
        try await eventually { fake.speakMessages.count == 1 }
        let request = fake.speakMessages[0], id = request["id"] as! String
        fake.emit(["type": "audio", "id": id, "sequence": 1, "sampleRate": 24_000,
                   "frames": 2, "pcm16": Data([0, 0, 0, 0]).base64EncodedString(), "elapsedMs": 1])
        do {
            _ = try await value(of: work)
            XCTFail("expected a protocol failure")
        } catch let error as LocalVoiceError {
            XCTAssertTrue(error.message.contains("out-of-order"))
        }
        XCTAssertEqual(fake.cancelCount, 1)
    }

    private static let command = LocalVoiceCommand(executable: "/bin/echo", arguments: [], environment: [:])

    private func eventually(timeout: TimeInterval = 2, _ condition: @escaping () -> Bool) async throws {
        for _ in 0..<Int(timeout * 100) {
            if condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("condition did not become true")
        throw LocalVoiceError("test condition timed out")
    }

    private func value<T: Sendable>(of task: Task<T, Error>) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await task.value }
            group.addTask {
                try await Task.sleep(nanoseconds: 2_000_000_000)
                throw LocalVoiceError("async test timed out")
            }
            defer { group.cancelAll(); task.cancel() }
            return try await group.next()!
        }
    }
}

private final class PocketSubmissionGate: @unchecked Sendable {
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var paused = false

    func pauseOnce() {
        let shouldPause = lock.withLock {
            if paused { return false }
            paused = true
            return true
        }
        guard shouldPause else { return }
        entered.signal()
        _ = release.wait(timeout: .now() + 2)
    }
}

/// Scriptable JSONL transport. It runs callbacks outside its lock, like LocalVoiceProcess.
private final class PocketFakeProcess: PocketVoiceProcessProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private let autoReady: Bool
    private var onLine: (@Sendable (String) -> Void)?
    private var waiters: [CheckedContinuation<LocalVoiceOutput, Never>] = []
    private var recorded: [[String: Any]] = []
    private var starts = 0
    private var cancels = 0
    private var ended = false
    private var shouldBlockWrite = false
    private let blockedWriteEntered = DispatchSemaphore(value: 0)
    private let blockedWriteRelease = DispatchSemaphore(value: 0)

    init(autoReady: Bool = true) { self.autoReady = autoReady }
    var messages: [[String: Any]] { lock.withLock { recorded } }
    var speakMessages: [[String: Any]] { messages.filter { $0["op"] as? String == "speak" } }
    var startCount: Int { lock.withLock { starts } }
    var cancelCount: Int { lock.withLock { cancels } }

    func start(onLine: (@Sendable (String) -> Void)?, onErrorLine: (@Sendable (String) -> Void)?) throws {
        lock.withLock { self.onLine = onLine; starts += 1 }
        if autoReady { DispatchQueue.global().async { self.emitReady() } }
    }

    func wait() async -> LocalVoiceOutput {
        await withCheckedContinuation { continuation in
            let output: LocalVoiceOutput? = lock.withLock {
                if ended { return LocalVoiceOutput(status: 15, standardOutput: "", standardError: "") }
                waiters.append(continuation)
                return nil
            }
            if let output { continuation.resume(returning: output) }
        }
    }

    func send(_ message: [String: Any]) throws {
        let blocked = try lock.withLock { () throws -> Bool in
            if ended { throw LocalVoiceError("fake process ended") }
            recorded.append(message)
            let blocked = shouldBlockWrite
            shouldBlockWrite = false
            return blocked
        }
        if blocked {
            blockedWriteEntered.signal()
            _ = blockedWriteRelease.wait(timeout: .now() + 10)
        }
    }

    func sendLine(_ data: Data) throws {
        let object = try JSONSerialization.jsonObject(with: data)
        guard let message = object as? [String: Any] else { throw LocalVoiceError("fake process expected an object") }
        try send(message)
    }

    func blockNextWrite() { lock.withLock { shouldBlockWrite = true } }
    func waitForBlockedWrite() -> DispatchTimeoutResult { blockedWriteEntered.wait(timeout: .now() + 2) }
    func releaseBlockedWrite() { blockedWriteRelease.signal() }

    func closeInput() {}
    func cancel() {
        let waiting: [CheckedContinuation<LocalVoiceOutput, Never>] = lock.withLock {
            cancels += 1; ended = true
            let waiting = waiters; waiters = []
            return waiting
        }
        let output = LocalVoiceOutput(status: 15, standardOutput: "", standardError: "")
        for waiter in waiting { waiter.resume(returning: output) }
    }

    func emitReady() {
        emit(["type": "ready", "protocol": 1, "engine": "pocket", "packageVersion": "4.0.1",
              "model": "english_2026-10", "modelRevision": "revision", "voice": "butler",
              "sampleRate": 24_000, "voiceCloning": false, "modelLoadMs": 1.0, "voiceLoadMs": 0.5])
    }

    func succeed(_ request: [String: Any]) {
        let id = request["id"] as! String
        let output = request["output"] as? String ?? "/tmp/\(id).wav"
        emit(["type": "started", "id": id])
        emit(["type": "audio", "id": id, "sequence": 0, "sampleRate": 24_000, "frames": 2,
              "pcm16": Data([0, 0, 255, 127]).base64EncodedString(), "elapsedMs": 12.0])
        emit(["type": "done", "id": id, "output": output, "bytes": 48, "frames": 2,
              "sampleRate": 24_000, "voice": request["voice"] as! String, "firstAudioMs": 12.0,
              "generationMs": 20.0, "audioMs": 2.0 * 1000.0 / 24_000, "realtimeFactor": 0.004])
    }

    func emit(_ object: [String: Any]) {
        let data = try! JSONSerialization.data(withJSONObject: object)
        let line = String(decoding: data, as: UTF8.self)
        let callback = lock.withLock { onLine }
        callback?(line)
    }
}
