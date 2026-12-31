import Foundation

// MARK: - Pocket TTS catalog and commands
//
// The Python helper owns installation and inference. The selected public English model cannot
// clone voices, and every option below is an immutable pretrained safetensors embedding. Butler
// is an honest Vision preset over Charles, not an imitation of Paul Bettany or a Jarvis claim.

struct PocketVoiceOption: Equatable, Sendable, Identifiable {
    let id: String
    let label: String
    let sourceVoice: String
    let summary: String
    let license: String

    static let butler = PocketVoiceOption(
        id: "butler", label: "Butler", sourceVoice: "charles",
        summary: "Vision's original AI-butler preset using the unmodified pretrained Charles voice. Not an imitation of Paul Bettany or Jarvis.",
        license: "CC BY 4.0 · VCTK p254")
    static let charles = PocketVoiceOption(
        id: "charles", label: "Charles", sourceVoice: "charles",
        summary: "Kyutai's pretrained English male Charles voice.", license: "CC BY 4.0 · VCTK p254")
    static let george = PocketVoiceOption(
        id: "george", label: "George", sourceVoice: "george",
        summary: "Kyutai's pretrained English male George voice.", license: "CC BY 4.0 · VCTK p315")
    static let michael = PocketVoiceOption(
        id: "michael", label: "Michael", sourceVoice: "michael",
        summary: "Kyutai's pretrained English male Michael voice.", license: "CC BY 4.0 · VCTK p360")
    static let marius = PocketVoiceOption(
        id: "marius", label: "Marius", sourceVoice: "marius",
        summary: "Kyutai's pretrained English male voice donation.", license: "CC0 · Kyutai voice donation")
    static let alba = PocketVoiceOption(
        id: "alba", label: "Alba", sourceVoice: "alba",
        summary: "Kyutai's pretrained casual English female voice.", license: "CC BY 4.0 · Alba MacKenna")
    static let anna = PocketVoiceOption(
        id: "anna", label: "Anna", sourceVoice: "anna",
        summary: "Kyutai's pretrained English female Anna voice.", license: "CC BY 4.0 · VCTK p228")
    static let mary = PocketVoiceOption(
        id: "mary", label: "Mary", sourceVoice: "mary",
        summary: "Kyutai's pretrained English female Mary voice.", license: "CC BY 4.0 · VCTK p333")

    static let all: [PocketVoiceOption] = [.butler, .charles, .george, .michael, .marius, .alba, .anna, .mary]
    static let `default`: PocketVoiceOption = .butler

    static func option(id: String) -> PocketVoiceOption? { all.first { $0.id == id } }
}

struct PocketVoiceStatus: Codable, Equatable, Sendable {
    let engine: String
    let ready: Bool
    let missing: [String]
    let detail: String
    let packageVersion: String
    let sourceRevision: String
    let model: String
    let modelRepository: String
    let modelRevision: String
    let voiceCloning: Bool
    let root: String
}

struct PocketVoiceReady: Equatable, Sendable {
    let packageVersion: String
    let model: String
    let modelRevision: String
    let voice: String
    let sampleRate: Int
    let voiceCloning: Bool
    let modelLoadMs: Double
    let voiceLoadMs: Double
}

struct PocketVoiceAudioChunk: Equatable, Sendable {
    let requestID: String
    let sequence: Int
    let sampleRate: Int
    let frames: Int
    let pcm16: Data
    let elapsedMs: Double
}

struct PocketVoiceResult: Equatable, Sendable {
    let requestID: String
    let output: URL
    let bytes: Int
    let frames: Int
    let sampleRate: Int
    let voice: String
    let firstAudioMs: Double?
    let generationMs: Double
    let audioMs: Double
    let realtimeFactor: Double?
}

enum PocketVoiceEvent: Equatable, Sendable {
    case ready(PocketVoiceReady)
    case started(String)
    case audio(PocketVoiceAudioChunk)
    case done(PocketVoiceResult)
    case cancelled(String)
    case error(id: String?, code: String, message: String)

    static func parse(_ line: String) throws -> PocketVoiceEvent {
        guard let data = line.data(using: .utf8),
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String else {
            throw LocalVoiceError("Pocket TTS returned an invalid protocol message.")
        }
        func string(_ key: String) throws -> String {
            guard let value = object[key] as? String else {
                throw LocalVoiceError("Pocket TTS returned a message without \(key).")
            }
            return value
        }
        func integer(_ key: String) throws -> Int {
            guard let value = object[key] as? NSNumber, value.doubleValue.rounded() == value.doubleValue else {
                throw LocalVoiceError("Pocket TTS returned a message without an integer \(key).")
            }
            return value.intValue
        }
        func number(_ key: String) throws -> Double {
            guard let value = object[key] as? NSNumber, value.doubleValue.isFinite else {
                throw LocalVoiceError("Pocket TTS returned a message without a finite \(key).")
            }
            return value.doubleValue
        }
        func optionalNumber(_ key: String) throws -> Double? {
            if object[key] == nil || object[key] is NSNull { return nil }
            return try number(key)
        }
        func identifier() throws -> String {
            let value = try string("id")
            guard PocketVoiceCommands.validateRequestID(value) == nil else {
                throw LocalVoiceError("Pocket TTS returned an invalid request id.")
            }
            return value
        }
        switch type {
        case "ready":
            let sampleRate = try integer("sampleRate")
            guard sampleRate > 0, let cloning = object["voiceCloning"] as? Bool, !cloning else {
                throw LocalVoiceError("Pocket TTS returned an invalid ready message or enabled voice cloning.")
            }
            return .ready(PocketVoiceReady(
                packageVersion: try string("packageVersion"), model: try string("model"),
                modelRevision: try string("modelRevision"), voice: try string("voice"),
                sampleRate: sampleRate, voiceCloning: cloning,
                modelLoadMs: try number("modelLoadMs"), voiceLoadMs: try number("voiceLoadMs")))
        case "started": return .started(try identifier())
        case "audio":
            let sampleRate = try integer("sampleRate"), frames = try integer("frames"), sequence = try integer("sequence")
            guard sampleRate > 0, frames > 0, sequence >= 0,
                  let encoded = object["pcm16"] as? String, let pcm = Data(base64Encoded: encoded),
                  pcm.count == frames * 2 else {
                throw LocalVoiceError("Pocket TTS returned malformed PCM audio.")
            }
            return .audio(PocketVoiceAudioChunk(requestID: try identifier(), sequence: sequence,
                                                sampleRate: sampleRate, frames: frames, pcm16: pcm,
                                                elapsedMs: try number("elapsedMs")))
        case "done":
            let frames = try integer("frames"), sampleRate = try integer("sampleRate"), bytes = try integer("bytes")
            let path = try string("output")
            let output = URL(fileURLWithPath: path)
            guard frames > 0, sampleRate > 0, bytes >= 44, output.path == path, path.hasPrefix("/"),
                  output.pathExtension.lowercased() == "wav" else {
                throw LocalVoiceError("Pocket TTS returned an invalid audio result.")
            }
            return .done(PocketVoiceResult(requestID: try identifier(), output: output, bytes: bytes,
                                           frames: frames, sampleRate: sampleRate, voice: try string("voice"),
                                           firstAudioMs: try optionalNumber("firstAudioMs"),
                                           generationMs: try number("generationMs"), audioMs: try number("audioMs"),
                                           realtimeFactor: try optionalNumber("realtimeFactor")))
        case "cancelled": return .cancelled(try identifier())
        case "error":
            let id = object["id"] is NSNull ? nil : object["id"] as? String
            if let id, PocketVoiceCommands.validateRequestID(id) != nil {
                throw LocalVoiceError("Pocket TTS returned an invalid error request id.")
            }
            return .error(id: id, code: try string("code"), message: try string("message"))
        default:
            throw LocalVoiceError("Pocket TTS returned an unknown protocol message.")
        }
    }
}

enum PocketVoiceCommands {
    static let helperName = "PocketVoiceRuntime.py"
    static let packageVersion = "4.0.1"
    static let modelRevision = "a7056f505a4a8ca72d8b5fb1440071d6f1a35739"
    static let maxTextCharacters = 4_000
    static let maxTextUTF8Bytes = 16_000
    static let maxPendingRequests = 32

    static var defaultRoot: URL { LocalVoiceCommands.defaultRoot }
    static func engineRoot(root: URL) -> URL { root.appendingPathComponent("engines/pocket", isDirectory: true) }
    static func venvPython(root: URL) -> String { engineRoot(root: root).appendingPathComponent("venv/bin/python").path }

    static func helperURL(bundle: Bundle = .main) -> URL {
        bundle.url(forResource: "PocketVoiceRuntime", withExtension: "py")
            ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent(helperName)
    }

    static func environment(root: URL, offline: Bool) -> [String: String] {
        var environment = offline ? LocalVoiceCommands.offlineEnvironment(root: root)
                                  : LocalVoiceCommands.baseEnvironment(root: root)
        environment.removeValue(forKey: "HF_TOKEN")
        environment.removeValue(forKey: "HUGGING_FACE_HUB_TOKEN")
        environment["PYTHONUNBUFFERED"] = "1"
        environment["HF_HUB_DISABLE_TELEMETRY"] = "1"
        environment["DO_NOT_TRACK"] = "1"
        environment["TOKENIZERS_PARALLELISM"] = "false"
        environment["POCKET_TTS_THREADS"] = "2"
        if !offline {
            environment.removeValue(forKey: "HF_HUB_OFFLINE")
            environment.removeValue(forKey: "TRANSFORMERS_OFFLINE")
        }
        return environment
    }

    private static func bootstrap(_ command: String, root: URL, helper: URL?, offline: Bool) throws -> LocalVoiceCommand {
        var result = try LocalVoiceCommands.bootstrap(command, root: root, helper: helper ?? helperURL(), offline: offline)
        result.environment = environment(root: root, offline: offline)
        return result
    }

    static func status(root: URL, helper: URL? = nil) throws -> LocalVoiceCommand {
        try bootstrap("status", root: root, helper: helper, offline: true)
    }

    static func setup(root: URL, helper: URL? = nil) throws -> LocalVoiceCommand {
        try bootstrap("setup", root: root, helper: helper, offline: false)
    }

    static func service(root: URL, voice: PocketVoiceOption = .default, helper: URL? = nil) throws -> LocalVoiceCommand {
        guard PocketVoiceOption.all.contains(voice) else { throw LocalVoiceError("Choose a configured pretrained Pocket voice.") }
        return LocalVoiceCommand(executable: venvPython(root: root),
                                 arguments: [(helper ?? helperURL()).path, "tts-service", "--root", root.path,
                                             "--voice", voice.id],
                                 environment: environment(root: root, offline: true))
    }

    static func validateRequestID(_ id: String) -> String? {
        guard !id.isEmpty, id.count <= 80,
              id.utf8.allSatisfy({ byte in
                  (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122) || (byte >= 48 && byte <= 57)
                    || byte == 45 || byte == 46 || byte == 95
              }) else {
            return "A Pocket request id must be 1–80 ASCII letters, digits, '.', '_' or '-'."
        }
        return nil
    }

    static func validate(text: String, voice: PocketVoiceOption, output: URL? = nil) -> String? {
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "There is no text to speak." }
        if text.count > maxTextCharacters || text.utf8.count > maxTextUTF8Bytes {
            return "Pocket speech text exceeds the 4,000 character / 16,000 byte request limit."
        }
        guard PocketVoiceOption.all.contains(voice) else { return "Choose a configured pretrained Pocket voice." }
        if let output {
            if !output.isFileURL || !output.path.hasPrefix("/") || output.pathExtension.lowercased() != "wav" {
                return "Pocket speech output must be an absolute .wav file URL."
            }
        }
        return nil
    }

    static func status(from output: String) throws -> PocketVoiceStatus {
        for line in output.split(whereSeparator: \.isNewline).reversed() {
            guard let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["type"] as? String == "status" else { continue }
            return try JSONDecoder().decode(PocketVoiceStatus.self, from: data)
        }
        throw LocalVoiceError("The Pocket helper returned no status.")
    }
}

// MARK: - Bounded sentence scheduling

enum PocketVoiceChunker {
    static let defaultMaximumCharacters = 360
    static let maximumInputCharacters = 200_000

    /// Produces non-empty, sentence-biased chunks without splitting Unicode characters. Sentences
    /// are packed up to the bound; long sentences wrap at whitespace, then at a hard boundary.
    static func chunks(for text: String, maximumCharacters: Int = defaultMaximumCharacters) throws -> [String] {
        guard (16...4_000).contains(maximumCharacters) else {
            throw LocalVoiceError("Pocket chunk size must be between 16 and 4,000 characters.")
        }
        guard text.count <= maximumInputCharacters else {
            throw LocalVoiceError("Pocket speech input exceeds the 200,000 character scheduling limit.")
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LocalVoiceError("There is no text to speak.")
        }
        let characters = Array(text)
        var units: [String] = [], current = ""
        func flush() {
            let value = current.trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty { units.append(value) }
            current = ""
        }
        for index in characters.indices {
            let character = characters[index]
            if character.isNewline {
                flush()
                continue
            }
            current.append(character)
            if ".?!。！？".contains(character) {
                // A decimal point is not a sentence boundary.
                let decimal = character == "." && index > 0 && index + 1 < characters.count
                    && characters[index - 1].isNumber && characters[index + 1].isNumber
                if !decimal { flush() }
            }
        }
        flush()

        var pieces: [String] = []
        for unit in units { pieces.append(contentsOf: wrap(unit, maximumCharacters: maximumCharacters)) }
        var result: [String] = [], chunk = ""
        for piece in pieces {
            if chunk.isEmpty { chunk = piece }
            else if chunk.count + 1 + piece.count <= maximumCharacters { chunk += " " + piece }
            else { result.append(chunk); chunk = piece }
        }
        if !chunk.isEmpty { result.append(chunk) }
        return result
    }

    private static func wrap(_ unit: String, maximumCharacters: Int) -> [String] {
        var rest = Substring(unit), result: [String] = []
        while rest.count > maximumCharacters {
            let end = rest.index(rest.startIndex, offsetBy: maximumCharacters)
            let prefix = rest[..<end]
            var cut = prefix.lastIndex(where: { $0.isWhitespace })
            if let position = cut, prefix.distance(from: prefix.startIndex, to: position) < maximumCharacters / 3 {
                cut = nil // A very early space produces tiny fragments; use the hard boundary instead.
            }
            if let cut {
                let piece = prefix[..<cut].trimmingCharacters(in: .whitespacesAndNewlines)
                if !piece.isEmpty { result.append(piece) }
                rest = rest[rest.index(after: cut)...]
            } else {
                let piece = String(prefix).trimmingCharacters(in: .whitespacesAndNewlines)
                if !piece.isEmpty { result.append(piece) }
                rest = rest[end...]
            }
            rest = Substring(rest.drop(while: { $0.isWhitespace }))
        }
        let final = String(rest).trimmingCharacters(in: .whitespacesAndNewlines)
        if !final.isEmpty { result.append(final) }
        return result
    }
}

// MARK: - Persistent cancellable client

/// Internal seam used by tests; production uses the existing group-cancelling LocalVoiceProcess.
protocol PocketVoiceProcessProtocol: AnyObject, Sendable {
    func start(onLine: (@Sendable (String) -> Void)?, onErrorLine: (@Sendable (String) -> Void)?) throws
    func wait() async -> LocalVoiceOutput
    func send(_ message: [String: Any]) throws
    func sendLine(_ data: Data) throws
    func closeInput()
    func cancel()
}
extension LocalVoiceProcess: PocketVoiceProcessProtocol {}

private final class PocketPendingRequest {
    let id: String
    let text: String
    let voice: PocketVoiceOption
    let output: URL?
    let continuation: CheckedContinuation<PocketVoiceResult, Error>
    let onAudio: @Sendable (PocketVoiceAudioChunk) -> Void
    var nextSequence = 0
    var frames = 0
    var sampleRate: Int?

    init(id: String, text: String, voice: PocketVoiceOption, output: URL?,
         continuation: CheckedContinuation<PocketVoiceResult, Error>,
         onAudio: @escaping @Sendable (PocketVoiceAudioChunk) -> Void) {
        self.id = id; self.text = text; self.voice = voice; self.output = output
        self.continuation = continuation; self.onAudio = onAudio
    }
}

final class PocketVoiceClient: @unchecked Sendable {
    typealias ProcessFactory = @Sendable (LocalVoiceCommand) -> any PocketVoiceProcessProtocol

    private let command: LocalVoiceCommand
    private let processFactory: ProcessFactory
    private let lock = NSLock()
    /// FileHandle writes can block forever when a helper stops reading. They belong on one ordered writer queue,
    /// never on the main actor or another caller that is trying to cancel speech.
    private let writeQueue = DispatchQueue(label: "Vision.PocketVoice.writes", qos: .userInitiated)
    /// Covers request selection through FIFO submission only. Never held across a pipe write or continuation.
    private let submissionLock = NSLock()
    private var nextWriteSequence: UInt64 = 0
    private var completedWriteSequence: UInt64 = 0
    private var writeInProgressSequence: UInt64?
    private let beforePumpSubmission: (@Sendable () -> Void)?
    private var process: (any PocketVoiceProcessProtocol)?
    private var ready = false
    private var closed = false
    private var queued: [PocketPendingRequest] = []
    private var active: PocketPendingRequest?

    init(root: URL = PocketVoiceCommands.defaultRoot, voice: PocketVoiceOption = .default,
         helper: URL? = nil) throws {
        self.command = try PocketVoiceCommands.service(root: root, voice: voice, helper: helper)
        self.processFactory = { LocalVoiceProcess(command: $0) }
        self.beforePumpSubmission = nil
    }

    /// Testable construction retains all production queueing, parsing and cancellation behavior.
    init(command: LocalVoiceCommand, processFactory: @escaping ProcessFactory,
         beforePumpSubmission: (@Sendable () -> Void)? = nil) {
        self.command = command
        self.processFactory = processFactory
        self.beforePumpSubmission = beforePumpSubmission
    }

    /// Starts the service lazily. Calls are queued and sent one at a time; the model and default
    /// voice remain loaded across requests. PCM callbacks arrive before the final WAV result.
    func speak(_ text: String, voice: PocketVoiceOption = .default, output: URL? = nil,
               onAudio: @escaping @Sendable (PocketVoiceAudioChunk) -> Void = { _ in }) async throws -> PocketVoiceResult {
        if let problem = PocketVoiceCommands.validate(text: text, voice: voice, output: output) {
            throw LocalVoiceError(problem)
        }
        let id = UUID().uuidString
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let request = PocketPendingRequest(id: id, text: text, voice: voice, output: output,
                                                   continuation: continuation, onAudio: onAudio)
                let immediate: Error? = lock.withLock {
                    if closed { return CancellationError() }
                    if queued.count >= PocketVoiceCommands.maxPendingRequests {
                        return LocalVoiceError("The Pocket speech queue is full; retry after a request finishes.")
                    }
                    queued.append(request)
                    return nil
                }
                if let immediate { continuation.resume(throwing: immediate); return }
                startIfNeeded()
                // An existing warm process has no future ready event. This is especially important after cancellation:
                // the next utterance must start immediately instead of waiting for an event that will never come.
                pump()
                // Close the small race where cancellation ran just before registration.
                if Task.isCancelled { cancelRequest(id) }
            }
        } onCancel: {
            self.cancelRequest(id)
        }
    }

    /// Synthesizes scheduled chunks sequentially. No later chunk is submitted after cancellation
    /// or failure. If a directory is supplied, each call uses a fresh private-named subdirectory.
    func speakChunks(_ text: String, voice: PocketVoiceOption = .default,
                     maximumCharacters: Int = PocketVoiceChunker.defaultMaximumCharacters,
                     outputDirectory: URL? = nil,
                     onAudio: @escaping @Sendable (PocketVoiceAudioChunk) -> Void = { _ in }) async throws -> [PocketVoiceResult] {
        let chunks = try PocketVoiceChunker.chunks(for: text, maximumCharacters: maximumCharacters)
        let folder = outputDirectory?.appendingPathComponent("pocket-\(UUID().uuidString)", isDirectory: true)
        if let folder { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        var results: [PocketVoiceResult] = []
        results.reserveCapacity(chunks.count)
        for (index, chunk) in chunks.enumerated() {
            try Task.checkCancellation()
            let output = folder.map { $0.appendingPathComponent(String(format: "chunk-%03d.wav", index)) }
            results.append(try await speak(chunk, voice: voice, output: output, onAudio: onAudio))
        }
        return results
    }

    /// Cancels the active and all queued requests without unloading the service. Late audio/events
    /// for cancelled ids are ignored. New requests may be made immediately afterwards.
    func cancel() {
        let outcome: (pending: [PocketPendingRequest], watchdog: (sequence: UInt64, service: any PocketVoiceProcessProtocol)?)
            = submissionLock.withLock {
            let (pending, activeID, service): ([PocketPendingRequest], String?, (any PocketVoiceProcessProtocol)?) = lock.withLock {
                var all = queued
                let activeID = active?.id
                if let active { all.append(active) }
                queued = []
                active = nil
                return (all, activeID, process)
            }
            var watchdog: (sequence: UInt64, service: any PocketVoiceProcessProtocol)?
            if let service, let activeID, let sequence = enqueue(["op": "cancel", "id": activeID], to: service) {
                // Only the former active request was sent; queued requests remain unknown to Python.
                watchdog = (sequence, service)
            }
            return (pending, watchdog)
        }
        if let watchdog = outcome.watchdog { watchdogCancel(watchdog.sequence, on: watchdog.service) }
        for request in outcome.pending { request.continuation.resume(throwing: CancellationError()) }
    }

    func close() {
        let (pending, service): ([PocketPendingRequest], (any PocketVoiceProcessProtocol)?) = lock.withLock {
            if closed { return ([], nil) }
            closed = true
            var all = queued
            if let active { all.append(active) }
            queued = []; active = nil; ready = false
            let current = process
            process = nil
            return (all, current)
        }
        service?.closeInput()
        service?.cancel()
        for request in pending { request.continuation.resume(throwing: CancellationError()) }
    }

    deinit { process?.cancel() }

    private func startIfNeeded() {
        let service: (any PocketVoiceProcessProtocol)? = lock.withLock {
            guard process == nil, !closed else { return nil }
            let created = processFactory(command)
            process = created
            return created
        }
        guard let service else { return }
        do {
            try service.start(onLine: { [weak self, service] line in
                self?.received(line, from: service)
            }, onErrorLine: nil)
            Task { [weak self, service] in
                let output = await service.wait()
                self?.processEnded(output, from: service)
            }
        } catch {
            fail(service, with: error, cancelProcess: true)
        }
    }

    private func pump() {
        // Selection and FIFO submission are atomic: a concurrent cancel/replacement can never overtake this request.
        submissionLock.withLock {
            let next: (request: PocketPendingRequest, service: any PocketVoiceProcessProtocol)? = lock.withLock {
                guard ready, active == nil, !closed, !queued.isEmpty, let process else { return nil }
                let request = queued.removeFirst()
                active = request
                return (request, process)
            }
            guard let next else { return }
            var message: [String: Any] = ["op": "speak", "id": next.request.id, "text": next.request.text,
                                          "voice": next.request.voice.id]
            if let output = next.request.output { message["output"] = output.path }
            beforePumpSubmission?()
            _ = enqueue(message, to: next.service)
        }
    }

    /// Serialize process writes without making the caller wait for a pipe. State changes and continuations stay prompt
    /// even if the helper is wedged. The sequence lets a watchdog track its own cancellation, not a later write.
    private func enqueue(_ message: [String: Any], to service: any PocketVoiceProcessProtocol) -> UInt64? {
        let data: Data
        do { data = try JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes]) }
        catch {
            DispatchQueue.global().async { [self, service] in fail(service, with: error, cancelProcess: true) }
            return nil
        }
        let sequence: UInt64? = lock.withLock {
            guard process === service, !closed else { return nil }
            nextWriteSequence += 1
            return nextWriteSequence
        }
        guard let sequence else { return nil }
        writeQueue.async { [self, service] in
            let shouldWrite = lock.withLock {
                guard process === service, !closed else { return false }
                writeInProgressSequence = sequence
                return true
            }
            guard shouldWrite else { return }
            do {
                try service.sendLine(data)
                completeWrite(sequence)
            } catch {
                completeWrite(sequence)
                fail(service, with: error, cancelProcess: true)
            }
        }
        return sequence
    }

    private func completeWrite(_ sequence: UInt64) {
        lock.withLock {
            completedWriteSequence = max(completedWriteSequence, sequence)
            if writeInProgressSequence == sequence { writeInProgressSequence = nil }
        }
    }

    private func watchdogCancel(_ sequence: UInt64, on service: any PocketVoiceProcessProtocol) {
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [weak self, service] in
            guard let self else { return }
            let stalled = lock.withLock { process === service && completedWriteSequence < sequence }
            guard stalled else { return }
            fail(service, with: LocalVoiceError("Pocket TTS stopped accepting a cancellation; the helper was restarted."),
                 cancelProcess: true)
        }
    }

    private func received(_ line: String, from service: any PocketVoiceProcessProtocol) {
        let event: PocketVoiceEvent
        do { event = try PocketVoiceEvent.parse(line) }
        catch { fail(service, with: error, cancelProcess: true); return }
        switch event {
        case .ready:
            lock.withLock {
                guard process === service, !closed else { return }
                ready = true
            }
            pump()
        case .started: break
        case .audio(let chunk):
            let outcome: (callback: (@Sendable (PocketVoiceAudioChunk) -> Void)?, corrupt: Bool) = lock.withLock {
                guard process === service else { return (nil, false) }
                guard let active, active.id == chunk.requestID else { return (nil, false) }
                guard chunk.sequence == active.nextSequence,
                      active.sampleRate == nil || active.sampleRate == chunk.sampleRate else { return (nil, true) }
                active.nextSequence += 1; active.frames += chunk.frames; active.sampleRate = chunk.sampleRate
                return (active.onAudio, false)
            }
            if outcome.corrupt {
                fail(service, with: LocalVoiceError("Pocket TTS returned out-of-order or inconsistent PCM audio."), cancelProcess: true)
            } else { outcome.callback?(chunk) }
        case .done(let result):
            let outcome: (request: PocketPendingRequest?, corrupt: Bool) = lock.withLock {
                guard process === service else { return (nil, false) }
                guard let active, active.id == result.requestID else { return (nil, false) }
                guard active.frames == result.frames, active.sampleRate == result.sampleRate else { return (nil, true) }
                self.active = nil
                return (active, false)
            }
            if outcome.corrupt {
                fail(service, with: LocalVoiceError("Pocket TTS returned an inconsistent audio result."), cancelProcess: true)
                return
            }
            guard let request = outcome.request else { return }
            request.continuation.resume(returning: result)
            pump()
        case .cancelled(let id):
            let request: PocketPendingRequest? = lock.withLock {
                guard process === service, let active, active.id == id else { return nil }
                self.active = nil
                return active
            }
            request?.continuation.resume(throwing: CancellationError())
            if request != nil { pump() }
        case .error(let id, let code, let message):
            if id == nil {
                fail(service, with: LocalVoiceError("Pocket TTS \(code): \(message)"), cancelProcess: true)
                return
            }
            let request: PocketPendingRequest? = lock.withLock {
                guard process === service, let active, active.id == id else { return nil }
                self.active = nil
                return active
            }
            request?.continuation.resume(throwing: LocalVoiceError(message))
            if request != nil { pump() }
        }
    }

    private func cancelRequest(_ id: String) {
        let outcome: (request: PocketPendingRequest?, watchdog: (sequence: UInt64, service: any PocketVoiceProcessProtocol)?)
            = submissionLock.withLock {
            let result: (request: PocketPendingRequest?, wasActive: Bool, service: (any PocketVoiceProcessProtocol)?) = lock.withLock {
                if let active, active.id == id {
                    self.active = nil
                    return (active, true, process)
                }
                if let index = queued.firstIndex(where: { $0.id == id }) {
                    return (queued.remove(at: index), false, process)
                }
                return (nil, false, process)
            }
            var watchdog: (sequence: UInt64, service: any PocketVoiceProcessProtocol)?
            if result.wasActive, let service = result.service,
               let sequence = enqueue(["op": "cancel", "id": id], to: service) {
                watchdog = (sequence, service)
            }
            return (result.request, watchdog)
        }
        if let watchdog = outcome.watchdog { watchdogCancel(watchdog.sequence, on: watchdog.service) }
        guard let request = outcome.request else { return }
        request.continuation.resume(throwing: CancellationError())
        pump()
    }

    private func fail(_ service: any PocketVoiceProcessProtocol, with error: Error, cancelProcess: Bool) {
        let pending: [PocketPendingRequest]? = lock.withLock {
            guard process === service else { return nil }
            var all = queued
            if let active { all.append(active) }
            queued = []; active = nil; process = nil; ready = false; writeInProgressSequence = nil
            return all
        }
        guard let pending else { return }
        if cancelProcess { service.cancel() }
        for request in pending { request.continuation.resume(throwing: error) }
    }

    private func processEnded(_ output: LocalVoiceOutput, from service: any PocketVoiceProcessProtocol) {
        fail(service, with: LocalVoiceError("The Pocket TTS service stopped unexpectedly (status \(output.status))."), cancelProcess: false)
    }
}
