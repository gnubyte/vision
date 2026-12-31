import XCTest
import AVFoundation
@testable import VisionMacApp
@testable import VisionHarnessCore

@MainActor
final class LocalVoiceTests: XCTestCase {
    private var dir: URL!
    private var suite: String!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("vision-local-voice-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        suite = ThrowawayDefaults.suiteName("vision-local-voice")
    }

    override func tearDown() async throws {
        if let suite { ThrowawayDefaults.remove(suite) }
        try? FileManager.default.removeItem(at: dir)
        dir = nil
    }

    func testSettingsValidateAndPersistWithoutLeakingCredentials() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(SpeechVoiceEngine.kittenTTS.rawValue, forKey: ReadAloudSettings.engineKey)
        defaults.set(DictationEngine.tinyASR.rawValue, forKey: DictationSettings.engineKey)
        XCTAssertEqual(ReadAloudSettings.engine(in: defaults), .kittenTTS)
        XCTAssertEqual(DictationSettings.engine(in: defaults), .tinyASR)
        XCTAssertEqual(ReadAloudSettings.localVoice(for: .kitten, in: defaults), "Leo")
        defaults.set("not-a-voice", forKey: ReadAloudSettings.kittenVoiceKey)
        XCTAssertEqual(ReadAloudSettings.localVoice(for: .kitten, in: defaults), "Leo")

        let secrets = MemorySecretStore()
        let token = "hf_" + String(repeating: "x", count: 20)
        LocalVoiceSecrets.setToken(token, store: secrets)
        XCTAssertEqual(LocalVoiceSecrets.token(store: secrets), token)
        XCTAssertNil(LocalVoiceCommands.baseEnvironment(root: dir)["HF_TOKEN"])
        XCTAssertEqual(LocalVoiceCommands.baseEnvironment(root: dir, token: token)["HF_TOKEN"], token)
        XCTAssertNil(LocalVoiceCommands.offlineEnvironment(root: dir)["HF_TOKEN"])
        LocalVoiceSecrets.setToken(nil, store: secrets)
        XCTAssertNil(LocalVoiceSecrets.token(store: secrets))
        XCTAssertNotNil(LocalVoiceSecrets.tokenProblem("not-a-token"))
        XCTAssertNil(LocalVoiceSecrets.tokenProblem(token))
    }

    func testTTSCommandUsesPrivateFilesAndOfflineEnvironment() throws {
        let input = dir.appendingPathComponent("input.txt")
        let output = dir.appendingPathComponent("output.wav")
        let text = "secret words must not appear in argv"
        try text.write(to: input, atomically: true, encoding: .utf8)
        let command = LocalVoiceCommands.tts(root: dir, engine: .kitten, textFile: input, output: output,
                                             voice: "Leo", language: "en", speed: 1.1)
        XCTAssertEqual(command.executable, LocalVoiceCommands.venvPython(root: dir, engine: .kitten))
        XCTAssertEqual(command.environment["HF_HUB_OFFLINE"], "1")
        XCTAssertFalse(command.arguments.contains { $0.contains(text) })
        XCTAssertTrue(command.arguments.contains(input.path))
        XCTAssertTrue(command.arguments.contains(output.path))
        XCTAssertNil(LocalVoiceCommands.validateTTS(engine: .kitten, text: "hello", voice: "Leo", speed: 1))
        XCTAssertNotNil(LocalVoiceCommands.validateTTS(engine: .tinyasr, text: "hello", voice: "Leo", speed: 1))
        XCTAssertNotNil(LocalVoiceCommands.validateTTS(engine: .kitten, text: "", voice: "Leo", speed: 1))
        XCTAssertNotNil(LocalVoiceCommands.validateTTS(engine: .kitten, text: "hello", voice: "Leo", speed: 3))
    }

    func testTinyASRProtocolAndAudioValidation() throws {
        XCTAssertEqual(try LocalASRMessage.parse(#"{"type":"ready"}"#).kind, .ready)
        XCTAssertEqual(try LocalASRMessage.parse(#"{"type":"text","text":"hello","final":false}"#).kind,
                       .text("hello", final: false))
        XCTAssertEqual(try LocalASRMessage.parse(#"{"type":"done","text":"hello."}"#).kind, .done("hello."))
        XCTAssertEqual(try LocalASRMessage.parse(#"{"type":"error","message":"bad model"}"#).kind, .error("bad model"))
        XCTAssertThrowsError(try LocalASRMessage.parse("not json"))

        let pcm = Data(repeating: 0, count: 400)
        let message = try LocalASRMessage.audioMessage(pcm)
        XCTAssertEqual(message["op"] as? String, "push")
        XCTAssertEqual(Data(base64Encoded: message["audio"] as! String), pcm)
        XCTAssertThrowsError(try LocalASRMessage.audioMessage(Data()))
        XCTAssertThrowsError(try LocalASRMessage.audioMessage(Data(repeating: 0, count: 3)))
        XCTAssertThrowsError(try LocalASRMessage.audioMessage(Data(repeating: 0, count: 4 * 16_000 * 31)))
    }

    func testStatusAndErrorParsing() throws {
        let output = #"not json\n{"type":"status","engines":{"kitten":{"engine":"kitten","ready":true,"missing":[],"detail":"ready"}}}"#
        let statuses = try LocalVoiceManager.status(from: output.replacingOccurrences(of: "\\n", with: "\n"))
        XCTAssertEqual(statuses["kitten"]?.ready, true)
        XCTAssertEqual(LocalVoiceManager.errorLine(#"{"type":"error","message":"failed safely"}"#), "failed safely")
        XCTAssertThrowsError(try LocalVoiceManager.status(from: "nothing"))
    }

    func testMicrophoneConversionProduces16KMonoFloat32() throws {
        let sourceFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)!
        let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let input = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: 4_800)!
        input.frameLength = 4_800
        for index in 0..<4_800 {
            let value = sin(Float(index) * 0.03) * 0.25
            input.floatChannelData?[0][index] = value
            input.floatChannelData?[1][index] = value
        }
        let data = try XCTUnwrap(DictationAudio.convert(input, to: targetFormat))
        XCTAssertEqual(data.count % 4, 0)
        XCTAssertEqual(data.count / 4, 1_600, accuracy: 20)
        let samples = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        XCTAssertTrue(samples.allSatisfy { $0.isFinite && abs($0) <= 0.26 })
        XCTAssertTrue(samples.contains { abs($0) > 0.1 }, "conversion should retain the test tone, not silence")

        // The live tap reuses one converter for thousands of buffers. Ending the first input packet must not starve
        // every later packet: this used to leave Wanda with only the first 100 ms of the user's request.
        let second = try XCTUnwrap(DictationAudio.convert(input, to: targetFormat))
        XCTAssertEqual(second.count / 4, 1_600, accuracy: 20)
        let secondSamples = second.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        XCTAssertTrue(secondSamples.contains { abs($0) > 0.1 }, "the second tap buffer must also retain the tone")
    }

    func testCancellingLocalProcessTerminatesItPromptly() async throws {
        let command = LocalVoiceCommand(executable: "/bin/sh", arguments: ["-c", "sleep 30"], environment: [:])
        let started = Date()
        let work = Task {
            do { _ = try await LocalVoiceProcess.run(command) }
            catch { /* termination is the expected outcome */ }
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        work.cancel()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { await work.value }
            group.addTask {
                try await Task.sleep(nanoseconds: 3_000_000_000)
                throw LocalVoiceError("process cancellation timed out")
            }
            try await group.next()
            group.cancelAll()
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
    }
}
